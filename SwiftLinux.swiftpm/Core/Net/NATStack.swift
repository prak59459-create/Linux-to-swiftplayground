// NATStack.swift (placeholder)
import Foundation
public final class NATStack {
    public init() {}
    public func addPortForward(hostPort: UInt16, guestPort: UInt16) {}
    public func poll(timeoutMs: Int32, waiter: EventWaiter?) { waiter?.wait(timeoutMs: timeoutMs, extra: nil) }
}
