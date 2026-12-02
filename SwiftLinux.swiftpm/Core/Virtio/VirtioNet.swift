// VirtioNet.swift
// virtio-net device connected to the user-mode NAT stack.

import Foundation

/// Where the virtual network card sends and receives Ethernet frames.
public protocol NetworkBackend: AnyObject {
    /// Frames for the guest.
    var deliver: (([UInt8]) -> Void)? { get set }
    /// A frame sent by the guest.
    func receiveFromGuest(_ frame: [UInt8])
}

public final class VirtioNet: VirtioBackend {
    public let deviceID: UInt32 = 1
    public weak var transport: VirtioMMIO?
    let nat: NetworkBackend
    public let mac: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
    private var rxPending: [[UInt8]] = []
    static let headerSize = 12

    public init(nat: NetworkBackend) {
        self.nat = nat
        nat.deliver = { [unowned self] frame in self.deliver(frame) }
    }

    // MAC, STATUS, MTU
    public var deviceFeatures: UInt64 { return 0x10028 }   // MAC(5) | STATUS(16) | MTU(3)
    public var queueMaxSizes: [Int] { return [256, 256] }

    public func configRead(_ offset: Int, _ size: Int) -> UInt64 {
        var cfg = [UInt8](repeating: 0, count: 16)
        for i in 0..<6 { cfg[i] = mac[i] }
        cfg[6] = 1          // status: link up
        cfg[8] = 1          // max_virtqueue_pairs
        cfg[10] = 0xDC; cfg[11] = 0x05  // mtu 1500
        var v: UInt64 = 0
        for i in 0..<size where offset + i < cfg.count { v |= UInt64(cfg[offset + i]) << (8 * UInt64(i)) }
        return v
    }

    public func reset() {
        rxPending.removeAll()
    }

    public func queueNotify(_ q: Int) {
        guard let t = transport else { return }
        if q == 1 {
            let tx = t.queues[1]
            var any = false
            while let chain = tx.pop() {
                let all = tx.readAll(chain)
                tx.push(chain, written: 0)
                any = true
                if all.count > VirtioNet.headerSize {
                    nat.receiveFromGuest(Array(all[VirtioNet.headerSize...]))
                }
            }
            if any { t.notifyUsed(1) }
        }
        flushRX()
    }

    /// Queue a frame for the guest.
    func deliver(_ frame: [UInt8]) {
        if rxPending.count > 2048 { rxPending.removeFirst(rxPending.count - 2048) }
        rxPending.append(frame)
        flushRX()
    }

    func flushRX() {
        guard let t = transport, t.isDriverOK, !rxPending.isEmpty else { return }
        let rx = t.queues[0]
        var any = false
        while !rxPending.isEmpty, let chain = rx.pop() {
            let frame = rxPending.removeFirst()
            var hdr = [UInt8](repeating: 0, count: VirtioNet.headerSize)
            hdr[10] = 1   // num_buffers
            let n = rx.write(chain, hdr + frame)
            rx.push(chain, written: n)
            any = true
        }
        if any { t.notifyUsed(0) }
    }
}
