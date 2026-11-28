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

@Test func mc68040FPUControlTransfers() throws {
    // FPCR/FPSR/FPIAR -> -(A7), then (A7)+ -> control registers.
    var (cpu, bus) = try fpuMachine([0xF227, 0xBC00, 0xF21F, 0x9C00, 0xF200, 0x9000, 0xF201, 0xB000])
    cpu.floatingPointControl = 0x30
    cpu.floatingPointStatus = 0x0180_0010
    cpu.floatingPointInstructionAddress = 0x12345678
    try cpu.step(memory: &bus)
    #expect(cpu[address: 7] == 0x3FF4 && !cpu.floatingPointNull)
    #expect(try bus.readLong(at: 0x3FF4) == 0x30)
    #expect(try bus.readLong(at: 0x3FF8) == 0x0180_0010)
    #expect(try bus.readLong(at: 0x3FFC) == 0x12345678)
    cpu.floatingPointControl = 0; cpu.floatingPointStatus = 0; cpu.floatingPointInstructionAddress = 0
    try cpu.step(memory: &bus)
    #expect(cpu[address: 7] == 0x4000 && cpu.floatingPointControl == 0x30)
    #expect(cpu.floatingPointStatus == 0x0180_0010 && cpu.floatingPointInstructionAddress == 0x12345678)
    cpu[data: 0] = 0x10
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 0x10 && cpu.floatingPointControl == 0x10)
}

@Test func mc68040FPUExtendedContextRoundTrip() throws {
    // Static predecrement FP0/FP3/FP7, postincrement restore, dynamic list store.
    var (cpu, bus) = try fpuMachine([0xF227, 0xE089, 0xF21F, 0xD091, 0xF210, 0xF820])
    let initial = (0..<8).map { MC68040.FPRegister(exponent: UInt16(0x4000 + $0), significand: 0x8000_0000_0000_0001 + UInt64($0)) }
    cpu.floatingPointRegisters = initial
    cpu.floatingPointStatus = 0x0100_0010
    try cpu.step(memory: &bus)
    #expect(cpu[address: 7] == 0x3FDC)
    #expect(try bus.readLong(at: 0x3FDC) == 0x4000_0000)
    #expect(try bus.readLong(at: 0x3FE8) == 0x4003_0000)
    #expect(try bus.readLong(at: 0x3FF4) == 0x4007_0000)
    cpu.floatingPointRegisters = [MC68040.FPRegister](repeating: .init(), count: 8)
    try cpu.step(memory: &bus)
    for index in [0, 3, 7] { #expect(cpu.floatingPointRegisters[index] == initial[index]) }
    #expect(cpu.floatingPointRegisters[1] == .init() && cpu[address: 7] == 0x4000)
    cpu[address: 0] = 0x2000; cpu[data: 2] = 0x91
    try cpu.step(memory: &bus)
    #expect(Array(bus.ram[0x2000..<0x2024]) == Array(bus.ram[0x3FDC..<0x4000]))
    #expect(cpu.floatingPointStatus == 0x0100_0010)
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
