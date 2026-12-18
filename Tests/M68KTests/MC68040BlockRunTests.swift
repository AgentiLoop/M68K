import Testing
@testable import M68K

#if arch(arm64)
// `MC68040.run` with compiled blocks against `run` without: random programs of compiled
// instructions broken up by stores to memory and NOPs (which end a block), run in batches
// of random sizes so that blocks meet the end of a batch.

private struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
}

private let compiledOpcodes = (0...0xFFFF).map(UInt16.init).filter { MC68040BlockCache.compilable[Int($0)] }

private func program(_ random: inout Random) -> [UInt16] {
    var words: [UInt16] = []
    while words.count < 400 {
        switch random.below(10) {
        case 0: words += [0x21C0 | UInt16(random.below(8)), 0x7000 + UInt16(random.below(64) * 4)] // MOVE.L Dn,$7xxx.W
        case 1: words.append(0x4E71) // NOP
        default: words.append(compiledOpcodes[random.below(compiledOpcodes.count)])
        }
    }
    return words + [0x60FE] // BRA.S to itself
}

private func instructions(in words: [UInt16]) -> Int {
    var count = 0, index = 0
    while index < words.count - 1 { index += words[index] & 0xF1F8 == 0x21C0 ? 2 : 1; count += 1 }
    return count
}

private func start(_ words: [UInt16], _ random: inout Random) -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in words.enumerated() {
        bus.ram[0x1000 + index * 2] = UInt8(word >> 8)
        bus.ram[0x1000 + index * 2 + 1] = UInt8(word & 0xFF)
    }
    var cpu = MC68040()
    for index in 0..<8 { cpu[data: index] = UInt32(truncatingIfNeeded: random.next()) }
    for index in 0..<7 { cpu[address: index] = UInt32(truncatingIfNeeded: random.next()) }
    cpu.interruptStackPointer = UInt32(truncatingIfNeeded: random.next())
    cpu.statusRegister = 0x2700 | UInt16(random.below(32))
    cpu.programCounter = 0x1000
    return (cpu, bus)
}

@Test func runWithCompiledBlocksMatchesTheInterpreter() throws {
    let blocks = try #require(MC68040BlockCache())
    var random = Random(state: 0x6804_0003)
    for _ in 0..<200 {
        let words = program(&random)
        var (plain, plainBus) = start(words, &random)
        var compiled = plain, compiledBus = plainBus
        var left = instructions(in: words)
        while left > 0 {
            let batch = min(left, 1 + random.below(40))
            var done = 0, doneCompiled = 0
            try plain.run(memory: &plainBus, instructions: batch, executed: &done)
            try compiled.run(memory: &compiledBus, instructions: batch, executed: &doneCompiled,
                             routines: NoHostRoutines(), blocks: blocks)
            #expect(done == batch && doneCompiled == batch)
            left -= batch
        }
        #expect(compiled == plain)
        #expect(compiledBus.ram == plainBus.ram)
        #expect(plain.programCounter == 0x1000 + UInt32(words.count - 1) * 2)
    }
    #expect(blocks.runs > 1_000 && blocks.instructions >= 2 * blocks.runs)
}

@Test func aRewrittenBlockIsCompiledAgain() throws {
    let blocks = try #require(MC68040BlockCache())
    var bus = TestBus()
    // MOVEQ #1,D0; ADDQ.L #1,D0; ADDQ.L #1,D0; BRA.S *
    for (index, byte) in [0x70, 0x01, 0x52, 0x80, 0x52, 0x80, 0x60, 0xFE].enumerated() { bus.ram[0x1000 + index] = UInt8(byte) }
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
#endif
