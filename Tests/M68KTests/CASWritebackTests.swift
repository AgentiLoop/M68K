import Testing
@testable import M68K

private struct CASWrite: Equatable {
    let address: UInt32
    let value: UInt32
    let size: Int
}

private struct CASBus: M68KBus {
    var memory = TestBus()
    var writes: [CASWrite] = []
    var failingAddress: UInt32?
    enum Fault: Error { case write }

    mutating func readByte(at address: UInt32) throws -> UInt8 { try memory.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try memory.readWord(at: address) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try memory.readLong(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        writes.append(CASWrite(address: address, value: UInt32(value), size: 1))
        if failingAddress == address { throw Fault.write }
        try memory.writeByte(value, at: address)
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        writes.append(CASWrite(address: address, value: UInt32(value), size: 2))
        if failingAddress == address { throw Fault.write }
        try memory.writeWord(value, at: address)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        writes.append(CASWrite(address: address, value: value, size: 4))
        if failingAddress == address { throw Fault.write }
        try memory.writeLong(value, at: address)
    }
}

// MC68040UM 7.4.2, p. 7-26: failed CAS writes back its read operand;
// failed CAS2 writes back the second operand read. Earlier CPUs do neither.
@Test func casFailureWritebackByModelAndSize() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for (opcode, size, mask): (UInt16, Int, UInt32) in [(0x0AD0, 1, 0xFF), (0x0CD0, 2, 0xFFFF), (0x0ED0, 4, .max)] {
            for matches in [false, true] {
                var bus = CASBus()
                try bus.memory.writeWord(opcode, at: 0x1000) // CAS D0,D1,(A0)
                try bus.memory.writeWord(0x0040, at: 0x1002)
                try bus.memory.writeLong(0x12345678, at: 0x3000)
                let original: UInt32 = size == 1 ? 0x12 : size == 2 ? 0x1234 : 0x12345678
                var cpu = MC68040(model: model, floatingPointUnit: .none)
                cpu.programCounter = 0x1000
                cpu.statusRegister = 0x2710
                cpu[address: 0] = 0x3000
                cpu[data: 0] = matches ? original : 0xABCD0000
                cpu[data: 1] = 0x98765432
                try cpu.step(memory: &bus)
                let expected = matches ? [CASWrite(address: 0x3000, value: 0x98765432 & mask, size: size)]
                    : model == .mc68040 ? [CASWrite(address: 0x3000, value: original, size: size)] : []
                #expect(bus.writes == expected)
                #expect(cpu[data: 0] == (matches ? original : (0xABCD0000 & ~mask) | original))
                #expect(cpu.statusRegister & 0x14 == (matches ? 0x14 : 0x10))
                #expect(cpu.programCounter == 0x1004)
                #expect(cpu[address: 0] == 0x3000)
            }
        }
    }
}

@Test func cas2FailureWritebackByModelAndComparison() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for size in [2, 4] {
            for matchBits in 0..<4 {
                var bus = CASBus()
                try bus.memory.writeWord(size == 2 ? 0x0CFC : 0x0EFC, at: 0x1000)
                try bus.memory.writeWord(0x8080, at: 0x1002) // D0,D2,(A0)
                try bus.memory.writeWord(0x90C1, at: 0x1004) // D1,D3,(A1)
                try bus.memory.writeLong(0x00110011, at: 0x3000)
                try bus.memory.writeLong(0x00220022, at: 0x4000)
                let first: UInt32 = size == 2 ? 0x11 : 0x00110011
                let second: UInt32 = size == 2 ? 0x22 : 0x00220022
                var cpu = MC68040(model: model, floatingPointUnit: .none)
                cpu.programCounter = 0x1000
                cpu.statusRegister = 0x2710
                cpu[address: 0] = 0x3000
                cpu[address: 1] = 0x4000
                cpu[data: 0] = matchBits & 1 != 0 ? first : 0
                cpu[data: 1] = matchBits & 2 != 0 ? second : 0
                cpu[data: 2] = 0x33
                cpu[data: 3] = 0x44
                try cpu.step(memory: &bus)
                let expected = matchBits == 3
                    ? [CASWrite(address: 0x3000, value: 0x33, size: size), CASWrite(address: 0x4000, value: 0x44, size: size)]
                    : model == .mc68040 ? [CASWrite(address: 0x4000, value: second, size: size)] : []
                #expect(bus.writes == expected)
                #expect(cpu[data: 0] == first && cpu[data: 1] == second)
                #expect(cpu.statusRegister & 0x14 == (matchBits == 3 ? 0x14 : 0x10))
                #expect(cpu.programCounter == 0x1006)
            }
        }
    }
}

@Test func casFailureWritebackHostFaultRollsBackCPU() throws {
    for paired in [false, true] {
        var bus = CASBus()
        try bus.memory.writeWord(paired ? 0x0EFC : 0x0ED0, at: 0x1000)
        try bus.memory.writeWord(paired ? 0x8080 : 0x0040, at: 0x1002)
        try bus.memory.writeWord(0x90C1, at: 0x1004)
        try bus.memory.writeLong(0x11, at: 0x3000)
        try bus.memory.writeLong(0x22, at: 0x4000)
        var cpu = MC68040()
        cpu.programCounter = 0x1000
        cpu[address: 0] = 0x3000
        cpu[address: 1] = 0x4000
        bus.failingAddress = paired ? 0x4000 : 0x3000
        let before = cpu
        #expect(throws: CASBus.Fault.self) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.writes == [CASWrite(address: paired ? 0x4000 : 0x3000, value: paired ? 0x22 : 0x11, size: 4)])
    }
}
