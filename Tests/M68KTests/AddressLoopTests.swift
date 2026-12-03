import Testing
@testable import M68K

// M68000PRM CMPA (4-77), SUBQ (4-181). Generic counted memory fill:
// three long postincrement stores followed by an unsigned address comparison.
@Test func postincrementFillLoopTerminates() throws {
    for model in [MC68040.Model.mc68020, .mc68030, .mc68040] {
        for groups: UInt32 in [1, 2, 257] {
            var bus = TestBus()
            let code: [UInt16] = [0x20C3, 0x20C2, 0x20C4, 0xB5C8, 0x62F6]
            for (i, word) in code.enumerated() { try bus.writeWord(word, at: 0x1000 + UInt32(i * 2)) }
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 0] = 0x2000
            cpu[address: 2] = 0x2000 + groups * 12
            cpu[data: 3] = 0xDB6D_B6DB
            cpu[data: 2] = 0xB6DB_6DB6
            cpu[data: 4] = 0x6DB6_DB6C
            cpu.statusRegister = 0x2010
            for _ in 0..<(groups * 5) { try cpu.step(memory: &bus) }
            #expect(cpu.programCounter == 0x100A)
            #expect(cpu[address: 0] == cpu[address: 2])
            #expect(cpu.statusRegister == 0x2014)
            for i in UInt32(0)..<groups {
                #expect(try bus.readLong(at: 0x2000 + i * 12) == 0xDB6D_B6DB)
                #expect(try bus.readLong(at: 0x2004 + i * 12) == 0xB6DB_6DB6)
                #expect(try bus.readLong(at: 0x2008 + i * 12) == 0x6DB6_DB6C)
            }
        }
    }
}

@Test func compareAddressUnsignedBranchBoundaries() throws {
    for model in [MC68040.Model.mc68020, .mc68030, .mc68040] {
        for (destination, source): (UInt32, UInt32) in [
            (0, 0), (0, 1), (1, 0), (0x8000_0000, 0x7FFF_FFFF),
            (0x7FFF_FFFF, 0x8000_0000), (0xFFFF_FFFF, 0), (0, 0xFFFF_FFFF)
        ] {
            var bus = TestBus()
            try bus.writeWord(0xB5C8, at: 0x1000) // CMPA.L A0,A2
            try bus.writeWord(0x6204, at: 0x1002) // BHI.S +4
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 0] = source
            cpu[address: 2] = destination
            cpu.statusRegister = 0x2010
            try cpu.step(memory: &bus)
            #expect(cpu[address: 0] == source)
            #expect(cpu[address: 2] == destination)
            #expect(cpu.statusRegister & 0x10 == 0x10)
            #expect((cpu.statusRegister & 1 != 0) == (destination < source))
            #expect((cpu.statusRegister & 4 != 0) == (destination == source))
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == (destination > source ? 0x1008 : 0x1004))
        }
    }
}

@Test func subtractQuickWordAddressUsesFullRegister() throws {
    for model in [MC68040.Model.mc68020, .mc68030, .mc68040] {
        for initial: UInt32 in [0, 4, 8, 0x0400_0004, 0x8000_0000, 0xFFFF_FFFF] {
            var bus = TestBus()
            try bus.writeWord(0x514A, at: 0x1000) // SUBQ.W #8,A2
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 2] = initial
            cpu.statusRegister = 0x201F
            try cpu.step(memory: &bus)
            #expect(cpu[address: 2] == initial &- 8)
            #expect(cpu.statusRegister == 0x201F)
        }
    }
}
