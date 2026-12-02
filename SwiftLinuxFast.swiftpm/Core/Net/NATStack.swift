// NATStack.swift
// User-mode networking (like QEMU's "slirp"): the guest sees an Ethernet
// segment 10.0.2.0/24 with a gateway at 10.0.2.2 and a DNS server at
// 10.0.2.3. TCP and UDP flows are proxied through host sockets, so no
// special privileges are required (works inside an iOS app sandbox).

import Foundation
#if !os(WASI)

public final class NATStack: NetworkBackend {
    public static let guestIP: UInt32 = 0x0A00_020F      // 10.0.2.15
    public static let gatewayIP: UInt32 = 0x0A00_0202    // 10.0.2.2
    public static let dnsIP: UInt32 = 0x0A00_0203        // 10.0.2.3
    public static let netmask: UInt32 = 0xFFFF_FF00
    static let gatewayMAC: [UInt8] = [0x52, 0x55, 0x0A, 0x00, 0x02, 0x02]
    static let broadcastMAC: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]

    var guestMAC: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]

    /// Deliver an Ethernet frame to the guest.
    public var deliver: (([UInt8]) -> Void)?
    /// Run a closure on the emulator thread (used by async DNS).
    public var post: ((@escaping () -> Void) -> Void)?
    public var onLog: ((String) -> Void)?

    var tcp: [TCPKey: TCPConnection] = [:]
    var udp: [UDPKey: UDPFlow] = [:]
    var listeners: [(fd: Int32, guestPort: UInt16)] = []
    var icmpFD: Int32 = -2
    var icmpPending: [UInt16: (UInt32, UInt16)] = [:]   // our id -> (remote, guest id)
    var ipID: UInt16 = 1
    var lastHousekeeping: UInt64 = 0

    public init() {}

    deinit {
        for c in tcp.values where c.fd >= 0 { close(c.fd) }
        for f in udp.values where f.fd >= 0 { close(f.fd) }
        for l in listeners { close(l.fd) }
        if icmpFD >= 0 { close(icmpFD) }
    }

    public func addPortForward(hostPort: UInt16, guestPort: UInt16) {
        let fd = Sock.tcpListen(hostPort)
        if fd >= 0 {
            listeners.append((fd, guestPort))
        } else {
            onLog?("port forward \(hostPort) -> \(guestPort): cannot listen")
        }
    }

    // MARK: - Helpers

    static func be16(_ b: [UInt8], _ o: Int) -> UInt16 { return (UInt16(b[o]) << 8) | UInt16(b[o + 1]) }
    static func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        return BE.u32(b, o)
    }
    static func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v >> 8); b[o + 1] = UInt8(v & 0xFF) }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v >> 24); b[o + 1] = UInt8((v >> 16) & 0xFF); b[o + 2] = UInt8((v >> 8) & 0xFF); b[o + 3] = UInt8(v & 0xFF)
    }

    static func checksum(_ b: [UInt8], _ start: Int, _ len: Int, initial: UInt32 = 0) -> UInt16 {
        var sum = initial
        var i = start
        let end = start + len
        while i + 1 < end {
            sum &+= (UInt32(b[i]) << 8) | UInt32(b[i + 1])
            i += 2
        }
        if i < end { sum &+= UInt32(b[i]) << 8 }
        while (sum >> 16) != 0 { sum = (sum & 0xFFFF) &+ (sum >> 16) }
        return ~UInt16(sum & 0xFFFF)
    }

    static func pseudoSum(_ src: UInt32, _ dst: UInt32, _ proto: UInt8, _ len: Int) -> UInt32 {
        var s: UInt32 = 0
        s &+= src >> 16; s &+= src & 0xFFFF
        s &+= dst >> 16; s &+= dst & 0xFFFF
        s &+= UInt32(proto)
        s &+= UInt32(len)
        return s
    }

    /// Build Ethernet + IPv4 header around a transport payload and send it to the guest.
    func sendIP(proto: UInt8, src: UInt32, dst: UInt32, payload: [UInt8]) {
        var f = [UInt8](repeating: 0, count: 14 + 20)
        for i in 0..<6 { f[i] = guestMAC[i]; f[6 + i] = NATStack.gatewayMAC[i] }
        f[12] = 0x08; f[13] = 0x00
        f[14] = 0x45
        NATStack.put16(&f, 16, UInt16(20 + payload.count))
        NATStack.put16(&f, 18, ipID); ipID &+= 1
        f[20] = 0x40 // don't fragment
        f[22] = 64
        f[23] = proto
        NATStack.put32(&f, 26, src)
        NATStack.put32(&f, 30, dst)
        NATStack.put16(&f, 24, NATStack.checksum(f, 14, 20))
        f += payload
        deliver?(f)
    }

    func sendUDP(srcIP: UInt32, srcPort: UInt16, dstIP: UInt32, dstPort: UInt16, data: [UInt8]) {
        var u = [UInt8](repeating: 0, count: 8)
        NATStack.put16(&u, 0, srcPort)
        NATStack.put16(&u, 2, dstPort)
        NATStack.put16(&u, 4, UInt16(8 + data.count))
        u += data
        var c = NATStack.checksum(u, 0, u.count, initial: NATStack.pseudoSum(srcIP, dstIP, 17, u.count))
        if c == 0 { c = 0xFFFF }
        NATStack.put16(&u, 6, c)
        sendIP(proto: 17, src: srcIP, dst: dstIP, payload: u)
    }

    // MARK: - Input from the guest

    public func receiveFromGuest(_ f: [UInt8]) {
        guard f.count >= 14 else { return }
        let type = NATStack.be16(f, 12)
        if type == 0x0806 { handleARP(f); return }
        guard type == 0x0800, f.count >= 34 else { return }
        for i in 0..<6 { guestMAC[i] = f[6 + i] }
        let ihl = Int(f[14] & 0x0F) * 4
        let total = Int(NATStack.be16(f, 16))
        guard ihl >= 20, 14 + total <= f.count, total >= ihl else { return }
        let proto = f[23]
        let src = NATStack.be32(f, 26)
        let dst = NATStack.be32(f, 30)
        let flagsFrag = NATStack.be16(f, 20)
        if (flagsFrag & 0x1FFF) != 0 || (flagsFrag & 0x2000) != 0 { return } // fragments unsupported
        let payload = Array(f[(14 + ihl)..<(14 + total)])
        switch proto {
        case 1: handleICMP(src: src, dst: dst, payload)
        case 6: handleTCP(src: src, dst: dst, payload)
        case 17: handleUDP(src: src, dst: dst, payload)
        default: break
        }
    }

    func handleARP(_ f: [UInt8]) {
        guard f.count >= 42, NATStack.be16(f, 20) == 1 else { return }   // request
        let targetIP = NATStack.be32(f, 38)
        let senderIP = NATStack.be32(f, 28)
        for i in 0..<6 { guestMAC[i] = f[22 + i] }
        // Answer for every address in the subnet except the guest's own.
        guard (targetIP & NATStack.netmask) == (NATStack.gatewayIP & NATStack.netmask), targetIP != NATStack.guestIP,
              targetIP != senderIP else { return }
        var r = [UInt8](repeating: 0, count: 42)
        for i in 0..<6 { r[i] = f[22 + i]; r[6 + i] = NATStack.gatewayMAC[i] }
        r[12] = 0x08; r[13] = 0x06
        r[14] = 0; r[15] = 1; r[16] = 0x08; r[17] = 0; r[18] = 6; r[19] = 4
        r[20] = 0; r[21] = 2
        for i in 0..<6 { r[22 + i] = NATStack.gatewayMAC[i] }
        NATStack.put32(&r, 28, targetIP)
        for i in 0..<6 { r[32 + i] = f[22 + i] }
        NATStack.put32(&r, 38, senderIP)
        deliver?(r)
    }

    /// Map a guest-visible destination to a host address.
    func hostAddress(_ ip: UInt32) -> UInt32 {
        if ip == NATStack.gatewayIP { return 0x7F00_0001 }
        return ip
    }

    // MARK: - ICMP

    func handleICMP(src: UInt32, dst: UInt32, _ p: [UInt8]) {
        guard p.count >= 8, p[0] == 8 else { return }
        if dst == NATStack.gatewayIP || dst == NATStack.dnsIP {
            var r = p
            r[0] = 0
            r[2] = 0; r[3] = 0
            NATStack.put16(&r, 2, NATStack.checksum(r, 0, r.count))
            sendIP(proto: 1, src: dst, dst: src, payload: r)
            return
        }
        if icmpFD == -2 { icmpFD = Sock.icmpSocket() }
        guard icmpFD >= 0 else { return }
        let guestID = NATStack.be16(p, 4)
        let ourID = guestID
        icmpPending[ourID] = (dst, guestID)
        _ = Sock.sendTo(icmpFD, p, dst, 0)
    }

    func readICMP() {
        while let (data, from, _) = Sock.recvFrom(icmpFD) {
            var d = data
            // Some systems return the IP header too
            if d.count >= 20 && (d[0] >> 4) == 4 {
                let ihl = Int(d[0] & 0x0F) * 4
                d = Array(d[ihl...])
            }
            guard d.count >= 8, d[0] == 0 else { continue }
            var r = d
            if let (_, gid) = icmpPending[NATStack.be16(d, 4)] {
                NATStack.put16(&r, 4, gid)
            }
            r[2] = 0; r[3] = 0
            NATStack.put16(&r, 2, NATStack.checksum(r, 0, r.count))
            sendIP(proto: 1, src: from, dst: NATStack.guestIP, payload: r)
        }
    }

    // MARK: - UDP

    struct UDPKey: Hashable {
        var guestPort: UInt16
        var remoteIP: UInt32
        var remotePort: UInt16
    }

    final class UDPFlow {
        let fd: Int32
        let key: UDPKey
        var lastUse: UInt64
        init(fd: Int32, key: UDPKey) { self.fd = fd; self.key = key; lastUse = Machine.monotonicNs() }
    }

    func handleUDP(src: UInt32, dst: UInt32, _ p: [UInt8]) {
        guard p.count >= 8 else { return }
        let sport = NATStack.be16(p, 0), dport = NATStack.be16(p, 2)
        let len = min(Int(NATStack.be16(p, 4)), p.count)
        guard len >= 8 else { return }
        let data = Array(p[8..<len])
        if dport == 67 { handleDHCP(data); return }
        if dst == NATStack.dnsIP && dport == 53 { handleDNS(data, guestPort: sport); return }
        let key = UDPKey(guestPort: sport, remoteIP: dst, remotePort: dport)
        var flow = udp[key]
        if flow == nil {
            let fd = Sock.udpSocket()
            if fd < 0 { return }
            flow = UDPFlow(fd: fd, key: key)
            udp[key] = flow
        }
        flow!.lastUse = Machine.monotonicNs()
        _ = Sock.sendTo(flow!.fd, data, hostAddress(dst), dport)
    }

    func readUDP(_ flow: UDPFlow) {
        while let (data, _, _) = Sock.recvFrom(flow.fd) {
            flow.lastUse = Machine.monotonicNs()
            sendUDP(srcIP: flow.key.remoteIP, srcPort: flow.key.remotePort, dstIP: NATStack.guestIP,
                    dstPort: flow.key.guestPort, data: data)
        }
    }

    // MARK: - DHCP

    func handleDHCP(_ d: [UInt8]) {
        guard d.count >= 240, d[0] == 1, NATStack.be32(d, 236) == 0x6382_5363 else { return }
        var msgType: UInt8 = 0
        var i = 240
        while i < d.count {
            let opt = d[i]
            if opt == 255 { break }
            if opt == 0 { i += 1; continue }
            guard i + 1 < d.count else { break }
            let len = Int(d[i + 1])
            if opt == 53 && len >= 1 && i + 2 < d.count { msgType = d[i + 2] }
            i += 2 + len
        }
        let replyType: UInt8
        switch msgType {
        case 1: replyType = 2   // DISCOVER -> OFFER
        case 3: replyType = 5   // REQUEST -> ACK
        default: return
        }
        var r = [UInt8](repeating: 0, count: 240)
        r[0] = 2; r[1] = 1; r[2] = 6
        for k in 4..<8 { r[k] = d[k] }                    // xid
        NATStack.put32(&r, 16, NATStack.guestIP)          // yiaddr
        NATStack.put32(&r, 20, NATStack.gatewayIP)        // siaddr
        for k in 28..<44 { r[k] = d[k] }                  // chaddr
        NATStack.put32(&r, 236, 0x6382_5363)
        func opt(_ code: UInt8, _ v: [UInt8]) { r.append(code); r.append(UInt8(v.count)); r += v }
        func ip(_ v: UInt32) -> [UInt8] { return [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        opt(53, [replyType])
        opt(54, ip(NATStack.gatewayIP))
        opt(51, ip(86400))
        opt(1, ip(NATStack.netmask))
        opt(3, ip(NATStack.gatewayIP))
        opt(6, ip(NATStack.dnsIP))
        opt(26, [0x05, 0xDC])  // MTU 1500
        r.append(255)
        sendUDP(srcIP: NATStack.gatewayIP, srcPort: 67, dstIP: 0xFFFF_FFFF, dstPort: 68, data: r)
    }

    // MARK: - DNS (resolved with the host resolver)

    func handleDNS(_ q: [UInt8], guestPort: UInt16) {
        guard q.count >= 12 else { return }
        let qdcount = NATStack.be16(q, 4)
        guard qdcount >= 1 else { return }
        // Parse the first question
        var i = 12
        var labels = [String]()
        while i < q.count {
            let l = Int(q[i])
            if l == 0 { i += 1; break }
            if (l & 0xC0) != 0 || i + 1 + l > q.count { return }
            labels.append(String(decoding: q[(i + 1)...(i + l)], as: UTF8.self))
            i += 1 + l
        }
        guard i + 4 <= q.count else { return }
        let qtype = NATStack.be16(q, i)
        let qend = i + 4
        let name = labels.joined(separator: ".")
        let question = Array(q[12..<qend])
        let header = Array(q[0..<12])
        let post = self.post
        DispatchQueue.global().async { [weak self] in
            var addrs = [[UInt8]]()
            if qtype == 1 || qtype == 28 {
                var hints = addrinfo()
                hints.ai_family = qtype == 1 ? AF_INET : AF_INET6
                hints.ai_socktype = Sock.stream
                var res: UnsafeMutablePointer<addrinfo>? = nil
                if getaddrinfo(name, nil, &hints, &res) == 0 {
                    var p = res
                    while let ai = p {
                        if qtype == 1, ai.pointee.ai_family == AF_INET, let sa = ai.pointee.ai_addr {
                            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                            let v = UInt32(bigEndian: a)
                            let b = [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
                            if !addrs.contains(b) { addrs.append(b) }
                        } else if qtype == 28, ai.pointee.ai_family == AF_INET6, let sa = ai.pointee.ai_addr {
                            let b: [UInt8] = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                                var a = $0.pointee.sin6_addr
                                return withUnsafeBytes(of: &a) { Array($0) }
                            }
                            if !addrs.contains(b) { addrs.append(b) }
                        }
                        p = ai.pointee.ai_next
                    }
                    freeaddrinfo(res)
                }
            }
            var resp = header
            resp[2] = 0x81 | (header[2] & 0x01)   // QR, RD copied
            resp[3] = addrs.isEmpty && (qtype == 1) ? 0x83 : 0x80  // RA + NXDOMAIN when nothing found
            if qtype != 1 && qtype != 28 { resp[3] = 0x80 }
            NATStack.put16(&resp, 4, 1)
            NATStack.put16(&resp, 6, UInt16(addrs.count))
            NATStack.put16(&resp, 8, 0)
            NATStack.put16(&resp, 10, 0)
            resp += question
            for a in addrs {
                resp += [0xC0, 0x0C]
                resp += [UInt8(qtype >> 8), UInt8(qtype & 0xFF), 0x00, 0x01]
                resp += [0, 0, 0x01, 0x2C]   // TTL 300
                resp += [UInt8(a.count >> 8), UInt8(a.count & 0xFF)]
                resp += a
            }
            post? {
                self?.sendUDP(srcIP: NATStack.dnsIP, srcPort: 53, dstIP: NATStack.guestIP, dstPort: guestPort, data: resp)
            }
        }
    }

    // MARK: - TCP

    struct TCPKey: Hashable {
        var guestPort: UInt16
        var remoteIP: UInt32
        var remotePort: UInt16
    }

    enum TCPState {
        case connecting      // waiting for host connect()
        case synSent         // we sent SYN to the guest (port forward)
        case synAckSent      // waiting for the guest's ACK
        case established
        case closed
    }

    final class TCPConnection {
        let key: TCPKey
        var fd: Int32
        var state: TCPState
        var sndUna: UInt32 = 0       // oldest unacknowledged byte we sent to the guest
        var sndNxt: UInt32 = 0
        var rcvNxt: UInt32 = 0       // next byte expected from the guest
        var guestWindow: UInt32 = 65535
        var guestMSS = 1460
        var toHost = [UInt8]()
        var unacked = [UInt8]()      // data sent to guest not yet acked (starts at sndUna)
        var hostEOF = false
        var finSent = false
        var finAcked = false
        var guestFin = false
        var lastSend: UInt64 = 0
        var lastActivity: UInt64 = Machine.monotonicNs()
        var dupAcks = 0

        init(key: TCPKey, fd: Int32, state: TCPState) {
            self.key = key
            self.fd = fd
            self.state = state
            let isn = UInt32.random(in: 0...UInt32.max)
            sndUna = isn
            sndNxt = isn
        }
    }

    func sendTCP(_ c: TCPConnection, flags: UInt8, seq: UInt32, data: [UInt8] = [], options: [UInt8] = []) {
        let hlen = 20 + options.count
        var t = [UInt8](repeating: 0, count: 20)
        NATStack.put16(&t, 0, c.key.remotePort)
        NATStack.put16(&t, 2, c.key.guestPort)
        NATStack.put32(&t, 4, seq)
        NATStack.put32(&t, 8, (flags & 0x10) != 0 ? c.rcvNxt : 0)
        t[12] = UInt8((hlen / 4) << 4)
        t[13] = flags
        let window = max(0, 262_144 - c.toHost.count)
        NATStack.put16(&t, 14, UInt16(min(window, 65535)))
        t += options
        t += data
        let cs = NATStack.checksum(t, 0, t.count, initial: NATStack.pseudoSum(c.key.remoteIP, NATStack.guestIP, 6, t.count))
        NATStack.put16(&t, 16, cs)
        sendIP(proto: 6, src: c.key.remoteIP, dst: NATStack.guestIP, payload: t)
        c.lastSend = Machine.monotonicNs()
    }

    func sendRST(src: UInt32, sport: UInt16, dport: UInt16, seq: UInt32, ack: UInt32) {
        var t = [UInt8](repeating: 0, count: 20)
        NATStack.put16(&t, 0, sport)
        NATStack.put16(&t, 2, dport)
        NATStack.put32(&t, 4, seq)
        NATStack.put32(&t, 8, ack)
        t[12] = 0x50
        t[13] = 0x14  // RST | ACK
        let cs = NATStack.checksum(t, 0, 20, initial: NATStack.pseudoSum(src, NATStack.guestIP, 6, 20))
        NATStack.put16(&t, 16, cs)
        sendIP(proto: 6, src: src, dst: NATStack.guestIP, payload: t)
    }

    func closeConn(_ c: TCPConnection) {
        if c.fd >= 0 { close(c.fd); c.fd = -1 }
        c.state = .closed
        tcp.removeValue(forKey: c.key)
    }

    func handleTCP(src: UInt32, dst: UInt32, _ p: [UInt8]) {
        guard p.count >= 20 else { return }
        let sport = NATStack.be16(p, 0), dport = NATStack.be16(p, 2)
        let seq = NATStack.be32(p, 4), ack = NATStack.be32(p, 8)
        let off = Int(p[12] >> 4) * 4
        let flags = p[13]
        let window = UInt32(NATStack.be16(p, 14))
        guard off >= 20, off <= p.count else { return }
        let data = Array(p[off...])
        let key = TCPKey(guestPort: sport, remoteIP: dst, remotePort: dport)
        let SYN: UInt8 = 0x02, ACK: UInt8 = 0x10, FIN: UInt8 = 0x01, RST: UInt8 = 0x04

        if (flags & RST) != 0 {
            if let c = tcp[key] { closeConn(c) }
            return
        }
        guard let c = tcp[key] else {
            if (flags & SYN) != 0 && (flags & ACK) == 0 {
                // New outgoing connection
                let fd = Sock.tcpConnect(hostAddress(dst), dport)
                if fd < 0 {
                    sendRST(src: dst, sport: dport, dport: sport, seq: 0, ack: seq &+ 1)
                    return
                }
                let c = TCPConnection(key: key, fd: fd, state: .connecting)
                c.rcvNxt = seq &+ 1
                c.guestWindow = window
                c.guestMSS = parseMSS(p, off) ?? 536
                tcp[key] = c
            } else if (flags & ACK) != 0 {
                sendRST(src: dst, sport: dport, dport: sport, seq: ack, ack: 0)
            }
            return
        }
        c.lastActivity = Machine.monotonicNs()
        c.guestWindow = window

        switch c.state {
        case .connecting:
            return  // guest retransmitted SYN; still waiting for the host
        case .synSent:
            // Port forward: expecting SYN-ACK from the guest
            if (flags & SYN) != 0 && (flags & ACK) != 0 && ack == c.sndNxt {
                c.rcvNxt = seq &+ 1
                c.sndUna = ack
                c.guestMSS = parseMSS(p, off) ?? 536
                c.state = .established
                sendTCP(c, flags: ACK, seq: c.sndNxt)
            }
            return
        case .synAckSent:
            if (flags & ACK) != 0 && ack == c.sndNxt {
                c.sndUna = ack
                c.state = .established
            } else if (flags & SYN) != 0 {
                // retransmitted SYN: resend SYN-ACK
                sendTCP(c, flags: SYN | ACK, seq: c.sndNxt &- 1, options: [2, 4, 0x05, 0xB4])
                return
            }
        case .established:
            break
        case .closed:
            return
        }

        // ACK processing
        if (flags & ACK) != 0 {
            let acked = ack &- c.sndUna
            let outstanding = c.sndNxt &- c.sndUna
            if acked > 0 && acked <= outstanding {
                var dataAcked = Int(acked)
                if c.finSent && ack == c.sndNxt { c.finAcked = true; dataAcked -= 1 }
                dataAcked = min(dataAcked, c.unacked.count)
                if dataAcked > 0 { c.unacked.removeFirst(dataAcked) }
                c.sndUna = ack
                c.dupAcks = 0
            } else if acked == 0 && outstanding > 0 && data.isEmpty {
                c.dupAcks += 1
                if c.dupAcks >= 3 { retransmit(c); c.dupAcks = 0 }
            }
        }

        // Data from the guest
        if !data.isEmpty {
            if seq == c.rcvNxt {
                c.toHost += data
                c.rcvNxt = c.rcvNxt &+ UInt32(data.count)
                flushToHost(c)
                sendTCP(c, flags: ACK, seq: c.sndNxt)
            } else {
                // out of order / duplicate: re-ACK what we have
                sendTCP(c, flags: ACK, seq: c.sndNxt)
            }
        }
        if (flags & FIN) != 0 && seq &+ UInt32(data.count) == c.rcvNxt && !c.guestFin {
            c.guestFin = true
            c.rcvNxt = c.rcvNxt &+ 1
            flushToHost(c)
            if c.toHost.isEmpty && c.fd >= 0 { shutdown(c.fd, Int32(SHUT_WR)) }
            sendTCP(c, flags: ACK, seq: c.sndNxt)
        }
        if c.guestFin && c.finSent && c.finAcked {
            closeConn(c)
            return
        }
        pumpFromHost(c)
    }

    func parseMSS(_ p: [UInt8], _ off: Int) -> Int? {
        var i = 20
        while i < off {
            let kind = p[i]
            if kind == 0 { break }
            if kind == 1 { i += 1; continue }
            guard i + 1 < off else { break }
            let len = Int(p[i + 1])
            if len < 2 { break }
            if kind == 2 && len == 4 && i + 3 < off { return Int(NATStack.be16(p, i + 2)) }
            i += len
        }
        return nil
    }

    func flushToHost(_ c: TCPConnection) {
        guard c.fd >= 0, !c.toHost.isEmpty else { return }
        let n = c.toHost.withUnsafeBytes { send(c.fd, $0.baseAddress, c.toHost.count, Sock.sendFlags) }
        if n > 0 {
            c.toHost.removeFirst(n)
            if c.toHost.isEmpty && c.guestFin { shutdown(c.fd, Int32(SHUT_WR)) }
        } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
            sendRST(src: c.key.remoteIP, sport: c.key.remotePort, dport: c.key.guestPort, seq: c.sndNxt, ack: c.rcvNxt)
            closeConn(c)
        }
    }

    func retransmit(_ c: TCPConnection) {
        guard !c.unacked.isEmpty else {
            if c.finSent && !c.finAcked { sendTCP(c, flags: 0x11, seq: c.sndNxt &- 1) }
            return
        }
        let mss = min(c.guestMSS, 1460)
        let n = min(mss, c.unacked.count)
        sendTCP(c, flags: 0x18, seq: c.sndUna, data: Array(c.unacked[0..<n]))
    }

    /// Read from the host socket and send segments to the guest within its window.
    func pumpFromHost(_ c: TCPConnection) {
        guard c.state == .established, c.fd >= 0 else { return }
        let mss = min(c.guestMSS, 1460)
        var buf = [UInt8](repeating: 0, count: 65536)
        while !c.hostEOF {
            let inFlight = Int(c.sndNxt &- c.sndUna)
            let room = Int(c.guestWindow) - inFlight
            if room <= 0 || c.unacked.count > 512 * 1024 { break }
            let want = min(room, buf.count, mss * 16)
            let n = buf.withUnsafeMutableBytes { recv(c.fd, $0.baseAddress, want, 0) }
            if n > 0 {
                var o = 0
                while o < n {
                    let len = min(mss, n - o)
                    let seg = Array(buf[o..<(o + len)])
                    sendTCP(c, flags: 0x18, seq: c.sndNxt, data: seg)
                    c.unacked += seg
                    c.sndNxt = c.sndNxt &+ UInt32(len)
                    o += len
                }
            } else if n == 0 {
                c.hostEOF = true
            } else {
                if errno != EAGAIN && errno != EWOULDBLOCK {
                    sendRST(src: c.key.remoteIP, sport: c.key.remotePort, dport: c.key.guestPort, seq: c.sndNxt, ack: c.rcvNxt)
                    closeConn(c)
                    return
                }
                break
            }
        }
        if c.hostEOF && !c.finSent && c.unacked.isEmpty {
            sendTCP(c, flags: 0x11, seq: c.sndNxt)   // FIN | ACK
            c.sndNxt = c.sndNxt &+ 1
            c.finSent = true
        }
    }

    func acceptForward(_ fd: Int32, guestPort: UInt16) {
        while true {
            let cfd = accept(fd, nil, nil)
            if cfd < 0 { break }
            Sock.setNonBlocking(cfd)
            let port = UInt16.random(in: 40000...60000)
            let key = TCPKey(guestPort: guestPort, remoteIP: NATStack.gatewayIP, remotePort: port)
            let c = TCPConnection(key: key, fd: cfd, state: .synSent)
            tcp[key] = c
            sendTCP(c, flags: 0x02, seq: c.sndNxt, options: [2, 4, 0x05, 0xB4])
            c.sndNxt = c.sndNxt &+ 1
        }
    }

    // MARK: - Polling

    /// Service sockets. When `waiter` is given, sleep up to `timeoutMs` waiting for activity.
    /// Host sockets the stack is waiting on (for an external poll; call with
    /// the device lock held, then call `poll(timeoutMs: 0, waiter: nil)`).
    public func waitDescriptors() -> [pollfd] {
        var fds = [pollfd]()
        for c in tcp.values where c.fd >= 0 {
            var ev: Int16 = 0
            if c.state == .connecting || !c.toHost.isEmpty { ev |= Int16(POLLOUT) }
            if c.state == .established && !c.hostEOF && Int(c.sndNxt &- c.sndUna) < Int(c.guestWindow) { ev |= Int16(POLLIN) }
            if ev == 0 { continue }
            fds.append(pollfd(fd: c.fd, events: ev, revents: 0))
        }
        for f in udp.values { fds.append(pollfd(fd: f.fd, events: Int16(POLLIN), revents: 0)) }
        for l in listeners { fds.append(pollfd(fd: l.fd, events: Int16(POLLIN), revents: 0)) }
        if icmpFD >= 0 { fds.append(pollfd(fd: icmpFD, events: Int16(POLLIN), revents: 0)) }
        return fds
    }

    public func poll(timeoutMs: Int32, waiter: EventWaiter?) {
        var fds = [pollfd]()
        var owners = [AnyObject?]()
        var kinds = [Int]()   // 0 tcp, 1 udp, 2 listener, 3 icmp
        for c in tcp.values where c.fd >= 0 {
            var ev: Int16 = 0
            if c.state == .connecting || !c.toHost.isEmpty { ev |= Int16(POLLOUT) }
            if c.state == .established && !c.hostEOF && Int(c.sndNxt &- c.sndUna) < Int(c.guestWindow) { ev |= Int16(POLLIN) }
            if ev == 0 { continue }
            fds.append(pollfd(fd: c.fd, events: ev, revents: 0)); owners.append(c); kinds.append(0)
        }
        for f in udp.values {
            fds.append(pollfd(fd: f.fd, events: Int16(POLLIN), revents: 0)); owners.append(f); kinds.append(1)
        }
        for (i, l) in listeners.enumerated() {
            fds.append(pollfd(fd: l.fd, events: Int16(POLLIN), revents: 0)); owners.append(nil); kinds.append(2 + 100 * i)
        }
        if icmpFD >= 0 {
            fds.append(pollfd(fd: icmpFD, events: Int16(POLLIN), revents: 0)); owners.append(nil); kinds.append(3)
        }
        var results: [pollfd]
        if let w = waiter {
            results = w.wait(timeoutMs: timeoutMs, extra: fds)
        } else {
            if fds.isEmpty { housekeeping(); return }
            results = fds
            _ = results.withUnsafeMutableBufferPointer { sysPoll($0.baseAddress!, $0.count, 0) }
        }
        for (i, r) in results.enumerated() where r.revents != 0 {
            let kind = kinds[i]
            if kind == 0, let c = owners[i] as? TCPConnection {
                if c.state == .connecting {
                    let err = Sock.socketError(c.fd)
                    if err != 0 || (r.revents & Int16(POLLERR | POLLHUP)) != 0 && (r.revents & Int16(POLLOUT)) == 0 {
                        sendRST(src: c.key.remoteIP, sport: c.key.remotePort, dport: c.key.guestPort, seq: 0, ack: c.rcvNxt)
                        closeConn(c)
                        continue
                    }
                    if (r.revents & Int16(POLLOUT)) != 0 {
                        c.state = .synAckSent
                        sendTCP(c, flags: 0x12, seq: c.sndNxt, options: [2, 4, 0x05, 0xB4])
                        c.sndNxt = c.sndNxt &+ 1
                    }
                    continue
                }
                if (r.revents & Int16(POLLOUT)) != 0 { flushToHost(c) }
                if (r.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 { pumpFromHost(c) }
            } else if kind == 1, let f = owners[i] as? UDPFlow {
                readUDP(f)
            } else if kind >= 2 && kind % 100 == 2 {
                let l = listeners[kind / 100]
                acceptForward(l.fd, guestPort: l.guestPort)
            } else if kind == 3 {
                readICMP()
            }
        }
        housekeeping()
    }

    func housekeeping() {
        let now = Machine.monotonicNs()
        if now - lastHousekeeping < 500_000_000 { return }
        lastHousekeeping = now
        for (k, f) in udp where now - f.lastUse > 120_000_000_000 {
            close(f.fd)
            udp.removeValue(forKey: k)
        }
        for c in Array(tcp.values) {
            // Retransmit unacknowledged data after a second of silence.
            if c.state == .established && (!c.unacked.isEmpty || (c.finSent && !c.finAcked)) && now - c.lastSend > 1_000_000_000 {
                retransmit(c)
            }
            if c.state == .synAckSent && now - c.lastSend > 1_000_000_000 {
                sendTCP(c, flags: 0x12, seq: c.sndNxt &- 1, options: [2, 4, 0x05, 0xB4])
            }
            if now - c.lastActivity > 3600_000_000_000 { closeConn(c) }
        }
    }
}

#endif // !os(WASI)
