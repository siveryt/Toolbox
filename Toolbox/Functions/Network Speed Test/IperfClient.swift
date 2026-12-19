//
//  IperfClient.swift
//  Toolbox
//
//  Runs a test against an iperf3 server.
//

import Foundation

enum IperfClient {
    /// Runs a whole test and blocks until it's over, so call it on its own thread.
    static func run(host: String, port: Int, settings: IperfSettings, cancellation: IperfCancellation, onSample: @escaping (IperfSample) -> Void) throws -> IperfResult {
        let addresses = try IperfSocket.resolve(host: host, port: port, ipVersion: settings.ipVersion)
        if cancellation.isCancelled { throw IperfError.cancelled }
        let (control, address) = try connect(to: addresses, cancellation: cancellation)
        IperfSocket.setTimeouts(of: control, seconds: 5)

        var settings = settings
        if settings.blockSize == 0 {
            settings.blockSize = settings.transport == .tcp ? IperfProtocol.defaultTCPBlockSize : IperfSocket.packetSize(for: control)
        }
        let session = IperfSession(control: control, settings: settings, cancellation: cancellation, onSample: onSample)
        defer { session.close() }

        do {
            return try run(session, address: address, cancellation: cancellation)
        } catch IperfError.cancelled {
            try? session.send(.clientTerminate)
            throw IperfError.cancelled
        }
    }

    /// Tries all addresses of the host, e.g. IPv4 if IPv6 doesn't work.
    private static func connect(to addresses: [IperfSocket.Address], cancellation: IperfCancellation) throws -> (Int32, IperfSocket.Address) {
        var firstError = IperfError.hostNotFound
        for (index, address) in addresses.enumerated() {
            do {
                return (try IperfSocket.connect(to: address, transport: .tcp, settings: nil, timeout: 5, cancellation: cancellation), address)
            } catch let error as IperfError {
                if error == .cancelled { throw error }
                if index == 0 { firstError = error }
            }
        }
        throw firstError
    }

    private static func run(_ session: IperfSession, address: IperfSocket.Address, cancellation: IperfCancellation) throws -> IperfResult {
        let settings = session.settings
        let cookie = IperfProtocol.makeCookie()
        try IperfSocket.write(cookie, to: session.control)

        var isRunning = false
        var lastMessage = IperfSocket.now
        while true {
            if cancellation.isCancelled { throw IperfError.cancelled }

            if isRunning {
                try session.update()
                let isOver = settings.byteLimit > 0
                    ? session.bytesTransferred >= settings.byteLimit
                    : session.elapsed >= Double(settings.duration + settings.omit)
                if isOver && !session.isOmitting {
                    isRunning = false
                    session.endMeasurement()
                    try session.send(.testEnd)
                    lastMessage = IperfSocket.now
                }
            } else if IperfSocket.now - lastMessage > 15 {
                throw IperfError.timedOut
            }

            guard let state = try session.readState(timeout: settings.byteLimit > 0 ? 0.01 : 0.05) else { continue }
            lastMessage = IperfSocket.now
            switch state {
            case .parameterExchange:
                try session.send(json: parameters(for: settings))
            case .createStreams:
                // With both directions, the server expects the streams it receives first
                if settings.direction != .download {
                    try openStreams(isSender: true, in: session, address: address, cookie: cookie, cancellation: cancellation)
                }
                if settings.direction != .upload {
                    try openStreams(isSender: false, in: session, address: address, cookie: cookie, cancellation: cancellation)
                }
                lastMessage = IperfSocket.now
            case .testStart:
                break
            case .testRunning:
                session.start()
                isRunning = true
            case .exchangeResults:
                session.endMeasurement()
                try session.sendResults()
                try session.readResults()
            case .displayResults:
                try? session.send(.done)
                return session.result
            case .accessDenied:
                throw IperfError.busy
            case .serverTerminate:
                throw IperfError.terminated
            case .serverError:
                let code = Int32(bitPattern: try session.readNumber())
                throw IperfError.refused(code)
            default:
                throw IperfError.unexpectedMessage
            }
        }
    }

    private static func parameters(for settings: IperfSettings) -> [String: Any] {
        var json: [String: Any] = [
            settings.transport.rawValue: true,
            "omit": settings.omit,
            "time": settings.byteLimit > 0 ? 0 : settings.duration,
            "num": settings.byteLimit,
            "blockcount": 0,
            "parallel": settings.streams,
            "len": settings.blockSize,
            "pacing_timer": 1000,
            "client_version": "3.21",
        ]
        if settings.direction == .download { json["reverse"] = true }
        if settings.direction == .bidirectional { json["bidirectional"] = true }
        if settings.bitrate > 0 { json["bandwidth"] = settings.bitrate }
        if settings.window > 0 { json["window"] = settings.window }
        if settings.transport == .tcp && settings.noDelay { json["nodelay"] = true }
        return json
    }

    private static func openStreams(isSender: Bool, in session: IperfSession, address: IperfSocket.Address, cookie: [UInt8], cancellation: IperfCancellation) throws {
        for _ in 0..<session.settings.streams {
            let socket = try IperfSocket.connect(to: address, transport: session.settings.transport, settings: session.settings, timeout: 10, cancellation: cancellation)
            do {
                switch session.settings.transport {
                case .tcp: try IperfSocket.write(cookie, to: socket)
                case .udp: try greet(socket, cancellation: cancellation)
                }
            } catch {
                Darwin.close(socket)
                throw error
            }
            session.addStream(socket: socket, isSender: isSender)
        }
    }

    /// UDP has no connections, so the client says hello and waits for an answer.
    private static func greet(_ socket: Int32, cancellation: IperfCancellation) throws {
        for _ in 0..<5 {
            _ = send(socket, IperfProtocol.udpHello, IperfProtocol.udpHello.count, 0)
            let deadline = IperfSocket.now + 1
            while IperfSocket.now < deadline {
                if cancellation.isCancelled { throw IperfError.cancelled }
                guard !IperfSocket.wait(for: [socket], timeout: 0.1).isEmpty else { continue }
                var buffer = [UInt8](repeating: 0, count: 64)
                let count = recv(socket, &buffer, buffer.count, 0)
                if count < 0 && errno == ECONNREFUSED { throw IperfError.connectionFailed(ECONNREFUSED) }
                if count == 4, [IperfProtocol.udpReply, IperfProtocol.udpLegacyReply].contains(Array(buffer[..<4])) { return }
            }
        }
        throw IperfError.timedOut
    }
}
