import Testing
import M68K

/// `TestBus` with a bus error (/BERR) for $400000–$4FFFFF and a list of the addresses read.
private struct BusErrorBus68000: M68KBus {
    struct BusError: M68KAccessFault {
        let faultAddress: UInt32
        let faultIsWrite: Bool
    }
    var inner = TestBus()
    var reads: [UInt32] = []
    mutating func check(_ address: UInt32, write: Bool) throws {
        if (0x40_0000..<0x50_0000).contains(address & 0xFF_FFFF) { throw BusError(faultAddress: address, faultIsWrite: write) }
        if !write { reads.append(address) }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try check(address, write: false); return try inner.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try check(address, write: false); return try inner.readWord(at: address) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try check(address, write: false); return try inner.readLong(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try check(address, write: true); try inner.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try check(address, write: true); try inner.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try check(address, write: true); try inner.writeLong(value, at: address) }
}

private func machine(_ words: [UInt16]) throws -> (MC68000, BusErrorBus68000) {
    var bus = BusErrorBus68000()
    for (offset, word) in words.enumerated() { try bus.inner.writeWord(word, at: 0x1000 + UInt32(offset * 2)) }
    var cpu = MC68000()
    cpu.programCounter = 0x1000
    cpu.supervisorStackPointer = 0x8000
    cpu.userStackPointer = 0x6000
    return (cpu, bus)
}

@Test func mc68000BusErrorTakesVector2WithAGroup0Frame() throws {
    var (cpu, bus) = try machine([0x3210])              // MOVE.W (A0),D1
    try bus.inner.writeLong(0x2000, at: 2 * 4)
    cpu[address: 0] = 0x0040_0000
    cpu.statusRegister = 0x0015                         // user mode
    let clocks = try cpu.step(memory: &bus)
    #expect(clocks == 50 && cpu.programCounter == 0x2000 && cpu.supervisorStackPointer == 0x8000 - 14)
    #expect(cpu.statusRegister == 0x2015 && cpu[data: 1] == 0)
    // Special status word: the opcode's upper bits, read, not an instruction, user data.
    #expect(try bus.inner.readWord(at: 0x7FF2) == 0x3200 | 0x10 | 1)
    #expect(try bus.inner.readLong(at: 0x7FF4) == 0x0040_0000)   // access address
    #expect(try bus.inner.readWord(at: 0x7FF8) == 0x3210)        // instruction register
    #expect(try bus.inner.readWord(at: 0x7FFA) == 0x0015)        // SR
    #expect(try bus.inner.readLong(at: 0x7FFC) == 0x1002)        // PC
    // A write, from supervisor mode: R/W clear, supervisor data. (A0)+ is not applied.
    (cpu, bus) = try machine([0x30C1])                  // MOVE.W D1,(A0)+
    try bus.inner.writeLong(0x2000, at: 2 * 4)
    cpu[address: 0] = 0x0040_0000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000 && cpu[address: 0] == 0x0040_0000)
    #expect(try bus.inner.readWord(at: 0x7FF2) == 0x30C0 | 4 | 1)
    // With the flag the fault is the host's.
    (cpu, bus) = try machine([0x3210])
    cpu[address: 0] = 0x0040_0000
    cpu.stopsOnBusError = true
    let before = cpu
    #expect(throws: BusErrorBus68000.BusError.self) { try cpu.step(memory: &bus) }
    #expect(cpu == before)
}

@Test func mc68000VectoredAndSpuriousInterrupts() throws {
    var (cpu, bus) = try machine([0x4E71])
    try bus.inner.writeLong(0x3000, at: 0x40 * 4)
    try bus.inner.writeLong(0x3100, at: 24 * 4)
    try bus.inner.writeLong(0x3200, at: 26 * 4)
    cpu.statusRegister = 0x2000
    #expect(try cpu.interrupt(level: 2, vector: 0x40, memory: &bus))
    #expect(cpu.programCounter == 0x3000 && cpu.statusRegister == 0x2200 && cpu.supervisorStackPointer == 0x7FFA)
    #expect(try bus.inner.readLong(at: 0x7FFC) == 0x1000)
    #expect(try !cpu.interrupt(level: 2, vector: 0x40, memory: &bus))    // masked now
    #expect(try cpu.interrupt(level: 5, vector: 24, memory: &bus))       // spurious
    #expect(cpu.programCounter == 0x3100 && cpu.statusRegister == 0x2500)
    cpu.statusRegister = 0x2000
    #expect(try cpu.interrupt(level: 2, memory: &bus))                   // autovector
    #expect(cpu.programCounter == 0x3200)
}

@Test func mc68000ReadsMemoryBeforeClrSccAndMoveFromSR() throws {
    // CLR.W (A0); ST (A0); MOVE SR,(A0): each reads $3000 before it writes it.
    for (opcode, result) in [(0x4250, 0x0000), (0x50D0, 0xFF34), (0x40D0, 0x2700)] as [(UInt16, UInt16)] {
        var (cpu, bus) = try machine([opcode])
        try bus.inner.writeWord(0x1234, at: 0x3000)
        cpu[address: 0] = 0x3000
        try cpu.step(memory: &bus)
        #expect(bus.reads == [0x1000, 0x3000])
        #expect(try bus.inner.readWord(at: 0x3000) == result)
    }
    // A register destination has no bus cycle.
    var (cpu, bus) = try machine([0x4240])              // CLR.W D0
    try cpu.step(memory: &bus)
    #expect(bus.reads == [0x1000])
    // So CLR on an address that answers with a bus error faults on the read.
    (cpu, bus) = try machine([0x4250])
    try bus.inner.writeLong(0x2000, at: 2 * 4)
    cpu[address: 0] = 0x0040_0000
    try cpu.step(memory: &bus)
    let special = try bus.inner.readWord(at: 0x7FF2)
    #expect(cpu.programCounter == 0x2000 && special & 0x10 != 0)
}
