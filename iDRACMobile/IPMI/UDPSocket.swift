import Darwin
import Foundation

/// Failures from the native IPMI client. `IDRACClient` turns these into `IDRACError`s
/// worded like ipmitool's messages, so the shared error hints still apply.
enum IPMIFailure: Error {
    /// Host name lookup failed.
    case resolve(host: String)
    /// No response before the deadline.
    case timeout
    /// A socket call failed.
    case network(String)
    /// The RMCP+ session couldn't be opened (bad credentials, privilege, cipher suite…).
    case session(String)
    /// The iDRAC answered a command with a non-zero completion code.
    case completion(code: UInt8, netFn: UInt8, command: UInt8)
    /// The iDRAC sent something this client couldn't make sense of.
    case malformed(String)
}

/// A connected UDP socket with deadline-based receive. Used only from one thread at a time.
final class UDPSocket {
    private var fd: Int32 = -1

    init(host: String, port: UInt16) throws {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else {
            throw IPMIFailure.resolve(host: host)
        }
        defer { freeaddrinfo(result) }

        var lastError = "no usable address"
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let info = candidate {
            let socketFD = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if socketFD >= 0 {
                // iOS can defunct sockets (suspension, network changes, local network
                // permission). Without this, the next send raises SIGPIPE and kills the app.
                var on: Int32 = 1
                setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                if connect(socketFD, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    fd = socketFD
                    break
                }
                lastError = String(cString: strerror(errno))
                close(socketFD)
            } else {
                lastError = String(cString: strerror(errno))
            }
            candidate = info.pointee.ai_next
        }
        guard fd >= 0 else { throw IPMIFailure.network("Couldn't connect to \(host): \(lastError)") }
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    func send(_ bytes: [UInt8]) throws {
        let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == bytes.count else {
            throw IPMIFailure.network("Send failed: \(String(cString: strerror(errno)))")
        }
    }

    /// Waits for one datagram until `deadline`. Returns nil on timeout.
    func receive(until deadline: Date) throws -> [UInt8]? {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up)))
            if ready == 0 { return nil }
            if ready < 0 {
                if errno == EINTR { continue }
                throw IPMIFailure.network("poll failed: \(String(cString: strerror(errno)))")
            }
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                // ECONNREFUSED here means an ICMP port-unreachable: nothing listens on UDP 623.
                throw IPMIFailure.network("Receive failed: \(String(cString: strerror(errno)))")
            }
            return Array(buffer.prefix(count))
        }
    }
}
