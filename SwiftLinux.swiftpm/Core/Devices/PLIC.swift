// PLIC.swift
// SiFive-compatible Platform-Level Interrupt Controller.
// Context 2h = hart h M-mode, context 2h+1 = hart h S-mode.

import Foundation

public final class PLIC: MMIODevice {
    public static let numSources = 96
    public let contexts: Int

    private var priority = [UInt32](repeating: 0, count: PLIC.numSources)
    private var level = [Bool](repeating: false, count: PLIC.numSources)
    private var pending = [Bool](repeating: false, count: PLIC.numSources)
    private var claimed = [Bool](repeating: false, count: PLIC.numSources)
    private var enable: [[UInt32]]
    private var threshold: [UInt32]

    /// Called with (context, level) when a context's external interrupt line changes.
    public var output: ((Int, Bool) -> Void)?
    private var outLevel: [Bool]

    public init(contexts: Int = 2) {
        self.contexts = contexts
        threshold = [UInt32](repeating: 0, count: contexts)
        outLevel = [Bool](repeating: false, count: contexts)
        enable = [[UInt32]](repeating: [UInt32](repeating: 0, count: PLIC.numSources / 32), count: contexts)
    }

    public func reset() {
        for i in 0..<PLIC.numSources {
            priority[i] = 0; pending[i] = level[i]; claimed[i] = false
        }
        for c in 0..<contexts {
            for w in 0..<enable[c].count { enable[c][w] = 0 }
            threshold[c] = 0
        }
        update()
    }

    /// Device interrupt line (level triggered).
    public func setIRQ(_ src: Int, _ on: Bool) {
        guard src > 0 && src < PLIC.numSources else { return }
        if level[src] == on { return }
        level[src] = on
        if on && !claimed[src] { pending[src] = true }
        if !on { pending[src] = false }
        update()
    }

    private func isEnabled(_ ctx: Int, _ src: Int) -> Bool {
        return (enable[ctx][src >> 5] >> UInt32(src & 31)) & 1 != 0
    }

    private func best(_ ctx: Int) -> Int {
        var bestSrc = 0
        var bestPrio: UInt32 = 0
        for src in 1..<PLIC.numSources where pending[src] && !claimed[src] && isEnabled(ctx, src) {
            let p = priority[src]
            if p > bestPrio && p > threshold[ctx] {
                bestPrio = p
                bestSrc = src
            }
        }
        return bestSrc
    }

    private func update() {
        for c in 0..<contexts {
            let on = best(c) != 0
            if on != outLevel[c] {
                outLevel[c] = on
                output?(c, on)
            }
        }
    }

    public func mmioRead(_ offset: UInt64, _ size: Int) -> UInt64 {
        let off = Int(offset)
        if off < 0x1000 {
            let src = off / 4
            return src < PLIC.numSources ? UInt64(priority[src]) : 0
        }
        if off >= 0x1000 && off < 0x1080 {
            let word = (off - 0x1000) / 4
            var v: UInt32 = 0
            for b in 0..<32 {
                let src = word * 32 + b
                if src < PLIC.numSources && pending[src] { v |= 1 << UInt32(b) }
            }
            return UInt64(v)
        }
        if off >= 0x2000 && off < 0x2000 + 0x80 * contexts {
            let ctx = (off - 0x2000) / 0x80
            let word = ((off - 0x2000) % 0x80) / 4
            return word < enable[ctx].count ? UInt64(enable[ctx][word]) : 0
        }
        if off >= 0x20_0000 && off < 0x20_0000 + 0x1000 * contexts {
            let ctx = (off - 0x20_0000) / 0x1000
            let reg = (off - 0x20_0000) % 0x1000
            if reg == 0 { return UInt64(threshold[ctx]) }
            if reg == 4 {
                let src = best(ctx)
                if src != 0 {
                    claimed[src] = true
                    pending[src] = false
                    update()
                }
                return UInt64(src)
            }
        }
        return 0
    }

    public func mmioWrite(_ offset: UInt64, _ size: Int, _ value: UInt64) {
        let off = Int(offset)
        let v = UInt32(truncatingIfNeeded: value)
        if off < 0x1000 {
            let src = off / 4
            if src < PLIC.numSources { priority[src] = v & 7 }
            update()
            return
        }
        if off >= 0x2000 && off < 0x2000 + 0x80 * contexts {
            let ctx = (off - 0x2000) / 0x80
            let word = ((off - 0x2000) % 0x80) / 4
            if word < enable[ctx].count { enable[ctx][word] = word == 0 ? (v & ~1) : v }
            update()
            return
        }
        if off >= 0x20_0000 && off < 0x20_0000 + 0x1000 * contexts {
            let ctx = (off - 0x20_0000) / 0x1000
            let reg = (off - 0x20_0000) % 0x1000
            if reg == 0 {
                threshold[ctx] = v & 7
            } else if reg == 4 {
                let src = Int(v)
                if src > 0 && src < PLIC.numSources && claimed[src] {
                    claimed[src] = false
                    if level[src] { pending[src] = true }
                }
            }
            update()
        }
    }
}
