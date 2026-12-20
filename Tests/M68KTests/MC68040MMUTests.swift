import Testing
import M68K

private func put32(_ bus: inout TestBus, _ value: UInt32, _ address: Int) {
    for i in 0..<4 { bus.ram[address + i] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * i)) }
}
private func get32(_ bus: TestBus, _ address: Int) -> UInt32 {
    bus.ram[address..<address + 4].reduce(0) { $0 << 8 | UInt32($1) }
}

/// Root table at $10000, pointer table at $10200, page table at $10400 (4 KB pages).
/// Logical page $00001000 -> physical $00005000; logical $00002000 is write-protected.
private func mmuBus() -> TestBus {
    var bus = TestBus()
    put32(&bus, 0x0001_0202, 0x10000)          // root[0] -> pointer table, resident
    put32(&bus, 0x0001_0402, 0x10200)          // pointer[0] -> page table
    put32(&bus, 0x0000_5001, 0x10400 + 1 * 4)  // page 1 -> $5000
    put32(&bus, 0x0000_6005, 0x10400 + 2 * 4)  // page 2 -> $6000, W
    put32(&bus, 0x0001_0400 + 1 * 4 | 2, 0x10400 + 3 * 4) // page 3 indirect -> page 1's descriptor
    // MOVE.L (A0),D0 at logical $1000 (physical $5000).
    bus.ram[0x5000] = 0x20; bus.ram[0x5001] = 0x10
    return bus
}

@Test func mc68040PagedTranslationHistoryBitsAndProtection() throws {
    var bus = mmuBus()
    put32(&bus, 0xCAFE_BABE, 0x5100)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.translationControlRegister = 0x8000
    cpu.programCounter = 0x1000
    cpu[address: 0] = 0x3100 // indirect page 3 maps to $5000 too
    try cpu.step(memory: &bus)
    #expect(cpu[data: 0] == 0xCAFE_BABE && cpu.programCounter == 0x1002)
    #expect(get32(bus, 0x10000) & 8 != 0 && get32(bus, 0x10200) & 8 != 0)
    #expect(get32(bus, 0x10404) & 0x18 == 0x08) // used, not modified
    // A write through page 1 sets M.
    bus.ram[0x5002] = 0x20; bus.ram[0x5003] = 0x80 // MOVE.L D0,(A0)
    cpu[address: 0] = 0x1200
    try cpu.step(memory: &bus)
    #expect(get32(bus, 0x5200) == 0xCAFE_BABE && get32(bus, 0x10404) & 0x10 != 0)
    // Write-protected page takes an access error (vector 2, format $7) before writing.
    // Identity-map page 0 (vectors) and page 4 (supervisor stack).
    put32(&bus, 0x0000_0001, 0x10400)
    put32(&bus, 0x0000_4001, 0x10400 + 4 * 4)
    put32(&bus, 0x0000_8000, 0x08)
    bus.ram[0x5004] = 0x20; bus.ram[0x5005] = 0x80
    cpu[address: 0] = 0x2000
    cpu.interruptStackPointer = 0x5000
    cpu.programCounter = 0x1004
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x8000 && cpu[address: 7] == 0x5000 - 60)
    #expect(bus.ram[0x5000 - 60 + 6] == 0x70 && bus.ram[0x5000 - 60 + 7] == 0x08)
    // The store completes its instruction and waits in WB2 (MC68040UM 8.4.6.5): next PC.
    #expect(get32(bus, 0x5000 - 60 + 2) == 0x1006 && get32(bus, 0x5000 - 60 + 20) == 0x2000)
    #expect(get32(bus, 0x5000 - 60 + 32) == 0x2000 && get32(bus, 0x5000 - 60 + 36) == 0xCAFE_BABE)
    #expect(get32(bus, 0x6000) == 0)
    cpu.programCounter = 0x1000
    cpu[address: 7] = 0x5000
    // PFLUSHA after remapping page 1 takes effect.
    put32(&bus, 0x0000_7001, 0x10404)
    bus.ram[0x7000] = 0x4E; bus.ram[0x7001] = 0x71
    cpu.programCounter = 0x1004
    bus.ram[0x5004] = 0xF5; bus.ram[0x5005] = 0x18
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1006)
    cpu.programCounter = 0x1000
    try cpu.step(memory: &bus) // NOP from $7000
    #expect(cpu.programCounter == 0x1002)
}

@Test func mc68040PtestWalksPhysicalTablesWhileTranslating() throws {
    var bus = mmuBus()
    put32(&bus, 0x0000_0001, 0x10400) // identity page 0 for the PTEST code below
    bus.ram[0x0100] = 0xF5; bus.ram[0x0101] = 0x69 // PTESTR (A1)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.translationControlRegister = 0x8000
    cpu.destinationFunctionCode = 5
    cpu.programCounter = 0x100
    cpu[address: 1] = 0x1234
    try cpu.step(memory: &bus)
    #expect(cpu.mmuStatusRegister & 0xFFFF_F001 == 0x5001)
    cpu.programCounter = 0x100
    cpu[address: 1] = 0x0200_0000 // invalid root entry: B set, no exception
    try cpu.step(memory: &bus)
    #expect(cpu.mmuStatusRegister == 0x800 && cpu.programCounter == 0x102)
}

#if arch(arm64)
/// TestBus with a constant code version, so that compiled blocks are chained.
private struct VersionedBus: M68KBus {
    var inner: TestBus
    mutating func readByte(at address: UInt32) throws -> UInt8 { try inner.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try inner.readWord(at: address) }
    mutating func longRead(at address: UInt32) throws -> UInt32 { try inner.longRead(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try inner.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try inner.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try inner.writeLong(value, at: address) }
    mutating func codeVersion(at address: UInt32) -> UInt64? { 1 }
}

/// A compiled block whose first instruction stores into a write-protected page holds the store
/// back (MC68040UM 8.4.6.5), completes the instruction and ends, and the access error is taken
/// after it, as without compiled code.
@Test(arguments: [[UInt8(0x20), 0x80], [0x52, 0x90]]) // MOVE.L D0,(A0); ADDQ.L #1,(A0)
func mc68040CompiledStoreToAProtectedPageIsHeldBack(first: [UInt8]) throws {
    let blocks = try #require(MC68040BlockCache())
    var bus = mmuBus()
    put32(&bus, 0x0000_0001, 0x10400)          // identity page 0 (vectors)
    put32(&bus, 0x0000_4001, 0x10400 + 4 * 4)  // and page 4 (the supervisor stack)
    put32(&bus, 0x0000_8000, 0x08)
    // At logical $1004 (physical $5004): the store; MOVEQ #1,D1; MOVEQ #2,D2; RTE
    for (index, byte) in (first + [0x72, 0x01, 0x74, 0x02, 0x4E, 0x73]).enumerated() { bus.ram[0x5004 + index] = UInt8(byte) }
    // Two processors, not copies of one: a copy shares the original's translation cache.
    func processor() -> MC68040 {
        var cpu = MC68040()
        cpu.supervisorRootPointer = 0x10000
        cpu.translationControlRegister = 0x8000
        cpu.statusRegister = 0x2700
        cpu.programCounter = 0x1004
        cpu[address: 0] = 0x2000               // page 2: write-protected
        cpu.interruptStackPointer = 0x5000
        return cpu
    }
    var plain = processor(), compiled = processor()
    var plainBus = VersionedBus(inner: bus), compiledBus = VersionedBus(inner: bus)
    var done = 0, doneCompiled = 0
    try plain.run(memory: &plainBus, instructions: 10, executed: &done)
    try compiled.run(memory: &compiledBus, instructions: 10, executed: &doneCompiled, routines: NoHostRoutines(), blocks: blocks)
    #expect(done == doneCompiled && compiled == plain && compiledBus.inner.ram == plainBus.inner.ram)
    #expect(plain.programCounter == 0x8000)
    // The block was compiled and completed the instruction, the store held back.
    #expect(blocks.compiled == 1 && blocks.runs == 1 && blocks.instructions == 1 && blocks.interpreted == 0)
}
#endif
