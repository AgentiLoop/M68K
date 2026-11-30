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
    #expect(FP.compare(.infinity(false), .infinity(false), flags: &flags) == 0x0400_0000)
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

@Test func mc68040FPUDenormalAndUnnormalOperands() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    // FMOVE.X (A7)+,FP1 of a 64-bit integer stored as an unnormal with exponent $403E.
    var (cpu, bus) = try arithmeticCPU([0xF21F, 0x4880])
    cpu.statusRegister = 0x2700; cpu[address: 7] = 0x3000
    try bus.writeLong(0x403E_403E, at: 0x3000)
    try bus.writeLong(0, at: 0x3004)
    try bus.writeLong(0x00A4_85EA, at: 0x3008)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1] == .integer(0x00A4_85EA))
    #expect(cpu.floatingPointStatus == 0 && cpu[address: 7] == 0x300C && cpu.programCounter == 0x1004)

    var flags: UInt32 = 0
    let unnormalSeven = FP(exponent: 0x403E, significand: 7)
    #expect(FP.compare(unnormalSeven, .integer(7), flags: &flags) == 0x0400_0000)
    #expect(FP.compare(unnormalSeven, .integer(8), flags: &flags) == 0x0800_0000)
    #expect(try FP.calculate(0x23, source: unnormalSeven, destination: .integer(3), precision: 64, mode: 0, flags: &flags) == .integer(21))
    #expect(try FP.calculate(0x20, source: unnormalSeven, destination: .integer(21), precision: 64, mode: 0, flags: &flags) == .integer(3))
    #expect(try FP.calculate(0, source: FP(exponent: 0xC03E, significand: 0), destination: .zero(false), precision: 64, mode: 0, flags: &flags) == .zero(true))

    let denormal = FP(exponent: 0, significand: 0x4000_0000_0000_0000) // 2^-16384
    let sum = try FP.calculate(0x22, source: denormal, destination: denormal, precision: 64, mode: 0, flags: &flags)
    #expect(sum == FP(exponent: 0, significand: 0x8000_0000_0000_0000) && flags == 0)
    #expect(try FP.calculate(0x23, source: .integer(4), destination: denormal, precision: 64, mode: 0, flags: &flags)
            == FP(exponent: 1, significand: 0x8000_0000_0000_0000))
    #expect(flags == 0)
}

@Test func mc68040FPUUnderflowDenormalizesResults() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    let half = FP(exponent: 0x3FFE, significand: 0x8000_0000_0000_0000)
    var flags: UInt32 = 0
    let smallestNormal = FP(exponent: 0, significand: 0x8000_0000_0000_0000)
    let exact = try FP.calculate(0x23, source: half, destination: smallestNormal, precision: 64, mode: 0, flags: &flags)
    #expect(exact == FP(exponent: 0, significand: 0x4000_0000_0000_0000) && flags == 0x0800)
    flags = 0
    let smallest = FP(exponent: 0x8000, significand: 1)
    let lost = try FP.calculate(0x23, source: half, destination: smallest, precision: 64, mode: 0, flags: &flags)
    #expect(lost == .zero(true) && flags == 0x0A28)
    flags = 0
    let kept = try FP.calculate(0x23, source: half, destination: smallest, precision: 64, mode: 2, flags: &flags)
    #expect(kept == smallest && flags == 0x0A28)
    // FSMOVE FP0,FP0 of 2^-127: a single-precision denormal at the $3F81 threshold.
    var (cpu, bus) = try arithmeticCPU([0xF200, 0x0040])
    cpu.floatingPointRegisters[0] = FP(exponent: 0x3F80, significand: 0x8000_0000_0000_0000)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == FP(exponent: 0x3F81, significand: 0x4000_0000_0000_0000))
    #expect(cpu.floatingPointStatus == 0x0800)
}

@Test func mc68040FPUConditionalBranches() throws {
    guard #available(macOS 15.0, *) else { return }
    // Truth of predicates 0–15 for the codes: greater, equal, less, unordered.
    let expected: [UInt32: UInt16] = [0: 0xCCCC, 0x0400_0000: 0xAAAA, 0x0800_0000: 0xF0F0, 0x0100_0000: 0xFF00]
    for (codes, mask) in expected {
        for predicate in 0..<32 {
            var (cpu, bus) = try arithmeticCPU([0xF280 | UInt16(predicate), 0x0010])
            cpu.floatingPointStatus = codes
            try cpu.step(memory: &bus)
            let taken = mask >> (predicate & 15) & 1 != 0
            #expect(cpu.programCounter == (taken ? 0x1012 : 0x1004), "predicate \(predicate) codes \(codes)")
            let unordered = codes == 0x0100_0000 && predicate >= 16
            #expect(cpu.floatingPointStatus == codes | (unordered ? 0x8080 : 0))
        }
    }
    // FBNE.L backwards; FNOP; BSUN enabled stops without changing state.
    var (cpu, bus) = try arithmeticCPU([0xF2CE, 0xFFFF, 0xFFF0])
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x0FF2)
    (cpu, bus) = try arithmeticCPU([0xF280, 0x0000])
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1004)
    (cpu, bus) = try arithmeticCPU([0xF292, 0x0010])
    cpu.floatingPointStatus = 0x0100_0000; cpu.floatingPointControl = 0x8000
    let original = cpu
    #expect(throws: MC68040.FPUError.enabledException(0x8080)) { try cpu.step(memory: &bus) }
    #expect(cpu == original)
    (cpu, bus) = try arithmeticCPU([0xF2A0, 0x0010]) // predicates above 31 are not FBcc
    #expect(throws: CPUError.unsupportedInstruction(opcode: 0xF2A0, address: 0x1000)) { try cpu.step(memory: &bus) }
}

@Test func mc68040FPUIntegerRounding() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    let twoAndHalf = FP(exponent: 0x4000, significand: 0xA000_0000_0000_0000)
    let minusTwoAndHalf = FP(exponent: 0xC000, significand: 0xA000_0000_0000_0000)
    for (mode, positive, negative): (Int, Int32, Int32) in [(0, 2, -2), (1, 2, -2), (2, 2, -3), (3, 3, -2)] {
        var flags: UInt32 = 0
        #expect(FP.integral(twoAndHalf, mode: mode, flags: &flags) == .integer(positive) && flags == 0x0208)
        flags = 0
        #expect(FP.integral(minusTwoAndHalf, mode: mode, flags: &flags) == .integer(negative) && flags == 0x0208)
    }
    var flags: UInt32 = 0
    #expect(FP.integral(.integer(-7), mode: 0, flags: &flags) == .integer(-7) && flags == 0)
    let tiny = FP(exponent: 0x8001, significand: 0x8000_0000_0000_0000)
    #expect(FP.integral(tiny, mode: 2, flags: &flags) == .integer(-1) && flags == 0x0208)
    #expect(FP.integral(tiny, mode: 0, flags: &flags) == .zero(true))
    let huge = FP(exponent: 0x4050, significand: 0x8000_0000_0000_0001)
    #expect(FP.integral(huge, mode: 0, flags: &flags) == huge)
    // FINTRZ.X (A7),FP0 then FINT FP1,FP2 rounding toward plus infinity.
    var (cpu, bus) = try arithmeticCPU([0xF217, 0x4803, 0xF200, 0x0501])
    cpu.statusRegister = 0x2700; cpu[address: 7] = 0x3000; cpu.floatingPointControl = 0x30
    try bus.writeLong(0xC000_0000, at: 0x3000); try bus.writeLong(0xE000_0000, at: 0x3004); try bus.writeLong(0, at: 0x3008)
    cpu.floatingPointRegisters[1] = twoAndHalf
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == .integer(-3) && cpu.floatingPointStatus == 0x0800_0208)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[2] == .integer(3) && cpu.floatingPointStatus == 0x0208)
}

@Test func mc68040FPUStoreFormats() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    // FMOVE.L FP0,D0; FMOVE.W FP0,(A0); FMOVE.B FP0,D1; FMOVE.S FP0,D2; FMOVE.D FP0,(A1).
    var (cpu, bus) = try arithmeticCPU([0xF200, 0x6000, 0xF210, 0x7000, 0xF201, 0x7800, 0xF202, 0x6400, 0xF211, 0x7400])
    cpu.statusRegister = 0x2710; cpu[address: 0] = 0x2000; cpu[address: 1] = 0x2010
    cpu[data: 1] = 0x1234_5678
    cpu.floatingPointRegisters[0] = FP(exponent: 0xC000, significand: 0xA000_0000_0000_0000) // -2.5
    cpu.floatingPointStatus = 0x0800_0000
    try cpu.step(memory: &bus)
    #expect(cpu[data: 0] == 0xFFFF_FFFE && cpu.floatingPointStatus == 0x0800_0208 && cpu.statusRegister == 0x2710)
    try cpu.step(memory: &bus)
    #expect(try bus.readWord(at: 0x2000) == 0xFFFE)
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 0x1234_56FE)
    try cpu.step(memory: &bus)
    #expect(cpu[data: 2] == 0xC020_0000 && cpu.floatingPointStatus == 0x0800_0008)
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x2010) == 0xC004_0000 && bus.readLong(at: 0x2014) == 0)
    #expect(cpu.programCounter == 0x1014 && cpu.floatingPointInstructionAddress == 0x1010)

    var flags: UInt32 = 0
    #expect(FP.integer(-32768).integerBits(16, mode: 0, flags: &flags) == 0x8000 && flags == 0)
    #expect(FP.integer(32768).integerBits(16, mode: 0, flags: &flags) == 0x7FFF && flags == 0x2080)
    flags = 0
    #expect(FP.integer(-32769).integerBits(16, mode: 0, flags: &flags) == 0x8000 && flags == 0x2080)
    flags = 0
    #expect(FP.infinity(true).integerBits(32, mode: 0, flags: &flags) == 0x8000_0000 && flags == 0x2080)
    flags = 0
    #expect(FP(exponent: 0x7FFF, significand: 0xC123_4567_89AB_CDEF).integerBits(32, mode: 0, flags: &flags) == 0xC123_4567)
    #expect(flags == 0x2080)
    flags = 0
    #expect(FP(exponent: 0x401E, significand: 0xFFFF_FFFF_0000_0000).integerBits(32, mode: 0, flags: &flags) == 0x7FFF_FFFF)

    flags = 0
    let third = try FP.calculate(0x20, source: .integer(3), destination: .integer(1), precision: 64, mode: 0, flags: &flags)
    flags = 0
    #expect(third.binaryBits(double: true, mode: 0, flags: &flags) == 0x3FD5_5555_5555_5555 && flags == 0x0208)
    #expect(third.binaryBits(double: false, mode: 0, flags: &flags) == 0x3EAA_AAAB)
    flags = 0
    #expect(FP(exponent: 0x3F6A, significand: 0x8000_0000_0000_0000).binaryBits(double: false, mode: 0, flags: &flags) == 1)
    #expect(flags == 0x0800) // 2^-149, the smallest single denormal, exactly
    flags = 0
    #expect(FP(exponent: 0x3F69, significand: 0xC000_0000_0000_0000).binaryBits(double: false, mode: 0, flags: &flags) == 1)
    #expect(flags == 0x0A28)
    flags = 0
    #expect(FP(exponent: 0x4080, significand: 0x8000_0000_0000_0000).binaryBits(double: false, mode: 0, flags: &flags) == 0x7F80_0000)
    #expect(flags == 0x1248)
    flags = 0
    #expect(FP(exponent: 0xFFFF, significand: 0x8000_0000_0000_0800).binaryBits(double: true, mode: 0, flags: &flags) == 0xFFF8_0000_0000_0001)
    #expect(flags == 0x4080)
    #expect(FP.zero(true).binaryBits(double: false, mode: 0, flags: &flags) == 0x8000_0000)
}
