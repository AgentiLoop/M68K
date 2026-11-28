import Testing
import M68K

private func runMisc(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void = { _, _ in }) throws -> (MC68040, TestBus) {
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

private func long(_ bus: TestBus, _ address: Int) -> UInt32 {
    bus.ram[address..<address + 4].reduce(0) { $0 << 8 | UInt32($1) }
}

@Test func mc68040UnaryAndTest() throws {
    // TST.B D2 (Quadra 700 ROM at $2F1E): N set, V/C cleared, X kept.
    var (cpu, bus) = try runMisc([0x4A02]) { cpu, _ in cpu[data: 2] = 0x80; cpu.statusRegister = 0x2713 }
    #expect(cpu.statusRegister == 0x2718 && cpu.programCounter == 0x1002)
    // TST.W A0 is legal on the 68020+.
    (cpu, _) = try runMisc([0x4A48]) { cpu, _ in cpu[address: 0] = 0x1_0000 }
    #expect(cpu.statusRegister & 0xF == 4)
    // CLR.L (A1)+.
    (cpu, bus) = try runMisc([0x4299]) { cpu, bus in
        cpu[address: 1] = 0x2000; bus.ram.replaceSubrange(0x2000..<0x2004, with: [1, 2, 3, 4]); cpu.statusRegister = 0x271B
    }
    #expect(long(bus, 0x2000) == 0 && cpu[address: 1] == 0x2004 && cpu.statusRegister == 0x2714)
    // NEG.W D0 of 1 -> FFFF with X/C; NEG of $8000 overflows.
    (cpu, _) = try runMisc([0x4440]) { cpu, _ in cpu[data: 0] = 0xAAAA_0001 }
    #expect(cpu[data: 0] == 0xAAAA_FFFF && cpu.statusRegister & 0x1F == 0x19)
    (cpu, _) = try runMisc([0x4440]) { cpu, _ in cpu[data: 0] = 0x8000 }
    #expect(cpu[data: 0] == 0x8000 && cpu.statusRegister & 0x1F == 0x1B)
    // NEGX.B D1 with X set: 0 - 0 - 1 = FF.
    (cpu, _) = try runMisc([0x4001]) { cpu, _ in cpu.statusRegister = 0x2714 }
    #expect(cpu[data: 1] == 0xFF && cpu.statusRegister & 0x1F == 0x19)
    // NOT.L D3.
    (cpu, _) = try runMisc([0x4683]) { cpu, _ in cpu[data: 3] = 0xFFFF_FFFF }
    #expect(cpu[data: 3] == 0 && cpu.statusRegister & 0xF == 4)
    // SWAP / EXT.W / EXT.L / EXTB.L.
    (cpu, _) = try runMisc([0x4844]) { cpu, _ in cpu[data: 4] = 0x1234_8765 }
    #expect(cpu[data: 4] == 0x8765_1234 && cpu.statusRegister & 0xF == 8)
    (cpu, _) = try runMisc([0x4885]) { cpu, _ in cpu[data: 5] = 0x1234_5680 }
    #expect(cpu[data: 5] == 0x1234_FF80)
    (cpu, _) = try runMisc([0x48C5]) { cpu, _ in cpu[data: 5] = 0x1234_8000 }
    #expect(cpu[data: 5] == 0xFFFF_8000)
    (cpu, _) = try runMisc([0x49C5]) { cpu, _ in cpu[data: 5] = 0x1234_567F }
    #expect(cpu[data: 5] == 0x7F)
}

@Test func mc68040StackAndMultipleRegisters() throws {
    // PEA (8,A0).
    var (cpu, bus) = try runMisc([0x4868, 0x0008]) { cpu, _ in cpu[address: 0] = 0x3000; cpu[address: 7] = 0x4000 }
    #expect(cpu[address: 7] == 0x3FFC && long(bus, 0x3FFC) == 0x3008 && cpu.programCounter == 0x1004)
    // LINK.W A6,#-8 then UNLK A6.
    (cpu, bus) = try runMisc([0x4E56, 0xFFF8]) { cpu, _ in cpu[address: 6] = 0xCAFE; cpu[address: 7] = 0x4000 }
    #expect(cpu[address: 6] == 0x3FFC && cpu[address: 7] == 0x3FF4 && long(bus, 0x3FFC) == 0xCAFE)
    (cpu, _) = try runMisc([0x4E5E]) { cpu, bus in
        cpu[address: 6] = 0x3FFC; cpu[address: 7] = 0x3FF4; bus.ram.replaceSubrange(0x3FFC..<0x4000, with: [0, 0, 0xCA, 0xFE])
    }
    #expect(cpu[address: 6] == 0xCAFE && cpu[address: 7] == 0x4000)
    // LINK.L A5,#-$10000.
    (cpu, _) = try runMisc([0x480D, 0xFFFF, 0x0000]) { cpu, _ in cpu[address: 7] = 0x2_0000 }
    #expect(cpu[address: 5] == 0x1_FFFC && cpu[address: 7] == 0xFFFC && cpu.programCounter == 0x1006)
    // MOVEM.L D0/D1/A0,-(A7) then MOVEM.L (A7)+,D0/D1/A0.
    (cpu, bus) = try runMisc([0x48E7, 0xC080]) { cpu, _ in
        cpu[data: 0] = 0x1111_1111; cpu[data: 1] = 0x2222_2222; cpu[address: 0] = 0x3333_3333; cpu[address: 7] = 0x4000
    }
    #expect(cpu[address: 7] == 0x3FF4)
    #expect(long(bus, 0x3FF4) == 0x1111_1111 && long(bus, 0x3FF8) == 0x2222_2222 && long(bus, 0x3FFC) == 0x3333_3333)
    let saved = bus
    var restored = MC68040()
    var restoreBus = saved
    restoreBus.ram[0x1000] = 0x4C; restoreBus.ram[0x1001] = 0xDF; restoreBus.ram[0x1002] = 0x01; restoreBus.ram[0x1003] = 0x03
    restored.programCounter = 0x1000
    restored[address: 7] = 0x3FF4
    try restored.step(memory: &restoreBus)
    #expect(restored[data: 0] == 0x1111_1111 && restored[data: 1] == 0x2222_2222 && restored[address: 0] == 0x3333_3333)
    #expect(restored[address: 7] == 0x4000 && restored.programCounter == 0x1004)
    // MOVEM.W (A1),D2 sign-extends into the full register.
    (cpu, _) = try runMisc([0x4C91, 0x0004]) { cpu, bus in cpu[address: 1] = 0x2000; bus.ram[0x2000] = 0x80 }
    #expect(cpu[data: 2] == 0xFFFF_8000)
}

@Test func mc68040ImmediateGroup() throws {
    // ORI.B #$0F,D0 / ANDI.W #$00FF,(A0) / EORI.L #-1,D1.
    var (cpu, bus) = try runMisc([0x0000, 0x000F]) { cpu, _ in cpu[data: 0] = 0x1234_5670 }
    #expect(cpu[data: 0] == 0x1234_567F && cpu.programCounter == 0x1004)
    (cpu, bus) = try runMisc([0x0250, 0x00FF]) { cpu, bus in cpu[address: 0] = 0x2000; bus.ram[0x2000] = 0x12; bus.ram[0x2001] = 0x34 }
    #expect(bus.ram[0x2000] == 0 && bus.ram[0x2001] == 0x34)
    (cpu, _) = try runMisc([0x0A81, 0xFFFF, 0xFFFF]) { cpu, _ in cpu[data: 1] = 0x0F0F_0F0F }
    #expect(cpu[data: 1] == 0xF0F0_F0F0 && cpu.programCounter == 0x1006)
    // ADDI.L / SUBI.W / CMPI.B.
    (cpu, _) = try runMisc([0x0682, 0x0000, 0x0001]) { cpu, _ in cpu[data: 2] = 0xFFFF_FFFF }
    #expect(cpu[data: 2] == 0 && cpu.statusRegister & 0x1F == 0x15)
    (cpu, _) = try runMisc([0x0443, 0x0001]) { cpu, _ in cpu[data: 3] = 0 }
    #expect(cpu[data: 3] == 0xFFFF && cpu.statusRegister & 0x1F == 0x19)
    (cpu, _) = try runMisc([0x0C04, 0x0042]) { cpu, _ in cpu[data: 4] = 0x42; cpu.statusRegister = 0x2710 }
    #expect(cpu.statusRegister == 0x2714 && cpu[data: 4] == 0x42)
    // CMPI.W #1,(d16,PC) is legal on the 68020+.
    (cpu, _) = try runMisc([0x0C7A, 0x0001, 0x0002, 0x0001]) { cpu, _ in cpu.statusRegister = 0x2700 }
    #expect(cpu.statusRegister & 0xF == 4 && cpu.programCounter == 0x1006)
    // ANDI #$F8FF,SR / ORI #$1F,CCR / EORI in user mode traps.
    (cpu, _) = try runMisc([0x027C, 0xF8FF]) { cpu, _ in cpu.statusRegister = 0x2700 }
    #expect(cpu.statusRegister == 0x2000)
    (cpu, _) = try runMisc([0x003C, 0x001F]) { cpu, _ in cpu.statusRegister = 0x2700 }
    #expect(cpu.statusRegister == 0x271F)
    (cpu, bus) = try runMisc([0x0A7C, 0x0000]) { cpu, bus in
        cpu.statusRegister = 0; cpu.interruptStackPointer = 0x4000
        bus.ram.replaceSubrange(0x20..<0x24, with: [0, 0, 0x30, 0])
    }
    #expect(cpu.programCounter == 0x3000 && cpu.statusRegister & 0x2000 != 0)
}

@Test func mc68040IndexedControlModes() throws {
    // JMP (2,A0,D1.W) and JSR (0,PC,D0.L*2) / LEA (4,A2,A3.W),A4.
    var (cpu, bus) = try runMisc([0x4EF0, 0x1002]) { cpu, _ in cpu[address: 0] = 0x2000; cpu[data: 1] = 0xFFFF_0010 }
    #expect(cpu.programCounter == 0x2012)
    (cpu, bus) = try runMisc([0x4EBB, 0x0A00]) { cpu, _ in cpu[data: 0] = 0x100; cpu[address: 7] = 0x4000 }
    #expect(cpu.programCounter == 0x1202 && cpu[address: 7] == 0x3FFC && long(bus, 0x3FFC) == 0x1004)
    (cpu, _) = try runMisc([0x49F2, 0xB004]) { cpu, _ in cpu[address: 2] = 0x5000; cpu[address: 3] = 0xFFFF_FFFC }
    #expect(cpu[address: 4] == 0x5000 && cpu.programCounter == 0x1004)
}
