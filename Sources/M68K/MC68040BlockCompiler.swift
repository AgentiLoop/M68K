// Manual: M68000PRM section 4 (MOVE, MOVEA, MOVEQ, ADD, ADDA, ADDQ, SUB, SUBA, SUBQ, CMP, CMPA,
//   AND, OR, EOR, NOT, NEG, CLR, TST, SWAP, EXT, EXTB, EXG and their condition codes) and
//   section 2.2 (the addressing modes (An), (An)+, -(An), (d16,An)); Arm Architecture Reference
//   Manual for A-profile, section C6 (the A64 instructions emitted), and the AAPCS64 (which
//   registers a called function keeps).

#if arch(arm64)

/// Turns runs of 68040 instructions into AArch64 code working on an `MC68040RegisterBlock`:
/// one-word instructions on data and address registers, MOVE/MOVEA whose operands are
/// registers or memory through (An), (An)+, -(An) and (d16,An), and Bcc, BRA and DBcc (a
/// branch taken leaves the block at its target; one not taken goes on in the block). Each instruction does
/// exactly what the interpreter does, condition codes included; `MC68040BlockCompilerTests`
/// and `MC68040BlockRunTests` compare the two.
///
/// Operations on bytes and words are done on values shifted to the top of a 32-bit host
/// register, so the host's N, Z, C and V are the 68K's for that size. After a subtraction
/// the host's carry means "no borrow", the opposite of the 68K's C.
///
/// Memory is read and written by calling the register block's helpers 0 (load) and 1
/// (store) with the context pointer the block was called with (see `MC68040BlockCache`).
/// A helper that answers "not done" (a fault, or anything the interpreter must do itself)
/// ends the block before that instruction, with none of it done: addresses are worked out
/// in host registers and the address registers are written only after the last access.
/// A helper that answers "done, stop" (a device was touched, or the block's own code was
/// written) ends the block after that instruction.
///
/// The compiled function takes the register block's and the context's addresses and
/// returns the number of instructions done; the PC in the block is left at the next one.
enum MC68040BlockCompiler {
    typealias Entry = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?, UInt32) -> UInt32
    static let maxInstructions = 32
    static let loadHelper = 0, storeHelper = 1, interpretHelper = 2, controlHelper = 3

    /// Host registers: x19 the register block, x20 the context, w21/w22 the source and
    /// destination addresses, w23 the value moved, w24/w25 the updated source and
    /// destination address registers, w26 nonzero once a helper asked to stop.
    private static let block: UInt32 = 19
    private static let status = MC68040RegisterBlock.statusOffset
    private static func d(_ register: Int) -> Int { MC68040RegisterBlock.dataOffset + register * 4 }
    private static func a(_ register: Int) -> Int { MC68040RegisterBlock.addressOffset + register * 4 }

    /// A way out of the block: `count` instructions done in this pass, the PC to leave at.
    /// A loop exit is a branch taken to the block's own start: the block goes round again
    /// when the run has room for another whole pass.
    fileprivate struct Exit {
        let label: Int; let count: Int; let pc: UInt32; var loop = false
        /// A target only known when the block runs (RTS, JSR, JMP): the host register holding it.
        var register: UInt32? = nil
    }

    /// Words (opcode and extension words) of the instruction that starts with `opcode`, or 0
    /// when it is not compiled.
    static func length(_ opcode: UInt16) -> Int {
        var scratch = ARM64Assembler(block: block)
        var exits: [Exit] = []
        return emit([opcode, 0, 0, 0, 0], index: 0, pc: 0, start: 1, &scratch, &exits) ?? 0
    }

    static func compiles(_ opcode: UInt16) -> Bool { length(opcode) > 0 }

    /// One word, no memory access and no branch: code that needs no context and calls nothing.
    static func registerOnly(_ opcode: UInt16) -> Bool {
        // MOVE SR,Dn leaves the block in user mode: not a plain register instruction.
        guard !isBranch(opcode), !endsBlock(opcode), opcode & 0xFFF8 != 0x40C0 else { return false }
        var scratch = ARM64Assembler(block: block)
        var exits: [Exit] = []
        return emit([opcode], index: 0, pc: 0, start: 1, &scratch, &exits) == 1 && !scratch.callsHelper
    }

    /// Code for the longest run of instructions at the start of `words` (at most
    /// `maxInstructions`) that compiles, the block running at `pc`: the code, how many
    /// instructions and how many words it covers. No code when the first does not compile.
    ///
    /// With `interpreting`, an instruction that does not compile after at least one that does
    /// is run by calling helper 2 (the interpreter's `execute`, through `MC68040BlockCache`)
    /// with its PC in the register block; the block then ends at the PC the interpreter left.
    /// Helper 2 answers 0 when it ran the instruction, nonzero when the block must leave
    /// before it.
    /// With `directAccess`, loads and stores first try the direct memory table inline.
    static func assemble(_ words: [UInt16], pc: UInt32, interpreting: Bool = false,
                         directAccess: Bool = false) -> (code: [UInt32], count: Int, words: Int) {
        var scratch = Scratch()
        let (count, used) = assemble(words, pc: pc, interpreting: interpreting, directAccess: directAccess, scratch: &scratch)
        return (count > 0 ? scratch.asm.code : [], count, used)
    }

    /// What `assemble` works in, kept by a caller that compiles one block after another so
    /// that its arrays are not made again for each block.
    struct Scratch {
        var asm = ARM64Assembler(block: block)
        fileprivate var exits: [Exit] = []
        fileprivate var window: [UInt16] = []
        init() {}
    }

    /// `assemble`, the code left in `scratch.asm.code` (only meaningful when `count` > 0).
    static func assemble(_ words: [UInt16], pc: UInt32, interpreting: Bool, directAccess: Bool,
                         scratch: inout Scratch) -> (count: Int, words: Int) {
        scratch.asm.reset()
        scratch.exits.removeAll(keepingCapacity: true)
        scratch.asm.directAccess = directAccess
        return assembleBody(words, pc: pc, interpreting: interpreting,
                            asm: &scratch.asm, exits: &scratch.exits, window: &scratch.window)
    }

    private static func assembleBody(_ words: [UInt16], pc: UInt32, interpreting: Bool, asm: inout ARM64Assembler,
                                     exits: inout [Exit], window: inout [UInt16]) -> (count: Int, words: Int) {
        // Every block saves the callee-saved registers it may use (x19-x28): blocks without
        // memory access use some of them too (w23 for an immediate, w25 for LEA/JMP), and a
        // caller that runs blocks one after another keeps its own values there.
        asm.emit(0xA9BA_7BFD)                  // stp x29, x30, [sp, #-96]!
        asm.emit(0xA901_53F3)                  // stp x19, x20, [sp, #16]
        asm.emit(0xA902_5BF5)                  // stp x21, x22, [sp, #32]
        asm.emit(0xA903_63F7)                  // stp x23, x24, [sp, #48]
        asm.emit(0xA904_6BF9)                  // stp x25, x26, [sp, #64]
        asm.emit(0xA905_73FB)                  // stp x27, x28, [sp, #80]
        asm.movX(19, 0)
        asm.movX(20, 1)
        asm.movImm(26, 0)
        asm.movImm(27, 0)
        asm.movReg(28, 2)
        var used = 0, count = 0, address = pc
        let top = asm.label()
        asm.bind(top)
        while count < maxInstructions && used < words.count {
            // The run's limit: instructions done (w27 for earlier passes, plus `count`) must be
            // below it (w28) for this one to run; otherwise the block leaves before it.
            let full = asm.label()
            exits.append(Exit(label: full, count: count, pc: address))
            asm.addImm(9, 27, UInt32(count))
            asm.cmpReg(9, 28)
            asm.bCond(ARM64Assembler.cs, full)
            // Emitted in place; an instruction that does not compile is taken back out.
            let point = asm.checkpoint, exitCount = exits.count
            let first = words[used]
            window.removeAll(keepingCapacity: true)
            window.append(contentsOf: words[used..<min(used + 12, words.count)])
            guard let consumed = emit(window, index: count, pc: address, start: pc, &asm, &exits) else {
                asm.rollBack(to: point)
                exits.removeSubrange(exitCount...)
                // An instruction cut off by the end of the words it was given is left for the
                // block that starts at it, which has all its words, rather than interpreted.
                if interpreting && count > 0 && !cutOff(words, at: used) {
                    asm.movImm(8, address)
                    asm.str(8, block, MC68040RegisterBlock.pcOffset)
                    asm.movX(0, 20)
                    asm.movImm(1, UInt32(count))
                    asm.addReg(1, 1, 27)
                    asm.ldrX(16, block, MC68040RegisterBlock.helperOffset + interpretHelper * 8)
                    asm.blr(16)
                    let before = asm.label(), after = asm.label()
                    exits.append(Exit(label: before, count: count, pc: address))
                    asm.cbnz(0, before)
                    asm.ldr(8, block, MC68040RegisterBlock.pcOffset)
                    exits.append(Exit(label: after, count: count + 1, pc: 0, register: 8))
                    asm.b(after)
                    count += 1
                    used += 1
                }
                break
            }
            used += consumed
            count += 1
            address &+= UInt32(consumed * 2)
            if endsBlock(first) { break }
        }
        guard count > 0 else { return (0, 0) }
        // w27: instructions done in the passes before this one; w28: the run's limit.
        let loops = exits.contains { $0.loop }
        let leave = asm.label()
        leaveBlock(&asm, count: count, pc: address, leave, loops: loops)
        for exit in exits {
            asm.bind(exit.label)
            if exit.loop {
                asm.addImm(27, 27, UInt32(exit.count))
                asm.b(top)
            } else {
                leaveBlock(&asm, count: exit.count, pc: exit.pc, leave, loops: loops, register: exit.register)
            }
        }
        asm.bind(leave)
        asm.emit(0xA945_73FB)                  // ldp x27, x28, [sp, #80]
        asm.emit(0xA944_6BF9)                  // ldp x25, x26, [sp, #64]
        asm.emit(0xA943_63F7)                  // ldp x23, x24, [sp, #48]
        asm.emit(0xA942_5BF5)                  // ldp x21, x22, [sp, #32]
        asm.emit(0xA941_53F3)                  // ldp x19, x20, [sp, #16]
        asm.emit(0xA8C6_7BFD)                  // ldp x29, x30, [sp], #96
        asm.ret()
        asm.resolve()
        return (count, used)
    }

    /// Whether the instruction at `words[used]` would compile with more words than `words`
    /// has after it (the rest taken as zero): it was cut off rather than not compiled.
    private static func cutOff(_ words: [UInt16], at used: Int) -> Bool {
        let left = words.count - used
        guard left < 12 else { return false }
        var scratch = ARM64Assembler(block: block)
        var exits: [Exit] = []
        let padded = Array(words[used...]) + [UInt16](repeating: 0, count: 12 - left)
        return emit(padded, index: 0, pc: 0, start: 1, &scratch, &exits) != nil
    }

    /// Set the PC, report `count` instructions of this pass (and those of earlier passes,
    /// in a block that loops) done and return.
    private static func leaveBlock(_ asm: inout ARM64Assembler, count: Int, pc: UInt32, _ leave: Int, loops: Bool,
                                   register: UInt32? = nil) {
        if let register {
            asm.str(register, block, MC68040RegisterBlock.pcOffset)
        } else {
            asm.movImm(8, pc)
            asm.str(8, block, MC68040RegisterBlock.pcOffset)
        }
        asm.movImm(0, UInt32(count))
        if loops { asm.addReg(0, 0, 27) }
        asm.b(leave)
    }

    /// Bcc/BRA or DBcc.
    static func isBranch(_ opcode: UInt16) -> Bool { opcode >> 12 == 6 || opcode & 0xF0F8 == 0x50C8 }

    /// BRA: nothing after it in a block runs.
    /// BRA, BSR, RTS, JSR, JMP: nothing after it in a block runs.
    static func endsBlock(_ opcode: UInt16) -> Bool {
        opcode & 0xFE00 == 0x6000 || opcode == 0x4E75 || opcode & 0xFF80 == 0x4E80 || writesStatus(opcode)
    }

    /// MOVE Dn/#data,SR and ORI/ANDI/EORI #data,SR: the interrupt mask may change, so the run
    /// loop must look at it at once.
    static func writesStatus(_ opcode: UInt16) -> Bool {
        opcode & 0xFFF8 == 0x46C0 || opcode == 0x46FC || opcode == 0x007C || opcode == 0x027C || opcode == 0x0A7C
    }

    // MARK: - Pieces

    /// The host's NZCV from the 68K's CCR, C inverted, so that each 68K condition (2...15)
    /// is one host condition: `hostCondition`.
    private static func loadHostFlags(_ asm: inout ARM64Assembler) {
        asm.ldr(9, block, status)
        asm.lslImm(10, 9, 28)                      // N to bit 31, Z to bit 30
        asm.movImm(13, 0xC000_0000)
        asm.andReg(10, 10, 13)
        asm.movImm(13, 1)
        asm.eorReg(11, 9, 13)
        asm.andReg(11, 11, 13)
        asm.orrLsl(10, 10, 11, 29)                 // not C to bit 29
        asm.lsrImm(12, 9, 1)
        asm.andReg(12, 12, 13)
        asm.orrLsl(10, 10, 12, 28)                 // V to bit 28
        asm.emit(0xD51B_420A)                      // msr nzcv, x10
    }

    /// The host condition that holds after `loadHostFlags` when 68K condition `condition` does.
    private static func hostCondition(_ condition: Int) -> UInt32 {
        typealias A = ARM64Assembler
        return [0, 0, A.hi, A.ls, A.cs, A.cc, A.ne, A.eq, A.vc, A.vs, A.pl, A.mi, A.ge, A.lt, A.gt, A.le][condition]
    }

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
        asm.ldr(15, block, status)
        asm.movImm(9, mask)
        asm.bicReg(15, 15, 9)
        asm.orrReg(15, 15, value)
        asm.str(15, block, status)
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
        if size == 4 { asm.str(value, block, d(register)); return }
        asm.ldr(11, block, d(register))
        insert(&asm, 11, value, bits: size * 8)
        asm.str(11, block, d(register))
    }

    /// `destination` (a data register) op= `source` in w9 at `size`, with the flags of an
    /// addition or subtraction; `store` false compares only.
    private static func arithmetic(_ asm: inout ARM64Assembler, destination: Int, size: Int,
                                   subtract: Bool, store: Bool, extend: Bool) {
        let shift = UInt32(32 - size * 8)
        asm.ldr(8, block, d(destination))
        if size < 4 { asm.lslImm(8, 8, shift); asm.lslImm(9, 9, shift) }
        if subtract { subs(&asm, 16, 8, 9) } else { adds(&asm, 16, 8, 9) }
        arithmeticFlags(&asm, subtract: subtract, extend: extend)
        guard store else { return }
        if size < 4 { asm.lsrImm(16, 16, shift) }
        storeData(&asm, 16, destination, size: size)
    }

    /// w`register` += the sign-extended word `displacement`.
    private static func addDisplacement(_ asm: inout ARM64Assembler, _ register: UInt32, _ displacement: UInt16) {
        let value = UInt32(bitPattern: Int32(Int16(bitPattern: displacement)))
        guard value != 0 else { return }
        asm.movImm(9, value)
        asm.addReg(register, register, 9)
    }

    /// The direct memory table entry of the logical page of w`address` in x10, and the
    /// tag that entry must hold, compared with the read (`write` false) or write tag; a
    /// mismatch, or an access that runs into the next page, branches to `slow`. Leaves the
    /// offset in the page in w13. (x9–x15 are free: the helper call they stand in for would
    /// have clobbered them.)
    private static func directEntry(_ asm: inout ARM64Assembler, address: UInt32, size: Int, write: Bool, slow: Int) {
        let table = MC68040RegisterBlock.directTableOffset
        asm.lsrImm(9, address, 12)                                   // w9: logical page
        asm.emit(0x1200_1400 | 9 << 5 | 10)                          // and w10, w9, #63
        asm.emit(0x8B00_0000 | 10 << 16 | 5 << 10 | block << 5 | 10) // add x10, x19, x10, lsl #5
        asm.ldr(11, 10, table + (write ? 4 : 0))
        asm.ldr(12, block, MC68040RegisterBlock.directTagBiasOffset)
        asm.emit(0x0B00_0000 | 9 << 16 | 1 << 10 | 12 << 5 | 12)     // add w12, w12, w9, lsl #1
        asm.cmpReg(11, 12)
        asm.bCond(ARM64Assembler.ne, slow)
        asm.emit(0x1200_2C00 | address << 5 | 13)                    // and w13, w`address`, #0xFFF
        if size > 1 {
            asm.cmpImm(13, UInt32(0x1000 - size))
            asm.bCond(ARM64Assembler.hi, slow)
        }
        asm.ldrX(14, 10, table + 8)                                  // x14: the page in host memory
    }

    /// Load `size` bytes at w21 into w23; a fault leaves the block before instruction `index`.
    /// Plain memory the direct table maps is read in place; anything else calls helper 0.
    private static func load(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, size: Int) {
        guard asm.directAccess else { return loadThroughHelper(&asm, &exits, index: index, pc: pc, size: size) }
        let slow = asm.label(), done = asm.label()
        directEntry(&asm, address: 21, size: size, write: false, slow: slow)
        switch size {
        case 1: asm.emit(0x3860_6800 | 13 << 16 | 14 << 5 | 23)      // ldrb w23, [x14, x13]
        case 2:
            asm.emit(0x7860_6800 | 13 << 16 | 14 << 5 | 23)          // ldrh w23, [x14, x13]
            asm.emit(0x5AC0_0400 | 23 << 5 | 23)                     // rev16 w23, w23
        default:
            asm.emit(0xB860_6800 | 13 << 16 | 14 << 5 | 23)          // ldr w23, [x14, x13]
            asm.emit(0x5AC0_0800 | 23 << 5 | 23)                     // rev w23, w23
        }
        asm.b(done)
        asm.bind(slow)
        loadThroughHelper(&asm, &exits, index: index, pc: pc, size: size)
        asm.bind(done)
    }

    /// With `alternate`, the helper makes the access in the space SFC names (MOVES).
    private static func loadThroughHelper(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, size: Int,
                                          alternate: Bool = false) {
        asm.movX(0, 20)
        asm.movReg(1, 21)
        asm.movImm(2, UInt32(size) | (alternate ? 8 : 0) | UInt32(index) << 8)
        asm.emit(0x0B1B_2042)                      // add w2, w2, w27, lsl #8
        asm.ldrX(16, block, MC68040RegisterBlock.helperOffset + loadHelper * 8)
        asm.blr(16)
        let fault = asm.label()
        exits.append(Exit(label: fault, count: index, pc: pc))
        asm.tbnz(0, 32, fault)
        asm.emit(0xD361_FC09)                      // lsr x9, x0, #33
        asm.orrReg(26, 26, 9)
        asm.movReg(23, 0)
    }

    /// Store the low `size` bytes of w23 at w22; a fault leaves the block before instruction `index`.
    /// Plain memory the direct table maps for writing is written in place, its page's counter
    /// and the count of direct stores advanced, unless the store touches the block's own words
    /// (which must end the block); anything else calls helper 1.
    private static func store(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, size: Int) {
        guard asm.directAccess else { return storeThroughHelper(&asm, &exits, index: index, pc: pc, size: size) }
        let slow = asm.label(), done = asm.label()
        directEntry(&asm, address: 22, size: size, write: true, slow: slow)
        // Overlap with [codeLow, codeHigh): w22 + size - 1 - low < high - low + size - 1.
        asm.ldr(15, block, MC68040RegisterBlock.codeLowOffset)
        asm.ldr(16, block, MC68040RegisterBlock.codeHighOffset)
        asm.subReg(16, 16, 15)
        asm.subReg(15, 22, 15)
        if size > 1 {
            asm.addImm(16, 16, UInt32(size - 1))
            asm.addImm(15, 15, UInt32(size - 1))
        }
        asm.cmpReg(15, 16)
        asm.bCond(ARM64Assembler.cc, slow)
        switch size {
        case 1: asm.emit(0x3820_6800 | 13 << 16 | 14 << 5 | 23)      // strb w23, [x14, x13]
        case 2:
            asm.emit(0x5AC0_0400 | 23 << 5 | 9)                      // rev16 w9, w23
            asm.emit(0x7820_6800 | 13 << 16 | 14 << 5 | 9)           // strh w9, [x14, x13]
        default:
            asm.emit(0x5AC0_0800 | 23 << 5 | 9)                      // rev w9, w23
            asm.emit(0xB820_6800 | 13 << 16 | 14 << 5 | 9)           // str w9, [x14, x13]
        }
        asm.ldrX(17, 10, MC68040RegisterBlock.directTableOffset + 16)
        asm.ldr(9, 17, 0)
        asm.addImm(9, 9, 1)
        asm.str(9, 17, 0)
        asm.ldr(9, block, MC68040RegisterBlock.directStoresOffset)
        asm.addImm(9, 9, 1)
        asm.str(9, block, MC68040RegisterBlock.directStoresOffset)
        asm.b(done)
        asm.bind(slow)
        storeThroughHelper(&asm, &exits, index: index, pc: pc, size: size)
        asm.bind(done)
    }

    /// With `alternate`, the helper makes the access in the space DFC names (MOVES).
    private static func storeThroughHelper(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, size: Int,
                                           alternate: Bool = false) {
        asm.movX(0, 20)
        asm.movReg(1, 22)
        asm.movReg(2, 23)
        asm.movImm(3, UInt32(size) | (alternate ? 8 : 0) | UInt32(index) << 8)
        asm.emit(0x0B1B_2063)                      // add w3, w3, w27, lsl #8
        asm.ldrX(16, block, MC68040RegisterBlock.helperOffset + storeHelper * 8)
        asm.blr(16)
        let fault = asm.label()
        exits.append(Exit(label: fault, count: index, pc: pc))
        asm.cmpImm(0, 1)
        asm.bCond(ARM64Assembler.eq, fault)
        asm.lsrImm(9, 0, 1)
        asm.orrReg(26, 26, 9)
    }

    // MARK: - Instructions

    /// Code for the instruction at the start of `words` (instruction `index` of the block, at
    /// `pc`): the number of words it took, or nil (with possibly partial code) when it is
    /// not compiled.
    private static func emit(_ words: [UInt16], index: Int, pc: UInt32, start: UInt32, _ asm: inout ARM64Assembler,
                             _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let low = op & 7, mode = (op >> 3) & 7, high = (op >> 9) & 7
        let sizeField = (op >> 6) & 3

        switch op >> 12 {
        case 0x7 where op & 0x100 == 0: // MOVEQ
            asm.movImm(8, UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: op))))
            asm.str(8, block, d(high))
            testValue(&asm, 8, size: 4)
            return 1

        case 0x1, 0x2, 0x3: // MOVE, MOVEA
            let size = op >> 12 == 1 ? 1 : op >> 12 == 3 ? 2 : 4
            let destinationMode = (op >> 6) & 7
            guard !(size == 1 && (mode == 1 || destinationMode == 1)) else { return nil }
            if mode <= 1 && destinationMode <= 1 {
                asm.ldr(8, block, mode == 0 ? d(low) : a(low))
                if destinationMode == 1 {
                    if size == 2 { asm.sxth(8, 8) }
                    asm.str(8, block, a(high))
                } else {
                    testValue(&asm, 8, size: size)
                    storeData(&asm, 8, high, size: size)
                }
                return 1
            }
            return emitMove(words, size: size, index: index, pc: pc, &asm, &exits)

        case 0x6: // Bcc, BRA; a branch taken leaves the block, one not taken goes on in it
            let condition = (op >> 8) & 15
            var displacement = UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: op)))
            var used = 1
            if op & 0xFF == 0xFF {
                guard words.count > 2 else { return nil }
                displacement = UInt32(words[1]) << 16 | UInt32(words[2])
                used = 3
            } else if op & 0xFF == 0 {
                guard words.count > 1 else { return nil }
                displacement = UInt32(bitPattern: Int32(Int16(bitPattern: words[1])))
                used = 2
            }
            let taken = asm.label()
            let target = pc &+ 2 &+ displacement
            if condition == 1 { // BSR: the return address onto the stack, then as BRA
                asm.movImm(23, pc &+ UInt32(used * 2))
                push(&asm, &exits, index: index, pc: pc)
                exits.append(Exit(label: taken, count: index + 1, pc: target))
                asm.b(taken)
                return used
            }
            exits.append(Exit(label: taken, count: index + 1, pc: target, loop: target == start))
            if condition == 0 {
                asm.b(taken)
            } else {
                loadHostFlags(&asm)
                asm.bCond(hostCondition(condition), taken)
            }
            return used

        case 0xE where sizeField != 3 && op & 0x20 == 0 && (op >> 3) & 3 <= 1:
            // LSL, LSR, ASL, ASR #1-8,Dn
            emitShift(op, &asm)
            return 1

        case 0xE where sizeField != 3:
            // ROL, ROR, ROXL, ROXR #1-8,Dn and every shift or rotate by a count in Dn
            emitShiftLoop(op, &asm)
            return 1

        case 0xE where op & 0xF8C0 == 0xE8C0: // BFTST, BFEXTU, BFCHG, BFEXTS, BFCLR, BFSET, BFINS
            return emitBitField(words, index: index, pc: pc, &asm, &exits)

        case 0x0 where mode >= 2 && (op & 0xFF00 == 0x0800 || op & 0xF100 == 0x0100):
            return emitBitInMemory(words, index: index, pc: pc, &asm, &exits)

        case 0x0 where op & 0xFF00 == 0x0E00 && sizeField != 3: // MOVES
            return emitMoves(words, index: index, pc: pc, &asm, &exits)

        case 0x0 where mode == 0 && (op & 0xFF00 == 0x0800 || op & 0xF100 == 0x0100):
            // BTST, BCHG, BCLR, BSET on Dn, the bit number (mod 32) immediate or in a register
            var used = 1
            if op & 0x0100 != 0 {
                asm.ldr(9, block, d(high))
                asm.movImm(10, 31)
                asm.andReg(9, 9, 10)
                asm.movImm(10, 1)
                asm.emit(0x1AC9_214A)              // lsl w10, w10, w9
            } else {
                guard words.count > 1 else { return nil }
                used = 2
                asm.movImm(10, UInt32(1) << UInt32(words[1] & 31))
            }
            asm.ldr(8, block, d(low))
            asm.andReg(11, 8, 10)
            asm.cmpImm(11, 0)
            asm.cset(12, ARM64Assembler.eq)
            asm.lslImm(12, 12, 2)
            mergeCCR(&asm, 12, mask: 4)
            switch sizeField {
            case 1: asm.eorReg(8, 8, 10)
            case 2: asm.bicReg(8, 8, 10)
            case 3: asm.orrReg(8, 8, 10)
            default: return used
            }
            asm.str(8, block, d(low))
            return used

        case 0x5 where op & 0xF0F8 == 0x50C8: // DBcc
            guard words.count > 1 else { return nil }
            let condition = (op >> 8) & 15
            guard condition != 0 else { return 2 } // DBT: the condition holds, nothing happens
            let target = pc &+ 2 &+ UInt32(bitPattern: Int32(Int16(bitPattern: words[1])))
            let finished = asm.label()
            if condition != 1 {
                loadHostFlags(&asm)
                asm.bCond(hostCondition(condition), finished)
            }
            asm.ldr(8, block, d(low))
            asm.subImm(9, 8, 1)
            insert(&asm, 8, 9, bits: 16)
            asm.str(8, block, d(low))
            asm.lslImm(10, 9, 16)                  // the counter's new low word, at the top
            asm.movImm(11, 0xFFFF_0000)
            asm.cmpReg(10, 11)
            let taken = asm.label()
            exits.append(Exit(label: taken, count: index + 1, pc: target, loop: target == start))
            asm.bCond(ARM64Assembler.ne, taken)
            asm.bind(finished)
            return 2

        case 0x5 where sizeField == 3 && mode == 0: // Scc Dn: the low byte all ones or zero, CCR kept
            let condition = (op >> 8) & 15
            switch condition {
            case 0: asm.movImm(9, 0xFF)
            case 1: asm.movImm(9, 0)
            default:
                loadHostFlags(&asm)
                asm.emit(0x5A9F_03E9 | (hostCondition(condition) ^ 1) << 12) // csetm w9, cond
            }
            storeData(&asm, 9, low, size: 1)
            return 1

        case 0x5 where sizeField != 3 && mode >= 2: // ADDQ, SUBQ to memory
            let quick = UInt32(high == 0 ? 8 : high)
            return emitReadModifyWrite(words, mode: mode, register: low, size: 1 << sizeField,
                                       operation: op & 0x100 != 0 ? .subtract : .add,
                                       index: index, pc: pc, &asm, &exits) { $0.movImm(9, quick) }

        case 0x5 where sizeField != 3 && mode <= 1: // ADDQ, SUBQ to Dn or An
            let quick = UInt32(high == 0 ? 8 : high)
            let subtract = op & 0x100 != 0
            if mode == 1 {
                guard sizeField != 0 else { return nil }
                asm.ldr(8, block, a(low))
                if subtract { asm.subImm(8, 8, quick) } else { asm.addImm(8, 8, quick) }
                asm.str(8, block, a(low))
                return 1
            }
            asm.movImm(9, quick)
            arithmetic(&asm, destination: low, size: 1 << sizeField, subtract: subtract, store: true, extend: true)
            return 1

        case 0x8, 0x9, 0xB, 0xC, 0xD:
            return emitGroup(words, index: index, pc: pc, &asm, &exits)

        case 0x4:
            if op == 0x4E71 { return 1 } // NOP
            if op & 0xFFF8 == 0x40C0 { // MOVE SR,Dn (privileged on the 68040)
                leaveUnlessSupervisor(&asm, &exits, index: index, pc: pc)
                asm.ldr(9, block, status)
                storeData(&asm, 9, low, size: 2)
                return 1
            }
            if op & 0xFFF8 == 0x46C0 || op == 0x46FC { // MOVE Dn/#data,SR
                var used = 1
                if op == 0x46FC {
                    guard words.count > 1 else { return nil }
                    used = 2
                }
                leaveUnlessSupervisor(&asm, &exits, index: index, pc: pc)
                if op == 0x46FC { asm.movImm(9, UInt32(words[1])) } else { asm.ldr(9, block, d(low)) }
                writeStatus(&asm, &exits, index: index, pc: pc, used: used)
                return used
            }
            if op == 0x4E7A { // MOVEC Rc,Rn (reads)
                guard words.count > 1, controlRegisters.contains(Int(words[1]) & 0xFFF) else { return nil }
                leaveUnlessSupervisor(&asm, &exits, index: index, pc: pc)
                asm.movX(0, 20)
                asm.movImm(1, UInt32(words[1]) & 0xFFF)
                asm.ldrX(16, block, MC68040RegisterBlock.helperOffset + controlHelper * 8)
                asm.blr(16)
                let target = (Int(words[1]) >> 12) & 7
                asm.str(0, block, words[1] & 0x8000 != 0 ? a(target) : d(target))
                return 2
            }
            if op & 0xFFC0 == 0x4C00 { return emitMultiplyLong(words, index: index, pc: pc, &asm, &exits) }
            if op & 0xFFC0 == 0x4C40 { return emitDivideLong(words, index: index, pc: pc, &asm, &exits) }
            if mode >= 2 && sizeField != 3 && (op & 0xFF00 == 0x4600 || op & 0xFF00 == 0x4400) { // NOT, NEG <ea>
                return emitReadModifyWrite(words, mode: mode, register: low, size: 1 << sizeField,
                                           operation: op & 0xFF00 == 0x4600 ? .eor : .negate,
                                           index: index, pc: pc, &asm, &exits) { $0.movImm(9, 0xFFFF_FFFF) }
            }
            if op & 0xFFC0 == 0x4AC0 && mode >= 2 && (mode <= 6 || (mode == 7 && low <= 1)) { // TAS <ea>
                var used = 1
                guard sourceOperand(words, &used, mode: mode, register: low, size: 1,
                                    index: index, pc: pc, &asm, &exits) != nil else { return nil }
                asm.lslImm(17, 23, 24)
                tst(&asm, 17)
                asm.cset(10, ARM64Assembler.mi)
                asm.cset(11, ARM64Assembler.eq)
                asm.lslImm(25, 10, 3)
                asm.orrLsl(25, 25, 11, 2)
                asm.movImm(9, 0x80)
                asm.orrReg(23, 23, 9)
                asm.movReg(22, 21)
                store(&asm, &exits, index: index, pc: pc, size: 1)
                if mode == 3 || mode == 4 { asm.str(24, block, a(low)) }
                mergeCCR(&asm, 25, mask: 0x0F)
                stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
                return used
            }
            if op & 0xFB80 == 0x4880 && mode >= 2 { // MOVEM (EXT is its mode 0)
                return emitMovem(words, index: index, pc: pc, &asm, &exits)
            }
            if op & 0xFFC0 == 0x4840 && mode >= 2 { // PEA: the address, then the push
                var used = 1
                guard controlAddress(words, &used, mode: mode, register: low, pc: pc, into: 23, &asm) else { return nil }
                push(&asm, &exits, index: index, pc: pc)
                stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
                return used
            }
            if op & 0xFFF8 == 0x4E50 { // LINK.W An,#d: push An (A7: the new A7), An = A7, A7 += d
                guard words.count > 1 else { return nil }
                asm.ldr(22, block, a(7))
                asm.subImm(22, 22, 4)
                if low == 7 { asm.movReg(23, 22) } else { asm.ldr(23, block, a(low)) }
                store(&asm, &exits, index: index, pc: pc, size: 4)
                if low != 7 { asm.str(22, block, a(low)) }
                asm.movReg(8, 22)
                addDisplacement(&asm, 8, words[1])
                asm.str(8, block, a(7))
                stopIfAsked(&asm, &exits, index: index, pc: pc, used: 2)
                return 2
            }
            if op & 0xFFF8 == 0x4E58 { // UNLK An: A7 = An + 4, An = the long at An
                asm.ldr(21, block, a(low))
                load(&asm, &exits, index: index, pc: pc, size: 4)
                asm.addImm(24, 21, 4)
                asm.str(24, block, a(7))
                asm.str(23, block, a(low))
                stopIfAsked(&asm, &exits, index: index, pc: pc, used: 1)
                return 1
            }
            if op & 0xFF00 == 0x4A00 && mode == 1 && (sizeField == 1 || sizeField == 2) { // TST.W/.L An
                asm.ldr(8, block, a(low))
                testValue(&asm, 8, size: 1 << sizeField)
                return 1
            }
            if op == 0x4E75 { // RTS
                asm.ldr(21, block, a(7))
                load(&asm, &exits, index: index, pc: pc, size: 4)
                asm.addImm(24, 21, 4)
                asm.str(24, block, a(7))
                let out = asm.label()
                exits.append(Exit(label: out, count: index + 1, pc: 0, register: 23))
                asm.b(out)
                return 1
            }
            if mode >= 2 && (op & 0xF1C0 == 0x41C0 || op & 0xFF80 == 0x4E80) { // LEA, JSR, JMP (EXTB.L is LEA's mode 0)
                var used = 1
                guard controlAddress(words, &used, mode: mode, register: low, pc: pc, into: 25, &asm) else { return nil }
                if op & 0xF1C0 == 0x41C0 { asm.str(25, block, a(high)); return used }
                if op & 0xFFC0 == 0x4E80 {
                    asm.movImm(23, pc &+ UInt32(used * 2))
                    push(&asm, &exits, index: index, pc: pc)
                }
                let out = asm.label()
                exits.append(Exit(label: out, count: index + 1, pc: 0, register: 25))
                asm.b(out)
                return used
            }
            if (mode >= 2 && op & 0xFF00 == 0x4A00) || (mode >= 2 && op & 0xFF00 == 0x4200) {
                return emitTestOrClear(words, index: index, pc: pc, &asm, &exits)
            }
            return emitMiscellaneous(op, &asm) ? 1 : nil

        case 0x0 where op == 0x007C || op == 0x027C || op == 0x0A7C: // ORI, ANDI, EORI #data,SR
            guard words.count > 1 else { return nil }
            leaveUnlessSupervisor(&asm, &exits, index: index, pc: pc)
            asm.ldr(8, block, status)
            asm.movImm(10, UInt32(words[1]))
            switch op {
            case 0x007C: asm.orrReg(9, 8, 10)
            case 0x027C: asm.andReg(9, 8, 10)
            default: asm.eorReg(9, 8, 10)
            }
            writeStatus(&asm, &exits, index: index, pc: pc, used: 2)
            return 2

        case 0x0 where mode == 0 && sizeField != 3 && [0x0000, 0x0200, 0x0400, 0x0600, 0x0A00, 0x0C00].contains(op & 0x0F00):
            return emitImmediate(words, &asm)

        case 0x0 where mode >= 2 && sizeField != 3 && [0x0000, 0x0200, 0x0400, 0x0600, 0x0A00, 0x0C00].contains(op & 0x0F00):
            return emitImmediateToMemory(words, index: index, pc: pc, &asm, &exits)

        default:
            return nil
        }
    }

    /// Whether `mode`/`register` is a source operand `sourceOperand` compiles: the registers,
    /// (An), (An)+, -(An), (d16,An), (xxx).W, (xxx).L, (d16,PC) and, with `immediate`, #data.
    private static func compiledSource(mode: Int, register: Int, immediate: Bool = true) -> Bool {
        mode <= 6 || (mode == 7 && (register <= 3 || (immediate && register == 4)))
    }

    /// The address of (d8,An,Xn)/(bd,An,Xn)/([bd,An,Xn],od)/([bd,An],Xn,od) (`register` = n) or,
    /// with `pcBase`, the same from the PC, into w`target`, as the interpreter's
    /// `indexedAddress`. The memory-indirect forms read a long through `indirect` (which loads
    /// the long at w21 into w23) and so are only taken with `target` 21. False when not compiled.
    private static func indexedAddress(_ words: [UInt16], _ used: inout Int, register: Int?, pcBase: UInt32 = 0,
                                       into target: UInt32, _ asm: inout ARM64Assembler, canIndirect: Bool = false,
                                       indirect: (inout ARM64Assembler) -> Void = { _ in }) -> Bool {
        guard used < words.count else { return false }
        let word = Int(words[used])
        used += 1
        func loadIndex() {
            let index = (word >> 12) & 7
            asm.ldr(9, block, word & 0x8000 == 0 ? d(index) : a(index))
            if word & 0x0800 == 0 { asm.sxth(9, 9) }
            let scale = UInt32((word >> 9) & 3)
            if scale > 0 { asm.lslImm(9, 9, scale) }
        }
        func base(into register: UInt32, suppressed: Bool) {
            if suppressed { asm.movImm(register, 0) }
            else if let baseRegister = registerArgument { asm.ldr(register, block, a(baseRegister)) }
            else { asm.movImm(register, pcBase) }
        }
        let registerArgument = register
        if word & 0x0100 == 0 { // brief format
            loadIndex()
            base(into: target, suppressed: false)
            asm.addReg(target, target, 9)
            addDisplacement(&asm, target, UInt16(bitPattern: Int16(Int8(truncatingIfNeeded: word))))
            return true
        }
        // Full format (MC68020+): BS, IS, bd size, I/IS selection.
        let indexSuppressed = word & 0x40 != 0
        let selection = word & 7
        guard word & 0x08 == 0, selection != 4, !(indexSuppressed && selection > 4) else { return false }
        func displacement(_ sizeField: Int) -> UInt32?? {
            switch sizeField {
            case 1: return .some(0)
            case 2:
                guard used < words.count else { return .some(nil) }
                used += 1
                return .some(UInt32(bitPattern: Int32(Int16(bitPattern: words[used - 1]))))
            case 3:
                guard used + 1 < words.count else { return .some(nil) }
                used += 2
                return .some(UInt32(words[used - 2]) << 16 | UInt32(words[used - 1]))
            default: return nil
            }
        }
        guard let bdOptional = displacement((word >> 4) & 3), let bd = bdOptional else { return false }
        if selection == 0 {
            base(into: target, suppressed: word & 0x80 != 0)
            if bd != 0 { asm.movImm(9, bd); asm.addReg(target, target, 9) }
            if !indexSuppressed { loadIndex(); asm.addReg(target, target, 9) }
            return true
        }
        guard canIndirect, target == 21, let odOptional = displacement(selection & 3 == 0 ? 1 : selection & 3), let od = odOptional else { return false }
        base(into: 21, suppressed: word & 0x80 != 0)
        if bd != 0 { asm.movImm(9, bd); asm.addReg(21, 21, 9) }
        let preindexed = selection < 4
        if preindexed && !indexSuppressed { loadIndex(); asm.addReg(21, 21, 9) }
        indirect(&asm)
        asm.movReg(21, 23)
        if !preindexed && !indexSuppressed { loadIndex(); asm.addReg(21, 21, 9) }
        if od != 0 { asm.movImm(9, od); asm.addReg(21, 21, 9) }
        return true
    }

    /// The source operand (mode, register) of `size` bytes, as the interpreter's `operand`
    /// and `read` take it, into w23: a register's whole value, an immediate, or memory read
    /// at the address in w21. For (An)+ and -(An) the updated register is left in w24, not yet
    /// stored. Extension words are taken from `words` at `used`, the first of them at
    /// `pc + used * 2`. Answers whether memory was read; nil when not compiled.
    private static func sourceOperand(_ words: [UInt16], _ used: inout Int, mode: Int, register: Int, size: Int,
                                      index: Int, pc: UInt32, _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Bool? {
        func word() -> UInt16? {
            guard used < words.count else { return nil }
            used += 1
            return words[used - 1]
        }
        let step = UInt32(size == 1 && register == 7 ? 2 : size)
        switch mode {
        case 0: asm.ldr(23, block, d(register)); return false
        case 1: asm.ldr(23, block, a(register)); return false
        case 2: asm.ldr(21, block, a(register))
        case 3:
            asm.ldr(24, block, a(register))
            asm.movReg(21, 24)
            asm.addImm(24, 24, step)
        case 4:
            asm.ldr(24, block, a(register))
            asm.subImm(24, 24, step)
            asm.movReg(21, 24)
        case 5:
            guard let offset = word() else { return nil }
            asm.ldr(21, block, a(register))
            addDisplacement(&asm, 21, offset)
        case 6:
            guard indexedAddress(words, &used, register: register, into: 21, &asm, canIndirect: true,
                                 indirect: { load(&$0, &exits, index: index, pc: pc, size: 4) }) else { return nil }
        default:
            switch register {
            case 3:
                guard indexedAddress(words, &used, register: nil, pcBase: pc &+ UInt32(used * 2), into: 21, &asm, canIndirect: true,
                                     indirect: { load(&$0, &exits, index: index, pc: pc, size: 4) }) else { return nil }
            case 0:
                guard let address = word() else { return nil }
                asm.movImm(21, UInt32(bitPattern: Int32(Int16(bitPattern: address))))
            case 1:
                guard let high = word(), let low = word() else { return nil }
                asm.movImm(21, UInt32(high) << 16 | UInt32(low))
            case 2:
                let base = pc &+ UInt32(used * 2)
                guard let offset = word() else { return nil }
                asm.movImm(21, base &+ UInt32(bitPattern: Int32(Int16(bitPattern: offset))))
            case 4:
                if size == 4 {
                    guard let high = word(), let low = word() else { return nil }
                    asm.movImm(23, UInt32(high) << 16 | UInt32(low))
                } else {
                    guard let value = word() else { return nil }
                    asm.movImm(23, UInt32(value) & (size == 1 ? 0xFF : 0xFFFF))
                }
                return false
            default:
                return nil
            }
        }
        load(&asm, &exits, index: index, pc: pc, size: size)
        return true
    }

    /// The address of a control operand ((An), (d16,An), (d8,An,Xn), (xxx).W, (xxx).L,
    /// (d16,PC), (d8,PC,Xn)) into w`target`, as the interpreter resolves it for LEA, JSR, JMP,
    /// PEA and MOVEM; its extension words start at `words[used]`. False when not compiled.
    private static func controlAddress(_ words: [UInt16], _ used: inout Int, mode: Int, register: Int, pc: UInt32,
                                       into target: UInt32, _ asm: inout ARM64Assembler, canIndirect: Bool = false,
                                       indirect: (inout ARM64Assembler) -> Void = { _ in }) -> Bool {
        func word() -> UInt16? {
            guard used < words.count else { return nil }
            used += 1
            return words[used - 1]
        }
        func extend(_ word: UInt16) -> UInt32 { UInt32(bitPattern: Int32(Int16(bitPattern: word))) }
        switch (mode, register) {
        case (2, _): asm.ldr(target, block, a(register))
        case (5, _):
            guard let offset = word() else { return false }
            asm.ldr(target, block, a(register))
            addDisplacement(&asm, target, offset)
        case (7, 2):
            let base = pc &+ UInt32(used * 2)
            guard let offset = word() else { return false }
            asm.movImm(target, base &+ extend(offset))
        case (7, 0):
            guard let address = word() else { return false }
            asm.movImm(target, extend(address))
        case (7, 1):
            guard let high = word(), let low = word() else { return false }
            asm.movImm(target, UInt32(high) << 16 | UInt32(low))
        case (6, _):
            return indexedAddress(words, &used, register: register, into: target, &asm, canIndirect: canIndirect, indirect: indirect)
        case (7, 3):
            return indexedAddress(words, &used, register: nil, pcBase: pc &+ UInt32(used * 2), into: target, &asm,
                                  canIndirect: canIndirect, indirect: indirect)
        default:
            return false
        }
        return true
    }

    /// MOVEM: registers to memory ((An), -(An), (d16,An), (d8,An,Xn), absolute) and memory
    /// ((An), (An)+, (d16,An), (d8,An,Xn), absolute, PC-relative) to registers, words sign-
    /// extended. As the interpreter, which works on a copy of the processor: loaded values
    /// wait in the register block's scratch words until every load is done (a faulting load
    /// leaves the registers as they were), stores take the registers as they were before the
    /// instruction (-(An) stores An less the size when An is in the list), and (An)+/-(An)
    /// write the address register last.
    private static func emitMovem(_ words: [UInt16], index: Int, pc: UInt32,
                                  _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        let toRegisters = op & 0x0400 != 0
        let size = op & 0x40 != 0 ? 4 : 2
        let step = UInt32(size)
        guard words.count > 1 else { return nil }
        let list = Int(words[1])
        var used = 2
        func slot(_ index: Int) -> Int { index < 8 ? d(index) : a(index - 8) }
        if toRegisters {
            guard mode == 2 || mode == 3 || mode == 5 || mode == 6 || (mode == 7 && register <= 3),
                  controlAddress(words, &used, mode: mode == 3 ? 2 : mode, register: register, pc: pc, into: 21, &asm,
                                 canIndirect: true, indirect: { load(&$0, &exits, index: index, pc: pc, size: 4) })
            else { return nil }
            var count = 0
            for bit in 0..<16 where list & (1 << bit) != 0 {
                load(&asm, &exits, index: index, pc: pc, size: size)
                if size == 2 { asm.sxth(23, 23) }
                asm.str(23, block, MC68040RegisterBlock.scratchOffset + count * 4)
                asm.addImm(21, 21, step)
                count += 1
            }
            count = 0
            for bit in 0..<16 where list & (1 << bit) != 0 {
                asm.ldr(8, block, MC68040RegisterBlock.scratchOffset + count * 4)
                asm.str(8, block, slot(bit))
                count += 1
            }
            if mode == 3 { asm.str(21, block, a(register)) }
        } else if mode == 4 {
            // Bit 0 is A7, bit 15 D0; stored downwards.
            asm.ldr(22, block, a(register))
            asm.movReg(25, 22)
            for bit in 0..<16 where list & (1 << bit) != 0 {
                let source = 15 - bit
                asm.subImm(22, 22, step)
                if source == register + 8 { asm.subImm(23, 25, step) } else { asm.ldr(23, block, slot(source)) }
                store(&asm, &exits, index: index, pc: pc, size: size)
            }
            asm.str(22, block, a(register))
        } else {
            guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 1),
                  controlAddress(words, &used, mode: mode, register: register, pc: pc, into: 22, &asm) else { return nil }
            for bit in 0..<16 where list & (1 << bit) != 0 {
                asm.ldr(23, block, slot(bit))
                store(&asm, &exits, index: index, pc: pc, size: size)
                asm.addImm(22, 22, step)
            }
        }
        stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
        return used
    }

    /// Push w23 as a long: A7 less 4, the store, then A7 (a faulting store leaves A7 as it was).
    private static func push(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32) {
        asm.ldr(22, block, a(7))
        asm.subImm(22, 22, 4)
        store(&asm, &exits, index: index, pc: pc, size: 4)
        asm.str(22, block, a(7))
    }

    /// Any shift or rotate of a data register, step by step as the interpreter does it (the
    /// count, 0-63, immediate or from Dn): w10 the value, w11 X, w12 C, w14 V, w15 the steps
    /// left, w6 the count, w13 the size's mask, w16 its sign bit, w17 the bit out of a step.
    private static func emitShiftLoop(_ op: Int, _ asm: inout ARM64Assembler) {
        let register = op & 7, field = (op >> 9) & 7
        let size = 1 << ((op >> 6) & 3), bits = size * 8
        let type = (op >> 3) & 3, left = op & 0x100 != 0
        let mask: UInt32 = size == 4 ? .max : (1 << UInt32(bits)) - 1
        asm.ldr(8, block, d(register))
        asm.movImm(13, mask)
        asm.andReg(10, 8, 13)
        if op & 0x20 != 0 {
            asm.ldr(15, block, d(field))
            asm.movImm(9, 63)
            asm.andReg(15, 15, 9)
        } else {
            asm.movImm(15, UInt32(field == 0 ? 8 : field))
        }
        asm.movReg(6, 15)
        asm.ldr(11, block, status)
        asm.lsrImm(11, 11, 4)
        asm.movImm(9, 1)
        asm.andReg(11, 11, 9)
        asm.movImm(12, 0)
        asm.movImm(14, 0)
        asm.movImm(16, UInt32(1) << UInt32(bits - 1))
        let top = asm.label(), done = asm.label()
        asm.bind(top)
        asm.cbz(15, done)
        if left {
            asm.andReg(17, 10, 16)
            asm.cmpImm(17, 0)
            asm.cset(17, ARM64Assembler.ne)
        } else {
            asm.andReg(17, 10, 9)
        }
        asm.movReg(7, 10)
        switch (type, left) {
        case (0, true):
            asm.lslImm(10, 10, 1); asm.andReg(10, 10, 13)
            asm.eorReg(8, 7, 10); asm.andReg(8, 8, 16); asm.cmpImm(8, 0); asm.cset(8, ARM64Assembler.ne)
            asm.orrReg(14, 14, 8)
        case (0, false):
            asm.andReg(8, 10, 16); asm.lsrImm(10, 10, 1); asm.orrReg(10, 10, 8)
        case (1, true):
            asm.lslImm(10, 10, 1); asm.andReg(10, 10, 13)
        case (1, false):
            asm.lsrImm(10, 10, 1)
        case (2, true):
            asm.lslImm(10, 10, 1); asm.andReg(10, 10, 13); asm.orrReg(10, 10, 11)
        case (2, false):
            asm.lsrImm(10, 10, 1); asm.cmpImm(11, 0); asm.csel(8, 16, 31, ARM64Assembler.ne); asm.orrReg(10, 10, 8)
        case (_, true):
            asm.lslImm(10, 10, 1); asm.andReg(10, 10, 13); asm.orrReg(10, 10, 17)
        default:
            asm.lsrImm(10, 10, 1); asm.cmpImm(17, 0); asm.csel(8, 16, 31, ARM64Assembler.ne); asm.orrReg(10, 10, 8)
        }
        asm.movReg(12, 17)
        if type != 3 { asm.movReg(11, 17) }
        asm.subImm(15, 15, 1)
        asm.b(top)
        asm.bind(done)
        if type == 2 { // ROX by 0: C is X
            let moved = asm.label()
            asm.cbnz(6, moved)
            asm.movReg(12, 11)
            asm.bind(moved)
        }
        // X stays X when nothing was shifted out (count 0, or a rotate without X).
        asm.andReg(8, 10, 16)
        asm.cmpImm(8, 0)
        asm.cset(8, ARM64Assembler.ne)
        asm.cmpImm(10, 0)
        asm.cset(7, ARM64Assembler.eq)
        asm.lslImm(8, 8, 3)
        asm.orrLsl(8, 8, 7, 2)
        asm.orrLsl(8, 8, 14, 1)
        asm.orrReg(8, 8, 12)
        asm.orrLsl(8, 8, 11, 4)
        mergeCCR(&asm, 8, mask: 0x1F)
        storeData(&asm, 10, register, size: size)
    }

    /// LSL, LSR, ASL, ASR #count,Dn: C and X the last bit out, N and Z of the result; V clear,
    /// except for ASL, where it says the sign bit changed at some step of the shift.
    private static func emitShift(_ op: Int, _ asm: inout ARM64Assembler) {
        let register = op & 7, count = UInt32((op >> 9) & 7 == 0 ? 8 : (op >> 9) & 7)
        let size = 1 << ((op >> 6) & 3), bits = UInt32(size * 8)
        let logical = (op >> 3) & 3 == 1, left = op & 0x100 != 0
        asm.ldr(8, block, d(register))
        asm.movImm(13, 1)
        if left {
            asm.lslImm(10, 8, 32 - bits)           // the value at the top
            asm.lsrImm(11, 10, 32 - count)
            asm.andReg(11, 11, 13)                 // the last bit out
            asm.lslImm(16, 10, count)
            asm.lsrImm(17, 16, 32 - bits)
            if !logical {
                // The top count + 1 bits of the value at the top were all the same: no change of sign.
                asm.emit(0x1300_7C00 | (31 - count) << 16 | 10 << 5 | 15) // asr w15, w10, #(31 - count)
                asm.addImm(15, 15, 1)
                asm.cmpImm(15, 1)
                asm.cset(15, ARM64Assembler.hi)
            }
        } else {
            if logical {
                asm.lslImm(10, 8, 32 - bits)
                asm.lsrImm(10, 10, 32 - bits)      // the value, zero-extended
            } else if size == 1 { asm.sxtb(10, 8) } else if size == 2 { asm.sxth(10, 8) } else { asm.movReg(10, 8) }
            asm.lsrImm(11, 10, count - 1)
            asm.andReg(11, 11, 13)
            if logical { asm.lsrImm(17, 10, count) } else { asm.emit(0x1300_7C00 | count << 16 | 10 << 5 | 17) } // asr w17, w10, #count
            asm.lslImm(16, 17, 32 - bits)
        }
        tst(&asm, 16)
        asm.cset(12, ARM64Assembler.mi)
        asm.cset(14, ARM64Assembler.eq)
        asm.lslImm(12, 12, 3)
        asm.orrLsl(12, 12, 14, 2)
        asm.orrReg(12, 12, 11)
        asm.orrLsl(12, 12, 11, 4)
        if left && !logical { asm.orrLsl(12, 12, 15, 1) }
        mergeCCR(&asm, 12, mask: 0x1F)
        storeData(&asm, 17, register, size: size)
    }

    private enum Update { case add, subtract, and, or, eor, negate }

    /// `<ea> = <ea> op source`, the operand in memory ((An), (An)+, -(An), (d16,An),
    /// (d8,An,Xn), (xxx).W, (xxx).L): as the interpreter does it, the address and its update,
    /// the read, the result, the write; then the address register and the condition codes
    /// (worked out before the write, kept in w25, set only once the write is done). `source`
    /// puts the source operand in w9 after the read (a helper call does not keep w9).
    private static func emitReadModifyWrite(_ words: [UInt16], mode: Int, register: Int, size: Int, operation: Update,
                                            index: Int, pc: UInt32, _ asm: inout ARM64Assembler, _ exits: inout [Exit],
                                            first: Int = 1, source: (inout ARM64Assembler) -> Void) -> Int? {
        guard mode >= 2, mode <= 6 || (mode == 7 && register <= 1) else { return nil }
        var used = first
        guard sourceOperand(words, &used, mode: mode, register: register, size: size,
                            index: index, pc: pc, &asm, &exits) != nil else { return nil }
        source(&asm)
        let shift = UInt32(32 - size * 8)
        asm.movReg(8, 23)
        if size < 4 { asm.lslImm(8, 8, shift); asm.lslImm(9, 9, shift) }
        switch operation {
        case .add: adds(&asm, 16, 8, 9)
        case .subtract: subs(&asm, 16, 8, 9)
        case .and: asm.andReg(16, 8, 9); tst(&asm, 16)
        case .or: asm.orrReg(16, 8, 9); tst(&asm, 16)
        case .eor: asm.eorReg(16, 8, 9); tst(&asm, 16)
        case .negate: subs(&asm, 16, 31, 8)
        }
        let arithmetic = operation == .add || operation == .subtract || operation == .negate
        asm.cset(10, ARM64Assembler.mi)
        asm.cset(11, ARM64Assembler.eq)
        asm.lslImm(25, 10, 3)
        asm.orrLsl(25, 25, 11, 2)
        if arithmetic {
            asm.cset(12, ARM64Assembler.vs)
            asm.cset(14, operation == .add ? ARM64Assembler.cs : ARM64Assembler.cc)
            asm.orrLsl(25, 25, 12, 1)
            asm.orrReg(25, 25, 14)
            asm.orrLsl(25, 25, 14, 4)
        }
        if size < 4 { asm.lsrImm(23, 16, shift) } else { asm.movReg(23, 16) }
        asm.movReg(22, 21)
        store(&asm, &exits, index: index, pc: pc, size: size)
        if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
        mergeCCR(&asm, 25, mask: arithmetic ? 0x1F : 0x0F)
        stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
        return used
    }

    /// BTST, BCHG, BCLR, BSET on a memory byte (bit number mod 8, immediate or from Dn): the
    /// bit number's word, the operand's address and update, the read, Z, the write; the
    /// address register and Z set once the write is done.
    private static func emitBitInMemory(_ words: [UInt16], index: Int, pc: UInt32,
                                        _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        let dynamic = op & 0x0100 != 0, operation = (op >> 6) & 3
        guard mode != 7 || register <= (operation == 0 ? (dynamic ? 4 : 3) : 1) else { return nil }
        var used = 1
        var number: UInt32 = 0
        if !dynamic {
            guard words.count > 1 else { return nil }
            number = UInt32(words[1]) & 7
            used = 2
        }
        guard sourceOperand(words, &used, mode: mode, register: register, size: 1,
                            index: index, pc: pc, &asm, &exits) != nil else { return nil }
        if dynamic {
            asm.ldr(9, block, d((op >> 9) & 7))
            asm.movImm(10, 7)
            asm.andReg(9, 9, 10)
            asm.movImm(10, 1)
            asm.emit(0x1AC9_214A)                  // lsl w10, w10, w9
        } else {
            asm.movImm(10, UInt32(1) << number)
        }
        asm.andReg(11, 23, 10)
        asm.cmpImm(11, 0)
        asm.cset(25, ARM64Assembler.eq)
        asm.lslImm(25, 25, 2)
        if operation != 0 {
            switch operation {
            case 1: asm.eorReg(23, 23, 10)
            case 2: asm.bicReg(23, 23, 10)
            default: asm.orrReg(23, 23, 10)
            }
            asm.movReg(22, 21)
            store(&asm, &exits, index: index, pc: pc, size: 1)
        }
        if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
        mergeCCR(&asm, 25, mask: 4)
        stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
        return used
    }

    /// BFTST, BFEXTU, BFCHG, BFEXTS, BFCLR, BFSET and BFINS with an immediate offset and width,
    /// as the interpreter's `bitField` does them. In Dn the field is taken with the register
    /// rotated left by the offset. In memory ((An), (d16,An), (d8,An,Xn), absolute, and
    /// PC-relative for BFTST/BFEXTU/BFEXTS) it is read a byte at a time from the byte holding
    /// its first bit, into x24, and written back the same way; Dn and the condition codes
    /// (kept in w25) are set once the accesses are done.
    private static func emitBitField(_ words: [UInt16], index: Int, pc: UInt32,
                                     _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let operation = (op >> 8) & 7, mode = (op >> 3) & 7, register = op & 7
        let modifies = operation == 2 || operation == 4 || operation == 6 || operation == 7
        guard operation != 5, words.count > 1, words[1] & 0x0820 == 0 else { return nil }
        let word = Int(words[1])
        let offset = (word >> 6) & 31, width = word & 31 == 0 ? 32 : word & 31
        let dn = (word >> 12) & 7
        let mask: UInt32 = width == 32 ? .max : (1 << UInt32(width)) - 1
        var used = 2
        var bytes = 0, place = 0
        if mode == 0 {
            asm.ldr(8, block, d(register))
            if offset != 0 { asm.emit(0x1380_0000 | 8 << 16 | UInt32(32 - offset) << 10 | 8 << 5 | 8) } // ror w8, w8, #(32 - offset)
            if width == 32 { asm.movReg(10, 8) } else { asm.lsrImm(10, 8, UInt32(32 - width)) }
        } else {
            guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= (modifies ? 1 : 3)),
                  controlAddress(words, &used, mode: mode, register: register, pc: pc, into: 21, &asm) else { return nil }
            bytes = (offset & 7 + width + 7) / 8
            place = bytes * 8 - offset & 7 - width
            if offset >> 3 != 0 { asm.addImm(21, 21, UInt32(offset >> 3)) }
            asm.movImm(24, 0)
            for byte in 0..<bytes {
                if byte > 0 { asm.addImm(21, 21, 1) }
                load(&asm, &exits, index: index, pc: pc, size: 1)
                asm.emit(0xAA00_0000 | 24 << 16 | 8 << 10 | 23 << 5 | 24)   // orr x24, x23, x24, lsl #8
            }
            asm.emit(0xD340_0000 | UInt32(place) << 16 | UInt32(place + width - 1) << 10 | 24 << 5 | 10) // ubfx x10, x24
        }
        // N and Z of the field, or for BFINS of the value inserted (w11).
        var flagged: UInt32 = 10
        if operation == 7 {
            asm.ldr(11, block, d(dn))
            if width < 32 { asm.movImm(9, mask); asm.andReg(11, 11, 9) }
            flagged = 11
        }
        if width == 32 { tst(&asm, flagged) } else { asm.lslImm(17, flagged, UInt32(32 - width)); tst(&asm, 17) }
        asm.cset(12, ARM64Assembler.mi)
        asm.cset(13, ARM64Assembler.eq)
        asm.lslImm(25, 12, 3)
        asm.orrLsl(25, 25, 13, 2)
        switch operation {
        case 2: asm.movImm(9, mask); asm.eorReg(11, 10, 9)
        case 4: asm.movImm(11, 0)
        case 6: asm.movImm(11, mask)
        default: break
        }
        if modifies {
            if mode == 0 {
                // bfi w8, w11, #(32 - width), #width; then back by the offset
                asm.emit(0x3300_0000 | UInt32(width % 32) << 16 | UInt32(width - 1) << 10 | 11 << 5 | 8)
                if offset != 0 { asm.emit(0x1380_0000 | 8 << 16 | UInt32(offset) << 10 | 8 << 5 | 8) } // ror w8, w8, #offset
                asm.str(8, block, d(register))
            } else {
                // bfi x24, x11, #place, #width
                asm.emit(0xB340_0000 | UInt32((64 - place) % 64) << 16 | UInt32(width - 1) << 10 | 11 << 5 | 24)
                if bytes > 1 { asm.subImm(22, 21, UInt32(bytes - 1)) } else { asm.movReg(22, 21) }
                for byte in 0..<bytes {
                    let shift = UInt32((bytes - 1 - byte) * 8)
                    if byte > 0 { asm.addImm(22, 22, 1) }
                    asm.emit(0xD340_0000 | shift << 16 | (shift + 7) << 10 | 24 << 5 | 23) // ubfx x23, x24, #shift, #8
                    store(&asm, &exits, index: index, pc: pc, size: 1)
                }
            }
        } else if operation == 1 {
            asm.str(10, block, d(dn))
        } else if operation == 3 {
            if width < 32 {
                asm.lslImm(9, 10, UInt32(32 - width))
                asm.emit(0x1300_7C00 | UInt32(32 - width) << 16 | 9 << 5 | 9) // asr w9, w9, #(32 - width)
                asm.str(9, block, d(dn))
            } else {
                asm.str(10, block, d(dn))
            }
        }
        mergeCCR(&asm, 25, mask: 0x0F)
        if mode != 0 { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
        return used
    }

    /// MOVES Rn,<ea> and MOVES <ea>,Rn ((An), (An)+, -(An), (d16,An), (d8,An,Xn), absolute), as
    /// the interpreter's `moveSpace`: in user mode the block leaves before it (privilege
    /// violation). The address is worked out in the current space (memory indirection
    /// included), (An)+/-(An) updating An before the access, so that a store of that same An
    /// stores the updated value; the access itself goes through the helper in the space DFC
    /// or SFC names. A load into An is sign-extended and written after the update.
    private static func emitMoves(_ words: [UInt16], index: Int, pc: UInt32,
                                  _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        let size = 1 << ((op >> 6) & 3)
        guard words.count > 1, (2...6).contains(mode) || (mode == 7 && register <= 1) else { return nil }
        let word = Int(words[1])
        let general = (word >> 12) & 7, toAddress = word & 0x8000 != 0, store = word & 0x0800 != 0
        var used = 2
        leaveUnlessSupervisor(&asm, &exits, index: index, pc: pc)
        let step = UInt32(size == 1 && register == 7 ? 2 : size)
        switch mode {
        case 3:
            asm.ldr(24, block, a(register))
            asm.movReg(21, 24)
            asm.addImm(24, 24, step)
        case 4:
            asm.ldr(24, block, a(register))
            asm.subImm(24, 24, step)
            asm.movReg(21, 24)
        default:
            guard controlAddress(words, &used, mode: mode, register: register, pc: pc, into: 21, &asm,
                                 canIndirect: true, indirect: { load(&$0, &exits, index: index, pc: pc, size: 4) })
            else { return nil }
        }
        let updates = mode == 3 || mode == 4
        if store {
            if toAddress && updates && general == register { asm.movReg(23, 24) }
            else { asm.ldr(23, block, toAddress ? a(general) : d(general)) }
            asm.movReg(22, 21)
            storeThroughHelper(&asm, &exits, index: index, pc: pc, size: size, alternate: true)
            if updates { asm.str(24, block, a(register)) }
        } else {
            loadThroughHelper(&asm, &exits, index: index, pc: pc, size: size, alternate: true)
            if updates { asm.str(24, block, a(register)) }
            if toAddress {
                if size == 1 { asm.sxtb(23, 23) } else if size == 2 { asm.sxth(23, 23) }
                asm.str(23, block, a(general))
            } else {
                storeData(&asm, 23, general, size: size)
            }
        }
        stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
        return used
    }

    /// ADDX/SUBX Dy,Dx, worked out on 64-bit host registers as the interpreter does: C and X
    /// the carry or borrow, V the signed overflow, N the sign; Z cleared by a nonzero result
    /// and otherwise left as it was.
    private static func emitExtendedArithmetic(_ op: Int, _ asm: inout ARM64Assembler) {
        let x = (op >> 9) & 7, y = op & 7
        let bits = UInt32(8 << ((op >> 6) & 3))
        let subtract = op & 0xF000 == 0x9000
        let mask: UInt32 = bits == 32 ? .max : (1 << bits) - 1
        asm.ldr(8, block, d(x))
        asm.ldr(9, block, d(y))
        asm.movImm(13, mask)
        asm.andReg(8, 8, 13)                       // 32-bit results: the upper halves are zero
        asm.andReg(9, 9, 13)
        asm.ldr(15, block, status)
        asm.lsrImm(14, 15, 4)
        asm.movImm(7, 1)
        asm.andReg(14, 14, 7)                      // X
        let op64: UInt32 = subtract ? 0xCB00_0000 : 0x8B00_0000 // sub/add x
        asm.emit(op64 | 9 << 16 | 8 << 5 | 16)     // x16 = x8 -/+ x9
        asm.emit(op64 | 14 << 16 | 16 << 5 | 16)   // x16 = x16 -/+ x14
        let carryShift = subtract ? 63 : bits
        asm.emit(0xD340_FC00 | carryShift << 16 | 16 << 5 | 12) // lsr x12, x16, #carryShift: C
        asm.andReg(16, 16, 13)                     // the result
        // V: the operands' signs agreed (ADDX) or differed (SUBX) and the result's differs.
        asm.emit((subtract ? 0x4A00_0000 : 0x4A20_0000) | 9 << 16 | 8 << 5 | 10) // eor/eon w10, w8, w9
        asm.eorReg(11, 8, 16)
        asm.andReg(10, 10, 11)
        asm.lsrImm(10, 10, bits - 1)
        asm.andReg(10, 10, 7)
        asm.lsrImm(11, 16, bits - 1)               // N
        asm.movImm(6, 4)
        asm.andReg(6, 15, 6)                       // Z as it was
        asm.cmpImm(16, 0)
        asm.csel(6, 6, 31, ARM64Assembler.eq)
        asm.orrLsl(6, 6, 11, 3)
        asm.orrLsl(6, 6, 10, 1)
        asm.orrReg(6, 6, 12)
        asm.orrLsl(6, 6, 12, 4)
        mergeCCR(&asm, 6, mask: 0x1F)
        storeData(&asm, 16, x, size: Int(bits / 8))
    }

    /// DIVU.L/DIVS.L <ea>,Dq and <ea>,Dr:Dq (32- and 64-bit dividends), as the interpreter: a
    /// zero divisor leaves the block before the instruction (the interpreter takes the
    /// exception; a divisor read from a device is then read twice, as with a held-back store's
    /// fault in `MC68040BlockCache`), with (An)+/-(An) not yet updated. A quotient out of
    /// range sets V alone and changes no register; otherwise the remainder goes to Dr (unless
    /// it is Dq) and the quotient to Dq, N and Z from the quotient, V and C clear, X kept.
    private static func emitDivideLong(_ words: [UInt16], index: Int, pc: UInt32,
                                       _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        guard words.count > 1, words[1] & 0x83F8 == 0, mode != 1, mode != 7 || register <= 4 else { return nil }
        let word = Int(words[1])
        let dq = (word >> 12) & 7, dr = word & 7, signed = word & 0x0800 != 0, wide = word & 0x0400 != 0
        var used = 2
        var read = false
        if mode == 0 {
            asm.ldr(9, block, d(register))
        } else {
            guard let loaded = sourceOperand(words, &used, mode: mode, register: register, size: 4,
                                             index: index, pc: pc, &asm, &exits) else { return nil }
            read = loaded
            asm.movReg(9, 23)
        }
        let zero = asm.label()
        exits.append(Exit(label: zero, count: index, pc: pc))
        asm.cbz(9, zero)
        if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
        asm.ldr(8, block, d(dq))
        if wide {
            asm.ldr(10, block, d(dr))
            asm.emit(0xAA00_8000 | 10 << 16 | 8 << 5 | 8) // orr x8, x8, x10, lsl #32
        } else if signed {
            asm.emit(0x9340_7C00 | 8 << 5 | 8)        // sxtw x8, w8
        }
        if signed {
            asm.emit(0x9340_7C00 | 9 << 5 | 9)        // sxtw x9, w9
            asm.emit(0x9AC0_0C00 | 9 << 16 | 8 << 5 | 16) // sdiv x16, x8, x9
        } else {
            asm.emit(0x9AC0_0800 | 9 << 16 | 8 << 5 | 16) // udiv x16, x8, x9
        }
        asm.emit(0x9B00_8000 | 9 << 16 | 8 << 10 | 16 << 5 | 17) // msub x17, x16, x9, x8
        let overflow = asm.label(), done = asm.label()
        if signed {
            asm.emit(0x9340_7C00 | 16 << 5 | 11)      // sxtw x11, w16
            asm.emit(0xEB00_001F | 16 << 16 | 11 << 5) // cmp x11, x16
            asm.bCond(ARM64Assembler.ne, overflow)
        } else {
            asm.emit(0xD360_FC00 | 16 << 5 | 11)      // lsr x11, x16, #32
            asm.cbnz(11, overflow)
        }
        if dr != dq { asm.str(17, block, d(dr)) }
        asm.str(16, block, d(dq))
        tst(&asm, 16)
        logicalFlags(&asm)
        asm.b(done)
        asm.bind(overflow)
        asm.movImm(13, 2)
        mergeCCR(&asm, 13, mask: 0x0F)
        asm.bind(done)
        if read { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
        return used
    }

    /// MULU.L/MULS.L <ea>,Dl and <ea>,Dh:Dl (the 32- and 64-bit products).
    private static func emitMultiplyLong(_ words: [UInt16], index: Int, pc: UInt32,
                                         _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        guard words.count > 1, words[1] & 0x83F8 == 0, mode != 1, mode != 7 || register <= 4 else { return nil }
        let word = Int(words[1])
        let low = (word >> 12) & 7, high = word & 7, signed = word & 0x0800 != 0
        var used = 2
        guard let read = loadSource(words, &used, mode: mode, register: register, size: 4,
                                    index: index, pc: pc, &asm, &exits) else { return nil }
        asm.ldr(8, block, d(low))
        asm.emit(signed ? 0x9B29_7D10 : 0x9BA9_7D10) // smull/umull x16, w8, w9
        if word & 0x0400 != 0 {
            asm.emit(0xD360_FE11)                  // lsr x17, x16, #32
            asm.str(17, block, d(high))
            asm.str(16, block, d(low))
            asm.emit(0xEA10_021F)                  // tst x16, x16
            logicalFlags(&asm)
        } else {
            asm.str(16, block, d(low))
            if signed {
                asm.emit(0x9340_7E0A)              // sxtw x10, w16
                asm.emit(0xEB0A_021F)              // cmp x16, x10
            } else {
                asm.emit(0xD360_FE0A)              // lsr x10, x16, #32
                asm.emit(0xF100_015F)              // cmp x10, #0
            }
            asm.cset(12, ARM64Assembler.ne)
            tst(&asm, 16)
            asm.cset(10, ARM64Assembler.mi)
            asm.cset(11, ARM64Assembler.eq)
            asm.lslImm(10, 10, 3)
            asm.orrLsl(10, 10, 11, 2)
            asm.orrLsl(10, 10, 12, 1)
            mergeCCR(&asm, 10, mask: 0x0F)
        }
        if read { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
        return used
    }

    /// The 68040 control registers MOVEC reads here (MC68040UM 1.3.3; as the interpreter).
    static let controlRegisters: Set<Int> = [0x000, 0x001, 0x002, 0x003, 0x004, 0x005, 0x006, 0x007,
                                             0x800, 0x801, 0x803, 0x804, 0x805, 0x806, 0x807]

    /// In user mode the block leaves before instruction `index`: the interpreter takes the
    /// privilege violation.
    private static func leaveUnlessSupervisor(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32) {
        let before = asm.label()
        exits.append(Exit(label: before, count: index, pc: pc))
        asm.ldr(8, block, status)
        asm.tbz(8, 13, before)
    }

    /// SR = w9 & $F71F, the instruction `used` words long; the block ends after it. When S or
    /// M would change, or a trace bit be set, the block leaves before it for the interpreter
    /// (the stack pointer the register block holds is the one SR names).
    private static func writeStatus(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, used: Int) {
        let before = asm.label(), after = asm.label()
        exits.append(Exit(label: before, count: index, pc: pc))
        exits.append(Exit(label: after, count: index + 1, pc: pc &+ UInt32(used * 2)))
        asm.movImm(10, 0xF71F)
        asm.andReg(9, 9, 10)
        asm.ldr(8, block, status)
        asm.eorReg(10, 8, 9)
        asm.movImm(11, 0x3000)
        asm.andReg(10, 10, 11)
        asm.cbnz(10, before)
        asm.movImm(11, 0xC000)
        asm.andReg(10, 9, 11)
        asm.cbnz(10, before)
        asm.str(9, block, status)
        asm.b(after)
    }

    /// After an instruction that touched memory: leave the block if a helper asked to stop.
    private static func stopIfAsked(_ asm: inout ARM64Assembler, _ exits: inout [Exit], index: Int, pc: UInt32, used: Int) {
        let stop = asm.label()
        exits.append(Exit(label: stop, count: index + 1, pc: pc &+ UInt32(used * 2)))
        asm.cbnz(26, stop)
    }

    /// MOVE/MOVEA with an operand other than a register (see `compiledSource`; destinations
    /// in memory through (An), (An)+, -(An), (d16,An), (xxx).W and (xxx).L). As the
    /// interpreter does it: the source's address and its update, the read, then the
    /// destination's address (from the updated register) and the write; the address
    /// registers are written once both accesses are done.
    private static func emitMove(_ words: [UInt16], size: Int, index: Int, pc: UInt32,
                                 _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let sourceMode = (op >> 3) & 7, source = op & 7
        let destinationMode = (op >> 6) & 7, destination = (op >> 9) & 7
        guard compiledSource(mode: sourceMode, register: source),
              destinationMode <= 5 || (destinationMode == 7 && destination <= 1)
                || (destinationMode == 6 && sourceMode != 3 && sourceMode != 4) else { return nil }
        var used = 1
        guard let read = sourceOperand(words, &used, mode: sourceMode, register: source, size: size,
                                       index: index, pc: pc, &asm, &exits) else { return nil }
        func word() -> UInt16? {
            guard used < words.count else { return nil }
            used += 1
            return words[used - 1]
        }
        func step(_ register: Int) -> UInt32 { UInt32(size == 1 && register == 7 ? 2 : size) }

        // The destination: an address register, a data register or memory at w22.
        if destinationMode >= 2 {
            if destinationMode == 6 {
                guard indexedAddress(words, &used, register: destination, into: 22, &asm) else { return nil }
            } else if destinationMode == 7 {
                if destination == 0 {
                    guard let address = word() else { return nil }
                    asm.movImm(22, UInt32(bitPattern: Int32(Int16(bitPattern: address))))
                } else {
                    guard let high = word(), let low = word() else { return nil }
                    asm.movImm(22, UInt32(high) << 16 | UInt32(low))
                }
            } else {
                let updated = (sourceMode == 3 || sourceMode == 4) && source == destination
                let base: UInt32 = updated ? 24 : 22
                if !updated { asm.ldr(22, block, a(destination)) }
                switch destinationMode {
                case 2: if base != 22 { asm.movReg(22, base) }
                case 3:
                    asm.movReg(22, base)
                    asm.addImm(25, base, step(destination))
                case 4:
                    asm.subImm(25, base, step(destination))
                    asm.movReg(22, 25)
                default:
                    guard let offset = word() else { return nil }
                    if base != 22 { asm.movReg(22, base) }
                    addDisplacement(&asm, 22, offset)
                }
            }
            store(&asm, &exits, index: index, pc: pc, size: size)
        }

        // Done with memory: the registers, then the condition codes.
        if sourceMode == 3 || sourceMode == 4 { asm.str(24, block, a(source)) }
        if destinationMode == 3 || destinationMode == 4 { asm.str(25, block, a(destination)) }
        if destinationMode == 1 {
            if size == 2 { asm.sxth(23, 23) }
            asm.str(23, block, a(destination))
        } else {
            testValue(&asm, 23, size: size)
            if destinationMode == 0 { storeData(&asm, 23, destination, size: size) }
        }
        if read || destinationMode >= 2 { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
        return used
    }

    /// The source of an instruction `<ea>,Dn` (or `<ea>,An`) into w9: a register's value
    /// straight, anything else through `sourceOperand`, the (An)+/-(An) update stored at once
    /// (nothing after the read can fault). Answers whether memory was read; nil when not compiled.
    private static func loadSource(_ words: [UInt16], _ used: inout Int, mode: Int, register: Int, size: Int,
                                   index: Int, pc: UInt32, _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Bool? {
        if mode <= 1 { asm.ldr(9, block, mode == 0 ? d(register) : a(register)); return false }
        guard let read = sourceOperand(words, &used, mode: mode, register: register, size: size,
                                       index: index, pc: pc, &asm, &exits) else { return nil }
        if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
        asm.movReg(9, 23)
        return read
    }

    /// TST and CLR of memory, and TST of an immediate. CLR does not read on the 68040.
    private static func emitTestOrClear(_ words: [UInt16], index: Int, pc: UInt32,
                                        _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        guard let size = bytes((op >> 6) & 3) else { return nil }
        var used = 1
        if op & 0xFF00 == 0x4A00 {
            guard compiledSource(mode: mode, register: register),
                  let read = sourceOperand(words, &used, mode: mode, register: register, size: size,
                                           index: index, pc: pc, &asm, &exits) else { return nil }
            if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
            testValue(&asm, 23, size: size)
            if read { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
            return used
        }
        // CLR: the address as a source's would be, a store of zero, then the register and CCR.
        guard mode <= 6 || (mode == 7 && register <= 1) else { return nil }
        let step = UInt32(size == 1 && register == 7 ? 2 : size)
        switch mode {
        case 2: asm.ldr(22, block, a(register))
        case 3:
            asm.ldr(22, block, a(register))
            asm.addImm(24, 22, step)
        case 4:
            asm.ldr(24, block, a(register))
            asm.subImm(24, 24, step)
            asm.movReg(22, 24)
        case 5:
            guard used < words.count else { return nil }
            used += 1
            asm.ldr(22, block, a(register))
            addDisplacement(&asm, 22, words[1])
        case 6:
            guard indexedAddress(words, &used, register: register, into: 22, &asm) else { return nil }
        default:
            if register == 0 {
                guard words.count > 1 else { return nil }
                used = 2
                asm.movImm(22, UInt32(bitPattern: Int32(Int16(bitPattern: words[1]))))
            } else {
                guard words.count > 2 else { return nil }
                used = 3
                asm.movImm(22, UInt32(words[1]) << 16 | UInt32(words[2]))
            }
        }
        asm.movImm(23, 0)
        store(&asm, &exits, index: index, pc: pc, size: size)
        if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
        asm.movImm(13, 4)
        mergeCCR(&asm, 13, mask: 0x0F)
        stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
        return used
    }

    /// ORI, ANDI, SUBI, ADDI, EORI #data,<ea> and CMPI #data,<ea> on memory: the immediate
    /// words first, then the operand's, as the interpreter reads them.
    private static func emitImmediateToMemory(_ words: [UInt16], index: Int, pc: UInt32,
                                              _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let mode = (op >> 3) & 7, register = op & 7
        guard let size = bytes((op >> 6) & 3) else { return nil }
        let value: UInt32, first: Int
        if size == 4 {
            guard words.count > 2 else { return nil }
            value = UInt32(words[1]) << 16 | UInt32(words[2])
            first = 3
        } else {
            guard words.count > 1 else { return nil }
            value = UInt32(words[1]) & (size == 1 ? 0xFF : 0xFFFF)
            first = 2
        }
        if op & 0x0F00 == 0x0C00 { // CMPI: read and compare, no write
            guard mode <= 6 || (mode == 7 && register <= 3) else { return nil }
            var used = first
            guard sourceOperand(words, &used, mode: mode, register: register, size: size,
                                index: index, pc: pc, &asm, &exits) != nil else { return nil }
            if mode == 3 || mode == 4 { asm.str(24, block, a(register)) }
            let shift = UInt32(32 - size * 8)
            asm.movImm(9, value)
            asm.movReg(8, 23)
            if size < 4 { asm.lslImm(8, 8, shift); asm.lslImm(9, 9, shift) }
            subs(&asm, 16, 8, 9)
            arithmeticFlags(&asm, subtract: true, extend: false)
            stopIfAsked(&asm, &exits, index: index, pc: pc, used: used)
            return used
        }
        let operation: Update = [0x0000: .or, 0x0200: .and, 0x0400: .subtract, 0x0600: .add, 0x0A00: .eor][op & 0x0F00]!
        return emitReadModifyWrite(words, mode: mode, register: register, size: size, operation: operation,
                                   index: index, pc: pc, &asm, &exits, first: first) { $0.movImm(9, value) }
    }

    /// ORI, ANDI, SUBI, ADDI, EORI, CMPI #data,Dn.
    private static func emitImmediate(_ words: [UInt16], _ asm: inout ARM64Assembler) -> Int? {
        let op = Int(words[0])
        guard let size = bytes((op >> 6) & 3) else { return nil }
        var used = 1
        let value: UInt32
        if size == 4 {
            guard words.count > 2 else { return nil }
            value = UInt32(words[1]) << 16 | UInt32(words[2])
            used = 3
        } else {
            guard words.count > 1 else { return nil }
            value = UInt32(words[1]) & (size == 1 ? 0xFF : 0xFFFF)
            used = 2
        }
        let register = op & 7
        asm.movImm(9, value)
        switch op & 0x0F00 {
        case 0x0400: arithmetic(&asm, destination: register, size: size, subtract: true, store: true, extend: true)
        case 0x0600: arithmetic(&asm, destination: register, size: size, subtract: false, store: true, extend: true)
        case 0x0C00: arithmetic(&asm, destination: register, size: size, subtract: true, store: false, extend: false)
        default:
            asm.ldr(8, block, d(register))
            switch op & 0x0F00 {
            case 0x0000: asm.orrReg(16, 8, 9)
            case 0x0200: asm.andReg(16, 8, 9)
            default: asm.eorReg(16, 8, 9)
            }
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, register, size: size)
        }
        return used
    }

    /// OR, SUB, SUBA, CMP, CMPA, EOR, AND, EXG, ADD, ADDA: on registers, and `<ea>,Dn`/`<ea>,An`
    /// with any source `compiledSource` takes.
    private static func emitGroup(_ words: [UInt16], index: Int, pc: UInt32,
                                  _ asm: inout ARM64Assembler, _ exits: inout [Exit]) -> Int? {
        let op = Int(words[0])
        let low = op & 7, mode = (op >> 3) & 7, high = (op >> 9) & 7
        let opmode = (op >> 6) & 7
        let group = op >> 12
        var used = 1
        var read = false
        func finish() -> Int {
            if read { stopIfAsked(&asm, &exits, index: index, pc: pc, used: used) }
            return used
        }
        guard compiledSource(mode: mode, register: low) || (group == 0xB && mode == 1) else { return nil }

        if group == 0xC, opmode >= 5, mode <= 1, op & 0xF1F8 == 0xC140 || op & 0xF1F8 == 0xC148 || op & 0xF1F8 == 0xC188 {
            // EXG Dx,Dy / Ax,Ay / Dx,Ay
            let first = op & 0xF1F8 == 0xC148 ? a(high) : d(high)
            let second = op & 0xF1F8 == 0xC140 ? d(low) : a(low)
            asm.ldr(8, block, first)
            asm.ldr(9, block, second)
            asm.str(9, block, first)
            asm.str(8, block, second)
            return 1
        }

        if group == 0xC && (opmode == 3 || opmode == 7) { // MULU.W, MULS.W <ea>,Dn
            guard mode != 1, let loaded = loadSource(words, &used, mode: mode, register: low, size: 2,
                                                     index: index, pc: pc, &asm, &exits) else { return nil }
            read = loaded
            asm.ldr(8, block, d(high))
            if opmode == 7 { asm.sxth(8, 8); asm.sxth(9, 9) } else { asm.emit(0x5300_3D08); asm.emit(0x5300_3D29) } // uxth
            asm.emit(0x1B09_7D10)                  // mul w16, w8, w9
            asm.str(16, block, d(high))
            testValue(&asm, 16, size: 4)
            return finish()
        }
        if group == 0xB && opmode >= 4 && mode == 1 && opmode != 7 { // CMPM (Ay)+,(Ax)+
            let size = 1 << (opmode & 3)
            guard sourceOperand(words, &used, mode: 3, register: low, size: size, index: index, pc: pc, &asm, &exits) != nil
            else { return nil }
            asm.movReg(25, 23)                     // the source, kept across the second load
            let step = UInt32(size == 1 && high == 7 ? 2 : size)
            if high == low { asm.movReg(21, 24) } else { asm.ldr(21, block, a(high)) }
            asm.addImm(22, 21, step)
            load(&asm, &exits, index: index, pc: pc, size: size)
            asm.str(24, block, a(low))
            asm.str(22, block, a(high))
            let shift = UInt32(32 - size * 8)
            asm.movReg(8, 23)
            asm.movReg(9, 25)
            if size < 4 { asm.lslImm(8, 8, shift); asm.lslImm(9, 9, shift) }
            subs(&asm, 16, 8, 9)
            arithmeticFlags(&asm, subtract: true, extend: false)
            read = true
            return finish()
        }
        if opmode == 3 || opmode == 7 { // ADDA, SUBA, CMPA (MULx/DIVx in groups 8 and C)
            guard group == 0x9 || group == 0xB || group == 0xD,
                  let loaded = loadSource(words, &used, mode: mode, register: low, size: opmode == 3 ? 2 : 4,
                                          index: index, pc: pc, &asm, &exits) else { return nil }
            read = loaded
            if opmode == 3 { asm.sxth(9, 9) }
            asm.ldr(8, block, a(high))
            switch group {
            case 0xD: asm.addReg(8, 8, 9); asm.str(8, block, a(high))
            case 0x9: asm.subReg(8, 8, 9); asm.str(8, block, a(high))
            default: subs(&asm, 31, 8, 9); arithmeticFlags(&asm, subtract: true, extend: false)
            }
            return finish()
        }

        let size = 1 << (opmode & 3)
        if opmode >= 4 && mode >= 2 { // OR, SUB, EOR, AND, ADD Dn,<ea>
            let operation: Update = [0x8: .or, 0x9: .subtract, 0xB: .eor, 0xC: .and, 0xD: .add][group]!
            return emitReadModifyWrite(words, mode: mode, register: low, size: size, operation: operation,
                                       index: index, pc: pc, &asm, &exits) { $0.ldr(9, block, d(high)) }
        }
        if (group == 0xD || group == 0x9) && opmode >= 4 && opmode != 7 && mode == 0 { // ADDX, SUBX Dy,Dx
            emitExtendedArithmetic(op, &asm)
            return 1
        }
        if opmode >= 4 { // to <ea>: only EOR Dx,Dy has a register destination here
            guard group == 0xB, mode == 0 else { return nil }
            asm.ldr(8, block, d(high))
            asm.ldr(9, block, d(low))
            asm.eorReg(16, 9, 8)
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, low, size: size)
            return 1
        }
        guard !(mode == 1 && (size == 1 || group == 0x8 || group == 0xC)),
              let loaded = loadSource(words, &used, mode: mode, register: low, size: size,
                                      index: index, pc: pc, &asm, &exits) else { return nil }
        read = loaded
        switch group {
        case 0xD: arithmetic(&asm, destination: high, size: size, subtract: false, store: true, extend: true)
        case 0x9: arithmetic(&asm, destination: high, size: size, subtract: true, store: true, extend: true)
        case 0xB: arithmetic(&asm, destination: high, size: size, subtract: true, store: false, extend: false)
        default: // OR, AND
            asm.ldr(8, block, d(high))
            if group == 0x8 { asm.orrReg(16, 8, 9) } else { asm.andReg(16, 8, 9) }
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, high, size: size)
        }
        return finish()
    }

    /// CLR, NEG, NOT, TST, SWAP, EXT, EXTB on a data register.
    private static func emitMiscellaneous(_ op: Int, _ asm: inout ARM64Assembler) -> Bool {
        let register = op & 7
        switch op & 0xFFF8 {
        case 0x4840: // SWAP
            asm.ldr(8, block, d(register))
            asm.emit(0x1388_4108) // ror w8, w8, #16 (extr w8, w8, w8, #16)
            asm.str(8, block, d(register))
            testValue(&asm, 8, size: 4)
            return true
        case 0x4880, 0x48C0, 0x49C0: // EXT.W, EXT.L, EXTB.L
            asm.ldr(8, block, d(register))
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
            asm.ldr(8, block, d(register))
            let shift = UInt32(32 - size * 8)
            if size < 4 { asm.lslImm(8, 8, shift) }
            subs(&asm, 16, 31, 8)
            arithmeticFlags(&asm, subtract: true, extend: true)
            if size < 4 { asm.lsrImm(16, 16, shift) }
            storeData(&asm, 16, register, size: size)
        case 0x4600: // NOT
            asm.ldr(8, block, d(register))
            asm.emit(0x2A28_03F0) // orn w16, wzr, w8
            testValue(&asm, 16, size: size)
            storeData(&asm, 16, register, size: size)
        case 0x4A00: // TST
            asm.ldr(8, block, d(register))
            testValue(&asm, 8, size: size)
        default:
            return false
        }
        return true
    }
}

#endif
