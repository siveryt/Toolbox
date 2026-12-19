//
//  IperfServer.swift
//  Toolbox
//
//  Waits for iperf3 clients and runs one test at a time with them.
//

import Foundation

final class IperfServer: @unchecked Sendable {
    enum Event: Sendable {
        case started(client: String)
        case sample(IperfSample)
        case finished(IperfResult)
        /// The test failed, the server goes on waiting for clients.
        case failed(IperfError)
        /// The server can't go on.
        case stopped(IperfError)
    }

    private let port: Int
    private let cancellation = IperfCancellation()
    private let onEvent: @Sendable (Event) -> Void
    private let listener: Int32

    /// Opens the port and starts waiting for clients. The events arrive on another thread.
    init(port: Int, onEvent: @escaping @Sendable (Event) -> Void) throws {
        self.port = port
        self.onEvent = onEvent
        listener = try IperfSocket.listen(port: port, transport: .tcp)
        let thread = Thread { self.run() }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// The port is free again shortly after, not immediately.
    func stop() {
        cancellation.cancel()
    }

    private func run() {
        defer { close(listener) }
        while !cancellation.isCancelled {
            guard !IperfSocket.wait(for: [listener], timeout: 0.2).isEmpty else { continue }
            guard let (control, address) = IperfSocket.accept(from: listener) else {
                if errno == EAGAIN || errno == EINTR || errno == ECONNABORTED { continue }
                // iOS closes listening sockets while the app is in the background
                if !cancellation.isCancelled { onEvent(.stopped(.listenFailed(errno))) }
                return
            }
            IperfSocket.configure(control, transport: .tcp, settings: nil)
            IperfSocket.setTimeouts(of: control, seconds: 5)
            let session = IperfSession(control: control, settings: IperfSettings(), cancellation: cancellation) { [onEvent] in onEvent(.sample($0)) }
            do {
                onEvent(.finished(try serve(session, client: address.description)))
            } catch IperfError.cancelled {
                try? session.send(.serverTerminate)
            } catch {
                onEvent(.failed(error as? IperfError ?? .unexpectedMessage))
            }
            session.close()
        }
    }

    private func serve(_ session: IperfSession, client: String) throws -> IperfResult {
        let cookie = try IperfSocket.read(IperfProtocol.cookieSize, from: session.control, timeout: 5, cancellation: cancellation)
        try session.send(.parameterExchange)
        let parameters = try session.readJSON(maxSize: 8 * 1024)
        do {
            session.settings = try settings(from: parameters, control: session.control)
        } catch IperfError.refused(let code) {
            try session.send(.serverError)
            try IperfSocket.write(withUnsafeBytes(of: code.bigEndian) { Array($0) } + [0, 0, 0, 0], to: session.control)
            throw IperfError.refused(code)
        }
        onEvent(.started(client: client))

        try acceptStreams(for: session, cookie: cookie)
        try session.send(.testStart)
        try session.send(.testRunning)
        session.start()

        // The client ends the test. This is only for clients that don't.
        let settings = session.settings
        let timeLimit = settings.byteLimit > 0 ? Double.infinity : Double(settings.duration + settings.omit + 40)
        while true {
            if cancellation.isCancelled { throw IperfError.cancelled }
            try session.update()
            if session.elapsed > timeLimit { throw IperfError.timedOut }
            denyOtherClients()
            guard let state = try session.readState(timeout: 0.05) else { continue }
            switch state {
            case .testEnd:
                session.endMeasurement()
                try session.send(.exchangeResults)
                try session.readResults()
                try session.sendResults()
                try session.send(.displayResults)
                // Let the client say goodbye. The results are complete, so it doesn't matter if it doesn't.
                _ = try? session.readState(timeout: 5)
                return session.result
            case .clientTerminate:
                throw IperfError.terminated
            default:
                throw IperfError.unexpectedMessage
            }
        }
    }

    /// Reads the client's wishes. They come from the network, so everything is checked.
    private func settings(from json: [String: Any], control: Int32) throws -> IperfSettings {
        var settings = IperfSettings()
        if json.iperfBool("udp") {
            settings.transport = .udp
        } else if !json.iperfBool("tcp") {
            throw IperfError.refused(131) // unknown protocol, e.g. SCTP
        }
        if json.iperfBool("bidirectional") {
            settings.direction = .bidirectional
        } else if json.iperfBool("reverse") {
            settings.direction = .download
        }

        settings.streams = json.iperfInt("parallel") ?? 1
        guard (1...IperfSettings.maxStreams).contains(settings.streams) else { throw IperfError.refused(6) }
        settings.duration = json.iperfInt("time") ?? 10
        guard (0...86400).contains(settings.duration) else { throw IperfError.refused(5) }
        settings.omit = json.iperfInt("omit") ?? 0
        guard (0...600).contains(settings.omit) else { throw IperfError.refused(12) }
        settings.byteLimit = max(0, json.iperfInt("num") ?? 0)
        if settings.duration == 0 && settings.byteLimit == 0 {
            // Without an end (-t 0) or with a number of blocks (-k), the client decides when it's over
            settings.byteLimit = .max
        }
        settings.bitrate = max(0, json.iperfInt("bandwidth") ?? 0)
        settings.window = min(max(0, json.iperfInt("window") ?? 0), 64 * 1024 * 1024)
        settings.segmentSize = min(max(0, json.iperfInt("MSS") ?? 0), 9 * 1024)
        settings.noDelay = json.iperfBool("nodelay")
        settings.wideCounters = json.iperfBool("udp_counters_64bit")

        settings.blockSize = json.iperfInt("len") ?? 0
        switch settings.transport {
        case .tcp:
            if settings.blockSize == 0 { settings.blockSize = IperfProtocol.defaultTCPBlockSize }
            guard (1...IperfProtocol.maxBlockSize).contains(settings.blockSize) else { throw IperfError.refused(7) }
        case .udp:
            if settings.blockSize == 0 { settings.blockSize = IperfSocket.packetSize(for: control) }
            guard (16...IperfProtocol.maxUDPBlockSize).contains(settings.blockSize) else { throw IperfError.refused(20) }
        }
        return settings
    }

    private func acceptStreams(for session: IperfSession, cookie: [UInt8]) throws {
        let settings = session.settings
        var udpListener: Int32 = -1
        defer { if udpListener >= 0 { close(udpListener) } }
        if settings.transport == .udp {
            udpListener = try IperfSocket.listen(port: port, transport: .udp)
        }
        try session.send(.createStreams)

        let count = settings.direction == .bidirectional ? settings.streams * 2 : settings.streams
        var deadline = IperfSocket.now + 15
        while session.streams.count < count {
            if cancellation.isCancelled { throw IperfError.cancelled }
            if IperfSocket.now > deadline { throw IperfError.timedOut }

            let ready = IperfSocket.wait(for: [session.control, udpListener >= 0 ? udpListener : listener], timeout: 0.1)
            if ready.contains(session.control) {
                // The client should be silent now, so it gave up
                let state = try session.readState(timeout: 0)
                throw state == .clientTerminate ? IperfError.terminated : IperfError.unexpectedMessage
            }
            guard !ready.isEmpty else { continue }

            // With both directions, the client opens the streams it sends on first
            let isSender = switch settings.direction {
            case .upload: false
            case .download: true
            case .bidirectional: session.streams.count >= settings.streams
            }
            if settings.transport == .udp {
                guard IperfSocket.acceptUDP(on: udpListener, settings: settings) else { continue }
                let socket = udpListener
                udpListener = -1
                session.addStream(socket: socket, isSender: isSender)
                // Be ready for the next stream before the client gets the answer to this one
                if session.streams.count < count {
                    udpListener = try IperfSocket.listen(port: port, transport: .udp)
                }
                _ = send(socket, IperfProtocol.udpReply, IperfProtocol.udpReply.count, 0)
            } else {
                guard let (socket, _) = IperfSocket.accept(from: listener) else { continue }
                guard let received = try? IperfSocket.read(IperfProtocol.cookieSize, from: socket, timeout: 2, cancellation: cancellation), received == cookie else {
                    deny(socket)
                    continue
                }
                IperfSocket.configure(socket, transport: .tcp, settings: settings)
                session.addStream(socket: socket, isSender: isSender)
            }
            deadline = IperfSocket.now + 15
        }
    }

    private func denyOtherClients() {
        while let (socket, _) = IperfSocket.accept(from: listener) {
            deny(socket)
        }
    }

    private func deny(_ socket: Int32) {
        var state = IperfState.accessDenied.rawValue
        _ = send(socket, &state, 1, 0)
        close(socket)
    }
}
