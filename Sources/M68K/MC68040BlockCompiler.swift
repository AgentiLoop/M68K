// Manual: M68000PRM section 4 (MOVE, MOVEA, MOVEQ, ADD, ADDA, ADDQ, SUB, SUBA, SUBQ, CMP, CMPA,
//   AND, OR, EOR, NOT, NEG, CLR, TST, SWAP, EXT, EXTB, EXG and their condition codes); Arm
//   Architecture Reference Manual for A-profile, section C6 (the A64 instructions emitted).

#if arch(arm64)

/// Turns runs of one-word 68040 instructions that only read and write data and address
/// registers into AArch64 code working on an `MC68040RegisterBlock`. Each instruction does
/// exactly what the interpreter does, condition codes included; `MC68040BlockCompilerTests`
/// compares the two on random programs.
///
/// Operations on bytes and words are done on values shifted to the top of a 32-bit host
/// register, so the host's N, Z, C and V are the 68K's for that size. After a subtraction
/// the host's carry means "no borrow", the opposite of the 68K's C.
///
/// The compiled function takes the register block's address and returns the number of
/// instructions done; it moves the PC past them. It calls nothing and uses no stack.
enum MC68040BlockCompiler {
    typealias Entry = @convention(c) (UnsafeMutableRawPointer) -> UInt32
    static let maxInstructions = 64

    private static let status = MC68040RegisterBlock.statusOffset
    private static func d(_ register: Int) -> Int { MC68040RegisterBlock.dataOffset + register * 4 }
    private static func a(_ register: Int) -> Int { MC68040RegisterBlock.addressOffset + register * 4 }

    /// Whether this compiler makes host code for `opcode`.
    static func compiles(_ opcode: UInt16) -> Bool {
        var scratch = ARM64Assembler(block: 0)
        return emit(opcode, &scratch)
    }

    /// Code for the longest run at the start of `opcodes` that compiles (at most
    /// `maxInstructions`), and its length; no code when the first does not compile.
    static func assemble(_ opcodes: [UInt16]) -> (code: [UInt32], count: Int) {
        var asm = ARM64Assembler(block: 0)
        var count = 0
        for opcode in opcodes.prefix(maxInstructions) {
            var trial = asm
            guard emit(opcode, &trial) else { break }
            asm = trial
            count += 1
        }
        guard count > 0 else { return ([], 0) }
        asm.ldr(8, 0, MC68040RegisterBlock.pcOffset)
        asm.addImm(8, 8, UInt32(count * 2))
        asm.str(8, 0, MC68040RegisterBlock.pcOffset)
        asm.movImm(0, UInt32(count))
        asm.ret()
        asm.resolve()
        return (asm.code, count)
    }

    // MARK: - Pieces

    private static func adds(_ asm: inout ARM64Assembler, _ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { asm.emit(0x2B00_0000 | rm << 16 | rn << 5 | rd) }
    private static func subs(_ asm: inout ARM64Assembler, _ rd: UInt32, _ rn: UInt32, _ rm: UInt32) { asm.emit(0x6B00_0000 | rm << 16 | rn << 5 | rd) }
    private static func tst(_ asm: inout ARM64Assembler, _ rn: UInt32) { asm.emit(0x6A00_001F | rn << 16 | rn << 5) }
    /// Wd's low `bits` bits = Wn's low bits (bfi wd, wn, #0, #bits); Wn 31 is zero.
    private static func insert(_ asm: inout ARM64Assembler, _ rd: UInt32, _ rn: UInt32, bits: Int) {
        asm.emit(0x3300_0000 | UInt32(bits - 1) << 10 | rn << 5 | rd)
    }

    /// Byte count of a two-bit size field (0 byte, 1 word, 2 long).
    private static func bytes(_ field: Int) -> Int? { field < 3 ? 1 << field : nil }

    /// Replace `CCR & mask` with register `value`.
    private static func mergeCCR(_ asm: inout ARM64Assembler, _ value: UInt32, mask: UInt32) {
        asm.ldr(15, 0, status)
        asm.movImm(9, mask)
        asm.bicReg(15, 15, 9)
        asm.orrReg(15, 15, value)
        asm.str(15, 0, status)
    }

    /// N and Z from the host's flags, V and C cleared, X kept.
    private static func logicalFlags(_ asm: inout ARM64Assembler) {
        asm.cset(10, ARM64Assembler.mi)
        asm.cset(11, ARM64Assembler.eq)
        asm.lslImm(10, 10, 3)
        asm.orrLsl(10, 10, 11, 2)
        mergeCCR(&asm, 10, mask: 0x0F)
    }

    /// N, Z, V and C from the host's flags after an addition or subtraction; X = C if `extend`.
    private static func arithmeticFlags(_ asm: inout ARM64Assembler, subtract: Bool, extend: Bool) {
        asm.cset(10, ARM64Assembler.mi)
        asm.cset(11, ARM64Assembler.eq)
        asm.cset(12, ARM64Assembler.vs)
        asm.cset(14, subtract ? ARM64Assembler.cc : ARM64Assembler.cs)
        asm.orrLsl(13, 14, 12, 1)
        asm.orrLsl(13, 13, 11, 2)
        asm.orrLsl(13, 13, 10, 3)
        if extend { asm.orrLsl(13, 13, 14, 4) }
        mergeCCR(&asm, 13, mask: extend ? 0x1F : 0x0F)
    }

    /// Logical flags of the low `size` bytes of `value` (w17 is used for the shift).
    private static func testValue(_ asm: inout ARM64Assembler, _ value: UInt32, size: Int) {
        if size == 4 { tst(&asm, value) } else { asm.lslImm(17, value, UInt32(32 - size * 8)); tst(&asm, 17) }
        logicalFlags(&asm)
    }

    /// Store the low `size` bytes of `value` into data register `register`.
    private static func storeData(_ asm: inout ARM64Assembler, _ value: UInt32, _ register: Int, size: Int) {
        if size == 4 { asm.str(value, 0, d(register)); return }
        asm.ldr(11, 0, d(register))
        insert(&asm, 11, value, bits: size * 8)
        asm.str(11, 0, d(register))
    }

    /// `destination` (a data register) op= `source` in w9 at `size`, with the flags of an
    /// addition or subtraction; `store` false compares only.
    private static func arithmetic(_ asm: inout ARM64Assembler, destination: Int, size: Int,
                                   subtract: Bool, store: Bool, extend: Bool) {
        let shift = UInt32(32 - size * 8)
        asm.ldr(8, 0, d(destination))
        if size < 4 { asm.lslImm(8, 8, shift); asm.lslImm(9, 9, shift) }
        if subtract { subs(&asm, 16, 8, 9) } else { adds(&asm, 16, 8, 9) }
        arithmeticFlags(&asm, subtract: subtract, extend: extend)
        guard store else { return }
        if size < 4 { asm.lsrImm(16, 16, shift) }
        storeData(&asm, 16, destination, size: size)
    }

    // MARK: - Instructions

    /// Code for one instruction; false (and possibly partial code) when it is not compiled.
    private static func emit(_ opcode: UInt16, _ asm: inout ARM64Assembler) -> Bool {
        let op = Int(opcode)
        let low = op & 7, mode = (op >> 3) & 7, high = (op >> 9) & 7
        let sizeField = (op >> 6) & 3

        switch op >> 12 {
        case 0x7 where op & 0x100 == 0: // MOVEQ
            asm.movImm(8, UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: op))))
            asm.str(8, 0, d(high))
            testValue(&asm, 8, size: 4)
            return true

        case 0x1, 0x2, 0x3: // MOVE, MOVEA from Dn or An
            let size = op >> 12 == 1 ? 1 : op >> 12 == 3 ? 2 : 4
            let destinationMode = (op >> 6) & 7
            guard mode <= 1, destinationMode <= 1, !(size == 1 && (mode == 1 || destinationMode == 1)) else { return false }
            asm.ldr(8, 0, mode == 0 ? d(low) : a(low))
            if destinationMode == 1 {
                if size == 2 { asm.sxth(8, 8) }
                asm.str(8, 0, a(high))
            } else {
                testValue(&asm, 8, size: size)
                storeData(&asm, 8, high, size: size)
            }
            return true

        case 0x5 where sizeField != 3 && mode <= 1: // ADDQ, SUBQ to Dn or An
            let quick = UInt32(high == 0 ? 8 : high)
            let subtract = op & 0x100 != 0
            if mode == 1 {
                guard sizeField != 0 else { return false }
                asm.ldr(8, 0, a(low))
                if subtract { asm.subImm(8, 8, quick) } else { asm.addImm(8, 8, quick) }
                asm.str(8, 0, a(low))
                return true
            }
            asm.movImm(9, quick)
            arithmetic(&asm, destination: low, size: 1 << sizeField, subtract: subtract, store: true, extend: true)
            return true

        case 0x8, 0x9, 0xB, 0xC, 0xD:
            return emitGroup(op, &asm)

        case 0x4:
            return emitMiscellaneous(op, &asm)

        default:
            return false
        }
    }

    /// OR, SUB, SUBA, CMP, CMPA, EOR, AND, EXG, ADD, ADDA on registers.
    private static func emitGroup(_ op: Int, _ asm: inout ARM64Assembler) -> Bool {
        let low = op & 7, mode = (op >> 3) & 7, high = (op >> 9) & 7
        let opmode = (op >> 6) & 7
        let group = op >> 12
        guard mode <= 1 else { return false }

        if group == 0xC, opmode >= 5, op & 0xF1F8 == 0xC140 || op & 0xF1F8 == 0xC148 || op & 0xF1F8 == 0xC188 {
            // EXG Dx,Dy / Ax,Ay / Dx,Ay
            let first = op & 0xF1F8 == 0xC148 ? a(high) : d(high)
            let second = op & 0xF1F8 == 0xC140 ? d(low) : a(low)
            asm.ldr(8, 0, first)
            asm.ldr(9, 0, second)
            asm.str(9, 0, first)
            asm.str(8, 0, second)
            return true
        }

        let source = mode == 0 ? d(low) : a(low)
        if opmode == 3 || opmode == 7 { // ADDA, SUBA, CMPA (MULx/DIVx in groups 8 and C)
            guard group == 0x9 || group == 0xB || group == 0xD else { return false }
            asm.ldr(9, 0, source)
            if opmode == 3 { asm.sxth(9, 9) }
            asm.ldr(8, 0, a(high))
            switch group {
            case 0xD: asm.addReg(8, 8, 9); asm.str(8, 0, a(high))
            case 0x9: asm.subReg(8, 8, 9); asm.str(8, 0, a(high))
            default: subs(&asm, 31, 8, 9); arithmeticFlags(&asm, subtract: true, extend: false)
            }
            return true
        }

        let size = 1 << (opmode & 3)
        if opmode >= 4 { // to <ea>: only EOR Dx,Dy has a register destination here
            guard group == 0xB, mode == 0 else { return false }
            asm.ldr(8, 0, d(high))
            asm.ldr(9, 0, d(low))
            asm.eorReg(16, 9, 8)
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, low, size: size)
            return true
        }
        guard !(mode == 1 && (size == 1 || group == 0x8 || group == 0xC)) else { return false }
        asm.ldr(9, 0, source)
        switch group {
        case 0xD: arithmetic(&asm, destination: high, size: size, subtract: false, store: true, extend: true)
        case 0x9: arithmetic(&asm, destination: high, size: size, subtract: true, store: true, extend: true)
        case 0xB: arithmetic(&asm, destination: high, size: size, subtract: true, store: false, extend: false)
        default: // OR, AND
            asm.ldr(8, 0, d(high))
            if group == 0x8 { asm.orrReg(16, 8, 9) } else { asm.andReg(16, 8, 9) }
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, high, size: size)
        }
        return true
    }

    /// CLR, NEG, NOT, TST, SWAP, EXT, EXTB on a data register.
    private static func emitMiscellaneous(_ op: Int, _ asm: inout ARM64Assembler) -> Bool {
        let register = op & 7
        switch op & 0xFFF8 {
        case 0x4840: // SWAP
            asm.ldr(8, 0, d(register))
            asm.emit(0x1388_4108) // ror w8, w8, #16 (extr w8, w8, w8, #16)
            asm.str(8, 0, d(register))
            testValue(&asm, 8, size: 4)
            return true
        case 0x4880, 0x48C0, 0x49C0: // EXT.W, EXT.L, EXTB.L
            asm.ldr(8, 0, d(register))
            if op & 0xFFF8 == 0x48C0 { asm.sxth(8, 8) } else { asm.sxtb(8, 8) }
            let size = op & 0xFFF8 == 0x4880 ? 2 : 4
            testValue(&asm, 8, size: size)
            storeData(&asm, 8, register, size: size)
            return true
        default:
            break
        }
        guard (op >> 3) & 7 == 0, let size = bytes((op >> 6) & 3) else { return false }
        switch op & 0xFF00 {
        case 0x4200: // CLR
            storeData(&asm, 31, register, size: size)
            asm.movImm(13, 4)
            mergeCCR(&asm, 13, mask: 0x0F)
        case 0x4400: // NEG
            asm.ldr(8, 0, d(register))
            let shift = UInt32(32 - size * 8)
            if size < 4 { asm.lslImm(8, 8, shift) }
            subs(&asm, 16, 31, 8)
            arithmeticFlags(&asm, subtract: true, extend: true)
            if size < 4 { asm.lsrImm(16, 16, shift) }
            storeData(&asm, 16, register, size: size)
        case 0x4600: // NOT
            asm.ldr(8, 0, d(register))
            asm.emit(0x2A28_03F0) // orn w16, wzr, w8
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, register, size: size)
        case 0x4A00: // TST
            asm.ldr(8, 0, d(register))
            testValue(&asm, 8, size: size)
        default:
            return false
        }
        return true
    }
}

#endif
