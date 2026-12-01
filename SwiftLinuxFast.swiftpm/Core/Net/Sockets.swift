// Sockets.swift
// Small portability layer over BSD sockets (Linux Glibc and Darwin).

import Foundation
#if !os(WASI)
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// poll(2) under a name that methods called `poll` cannot shadow.
func sysPoll(_ fds: UnsafeMutablePointer<pollfd>, _ n: Int, _ timeout: Int32) -> Int32 {
    return poll(fds, nfds_t(n), timeout)
}

enum Sock {
    #if os(Linux)
    static let stream = Int32(SOCK_STREAM.rawValue)
    static let dgram = Int32(SOCK_DGRAM.rawValue)
    static let sendFlags = Int32(MSG_NOSIGNAL)
    #else
    static let stream = SOCK_STREAM
    static let dgram = SOCK_DGRAM
    static let sendFlags: Int32 = 0
    #endif

    static func makeAddr(_ ip: UInt32, _ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        #if !os(Linux)
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = ip.bigEndian
        return a
    }

    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        #if !os(Linux)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// Start a non-blocking TCP connect. Returns fd or -1.
    static func tcpConnect(_ ip: UInt32, _ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, stream, 0)
        if fd < 0 { return -1 }
        setNonBlocking(fd)
        var one: Int32 = 1
        _ = setsockopt(fd, Int32(IPPROTO_TCP), 1 /* TCP_NODELAY */, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = makeAddr(ip, port)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r < 0 && errno != EINPROGRESS {
            close(fd)
            return -1
        }
        return fd
    }

    static func tcpListen(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, stream, 0)
        if fd < 0 { return -1 }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = makeAddr(0x7F00_0001, port)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r < 0 || listen(fd, 16) < 0 { close(fd); return -1 }
        setNonBlocking(fd)
        return fd
    }

    static func udpSocket() -> Int32 {
        let fd = socket(AF_INET, dgram, 0)
        if fd < 0 { return -1 }
        setNonBlocking(fd)
        return fd
    }

    static func icmpSocket() -> Int32 {
        let fd = socket(AF_INET, dgram, Int32(IPPROTO_ICMP))
        if fd < 0 { return -1 }
        setNonBlocking(fd)
        return fd
    }

    static func sendTo(_ fd: Int32, _ data: [UInt8], _ ip: UInt32, _ port: UInt16) -> Int {
        var addr = makeAddr(ip, port)
        return data.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, data.count, sendFlags, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Receive a datagram: returns (bytes, source ip, source port).
    static func recvFrom(_ fd: Int32, max: Int = 65536) -> ([UInt8], UInt32, UInt16)? {
        var buf = [UInt8](repeating: 0, count: max)
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { b in
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, max, 0, $0, &len) }
            }
        }
        if n < 0 { return nil }
        return (Array(buf[0..<n]), UInt32(bigEndian: addr.sin_addr.s_addr), UInt16(bigEndian: addr.sin_port))
    }

    static func socketError(_ fd: Int32) -> Int32 {
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) < 0 { return errno }
        return err
    }
}

#endif // !os(WASI)
