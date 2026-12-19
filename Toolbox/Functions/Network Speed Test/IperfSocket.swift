//
//  IperfSocket.swift
//  Toolbox
//
//  Small wrappers around BSD sockets. iperf3 needs control over buffer and segment sizes that URLSession doesn't offer.
//

import Foundation

enum IperfSocket {
    /// Seconds on a clock that never jumps.
    static var now: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 }

    struct Address {
        var storage: sockaddr_storage
        var length: socklen_t

        var family: Int32 { Int32(storage.ss_family) }

        func withPointer<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
            withUnsafePointer(to: storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
            }
        }

        /// The IP address as text.
        var description: String {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let error = withPointer { getnameinfo($0, $1, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) }
            guard error == 0 else { return "" }
            let text = String(cString: host)
            // How a dual-stack socket shows IPv4 addresses
            return text.hasPrefix("::ffff:") ? String(text.dropFirst(7)) : text
        }
    }

    // MARK: Client

    static func resolve(host: String, port: Int, ipVersion: IperfSettings.IPVersion) throws -> [Address] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        switch ipVersion {
        case .automatic: hints.ai_family = AF_UNSPEC
        case .v4: hints.ai_family = AF_INET
        case .v6: hints.ai_family = AF_INET6
        }
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else { throw IperfError.hostNotFound }
        defer { freeaddrinfo(list) }
        return sequence(first: first, next: { $0.pointee.ai_next }).compactMap { info in
            guard let source = info.pointee.ai_addr else { return nil }
            var storage = sockaddr_storage()
            memcpy(&storage, source, Int(info.pointee.ai_addrlen))
            return Address(storage: storage, length: info.pointee.ai_addrlen)
        }
    }

    /// Opens a connection. For UDP this only fixes the address to talk to.
    /// `settings` is nil for the control connection, which always uses the system's buffer sizes.
    static func connect(to address: Address, transport: IperfSettings.Transport, settings: IperfSettings?, timeout: Double, cancellation: IperfCancellation) throws -> Int32 {
        let socket = Darwin.socket(address.family, transport == .tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
        guard socket >= 0 else { throw IperfError.connectionFailed(errno) }
        do {
            configure(socket, transport: transport, settings: settings)
            // Non-blocking while connecting, to be able to cancel it
            let flags = fcntl(socket, F_GETFL)
            _ = fcntl(socket, F_SETFL, flags | O_NONBLOCK)
            if address.withPointer({ Darwin.connect(socket, $0, $1) }) != 0 {
                guard errno == EINPROGRESS else { throw IperfError.connectionFailed(errno) }
                let deadline = now + timeout
                while true {
                    if cancellation.isCancelled { throw IperfError.cancelled }
                    var descriptor = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                    if poll(&descriptor, 1, 100) > 0 { break }
                    if now > deadline { throw IperfError.connectionFailed(ETIMEDOUT) }
                }
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length)
                guard error == 0 else { throw IperfError.connectionFailed(error) }
            }
            _ = fcntl(socket, F_SETFL, flags)
            return socket
        } catch {
            close(socket)
            throw error
        }
    }

    // MARK: Server

    /// Opens the port for IPv4 and IPv6.
    static func listen(port: Int, transport: IperfSettings.Transport) throws -> Int32 {
        let socket = Darwin.socket(AF_INET6, transport == .tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
        guard socket >= 0 else { throw IperfError.listenFailed(errno) }
        set(SOL_SOCKET, SO_REUSEADDR, to: 1, on: socket)
        if transport == .udp {
            // Every UDP stream gets its own socket on the same port
            set(SOL_SOCKET, SO_REUSEPORT, to: 1, on: socket)
        }
        set(IPPROTO_IPV6, IPV6_V6ONLY, to: 0, on: socket)

        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(port).bigEndian
        address.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0, transport == .udp || Darwin.listen(socket, 16) == 0 else {
            let error = errno
            close(socket)
            throw IperfError.listenFailed(error)
        }
        // A client can vanish between poll and accept, that must not block the server
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
        return socket
    }

    static func accept(from listener: Int32) -> (socket: Int32, address: Address)? {
        var address = Address(storage: sockaddr_storage(), length: socklen_t(MemoryLayout<sockaddr_storage>.size))
        let socket = withUnsafeMutablePointer(to: &address.storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &address.length) }
        }
        guard socket >= 0 else { return nil }
        // Accepted sockets inherit this from the listener
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) & ~O_NONBLOCK)
        set(SOL_SOCKET, SO_NOSIGPIPE, to: 1, on: socket)
        return (socket, address)
    }

    /// Turns a listening UDP socket into one that only talks to the client that said hello. Returns false if there was no hello.
    static func acceptUDP(on listener: Int32, settings: IperfSettings) -> Bool {
        var address = Address(storage: sockaddr_storage(), length: socklen_t(MemoryLayout<sockaddr_storage>.size))
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = withUnsafeMutablePointer(to: &address.storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(listener, &buffer, buffer.count, 0, $0, &address.length) }
        }
        // The content isn't checked because it differs between iperf versions
        guard count == 4, address.withPointer({ Darwin.connect(listener, $0, $1) }) == 0 else { return false }
        _ = fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) & ~O_NONBLOCK)
        configure(listener, transport: .udp, settings: settings)
        return true
    }

    // MARK: Options

    static func configure(_ socket: Int32, transport: IperfSettings.Transport, settings: IperfSettings?) {
        // Without this, writing to a closed connection would end the app
        set(SOL_SOCKET, SO_NOSIGPIPE, to: 1, on: socket)
        guard let settings else {
            set(IPPROTO_TCP, TCP_NODELAY, to: 1, on: socket)
            return
        }
        if settings.window > 0 {
            set(SOL_SOCKET, SO_SNDBUF, to: Int32(clamping: settings.window), on: socket)
            set(SOL_SOCKET, SO_RCVBUF, to: Int32(clamping: settings.window), on: socket)
        } else if transport == .udp {
            // The system's default is too small for fast networks, it would lose packets on this device
            set(SOL_SOCKET, SO_SNDBUF, to: 256 * 1024, on: socket)
            set(SOL_SOCKET, SO_RCVBUF, to: 2 * 1024 * 1024, on: socket)
        }
        if transport == .tcp {
            if settings.segmentSize > 0 { set(IPPROTO_TCP, TCP_MAXSEG, to: Int32(clamping: settings.segmentSize), on: socket) }
            if settings.noDelay { set(IPPROTO_TCP, TCP_NODELAY, to: 1, on: socket) }
        }
    }

    static func setTimeouts(of socket: Int32, seconds: Double) {
        var time = timeval(tv_sec: Int(seconds), tv_usec: Int32(seconds.truncatingRemainder(dividingBy: 1) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &time, size)
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &time, size)
    }

    private static func set(_ level: Int32, _ option: Int32, to value: Int32, on socket: Int32) {
        var value = value
        setsockopt(socket, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    static func retransmits(of socket: Int32) -> Int? {
        var info = tcp_connection_info()
        var length = socklen_t(MemoryLayout<tcp_connection_info>.size)
        guard getsockopt(socket, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &length) == 0 else { return nil }
        return Int(info.tcpi_txretransmitpackets)
    }

    /// The largest UDP packet that fits into one network packet on the way of this TCP connection.
    static func packetSize(for control: Int32) -> Int {
        var size: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(control, IPPROTO_TCP, TCP_MAXSEG, &size, &length) == 0, size >= 512 else { return IperfProtocol.defaultUDPBlockSize }
        return min(Int(size), IperfProtocol.defaultUDPBlockSize)
    }

    // MARK: Reading and writing

    /// Waits up to `timeout` seconds and returns the sockets that have something to read.
    static func wait(for sockets: [Int32], timeout: Double) -> [Int32] {
        var descriptors = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        guard poll(&descriptors, nfds_t(descriptors.count), Int32(timeout * 1000)) > 0 else { return [] }
        return descriptors.filter { $0.revents != 0 }.map(\.fd)
    }

    static func read(_ count: Int, from socket: Int32, timeout: Double, cancellation: IperfCancellation) throws -> [UInt8] {
        var result: [UInt8] = []
        let deadline = now + timeout
        while result.count < count {
            if cancellation.isCancelled { throw IperfError.cancelled }
            if now > deadline { throw IperfError.timedOut }
            guard !wait(for: [socket], timeout: 0.1).isEmpty else { continue }
            var buffer = [UInt8](repeating: 0, count: min(count - result.count, 64 * 1024))
            let received = recv(socket, &buffer, buffer.count, 0)
            if received > 0 {
                result += buffer[..<received]
            } else if received == 0 || (errno != EAGAIN && errno != EINTR) {
                throw IperfError.connectionClosed
            }
        }
        return result
    }

    static func write(_ bytes: [UInt8], to socket: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { send(socket, $0.baseAddress! + offset, $0.count - offset, 0) }
            if sent > 0 {
                offset += sent
            } else if errno == EAGAIN {
                // The send timeout set with setTimeouts is over
                throw IperfError.timedOut
            } else if errno != EINTR {
                throw IperfError.connectionClosed
            }
        }
    }
}
