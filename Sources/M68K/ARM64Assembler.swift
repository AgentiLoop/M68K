// AArch64 instruction encodings (Arm Architecture Reference Manual for A-profile, section C6,
// A64 base instructions) for the 68040 block compiler.

#if arch(arm64)

/// AArch64 machine code, a word at a time, with branches to labels resolved at the end.
/// Ported from BeigeBox's PowerPC compiler (Sources/BeigeBoxCore/PowerPC750+JIT.swift).
struct ARM64Assembler {
    var code: [UInt32] = []
    /// Whether memory accesses get the inline direct-memory path (MC68040BlockCompiler).
    var directAccess = false
    private var labels: [Int] = []
    private var fixups: [(at: Int, label: Int, bits: Int)] = []

    // Condition codes.
    static let eq: UInt32 = 0, ne: UInt32 = 1, cs: UInt32 = 2, cc: UInt32 = 3, mi: UInt32 = 4, pl: UInt32 = 5
    static let vs: UInt32 = 6, vc: UInt32 = 7, hi: UInt32 = 8, ls: UInt32 = 9, ge: UInt32 = 10, lt: UInt32 = 11
    static let gt: UInt32 = 12, le: UInt32 = 13

    /// The register that holds the register block (`MC68040RegisterBlock.base`), and the
    /// bytes of it whose values `ldr` may take from the register last stored there.
    let block: UInt32
    let forwarded: Range<Int>
    private(set) var callsHelper = false
    private var forwardedStore: (register: UInt32, offset: Int)?

    init(block: UInt32 = 19, forwarded: Range<Int> = 0..<64) {
        self.block = block
        self.forwarded = forwarded
    }

    /// Where the assembler stands, to go back to when an instruction turns out not to compile.
    struct Checkpoint { let code: Int, labels: Int, fixups: Int, callsHelper: Bool }
    var checkpoint: Checkpoint { Checkpoint(code: code.count, labels: labels.count, fixups: fixups.count, callsHelper: callsHelper) }
    mutating func rollBack(to point: Checkpoint) {
        code.removeSubrange(point.code...)
        labels.removeSubrange(point.labels...)
        fixups.removeSubrange(point.fixups...)
        callsHelper = point.callsHelper
        forwardedStore = nil
    }

    /// Empty again, keeping the room the arrays have grown to (for the next block).
    mutating func reset() {
        code.removeAll(keepingCapacity: true)
        labels.removeAll(keepingCapacity: true)
        fixups.removeAll(keepingCapacity: true)
        callsHelper = false
        forwardedStore = nil
    }

    mutating func label() -> Int { labels.append(-1); return labels.count - 1 }
    mutating func bind(_ label: Int) { forwardedStore = nil; labels[label] = code.count }
    mutating func emit(_ word: UInt32) { forwardedStore = nil; code.append(word) }

    mutating func movImm(_ rd: UInt32, _ value: UInt32) {
        emit(0x5280_0000 | (value & 0xFFFF) << 5 | rd)
        if value >> 16 != 0 { emit(0x72A0_0000 | (value >> 16) << 5 | rd) }
    }
    mutating func ldr(_ rt: UInt32, _ base: UInt32, _ offset: Int) {
        // Write-through reuse: memory stays current for every exit and helper. Any
        // instruction emitted in between, or a branch target, forgets the value.
        if base == block, rt != 31, let stored = forwardedStore, stored.offset == offset {
            movReg(rt, stored.register) // also clears the upper half, as ldr w does
            return
        }
        emit(0xB940_0000 | UInt32(offset / 4) << 10 | base << 5 | rt)
    }
    mutating func str(_ rt: UInt32, _ base: UInt32, _ offset: Int) {
        emit(0xB900_0000 | UInt32(offset / 4) << 10 | base << 5 | rt)
        if base == block, rt != block, rt != 31, forwarded.contains(offset), offset % 4 == 0 {
            forwardedStore = (rt, offset)
        }
    }
    mutating func ldrX(_ rt: UInt32, _ base: UInt32, _ offset: Int) { emit(0xF940_0000 | UInt32(offset / 8) << 10 | base << 5 | rt) }
    mutating func addReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x0B00_0000 | rm << 16 | rn << 5 | rd) }
    mutating func subReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x4B00_0000 | rm << 16 | rn << 5 | rd) }
    mutating func cmpReg(_ rn: UInt32, _ rm: UInt32) { emit(0x6B00_0000 | rm << 16 | rn << 5 | 31) }
    mutating func addImm(_ rd: UInt32, _ rn: UInt32, _ imm: UInt32) { emit(0x1100_0000 | imm << 10 | rn << 5 | rd) }
    mutating func subImm(_ rd: UInt32, _ rn: UInt32, _ imm: UInt32) { emit(0x5100_0000 | imm << 10 | rn << 5 | rd) }
    mutating func cmpImm(_ rn: UInt32, _ imm: UInt32) { emit(0x7100_0000 | imm << 10 | rn << 5 | 31) }
    mutating func andReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x0A00_0000 | rm << 16 | rn << 5 | rd) }
    mutating func bicReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x0A20_0000 | rm << 16 | rn << 5 | rd) }
    mutating func orrReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x2A00_0000 | rm << 16 | rn << 5 | rd) }
    mutating func eorReg(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { emit(0x4A00_0000 | rm << 16 | rn << 5 | rd) }
    mutating func orrLsl(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32, _ shift: UInt32) { emit(0x2A00_0000 | rm << 16 | shift << 10 | rn << 5 | rd) }
    mutating func orrLsr(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32, _ shift: UInt32) { emit(0x2A40_0000 | rm << 16 | shift << 10 | rn << 5 | rd) }
    mutating func movReg(_ rd: UInt32, _ rm: UInt32) { emit(0x2A00_03E0 | rm << 16 | rd) }
    mutating func movX(_ rd: UInt32, _ rm: UInt32) { emit(0xAA00_03E0 | rm << 16 | rd) }
    mutating func lslImm(_ rd: UInt32, _ rn: UInt32, _ shift: UInt32) { emit(0x5300_0000 | ((32 - shift) & 31) << 16 | (31 - shift) << 10 | rn << 5 | rd) }
    mutating func lsrImm(_ rd: UInt32, _ rn: UInt32, _ shift: UInt32) { emit(0x5300_0000 | shift << 16 | 31 << 10 | rn << 5 | rd) }
    mutating func sxth(_ rd: UInt32, _ rn: UInt32) { emit(0x1300_3C00 | rn << 5 | rd) }
    mutating func sxtb(_ rd: UInt32, _ rn: UInt32) { emit(0x1300_1C00 | rn << 5 | rd) }
    mutating func csel(_ rd: UInt32, _ rn: UInt32, _ rm: UInt32, _ condition: UInt32) { emit(0x1A80_0000 | rm << 16 | condition << 12 | rn << 5 | rd) }
    /// rd = condition ? 1 : 0.
    mutating func cset(_ rd: UInt32, _ condition: UInt32) { emit(0x1A9F_07E0 | (condition ^ 1) << 12 | rd) }
    mutating func blr(_ rn: UInt32) { callsHelper = true; emit(0xD63F_0000 | rn << 5) }
    mutating func ret() { emit(0xD65F_03C0) }

    mutating func b(_ label: Int) { fixups.append((code.count, label, 26)); emit(0x1400_0000) }
    mutating func bCond(_ condition: UInt32, _ label: Int) { fixups.append((code.count, label, 19)); emit(0x5400_0000 | condition) }
    mutating func cbz(_ rt: UInt32, _ label: Int) { fixups.append((code.count, label, 19)); emit(0x3400_0000 | rt) }
    mutating func cbnz(_ rt: UInt32, _ label: Int) { fixups.append((code.count, label, 19)); emit(0x3500_0000 | rt) }
    /// Tests bit `bit` (0...63) of register `rt`.
    mutating func tbz(_ rt: UInt32, _ bit: UInt32, _ label: Int) { fixups.append((code.count, label, 14)); emit(0x3600_0000 | (bit >> 5) << 31 | (bit & 31) << 19 | rt) }
    mutating func tbnz(_ rt: UInt32, _ bit: UInt32, _ label: Int) { fixups.append((code.count, label, 14)); emit(0x3700_0000 | (bit >> 5) << 31 | (bit & 31) << 19 | rt) }

    /// Fill in the branches once every label is bound.
    mutating func resolve() {
        for fixup in fixups {
            let distance = UInt32(truncatingIfNeeded: labels[fixup.label] - fixup.at)
            switch fixup.bits {
            case 26: code[fixup.at] |= distance & 0x03FF_FFFF
            case 19: code[fixup.at] |= (distance & 0x7FFFF) << 5
            default: code[fixup.at] |= (distance & 0x3FFF) << 5
            }
        }
    }
}

#endif
