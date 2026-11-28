import Testing
import M68K

private func runX(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void = { _, _ in }) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (offset, word) in words.enumerated() {
        bus.ram[0x1000 + offset * 2] = UInt8(word >> 8)
        bus.ram[0x1001 + offset * 2] = UInt8(truncatingIfNeeded: word)
    }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x4000
    setup(&cpu, &bus)
    try cpu.step(memory: &bus)
    return (cpu, bus)
}

@Test func mc68040StatusMovesTasExgAndExtendedArithmetic() throws {
    // MOVE SR,-(A7) (Quadra 700 ROM) stores the whole SR.
    var (cpu, bus) = try runX([0x40E7]) { cpu, _ in cpu.statusRegister = 0x2715 }
    #expect(cpu[address: 7] == 0x3FFE && bus.ram[0x3FFE] == 0x27 && bus.ram[0x3FFF] == 0x15)
    // MOVE #$1F,CCR / MOVE CCR,D0 / TAS (A0).
    (cpu, _) = try runX([0x44FC, 0x00FF]) { cpu, _ in cpu.statusRegister = 0x2700 }
    #expect(cpu.statusRegister == 0x271F)
    (cpu, _) = try runX([0x42C0]) { cpu, _ in cpu.statusRegister = 0x2713; cpu[data: 0] = 0xFFFF_FFFF }
    #expect(cpu[data: 0] == 0xFFFF_0013)
    (cpu, bus) = try runX([0x4AD0]) { cpu, bus in cpu[address: 0] = 0x2000; bus.ram[0x2000] = 0 }
    #expect(bus.ram[0x2000] == 0x80 && cpu.statusRegister & 0xF == 4)
    // EXG D1,A2.
    (cpu, _) = try runX([0xC38A]) { cpu, _ in cpu[data: 1] = 1; cpu[address: 2] = 2 }
    #expect(cpu[data: 1] == 2 && cpu[address: 2] == 1)
    // ADDX.L D1,D0 with X; SUBX.B -(A1),-(A0); CMPM.W (A1)+,(A0)+.
    (cpu, _) = try runX([0xD181]) { cpu, _ in cpu[data: 0] = 0xFFFF_FFFF; cpu[data: 1] = 0; cpu.statusRegister = 0x2714 }
    #expect(cpu[data: 0] == 0 && cpu.statusRegister & 0x1F == 0x15)
    (cpu, bus) = try runX([0x9109]) { cpu, bus in
        cpu[address: 0] = 0x2001; cpu[address: 1] = 0x3001; bus.ram[0x2000] = 5; bus.ram[0x3000] = 3
    }
    #expect(bus.ram[0x2000] == 2 && cpu[address: 0] == 0x2000 && cpu[address: 1] == 0x3000)
    (cpu, _) = try runX([0xB149]) { cpu, _ in cpu[address: 0] = 0x2000; cpu[address: 1] = 0x3000 }
    #expect(cpu.statusRegister & 4 == 4 && cpu[address: 0] == 0x2002 && cpu[address: 1] == 0x3002)
    // ABCD D1,D0: 19 + 23 = 42.
    (cpu, _) = try runX([0xC101]) { cpu, _ in cpu[data: 0] = 0x19; cpu[data: 1] = 0x23 }
    #expect(cpu[data: 0] == 0x42)
}

@Test func mc68040TrapsStopAndInterrupts() throws {
    // Line A: vector 10, stacked PC = the trap word.
    var (cpu, bus) = try runX([0xA9F4]) { cpu, bus in cpu.statusRegister = 0x2000; bus.ram.replaceSubrange(0x28..<0x2C, with: [0, 0, 0x50, 0]) }
    #expect(cpu.programCounter == 0x5000 && bus.ram[0x3FFC] == 0x10 && bus.ram[0x3FFD] == 0 && bus.ram[0x3FFF] == 0x28)
    // CHK.W #10,D0 with D0 = 11 traps through vector 6 with a format $2 frame.
    (cpu, bus) = try runX([0x41BC, 0x000A]) { cpu, bus in cpu[data: 0] = 11; bus.ram.replaceSubrange(0x18..<0x1C, with: [0, 0, 0x60, 0]) }
    #expect(cpu.programCounter == 0x6000 && cpu[address: 7] == 0x3FF4 && bus.ram[0x3FFA] == 0x20 && bus.ram[0x3FFB] == 0x18)
    // RTD #8 and RTR.
    (cpu, _) = try runX([0x4E74, 0x0008]) { cpu, bus in bus.ram.replaceSubrange(0x3000..<0x3004, with: [0, 0, 0x12, 0x34]); cpu.interruptStackPointer = 0x3000; cpu.statusRegister = 0x2700 }
    #expect(cpu.programCounter == 0x1234 && cpu[address: 7] == 0x300C)
    (cpu, _) = try runX([0x4E77]) { cpu, bus in bus.ram.replaceSubrange(0x3000..<0x3006, with: [0xFF, 0x1F, 0, 0, 0x12, 0x34]); cpu.interruptStackPointer = 0x3000; cpu.statusRegister = 0x2700 }
    #expect(cpu.programCounter == 0x1234 && cpu.statusRegister == 0x271F)
    // STOP #$2000 then a level-1 interrupt wakes the CPU through vector 25.
    (cpu, bus) = try runX([0x4E72, 0x2000]) { cpu, bus in cpu.statusRegister = 0x2700; bus.ram.replaceSubrange(0x64..<0x68, with: [0, 0, 0x70, 0]) }
    #expect(cpu.isStopped && cpu.statusRegister == 0x2000 && cpu.programCounter == 0x1004)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1004)
    #expect(try cpu.interrupt(level: 1, memory: &bus))
    #expect(!cpu.isStopped && cpu.programCounter == 0x7000 && cpu.statusRegister & 0x0700 == 0x0100)
    #expect(bus.ram[0x3FFE] == 0 && bus.ram[0x3FFF] == 0x64)
    #expect(try !cpu.interrupt(level: 1, memory: &bus))
}

@Test func mc68040PflushIsPrivilegedNoOp() throws {
    var (cpu, _) = try runX([0xF518]) { cpu, _ in cpu.statusRegister = 0x2704 }
    #expect(cpu.programCounter == 0x1002 && cpu.statusRegister == 0x2704)
    var bus: TestBus
    (cpu, bus) = try runX([0xF508]) { cpu, bus in cpu.statusRegister = 0; bus.ram.replaceSubrange(0x20..<0x24, with: [0, 0, 0x30, 0]) }
    #expect(cpu.programCounter == 0x3000 && bus.ram[0x3FFF] == 0x20)
}

@Test func mc68040Movep() throws {
    var (cpu, bus) = try runX([0x01C8, 0x0010]) { cpu, _ in cpu[address: 0] = 0x2000; cpu[data: 0] = 0x1122_3344 }
    #expect(bus.ram[0x2010] == 0x11 && bus.ram[0x2012] == 0x22 && bus.ram[0x2014] == 0x33 && bus.ram[0x2016] == 0x44)
    (cpu, _) = try runX([0x0308, 0x0000]) { cpu, bus in cpu[address: 0] = 0x2000; cpu[data: 1] = 0xFFFF_FFFF; bus.ram[0x2000] = 0xAB; bus.ram[0x2002] = 0xCD }
    #expect(cpu[data: 1] == 0xFFFF_ABCD && cpu.programCounter == 0x1004)
}

@Test func mc68040Move16() throws {
    // MOVE16 (A0)+,(A1)+ with unaligned pointers (low bits ignored).
    var (cpu, bus) = try runX([0xF620, 0x9000]) { cpu, bus in
        cpu[address: 0] = 0x2003; cpu[address: 1] = 0x300F
        for i in 0..<16 { bus.ram[0x2000 + i] = UInt8(i + 1) }
    }
    #expect(Array(bus.ram[0x3000..<0x3010]) == (1...16).map { UInt8($0) })
    #expect(cpu[address: 0] == 0x2013 && cpu[address: 1] == 0x301F && cpu.programCounter == 0x1004)
    // MOVE16 (xxx).L,(A2) leaves A2 unchanged.
    (cpu, bus) = try runX([0xF61A, 0x0000, 0x2000]) { cpu, bus in
        cpu[address: 2] = 0x3000; bus.ram[0x200F] = 0x77
    }
    #expect(bus.ram[0x300F] == 0x77 && cpu[address: 2] == 0x3000 && cpu.programCounter == 0x1006)
    // MOVE16 (A3)+,(xxx).L.
    (cpu, bus) = try runX([0xF603, 0x0000, 0x4000]) { cpu, bus in cpu[address: 3] = 0x2000; bus.ram[0x2000] = 0x55 }
    #expect(bus.ram[0x4000] == 0x55 && cpu[address: 3] == 0x2010)
}

@Test func mc68040PtestIdentityWithoutTranslation() throws {
    let (cpu, _) = try runX([0xF569]) { cpu, _ in cpu.statusRegister = 0x2700; cpu[address: 1] = 0x0012_3456 }
    #expect(cpu.mmuStatusRegister == 0x0012_3001 && cpu.programCounter == 0x1002)
}
