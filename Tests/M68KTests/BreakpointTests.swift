import Testing
@testable import M68K

private struct BreakpointBus: M68KBus {
    var memory = TestBus()
    var response: UInt16?
    var acknowledgements: [UInt8] = []
    var wordReads: [UInt32] = []
    mutating func acknowledgeBreakpoint(_ number: UInt8) -> UInt16? {
        acknowledgements.append(number)
        return response
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try memory.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        wordReads.append(address)
        return try memory.readWord(at: address)
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try memory.readLong(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try memory.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try memory.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try memory.writeLong(value, at: address) }
}

@Test func breakpointReplacementOpcode() throws {
    for model in [MC68040.Model.mc68020, .mc68030] {
        for number in UInt16(0)...7 {
            var bus = BreakpointBus(response: 0x203C) // MOVE.L #imm,D0
            try bus.writeWord(0x4848 | number, at: 0x1000)
            try bus.writeLong(0x89AB_CDEF, at: 0x1002)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 7] = 0x8000
            cpu.statusRegister = 0x2010
            try cpu.step(memory: &bus)
            #expect(cpu[data: 0] == 0x89AB_CDEF)
            #expect(cpu.programCounter == 0x1006)
            #expect(cpu.statusRegister == 0x2018)
            #expect(cpu[address: 7] == 0x8000)
            #expect(bus.acknowledgements == [UInt8(number)])
            #expect(bus.wordReads == [0x1000, 0x1002, 0x1004])
            #expect(try bus.memory.readWord(at: 0x1000) == 0x4848 | number)
        }
    }
}

@Test func breakpointNoResponseAnd68040() throws {
    for model in [MC68040.Model.mc68020, .mc68030, .mc68040] {
        for number in UInt16(0)...7 {
            var bus = BreakpointBus(response: model == .mc68040 ? 0x7001 : nil)
            try bus.writeWord(0x4848 | number, at: 0x1000)
            try bus.writeLong(0x2000, at: 16)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 7] = 0x8000
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x2000)
            #expect(cpu[data: 0] == 0)
            #expect(cpu[address: 7] == 0x7FF8)
            #expect(try bus.memory.readLong(at: 0x7FFA) == 0x1000)
            #expect(try bus.memory.readWord(at: 0x7FFE) == 16)
            #expect(bus.acknowledgements == [UInt8(number)])
        }
    }
}