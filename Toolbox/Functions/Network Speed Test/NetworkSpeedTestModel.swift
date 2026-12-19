//
//  NetworkSpeedTestModel.swift
//  Toolbox
//

import Foundation

/// Servers that are free to use for everyone. Each port can only run one test at a time.
struct PublicSpeedTestServer: Identifiable {
    let city: String
    let host: String

    var id: String { host }

    static let ports = 5201...5210
    static let provider = "Leaseweb"
    static let all = [
        PublicSpeedTestServer(city: "Amsterdam", host: "speedtest.ams1.nl.leaseweb.net"),
        PublicSpeedTestServer(city: "Frankfurt", host: "speedtest.fra1.de.leaseweb.net"),
        PublicSpeedTestServer(city: "London", host: "speedtest.lon1.uk.leaseweb.net"),
        PublicSpeedTestServer(city: "New York", host: "speedtest.nyc1.us.leaseweb.net"),
        PublicSpeedTestServer(city: "Los Angeles", host: "speedtest.lax12.us.leaseweb.net"),
        PublicSpeedTestServer(city: "Singapore", host: "speedtest.sin1.sg.leaseweb.net"),
        PublicSpeedTestServer(city: "Tokyo", host: "speedtest.tyo11.jp.leaseweb.net"),
        PublicSpeedTestServer(city: "Sydney", host: "speedtest.syd12.au.leaseweb.net"),
    ]

    static func isPublic(_ host: String) -> Bool { with(host: host) != nil }
    static func with(host: String) -> PublicSpeedTestServer? { all.first { $0.host == host } }

    /// The server that answers fastest, which is usually the closest one. nil if none can be reached.
    /// Blocks until all servers answered or took too long, so don't call it on the main thread.
    static func findFastest(ipVersion: IperfSettings.IPVersion, cancellation: IperfCancellation) -> PublicSpeedTestServer? {
        let lock = NSLock()
        var fastest: (server: PublicSpeedTestServer, time: Double)?
        let group = DispatchGroup()
        for server in all {
            group.enter()
            Thread {
                if let time = server.measureResponseTime(ipVersion: ipVersion, cancellation: cancellation) {
                    lock.withLock {
                        if time < fastest?.time ?? .infinity { fastest = (server, time) }
                    }
                }
                group.leave()
            }.start()
        }
        group.wait()
        return fastest?.server
    }

    /// Seconds until the server answers a connection, the best of a few attempts.
    private func measureResponseTime(ipVersion: IperfSettings.IPVersion, cancellation: IperfCancellation) -> Double? {
        // The web server's port, because a connection to an iperf3 port would keep others from testing
        guard let addresses = try? IperfSocket.resolve(host: host, port: 80, ipVersion: ipVersion) else { return nil }
        var best: Double?
        for address in addresses {
            for _ in 0..<3 {
                let start = IperfSocket.now
                do {
                    Darwin.close(try IperfSocket.connect(to: address, transport: .tcp, settings: nil, timeout: 1.5, cancellation: cancellation))
                } catch IperfError.connectionFailed(ECONNREFUSED) {
                    // Also an answer
                } catch {
                    break
                }
                best = min(best ?? .infinity, IperfSocket.now - start)
            }
        }
        return best
    }
}

/// The speeds measured so far, for the chart and the large numbers.
struct SpeedTestMeasurement {
    private(set) var samples: [IperfSample] = []
    private(set) var upload: IperfTransfer?
    private(set) var download: IperfTransfer?
    /// When the tests started, so that the curves can move on evenly between two samples.
    private(set) var uploadStart: Date?
    private(set) var downloadStart: Date?
    private var currentUpload: Double?
    private var currentDownload: Double?
    private var lastNumberUpdate = Date.distantPast

    var uploadBitsPerSecond: Double? { upload?.bitsPerSecond ?? currentUpload }
    var downloadBitsPerSecond: Double? { download?.bitsPerSecond ?? currentDownload }

    /// Long tests keep every other sample, so the chart stays fast.
    private static let maxSamples = 1200
    /// The large numbers would be hard to read if they changed with every sample.
    private static let numberInterval = 0.6

    mutating func add(_ sample: IperfSample) {
        samples.append(sample)
        if samples.count > Self.maxSamples {
            samples = samples.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element)
        }
        let now = Date()
        if sample.uploadBitsPerSecond != nil && uploadStart == nil { uploadStart = now - sample.time }
        if sample.downloadBitsPerSecond != nil && downloadStart == nil { downloadStart = now - sample.time }
        guard now.timeIntervalSince(lastNumberUpdate) >= Self.numberInterval else { return }
        lastNumberUpdate = now
        currentUpload = sample.uploadBitsPerSecond ?? currentUpload
        currentDownload = sample.downloadBitsPerSecond ?? currentDownload
    }

    mutating func finish(_ result: IperfResult) {
        upload = result.upload ?? upload
        download = result.download ?? download
    }
}

@Observable @MainActor
final class SpeedTestClientModel {
    enum Phase: Equatable {
        case idle, findingServer, connecting
        case testing(IperfSettings.Direction)
    }

    private(set) var phase = Phase.idle
    private(set) var measurement = SpeedTestMeasurement()
    private(set) var error: IperfError?
    /// The server of the current or last test.
    private(set) var host: String?
    /// The length of each test in seconds, nil if an amount of data ends it.
    private(set) var duration: Double?
    @ObservationIgnored private var cancellation: IperfCancellation?

    /// Runs one test for each direction, one after the other. Without a host, it uses the fastest public server.
    func start(host: String?, port: Int, directions: [IperfSettings.Direction], settings: IperfSettings) {
        stop()
        let cancellation = IperfCancellation()
        self.cancellation = cancellation
        measurement = SpeedTestMeasurement()
        error = nil
        self.host = host
        duration = settings.byteLimit > 0 ? nil : Double(settings.duration)
        phase = host == nil ? .findingServer : .connecting

        // The results of a test that was stopped or replaced are ignored
        let update = { @Sendable (change: @escaping @MainActor (SpeedTestClientModel) -> Void) in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.cancellation === cancellation else { return }
                change(self)
            }
        }
        let thread = Thread {
            do {
                guard let host = host ?? PublicSpeedTestServer.findFastest(ipVersion: settings.ipVersion, cancellation: cancellation)?.host else {
                    throw IperfError.noPublicServer
                }
                update { $0.host = host }
                for (index, direction) in directions.enumerated() {
                    update { $0.phase = .connecting }
                    var settings = settings
                    settings.direction = direction
                    let result = try Self.run(host: host, port: port, settings: settings, isFollowUp: index > 0, cancellation: cancellation) { sample in
                        update {
                            $0.phase = .testing(direction)
                            $0.measurement.add(sample)
                        }
                    }
                    update { $0.measurement.finish(result) }
                }
                update { $0.finish(with: nil) }
            } catch {
                update { $0.finish(with: error as? IperfError ?? .unexpectedMessage) }
            }
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        cancellation?.cancel()
        finish(with: nil)
    }

    private func finish(with error: IperfError?) {
        cancellation = nil
        phase = .idle
        self.error = error
    }

    /// Runs a test and tries again if the server is busy but may soon be free.
    private nonisolated static func run(host: String, port: Int, settings: IperfSettings, isFollowUp: Bool, cancellation: IperfCancellation, onSample: @escaping (IperfSample) -> Void) throws -> IperfResult {
        let isPublic = PublicSpeedTestServer.isPublic(host)
        var ports = [port]
        if isPublic {
            ports += PublicSpeedTestServer.ports.filter { $0 != port }.shuffled().prefix(4)
        } else if isFollowUp {
            // The server needs a moment until it accepts the next test
            ports += [port, port, port]
        }
        while true {
            let port = ports.removeFirst()
            do {
                return try IperfClient.run(host: host, port: port, settings: settings, cancellation: cancellation, onSample: onSample)
            } catch let error as IperfError {
                switch error {
                case .busy, .connectionFailed:
                    if ports.isEmpty { throw isPublic && error != .busy ? .noPublicServer : error }
                    if !isPublic { Thread.sleep(forTimeInterval: 0.5) }
                case .hostNotFound where isPublic:
                    throw IperfError.noPublicServer
                default:
                    throw error
                }
            }
        }
    }
}

@Observable @MainActor
final class SpeedTestServerModel {
    struct Entry: Identifiable {
        let id = UUID()
        let date = Date()
        let client: String
        let result: IperfResult
    }

    private(set) var isRunning = false
    /// The address of the client while a test is running.
    private(set) var client: String?
    private(set) var measurement = SpeedTestMeasurement()
    private(set) var entries: [Entry] = []
    private(set) var error: IperfError?
    @ObservationIgnored private var server: IperfServer?
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    func start(port: Int) {
        stop()
        isRunning = true
        error = nil
        let current = generation
        starting = Task {
            // After stopping, it takes a moment until the port is free again
            for attempt in 0..<20 {
                guard !Task.isCancelled else { return }
                do {
                    server = try IperfServer(port: port) { [weak self] event in
                        DispatchQueue.main.async {
                            guard let self, self.generation == current else { return }
                            self.handle(event)
                        }
                    }
                    return
                } catch {
                    if (error as? IperfError) == .listenFailed(EADDRINUSE) && attempt < 19 {
                        try? await Task.sleep(for: .milliseconds(100))
                    } else {
                        stop()
                        self.error = error as? IperfError
                        return
                    }
                }
            }
        }
    }

    func stop() {
        generation += 1
        starting?.cancel()
        starting = nil
        server?.stop()
        server = nil
        isRunning = false
        client = nil
    }

    private func handle(_ event: IperfServer.Event) {
        switch event {
        case .started(let client):
            self.client = client
            measurement = SpeedTestMeasurement()
            error = nil
        case .sample(let sample):
            measurement.add(sample)
        case .finished(let result):
            measurement.finish(result)
            entries.insert(Entry(client: client ?? "", result: result), at: 0)
            entries = Array(entries.prefix(20))
            client = nil
        case .failed(let error):
            // Port scanners and the like also connect, only tests that had started are worth mentioning
            if client != nil { self.error = error }
            client = nil
        case .stopped(let error):
            stop()
            self.error = error
        }
    }

    /// The addresses under which other devices in the network reach this one (Wi-Fi, Ethernet, Personal Hotspot).
    static var localAddresses: [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { interface in
            let name = String(cString: interface.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  Int32(interface.pointee.ifa_flags) & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let text = String(cString: host)
            // Self-assigned, nobody can reach it
            return text.hasPrefix("169.254.") ? nil : text
        }
    }
}
