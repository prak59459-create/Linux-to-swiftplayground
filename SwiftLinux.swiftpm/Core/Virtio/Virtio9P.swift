// Virtio9P.swift (placeholder)
import Foundation
public final class Virtio9P: VirtioBackend {
    public let deviceID: UInt32 = 9
    public weak var transport: VirtioMMIO?
    public init(rootPath: String, tag: String) {}
    public var deviceFeatures: UInt64 { return 1 }
    public var queueMaxSizes: [Int] { return [128] }
    public func configRead(_ offset: Int, _ size: Int) -> UInt64 { return 0 }
    public func reset() {}
    public func queueNotify(_ q: Int) {}
}
