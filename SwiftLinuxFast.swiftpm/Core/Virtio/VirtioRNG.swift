// VirtioRNG.swift
// virtio-rng: entropy source for the guest.

import Foundation

public final class VirtioRNG: VirtioBackend {
    public let deviceID: UInt32 = 4
    public weak var transport: VirtioMMIO?
    public var deviceFeatures: UInt64 { return 0 }
    public var queueMaxSizes: [Int] { return [64] }
    private var rng = SystemRandomNumberGenerator()

    public init() {}

    public func configRead(_ offset: Int, _ size: Int) -> UInt64 { return 0 }
    public func reset() {}

    public func queueNotify(_ qi: Int) {
        guard let t = transport, qi == 0 else { return }
        let q = t.queues[0]
        var any = false
        while let chain = q.pop() {
            let n = min(chain.writableLength, 4096)
            var bytes = [UInt8](repeating: 0, count: n)
            var i = 0
            while i < n {
                let r = rng.next()
                var j = 0
                while j < 8 && i < n {
                    bytes[i] = UInt8(truncatingIfNeeded: r >> (8 * UInt64(j)))
                    i += 1; j += 1
                }
            }
            let w = q.write(chain, bytes)
            q.push(chain, written: w)
            any = true
        }
        if any { t.notifyUsed(0) }
    }
}
