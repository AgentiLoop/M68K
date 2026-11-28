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
    // Write-protected page faults before writing.
    bus.ram[0x5004] = 0x20; bus.ram[0x5005] = 0x80
    cpu[address: 0] = 0x2000
    let before = cpu
    #expect(throws: MC68040TranslationFault(address: 0x2000, isWrite: true, supervisor: true)) { try cpu.step(memory: &bus) }
    #expect(cpu == before)
    // Unmapped root entry faults.
    cpu[address: 0] = 0x0200_0000
    bus.ram[0x5004] = 0x20; bus.ram[0x5005] = 0x10
    #expect(throws: MC68040TranslationFault(address: 0x0200_0000, isWrite: false, supervisor: true)) { try cpu.step(memory: &bus) }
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
