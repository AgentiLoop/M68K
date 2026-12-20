import Testing
@testable import M68K

/// MC68040UM 3.2.5, Table 3-2: FC 0/3/4/7 bypass translation; 1/2 and 5/6
/// use user and supervisor data mappings. Code itself is deliberately nonidentity.
private func movesSpaceFixture() throws -> (MC68040, TestBus) {
    var bus = TestBus()
    try bus.writeLong(0x10202, at: 0x10000)
    try bus.writeLong(0x10402, at: 0x10200)
    try bus.writeLong(0x8001, at: 0x10400)
    try bus.writeLong(0x9001, at: 0x10404)
    try bus.writeLong(0x12202, at: 0x12000)
    try bus.writeLong(0x12402, at: 0x12200)
    try bus.writeLong(0xA001, at: 0x12404)
    try bus.writeLong(0x1234_5678, at: 0x1000)
    try bus.writeLong(0x5678_9ABC, at: 0x9000)
    try bus.writeLong(0x9ABC_DEF0, at: 0xA000)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.userRootPointer = 0x12000
    cpu.translationControlRegister = 0x8000
    cpu.statusRegister = 0x201F
    cpu.programCounter = 0x100
    cpu[address: 0] = 0x1000
    return (cpu, bus)
}

@Test(arguments: [UInt32(0), 3, 4, 7])
func mc68040MovesAlternateSpaceBypassesProtection(functionCode: UInt32) throws {
    var (cpu, bus) = try movesSpaceFixture()
    // An otherwise write-protected transparent region; MOVES must ignore it.
    cpu.dataTranslation0 = 0x0100_C004
    cpu[address: 0] = 0x0100_1000
    cpu.destinationFunctionCode = functionCode
    cpu[data: 0] = 0xCAFE_BABE
    try bus.writeWord(0x0E90, at: 0x8100)
    try bus.writeWord(0x0800, at: 0x8102)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x104)
    #expect(cpu.statusRegister == 0x201F)
    #expect(try bus.longRead(at: 0x1000) == 0xCAFE_BABE)
}

@Test func mc68040MovesRestoresTranslationAfterThrownBusError() throws {
    var (cpu, bus) = try movesSpaceFixture()
    cpu.sourceFunctionCode = 7
    cpu[address: 0] = 0x300000 // TestBus's unmapped physical range.
    cpu.programCounter = 0x102 // moveSpace starts at the extension word.
    try bus.writeWord(0, at: 0x8102)
    try withUnsafeMutablePointer(to: &bus) { pointer in
        var translated = MC68040TranslatingBus(base: pointer, cpu: cpu, supervisor: true)
        #expect(throws: TestBus.Fault.unmapped(0x300000)) {
            try cpu.moveSpace(0x0E90, instructionAddress: 0x100, memory: &translated)
        }
        let restored = try translated.longRead(at: 0x1000)
        #expect(restored == 0x5678_9ABC)
    }
}

@Test(arguments: Array(UInt32(0)...7), [false, true])
func mc68040MovesFunctionCodeMapping(functionCode: UInt32, running: Bool) throws {
    for size in [1, 2, 4] {
        for store in [false, true] {
            var (cpu, bus) = try movesSpaceFixture()
            let alternate = functionCode == 0 || functionCode == 3 || functionCode == 4 || functionCode == 7
            let target: UInt32 = alternate ? 0x1000 : functionCode & 4 == 0 ? 0xA000 : 0x9000
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let shift = UInt32((4 - size) * 8)
            let initial = try bus.longRead(at: target)
            let expected = initial >> shift
            let sizeField: UInt16 = size == 1 ? 0 : size == 2 ? 0x40 : 0x80
            // Warm the supervisor ATC, execute MOVES, then prove code and data translation resume.
            for (i, word) in [UInt16(0x2210), 0x0E10 | sizeField, store ? 0x0800 : 0,
                              0x2410].enumerated() {
                try bus.writeWord(word, at: 0x8100 + UInt32(i * 2))
            }
            cpu.sourceFunctionCode = functionCode
            cpu.destinationFunctionCode = functionCode
            cpu[data: 0] = 0xCAFE_BABE
            if running {
                var executed = 0
                try cpu.run(memory: &bus, instructions: 3, executed: &executed)
                #expect(executed == 3)
            } else {
                for _ in 0..<3 { try cpu.step(memory: &bus) }
            }
            #expect(cpu.programCounter == 0x108)
            #expect(cpu[data: 1] == 0x5678_9ABC)
            #expect(cpu[data: 0] == (store ? 0xCAFE_BABE : (0xCAFE_BABE & ~mask) | expected))
            for address: UInt32 in [0x1000, 0x9000, 0xA000] {
                let original: UInt32 = address == 0x1000 ? 0x1234_5678 : address == 0x9000 ? 0x5678_9ABC : 0x9ABC_DEF0
                let changed = (original & ~(mask << shift)) | ((0xCAFE_BABE & mask) << shift)
                let actual = try bus.longRead(at: address)
                #expect(actual == (store && address == target ? changed : original))
            }
            #expect(cpu[data: 2] == (try bus.longRead(at: 0x9000)))
            if alternate {
                // No user table walk or descriptor history update on an alternate access.
                #expect(try bus.longRead(at: 0x12000) == 0x12202)
                #expect(try bus.longRead(at: 0x12404) == 0xA001)
                #expect(try bus.longRead(at: 0x10404) == 0x9009)
            }
        }
    }
}

#if arch(arm64)
/// MOVES in a compiled block against the interpreter, with translation on: every function
/// code, size and direction, through (A0), (A0)+ and -(A0) (A0 itself the register moved),
/// (d16,A0) and (xxx).L, into and out of D0 and A0. -(A0) reaches page 0, which the user
/// tables leave invalid: an access error in the space the function code names.
@Test(arguments: Array(UInt32(0)...7))
func movesInCompiledBlocksMatchTheInterpreter(functionCode: UInt32) throws {
    let blocks = try #require(MC68040BlockCache())
    let modes: [[UInt16]] = [[0x10], [0x18], [0x20], [0x28, 0x0004], [0x39, 0x0000, 0x1008]]
    for size in [1, 2, 4] {
        for store in [false, true] {
            for general: UInt16 in [0x0000, 0x8000] {
                for mode in modes {
                    // Two fixtures: a copy of a processor shares its translation cache.
                    var (plain, plainBus) = try movesSpaceFixture()
                    var (compiled, compiledBus) = try movesSpaceFixture()
                    let sizeField: UInt16 = size == 1 ? 0 : size == 2 ? 0x40 : 0x80
                    let program = [UInt16(0x2210), 0x0E00 | sizeField | mode[0], general | (store ? 0x0800 : 0)]
                        + mode.dropFirst() + [0x2410, 0x7001]
                    for (i, word) in program.enumerated() {
                        try plainBus.writeWord(word, at: 0x8100 + UInt32(i * 2))
                        try compiledBus.writeWord(word, at: 0x8100 + UInt32(i * 2))
                    }
                    for cpu in [\MC68040.sourceFunctionCode, \MC68040.destinationFunctionCode] {
                        plain[keyPath: cpu] = functionCode
                        compiled[keyPath: cpu] = functionCode
                    }
                    plain[data: 0] = 0xCAFE_BABE
                    compiled[data: 0] = 0xCAFE_BABE
                    var done = 0, doneCompiled = 0
                    var thrown: String?, thrownCompiled: String?
                    do { try plain.run(memory: &plainBus, instructions: 4, executed: &done) } catch { thrown = "\(error)" }
                    do {
                        try compiled.run(memory: &compiledBus, instructions: 4, executed: &doneCompiled,
                                         routines: NoHostRoutines(), blocks: blocks)
                    } catch { thrownCompiled = "\(error)" }
                    let what = "fc \(functionCode) size \(size) store \(store) \(general) \(mode)"
                    #expect(thrown == thrownCompiled && done == doneCompiled, "\(what)")
                    #expect(compiled == plain, "\(what)")
                    #expect(compiledBus.ram == plainBus.ram, "\(what)")
                }
            }
        }
    }
    #expect(blocks.instructions > 0 && blocks.interpreted == 0)
}
#endif
