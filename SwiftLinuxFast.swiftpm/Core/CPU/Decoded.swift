// Decoded.swift
// Decoded-instruction cache. Every 4 KiB page of guest code that runs gets an
// array of 2048 pre-decoded slots (one per 2-byte offset), so an instruction is
// decoded once instead of every time it executes. Pages are keyed by their host
// address; writes to decoded pages (CPU stores, DMA, firmware) invalidate them.

import Foundation

/// Operation of a decoded instruction. Anything not listed here runs through
/// the original interpreter (`legacy`).
public enum DOp: UInt8 {
    case undecoded = 0
    /// Sentinel after the last slot of a page (sequential execution ran off the page).
    case pageEnd
    case legacy
    case lui, auipc, jal, jalr
    case beq, bne, blt, bge, bltu, bgeu
    case lb, lh, lw, ld, lbu, lhu, lwu
    case sb, sh, sw, sd
    case addi, slti, sltiu, xori, ori, andi, slli, srli, srai
    case addiw, slliw, srliw, sraiw
    case add, sub, sll, slt, sltu, xor, srl, sra, or, and
    case addw, subw, sllw, srlw, sraw
    case mul, mulh, mulhsu, mulhu, div, divu, rem, remu
    case mulw, divw, divuw, remw, remuw
    case sh1add, sh2add, sh3add, adduw, sh1adduw, sh2adduw, sh3adduw, slliuw
    case andn, orn, xnor, min, minu, max, maxu, rol, ror, rori, rolw, rorw, roriw
    case clz, ctz, cpop, clzw, ctzw, cpopw, sextb, sexth, zexth, rev8, orcb
    case czeroeqz, czeronez
    case bclr, bclri, bext, bexti, binv, binvi, bset, bseti
    case fld, flw, fsd, fsw
    case fmaddd, fmsubd, fnmsubd, fnmaddd, faddd, fsubd, fmuld, fdivd
    case fmadds, fmsubs, fnmsubs, fnmadds, fadds, fsubs, fmuls, fdivs
    case fsgnjd, fsgnjnd, fsgnjxd, fmvxd, fmvdx
    case amow, amod, cbozero
    case fence, fencei
    // Compressed (2-byte) forms of the instructions RVC expands to.
    case addiC, addiwC, luiC, slliC, srliC, sraiC, andiC, addC, subC, xorC, orC, andC, addwC, subwC
    case lwC, ldC, swC, sdC, beqC, bneC, fldC, fsdC
}

/// One pre-decoded instruction (16 bytes).
public struct DInst {
    /// Sign-extended immediate (or shift amount).
    public var imm: Int32 = 0
    /// The instruction as stored in memory (16 bits for compressed instructions).
    public var raw: UInt32 = 0
    public var op: DOp = .undecoded
    /// Destination register; 32 (a scratch register) when the destination is x0.
    public var rd: UInt8 = 0
    public var rs1: UInt8 = 0
    public var rs2: UInt8 = 0
    /// Instruction length in bytes (2 or 4).
    public var len: UInt8 = 0
    /// Extra operand: rs3 for fused multiply-add, funct5 for atomics.
    public var aux: UInt8 = 0
    /// Rounding mode field of floating-point instructions.
    public var rm: UInt16 = 0
}

/// One page of the decoded-instruction cache.
public struct DecodedPage {
    /// Host address of the page >> 12, or UInt.max when unused.
    public var key: UInt = UInt.max
    /// Code generation of the RAM page when it was decoded.
    public var gen: UInt32 = 0
    /// RAM page number, or -1 for memory outside main RAM.
    public var ppn: Int32 = -1
    public var slots: UnsafeMutablePointer<DInst>? = nil
}

enum Decoder {
    static let slotsPerPage = 2048
    /// Allocated slots per page: one extra for the `pageEnd` sentinel.
    static let allocatedSlots = 2049

    /// The 2-byte form of an operation. The main loop advances by a constant
    /// 4 bytes after an instruction; 2-byte instructions need their own cases.
    static func compressedForm(_ op: DOp) -> DOp {
        switch op {
        case .addi: return .addiC
        case .addiw: return .addiwC
        case .lui: return .luiC
        case .slli: return .slliC
        case .srli: return .srliC
        case .srai: return .sraiC
        case .andi: return .andiC
        case .add: return .addC
        case .sub: return .subC
        case .xor: return .xorC
        case .or: return .orC
        case .and: return .andC
        case .addw: return .addwC
        case .subw: return .subwC
        case .lw: return .lwC
        case .ld: return .ldC
        case .sw: return .swC
        case .sd: return .sdC
        case .beq: return .beqC
        case .bne: return .bneC
        case .fld: return .fldC
        case .fsd: return .fsdC
        case .jal, .jalr, .legacy: return op      // these set pc themselves
        default: return .legacy
        }
    }

    /// Decode one (already expanded) instruction. Unknown or unusual encodings
    /// become `.legacy` and run through the full interpreter.
    static func decode(_ inst: UInt32, raw: UInt32, len: UInt8) -> DInst {
        var d = DInst()
        d.raw = raw
        d.len = len
        d.op = .legacy
        let rd = UInt8(truncatingIfNeeded: (inst &>> 7) & 31)
        let rs1 = UInt8(truncatingIfNeeded: (inst &>> 15) & 31)
        let rs2 = UInt8(truncatingIfNeeded: (inst &>> 20) & 31)
        let f3 = (inst &>> 12) & 7
        let f7 = inst &>> 25
        // Integer destination: x0 writes go to the scratch register 32.
        d.rd = rd == 0 ? 32 : rd
        d.rs1 = rs1
        d.rs2 = rs2
        let iImm = Int32(bitPattern: inst) &>> 20
        switch inst & 0x7F {
        case 0x37: // LUI
            d.op = .lui
            d.imm = Int32(bitPattern: inst & 0xFFFF_F000)
        case 0x17: // AUIPC
            d.op = .auipc
            d.imm = Int32(bitPattern: inst & 0xFFFF_F000)
        case 0x6F: // JAL
            d.op = .jal
            d.imm = Int32(truncatingIfNeeded: Int64(bitPattern: immJ(inst)))
        case 0x67: // JALR
            if f3 == 0 {
                d.op = .jalr
                d.imm = iImm
            }
        case 0x63: // BRANCH
            d.imm = Int32(truncatingIfNeeded: Int64(bitPattern: immB(inst)))
            switch f3 {
            case 0: d.op = .beq
            case 1: d.op = .bne
            case 4: d.op = .blt
            case 5: d.op = .bge
            case 6: d.op = .bltu
            case 7: d.op = .bgeu
            default: d.op = .legacy
            }
        case 0x03: // LOAD
            d.imm = iImm
            switch f3 {
            case 0: d.op = .lb
            case 1: d.op = .lh
            case 2: d.op = .lw
            case 3: d.op = .ld
            case 4: d.op = .lbu
            case 5: d.op = .lhu
            case 6: d.op = .lwu
            default: d.op = .legacy
            }
        case 0x23: // STORE
            d.imm = Int32(truncatingIfNeeded: Int64(bitPattern: immS(inst)))
            switch f3 {
            case 0: d.op = .sb
            case 1: d.op = .sh
            case 2: d.op = .sw
            case 3: d.op = .sd
            default: d.op = .legacy
            }
        case 0x13: // OP-IMM
            d.imm = iImm
            decodeOpImm(inst, f3, &d)
        case 0x1B: // OP-IMM-32
            decodeOpImm32(inst, f3, &d)
        case 0x33: // OP
            decodeOp(inst, f3, f7, &d)
        case 0x3B: // OP-32
            decodeOp32(inst, f3, f7, &d)
        case 0x07: // FLW / FLD
            d.rd = rd
            d.imm = iImm
            if f3 == 2 { d.op = .flw } else if f3 == 3 { d.op = .fld }
        case 0x27: // FSW / FSD
            d.imm = Int32(truncatingIfNeeded: Int64(bitPattern: immS(inst)))
            if f3 == 2 { d.op = .fsw } else if f3 == 3 { d.op = .fsd }
        case 0x0F: // MISC-MEM
            if f3 == 0 { d.op = .fence } else if f3 == 1 { d.op = .fencei }
            else if f3 == 2 && rd == 0 && (inst &>> 20) == 4 { d.op = .cbozero }
        case 0x43, 0x47, 0x4B, 0x4F: // fused multiply-add
            decodeFMA(inst, f3, &d)
        case 0x53: // OP-FP
            decodeOpFP(inst, f3, f7, &d)
        case 0x2F: // AMO (LR/SC stay in the full interpreter)
            let f5 = inst &>> 27
            if f5 != 2 && f5 != 3 {
                if f3 == 2 { d.op = .amow } else if f3 == 3 { d.op = .amod }
                d.aux = UInt8(truncatingIfNeeded: f5)
            }
        default:
            d.op = .legacy
        }
        return d
    }

    static func decodeFMA(_ inst: UInt32, _ f3: UInt32, _ d: inout DInst) {
        let fmt = (inst &>> 25) & 3
        d.rd = UInt8(truncatingIfNeeded: (inst &>> 7) & 31)
        d.aux = UInt8(truncatingIfNeeded: inst &>> 27)
        d.rm = UInt16(f3)
        let isD = fmt == 1
        if fmt != 0 && fmt != 1 { d.op = .legacy; return }
        switch inst & 0x7F {
        case 0x43: d.op = isD ? .fmaddd : .fmadds
        case 0x47: d.op = isD ? .fmsubd : .fmsubs
        case 0x4B: d.op = isD ? .fnmsubd : .fnmsubs
        default: d.op = isD ? .fnmaddd : .fnmadds
        }
    }

    static func decodeOpFP(_ inst: UInt32, _ f3: UInt32, _ f7: UInt32, _ d: inout DInst) {
        let rd = UInt8(truncatingIfNeeded: (inst &>> 7) & 31)
        let rs2 = (inst &>> 20) & 31
        d.rm = UInt16(f3)
        switch f7 {
        case 0x01: d.op = .faddd; d.rd = rd
        case 0x05: d.op = .fsubd; d.rd = rd
        case 0x09: d.op = .fmuld; d.rd = rd
        case 0x0D: d.op = .fdivd; d.rd = rd
        case 0x00: d.op = .fadds; d.rd = rd
        case 0x04: d.op = .fsubs; d.rd = rd
        case 0x08: d.op = .fmuls; d.rd = rd
        case 0x0C: d.op = .fdivs; d.rd = rd
        case 0x11:
            d.rd = rd
            switch f3 {
            case 0: d.op = .fsgnjd
            case 1: d.op = .fsgnjnd
            case 2: d.op = .fsgnjxd
            default: d.op = .legacy
            }
        case 0x71:
            // FMV.X.D (integer destination keeps the x0 mapping)
            if rs2 == 0 && f3 == 0 { d.op = .fmvxd }
        case 0x79:
            if rs2 == 0 && f3 == 0 { d.op = .fmvdx; d.rd = rd }
        default:
            d.op = .legacy
        }
    }

    static func decodeOpImm(_ inst: UInt32, _ f3: UInt32, _ d: inout DInst) {
        let f6 = inst &>> 26
        let sh = Int32((inst &>> 20) & 63)
        switch f3 {
        case 0: d.op = .addi
        case 2: d.op = .slti
        case 3: d.op = .sltiu
        case 4: d.op = .xori
        case 6: d.op = .ori
        case 7: d.op = .andi
        case 1:
            d.imm = sh
            switch f6 {
            case 0x00: d.op = .slli
            case 0x0A: d.op = .bseti
            case 0x12: d.op = .bclri
            case 0x1A: d.op = .binvi
            case 0x18:
                switch (inst &>> 20) & 0xFFF {
                case 0x600: d.op = .clz
                case 0x601: d.op = .ctz
                case 0x602: d.op = .cpop
                case 0x604: d.op = .sextb
                case 0x605: d.op = .sexth
                default: d.op = .legacy
                }
            default: d.op = .legacy
            }
        default: // 5
            d.imm = sh
            switch f6 {
            case 0x00: d.op = .srli
            case 0x10: d.op = .srai
            case 0x12: d.op = .bexti
            case 0x18: d.op = .rori
            case 0x0A: d.op = (inst &>> 20) & 0xFFF == 0x287 ? .orcb : .legacy
            case 0x1A: d.op = (inst &>> 20) & 0xFFF == 0x6B8 ? .rev8 : .legacy
            default: d.op = .legacy
            }
        }
    }

    static func decodeOpImm32(_ inst: UInt32, _ f3: UInt32, _ d: inout DInst) {
        let f7 = inst &>> 25
        switch f3 {
        case 0:
            d.op = .addiw
            d.imm = Int32(bitPattern: inst) &>> 20
        case 1:
            if f7 == 0 {
                d.op = .slliw
                d.imm = Int32((inst &>> 20) & 31)
            } else if (inst &>> 26) == 0x02 {
                d.op = .slliuw
                d.imm = Int32((inst &>> 20) & 63)
            } else if f7 == 0x30 {
                switch (inst &>> 20) & 31 {
                case 0: d.op = .clzw
                case 1: d.op = .ctzw
                case 2: d.op = .cpopw
                default: d.op = .legacy
                }
            }
        case 5:
            d.imm = Int32((inst &>> 20) & 31)
            if f7 == 0 { d.op = .srliw } else if f7 == 0x20 { d.op = .sraiw } else if f7 == 0x30 { d.op = .roriw }
        default:
            d.op = .legacy
        }
    }

    static func decodeOp(_ inst: UInt32, _ f3: UInt32, _ f7: UInt32, _ d: inout DInst) {
        switch (f7 &<< 3) | f3 {
        case 0x000: d.op = .add
        case 0x100: d.op = .sub
        case 0x001: d.op = .sll
        case 0x002: d.op = .slt
        case 0x003: d.op = .sltu
        case 0x004: d.op = .xor
        case 0x005: d.op = .srl
        case 0x105: d.op = .sra
        case 0x006: d.op = .or
        case 0x007: d.op = .and
        case 0x008: d.op = .mul
        case 0x009: d.op = .mulh
        case 0x00A: d.op = .mulhsu
        case 0x00B: d.op = .mulhu
        case 0x00C: d.op = .div
        case 0x00D: d.op = .divu
        case 0x00E: d.op = .rem
        case 0x00F: d.op = .remu
        case 0x107: d.op = .andn
        case 0x106: d.op = .orn
        case 0x104: d.op = .xnor
        case 0x02C: d.op = .min
        case 0x02D: d.op = .minu
        case 0x02E: d.op = .max
        case 0x02F: d.op = .maxu
        case 0x181: d.op = .rol
        case 0x185: d.op = .ror
        case 0x082: d.op = .sh1add
        case 0x084: d.op = .sh2add
        case 0x086: d.op = .sh3add
        case 0x121: d.op = .bclr
        case 0x125: d.op = .bext
        case 0x1A1: d.op = .binv
        case 0x0A1: d.op = .bset
        case 0x03D: d.op = .czeroeqz
        case 0x03F: d.op = .czeronez
        default: d.op = .legacy
        }
    }

    static func decodeOp32(_ inst: UInt32, _ f3: UInt32, _ f7: UInt32, _ d: inout DInst) {
        switch (f7 &<< 3) | f3 {
        case 0x000: d.op = .addw
        case 0x100: d.op = .subw
        case 0x001: d.op = .sllw
        case 0x005: d.op = .srlw
        case 0x105: d.op = .sraw
        case 0x008: d.op = .mulw
        case 0x00C: d.op = .divw
        case 0x00D: d.op = .divuw
        case 0x00E: d.op = .remw
        case 0x00F: d.op = .remuw
        case 0x020: d.op = .adduw
        case 0x024: d.op = (inst &>> 20) & 31 == 0 ? .zexth : .legacy
        case 0x082: d.op = .sh1adduw
        case 0x084: d.op = .sh2adduw
        case 0x086: d.op = .sh3adduw
        case 0x181: d.op = .rolw
        case 0x185: d.op = .rorw
        default: d.op = .legacy
        }
    }
}

extension Hart {
    #if arch(wasm32)
    // (Most code runs translated there: a smaller cache, 16 MB per hart.)
    static let decodedPageBits = 9
    #else
    static let decodedPageBits = 10
    #endif
    static let decodedPageCount = 1 << decodedPageBits

    /// Placeholder page used while no page is current.
    static let noPage: UnsafeMutablePointer<DInst> = {
        let p = UnsafeMutablePointer<DInst>.allocate(capacity: Decoder.slotsPerPage)
        p.initialize(repeating: DInst(), count: Decoder.slotsPerPage)
        return p
    }()

    /// RAM page number of a host page address, or -1.
    @inline(__always) func ramPageNumber(_ page: UnsafeMutableRawPointer) -> Int {
        guard let r = bus.ram else { return -1 }
        let off = page - r.host
        if off < 0 || off >= Int(truncatingIfNeeded: r.size) { return -1 }
        return off &>> 12
    }

    /// Decoded slots for a host page, creating or refreshing them as needed.
    func decodedSlots(_ page: UnsafeMutableRawPointer) -> UnsafeMutablePointer<DInst> {
        let key = UInt(bitPattern: page) &>> 12
        let e = decoded + Int(truncatingIfNeeded: key & UInt(Hart.decodedPageCount - 1))
        let ppn = ramPageNumber(page)
        var gen: UInt32 = 0
        if ppn >= 0 { gen = bus.codeGen[ppn] }
        if e.pointee.key == key && e.pointee.gen == gen, let sl = e.pointee.slots {
            if ppn >= 0 && (bus.codeFlags[ppn] & codeBit) == 0 {
                bus.codeFlags[ppn] |= codeBit
                purgeWriteTLB(page)
            }
            return sl
        }
        #if JITPROFILE
        if e.pointee.key == UInt.max { Hart.profile[302] &+= 1 }
        else if e.pointee.key != key { Hart.profile[300] &+= 1 }
        else { Hart.profile[301] &+= 1 }
        #endif
        // Evict whatever was here.
        if e.pointee.key != UInt.max && e.pointee.ppn >= 0 && e.pointee.key != key {
            let old = Int(e.pointee.ppn)
            bus.codeFlags[old] &= ~codeBit
        }
        let slots: UnsafeMutablePointer<DInst>
        if let sl = e.pointee.slots {
            slots = sl
            memset(UnsafeMutableRawPointer(sl), 0, Decoder.slotsPerPage * MemoryLayout<DInst>.stride)
        } else {
            slots = UnsafeMutablePointer<DInst>.allocate(capacity: Decoder.allocatedSlots)
            slots.initialize(repeating: DInst(), count: Decoder.allocatedSlots)
            e.pointee.slots = slots
        }
        var end = DInst()
        end.op = .pageEnd
        slots[Decoder.slotsPerPage] = end
        // (The jump cache stays: translations belong to RAM pages, not to
        // decoded pages, and are dropped separately when code changes.)
        e.pointee.key = key
        e.pointee.gen = gen
        e.pointee.ppn = Int32(ppn)
        if ppn >= 0 {
            bus.codeFlags[ppn] |= codeBit
            purgeWriteTLB(page)
        }
        return slots
    }

    /// Remember that a write-TLB entry now points at RAM page `ppn`.
    @inline(__always) func noteWriteMapped(_ ppn: Int) {
        if let m = writeMapped {
            m[ppn] = 1
        } else if bus.ramPages > 0 {
            let m = UnsafeMutablePointer<UInt8>.allocate(capacity: bus.ramPages)
            m.initialize(repeating: 0, count: bus.ramPages)
            m[ppn] = 1
            writeMapped = m
        }
    }

    /// Drop write-TLB entries for a page so that stores to it take the slow path.
    /// `keepHost`: another hart's entries (its translated code may be reading
    /// them right now): only the tag changes, so a racing store still lands
    /// on the right page.
    func purgeWriteTLB(_ page: UnsafeMutableRawPointer, keepHost: Bool = false) {
        let ppn = ramPageNumber(page)
        if ppn >= 0 {
            // Entries are only created by `storeSlow`, which marks the page.
            guard let m = writeMapped, m[ppn] != 0 else { return }
            m[ppn] = 0
        }
        var set = 0
        while set < Hart.dataSets {
            let base = dataSet(set, write: true)
            var i = 0
            while i < Hart.tlbSize {
                let e = base + i
                if e.pointee.host == page {
                    e.pointee.tag = UInt64.max
                    if !keepHost { e.pointee.host = nil }
                }
                i += 1
            }
            set += 1
        }
    }

    /// FENCE.I. This hart's stores to decoded code and device writes to
    /// memory are tracked (Bus.codeFlags / codeGen), so a single hart only has
    /// to re-check its current page. Stores by other harts are not tracked:
    /// with several harts everything decoded is dropped.
    public func fenceI() {
        #if JITPROFILE
        Hart.profile[508] &+= 1
        #endif
        if smp {
            flushDecodedCode()
        } else {
            // Translations of pages this hart stored to are already dropped;
            // pages written by devices are noted by the bus.
            s.pointee.decBase = UInt64.max
            if bus.jitCodeDirty {
                bus.jitCodeDirty = false
                clearJITCache()
            }
        }
    }

    /// Forget all decoded instructions (multi-hart FENCE.I, reset).
    public func flushDecodedCode() {
        jitCodeEpoch &+= 1
        var i = 0
        while i < Hart.decodedPageCount {
            let e = decoded + i
            if e.pointee.key != UInt.max {
                if e.pointee.ppn >= 0 { bus.codeFlags[Int(e.pointee.ppn)] &= ~codeBit }
                e.pointee.key = UInt.max
            }
            i += 1
        }
        s.pointee.decBase = UInt64.max
        clearJITCache()
    }

    /// A store is about to hit a RAM page that this hart has decoded. Drops the
    /// decoded page if the store overwrites decoded instructions. Returns true
    /// when stores to the page may now use the fast path.
    func storeToCodePage(_ page: UnsafeMutableRawPointer, _ ppn: Int, _ off: Int, _ size: Int) -> Bool {
        if jitInstall != nil && (bus.codeFlags[ppn] & Hart.jitBit) != 0 { dropJITTable(ppn) }
        if (bus.codeFlags[ppn] & codeBit) == 0 { return true }
        let key = UInt(bitPattern: page) &>> 12
        let e = decoded + Int(truncatingIfNeeded: key & UInt(Hart.decodedPageCount - 1))
        guard e.pointee.key == key, let sl = e.pointee.slots else {
            bus.codeFlags[ppn] &= ~codeBit
            return true
        }
        var i = max(0, (off &>> 1) - 1)
        let last = min(Decoder.slotsPerPage - 1, (off + size - 1) &>> 1)
        var hit = false
        while i <= last {
            if sl[i].op != .undecoded { hit = true; break }
            i += 1
        }
        if !hit { return false }
        // Instructions are being overwritten: treat the page as data from now on.
        jitCodeEpoch &+= 1
        e.pointee.key = UInt.max
        bus.codeFlags[ppn] &= ~codeBit
        s.pointee.decBase = UInt64.max
        clearJITCache()
        return true
    }

    // MARK: - JIT tables (WebAssembly builds)

    /// TLB miss in translated code: translate `va` and fill the TLB entry.
    /// Returns the host address of `va`, or 0 when the translated code must
    /// leave and let the interpreter do the access (fault, device memory,
    /// stores to pages with decoded or translated code).
    public func jitTLBFill(_ va: UInt64, write: Bool) -> UInt {
        #if JITPROFILE
        Hart.profile[write ? 501 : 500] &+= 1
        #endif
        let vpn = va &>> 12
        let e = write ? wEntry(va) : rEntry(va)
        if tlbPromote(e, vpn) { return UInt(bitPattern: e.pointee.host! + Int(truncatingIfNeeded: va & 0xFFF)) }
        suppressFaults = true
        let pa = translate(va, write ? Hart.accStore : Hart.accLoad)
        suppressFaults = false
        guard let p = pa, let hp = bus.hostPointer(p) else {
            #if JITPROFILE
            Hart.profile[502] &+= 1
            #endif
            return 0
        }
        let page = hp - Int(truncatingIfNeeded: p & 0xFFF)
        if write {
            guard bus.isWritableRAM(p) else { return 0 }
            let ppn = ramPageNumber(page)
            if ppn >= 0 && (bus.codeFlags[ppn] & storeCheckMask) != 0 { return 0 }
            tlbDemote(e, vpn)
            e.pointee.tag = vpn
            e.pointee.host = page
            if ppn >= 0 { noteWriteMapped(ppn) }
        } else {
            tlbDemote(e, vpn)
            e.pointee.tag = vpn
            e.pointee.host = page
        }
        return UInt(bitPattern: hp)
    }

    /// Per-slot JIT state of RAM page `ppn`: hit counters and translations.
    /// Kept per physical page (not per decoded page), so translations survive
    /// when the decoded-instruction cache evicts the page.
    func jitTable(_ ppn: Int) -> UnsafeMutablePointer<UInt32> {
        if jitTables == nil, bus.ramPages > 0 {
            let t = UnsafeMutablePointer<UnsafeMutablePointer<UInt32>?>.allocate(capacity: bus.ramPages)
            t.initialize(repeating: nil, count: bus.ramPages)
            jitTables = t
            let g = UnsafeMutablePointer<UInt32>.allocate(capacity: bus.ramPages * 2)
            g.initialize(repeating: 0, count: bus.ramPages * 2)
            jitGens = g
            let st = UnsafeMutablePointer<UInt32>.allocate(capacity: bus.ramPages)
            st.initialize(repeating: 0, count: bus.ramPages)
            jitPageStamp = st
        }
        let tables = jitTables!, gens = jitGens!
        jitPageStamp![ppn] = jitClock
        if let t = tables[ppn] {
            if gens[2 * ppn] != bus.codeGen[ppn] {
                // The page was written (by a device or another path) since.
                resetJITTable(t, ppn)
            }
            return t
        }
        let t = UnsafeMutablePointer<UInt32>.allocate(capacity: Decoder.slotsPerPage)
        t.initialize(repeating: 0, count: Decoder.slotsPerPage)
        tables[ppn] = t
        gens[2 * ppn] = bus.codeGen[ppn]
        jitTableCount += 1
        jitClockTables += 1
        return t
    }

    /// Whether the host holds more dropped modules than `jitGarbageLimit`
    /// (its garbage collector has not freed them yet).
    var jitGarbageHigh: Bool {
        guard let g = jitGarbage else { return false }
        return g() > jitGarbageLimit
    }

    /// Whether compiling waits until the host has freed dropped modules.
    /// (One module a second still goes: the browser collects garbage as
    /// memory is allocated, so compiling nothing at all might wait for good.)
    var jitCompilePaused: Bool {
        guard jitGarbageHigh else { jitPausedNs = 0; return false }
        let now = Machine.monotonicNs()
        if jitPausedNs == 0 || now &- jitPausedNs >= 1_000_000_000 {
            let first = jitPausedNs == 0
            jitPausedNs = now
            return first
        }
        return true
    }

    /// Whether the translation cache is beyond its limits.
    var jitCacheFull: Bool {
        return jitCodeBytes > jitCodeBudget || jitTableCount > jitTableBudget
    }

    /// A block of the module with function `fn` is entered: it is in use.
    @inline(__always) func jitTouch(_ fn: UInt32) {
        let i = Int(truncatingIfNeeded: fn)
        if i < jitSlotModule.count {
            let m = Int(truncatingIfNeeded: jitSlotModule[i])
            if m >= 0 { jitModules[m].stamp = jitClock }
        }
    }

    /// Note an installed module: functions base..<base+blocks.count, whose
    /// translations sit in the JIT table slots `blocks` (UInt64.max: none).
    func jitRegister(base: UInt32, bytes: Int, blocks: [UInt64]) {
        let count = UInt32(blocks.count)
        jitModuleSeq &+= 1
        let m = JITModule(base: base, count: count, bytes: bytes, stamp: jitClock, seq: jitModuleSeq, blocks: blocks)
        let id: Int
        if let f = jitFreeModules.popLast() {
            id = f
            jitModules[id] = m
        } else {
            id = jitModules.count
            jitModules.append(m)
        }
        let end = Int(base + count)
        if jitSlotModule.count < end {
            jitSlotModule.append(contentsOf: repeatElement(-1, count: max(end - jitSlotModule.count, 1024)))
        }
        var i = Int(base)
        while i < end { jitSlotModule[i] = Int32(truncatingIfNeeded: id); i += 1 }
        jitCodeBytes += bytes
        jitClockBytes += bytes
    }

    /// Drop module `id`: its translations go back to counting, and the host
    /// may free it.
    func jitDropModule(_ id: Int) {
        let m = jitModules[id]
        if m.base == 0 { return }
        if let tables = jitTables {
            for (i, b) in m.blocks.enumerated() where b != UInt64.max {
                let ppn = Int(truncatingIfNeeded: b &>> 11), index = Int(truncatingIfNeeded: b & 0x7FF)
                if let t = tables[ppn], t[index] == (m.base + UInt32(i)) | 0x8000_0000 { t[index] = 0 }
            }
        }
        var i = Int(m.base)
        let end = min(Int(m.base + m.count), jitSlotModule.count)
        while i < end { jitSlotModule[i] = -1; i += 1 }
        jitFree?(m.base, m.count)
        jitCodeBytes -= m.bytes
        jitModules[id] = JITModule()
        jitFreeModules.append(id)
        jitEvictedModules += 1
    }

    /// Age translations: what is entered from now on is newer than all
    /// before. Every block is entered through the interpreter loop again
    /// (where it is stamped) once the jump cache is cleared.
    func jitAdvanceClock() {
        // A whole cache of code compiled without dropping any: back towards
        // the normal threshold.
        jitCalmTicks += 1
        if jitCalmTicks >= 8 && jitBaseThreshold != 0 && jitThreshold > jitBaseThreshold {
            jitThreshold = max(jitBaseThreshold, jitThreshold / 2)
            jitCalmTicks = 0
        }
        jitClock &+= 1
        jitClockBytes = 0
        jitClockTables = 0
        clearJITCache()
        s.pointee.decBase = UInt64.max
    }

    /// The translation cache is beyond its limits: drop the modules and JIT
    /// tables used least recently, down to 3/4 of the limits. Only outside
    /// translated code (between slices, or in the run loop).
    public func jitEvict() {
        if jitCodeBytes > jitCodeBudget * 3 / 4 {
            var order: [(UInt32, UInt32, Int)] = []
            order.reserveCapacity(jitModules.count)
            for (id, m) in jitModules.enumerated() where m.base != 0 { order.append((m.stamp, m.seq, id)) }
            order.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            let target = jitCodeBudget * 3 / 4
            for (_, _, id) in order {
                if jitCodeBytes <= target { break }
                jitDropModule(id)
            }
            // Dropping again soon after the last time: the hot code does not
            // fit, so compile only hotter code for a while.
            let now = Machine.monotonicNs()
            if jitBaseThreshold == 0 { jitBaseThreshold = jitThreshold }
            if jitLastEvictNs != 0 && now &- jitLastEvictNs < 10_000_000_000 {
                jitThreshold = min(jitThreshold &* 2, jitBaseThreshold &* 8)
            }
            jitLastEvictNs = now
            jitCalmTicks = 0
        }
        if jitTableCount > jitTableBudget * 3 / 4, let tables = jitTables, let stamps = jitPageStamp {
            // Ages of the tables (clock ticks since their last use), then
            // drop the oldest. Their translations are no longer reached; the
            // modules holding them go when they are the oldest.
            let n = bus.ramPages
            let target = jitTableBudget * 3 / 4
            var hist = [Int](repeating: 0, count: 17)
            var ppn = 0
            while ppn < n {
                if tables[ppn] != nil { hist[Int(min(16, jitClock &- stamps[ppn]))] += 1 }
                ppn += 1
            }
            var keep = jitTableCount, cutoff = 17
            while cutoff > 0 && keep > target { cutoff -= 1; keep -= hist[cutoff] }
            ppn = 0
            while ppn < n {
                if let t = tables[ppn], Int(min(16, jitClock &- stamps[ppn])) >= cutoff {
                    t.deallocate()
                    tables[ppn] = nil
                    jitGens![2 * ppn + 1] &+= 1     // epoch: queued translations are stale
                    jitTableCount -= 1
                    jitEvictedTables += 1
                }
                ppn += 1
            }
        }
        jitCodeEpoch &+= 1
        s.pointee.decJit = nil
        jitAdvanceClock()
    }

    private func resetJITTable(_ t: UnsafeMutablePointer<UInt32>, _ ppn: Int) {
        #if JITPROFILE
        Hart.profile[509] &+= 1
        #endif
        jitCodeEpoch &+= 1
        memset(UnsafeMutableRawPointer(t), 0, Decoder.slotsPerPage * 4)
        let gens = jitGens!
        gens[2 * ppn] = bus.codeGen[ppn]
        gens[2 * ppn + 1] &+= 1      // epoch: pending translations become stale
        // With several harts, others may still have translations of the page:
        // the bit stays until a store or a device write clears it.
        if !smp { bus.codeFlags[ppn] &= ~Hart.jitBit }
        clearJITCache()
    }

    /// A store hit a page with translations: forget them.
    func dropJITTable(_ ppn: Int) {
        bus.codeFlags[ppn] &= ~Hart.jitBit
        // Translations of other pages that continue into this one check its
        // code generation (see BlockTranslator.crossGuard).
        bus.bumpCodeGen(ppn)
        if let tables = jitTables, let t = tables[ppn] { resetJITTable(t, ppn) }
    }

    /// mstatus bits that select TLBs or enable interrupts: translated code
    /// stops when an instruction run by `jitStep` changes them.
    static let jitWatchedStatus: UInt64 = MStatus.SIE | MStatus.MIE | MStatus.SPP | MStatus.MPP |
        MStatus.MPRV | MStatus.SUM | MStatus.MXR | MStatus.FS

    /// Translated code reached an instruction it leaves to the interpreter
    /// (CSR access, atomics, floating point...): run that one instruction.
    /// Returns 0 to continue with the next instruction, or 1 when translated
    /// code must stop (trap, privilege or address translation changed, an
    /// interrupt became pending, code was dropped); jitCtx.pc is then the
    /// next pc.
    public func jitStep(_ pc: UInt64, _ raw: UInt32) -> Int32 {
        let len: UInt64 = (raw & 3) == 3 ? 4 : 2
        let st = s
        let priv = st.pointee.priv
        let satp = st.pointee.satp
        let status = st.pointee.mstatus & Hart.jitWatchedStatus
        let mie = st.pointee.mie
        let mip = st.pointee.mip
        let epoch = jitCodeEpoch
        #if JITPROFILE
        if let cp = jitCodePage(pc) {
            let d = Decoder.decodeInstruction(cp.host, Int(pc & 0xFFF))
            if d.raw != raw {
                Hart.mismatchCount += 1
                if Hart.mismatchCount <= 8, let log = Hart.stepLog {
                    log(String(format: "jitStep MISMATCH pc=%llx block start=%llx memory=%x translated=%x", pc, jitCtx.pointee.pc,
                               d.raw, raw))
                }
            }
        }
        #endif
        st.pointee.pc = pc
        #if JITPROFILE
        let before = (x[1], x[2], x[10], x[11], x[12], x[13], x[14], x[15])
        Hart.profile[384 + Int(raw & 0x7F) % 112] &+= 1
        if (raw & 0x7F) == 0x03, Hart.profile[511] < 12, let log = Hart.stepLog {
            Hart.profile[511] &+= 1
            log(String(format: "jitStep op pc=%llx raw=%08x", pc, raw))
        }
        #endif
        _ = executeLegacy(1)
        // Writes to x0 land in x[0], which everything else reads as zero.
        x[0] = 0
        #if JITPROFILE
        Hart.stepLogCount += 1
        if Hart.stepLogCount <= 4 || (Hart.stepLogCount % 200000) == 0, let log = Hart.stepLog {
            log(String(format: "jitStep U pc=%llx raw=%08x -> pc=%llx a0..a5 %llx %llx %llx %llx %llx %llx -> a0..a5 %llx %llx %llx %llx %llx %llx",
                       pc, raw, st.pointee.pc, before.2, before.3, before.4, before.5, before.6, before.7,
                       x[10], x[11], x[12], x[13], x[14], x[15]))
        }
        #endif
        // The caller counts the instruction itself.
        st.pointee.instret &-= 1
        if st.pointee.pc == pc &+ len && !st.pointee.breakBatch && st.pointee.priv == priv && st.pointee.satp == satp &&
            (st.pointee.mstatus & Hart.jitWatchedStatus) == status && st.pointee.mie == mie &&
            st.pointee.mip == mip && jitCodeEpoch == epoch {
            return 0
        }
        jitCtx.pointee.pc = st.pointee.pc
        jitCtx.pointee.stop = 1
        jitResync = true
        return 1
    }

    /// Floating-point arithmetic, conversion or comparison reached by
    /// translated code (see BlockTranslator.fpStep): run it directly.
    /// Returns 0 to continue, 1 when the instruction trapped (jitCtx.pc is
    /// then the next pc).
    public func jitFP(_ pc: UInt64, _ inst: UInt32) -> Int32 {
        let st = s
        st.pointee.pc = pc
        executeFP(inst, inst, 4)
        x[0] = 0
        if st.pointee.pc == pc &+ 4 && !st.pointee.breakBatch { return 0 }
        jitCtx.pointee.pc = st.pointee.pc
        jitCtx.pointee.stop = 1
        jitResync = true
        return 1
    }

    /// Host page and code generation of the RAM page holding the code at
    /// virtual address `va` (for translations that continue into it), or nil.
    func jitCodePage(_ va: UInt64) -> (host: UnsafeMutableRawPointer, ppn: Int, gen: UInt32)? {
        suppressFaults = true
        let pa = translate(va, Hart.accFetch)
        suppressFaults = false
        guard let p = pa, !bus.isGate(p), let hp = bus.hostPointer(p) else { return nil }
        let page = hp - Int(truncatingIfNeeded: p & 0xFFF)
        let ppn = ramPageNumber(page)
        if ppn < 0 { return nil }
        return (page, ppn, bus.codeGen[ppn])
    }

    #if JITPROFILE
    /// Debugging: the JIT table state and instruction at a virtual address.
    public func jitSlotCounts() -> String {
        guard let tables = jitTables else { return "" }
        var queued = 0, never = 0, translated = 0
        for ppn in 0..<bus.ramPages {
            guard let t = tables[ppn] else { continue }
            for i in 0..<Decoder.slotsPerPage {
                let v = t[i]
                if v == Hart.jitQueued { queued += 1 } else if v == Hart.jitNever { never += 1 } else if v >= 0x8000_0000 { translated += 1 }
            }
        }
        return "slots: queued \(queued), never \(never), translated \(translated); pending \(jitPending.count), in flight \(jitInFlight.count) modules"
    }

    public func jitTableInfo(_ va: UInt64) -> String? {
        guard let cp = jitCodePage(va), let tables = jitTables, let t = tables[cp.ppn] else { return nil }
        let i = Int(va & 0xFFF) >> 1
        let d = Decoder.decodeInstruction(cp.host, Int(va & 0xFFF))
        return String(format: "jit %08x op %d raw %08x", t[i], Int(d.op.rawValue), d.raw)
    }
    #endif

    /// Translation epoch of a RAM page (see `PendingBlock`).
    func jitEpoch(_ ppn: Int) -> UInt32 {
        return jitGens.map { $0[2 * ppn + 1] } ?? 0
    }

    /// Make the page of `s.pc` the current decoded page. Returns false when an
    /// exception was raised or a firmware gate ran instead.
    @inline(never) func enterDecodedPage() -> Bool {
        let pc = s.pointee.pc
        if (pc & 1) != 0 {
            raiseException(Cause.instMisaligned, pc)
            return false
        }
        let vpn = pc &>> 12
        let xe = s.pointee.xTLB! + Hart.tlbIndex(vpn)
        var page: UnsafeMutableRawPointer
        if xe.pointee.tag == vpn, let h = xe.pointee.host {
            page = h
        } else if tlbPromote(xe, vpn) {
            page = xe.pointee.host!
        } else {
            guard let pa = translate(pc, Hart.accFetch) else { return false }
            if bus.isGate(pa) {
                if let g = gateHook { g(self, pa) } else { raiseException(Cause.instAccessFault, pc) }
                return false
            }
            guard let hp = bus.hostPointer(pa) else {
                raiseException(Cause.instAccessFault, pc)
                return false
            }
            page = hp - Int(truncatingIfNeeded: pa & 0xFFF)
            tlbDemote(xe, vpn)
            xe.pointee.tag = vpn
            xe.pointee.host = page
        }
        s.pointee.decPage = decodedSlots(page)
        s.pointee.decHost = page
        s.pointee.decBase = vpn &<< 12
        if jitInstall != nil {
            let ppn = ramPageNumber(page)
            s.pointee.decJit = ppn >= 0 ? jitTable(ppn) : nil
        }
        return true
    }

    /// Decode the instruction for `slot` of the current decoded `page`.
    @inline(never) func decodeSlot(_ slot: UnsafeMutablePointer<DInst>, _ page: UnsafeMutablePointer<DInst>) {
        slot.pointee = Decoder.decodeInstruction(s.pointee.decHost!, (slot - page) &* 2)
    }
}

extension Decoder {
    /// Decode the instruction at byte offset `o` of a host page.
    static func decodeInstruction(_ host: UnsafeMutableRawPointer, _ o: Int) -> DInst {
        let lo = UInt32((host + o).assumingMemoryBound(to: UInt16.self).pointee)
        if (lo & 3) != 3 {
            let inst = RVC.table[Int(truncatingIfNeeded: lo)]
            if inst == 0 {
                var d = DInst()
                d.op = .legacy
                d.raw = lo
                d.len = 2
                return d
            }
            var d = Decoder.decode(inst, raw: lo, len: 2)
            d.op = Decoder.compressedForm(d.op)
            return d
        }
        if o > 0xFFC {
            // A 32-bit instruction that crosses into the next page.
            var d = DInst()
            d.op = .legacy
            d.raw = lo
            d.len = 4
            return d
        }
        let inst = lo | (UInt32((host + o + 2).assumingMemoryBound(to: UInt16.self).pointee) &<< 16)
        return Decoder.decode(inst, raw: inst, len: 4)
    }
}
