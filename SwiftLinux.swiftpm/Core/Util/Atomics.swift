// Atomics.swift
// Atomic operations on raw guest memory, used when several virtual CPUs run
// on different host threads (AMOs, LR/SC, fences, cross-CPU requests).

import Foundation
#if canImport(Synchronization)
import Synchronization
#endif

enum HostAtomic {
    /// Compare-and-swap a 64-bit word. Returns true when `desired` was stored.
    @inline(__always)
    static func cas64(_ p: UnsafeMutableRawPointer, _ expected: UInt64, _ desired: UInt64) -> Bool {
        #if canImport(Synchronization)
        if #available(macOS 15.0, iOS 18.0, *) {
            let a = p.assumingMemoryBound(to: Atomic<UInt64>.self)
            return a.pointee.compareExchange(expected: expected, desired: desired, ordering: .sequentiallyConsistent).exchanged
        }
        #endif
        #if canImport(Darwin)
        return OSAtomicCompareAndSwap64Barrier(Int64(bitPattern: expected), Int64(bitPattern: desired),
                                               p.assumingMemoryBound(to: Int64.self))
        #else
        return fallbackCAS(p, expected, desired, 8)
        #endif
    }

    /// Compare-and-swap a 32-bit word. Returns true when `desired` was stored.
    @inline(__always)
    static func cas32(_ p: UnsafeMutableRawPointer, _ expected: UInt32, _ desired: UInt32) -> Bool {
        #if canImport(Synchronization)
        if #available(macOS 15.0, iOS 18.0, *) {
            let a = p.assumingMemoryBound(to: Atomic<UInt32>.self)
            return a.pointee.compareExchange(expected: expected, desired: desired, ordering: .sequentiallyConsistent).exchanged
        }
        #endif
        #if canImport(Darwin)
        return OSAtomicCompareAndSwap32Barrier(Int32(bitPattern: expected), Int32(bitPattern: desired),
                                               p.assumingMemoryBound(to: Int32.self))
        #else
        return fallbackCAS(p, UInt64(expected), UInt64(desired), 4)
        #endif
    }

    /// Full memory barrier.
    @inline(__always)
    static func fence() {
        #if canImport(Synchronization)
        if #available(macOS 15.0, iOS 18.0, *) {
            atomicMemoryFence(ordering: .sequentiallyConsistent)
            return
        }
        #endif
        #if canImport(Darwin)
        OSMemoryBarrier()
        #else
        fallbackLock.lock()
        fallbackLock.unlock()
        #endif
    }

    /// Atomically OR bits into a 64-bit word.
    @inline(__always)
    static func or64(_ p: UnsafeMutableRawPointer, _ bits: UInt64) {
        while true {
            let old = p.load(as: UInt64.self)
            if (old & bits) == bits { fence(); return }
            if cas64(p, old, old | bits) { return }
        }
    }

    /// Atomically replace a 64-bit word with zero and return the old value.
    @inline(__always)
    static func take64(_ p: UnsafeMutableRawPointer) -> UInt64 {
        while true {
            let old = p.load(as: UInt64.self)
            if old == 0 { return 0 }
            if cas64(p, old, 0) { return old }
        }
    }

    /// Atomically add to a 64-bit word and return the new value.
    @inline(__always)
    static func add64(_ p: UnsafeMutableRawPointer, _ v: UInt64) -> UInt64 {
        while true {
            let old = p.load(as: UInt64.self)
            if cas64(p, old, old &+ v) { return old &+ v }
        }
    }

    #if !canImport(Darwin)
    static let fallbackLock = NSLock()

    static func fallbackCAS(_ p: UnsafeMutableRawPointer, _ expected: UInt64, _ desired: UInt64, _ size: Int) -> Bool {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        if size == 8 {
            if p.load(as: UInt64.self) != expected { return false }
            p.storeBytes(of: desired, as: UInt64.self)
        } else {
            if p.load(as: UInt32.self) != UInt32(truncatingIfNeeded: expected) { return false }
            p.storeBytes(of: UInt32(truncatingIfNeeded: desired), as: UInt32.self)
        }
        return true
    }
    #endif
}
