//
//  IperfSession.swift
//  Toolbox
//
//  The part of the iperf3 protocol that the client and the server share, written from scratch for Toolbox.
//
//  How an iperf3 test works: the client opens a control connection and sends a random cookie. From then on
//  both sides send each other single state bytes. Settings and results are exchanged over the same connection
//  as JSON with a length in front. The measured data flows over one or more extra connections ("streams").
//

import Foundation

// MARK: - Settings and results

struct IperfSettings: Equatable, Sendable {
    enum Transport: String, CaseIterable, Sendable {
        case tcp, udp
    }

    /// Seen from the client.
    enum Direction: Sendable {
        case upload, download, bidirectional
    }

    enum IPVersion: String, CaseIterable, Sendable {
        case automatic, v4, v6
    }

    static let defaultPort = 5201
    static let maxStreams = 128

    var transport = Transport.tcp
    var direction = Direction.upload
    /// Length of the test in seconds. Ignored if `byteLimit` is set.
    var duration = 10
    /// The test ends after this many bytes instead of after `duration`, 0 means no limit.
    var byteLimit = 0
    /// Seconds at the start that don't count, to leave out TCP's slow start.
    var omit = 0
    var streams = 1
    /// Target bits per second for each stream, 0 means as fast as possible.
    var bitrate = 0
    /// Bytes per write (TCP) or per packet (UDP), 0 chooses a good value.
    var blockSize = 0
    /// Socket buffer size in bytes, 0 leaves it to the system.
    var window = 0
    /// Maximum TCP segment size in bytes, 0 leaves it to the system. Only other clients ask for this:
    /// Apple's systems don't let the connecting side choose a useful value.
    var segmentSize = 0
    var noDelay = false
    var ipVersion = IPVersion.automatic
    /// UDP packets carry a 64 instead of a 32 bit number. Only other clients ask for this.
    var wideCounters = false
}

/// What was transferred in one direction.
struct IperfTransfer: Equatable, Sendable {
    var sentBytes = 0
    var receivedBytes = 0
    var sendSeconds = 0.0
    var receiveSeconds = 0.0
    /// TCP packets that had to be sent again, nil if the sender can't tell.
    var retransmits: Int?
    /// Only for UDP, in seconds.
    var jitter: Double?
    var lostPackets = 0
    var packets = 0

    /// The speed at which the data arrived, which is what counts.
    var bitsPerSecond: Double {
        receiveSeconds > 0 ? Double(receivedBytes) * 8 / receiveSeconds : 0
    }

    var lossRatio: Double {
        packets > 0 ? Double(lostPackets) / Double(packets) : 0
    }
}

/// The result of a test, seen from this device.
struct IperfResult: Equatable, Sendable {
    var transport: IperfSettings.Transport
    var upload: IperfTransfer?
    var download: IperfTransfer?
}

/// The speed during a short part of a running test, seen from this device. nil for a direction that isn't tested.
struct IperfSample: Equatable, Sendable {
    /// Seconds since the test started.
    var time: Double
    var uploadBitsPerSecond: Double?
    var downloadBitsPerSecond: Double?
}

enum IperfError: Error, Equatable {
    case cancelled
    case hostNotFound
    /// The connection couldn't be opened, with the `errno`.
    case connectionFailed(Int32)
    /// The port couldn't be opened for listening, with the `errno`.
    case listenFailed(Int32)
    case timedOut
    case busy
    case connectionClosed
    /// The other side ended the test on purpose.
    case terminated
    /// The server refused the test, with iperf3's error number.
    case refused(Int32)
    case unexpectedMessage
    /// The public servers can't be reached.
    case noPublicServer
}

// MARK: - Protocol

enum IperfState: Int8 {
    case testStart = 1
    case testRunning = 2
    case testEnd = 4
    case parameterExchange = 9
    case createStreams = 10
    case serverTerminate = 11
    case clientTerminate = 12
    case exchangeResults = 13
    case displayResults = 14
    case start = 15
    case done = 16
    case accessDenied = -1
    case serverError = -2
}

enum IperfProtocol {
    /// 36 characters and a zero byte.
    static let cookieSize = 37
    static let udpHello = Array("9876".utf8)
    static let udpReply = Array("6789".utf8)
    /// What servers before iperf 3.13 answer: 987654321 in little endian.
    static let udpLegacyReply: [UInt8] = [0xb1, 0x68, 0xde, 0x3a]
    static let defaultTCPBlockSize = 128 * 1024
    static let maxBlockSize = 1024 * 1024
    static let maxUDPBlockSize = 65507
    static let defaultUDPBlockSize = 1448

    static func makeCookie() -> [UInt8] {
        let characters = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        return (0..<cookieSize - 1).map { _ in characters.randomElement()! } + [0]
    }

    /// iperf3 numbers its streams 1, 3, 4, 5, …
    static func streamID(at index: Int) -> Int {
        index == 0 ? 1 : index + 2
    }
}

/// Lets another thread stop a test. All waiting in the protocol checks it regularly.
final class IperfCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

// MARK: - Stream

/// One data connection. Sends or receives on its own thread and counts what it transfers.
final class IperfStream: @unchecked Sendable {
    struct Counters {
        var bytes = 0
        /// Highest packet number sent or received, including the omitted ones.
        var packets = 0
        var lost = 0
        var jitter = 0.0
        var omittedPackets = 0
        var omittedLost = 0
        var retransmits: Int?
        var start = 0.0
        var end = 0.0
    }

    let id: Int
    let socket: Int32
    let isSender: Bool
    private let settings: IperfSettings
    private let lock = NSLock()
    private var counters = Counters()
    private var counting = false
    private var stopped = false
    private var retransmitsBeforeOmit = 0
    private var lastTransit: Double?
    private let finished = DispatchGroup()

    init(id: Int, socket: Int32, isSender: Bool, settings: IperfSettings) {
        self.id = id
        self.socket = socket
        self.isSender = isSender
        self.settings = settings
    }

    var snapshot: Counters { lock.withLock { counters } }

    func start() {
        lock.withLock {
            counting = true
            counters.start = IperfSocket.now
        }
        finished.enter()
        let thread = Thread { [self] in
            switch (settings.transport, isSender) {
            case (.tcp, true): sendTCP()
            case (.tcp, false): receiveTCP()
            case (.udp, true): sendUDP()
            case (.udp, false): receiveUDP()
            }
            finished.leave()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Forgets what was counted so far, because the omitted seconds are over.
    func endOmit() {
        let retransmits = isSender ? IperfSocket.retransmits(of: socket) : nil
        lock.withLock {
            counters.bytes = 0
            counters.jitter = 0
            counters.omittedPackets = counters.packets
            counters.omittedLost = counters.lost
            counters.start = IperfSocket.now
            retransmitsBeforeOmit = retransmits ?? 0
        }
    }

    /// Stops counting. A sender stops sending too, a receiver goes on reading so the other side doesn't get stuck.
    func endMeasurement() {
        let retransmits = isSender && settings.transport == .tcp ? IperfSocket.retransmits(of: socket) : nil
        lock.withLock {
            guard counting else { return }
            counting = false
            counters.end = IperfSocket.now
            counters.retransmits = retransmits.map { max(0, $0 - retransmitsBeforeOmit) }
            if isSender { stopped = true }
        }
    }

    /// Ends the thread and closes the socket.
    func close() {
        lock.withLock { stopped = true }
        shutdown(socket, SHUT_RDWR)
        finished.wait()
        Darwin.close(socket)
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Waits until the bitrate allows sending more. Returns false when the stream was stopped meanwhile.
    private func pace(_ pacer: inout Pacer) -> Bool {
        while true {
            if isStopped { return false }
            let delay = pacer.delay
            if delay <= 0 { return true }
            usleep(UInt32(min(delay, 0.1) * 1_000_000) + 1)
        }
    }

    private func sendTCP() {
        // Random, so nothing on the way can compress it
        let block = (0..<settings.blockSize).map { _ in UInt8.random(in: .min ... .max) }
        var pacer = Pacer(bitrate: settings.bitrate)
        var offset = 0
        while pace(&pacer) {
            let count = block.withUnsafeBytes { send(socket, $0.baseAddress! + offset, $0.count - offset, 0) }
            if count > 0 {
                offset = (offset + count) % block.count
                pacer.sent(count)
                lock.withLock { if counting { counters.bytes += count } }
            } else if count < 0 && errno != EAGAIN && errno != EINTR && errno != ENOBUFS {
                return
            }
        }
    }

    private func receiveTCP() {
        var buffer = [UInt8](repeating: 0, count: settings.blockSize)
        while !isStopped {
            let count = recv(socket, &buffer, buffer.count, 0)
            if count > 0 {
                lock.withLock { if counting { counters.bytes += count } }
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                return
            }
        }
    }

    private func sendUDP() {
        var packet = (0..<settings.blockSize).map { _ in UInt8.random(in: .min ... .max) }
        var pacer = Pacer(bitrate: settings.bitrate)
        var number = 0
        while pace(&pacer) {
            let now = IperfSocket.now
            packet.withUnsafeMutableBytes { bytes in
                bytes.storeBytes(of: UInt32(now).bigEndian, toByteOffset: 0, as: UInt32.self)
                bytes.storeBytes(of: UInt32(now.truncatingRemainder(dividingBy: 1) * 1_000_000).bigEndian, toByteOffset: 4, as: UInt32.self)
                if settings.wideCounters {
                    bytes.storeBytes(of: UInt64(number + 1).bigEndian, toByteOffset: 8, as: UInt64.self)
                } else {
                    bytes.storeBytes(of: UInt32(truncatingIfNeeded: number + 1).bigEndian, toByteOffset: 8, as: UInt32.self)
                }
            }
            let count = send(socket, packet, packet.count, 0)
            if count > 0 {
                number += 1
                pacer.sent(count)
                lock.withLock {
                    if counting {
                        counters.bytes += count
                        counters.packets = number
                    }
                }
            } else if errno == ENOBUFS {
                // The network interface can't keep up, give it a moment
                usleep(200)
            } else if errno != EAGAIN && errno != EINTR {
                return
            }
        }
    }

    private func receiveUDP() {
        var buffer = [UInt8](repeating: 0, count: IperfProtocol.maxUDPBlockSize)
        let headerSize = settings.wideCounters ? 16 : 12
        while !isStopped {
            let count = recv(socket, &buffer, buffer.count, 0)
            if count >= headerSize {
                let arrival = IperfSocket.now
                let (sent, number) = buffer.withUnsafeBytes { bytes in
                    (
                        Double(UInt32(bigEndian: bytes.load(fromByteOffset: 0, as: UInt32.self)))
                            + Double(UInt32(bigEndian: bytes.load(fromByteOffset: 4, as: UInt32.self))) / 1_000_000,
                        settings.wideCounters
                            ? Int(truncatingIfNeeded: UInt64(bigEndian: bytes.load(fromByteOffset: 8, as: UInt64.self)))
                            : Int(UInt32(bigEndian: bytes.load(fromByteOffset: 8, as: UInt32.self)))
                    )
                }
                lock.withLock {
                    if counting { countPacket(number: number, size: count, transit: arrival - sent) }
                }
            } else if count < 0 && errno != EAGAIN && errno != EINTR && errno != ECONNREFUSED {
                return
            } else if count == 0 && isStopped {
                return
            }
        }
    }

    private func countPacket(number: Int, size: Int, transit: Double) {
        counters.bytes += size
        if number > counters.packets {
            counters.lost += number - 1 - counters.packets
            counters.packets = number
        } else if counters.lost > 0 {
            // It was counted as lost, but only came late
            counters.lost -= 1
        }
        // Smoothed jitter as in RFC 1889. The clocks of the devices don't have to match, only differences count.
        if let lastTransit {
            counters.jitter += (abs(transit - lastTransit) - counters.jitter) / 16
        }
        lastTransit = transit
    }
}

/// Spreads the data evenly to reach a bitrate.
private struct Pacer {
    let bytesPerSecond: Double
    /// When the data sent so far is due at the target bitrate.
    private var due = IperfSocket.now

    init(bitrate: Int) {
        bytesPerSecond = Double(bitrate) / 8
    }

    /// Seconds to wait before sending more.
    var delay: Double { bytesPerSecond > 0 ? due - IperfSocket.now : 0 }

    mutating func sent(_ count: Int) {
        guard bytesPerSecond > 0 else { return }
        // Catch up after short delays, but don't flood the network after long ones
        due = max(due, IperfSocket.now - 0.1) + Double(count) / bytesPerSecond
    }
}

// MARK: - Session

/// A test between two devices: the control connection, its streams and the results.
final class IperfSession {
    static let sampleInterval = 0.1
    /// Each sample is the average speed over this time, because shorter ones vary a lot.
    static let sampleWindow = 0.6

    let control: Int32
    var settings: IperfSettings
    private(set) var streams: [IperfStream] = []
    private let cancellation: IperfCancellation
    private let onSample: (IperfSample) -> Void

    private(set) var startTime: Double?
    private(set) var isOmitting = false
    private var remoteStreams: [Int: [String: Any]] = [:]
    /// The counters at the last samples, for the time of `sampleWindow`.
    private var history: [(time: Double, sent: Int, received: Int)] = []
    private var lastProgress = (time: 0.0, received: 0)

    init(control: Int32, settings: IperfSettings, cancellation: IperfCancellation, onSample: @escaping (IperfSample) -> Void) {
        self.control = control
        self.settings = settings
        self.cancellation = cancellation
        self.onSample = onSample
    }

    // MARK: Control connection

    func send(_ state: IperfState) throws {
        try IperfSocket.write([UInt8(bitPattern: state.rawValue)], to: control)
    }

    /// Reads the next state, or returns nil if there is none after `timeout` seconds.
    func readState(timeout: Double) throws -> IperfState? {
        guard IperfSocket.wait(for: [control], timeout: timeout).contains(control) else { return nil }
        let byte = try IperfSocket.read(1, from: control, timeout: 5, cancellation: cancellation)[0]
        guard let state = IperfState(rawValue: Int8(bitPattern: byte)) else { throw IperfError.unexpectedMessage }
        return state
    }

    func send(json: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        let length = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Array($0) }
        try IperfSocket.write(length + data, to: control)
    }

    func readJSON(maxSize: Int) throws -> [String: Any] {
        let length = Int(try readNumber())
        guard length > 0, length <= maxSize else { throw IperfError.unexpectedMessage }
        let data = Data(try IperfSocket.read(length, from: control, timeout: 10, cancellation: cancellation))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw IperfError.unexpectedMessage }
        return json
    }

    func readNumber() throws -> UInt32 {
        try IperfSocket.read(4, from: control, timeout: 10, cancellation: cancellation).reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: Measuring

    func addStream(socket: Int32, isSender: Bool) {
        IperfSocket.setTimeouts(of: socket, seconds: 0.2)
        streams.append(IperfStream(id: IperfProtocol.streamID(at: streams.count), socket: socket, isSender: isSender, settings: settings))
    }

    func start() {
        guard startTime == nil else { return }
        let now = IperfSocket.now
        startTime = now
        isOmitting = settings.omit > 0
        history = [(now, 0, 0)]
        lastProgress.time = now
        streams.forEach { $0.start() }
    }

    /// Seconds since the start, 0 before it.
    var elapsed: Double { startTime.map { IperfSocket.now - $0 } ?? 0 }

    var bytesTransferred: Int {
        max(bytes(sent: true), bytes(sent: false))
    }

    private func bytes(sent: Bool) -> Int {
        streams.filter { $0.isSender == sent }.reduce(0) { $0 + $1.snapshot.bytes }
    }

    /// Call this often while the test is running. Reports the current speed and throws if no data arrives any more.
    func update() throws {
        guard startTime != nil else { return }
        let now = IperfSocket.now
        if isOmitting && elapsed >= Double(settings.omit) {
            isOmitting = false
            streams.forEach { $0.endOmit() }
            history = [(now, 0, 0)]
            lastProgress = (now, 0)
        }

        let received = bytes(sent: false)
        if received != lastProgress.received {
            lastProgress = (now, received)
        } else if streams.contains(where: { !$0.isSender }) && now - lastProgress.time > 20 {
            throw IperfError.timedOut
        }

        guard let last = history.last, now - last.time >= Self.sampleInterval else { return }
        while history.count > 1 && now - history[1].time >= Self.sampleWindow { history.removeFirst() }
        let start = history[0]
        let interval = now - start.time
        let sent = bytes(sent: true)
        if !isOmitting {
            onSample(IperfSample(
                time: elapsed - Double(settings.omit),
                uploadBitsPerSecond: streams.contains(where: \.isSender) ? Double(sent - start.sent) * 8 / interval : nil,
                downloadBitsPerSecond: streams.contains(where: { !$0.isSender }) ? Double(received - start.received) * 8 / interval : nil
            ))
        }
        history.append((now, sent, received))
    }

    func endMeasurement() {
        streams.forEach { $0.endMeasurement() }
    }

    func close() {
        streams.forEach { $0.close() }
        streams = []
        Darwin.close(control)
    }

    // MARK: Results

    func sendResults() throws {
        let canCountRetransmits = settings.transport == .tcp && streams.contains(where: \.isSender)
        try send(json: [
            "cpu_util_total": 0, "cpu_util_user": 0, "cpu_util_system": 0,
            "sender_has_retransmits": canCountRetransmits ? 1 : streams.contains(where: \.isSender) ? 0 : -1,
            "streams": streams.map { stream -> [String: Any] in
                let counters = stream.snapshot
                return [
                    "id": stream.id,
                    "bytes": counters.bytes,
                    "retransmits": counters.retransmits ?? -1,
                    "jitter": counters.jitter,
                    "errors": counters.lost,
                    "omitted_errors": counters.omittedLost,
                    "packets": counters.packets,
                    "omitted_packets": counters.omittedPackets,
                    "start_time": 0,
                    "end_time": counters.end - counters.start,
                ]
            },
        ])
    }

    func readResults() throws {
        let json = try readJSON(maxSize: 4 * 1024 * 1024)
        guard let list = json["streams"] as? [[String: Any]] else { throw IperfError.unexpectedMessage }
        for stream in list {
            if let id = stream.iperfInt("id") { remoteStreams[id] = stream }
        }
    }

    /// Combines what both sides counted.
    var result: IperfResult {
        IperfResult(transport: settings.transport, upload: transfer(sent: true), download: transfer(sent: false))
    }

    private func transfer(sent: Bool) -> IperfTransfer? {
        let streams = streams.filter { $0.isSender == sent }
        guard !streams.isEmpty else { return nil }
        var transfer = IperfTransfer()
        var jitters: [Double] = []
        for stream in streams {
            let local = stream.snapshot
            let remote = remoteStreams[stream.id] ?? [:]
            let localSeconds = local.end - local.start
            let remoteSeconds = (remote.iperfDouble("end_time") ?? 0) - (remote.iperfDouble("start_time") ?? 0)
            let remoteBytes = remote.iperfInt("bytes") ?? 0

            transfer.sentBytes += sent ? local.bytes : remoteBytes
            transfer.receivedBytes += sent ? remoteBytes : local.bytes
            transfer.sendSeconds = max(transfer.sendSeconds, sent ? localSeconds : remoteSeconds)
            // Servers before iperf 3.2 don't send their times
            transfer.receiveSeconds = max(transfer.receiveSeconds, sent && remoteSeconds > 0 ? remoteSeconds : localSeconds)

            let retransmits = sent ? local.retransmits : remote.iperfInt("retransmits")
            if settings.transport == .tcp, let retransmits, retransmits >= 0 {
                transfer.retransmits = (transfer.retransmits ?? 0) + retransmits
            }
            if settings.transport == .udp {
                // Only the receiver knows what got lost
                if sent {
                    transfer.lostPackets += max(0, (remote.iperfInt("errors") ?? 0) - (remote.iperfInt("omitted_errors") ?? 0))
                    transfer.packets += max(0, (remote.iperfInt("packets") ?? 0) - (remote.iperfInt("omitted_packets") ?? 0))
                } else {
                    transfer.lostPackets += max(0, local.lost - local.omittedLost)
                    transfer.packets += max(0, local.packets - local.omittedPackets)
                }
                jitters.append(sent ? remote.iperfDouble("jitter") ?? 0 : local.jitter)
            }
        }
        if !jitters.isEmpty {
            transfer.jitter = jitters.reduce(0, +) / Double(jitters.count)
        }
        return transfer
    }
}

extension [String: Any] {
    /// A whole number from JSON sent by the other side. nil if it's missing or too large.
    func iperfInt(_ key: String) -> Int? {
        iperfDouble(key).flatMap { Int(exactly: $0.rounded()) }
    }

    func iperfDouble(_ key: String) -> Double? {
        (self[key] as? NSNumber)?.doubleValue
    }

    func iperfBool(_ key: String) -> Bool {
        (self[key] as? NSNumber)?.boolValue ?? false
    }
}
