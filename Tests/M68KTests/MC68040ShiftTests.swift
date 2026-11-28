import Testing
import M68K

private func runShift(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void = { _, _ in }) throws -> (MC68040, TestBus) {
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

@Test func mc68040ShiftsAndRotates() throws {
    // ROL.W #8,D1 (Quadra 700 ROM at $46B0).
    var (cpu, bus) = try runShift([0xE159]) { cpu, _ in cpu[data: 1] = 0xAAAA_1280; cpu.statusRegister = 0x2710 }
    #expect(cpu[data: 1] == 0xAAAA_8012 && cpu.statusRegister == 0x2718)
    // LSR.L #1,D0 sets X/C from bit 0.
    (cpu, _) = try runShift([0xE288]) { cpu, _ in cpu[data: 0] = 3 }
    #expect(cpu[data: 0] == 1 && cpu.statusRegister & 0x1F == 0x11)
    // ASL.B #1,D2 overflow when the sign changes.
    (cpu, _) = try runShift([0xE302]) { cpu, _ in cpu[data: 2] = 0x40 }
    #expect(cpu[data: 2] == 0x80 && cpu.statusRegister & 0x1F == 0x0A)
    // ASR.W #2,D3 keeps the sign.
    (cpu, _) = try runShift([0xE443]) { cpu, _ in cpu[data: 3] = 0x8000 }
    #expect(cpu[data: 3] == 0xE000 && cpu.statusRegister & 0x0F == 0x08)
    // ROXR.B #1,D4 with X set rotates X into bit 7.
    (cpu, _) = try runShift([0xE214 | 0x0000]) { cpu, _ in cpu[data: 4] = 0; cpu.statusRegister = 0x2710 }
    #expect(cpu[data: 4] == 0x80 && cpu.statusRegister & 0x1F == 0x08)
    // LSL.L D5,D6 with count 0 clears C, keeps X.
    (cpu, _) = try runShift([0xEBAE]) { cpu, _ in cpu[data: 5] = 64; cpu[data: 6] = 1; cpu.statusRegister = 0x2711 }
    #expect(cpu[data: 6] == 1 && cpu.statusRegister & 0x1F == 0x10)
    // LSL.W (A0) memory form.
    (cpu, bus) = try runShift([0xE3D0]) { cpu, bus in cpu[address: 0] = 0x2000; bus.ram[0x2000] = 0x80; bus.ram[0x2001] = 0x01 }
    #expect(bus.ram[0x2000] == 0 && bus.ram[0x2001] == 2 && cpu.statusRegister & 0x1F == 0x11)
}

@Test func mc68040BitFields() throws {
    // BFEXTU D0{4:8},D1.
    var (cpu, bus) = try runShift([0xE9C0, 0x1108]) { cpu, _ in cpu[data: 0] = 0x0AB0_0000 }
    #expect(cpu[data: 1] == 0xAB && cpu.statusRegister & 0xF == 8 && cpu.programCounter == 0x1004)
    // BFEXTS D0{28:8},D1 wraps around the register.
    (cpu, _) = try runShift([0xEBC0, 0x1708]) { cpu, _ in cpu[data: 0] = 0x8000_000F }
    #expect(cpu[data: 1] == 0xFFFF_FFF8)
    // BFINS D2,(A0){12:8} spans bytes.
    (cpu, bus) = try runShift([0xEFD0, 0x2308]) { cpu, _ in cpu[address: 0] = 0x2000; cpu[data: 2] = 0xFF }
    #expect(bus.ram[0x2001] == 0x0F && bus.ram[0x2002] == 0xF0)
    // BFFFO (A0){D3:16},D4 with a negative offset.
    (cpu, _) = try runShift([0xEDD0, 0x4810 | 3 << 6]) { cpu, bus in
        cpu[address: 0] = 0x2001; cpu[data: 3] = UInt32(bitPattern: -8); bus.ram[0x2000] = 0x00; bus.ram[0x2001] = 0x10
    }
    #expect(cpu[data: 4] == UInt32(bitPattern: -8 + 11))
    // BFCLR / BFSET / BFCHG / BFTST on Dn.
    (cpu, _) = try runShift([0xECC0, 0x0004]) { cpu, _ in cpu[data: 0] = .max }
    #expect(cpu[data: 0] == 0x0FFF_FFFF)
    (cpu, _) = try runShift([0xEEC0, 0x0000]) { cpu, _ in cpu[data: 0] = 0 }
    #expect(cpu[data: 0] == .max)
    (cpu, _) = try runShift([0xEAC0, 0x07C1]) { cpu, _ in cpu[data: 0] = 0 }
    #expect(cpu[data: 0] == 1)
    (cpu, _) = try runShift([0xE8C0, 0x0000]) { cpu, _ in cpu[data: 0] = 0 }
    #expect(cpu.statusRegister & 0xF == 4)
}

@Test func mc68040MemoryBitOperations() throws {
    // BCLR #5,($54,A2) (Quadra 700 ROM at $485E): bit number is mod 8 for memory.
    var (cpu, bus) = try runShift([0x08AA, 0x0005, 0x0054]) { cpu, bus in cpu[address: 2] = 0x2000; bus.ram[0x2054] = 0xFF }
    #expect(bus.ram[0x2054] == 0xDF && cpu.statusRegister & 4 == 0 && cpu.programCounter == 0x1006)
    // BTST #13,(A0) tests bit 5 of the byte.
    (cpu, _) = try runShift([0x0810, 0x000D]) { cpu, bus in cpu[address: 0] = 0x2000; bus.ram[0x2000] = 0 }
    #expect(cpu.statusRegister & 4 == 4)
    // BSET D1,(A0)+ / BCHG D1,-(A0).
    (cpu, bus) = try runShift([0x03D8]) { cpu, _ in cpu[address: 0] = 0x2000; cpu[data: 1] = 9 }
    #expect(bus.ram[0x2000] == 0x02 && cpu[address: 0] == 0x2001)
    (cpu, bus) = try runShift([0x0360]) { cpu, bus in cpu[address: 0] = 0x2001; cpu[data: 1] = 0; bus.ram[0x2000] = 1 }
    #expect(bus.ram[0x2000] == 0 && cpu[address: 0] == 0x2000)
    // BTST D1,#imm is legal; BSET #n,#imm is not.
    (cpu, _) = try runShift([0x033C, 0x0080]) { cpu, _ in cpu[data: 1] = 7 }
    #expect(cpu.statusRegister & 4 == 0 && cpu.programCounter == 0x1004)
    #expect(throws: CPUError.unsupportedInstruction(opcode: 0x08FC, address: 0x1000)) { _ = try runShift([0x08FC, 0, 0]) }
}
