import Testing
@testable import M68K

private func fpuMachine(_ words: [UInt16]) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in words.enumerated() { try bus.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x4000
    return (cpu, bus)
}

@Test func mc68040FPUNullSaveRestore() throws {
    var (cpu, bus) = try fpuMachine([0xF327, 0xF35F]) // FSAVE -(A7); FRESTORE (A7)+
    cpu.statusRegister = 0x2715
    try cpu.step(memory: &bus)
    #expect(cpu[address: 7] == 0x3FFC && cpu.programCounter == 0x1002)
    #expect(try bus.readLong(at: 0x3FFC) == 0)
    cpu.floatingPointControl = 0x1230
    cpu.floatingPointStatus = 0x0100_0000
    cpu.floatingPointInstructionAddress = 0xABCDEF
    cpu.floatingPointRegisters[3] = .init(exponent: 0x3FFF, significand: 0x8000_0000_0000_0000)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 7] == 0x4000 && cpu.programCounter == 0x1004)
    #expect(cpu.statusRegister == 0x2715 && cpu.floatingPointNull)
    #expect(cpu.floatingPointControl == 0 && cpu.floatingPointStatus == 0 && cpu.floatingPointInstructionAddress == 0)
    #expect(cpu.floatingPointRegisters.allSatisfy { $0 == MC68040.FPRegister() })
}

@Test func mc68040FPUIdleAndPrivilege() throws {
    var (cpu, bus) = try fpuMachine([0xF350, 0xF327]) // FRESTORE (A0); FSAVE -(A7)
    cpu[address: 0] = 0x2000
    try bus.writeLong(0x4100_0000, at: 0x2000)
    cpu.floatingPointControl = 0x30
    try cpu.step(memory: &bus)
    #expect(!cpu.floatingPointNull && cpu.floatingPointControl == 0x30)
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x3FFC) == 0x4100_0000)
    for opcode: UInt16 in [0xF327, 0xF35F] {
        (cpu, bus) = try fpuMachine([opcode])
        cpu.statusRegister = 0
        cpu.userStackPointer = 0x3000
        try bus.writeLong(0x5000, at: 8 * 4)
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x5000 && cpu.userStackPointer == 0x3000)
        #expect(cpu.interruptStackPointer == 0x3FF8)
        #expect(try bus.readLong(at: 0x3FFA) == 0x1000)
    }
}

@Test func mc68040FPUInvalidRestoreFrame() throws {
    var (cpu, bus) = try fpuMachine([0xF35F])
    try bus.writeLong(0xDEAD_0000, at: 0x4000)
    try bus.writeLong(0x5000, at: 14 * 4)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x5000 && cpu[address: 7] == 0x3FF8)
    #expect(try bus.readWord(at: 0x3FFE) == 14 * 4)
    #expect(try bus.readLong(at: 0x3FFA) == 0x1000)
}
