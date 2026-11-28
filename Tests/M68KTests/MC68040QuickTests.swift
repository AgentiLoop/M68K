import Testing
import M68K

private func runQuick(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void) throws -> (MC68040, TestBus) {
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

@Test func mc68040AddqSubqSccDbcc() throws {
    // SUBQ.L #8,A0 (Quadra 700 ROM at $2E1A): full 32-bit, flags unchanged.
    var (cpu, bus) = try runQuick([0x5148]) { cpu, _ in cpu[address: 0] = 4; cpu.statusRegister = 0x2704 }
    #expect(cpu[address: 0] == 0xFFFF_FFFC && cpu.statusRegister == 0x2704 && cpu.programCounter == 0x1002)
    // ADDQ.W #1,D0 overflow 7FFF -> 8000.
    (cpu, _) = try runQuick([0x5240]) { cpu, _ in cpu[data: 0] = 0xAAAA_7FFF; cpu.statusRegister = 0x2700 }
    #expect(cpu[data: 0] == 0xAAAA_8000 && cpu.statusRegister == 0x270A)
    // SUBQ.B #1,(A1) borrow sets X and C.
    (cpu, bus) = try runQuick([0x5311]) { cpu, _ in cpu[address: 1] = 0x2000; cpu.statusRegister = 0x2700 }
    #expect(bus.ram[0x2000] == 0xFF && cpu.statusRegister == 0x2719)
    // SEQ D2 / SF (A3)+.
    (cpu, _) = try runQuick([0x57C2]) { cpu, _ in cpu[data: 2] = 0x1234_5600; cpu.statusRegister = 0x2704 }
    #expect(cpu[data: 2] == 0x1234_56FF)
    (cpu, bus) = try runQuick([0x51DB]) { cpu, bus in cpu[address: 3] = 0x2000; bus.ram[0x2000] = 0x55 }
    #expect(bus.ram[0x2000] == 0 && cpu[address: 3] == 0x2001)
    // DBF D1,*-2 loops until the low word reaches -1.
    (cpu, _) = try runQuick([0x51C9, 0xFFFE]) { cpu, _ in cpu[data: 1] = 0x0001_0001 }
    #expect(cpu[data: 1] == 0x0001_0000 && cpu.programCounter == 0x1000)
    (cpu, _) = try runQuick([0x51C9, 0xFFFE]) { cpu, _ in cpu[data: 1] = 0x0001_0000 }
    #expect(cpu[data: 1] == 0x0001_FFFF && cpu.programCounter == 0x1004)
    // DBT never decrements.
    (cpu, _) = try runQuick([0x50C9, 0xFFFE]) { cpu, _ in cpu[data: 1] = 5 }
    #expect(cpu[data: 1] == 5 && cpu.programCounter == 0x1004)
    // Invalid: ADDQ.B to An, Scc An, TRAPcc.
    for opcode: UInt16 in [0x5008, 0x50C8 | 0x0000, 0x50FA, 0x50FB, 0x50FC] where opcode != 0x50C8 {
        var cpu = MC68040()
        var bus = TestBus()
        bus.ram[0] = UInt8(opcode >> 8); bus.ram[1] = UInt8(truncatingIfNeeded: opcode)
        let before = cpu
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
    }
}
