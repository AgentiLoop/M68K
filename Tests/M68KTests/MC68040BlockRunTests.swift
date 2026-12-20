import Testing
@testable import M68K

#if arch(arm64)
// `MC68040.run` with compiled blocks against `run` without, on random programs of compiled
// instructions (register-only ones and MOVE with memory operands) broken up by NOPs and run
// in batches of random sizes. Every address is a byte of its own, starting out as the byte
// of a 64 KB pattern it falls on (the program is in it at $1000), except a window that
// answers with a bus error and a window of "device" that asks the run to end and logs each
// access with the instruction it came from. Nothing is reached through two addresses: a
// block notices a store into its own code only at the addresses it runs from
// (MC68040BlockCache). Registers, memory, the log and every batch's count must come out
// the same.

private struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
}

private struct BusError: M68KAccessFault, Equatable {
    let faultAddress: UInt32
    let faultIsWrite: Bool
}

private struct MirrorBus: M68KBus {
    var ram = [UInt8](repeating: 0, count: 0x1_0000)
    /// Every byte written, by its whole address.
    var written: [UInt32: UInt8] = [:]
    /// Whether the bus reports `codeVersion`: a write counter for each 4 KB page, above a
    /// value of this bus's own, as a machine's versions never repeat (the cache outlives buses).
    var versioned = false
    var epoch: UInt64 = 0
    var pageWrites = [UInt64](repeating: 0, count: 16)
    var needsAttention = false
    var progress = 0
    /// Device accesses: (instructions of the run done, address, value or -1 for a read).
    var log: [String] = []

    private mutating func check(_ address: UInt32, write: Bool) throws -> Bool {
        switch (address >> 16) & 0xFF {
        case 0x5A: throw BusError(faultAddress: address, faultIsWrite: write)
        case 0xDE: needsAttention = true; return true
        default: return false
        }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 {
        if try check(address, write: false) { log.append("\(progress) r \(address)"); return 0xA5 }
        return written[address] ?? ram[Int(address & 0xFFFF)]
    }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        if try check(address, write: true) { log.append("\(progress) w \(address) \(value)"); return }
        pageWrites[Int(address & 0xFFFF) >> 12] &+= 1
        written[address] = value
    }
    mutating func codeVersion(at address: UInt32) -> UInt64? {
        guard versioned, (address >> 16) & 0xFF != 0x5A, (address >> 16) & 0xFF != 0xDE else { return nil }
        return epoch << 32 | pageWrites[Int(address & 0xFFFF) >> 12]
    }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }
    mutating func longRead(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }
    mutating func runProgress(_ executed: Int) { progress = executed }
}

private let registerOpcodes = (0...0xFFFF).map(UInt16.init).filter(MC68040BlockCompiler.registerOnly)
/// Every other compiled instruction that is not a branch, and its words.
private let otherOpcodes = (0...0xFFFF).map(UInt16.init).filter {
    MC68040BlockCompiler.compiles($0) && !MC68040BlockCompiler.registerOnly($0) && !MC68040BlockCompiler.isBranch($0)
}

/// Any of `otherOpcodes`, with extension words that make useful addresses and values.
private func otherInstruction(_ random: inout Random) -> [UInt16] {
    let opcode = otherOpcodes[random.below(otherOpcodes.count)]
    let extra = MC68040BlockCompiler.length(opcode) - 1
    let choices: [UInt16] = [0, 2, 4, 0x7FFE, 0xFFFE, 0x8000, 1, 0x0012, 0x00DE, 0x005A, 0x1040, 0x7000]
    return [opcode] + (0..<extra).map { _ in random.below(3) == 0 ? UInt16(truncatingIfNeeded: random.next()) : choices[random.below(choices.count)] }
}

/// MOVE or MOVEA with a random size and operands, at least one of them in memory.
private func memoryMove(_ random: inout Random) -> [UInt16] {
    while true {
        let size = [1, 3, 2][random.below(3)] // the size field: byte, word, long
        let sourceMode = random.below(6), destinationMode = random.below(6)
        guard sourceMode >= 2 || destinationMode >= 2 else { continue }
        guard size != 1 || (sourceMode != 1 && destinationMode != 1) else { continue }
        let opcode = UInt16(size << 12 | random.below(8) << 9 | destinationMode << 6 | sourceMode << 3 | random.below(8))
        var words = [opcode]
        for mode in [sourceMode, destinationMode] where mode == 5 {
            words.append(UInt16(truncatingIfNeeded: [0, 2, 4, 0x7FFE, -2, -0x8000, 1][random.below(7)]))
        }
        return words
    }
}

private func program(_ random: inout Random) -> [UInt16] {
    var words: [UInt16] = []
    while words.count < 0x2F0 {
        switch random.below(10) {
        case 0:
            // A branch within the program (now and then into an extension word), or a NOP.
            let span = UInt16(truncatingIfNeeded: (random.below(40) - 24) * 2)
            switch random.below(4) {
            case 0: words.append(UInt16(0x6000 | random.below(16) << 8) | (span == 0 ? 2 : span & 0xFF))
            case 1: words += [UInt16(0x50C8 | random.below(16) << 8 | random.below(8)), span &- 2]
            case 2: words.append(0x4E71)
            default: words.append(UInt16(0x6200 | random.below(14) << 8) | (span == 0 ? 2 : span & 0xFF))
            }
        case 1, 2: words += memoryMove(&random)
        case 3, 4: words += otherInstruction(&random)
        default: words.append(registerOpcodes[random.below(registerOpcodes.count)])
        }
    }
    return words + [0x60FE] // BRA.S to itself
}

/// An address register's value: plain RAM mostly, now and then the hole or the device.
private func address(_ random: inout Random) -> UInt32 {
    let low = UInt32(random.below(0x1_0000))
    switch random.below(12) {
    case 0: return 0x005A_0000 | low
    case 1: return 0x00DE_0000 | low
    default: return UInt32(random.below(256)) << 24 | 0x0012_0000 | low
    }
}

private func start(_ words: [UInt16], _ random: inout Random) -> (MC68040, MirrorBus) {
    var bus = MirrorBus()
    for index in bus.ram.indices { bus.ram[index] = UInt8(truncatingIfNeeded: random.next()) }
    for (index, word) in words.enumerated() {
        bus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        bus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    bus.versioned = random.below(2) == 0
    bus.epoch = random.next() & 0xFFFF_FFFF
    var cpu = MC68040()
    cpu.stopsOnIllegalInstruction = false
    cpu.stopsOnAddressError = false
    for index in 0..<8 { cpu[data: index] = UInt32(truncatingIfNeeded: random.next()) }
    for index in 0..<7 { cpu[address: index] = address(&random) }
    cpu.interruptStackPointer = address(&random)
    cpu.userStackPointer = address(&random)
    cpu.statusRegister = [0x2700, 0x0700][random.below(2)] | UInt16(random.below(32))
    cpu.programCounter = 0x1000
    return (cpu, bus)
}

/// With chaining (each block going straight on into the next compiled one) and without.
@Test(arguments: [false, true])
func runWithCompiledBlocksMatchesTheInterpreter(chaining: Bool) throws {
    let blocks = try #require(MC68040BlockCache())
    blocks.chaining = chaining
    var random = Random(state: 0x6804_0003)
    var touched = 0, stops = 0
    for trial in 0..<300 {
        let words = program(&random)
        var (plain, plainBus) = start(words, &random)
        var compiled = plain, compiledBus = plainBus
        var total = 0
        while total < 500 {
            let batch = 1 + random.below(40)
            var done = 0, doneCompiled = 0
            var thrown: String?, errorCompiled: String?
            do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
            do {
                try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled,
                                 routines: NoHostRoutines(), blocks: blocks)
            } catch { errorCompiled = "\(error)" }
            #expect(thrown == errorCompiled && done == doneCompiled, "trial \(trial) after \(total)")
            if plainBus.needsAttention { stops += 1 }
            #expect(plainBus.needsAttention == compiledBus.needsAttention)
            plainBus.needsAttention = false
            compiledBus.needsAttention = false
            guard thrown == nil, errorCompiled == nil, done == doneCompiled, compiled == plain else { break }
            total += done
        }
        #expect(compiled == plain, "trial \(trial)")
        #expect(compiledBus.written == plainBus.written, "trial \(trial)")
        #expect(compiledBus.log == plainBus.log, "trial \(trial)")
        if !plainBus.log.isEmpty { touched += 1 }
    }
    // The programs did reach the device, and blocks with memory operands ran.
    #expect(stops > 100 && touched > 50)
    #expect(blocks.runs > 1_000 && blocks.instructions >= 2 * blocks.runs)
}

/// A bit field instruction with an immediate offset and width (any of them, BFFFO too, which
/// stays with the interpreter) on Dn or memory through (An), (d16,An), (d8,An,Xn), absolute or
/// the PC; now and then one with a register offset or width (not compiled either).
private func bitFieldInstruction(_ random: inout Random) -> [UInt16] {
    let operation = random.below(8)
    let modes: [(Int, Int?)] = [(0, nil), (2, nil), (5, nil), (6, nil), (7, 0), (7, 1), (7, 2), (7, 3)]
    let (mode, fixed) = modes[random.below(modes.count)]
    let register = fixed ?? random.below(8)
    var fieldWord = UInt16(random.below(8) << 12 | random.below(32) << 6 | random.below(32))
    if random.below(10) == 0 { fieldWord |= [0x0800, 0x0020][random.below(2)] }
    var words = [UInt16(0xE8C0 | operation << 8 | mode << 3 | register), fieldWord]
    switch (mode, register) {
    case (5, _), (7, 0), (7, 2): words.append(UInt16(truncatingIfNeeded: [0, 2, 0x7FFE, -2, 1, 0x40][random.below(6)]))
    case (6, _), (7, 3): words.append(UInt16(random.below(8) << 12 | random.below(2) << 11 | random.below(256)))
    case (7, 1): words += [0x0012, UInt16(random.below(0x1_0000))]
    default: break
    }
    return words
}

/// Bit field instructions among register instructions, against the interpreter.
@Test func bitFieldsInBlocksMatchTheInterpreter() throws {
    let blocks = try #require(MC68040BlockCache())
    blocks.chaining = true
    var random = Random(state: 0x6804_0B1F)
    for trial in 0..<300 {
        var words: [UInt16] = []
        while words.count < 0x2F0 {
            words += random.below(2) == 0 ? bitFieldInstruction(&random) : [registerOpcodes[random.below(registerOpcodes.count)]]
        }
        var (plain, plainBus) = start(words + [0x60FE], &random)
        var compiled = plain, compiledBus = plainBus
        var total = 0
        while total < 500 {
            let batch = 1 + random.below(40)
            var done = 0, doneCompiled = 0
            var thrown: String?, errorCompiled: String?
            do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
            do {
                try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled,
                                 routines: NoHostRoutines(), blocks: blocks)
            } catch { errorCompiled = "\(error)" }
            #expect(thrown == errorCompiled && done == doneCompiled, "trial \(trial) after \(total)")
            #expect(plainBus.needsAttention == compiledBus.needsAttention)
            plainBus.needsAttention = false
            compiledBus.needsAttention = false
            guard thrown == nil, errorCompiled == nil, done == doneCompiled, compiled == plain else { break }
            total += done
        }
        #expect(compiled == plain, "trial \(trial)")
        #expect(compiledBus.written == plainBus.written, "trial \(trial)")
        #expect(compiledBus.log == plainBus.log, "trial \(trial)")
    }
    // Memory fields at the hole or the device end blocks early: runs average under two instructions.
    #expect(blocks.runs > 1_000 && blocks.instructions > blocks.runs)
}

@Test func aRewrittenBlockIsCompiledAgain() throws {
    let blocks = try #require(MC68040BlockCache())
    var bus = TestBus()
    // MOVEQ #1,D0; ADDQ.L #1,D0; ADDQ.L #1,D0; RTE (not compiled)
    for (index, byte) in [0x70, 0x01, 0x52, 0x80, 0x52, 0x80, 0x4E, 0x73].enumerated() { bus.ram[0x1000 + index] = UInt8(byte) }
    var cpu = MC68040()
    cpu.statusRegister = 0x2700
    func runFrom(_ cpu: inout MC68040) throws {
        cpu.programCounter = 0x1000
        var done = 0
        try cpu.run(memory: &bus, instructions: 3, executed: &done, routines: NoHostRoutines(), blocks: blocks)
    }
    try runFrom(&cpu)
    #expect(cpu[data: 0] == 3)
    bus.ram[0x1005] = 0x84 // the second ADDQ.L #1,D0 becomes ADDQ.L #1,D4
    try runFrom(&cpu)
    #expect(cpu[data: 0] == 2 && cpu[data: 4] == 1)
    #expect(blocks.compiled == 2 && blocks.runs == 2)
}

@Test func aBlockThatStoresIntoItselfEndsAfterTheStore() throws {
    let blocks = try #require(MC68040BlockCache())
    var bus = TestBus()
    // MOVE.W D1,(A0); MOVEQ #1,D0; MOVEQ #2,D0; RTE  with A0 at the second MOVEQ and
    // D1 = MOVEQ #7,D0: the interpreter then runs MOVEQ #7,D0.
    for (index, byte) in [0x30, 0x81, 0x70, 0x01, 0x70, 0x02, 0x4E, 0x73].enumerated() { bus.ram[0x1000 + index] = UInt8(byte) }
    var cpu = MC68040()
    cpu.statusRegister = 0x2700
    cpu[address: 0] = 0x1004
    cpu[data: 1] = 0x7007
    cpu.programCounter = 0x1000
    var done = 0
    try cpu.run(memory: &bus, instructions: 3, executed: &done, routines: NoHostRoutines(), blocks: blocks)
    #expect(done == 3 && cpu[data: 0] == 7 && cpu.programCounter == 0x1006)
    // The rest, rewritten, is a block of its own.
    #expect(blocks.compiled == 2 && blocks.runs == 2 && blocks.instructions == 3)
}
#endif

#if arch(arm64)
/// A loop whose branch goes back to the block's own start stays in compiled code, pass after
/// pass, and stops where the run's limit falls, as the interpreter would; one that touches
/// a device leaves after each pass.
@Test(arguments: [false, true])
func aLoopBackToTheBlockStartStaysCompiled(device: Bool) throws {
    let blocks = try #require(MC68040BlockCache())
    // loop: ADDQ.L #1,D0; MOVE.L D0,(A0); SUBQ.L #1,D1; BNE.S loop; NOP
    let words: [UInt16] = [0x5280, 0x2080, 0x5381, 0x66F8, 0x4E71, 0x60FE]
    var plainBus = MirrorBus()
    for (index, word) in words.enumerated() {
        plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var plain = MC68040()
    plain.statusRegister = 0x2700
    plain.programCounter = 0x1000
    plain[address: 0] = device ? 0x00DE_0100 : 0x0012_8000
    plain[data: 1] = 1_000
    var compiled = plain, compiledBus = plainBus
    for batch in [1, 5, 997, 2_000, 1_003] {
        var done = 0, doneCompiled = 0
        try plain.run(memory: &plainBus, instructions: batch, executed: &done)
        try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        #expect(done == doneCompiled && compiled == plain && compiledBus.written == plainBus.written && compiledBus.log == plainBus.log)
        plainBus.needsAttention = false
        compiledBus.needsAttention = false
    }
    if !device {
        #expect(compiled[data: 0] == 1_000 && compiled[data: 1] == 0)
        // Whole passes ran in a few block runs, not one a pass.
        #expect(blocks.runs < 20 && blocks.instructions > 3_900)
    }
}
#endif

#if arch(arm64)
/// Calls and returns (BSR, JSR (xxx).L, JSR (d16,PC), JMP (An), RTS) against the
/// interpreter, with the stack in RAM, on a device, and where it bus-errors.
@Test(arguments: [UInt32(0x0012_8000), 0x00DE_0400, 0x005A_0400])
func callsAndReturnsMatchTheInterpreter(stack: UInt32) throws {
    let blocks = try #require(MC68040BlockCache())
    blocks.chaining = true   // calls and returns end blocks: each goes on into the next
    // $1000 MOVEQ #3,D1; $1002 BSR.S $1010; $1004 JSR $1016.L; $100A JSR ($A,PC) = $1016;
    // $100E JMP (A0) with A0 = $1002, round again. $1010 ADDQ.L #1,D0; RTS. $1016 RTS.
    let words: [UInt16] = [0x7203, 0x610C, 0x4EB9, 0x0000, 0x1016, 0x4EBA, 0x000A, 0x4ED0,
                           0x5280, 0x4E75, 0x5482, 0x4E75, 0x5381, 0x4E75, 0x4E71, 0x60FE]
    var plainBus = MirrorBus()
    for (index, word) in words.enumerated() {
        plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var plain = MC68040()
    plain.stopsOnIllegalInstruction = false
    plain.stopsOnAddressError = false
    plain.statusRegister = 0x2700
    plain.programCounter = 0x1000
    plain[address: 0] = 0x1002
    plain.interruptStackPointer = stack
    var compiled = plain, compiledBus = plainBus
    for batch in [1, 2, 3, 7, 40, 100] {
        var done = 0, doneCompiled = 0
        var thrown: String?, thrownCompiled: String?
        do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
        do {
            try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        } catch { thrownCompiled = "\(error)" }
        #expect(thrown == thrownCompiled && done == doneCompiled)
        #expect(compiled == plain && compiledBus.written == plainBus.written && compiledBus.log == plainBus.log)
        plainBus.needsAttention = false
        compiledBus.needsAttention = false
    }
    if stack == 0x0012_8000 { #expect(blocks.runs > 5) }
}
#endif

#if arch(arm64)
/// LINK and UNLK (A6, and A7 itself) against the interpreter, with the stack in RAM, on a
/// device and where it bus-errors.
@Test(arguments: [UInt32(0x0012_8000), 0x00DE_0400, 0x005A_0400])
func linkAndUnlinkMatchTheInterpreter(stack: UInt32) throws {
    let blocks = try #require(MC68040BlockCache())
    // LINK A6,#-8; MOVEQ #1,D0; UNLK A6; LINK A7,#-4; MOVEQ #2,D1; UNLK A7; MOVEQ #3,D2; RTE
    let words: [UInt16] = [0x4E56, 0xFFF8, 0x7001, 0x4E5E, 0x4E57, 0xFFFC, 0x7202, 0x4E5F, 0x7403, 0x4E73]
    var plainBus = MirrorBus()
    for (index, word) in words.enumerated() {
        plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var plain = MC68040()
    plain.stopsOnIllegalInstruction = false
    plain.stopsOnAddressError = false
    plain.statusRegister = 0x2700
    plain.programCounter = 0x1000
    plain[address: 6] = 0x1234_5678
    plain.interruptStackPointer = stack
    var compiled = plain, compiledBus = plainBus
    for batch in [7, 1, 3] { // the first is the whole block
        var done = 0, doneCompiled = 0
        var thrown: String?, thrownCompiled: String?
        do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
        do {
            try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        } catch { thrownCompiled = "\(error)" }
        #expect(thrown == thrownCompiled && done == doneCompiled)
        #expect(compiled == plain && compiledBus.written == plainBus.written && compiledBus.log == plainBus.log)
        plainBus.needsAttention = false
        compiledBus.needsAttention = false
    }
    if stack == 0x0012_8000 { #expect(blocks.instructions >= 7) }
}
#endif

#if arch(arm64)
/// MOVEM save and restore against the interpreter: in RAM, on a device, and with a bus error
/// part-way through the list (the stores before it stay done, no register changes; the
/// loads before it change no register).
@Test(arguments: [[UInt32(0x0012_8000), 0x0012_8000], [0x00DE_0400, 0x00DE_0400], [0x005B_0008, 0x0012_8000],
                  [0x0012_8000, 0x0059_FFF8]])
func movemMatchesTheInterpreter(addresses: [UInt32]) throws {
    let stack = addresses[0], loads = addresses[1]
    let blocks = try #require(MC68040BlockCache())
    // MOVEM.L D0-D7/A0-A6,-(A7); MOVEQ #0,D0; MOVEQ #0,D5; MOVEM.L (A6)+,D0-D7/A0-A5;
    // MOVEM.W D1/A2,8(A7); MOVEM.W 8(A7),D3/A4; RTE
    let words: [UInt16] = [0x48E7, 0xFFFE, 0x7000, 0x7A00, 0x4CDE, 0x3FFF, 0x48AF, 0x0402, 0x0008,
                           0x4CAF, 0x1008, 0x0008, 0x4E73]
    var plainBus = MirrorBus()
    for (index, word) in words.enumerated() {
        plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var plain = MC68040()
    plain.stopsOnIllegalInstruction = false
    plain.stopsOnAddressError = false
    plain.statusRegister = 0x2700
    plain.programCounter = 0x1000
    for index in 0..<8 { plain[data: index] = 0x1111_1111 &* UInt32(index + 1) }
    for index in 0..<6 { plain[address: index] = 0x0012_0000 | UInt32(index) << 8 }
    plain[address: 6] = loads
    for offset in 0..<64 { _ = try? plainBus.writeByte(UInt8(truncatingIfNeeded: offset * 7 + 1), at: loads &+ UInt32(offset)) }
    plain.interruptStackPointer = stack
    var compiled = plain, compiledBus = plainBus
    for batch in [6, 1, 2, 10] { // the first covers the whole block
        var done = 0, doneCompiled = 0
        var thrown: String?, thrownCompiled: String?
        do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
        do {
            try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        } catch { thrownCompiled = "\(error)" }
        #expect(thrown == thrownCompiled && done == doneCompiled)
        #expect(compiled == plain && compiledBus.written == plainBus.written && compiledBus.log == plainBus.log)
        plainBus.needsAttention = false
        compiledBus.needsAttention = false
    }
    if stack == 0x0012_8000 && loads == stack { #expect(blocks.instructions >= 6) }
}
#endif

#if arch(arm64)
/// A block that reaches an instruction it does not compile runs it through the interpreter
/// (MC68040BlockCache's helper 2) and ends: exceptions, a change of SR's mode, STOP and the
/// rest come out as without blocks.
@Test(arguments: [
    [UInt16(0x7005), 0x80C1, 0x7203],          // MOVEQ; DIVU.W D1,D0 by zero; MOVEQ
    [0x7005, 0x46D0, 0x7203],                  // MOVEQ; MOVE (A0),SR (A0 at $0000: $0000, user mode); MOVEQ
    [0x7005, 0x4E7B, 0x0801, 0x7203],          // MOVEQ; MOVEC D0,VBR; MOVEQ
    [0x7005, 0x4E43, 0x7203],                  // MOVEQ; TRAP #3; MOVEQ
    [0x7005, 0x4E72, 0x2700, 0x7203],          // MOVEQ; STOP #$2700; MOVEQ
    [0x7005, 0xEDC0, 0x0108, 0x7203],          // MOVEQ; BFFFO D0{4:8},D0; MOVEQ
    [0x7005, 0x4AFC, 0x7203],                  // MOVEQ; ILLEGAL; MOVEQ
])
func blocksHandUncompiledInstructionsToTheInterpreter(words: [UInt16]) throws {
    let blocks = try #require(MC68040BlockCache())
    var plainBus = MirrorBus()
    plainBus.versioned = true // as NeXTBus: blocks then gather the page ahead
    for (index, word) in (words + [0x4E71, 0x60FE]).enumerated() {
        plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    plainBus.ram[0x10] = 0; plainBus.ram[0x11] = 0; plainBus.ram[0x12] = 0x20; plainBus.ram[0x13] = 0 // vector 4
    var plain = MC68040()
    plain.stopsOnIllegalInstruction = false
    plain.statusRegister = 0x2700
    plain.programCounter = 0x1000
    plain.interruptStackPointer = 0x0012_8000
    plain.userStackPointer = 0x0012_4000
    plain.vectorBaseRegister = 0x0012_0000
    var compiled = plain, compiledBus = plainBus
    for batch in [8, 3] {
        var done = 0, doneCompiled = 0
        var thrown: String?, thrownCompiled: String?
        do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
        do {
            try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        } catch { thrownCompiled = "\(error)" }
        #expect(thrown == thrownCompiled && done == doneCompiled)
        #expect(compiled == plain && compiledBus.written == plainBus.written)
    }
    #expect(blocks.interpreted >= 1)
}
#endif

#if arch(arm64)
/// MOVE to and from SR, ORI/ANDI/EORI to SR and MOVEC reads in blocks, against the
/// interpreter, in supervisor mode on the ISP and on the MSP and in user mode (privilege
/// violation): mask changes, a switch of stack pointer (left to the interpreter), and the
/// stack pointers MOVEC reads while the active one is held by the block.
@Test(arguments: [UInt16(0x2700), 0x3700, 0x0700, 0x2004])
func statusAndControlInBlocksMatchTheInterpreter(start: UInt16) throws {
    let programs: [[UInt16]] = [
        [0x7005, 0x40C1, 0x46FC, 0x2500, 0x7203],                 // MOVE SR,D1; MOVE #$2500,SR
        [0x7005, 0x007C, 0x0700, 0x7203],                         // ORI #$0700,SR
        [0x7005, 0x027C, 0xF8FF, 0x7203],                         // ANDI #$F8FF,SR
        [0x7005, 0x0A7C, 0x0005, 0x7203],                         // EORI #5,SR
        [0x7005, 0x343C, 0x3700, 0x46C2, 0x7203],                 // MOVE #$3700,D2; MOVE D2,SR (to the MSP)
        [0x7005, 0x4E7A, 0x8804, 0x4E7A, 0x9803, 0x4E7A, 0x2800, 0x4E7A, 0x3801, 0x7203], // MOVEC ISP,A0; MSP,A1; USP,D2; VBR,D3
        [0x7005, 0x4E7A, 0x0002, 0x4E7A, 0x1003, 0x7203],         // MOVEC CACR,D0; TC,D1
    ]
    for words in programs {
        let blocks = try #require(MC68040BlockCache())
        var plainBus = MirrorBus()
        plainBus.versioned = true
        for (index, word) in (words + [0x4E71, 0x60FE]).enumerated() {
            plainBus.ram[0x1000 + index * 2] = UInt8(word >> 8)
            plainBus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
        }
        var plain = MC68040()
        plain.stopsOnIllegalInstruction = false
        plain.statusRegister = start
        plain.programCounter = 0x1000
        plain.interruptStackPointer = 0x0012_8000
        plain.masterStackPointer = 0x0012_6000
        plain.userStackPointer = 0x0012_4000
        plain.vectorBaseRegister = 0x0012_0000
        plain.cacheControlRegister = 0x8000_8000
        var compiled = plain, compiledBus = plainBus
        for batch in [12, 3] {
            var done = 0, doneCompiled = 0
            var thrown: String?, thrownCompiled: String?
            do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
            do {
                try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
            } catch { thrownCompiled = "\(error)" }
            #expect(thrown == thrownCompiled && done == doneCompiled, "\(words.map { String($0, radix: 16) })")
            #expect(compiled == plain && compiledBus.written == plainBus.written, "\(words.map { String($0, radix: 16) })")
        }
        if start & 0x2000 != 0 { #expect(blocks.instructions > blocks.interpreted, "\(words.map { String($0, radix: 16) })") }
    }
}
#endif

#if arch(arm64)
/// Main memory at $00000000–$0013FFFF that compiled code may use directly (the program at
/// $1000, data at $120000), the hole and the device as in `MirrorBus`, and anything else
/// bytes of their own. Only the bus offered to compiled code answers `directMemory()`.
private struct DirectBus: M68KBus {
    static let size = 0x14_0000
    var memory = [UInt8](repeating: 0, count: DirectBus.size)
    var pageCounters = [UInt32](repeating: 0, count: DirectBus.size >> 12)
    var other: [UInt32: UInt8] = [:]
    var offersDirect = false
    var directStores = 0
    /// Above the page counters: a value of this bus's own, as versions never repeat for one cache.
    var epoch: UInt64 = 0
    var needsAttention = false
    var progress = 0
    var log: [String] = []

    private mutating func device(_ address: UInt32, write: Bool) throws -> Bool {
        switch (address >> 16) & 0xFF {
        case 0x5A where address >> 24 != 0 || address >= UInt32(Self.size): throw BusError(faultAddress: address, faultIsWrite: write)
        case 0xDE: needsAttention = true; return true
        default: return false
        }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 {
        if address < UInt32(Self.size) { return memory[Int(address)] }
        if try device(address, write: false) { log.append("\(progress) r \(address)"); return 0xA5 }
        return other[address] ?? 0x3C
    }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        if address < UInt32(Self.size) {
            memory[Int(address)] = value
            pageCounters[Int(address) >> 12] &+= 1
            return
        }
        if try device(address, write: true) { log.append("\(progress) w \(address) \(value)"); return }
        other[address] = value
    }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }
    mutating func longRead(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }
    mutating func runProgress(_ executed: Int) { progress = executed }
    mutating func codeVersion(at address: UInt32) -> UInt64? {
        address < UInt32(Self.size) ? epoch << 32 | UInt64(pageCounters[Int(address) >> 12]) : nil
    }
    mutating func directMemory() -> M68KDirectMemory? {
        guard offersDirect else { return nil }
        let base = memory.withUnsafeMutableBytes { $0.baseAddress! }
        let counters = pageCounters.withUnsafeMutableBufferPointer { $0.baseAddress! }
        return M68KDirectMemory(base: base, physicalStart: 0, bytes: UInt32(Self.size), pageCounters: counters)
    }
    mutating func noteDirectStores(_ count: Int) { directStores += count }
}

/// Compiled blocks reading and writing main memory directly (and chaining) against the
/// interpreter: the same registers, memory, device log and batch counts. Address registers
/// point into the data window, the program (so blocks store into their own code), the hole,
/// the device and other memory; the MMU is off, so logical is physical.
@Test func directMemoryAccessMatchesTheInterpreter() throws {
    let blocks = try #require(MC68040BlockCache())
    blocks.chaining = true
    blocks.directMemoryAccess = true
    var random = Random(state: 0x6806_0D1E)
    var stops = 0
    for trial in 0..<300 {
        let words = program(&random)
        var plainBus = DirectBus()
        for index in plainBus.memory.indices { plainBus.memory[index] = UInt8(truncatingIfNeeded: random.next()) }
        for (index, word) in words.enumerated() {
            plainBus.memory[0x1000 + index * 2] = UInt8(word >> 8)
            plainBus.memory[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
        }
        plainBus.epoch = random.next() & 0xFFFF_FFFF
        var plain = MC68040()
        plain.stopsOnIllegalInstruction = false
        plain.stopsOnAddressError = false
        func directAddress() -> UInt32 {
            let low = UInt32(random.below(0x1_0000))
            switch random.below(14) {
            case 0: return 0x005A_0000 | low
            case 1: return 0x00DE_0000 | low
            case 2: return 0x0000_1000 + UInt32(random.below(0x600))
            case 3: return 0x0300_0000 | low
            default: return 0x0012_0000 | low
            }
        }
        for index in 0..<8 { plain[data: index] = UInt32(truncatingIfNeeded: random.next()) }
        for index in 0..<7 { plain[address: index] = directAddress() }
        plain.interruptStackPointer = directAddress()
        plain.userStackPointer = directAddress()
        plain.statusRegister = [0x2700, 0x0700][random.below(2)] | UInt16(random.below(32))
        plain.programCounter = 0x1000
        var compiled = plain, compiledBus = plainBus
        compiledBus.offersDirect = true
        var total = 0
        while total < 500 {
            let batch = 1 + random.below(40)
            var done = 0, doneCompiled = 0
            var thrown: String?, errorCompiled: String?
            do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
            do {
                try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled,
                                 routines: NoHostRoutines(), blocks: blocks)
            } catch { errorCompiled = "\(error)" }
            #expect(thrown == errorCompiled && done == doneCompiled, "trial \(trial) after \(total)")
            if plainBus.needsAttention { stops += 1 }
            #expect(plainBus.needsAttention == compiledBus.needsAttention)
            plainBus.needsAttention = false
            compiledBus.needsAttention = false
            guard thrown == nil, errorCompiled == nil, done == doneCompiled, compiled == plain else { break }
            total += done
        }
        #expect(compiled == plain, "trial \(trial)")
        #expect(compiledBus.memory == plainBus.memory, "trial \(trial)")
        #expect(compiledBus.other == plainBus.other, "trial \(trial)")
        #expect(compiledBus.log == plainBus.log, "trial \(trial)")
    }
    #expect(stops > 50)
    #expect(blocks.directStores > 1_000, "direct stores: \(blocks.directStores)")
}
#endif

#if arch(arm64)
/// DIVU.L/DIVS.L (32- and 64-bit dividends, from a register, memory through (A0)+ and an
/// immediate), ADDX/SUBX Dy,Dx, NEG/NOT/TAS of memory in blocks against the interpreter, with
/// edge values: zero divisors (the trap, A0 not advanced twice), quotients out of range,
/// $80000000 / -1, results of zero with Z set and clear, X set and clear.
@Test func divideAndExtendedArithmeticInBlocksMatchTheInterpreter() throws {
    let blocks = try #require(MC68040BlockCache())
    let values: [UInt32] = [0, 1, 2, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF, 0x10, 0xFFFF_0000, 3, 0x1_0000]
    let instructions: [[UInt16]] = [
        [0x4C41, 0x0000], [0x4C41, 0x0800], [0x4C41, 0x0402], [0x4C41, 0x0C02], [0x4C41, 0x2402], [0x4C41, 0x0C00],
        [0x4C58, 0x0000], [0x4C58, 0x0C02], [0x4C7C, 0x0800, 0x0000, 0x0000], [0x4C7C, 0x0800, 0xFFFF, 0xFFFF],
        [0xD181], [0xD141], [0xD101], [0x9181], [0x9141], [0x9101], [0x4690], [0x4458], [0x44A0], [0x4AD0],
    ]
    var random = Random(state: 0x6804_D1F0)
    var trapped = 0
    for trial in 0..<4_000 {
        let instruction = instructions[random.below(instructions.count)]
        var bus = MirrorBus()
        bus.versioned = true
        bus.epoch = UInt64(trial + 1) // the code changes from trial to trial
        for (index, word) in ([0x7001] + instruction + [0x7203, 0x60FE]).enumerated() {
            bus.ram[0x1000 + index * 2] = UInt8(word >> 8)
            bus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
        }
        bus.ram[0x14] = 0; bus.ram[0x15] = 0; bus.ram[0x16] = 0x20; bus.ram[0x17] = 0 // vector 5
        for index in 0x4000..<0x4010 { bus.ram[index] = UInt8(truncatingIfNeeded: values[random.below(values.count)] >> (index % 4 * 8)) }
        var cpu = MC68040()
        cpu.stopsOnIllegalInstruction = false
        for index in 1..<8 { cpu[data: index] = values[random.below(values.count)] }
        cpu[address: 0] = 0x0012_4004
        cpu.interruptStackPointer = 0x0012_8000
        cpu.vectorBaseRegister = 0x0012_0000
        cpu.statusRegister = 0x2700 | UInt16(random.below(32))
        cpu.programCounter = 0x1000
        for index in 0..<16 { bus.written[0x0012_4000 + UInt32(index)] = bus.ram[0x4000 + index] }
        var plain = cpu, plainBus = bus
        var compiled = cpu, compiledBus = bus
        var done = 0, doneCompiled = 0
        var thrown: String?, thrownCompiled: String?
        do { try plain.run(memory: &plainBus, instructions: 3, executed: &done) } catch { thrown = "\(error)" }
        do {
            try compiled.run(memory: &compiledBus, instructions: 3, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
        } catch { thrownCompiled = "\(error)" }
        #expect(thrown == thrownCompiled && done == doneCompiled, "trial \(trial) \(instruction)")
        #expect(compiled == plain, "trial \(trial) \(instruction)")
        #expect(compiledBus.written == plainBus.written, "trial \(trial) \(instruction)")
        if plain.programCounter == 0x0020_0000 || plain.vectorBaseRegister != 0 && plain[address: 7] != 0x0012_8000 { trapped += 1 }
    }
    #expect(trapped > 50)
    #expect(blocks.interpreted == 0)
}
#endif

#if arch(arm64)
/// Compiled blocks with translation on (direct memory, chaining, MOVES) against the interpreter.
/// User and supervisor tables in physical memory out of the code's reach: the code and vector
/// pages one to one; sixteen data pages at $120000 each read-write, write-protected,
/// supervisor-only or invalid, mapped onto any of 32 physical pages (aliases included); the
/// hole and the device one to one. Random programs also drop to user mode, trap back, flush the
/// ATC (PFLUSHA) and move data in other spaces (MOVES, SFC/DFC random); every vector points
/// back into the program. Two processors built apart, since a copy shares its translation cache.
@Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
func translatedBlocksMatchTheInterpreter(chaining: Bool, direct: Bool) throws {
    let blocks = try #require(MC68040BlockCache())
    blocks.chaining = chaining
    blocks.directMemoryAccess = direct
    var random = Random(state: 0x6804_A7C0)
    var faults = 0, users = 0
    for trial in 0..<300 {
        var words = program(&random)
        for _ in 0..<24 {
            let at = random.below(words.count - 4)
            switch random.below(5) {
            case 0: words[at] = 0xF518                               // PFLUSHA
            case 1: words[at] = 0x4E40 | UInt16(random.below(4))     // TRAP #n
            case 2: words[at] = 0x027C; words[at + 1] = 0xDFFF       // ANDI #$DFFF,SR: to user mode
            default:                                                  // MOVES
                let mode = [2, 3, 4, 5][random.below(4)]
                words[at] = UInt16(0x0E00 | random.below(3) << 6 | mode << 3 | random.below(7))
                words[at + 1] = UInt16(random.below(16) << 12 | random.below(2) << 11)
                if mode == 5 { words[at + 2] = UInt16(random.below(64) * 2) }
            }
        }
        var bus = DirectBus()
        for index in bus.memory.indices { bus.memory[index] = UInt8(truncatingIfNeeded: random.next()) }
        for (index, word) in words.enumerated() {
            bus.memory[0x1000 + index * 2] = UInt8(word >> 8)
            bus.memory[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
        }
        func long(_ value: UInt32, at address: Int) {
            for byte in 0..<4 { bus.memory[address + byte] = UInt8(truncatingIfNeeded: value >> UInt32(24 - byte * 8)) }
        }
        for vector in 0..<256 { long(0x1000 + UInt32(random.below(words.count - 8)) * 2, at: vector * 4) }
        // Roots at $8000 (user) and $8400 (supervisor), pointer tables 512 bytes on, page tables at $9000.
        // 4 KB or 8 KB pages (NeXTSTEP's), now and then TT0 over the low 16 MB for user, supervisor
        // or both accesses, write-protected or not.
        let large = random.below(2) == 0
        let shift = large ? 13 : 12, pages = large ? 32 : 64, firstData = large ? 0x10 : 0x20
        let transparent: UInt32 = random.below(3) == 0
            ? [0x8000, 0xA000, 0xC000][random.below(3)] | (random.below(3) == 0 ? 0x0004 : 0) : 0
        let data = (0..<16).map { _ in
            (kind: random.below(5), page: UInt32(0x12_0000 + (large ? random.below(16) * 0x2000 : random.below(32) * 0x1000)))
        }
        for (root, supervisor) in [(0x8000, false), (0x8400, true)] {
            for index in 0..<128 { long(0, at: root + index * 4); long(0, at: root + 0x200 + index * 4) }
            long(UInt32(root + 0x200) | 2, at: root)
            let tables = 0x9000 + (supervisor ? 0x400 : 0)
            for (slot, pointer) in [0, 4, 0x16, 0x37].enumerated() {
                let table = tables + slot * 0x100
                long(UInt32(table) | 2, at: root + 0x200 + pointer * 4)
                for page in 0..<pages {
                    let logical = UInt32(pointer) << 18 | UInt32(page) << UInt32(shift)
                    var descriptor: UInt32 = 0
                    switch pointer {
                    case 0: descriptor = logical < 0x8000 ? logical | 1 : 0
                    case 4 where (firstData..<firstData + pages / 4).contains(page):
                        // Now and then the user tables see a data page differently.
                        let entry = data[page - firstData]
                        let kind = !supervisor && random.below(6) == 0 ? random.below(5) : entry.kind
                        descriptor = [entry.page | 1, entry.page | 1, entry.page | 5, entry.page | 0x81, 0][kind]
                    case 4: descriptor = 0
                    default: descriptor = logical | 1
                    }
                    long(descriptor, at: table + page * 4)
                }
            }
        }
        bus.epoch = random.next() & 0xFFFF_FFFF
        func address() -> UInt32 {
            let low = UInt32(random.below(0x1_0000))
            switch random.below(16) {
            case 0: return 0x005A_0000 | low
            case 1: return 0x00DE_0000 | low
            case 2: return 0x0000_1000 + UInt32(random.below(0x600))
            case 3: return UInt32(random.below(256)) << 24 | 0x0012_0000 | low
            default: return 0x0012_0000 | low
            }
        }
        let data0 = (0..<8).map { _ in UInt32(truncatingIfNeeded: random.next()) }
        let address0 = (0..<9).map { _ in address() }
        let status = UInt16(0x2700 | random.below(32)), codes = (UInt32(random.below(8)), UInt32(random.below(8)))
        func processor() -> MC68040 {
            var cpu = MC68040()
            cpu.stopsOnIllegalInstruction = false
            cpu.stopsOnAddressError = false
            for index in 0..<8 { cpu[data: index] = data0[index] }
            for index in 0..<7 { cpu[address: index] = address0[index] }
            cpu.interruptStackPointer = address0[7]
            cpu.userStackPointer = address0[8]
            cpu.statusRegister = status
            cpu.sourceFunctionCode = codes.0
            cpu.destinationFunctionCode = codes.1
            cpu.userRootPointer = 0x8000
            cpu.supervisorRootPointer = 0x8400
            cpu.translationControlRegister = large ? 0xC000 : 0x8000
            cpu.dataTransparentTranslationRegister0 = transparent
            cpu.instructionTransparentTranslationRegister0 = transparent & ~0x0004
            cpu.programCounter = 0x1000
            return cpu
        }
        var plain = processor(), compiled = processor()
        var plainBus = bus, compiledBus = bus
        compiledBus.offersDirect = true
        var total = 0
        while total < 600 {
            let batch = 1 + random.below(40)
            var done = 0, doneCompiled = 0
            var thrown: String?, errorCompiled: String?
            do { try plain.run(memory: &plainBus, instructions: batch, executed: &done) } catch { thrown = "\(error)" }
            do {
                try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled,
                                 routines: NoHostRoutines(), blocks: blocks)
            } catch { errorCompiled = "\(error)" }
            #expect(thrown == errorCompiled && done == doneCompiled, "trial \(trial) after \(total)")
            #expect(plainBus.needsAttention == compiledBus.needsAttention, "trial \(trial) after \(total)")
            plainBus.needsAttention = false
            compiledBus.needsAttention = false
            if plain.statusRegister & 0x2000 == 0 { users += 1 }
            guard thrown == nil, errorCompiled == nil, done == doneCompiled, compiled == plain else {
                if compiled != plain {
                    let d = (0..<8).filter { compiled[data: $0] != plain[data: $0] }, a = (0..<8).filter { compiled[address: $0] != plain[address: $0] }
                    Issue.record("trial \(trial) after \(total): D\(d) A\(a) pc \(String(plain.programCounter, radix: 16))/\(String(compiled.programCounter, radix: 16)) sr \(String(plain.statusRegister, radix: 16))/\(String(compiled.statusRegister, radix: 16))")
                }
                break
            }
            total += done
        }
        faults += plainBus.memory[0x9000..<0x9800] == bus.memory[0x9000..<0x9800] ? 0 : 1
        #expect(compiledBus.memory == plainBus.memory, "trial \(trial): \(compiledBus.memory.indices.filter { compiledBus.memory[$0] != plainBus.memory[$0] }.prefix(6).map { String($0, radix: 16) })")
        #expect(compiledBus.other == plainBus.other, "trial \(trial)")
        #expect(compiledBus.log == plainBus.log, "trial \(trial)")
    }
    #expect(faults > 50 && users > 10, "tables touched \(faults), user batches \(users)")
    if direct { #expect(blocks.directStores > 100, "direct stores: \(blocks.directStores)") }
}
#endif
