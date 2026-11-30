// VirtioInput.swift (placeholder)
import Foundation
public final class VirtioInput: VirtioBackend {
    public enum Kind { case keyboard, tablet }
    public let deviceID: UInt32 = 18
    public weak var transport: VirtioMMIO?
    let kind: Kind
    public init(kind: Kind) { self.kind = kind }
    public var deviceFeatures: UInt64 { return 0 }
    public var queueMaxSizes: [Int] { return [64, 64] }
    public func configRead(_ offset: Int, _ size: Int) -> UInt64 { return 0 }
    public func reset() {}
    public func queueNotify(_ q: Int) {}
}
