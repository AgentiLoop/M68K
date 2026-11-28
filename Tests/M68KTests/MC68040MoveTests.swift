import Testing
import M68K

private func run040(_ words: [UInt16], setup: (inout MC68040, inout TestBus) -> Void = { _, _ in }) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (offset, word) in words.enumerated() {
        bus.ram[0x1000 + offset * 2] = UInt8(word >> 8)
        bus.ram[0x1001 + offset * 2] = UInt8(truncatingIfNeeded: word)
    }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.statusRegister = 0x2700
    setup(&cpu, &bus)
    try cpu.step(memory: &bus)
    return (cpu, bus)
}

private func long(_ bus: TestBus, _ address: Int) -> UInt32 {
    bus.ram[address..<address + 4].reduce(0) { $0 << 8 | UInt32($1) }
}

@Test func mc68040MoveRegisterAndMemoryModes() throws {
    // MOVEA.L A6,A4 (first unsupported Quadra 700 ROM instruction at $2E04).
    var (cpu, _) = try run040([0x284E]) { cpu, _ in cpu[address: 6] = 0xDEAD_BEEF; cpu.statusRegister = 0x2705 }
    #expect(cpu[address: 4] == 0xDEAD_BEEF)
    #expect(cpu.statusRegister == 0x2705)
    #expect(cpu.programCounter == 0x1002)

    // MOVE.W D1,(A0)+ then flags N set, V/C cleared, X kept.
    var bus: TestBus
    (cpu, bus) = try run040([0x30C1]) { cpu, _ in
        cpu[data: 1] = 0x1234_8001; cpu[address: 0] = 0x2000; cpu.statusRegister = 0x2713
    }
    #expect(bus.ram[0x2000] == 0x80 && bus.ram[0x2001] == 0x01)
    #expect(cpu[address: 0] == 0x2002)
    #expect(cpu.statusRegister == 0x2718)

    // MOVE.B -(A7),D0 uses a two-byte A7 step.
    (cpu, _) = try run040([0x1027]) { cpu, bus in cpu[address: 7] = 0x3002; bus.ram[0x3000] = 0 }
    #expect(cpu[address: 7] == 0x3000)
    #expect(cpu.statusRegister == 0x2704)

    // MOVE.L (d16,A1),(xxx).L with unaligned long operands.
    (cpu, bus) = try run040([0x23E9, 0x0011, 0x0000, 0x4001]) { cpu, bus in
        cpu[address: 1] = 0x3000
        bus.ram.replaceSubrange(0x3011..<0x3015, with: [1, 2, 3, 4])
    }
    #expect(long(bus, 0x4001) == 0x0102_0304)
    #expect(cpu.programCounter == 0x1008)

    // MOVEA.W #$8000,A2 sign-extends.
    (cpu, _) = try run040([0x347C, 0x8000])
    #expect(cpu[address: 2] == 0xFFFF_8000)
}

@Test func mc68040MoveIndexedAddressing() throws {
    // Brief format with scale: MOVE.L (4,A0,D1.W*4),D0.
    var (cpu, _) = try run040([0x2030, 0x1404]) { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[data: 1] = 0xFFFF_0002
        bus.ram.replaceSubrange(0x300C..<0x3010, with: [0xCA, 0xFE, 0xBA, 0xBE])
    }
    #expect(cpu[data: 0] == 0xCAFE_BABE)
    #expect(cpu.programCounter == 0x1004)

    // PC-relative brief: MOVE.W (2,PC,A1.L),D2 — base is the extension word address.
    (cpu, _) = try run040([0x343B, 0x9802]) { cpu, bus in
        cpu[address: 1] = 0x100; bus.ram[0x1104] = 0x12; bus.ram[0x1105] = 0x34
    }
    #expect(cpu[data: 2] & 0xFFFF == 0x1234)

    // Full format, base displacement long, no memory indirection: MOVE.L ($10000,A0,D1.L*2),D3.
    (cpu, _) = try run040([0x2630, 0x1B30, 0x0001, 0x0000]) { cpu, bus in
        cpu[address: 0] = 0x1000; cpu[data: 1] = 8
        bus.ram.replaceSubrange(0x11010..<0x11014, with: [9, 8, 7, 6])
    }
    #expect(cpu[data: 3] == 0x0908_0706)
    #expect(cpu.programCounter == 0x1008)

    // Memory indirect pre-indexed with word outer displacement: MOVE.B ([4,A0,D1.W],2),D4.
    (cpu, _) = try run040([0x1830, 0x1122, 0x0004, 0x0002]) { cpu, bus in
        cpu[address: 0] = 0x2000; cpu[data: 1] = 4
        bus.ram.replaceSubrange(0x2008..<0x200C, with: [0, 0, 0x50, 0])
        bus.ram[0x5002] = 0x77
    }
    #expect(cpu[data: 4] & 0xFF == 0x77)

    // Memory indirect post-indexed, base suppressed: MOVE.B ([$2000],D1.W,1),D5.
    (cpu, _) = try run040([0x1A30, 0x11A6, 0x2000, 0x0001]) { cpu, bus in
        cpu[data: 1] = 3
        bus.ram.replaceSubrange(0x2000..<0x2004, with: [0, 0, 0x60, 0])
        bus.ram[0x6004] = 0x55
    }
    #expect(cpu[data: 5] & 0xFF == 0x55)
}

@Test func mc68040MoveFaultsLeaveRegistersUnchanged() throws {
    var bus = TestBus()
    bus.ram[0x1000] = 0x20 // MOVE.L (A0)+,(A0)
    bus.ram[0x1001] = 0x98
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu[address: 0] = 0x80_0000 // unmapped hole in TestBus
    let before = cpu
    #expect(throws: TestBus.Fault.unmapped(0x80_0000)) { try cpu.step(memory: &bus) }
    #expect(cpu == before)
}
