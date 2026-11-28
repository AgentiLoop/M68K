import Testing
@testable import M68K

private func arithmeticCPU(_ words: [UInt16]) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in words.enumerated() { try bus.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x4000
    return (cpu, bus)
}

@Test func mc68040FPUArithmeticInstructions() throws {
    guard #available(macOS 15.0, *) else { return }
    // FMOVE.L #7,FP0; FADD.L #5,FP0; FMUL.L #3,FP0; FDIV.L #4,FP0; FSUB.L #2,FP0.
    var (cpu, bus) = try arithmeticCPU([
        0xF23C, 0x4000, 0, 7, 0xF23C, 0x4022, 0, 5, 0xF23C, 0x4023, 0, 3,
        0xF23C, 0x4020, 0, 4, 0xF23C, 0x4028, 0, 2,
        0xF200, 0x009A, // FNEG FP0,FP1
        0xF200, 0x0518, // FABS FP1,FP2
        0xF200, 0x0838, // FCMP FP2,FP0
        0xF200, 0x043A, // FTST FP1
        0xF210, 0x6900 // FMOVE.X FP2,(A0)
    ])
    cpu.statusRegister = 0x2715; cpu[address: 0] = 0x2000
    for expected: Int32 in [7, 12, 36, 9, 7] {
        try cpu.step(memory: &bus)
        #expect(cpu.floatingPointRegisters[0] == .integer(expected))
        #expect(cpu.floatingPointStatus == 0 && cpu.statusRegister == 0x2715)
    }
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1] == .integer(-7))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[2] == .integer(7))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointStatus == 0x0400_0000)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointStatus == 0x0800_0000 && cpu.floatingPointInstructionAddress == 0x1034)
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x2000) == 0x4001_0000)
    #expect(try bus.readLong(at: 0x2004) == 0xE000_0000)
    #expect(try bus.readLong(at: 0x2008) == 0)
}

@Test func mc68040FPURoundingAndPrecision() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    let one = FP.integer(1)
    let halfULP = FP(exponent: 0x3FBF, significand: 0x8000_0000_0000_0000) // 2^-64
    for mode in 0..<4 {
        var flags: UInt32 = 0
        let result = try FP.calculate(0x22, source: halfULP, destination: one, precision: 64, mode: mode, flags: &flags)
        #expect(result.exponent == 0x3FFF)
        #expect(result.significand == UInt64(0x8000_0000_0000_0000) + (mode == 3 ? 1 : 0))
        #expect(flags == 0x0208)
    }
    var flags: UInt32 = 0
    let odd = FP(exponent: 0x3FFF, significand: 0x8000_0000_0000_0001)
    let even = try FP.calculate(0x22, source: halfULP, destination: odd, precision: 64, mode: 0, flags: &flags)
    #expect(even.significand == 0x8000_0000_0000_0002)
    flags = 0
    let difference = try FP.calculate(0x28, source: one, destination: odd, precision: 64, mode: 0, flags: &flags)
    #expect(difference == FP(exponent: 0x3FC0, significand: 0x8000_0000_0000_0000))
    #expect(flags == 0)
    for (operation, bits): (UInt16, Int) in [(0x0040, 24), (0x0044, 53)] {
        var (cpu, bus) = try arithmeticCPU([0xF200, operation])
        cpu.floatingPointRegisters[0] = odd
        cpu.floatingPointControl = 0x30 // round toward positive infinity
        try cpu.step(memory: &bus)
        #expect(cpu.floatingPointRegisters[0].significand == one.significand + (1 << (64 - bits)))
        #expect(cpu.floatingPointStatus == 0x0208)
    }
    flags = 0
    let third = try FP.calculate(0x20, source: .integer(3), destination: one, precision: 64, mode: 0, flags: &flags)
    #expect(third == FP(exponent: 0x3FFD, significand: 0xAAAA_AAAA_AAAA_AAAB))
    #expect(flags == 0x0208)
}

@Test func mc68040FPUSpecialValuesAndExplicitStops() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    var flags: UInt32 = 0
    let infinity = try FP.calculate(0x20, source: .zero(false), destination: .integer(1), precision: 64, mode: 0, flags: &flags)
    #expect(infinity.isInfinite && flags == 0x0410)
    flags = 0
    let invalid = try FP.calculate(0x23, source: .zero(false), destination: infinity, precision: 64, mode: 0, flags: &flags)
    #expect(invalid.isNaN && flags == 0x2080)
    flags = 0
    let signaling = FP(exponent: 0x7FFF, significand: 0x8000_0000_0000_0001)
    let quiet = try FP.calculate(0, source: signaling, destination: .zero(false), precision: 64, mode: 0, flags: &flags)
    #expect(quiet.significand == 0xC000_0000_0000_0001 && flags == 0x4080)
    #expect(try FP.compare(.infinity(false), .infinity(false), flags: &flags) == 0x0400_0000)
    flags = 0
    let zero = try FP.calculate(0x28, source: .integer(1), destination: .integer(1), precision: 64, mode: 2, flags: &flags)
    #expect(zero.isZero && zero.negative)
    var (cpu, bus) = try arithmeticCPU([0xF200, 0x0420])
    cpu.floatingPointRegisters[0] = .integer(1); cpu.floatingPointRegisters[1] = .zero(false)
    cpu.floatingPointControl = 0x0400
    let original = cpu
    #expect(throws: MC68040.FPUError.enabledException(0x0410)) { try cpu.step(memory: &bus) }
    #expect(cpu == original)
    (cpu, bus) = try arithmeticCPU([0xF200, 0x0004]) // FSQRT is not silently treated as FMOVE.
    #expect(throws: CPUError.unsupportedInstruction(opcode: 0xF200, address: 0x1000)) { try cpu.step(memory: &bus) }
}

@Test func mc68040FPUSourceFormats() throws {
    guard #available(macOS 15.0, *) else { return }
    var (cpu, bus) = try arithmeticCPU([
        0xF23C, 0x4400, 0x3FC0, 0, // FMOVE.S #1.5,FP0
        0xF23C, 0x5480, 0xC004, 0, 0, 0, // FMOVE.D #-2.5,FP1
        0xF23C, 0x4900, 0x3FFF, 0xABCD, 0x8000, 0, 0, 1, // extended bit below Double precision
        0xF200, 0x5980, // FMOVE.B D0,FP3
        0xF23C, 0x5200, 0xFFFE // FMOVE.W #-2,FP4
    ])
    cpu[data: 0] = 0xFFFFFF80
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == .init(exponent: 0x3FFF, significand: 0xC000_0000_0000_0000))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1] == .init(exponent: 0xC000, significand: 0xA000_0000_0000_0000))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[2] == .init(exponent: 0x3FFF, significand: 0x8000_0000_0000_0001))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[3] == .integer(-128))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[4] == .integer(-2))
    #expect(cpu.programCounter == 0x102E)
}
