import Testing
@testable import M68K

#if arch(arm64)
// MC68040BlockCompiler against the interpreter: every opcode it compiles, alone, on registers
// chosen to reach each condition code, and then random runs of them. Registers, PC and SR
// (all of CCR) must come out the same.

private let edges: [UInt32] = [0, 1, 2, 0x7F, 0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF, 0x1_0000,
                               0x7FFF_FFFF, 0x8000_0000, 0x8000_0001, 0xFFFF_FFFE, 0xFFFF_FFFF,
                               0x1234_5678, 0x89AB_CDEF, 0x0000_7F80, 0xFF00_00FF]

private struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    mutating func register() -> UInt32 {
        below(3) == 0 ? UInt32(truncatingIfNeeded: next()) : edges[below(edges.count)]
    }
}

private let compiled: [UInt16] = (0...0xFFFF).map(UInt16.init).filter(MC68040BlockCompiler.registerOnly)
private let origin: UInt32 = 0x1000

private func machine(_ program: [UInt16], _ random: inout Random) -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in program.enumerated() {
        bus.ram[Int(origin) + index * 2] = UInt8(word >> 8)
        bus.ram[Int(origin) + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var cpu = MC68040()
    for index in 0..<8 { cpu[data: index] = random.register() }
    for index in 0..<7 { cpu[address: index] = random.register() }
    cpu.userStackPointer = random.register()
    cpu.interruptStackPointer = random.register()
    cpu.masterStackPointer = random.register()
    cpu.statusRegister = [0x2700, 0x0000, 0x3700][random.below(3)] | UInt16(random.below(32))
    cpu.programCounter = origin
    return (cpu, bus)
}

/// Nil when both agree; otherwise what differed.
private func compare(_ program: [UInt16], arena: CodeArena, _ random: inout Random) throws -> String? {
    let (code, count, _) = MC68040BlockCompiler.assemble(program, pc: origin)
    guard count == program.count else { return "compiled \(count) of \(program.count)" }
    let entry = unsafeBitCast(arena.install(code), to: MC68040BlockCompiler.Entry.self)
    var (expected, bus) = machine(program, &random)
    let block = MC68040RegisterBlock()
    block.load(from: expected)
    var actual = expected
    for _ in program { try expected.step(memory: &bus) }
    guard entry(block.base, nil, UInt32(count)) == UInt32(count) else { return "wrong count" }
    block.store(into: &actual)
    if actual == expected { return nil }
    let d = (0..<8).filter { actual[data: $0] != expected[data: $0] }.map { "D\($0)" }
    let a = (0..<8).filter { actual[address: $0] != expected[address: $0] }.map { "A\($0)" }
    let sr = actual.statusRegister == expected.statusRegister ? "" :
        " SR \(String(expected.statusRegister, radix: 16)) vs \(String(actual.statusRegister, radix: 16))"
    return (d + a).joined(separator: ",") + sr + (actual.programCounter == expected.programCounter ? "" : " PC")
}

/// Every Bcc and BRA with a byte displacement, Bcc.W and every DBcc, alone, on random
/// registers and condition codes: taken or not, the PC, the counter and nothing else.
@Test func everyBranchMatchesTheInterpreter() throws {
    let arena = try #require(CodeArena())
    var random = Random(state: 0x6804_0004)
    var failures: [String] = []
    var programs: [[UInt16]] = []
    for opcode in UInt16(0x6000)...0x6FFF where opcode & 0x0F00 != 0x0100 {
        switch opcode & 0xFF {
        case 0: programs.append([opcode, UInt16(truncatingIfNeeded: -0x0122)])
        case 0xFF: programs.append([opcode, 0xFFFE, 0x1234])
        default: programs.append([opcode])
        }
    }
    for condition in 0..<16 { for register in 0..<8 {
        programs.append([UInt16(0x50C8 | condition << 8 | register), 0xFFF6])
    } }
    for words in programs {
        #expect(MC68040BlockCompiler.isBranch(words[0]))
        let (code, count, used) = MC68040BlockCompiler.assemble(words, pc: origin)
        guard count == 1, used == words.count else { failures.append("\(words): not compiled"); continue }
        let entry = unsafeBitCast(arena.install(code), to: MC68040BlockCompiler.Entry.self)
        for _ in 0..<(words.count == 2 ? 40 : 3) {
            var (expected, bus) = machine(words, &random)
            if random.below(3) == 0 { expected[data: Int(words[0] & 7)] = expected[data: Int(words[0] & 7)] & 0xFFFF_0000 }
            let block = MC68040RegisterBlock()
            block.load(from: expected)
            var actual = expected
            try expected.step(memory: &bus)
            let done = entry(block.base, nil, 1)
            block.store(into: &actual)
            if done != 1 || actual != expected {
                failures.append("\(words.map { String($0, radix: 16) }) PC \(String(expected.programCounter, radix: 16)) vs \(String(actual.programCounter, radix: 16))")
                break
            }
        }
        if failures.count >= 10 { break }
    }
    #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
}

@Test func compiledOpcodesCoverTheRegisterInstructions() {
    // MOVEQ alone is 2,048 opcodes; every family here together (NOP, LEA (An),An, all 3,072
    // register shifts and rotates, BTST/BCHG/BCLR/BSET Dn, TST An, Scc Dn, MULU/MULS.W Dn
    // and #data, ADDX/SUBX Dy,Dx included) is 9,937.
    #expect(compiled.count == 9_937)
    for opcode: UInt16 in [0x7001, 0x2001, 0x3041, 0x5281, 0x5348, 0xD081, 0x9282, 0xB081, 0xB181,
                           0xC081, 0x8081, 0xD1C1, 0x93C8, 0xB1C9, 0xC141, 0xC149, 0xC189,
                           0x4280, 0x4480, 0x4680, 0x4A80, 0x4840, 0x4880, 0x48C0, 0x49C0, 0xD181, 0x9343] {
        #expect(MC68040BlockCompiler.compiles(opcode), "\(String(opcode, radix: 16))")
    }
    // MOVE with memory operands compiles, with its extension words, but is not register-only.
    for (opcode, words): (UInt16, Int) in [(0x2010, 1), (0x2081, 1), (0x20D9, 1), (0x2121, 1), (0x2028, 2),
                                           (0x2168, 3), (0x1F00, 1), (0x3228, 2), (0x203C, 3), (0x103C, 2),
                                           (0x2038, 2), (0x21C0, 2), (0x23F9, 5), (0x203A, 2), (0xD0B9, 3),
                                           (0xB0A8, 2), (0xD1D0, 1), (0x4A90, 1), (0x4AB9, 3), (0x4A3C, 2),
                                           (0x4290, 1), (0x42B8, 2), (0x0280, 3), (0x0640, 2), (0x0C01, 2),
                                           (0x2030, 2), (0x203B, 2), (0x41F0, 2), (0x2180, 2), (0x21B0, 3), (0xD0B0, 2),
                                           (0xD190, 1), (0x52A8, 2), (0x4868, 2), (0x4879, 3), (0x8198, 1), (0xB3A0, 1), (0xC3B0, 2), (0x5339, 3),
                                           (0x0290, 3), (0x0C79, 4), (0x0A28, 3), (0x06B0, 4), (0x0C3A, 3),
                                           (0x48E7, 2), (0x4CEE, 3), (0x4CDF, 2), (0x48B9, 4), (0x4CFB, 3),
                                           (0xC0D0, 1), (0xC1E8, 2), (0x4C00, 2), (0x4C28, 3), (0xB188, 1), (0xB308, 1),
                                           (0x0810, 2), (0x08E8, 3), (0x0150, 1), (0x01F9, 3), (0x013C, 2),
                                           (0x40C0, 1), (0x46C3, 1), (0x46FC, 2), (0x007C, 2), (0x027C, 2), (0x4E7A, 2),
                                           (0x4C6B, 3), (0x4C7C, 4), (0x4C40, 2), (0x4650, 1), (0x44B9, 3), (0x4AD0, 1), (0x42B0, 2)] {
        #expect(MC68040BlockCompiler.length(opcode) == words, "\(String(opcode, radix: 16))")
        #expect(!MC68040BlockCompiler.registerOnly(opcode))
    }
    // Not compiled: CHK, BTST #n,An (invalid), MOVEP, ADDX -(Ay),-(Ax), DIV.W, ABCD, MOVE (An),SR, MOVEC writes,
    // RTE, MOVE.B to an address register, memory shifts and rotates, an
    // ALU result to a PC-relative operand, CLR An, ANDI to CCR or SR, Scc of memory.
    for opcode: UInt16 in [0x4180, 0xD189, 0x80C1, 0xC101, 0x46D0, 0x4E73,
                           0x1040, 0xE1C0, 0xE1F8, 0xE7D0, 0x0808, 0x0108, 0xD1BA, 0x4248, 0x023C, 0x52D0, 0x4E7B] {
        #expect(!MC68040BlockCompiler.compiles(opcode), "\(String(opcode, radix: 16))")
    }
}

@Test func everyCompiledOpcodeMatchesTheInterpreter() throws {
    let arena = try #require(CodeArena())
    var random = Random(state: 0x6804_0001)
    var failures: [String] = []
    for opcode in compiled {
        for _ in 0..<6 {
            if let difference = try compare([opcode], arena: arena, &random) {
                failures.append("\(String(opcode, radix: 16)): \(difference)")
                break
            }
        }
        if failures.count >= 20 { break }
    }
    #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
}

@Test func randomRunsMatchTheInterpreter() throws {
    let arena = try #require(CodeArena())
    var random = Random(state: 0x6804_0002)
    var failures: [String] = []
    for _ in 0..<4_000 {
        let program = (0..<(1 + random.below(MC68040BlockCompiler.maxInstructions))).map { _ in compiled[random.below(compiled.count)] }
        if let difference = try compare(program, arena: arena, &random) {
            failures.append(program.map { String($0, radix: 16) }.joined(separator: " ") + ": " + difference)
            if failures.count >= 5 { break }
        }
    }
    #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
}

@Test func assemblyStopsAtTheFirstInstructionItDoesNotCompile() {
    #expect(MC68040BlockCompiler.assemble([0x7001, 0x5280, 0x4E73, 0x7002], pc: origin).count == 2)
    // BRA ends the block: nothing after it can run.
    let bra = MC68040BlockCompiler.assemble([0x7001, 0x60FE, 0x7002], pc: origin)
    // MOVE.L (d8,A0,D1.W),D0 compiles with a brief extension word and with a full-format one
    // ((A0,D1.W), $1110); a reserved full-format word ($1118) is left to the interpreter and
    // the block ends before it. ([bd,A0],od), index suppressed, word bd and od ($0162) takes 3 more words.
    #expect(MC68040BlockCompiler.assemble([0x7001, 0x2030, 0x1004, 0x7002], pc: origin).count == 3)
    #expect(MC68040BlockCompiler.assemble([0x7001, 0x2030, 0x1110, 0x7002], pc: origin).count == 3)
    #expect(MC68040BlockCompiler.assemble([0x7001, 0x2030, 0x1118, 0x7002], pc: origin).count == 1)
    let indirect = MC68040BlockCompiler.assemble([0x7001, 0x2030, 0x0162, 0x0010, 0x0004, 0x7002], pc: origin)
    #expect(indirect.count == 3 && indirect.words == 6)
    #expect(bra.count == 2 && bra.words == 2)
    #expect(MC68040BlockCompiler.assemble([0x4E73], pc: origin).count == 0)
    #expect(MC68040BlockCompiler.assemble([UInt16](repeating: 0x5280, count: 100), pc: origin).count == MC68040BlockCompiler.maxInstructions)
    // MOVE.L 4(A0),8(A1) takes three words; a missing extension word ends the block before it.
    let move = MC68040BlockCompiler.assemble([0x7001, 0x2368, 0x0004, 0x0008, 0x7002], pc: origin)
    #expect(move.count == 3 && move.words == 5)
    #expect(MC68040BlockCompiler.assemble([0x7001, 0x2368, 0x0004], pc: origin).count == 1)
}
#endif

#if arch(arm64)
/// Compiled blocks keep the AAPCS64 callee-saved registers x19-x28 for their caller, also
/// blocks that call nothing (LEA and JMP use w25, an immediate operand w23). A trampoline
/// fills x19-x28 with known values, calls the block and answers which of them changed.
@Test func compiledBlocksKeepTheCallersRegisters() throws {
    let arena = try #require(CodeArena())
    var t = ARM64Assembler(block: 0)
    t.emit(0xA9BA_7BFD); t.emit(0xA901_53F3); t.emit(0xA902_5BF5) // stp x29,x30 / x19,x20 / x21,x22
    t.emit(0xA903_63F7); t.emit(0xA904_6BF9); t.emit(0xA905_73FB) // x23,x24 / x25,x26 / x27,x28
    for register in UInt32(19)...28 { t.movImm(register, 0x5A00 | register) }
    t.emit(0xD63F_0060)                                            // blr x3
    t.movImm(0, 0)
    for register in UInt32(19)...28 {
        t.movImm(9, 0x5A00 | register)
        t.cmpReg(register, 9)
        t.cset(10, ARM64Assembler.ne)
        t.orrLsl(0, 0, 10, register)
    }
    t.emit(0xA945_73FB); t.emit(0xA944_6BF9); t.emit(0xA943_63F7)
    t.emit(0xA942_5BF5); t.emit(0xA941_53F3); t.emit(0xA8C6_7BFD)
    t.ret()
    t.resolve()
    let trampoline = unsafeBitCast(arena.install(t.code),
        to: (@convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?, UInt32, UnsafeRawPointer) -> UInt32).self)
    // LEA 4(A0),A1; JMP (A1) / ADD.L #5,D0 twice / MOVEQ, LSL / ORI.W #1,D2; LEA $1000.W,A3
    for words: [UInt16] in [[0x43E8, 0x0004, 0x4ED1], [0xD0BC, 0, 5, 0xD0BC, 0, 5], [0x7001, 0xE388],
                            [0x0042, 0x0001, 0x47F8, 0x1000]] {
        let (code, count, _) = MC68040BlockCompiler.assemble(words, pc: 0x1000)
        #expect(count >= 2)
        let block = MC68040RegisterBlock()
        let changed = trampoline(block.base, nil, 64, arena.install(code))
        #expect(changed == 0, "\(words.map { String($0, radix: 16) }): \(String(changed, radix: 2))")
    }
}
#endif
