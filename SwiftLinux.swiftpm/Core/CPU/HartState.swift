// HartState.swift
// RISC-V hart (hardware thread) architectural state.
// All hot state lives in raw memory reached through pointers so that it is
// fast even in unoptimized (-Onone) builds such as Swift Playgrounds.

import Foundation

/// Privilege levels.
public enum Priv {
    public static let U: UInt64 = 0
    public static let S: UInt64 = 1
    public static let M: UInt64 = 3
}

/// Exception cause codes.
public enum Cause {
    public static let instMisaligned: UInt64 = 0
    public static let instAccessFault: UInt64 = 1
    public static let illegalInstruction: UInt64 = 2
    public static let breakpoint: UInt64 = 3
    public static let loadMisaligned: UInt64 = 4
    public static let loadAccessFault: UInt64 = 5
    public static let storeMisaligned: UInt64 = 6
    public static let storeAccessFault: UInt64 = 7
    public static let ecallU: UInt64 = 8
    public static let ecallS: UInt64 = 9
    public static let ecallM: UInt64 = 11
    public static let instPageFault: UInt64 = 12
    public static let loadPageFault: UInt64 = 13
    public static let storePageFault: UInt64 = 15
    public static let interruptBit: UInt64 = 1 << 63
}

/// mip / mie bits.
public enum IRQ {
    public static let SSIP: UInt64 = 1 << 1
    public static let MSIP: UInt64 = 1 << 3
    public static let STIP: UInt64 = 1 << 5
    public static let MTIP: UInt64 = 1 << 7
    public static let SEIP: UInt64 = 1 << 9
    public static let MEIP: UInt64 = 1 << 11
    public static let LCOFIP: UInt64 = 1 << 13
}

/// mstatus bits.
public enum MStatus {
    public static let SIE: UInt64 = 1 << 1
    public static let MIE: UInt64 = 1 << 3
    public static let SPIE: UInt64 = 1 << 5
    public static let UBE: UInt64 = 1 << 6
    public static let MPIE: UInt64 = 1 << 7
    public static let SPP: UInt64 = 1 << 8
    public static let VS: UInt64 = 3 << 9
    public static let MPP: UInt64 = 3 << 11
    public static let FS: UInt64 = 3 << 13
    public static let XS: UInt64 = 3 << 15
    public static let MPRV: UInt64 = 1 << 17
    public static let SUM: UInt64 = 1 << 18
    public static let MXR: UInt64 = 1 << 19
    public static let TVM: UInt64 = 1 << 20
    public static let TW: UInt64 = 1 << 21
    public static let TSR: UInt64 = 1 << 22
    public static let UXL: UInt64 = 3 << 32
    public static let SXL: UInt64 = 3 << 34
    public static let SD: UInt64 = 1 << 63
    public static let mppShift: UInt64 = 11
    public static let fsShift: UInt64 = 13
    public static let sstatusMask: UInt64 = SIE | SPIE | UBE | SPP | VS | FS | XS | SUM | MXR | UXL | SD
    public static let mstatusWritable: UInt64 = SIE | MIE | SPIE | MPIE | SPP | MPP | VS | FS | MPRV | SUM | MXR | TVM | TW | TSR
    public static let sstatusWritable: UInt64 = SIE | SPIE | SPP | VS | FS | SUM | MXR

    /// mstatus with SD recomputed from FS, VS and XS.
    @inline(__always) public static func withSD(_ v: UInt64) -> UInt64 {
        if (v & FS) == FS || (v & VS) == VS || (v & XS) == XS { return v | SD }
        return v & ~SD
    }
}

/// One entry of the software TLB.
public struct TLBEntry {
    public var tag: UInt64          // virtual page number, or UInt64.max when invalid
    public var host: UnsafeMutableRawPointer?  // host address of the 4 KiB page
}

/// Architectural + bookkeeping state of a hart.
public struct HartState {
    public var pc: UInt64 = 0
    public var priv: UInt64 = Priv.M

    // Machine CSRs
    public var mstatus: UInt64 = 0
    public var misa: UInt64 = 0
    public var medeleg: UInt64 = 0
    public var mideleg: UInt64 = 0
    public var mie: UInt64 = 0
    public var mip: UInt64 = 0        // software-writable pending bits
    public var hwip: UInt64 = 0       // timer pending bits (written by this hart's thread)
    public var hwipExt: UInt64 = 0    // external interrupt bits (written by devices under the I/O lock)
    public var mtvec: UInt64 = 0
    public var mscratch: UInt64 = 0
    public var mepc: UInt64 = 0
    public var mcause: UInt64 = 0
    public var mtval: UInt64 = 0
    public var mcounteren: UInt64 = 0
    public var menvcfg: UInt64 = 0
    public var mcountinhibit: UInt64 = 0
    public var mhartid: UInt64 = 0
    public var mseccfg: UInt64 = 0

    // Supervisor CSRs
    public var stvec: UInt64 = 0
    public var sscratch: UInt64 = 0
    public var sepc: UInt64 = 0
    public var scause: UInt64 = 0
    public var stval: UInt64 = 0
    public var satp: UInt64 = 0
    public var scounteren: UInt64 = 0
    public var senvcfg: UInt64 = 0
    public var stimecmp: UInt64 = UInt64.max

    // FP
    public var frm: UInt64 = 0
    public var fflags: UInt64 = 0

    // Counters
    public var instret: UInt64 = 0

    // LR/SC reservation (physical address), UInt64.max = none
    public var reservation: UInt64 = UInt64.max
    /// Value loaded by LR (several harts: SC succeeds if memory still holds it).
    public var resValue: UInt64 = 0

    // Cross-hart communication (accessed atomically)
    /// Software interrupts raised by other harts, folded into mip by this hart.
    public var ipiPending: UInt64 = 0
    /// Requests from other harts (Hart.reqFlushTLB, Hart.reqFenceI).
    public var asyncReq: UInt64 = 0
    /// Request tickets issued / completed.
    public var reqSeq: UInt64 = 0
    public var doneSeq: UInt64 = 0
    /// SBI hart state (HartRunState).
    public var hsmState: UInt64 = 0
    public var startAddr: UInt64 = 0
    public var startOpaque: UInt64 = 0

    // Execution control
    public var wfi: Bool = false
    public var breakBatch: Bool = false

    // Fetch page cache
    /// Virtual address of the cached fetch page (UInt64.max = none).
    public var fetchBase: UInt64 = UInt64.max
    public var fetchHost: UnsafeMutableRawPointer? = nil

    // Current page of the decoded-instruction cache
    /// Virtual address of the current decoded page (UInt64.max = none).
    public var decBase: UInt64 = UInt64.max
    public var decPage: UnsafeMutablePointer<DInst>? = nil
    public var decHost: UnsafeMutableRawPointer? = nil
    /// JIT state of the current decoded page (WebAssembly builds).
    public var decJit: UnsafeMutablePointer<UInt32>? = nil

    // Active TLB sets for the current translation context
    public var rTLB: UnsafeMutablePointer<TLBEntry>? = nil
    public var wTLB: UnsafeMutablePointer<TLBEntry>? = nil
    public var xTLB: UnsafeMutablePointer<TLBEntry>? = nil

    // HLE SBI timer
    public var sbiTimecmp: UInt64 = UInt64.max

    // Vector extension
    public var vl: UInt64 = 0
    /// vtype; bit 63 (vill) set while no valid configuration is selected.
    public var vtype: UInt64 = 1 << 63
    public var vstart: UInt64 = 0
    public var vxrm: UInt64 = 0
    public var vxsat: UInt64 = 0
}
