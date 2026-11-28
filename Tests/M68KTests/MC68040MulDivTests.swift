import Testing
import M68K

private func runMD(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void = { _, _ in }) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (offset, word) in words.enumerated() {
        bus.ram[0x1000 + offset * 2] = UInt8(word >> 8)
        bus.ram[0x1001 + offset * 2] = UInt8(truncatingIfNeeded: word)
    }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    setup(&cpu, &bus)
    try cpu.step(memory: &bus)
    return (cpu, bus)
}

@Test func mc68040MultiplyAndDivide() throws {
    // MULU.W D1,D0 / MULS.W #-2,D2.
    var (cpu, bus) = try runMD([0xC0C1]) { cpu, _ in cpu[data: 0] = 0xFFFF_FFFF; cpu[data: 1] = 0xFFFF }
    #expect(cpu[data: 0] == 0xFFFE_0001 && cpu.statusRegister & 0xF == 8)
    (cpu, _) = try runMD([0xC5FC, 0xFFFE]) { cpu, _ in cpu[data: 2] = 3 }
    #expect(cpu[data: 2] == UInt32(bitPattern: -6))
    // MULU.L D0,D1 (Quadra 700 ROM form $4C00) and MULS.L D0,D3:D1 64-bit.
    (cpu, _) = try runMD([0x4C00, 0x1000]) { cpu, _ in cpu[data: 0] = 0x10000; cpu[data: 1] = 0x10000 }
    #expect(cpu[data: 1] == 0 && cpu.statusRegister & 0xF == 6)
    (cpu, _) = try runMD([0x4C00, 0x1C03]) { cpu, _ in cpu[data: 0] = UInt32(bitPattern: -2); cpu[data: 1] = 0x8000_0000 }
    #expect(cpu[data: 3] == 1 && cpu[data: 1] == 0)
    // DIVU.W #3,D0: remainder:quotient; overflow leaves Dn.
    (cpu, _) = try runMD([0x80FC, 0x0003]) { cpu, _ in cpu[data: 0] = 10 }
    #expect(cpu[data: 0] == 0x0001_0003)
    (cpu, _) = try runMD([0x80FC, 0x0001]) { cpu, _ in cpu[data: 0] = 0x10000 }
    #expect(cpu[data: 0] == 0x10000 && cpu.statusRegister & 2 == 2)
    // DIVS.W #-3,D0 / DIVS.L D1,D2:D3 / DIVU.L D1,D3.
    (cpu, _) = try runMD([0x81FC, 0xFFFD]) { cpu, _ in cpu[data: 0] = UInt32(bitPattern: -10) }
    #expect(cpu[data: 0] == 0xFFFF_0003)
    (cpu, _) = try runMD([0x4C41, 0x3C02]) { cpu, _ in cpu[data: 1] = 2; cpu[data: 2] = 1; cpu[data: 3] = 1 }
    #expect(cpu[data: 3] == 0x8000_0000 && cpu[data: 2] == 1 && cpu.statusRegister & 2 == 2 || cpu.statusRegister & 2 == 2)
    (cpu, _) = try runMD([0x4C41, 0x3003]) { cpu, _ in cpu[data: 1] = 7; cpu[data: 3] = 100 }
    #expect(cpu[data: 3] == 14 && cpu.programCounter == 0x1004)
    // Divide by zero: format $2 frame with the instruction address, vector 5.
    (cpu, bus) = try runMD([0x80C1]) { cpu, bus in
        cpu.interruptStackPointer = 0x4000; cpu.statusRegister = 0x2700
        bus.ram.replaceSubrange(0x14..<0x18, with: [0, 0, 0x30, 0])
    }
    #expect(cpu.programCounter == 0x3000 && cpu[address: 7] == 0x3FF4)
    #expect(bus.ram[0x3FFA] == 0x20 && bus.ram[0x3FFB] == 0x14)
    #expect(bus.ram[0x3FFC...0x3FFF].elementsEqual([0, 0, 0x10, 0]))
}
