// VirtioNet.swift (placeholder, replaced below)
import Foundation
public final class VirtioNet: VirtioBackend {
    public let deviceID: UInt32 = 1
    public weak var transport: VirtioMMIO?
    let nat: NATStack
    public init(nat: NATStack) { self.nat = nat }
    public var deviceFeatures: UInt64 { return 1 << 5 }
    public var queueMaxSizes: [Int] { return [256, 256] }
    public func configRead(_ offset: Int, _ size: Int) -> UInt64 { return 0 }
    public func reset() {}
    public func queueNotify(_ q: Int) {}
}
