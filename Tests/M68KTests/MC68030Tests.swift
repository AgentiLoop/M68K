import Testing
import M68K

private func put16(_ bus: inout TestBus, _ words: [UInt16], at address: Int) {
    for (offset, word) in words.enumerated() {
        bus.ram[address + offset * 2] = UInt8(word >> 8)
        bus.ram[address + offset * 2 + 1] = UInt8(truncatingIfNeeded: word)
    }
}
private func put32(_ bus: inout TestBus, _ value: UInt32, _ address: Int) {
    put16(&bus, [UInt16(value >> 16), UInt16(truncatingIfNeeded: value)], at: address)
}
private func get16(_ bus: TestBus, _ address: Int) -> UInt16 {
    UInt16(bus.ram[address]) << 8 | UInt16(bus.ram[address + 1])
}
private func get32(_ bus: TestBus, _ address: Int) -> UInt32 {
    UInt32(get16(bus, address)) << 16 | UInt32(get16(bus, address + 2))
}

/// Tables for TC = $80C0AA00: 4 KB pages under two levels of 10 bits. Level A is at $10000,
/// its first level B table at $11000. Logical page $1000 is physical $5000, where the test
/// programs run; pages 0 (vectors) and 7 (stack) map to themselves.
private func tables() -> TestBus {
    var bus = TestBus()
    put32(&bus, 0x0001_1002, 0x10000)   // A[0]: table of short descriptors
    put32(&bus, 0x0010_0001, 0x10004)   // A[1]: early termination, $00400000… is $00100000…
    put32(&bus, 0x0001_2003, 0x10008)   // A[2]: table of long descriptors
    put32(&bus, 0x0000_0001, 0x11000)   // page 0
    put32(&bus, 0x0000_5001, 0x11004)   // page 1 is $5000
    put32(&bus, 0x0000_6005, 0x11008)   // page 2 is $6000, write-protected
    put32(&bus, 0x0001_1006, 0x1100C)   // page 3: indirect, to page 1's descriptor
    put32(&bus, 0x0000_9001, 0x11014)   // page 5 is $9000
    put32(&bus, 0x0000_7001, 0x1101C)   // page 7
    put32(&bus, 0x0000_0101, 0x12000)   // $00800000: supervisor only…
    put32(&bus, 0x0000_A000, 0x12004)   // …at $A000
    return bus
}

private func translating() -> MC68030 {
    var cpu = MC68030()
    cpu.cpuRootPointer = 0x7FFF_0002_0001_0000
    cpu.translationControlRegister = 0x80C0_AA00
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    return cpu
}

/// Puts an instruction where the program counter (in logical page $1000) points and runs it.
private func execute(_ words: [UInt16], _ cpu: inout MC68030, _ bus: inout TestBus) throws {
    put16(&bus, words, at: Int(cpu.programCounter) + 0x4000)
    try cpu.step(memory: &bus)
}

@Test func mc68030TranslatesThroughItsTables() throws {
    var bus = tables()
    var cpu = translating()
    put32(&bus, 0xCAFE_BABE, 0x5100)
    cpu[address: 0] = 0x3100
    try execute([0x2010], &cpu, &bus)                       // MOVE.L (A0),D0 through the indirect page
    #expect(cpu[data: 0] == 0xCAFE_BABE && cpu.programCounter == 0x1002)
    #expect(get32(bus, 0x10000) & 8 != 0 && get32(bus, 0x11004) & 0x18 == 0x08) // used, not modified
    cpu[address: 0] = 0x1200
    try execute([0x2080], &cpu, &bus)                       // MOVE.L D0,(A0) sets M
    #expect(get32(bus, 0x5200) == 0xCAFE_BABE && get32(bus, 0x11004) & 0x10 != 0)
    put32(&bus, 0x1234_5678, 0x10_1234)
    cpu[address: 0] = 0x0040_1234
    try execute([0x2210], &cpu, &bus)                       // MOVE.L (A0),D1 through the early termination
    #expect(cpu[data: 1] == 0x1234_5678 && get32(bus, 0x10004) & 8 != 0)
    put32(&bus, 0x8765_4321, 0xA010)
    cpu[address: 0] = 0x0080_0010
    try execute([0x2410], &cpu, &bus)                       // MOVE.L (A0),D2 through a long descriptor
    #expect(cpu[data: 2] == 0x8765_4321)
    // A write to the protected page is a bus error with the MC68030's long frame; nothing is written.
    put32(&bus, 0x0800, 2 * 4)
    cpu[address: 0] = 0x2000
    try execute([0x2080], &cpu, &bus)
    let frame = 0x8000 - 92
    #expect(cpu.programCounter == 0x0800 && cpu[address: 7] == UInt32(frame))
    #expect(get16(bus, frame + 6) == 0xB008 && get32(bus, frame + 2) == 0x1008)
    #expect(get16(bus, frame + 10) == 0x0115 && get32(bus, frame + 16) == 0x2000 && get32(bus, 0x6000) == 0)
    // An invalid page (4) faults on a read.
    cpu.programCounter = 0x1008
    cpu[address: 7] = 0x8000
    cpu[address: 0] = 0x4000
    try execute([0x2010], &cpu, &bus)
    #expect(cpu.programCounter == 0x0800 && get16(bus, frame + 10) == 0x0155 && get32(bus, frame + 16) == 0x4000)
    // External reset disables translation.
    try cpu.reset(memory: &bus)
    #expect(cpu.translationControlRegister == 0x00C0_AA00)
}

@Test func mc68030MovesItsTranslationRegisters() throws {
    var bus = TestBus()
    put32(&bus, 0x7FFF_0001, 0x3000)    // a root pointer of the page type: logical = physical
    put32(&bus, 0x80C0_AA00, 0x3010)
    put32(&bus, 0x0100_8107, 0x3030)
    put16(&bus, [0xF010, 0x4C00,        // PMOVE (A0),CRP
                 0xF011, 0x4000,        // PMOVE (A1),TC
                 0xF012, 0x4200,        // PMOVE TC,(A2)
                 0xF02A, 0x4E00, 0x0008, // PMOVE CRP,(8,A2)
                 0xF013, 0x0800,        // PMOVE (A3),TT0
                 0xF02A, 0x0A00, 0x0018, // PMOVE TT0,(24,A2)
                 0xF011, 0x6000,        // PMOVE (A1),MMUSR
                 0xF02A, 0x6200, 0x001C], at: 0x1000) // PMOVE MMUSR,(28,A2)
    var cpu = MC68030()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu[address: 0] = 0x3000; cpu[address: 1] = 0x3010; cpu[address: 2] = 0x3020; cpu[address: 3] = 0x3030
    for _ in 0..<8 { try cpu.step(memory: &bus) }
    #expect(cpu.programCounter == 0x1026)
    #expect(cpu.cpuRootPointer == 0x7FFF_0001_0000_0000 && cpu.translationControlRegister == 0x80C0_AA00)
    #expect(get32(bus, 0x3020) == 0x80C0_AA00 && get32(bus, 0x3028) == 0x7FFF_0001 && get32(bus, 0x302C) == 0)
    #expect(cpu.transparentTranslationRegister0 == 0x0100_8107 && get32(bus, 0x3038) == 0x0100_8107)
    #expect(cpu.mmuStatusRegister == 0x8040 && get16(bus, 0x303C) == 0x8040) // $80C0, implemented bits only
    // TC with fields that add up to 31 bits: stored with E clear, MMU configuration exception.
    put32(&bus, 0x80C0_A900, 0x3010)
    put32(&bus, 0x2000, 56 * 4)
    put16(&bus, [0xF011, 0x4000], at: 0x1026)
    try cpu.step(memory: &bus)
    #expect(cpu.translationControlRegister == 0x00C0_A900 && cpu.programCounter == 0x2000)
    #expect(get32(bus, 0x7FF6) == 0x102A && get16(bus, 0x7FFA) == 0x20E0 && get32(bus, 0x7FFC) == 0x1026)
    // A root pointer with DT 0 as well.
    put32(&bus, 0x7FFF_0000, 0x3000)
    put16(&bus, [0xF010, 0x4800], at: 0x2000)               // PMOVE (A0),SRP
    try cpu.step(memory: &bus)
    #expect(cpu.supervisorRootPointer == 0x7FFF_0000_0000_0000 && cpu.programCounter == 0x2000)
    // PMOVE D0,TC is not an MC68030 instruction: line F.
    put32(&bus, 0x2100, 11 * 4)
    put16(&bus, [0xF000, 0x4000], at: 0x2000)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2100)
    // Privileged.
    put32(&bus, 0x2200, 8 * 4)
    put16(&bus, [0xF012, 0x4200], at: 0x2100)
    cpu.statusRegister = 0
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2200 && cpu.statusRegister & 0x2000 != 0)
}

@Test func mc68030TestsLoadsAndFlushes() throws {
    var bus = tables()
    var cpu = translating()
    cpu[address: 0] = 0x1234
    try execute([0xF010, 0x9F35], &cpu, &bus)               // PTESTR #5,(A0),#7,A1
    #expect(cpu.mmuStatusRegister == 0x0002 && cpu[address: 1] == 0x11004 && cpu.programCounter == 0x1004)
    try execute([0xF010, 0x8615], &cpu, &bus)               // PTESTR #5,(A0),#1 stops at the first table
    #expect(cpu.mmuStatusRegister == 0x0001)
    cpu[address: 0] = 0x2000
    try execute([0xF010, 0x9E15], &cpu, &bus)               // write-protected
    #expect(cpu.mmuStatusRegister == 0x0802)
    cpu[address: 0] = 0x4000
    try execute([0xF010, 0x9E15], &cpu, &bus)               // invalid
    #expect(cpu.mmuStatusRegister == 0x0402)
    cpu[address: 0] = 0x0080_0000
    try execute([0xF010, 0x9E11], &cpu, &bus)               // PTESTR #1: a user access to a supervisor page
    #expect(cpu.mmuStatusRegister == 0x2002)
    cpu[address: 0] = 0x3000
    try execute([0xF010, 0x9E15], &cpu, &bus)               // the indirect descriptor counts as a level
    #expect(cpu.mmuStatusRegister == 0x0003)
    // PTEST leaves the history bits alone; PLOADW sets U and M.
    cpu[address: 0] = 0x5000
    try execute([0xF010, 0x9E15], &cpu, &bus)
    #expect(get32(bus, 0x11014) == 0x0000_9001)
    try execute([0xF010, 0x2015], &cpu, &bus)               // PLOADW #5,(A0)
    #expect(get32(bus, 0x11014) == 0x0000_9019)
    try execute([0xF010, 0x9E15], &cpu, &bus)
    #expect(cpu.mmuStatusRegister == 0x0202)                // modified
    // A translation in use stays until it is flushed.
    put32(&bus, 0x1111_1111, 0x9000)
    put32(&bus, 0x2222_2222, 0xB000)
    try execute([0x2010], &cpu, &bus)                       // MOVE.L (A0),D0
    put32(&bus, 0x0000_B001, 0x11014)
    try execute([0x2010], &cpu, &bus)
    #expect(cpu[data: 0] == 0x1111_1111)
    try execute([0xF000, 0x2400], &cpu, &bus)               // PFLUSHA
    try execute([0x2010], &cpu, &bus)
    #expect(cpu[data: 0] == 0x2222_2222)
    put32(&bus, 0x0000_9001, 0x11014)
    try execute([0xF010, 0x3810], &cpu, &bus)               // PFLUSH #0,#0,(A0)
    try execute([0x2010], &cpu, &bus)
    #expect(cpu[data: 0] == 0x1111_1111)
    // A root pointer limit below the index: L and I.
    cpu.cpuRootPointer = 0x0001_0002_0001_0000
    cpu[address: 0] = 0x0080_0000
    try execute([0xF010, 0x9E15], &cpu, &bus)
    #expect(cpu.mmuStatusRegister == 0x4400)
}

@Test func mc68030TransparentTranslation() throws {
    var bus = tables()
    var cpu = translating()
    put32(&bus, 0x0800, 2 * 4)
    put32(&bus, 0xCAFE_BABE, 0x2000)
    // $01xxxxxx has no table entry; the test bus decodes 24 bits, so with TT0 it is RAM.
    cpu.transparentTranslationRegister0 = 0x0100_8107
    cpu[address: 0] = 0x0100_2000
    try execute([0x2010], &cpu, &bus)                       // MOVE.L (A0),D0
    #expect(cpu[data: 0] == 0xCAFE_BABE)
    try execute([0x2140, 0x0004], &cpu, &bus)               // MOVE.L D0,(4,A0)
    #expect(get32(bus, 0x2004) == 0xCAFE_BABE)
    try execute([0xF010, 0x8215], &cpu, &bus)               // PTESTR #5,(A0),#0
    #expect(cpu.mmuStatusRegister == 0x0040)
    // For reads only (R/W set, RWM clear): a write goes to the tables and faults.
    cpu.transparentTranslationRegister0 = 0x0100_8207
    try execute([0x2210], &cpu, &bus)                       // MOVE.L (A0),D1
    #expect(cpu[data: 1] == 0xCAFE_BABE)
    try execute([0x2080], &cpu, &bus)                       // MOVE.L D0,(A0)
    #expect(cpu.programCounter == 0x0800 && get32(bus, 0x8000 - 92 + 16) == 0x0100_2000)
    // A function code field for user data only does not match the supervisor.
    cpu.programCounter = 0x1000
    cpu[address: 7] = 0x8000
    cpu.transparentTranslationRegister0 = 0x0100_8110
    try execute([0x2010], &cpu, &bus)
    #expect(cpu.programCounter == 0x0800)
}

@Test func mc68030MovesBetweenTheSupervisorsAndTheUsersTables() throws {
    var bus = tables()
    // The user's tables (CRP): logical page $1000 is physical $B000.
    put32(&bus, 0x0001_5002, 0x14000)
    put32(&bus, 0x0000_B001, 0x15004)
    put32(&bus, 0x1111_1111, 0xB100)
    put32(&bus, 0x2222_2222, 0x5100)
    var cpu = MC68030()
    cpu.supervisorRootPointer = 0x7FFF_0002_0001_0000
    cpu.cpuRootPointer = 0x7FFF_0002_0001_4000
    cpu.translationControlRegister = 0x82C0_AA00            // SRE
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu.sourceFunctionCode = 1
    cpu.destinationFunctionCode = 1
    cpu[address: 0] = 0x1100
    try execute([0x0E90, 0x0000], &cpu, &bus)               // MOVES.L (A0),D0 reads the user's page
    #expect(cpu[data: 0] == 0x1111_1111)
    try execute([0x2210], &cpu, &bus)                       // MOVE.L (A0),D1 reads the supervisor's
    #expect(cpu[data: 1] == 0x2222_2222)
    try execute([0x0EA8, 0x1800, 0x0004], &cpu, &bus)       // MOVES.L D1,(4,A0) writes the user's
    #expect(get32(bus, 0xB104) == 0x2222_2222 && get32(bus, 0x5104) == 0 && cpu.programCounter == 0x100C)
    cpu.sourceFunctionCode = 5
    try execute([0x0E90, 0x0000], &cpu, &bus)
    #expect(cpu[data: 0] == 0x2222_2222)
}

@Test func mc68030StacksAUserModeExceptionThroughTheSupervisorsTables() throws {
    var bus = tables()
    // The user's tables map only logical page $1000, to $B000, where TRAP #0 is.
    put32(&bus, 0x0001_5002, 0x14000)
    put32(&bus, 0x0000_B001, 0x15004)
    put16(&bus, [0x4E40], at: 0xB000)
    put32(&bus, 0x1800, 32 * 4)
    var cpu = MC68030()
    cpu.supervisorRootPointer = 0x7FFF_0002_0001_0000
    cpu.cpuRootPointer = 0x7FFF_0002_0001_4000
    cpu.translationControlRegister = 0x82C0_AA00            // SRE
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu.statusRegister = 0x0000
    try cpu.step(memory: &bus)
    // The frame is on the supervisor's page 7 and the vector from its page 0, neither of
    // which the user's tables map.
    #expect(cpu.programCounter == 0x1800 && cpu.statusRegister == 0x2000 && cpu.interruptStackPointer == 0x7FF8)
    #expect(get16(bus, 0x7FF8) == 0x0000 && get32(bus, 0x7FFA) == 0x1002 && get16(bus, 0x7FFE) == 0x0080)
}
