// NATHost.swift
// Runs the user-mode network (NATStack) on its own thread for an emulator
// that is not in this process: the WebAssembly engine in a web view sends
// the guest's Ethernet frames here and gets the replies back in batches.

import Foundation
#if !os(WASI)

public final class NATHost {
    /// Frames for the guest. Called on the network thread.
    public var onFrames: (([[UInt8]]) -> Void)?
    public var onLog: ((String) -> Void)?

    private let nat = NATStack()
    private let waiter = EventWaiter()
    private let lock = NSLock()
    private var inbox: [[UInt8]] = []
    private var posted: [() -> Void] = []
    private var outbox: [[UInt8]] = []
    private var stopRequested = false
    private var thread: Thread?

    public init(portForwards: [(host: UInt16, guest: UInt16)]) {
        nat.deliver = { [unowned self] frame in self.outbox.append(frame) }
        nat.post = { [unowned self] block in self.enqueue(block) }
        nat.onLog = { [unowned self] s in self.onLog?("net: " + s) }
        for pf in portForwards { nat.addPortForward(hostPort: pf.host, guestPort: pf.guest) }
    }

    public func start() {
        guard thread == nil else { return }
        let t = Thread { [self] in self.run() }
        t.name = "nat"
        t.stackSize = 1 << 20
        thread = t
        t.start()
    }

    /// Frames sent by the guest.
    public func send(_ frames: [[UInt8]]) {
        if frames.isEmpty { return }
        lock.lock()
        inbox += frames
        lock.unlock()
        waiter.wake()
    }

    public func stop() {
        lock.lock()
        stopRequested = true
        lock.unlock()
        waiter.wake()
    }

    private func enqueue(_ block: @escaping () -> Void) {
        lock.lock()
        posted.append(block)
        lock.unlock()
        waiter.wake()
    }

    private func flush() {
        if outbox.isEmpty { return }
        let frames = outbox
        outbox.removeAll()
        onFrames?(frames)
    }

    private func run() {
        while true {
            lock.lock()
            let stop = stopRequested
            let frames = inbox
            let blocks = posted
            inbox.removeAll()
            posted.removeAll()
            lock.unlock()
            if stop { break }
            for f in frames { nat.receiveFromGuest(f) }
            for b in blocks { b() }
            flush()
            nat.poll(timeoutMs: 50, waiter: waiter)
            flush()
        }
        onFrames = nil
    }
}

#endif
