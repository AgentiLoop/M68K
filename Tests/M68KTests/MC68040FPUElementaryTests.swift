import Testing
@testable import M68K

private func elementaryCPU(_ words: [UInt16]) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in words.enumerated() { try bus.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x4000
    cpu.statusRegister = 0x2700
    return (cpu, bus)
}

/// The correctly rounded reference for an operation at extended precision, round to nearest.
private func reference(_ operation: Int, _ argument: MC68040.FPRegister) -> MC68040.FPRegister? {
    elementaryVectors.first {
        $0.0 == operation && $0.1 == argument.exponent && $0.2 == argument.significand && $0.3 == 64 && $0.4 == 0
    }.map { .init(exponent: $0.5, significand: $0.6) }
}

@Test func mc68040FPUElementaryFunctionsMatchReference() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    #expect(elementaryVectors.count > 400)
    for (operation, exponent, significand, precision, mode, expectedExponent, expectedSignificand) in elementaryVectors {
        var flags: UInt32 = 0
        let result = FP.elementary(operation, FP(exponent: exponent, significand: significand),
                                   precision: precision, mode: mode, flags: &flags)
        let label = "operation \(String(operation, radix: 16)) of \(String(exponent, radix: 16)):\(String(significand, radix: 16)) at \(precision)/\(mode)"
        #expect(result == FP(exponent: expectedExponent, significand: expectedSignificand),
                "\(label) gave \(String(result.exponent, radix: 16)):\(String(result.significand, radix: 16))")
        // Inexact, without an operand error, division by zero or signalling NaN. The one
        // exact case in the table is 2^3.
        let exact = operation == 0x11 && exponent == 0x4000 && significand == 0xC000_0000_0000_0000
        #expect(flags & 0xE700 == (exact ? 0 : 0x0200), "\(label) flags \(String(flags, radix: 16))")
    }
}

@Test func mc68040FPUElementaryConstants() throws {
    guard #available(macOS 15.0, *) else { return }
    // The literals agree with values recomputed from series, to within the working error.
    func agrees(_ a: WideFloat, _ b: WideFloat) -> Bool {
        let difference = a - b
        return difference.isZero || difference.exponent < a.exponent - 118
    }
    #expect(agrees(WideFloat.ln2, WideFloat.atanhSeries(WideFloat.one / WideFloat(3)).scaled(by: 1)))
    #expect(agrees(WideFloat.ln10, WideFloat.ln(WideFloat(10))))
    #expect(agrees(WideFloat.pi, WideFloat.atan(WideFloat.one).scaled(by: 2)))
    #expect(agrees(WideFloat.sqrt2, WideFloat.two.squareRoot))
    #expect(agrees(WideFloat.halfPi, BigFixed.leading(BigFixed.halfPiShort).scaled(by: -512)))
    // The long π/2 begins with the short one.
    #expect(Array(BigFixed.halfPiLong.suffix(8)) == Array(BigFixed.halfPiShort.suffix(8)))
}

@Test func mc68040FPUElementarySpecialValues() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    func run(_ operation: Int, _ source: FP, mode: Int = 0) -> (FP, UInt32) {
        var flags: UInt32 = 0
        let result = FP.elementary(operation, source, precision: 64, mode: mode, flags: &flags)
        return (result, flags)
    }
    let halfPi = FP(exponent: 0x3FFF, significand: 0xC90F_DAA2_2168_C235), pi = FP(exponent: 0x4000, significand: 0xC90F_DAA2_2168_C235)
    let one = FP.integer(1), minusOne = FP.integer(-1), inexact: UInt32 = 0x0208, operandError: UInt32 = 0x2080, divideByZero: UInt32 = 0x0410

    // Signed zeros pass through the odd functions; the even ones give exactly one.
    for operation in [0x0E, 0x0F, 0x0A, 0x0C, 0x02, 0x09, 0x0D, 0x08, 0x06] {
        #expect(run(operation, .zero(false)) == (.zero(false), 0) && run(operation, .zero(true)) == (.zero(true), 0))
    }
    for operation in [0x1D, 0x19, 0x10, 0x11, 0x12] { #expect(run(operation, .zero(true)) == (one, 0)) }
    // Infinities.
    for operation in [0x0E, 0x0F, 0x1D, 0x0C, 0x1C, 0x0D] {
        let (result, flags) = run(operation, .infinity(false))
        #expect(result.isNaN && flags == operandError)
    }
    #expect(run(0x0A, .infinity(true)) == (FP(exponent: 0xBFFF, significand: halfPi.significand), inexact))
    #expect(run(0x02, .infinity(true)) == (.infinity(true), 0) && run(0x19, .infinity(true)) == (.infinity(false), 0))
    #expect(run(0x09, .infinity(true)) == (minusOne, 0))
    for operation in [0x10, 0x11, 0x12] {
        #expect(run(operation, .infinity(true)) == (.zero(false), 0) && run(operation, .infinity(false)) == (.infinity(false), 0))
    }
    #expect(run(0x08, .infinity(true)) == (minusOne, 0))
    #expect(run(0x14, .infinity(false)) == (.infinity(false), 0) && run(0x06, .infinity(false)) == (.infinity(false), 0))
    #expect(run(0x06, .infinity(true)).1 == operandError)
    // Domain edges.
    #expect(run(0x0C, one) == (halfPi, inexact) && run(0x0C, .integer(2)).1 == operandError)
    #expect(run(0x1C, one) == (.zero(false), 0) && run(0x1C, minusOne) == (pi, inexact) && run(0x1C, .integer(-3)).1 == operandError)
    #expect(run(0x0D, one) == (.infinity(false), divideByZero) && run(0x0D, minusOne) == (.infinity(true), divideByZero))
    #expect(run(0x0D, .integer(2)).1 == operandError)
    for operation in [0x14, 0x15, 0x16] {
        #expect(run(operation, .zero(true)) == (.infinity(true), divideByZero) && run(operation, one) == (.zero(false), 0))
        #expect(run(operation, minusOne).1 == operandError)
    }
    #expect(run(0x06, minusOne) == (.infinity(true), divideByZero) && run(0x06, .integer(-2)).1 == operandError)
    // A signalling NaN is quieted and reported.
    let signalling = FP(exponent: 0x7FFF, significand: 0x8000_0000_0000_0001)
    #expect(run(0x0E, signalling) == (FP(exponent: 0x7FFF, significand: 0xC000_0000_0000_0001), 0x4080))

    // Exact powers and logarithms.
    #expect(run(0x11, .integer(10)) == (.integer(1024), 0) && run(0x11, .integer(-1)) == (FP(exponent: 0x3FFE, significand: 1 << 63), 0))
    #expect(run(0x11, .integer(-16400)) == (FP(exponent: 0, significand: 1 << 46), 0x0800))
    #expect(run(0x11, .integer(20000)) == (.infinity(false), 0x1248))
    #expect(run(0x12, .integer(2)) == (.integer(100), 0))
    let ten27 = FP.exactPowerOfTen(27), shift = ten27.leadingZeroBitCount
    let tenToThe27 = FP(exponent: UInt16(16383 + 127 - shift), significand: UInt64((ten27 << UInt128(shift)) >> 64))
    #expect(run(0x12, .integer(27)) == (tenToThe27, 0) && run(0x15, tenToThe27) == (.integer(27), 0))
    #expect(run(0x12, .integer(28)).1 == inexact)
    #expect(run(0x16, .integer(8)) == (.integer(3), 0) && run(0x16, FP(exponent: 0x3FFE, significand: 1 << 63)) == (minusOne, 0))
    #expect(run(0x16, FP(exponent: 0, significand: 1)) == (.integer(-16446), 0))
    #expect(run(0x15, .integer(1000)) == (.integer(3), 0))

    // Overflow and underflow of e^x.
    #expect(run(0x10, .integer(11357)) == (.infinity(false), 0x1248))
    #expect(run(0x10, .integer(11357), mode: 1) == (FP(exponent: 0x7FFE, significand: .max), 0x1248))
    #expect(run(0x10, .integer(-12000)) == (.zero(false), 0x0A28))
    #expect(run(0x10, .integer(-12000), mode: 3) == (FP(exponent: 0, significand: 1), 0x0A28))
    #expect(run(0x10, FP(exponent: 0xC050, significand: 1 << 63)) == (.zero(false), 0x0A28))
    #expect(run(0x19, .integer(20000)) == (.infinity(false), 0x1248) && run(0x02, .integer(-20000)) == (.infinity(true), 0x1248))

    // Directed rounding sees which side of a representable value the result lies on.
    let small = FP(exponent: 0x3F9B, significand: 1 << 63), below = FP(exponent: 0x3F9A, significand: .max)
    let above = FP(exponent: 0x3F9B, significand: 1 << 63 | 1)
    #expect(run(0x0E, small, mode: 1) == (below, inexact) && run(0x0E, small, mode: 3) == (small, inexact))
    #expect(run(0x0A, small, mode: 2) == (below, inexact) && run(0x0F, small, mode: 3) == (above, inexact))
    #expect(run(0x0F, small, mode: 1) == (small, inexact) && run(0x02, small, mode: 3) == (above, inexact))
    let negativeSmall = FP(exponent: 0xBF9B, significand: 1 << 63)
    #expect(run(0x08, negativeSmall, mode: 1) == (FP(exponent: 0xBF9A, significand: .max), inexact))
    #expect(run(0x08, negativeSmall, mode: 2) == (negativeSmall, inexact))
    #expect(run(0x09, .integer(40)) == (one, inexact))
    #expect(run(0x09, .integer(40), mode: 1) == (FP(exponent: 0x3FFE, significand: .max), inexact))
    #expect(run(0x1D, small, mode: 1) == (FP(exponent: 0x3FFE, significand: .max), inexact) && run(0x1D, small) == (one, inexact))
    #expect(run(0x10, small, mode: 3) == (FP(exponent: 0x3FFF, significand: 1 << 63 | 1), inexact))
}

@Test func mc68040FPUElementaryInstructions() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    let half = FP(exponent: 0x3FFE, significand: 1 << 63)
    // FSIN FP0,FP1; FSINCOS FP0,FP2:FP3; FSINCOS FP0,FP4:FP4; FETOX FP0,FP5 at double precision.
    var (cpu, bus) = try elementaryCPU([0xF200, 0x008E, 0xF200, 0x01B2, 0xF200, 0x0234, 0xF200, 0x0290])
    cpu.floatingPointRegisters[0] = half
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1] == reference(0x0E, half) && cpu.floatingPointStatus == 0x0208)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[3] == reference(0x0E, half) && cpu.floatingPointRegisters[2] == reference(0x1D, half))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[4] == reference(0x0E, half))
    cpu.floatingPointControl = 0x80
    try cpu.step(memory: &bus)
    let double = elementaryVectors.first { $0.0 == 0x10 && $0.1 == half.exponent && $0.2 == half.significand && $0.3 == 53 && $0.4 == 0 }!
    #expect(cpu.floatingPointRegisters[5] == FP(exponent: double.5, significand: double.6))
    #expect(cpu.programCounter == 0x1010 && cpu.floatingPointInstructionAddress == 0x100C)

    // FSINCOS of infinity: both NaN, OPERR; with the trap enabled nothing changes.
    (cpu, bus) = try elementaryCPU([0xF200, 0x00B2])
    cpu.floatingPointRegisters[0] = .infinity(false)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1].isNaN && cpu.floatingPointRegisters[2].isNaN && cpu.floatingPointStatus == 0x0100_2080)
    (cpu, bus) = try elementaryCPU([0xF200, 0x00B2])
    cpu.floatingPointRegisters[0] = .infinity(false); cpu.floatingPointControl = 0x2000
    let original = cpu
    #expect(throws: MC68040.FPUError.enabledException(0x2080)) { try cpu.step(memory: &bus) }
    #expect(cpu == original)

    // FLOG2.L #8,FP0 and FTENTOX.W #3,FP1 are exact.
    (cpu, bus) = try elementaryCPU([0xF23C, 0x4016, 0, 8, 0xF23C, 0x5092, 3])
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == .integer(3) && cpu.floatingPointRegisters[1] == .integer(1000))
    #expect(cpu.floatingPointStatus == 0)
}

@Test func mc68040FPUSingleRoundedMultiplyAndDivide() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    var flags: UInt32 = 0
    let nearOne = FP(exponent: 0x3FFF, significand: 1 << 63 | 1 << 33) // 1 + 2^-30
    #expect(try FP.calculate(0x27, source: nearOne, destination: nearOne, precision: 64, mode: 0, flags: &flags) == .integer(1))
    #expect(flags == 0x0208)
    flags = 0
    #expect(try FP.calculate(0x27, source: nearOne, destination: nearOne, precision: 64, mode: 3, flags: &flags)
            == FP(exponent: 0x3FFF, significand: 1 << 63 | 1 << 40))
    flags = 0
    // A single significand with the extended exponent range: no overflow at 2^16000.
    let large = FP(exponent: 0x3FFF + 8000, significand: 0xC000_0000_0000_0000)
    #expect(try FP.calculate(0x27, source: large, destination: large, precision: 24, mode: 0, flags: &flags)
            == FP(exponent: 0x3FFF + 16001, significand: 0x9000_0000_0000_0000) && flags == 0)
    #expect(try FP.calculate(0x24, source: .integer(3), destination: .integer(1), precision: 64, mode: 0, flags: &flags)
            == FP(exponent: 0x3FFD, significand: 0xAAAA_AB00_0000_0000) && flags == 0x0208)
    flags = 0
    #expect(try FP.calculate(0x24, source: .zero(false), destination: .integer(1), precision: 64, mode: 0, flags: &flags) == .infinity(false))
    #expect(flags == 0x0410)
    // FSGLDIV.L #3,FP0 leaves a single significand whatever the FPCR precision.
    var (cpu, bus) = try elementaryCPU([0xF23C, 0x4024, 0, 3])
    cpu.floatingPointRegisters[0] = .integer(1)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == FP(exponent: 0x3FFD, significand: 0xAAAA_AB00_0000_0000) && cpu.floatingPointStatus == 0x0208)
}

@Test func mc68040FPUDecrementBranchAndTrapOnCondition() throws {
    // FDBEQ D1,*-12: not equal, so D1.W counts down and the branch is taken from the displacement word.
    var (cpu, bus) = try elementaryCPU([0xF249, 0x0001, 0xFFF0])
    cpu[data: 1] = 0x0005_0002
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 0x0005_0001 && cpu.programCounter == 0x0FF4)
    // The count expires: fall through with −1.
    (cpu, bus) = try elementaryCPU([0xF249, 0x0001, 0xFFF0])
    cpu[data: 1] = 0x0005_0000
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 0x0005_FFFF && cpu.programCounter == 0x1006)
    // Equal: nothing counts.
    (cpu, bus) = try elementaryCPU([0xF249, 0x0001, 0xFFF0])
    cpu[data: 1] = 0x0005_0002; cpu.floatingPointStatus = 0x0400_0000
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 0x0005_0002 && cpu.programCounter == 0x1006)
    // A signalling predicate on unordered codes sets BSUN, and stops when BSUN is enabled.
    (cpu, bus) = try elementaryCPU([0xF249, 0x0014, 0x0010])
    cpu[data: 1] = 3; cpu.floatingPointStatus = 0x0100_0000
    try cpu.step(memory: &bus)
    #expect(cpu[data: 1] == 2 && cpu.programCounter == 0x1014 && cpu.floatingPointStatus == 0x0100_8080)

    // FTRAPT.W #$1234: vector 7 with a format $2 frame naming the next instruction and this one.
    (cpu, bus) = try elementaryCPU([0xF27A, 0x000F, 0x1234])
    try bus.writeLong(0x2000, at: 7 * 4)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == 0x3FF4)
    #expect(try bus.readWord(at: 0x3FF4) == 0x2700 && bus.readLong(at: 0x3FF6) == 0x1006)
    #expect(try bus.readWord(at: 0x3FFA) == 0x201C && bus.readLong(at: 0x3FFC) == 0x1000)
    // FTRAPF.L and FTRAPEQ without an operand do not trap on "greater than".
    (cpu, bus) = try elementaryCPU([0xF27B, 0x0000, 0x1234, 0x5678, 0xF27C, 0x0001])
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1008)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x100C && cpu[address: 7] == 0x4000)
    // FTRAPEQ traps once the codes say equal.
    (cpu, bus) = try elementaryCPU([0xF27C, 0x0001])
    try bus.writeLong(0x2000, at: 7 * 4)
    cpu.floatingPointStatus = 0x0400_0000
    try cpu.step(memory: &bus)
    #expect(try cpu.programCounter == 0x2000 && bus.readLong(at: 0x3FF6) == 0x1004)
}

@Test func mc68040FPUPackedDecimal() throws {
    guard #available(macOS 15.0, *) else { return }
    typealias FP = MC68040.FPRegister
    for (words, precision, mode, exponent, significand, expectedFlags) in packedInputVectors {
        var flags: UInt32 = 0
        let result = FP.packedDecimal(words, precision: precision, mode: mode, flags: &flags)
        #expect(result == FP(exponent: exponent, significand: significand) && flags == expectedFlags,
                "\(words.map { String($0, radix: 16) }) at \(precision)/\(mode) gave \(String(result.exponent, radix: 16)):\(String(result.significand, radix: 16)) flags \(String(flags, radix: 16))")
    }
    for (exponent, significand, kFactor, mode, expected, expectedFlags) in packedOutputVectors {
        var flags: UInt32 = 0
        let words = FP(exponent: exponent, significand: significand).packedDecimal(kFactor: kFactor, mode: mode, flags: &flags)
        #expect(words == expected && flags == expectedFlags,
                "\(String(exponent, radix: 16)):\(String(significand, radix: 16)) k \(kFactor) mode \(mode) gave \(words.map { String($0, radix: 16) }) flags \(String(flags, radix: 16))")
    }
    var flags: UInt32 = 0
    // Zeros, infinities and NaNs in both directions.
    #expect(FP.packedDecimal([0x8000_0000, 0, 0], precision: 64, mode: 0, flags: &flags) == .zero(true))
    #expect(FP.packedDecimal([0x0123_0000, 0, 0], precision: 64, mode: 0, flags: &flags) == .zero(false))
    #expect(FP.packedDecimal([0xFFFF_0000, 0, 0], precision: 64, mode: 0, flags: &flags) == .infinity(true))
    #expect(FP.packedDecimal([0x7FFF_0000, 0x4000_0000, 1], precision: 64, mode: 0, flags: &flags)
            == FP(exponent: 0x7FFF, significand: 0x4000_0000_0000_0001) && flags == 0)
    #expect(FP.packedDecimal([0x7FFF_0000, 0x0000_0000, 1], precision: 64, mode: 0, flags: &flags)
            == FP(exponent: 0x7FFF, significand: 0x4000_0000_0000_0001) && flags == 0x4080)
    flags = 0
    #expect(FP.zero(true).packedDecimal(kFactor: 5, mode: 0, flags: &flags) == [0x8000_0000, 0, 0])
    #expect(FP.infinity(true).packedDecimal(kFactor: 5, mode: 0, flags: &flags) == [0xFFFF_0000, 0, 0])
    #expect(FP(exponent: 0x7FFF, significand: 0xC000_0000_0000_0005).packedDecimal(kFactor: 5, mode: 0, flags: &flags)
            == [0x7FFF_0000, 0xC000_0000, 5] && flags == 0)

    // FMOVE.P (A0),FP0; FADD.P (A0),FP0; FMOVE.P FP0,(A1){#3}; FMOVE.P FP0,(A2){D2} with D2 = −1.
    var (cpu, bus) = try elementaryCPU([0xF210, 0x4C00, 0xF210, 0x4C22, 0xF211, 0x6C03, 0xF212, 0x7C20])
    cpu[address: 0] = 0x2000; cpu[address: 1] = 0x2010; cpu[address: 2] = 0x2020; cpu[data: 2] = 0xFFFF_FFFF
    try bus.writeLong(0x0001_0001, at: 0x2000) // 1.25E+1
    try bus.writeLong(0x2500_0000, at: 0x2004)
    try bus.writeLong(0, at: 0x2008)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == FP(exponent: 0x4002, significand: 0xC800_0000_0000_0000) && cpu.floatingPointStatus == 0)
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == .integer(25))
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x2010) == 0x0001_0002 && bus.readLong(at: 0x2014) == 0x5000_0000 && bus.readLong(at: 0x2018) == 0)
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x2020) == 0x0001_0002 && bus.readLong(at: 0x2024) == 0x5000_0000)
    #expect(cpu.programCounter == 0x1010 && cpu.floatingPointStatus == 0)
    // An inexact decimal sets INEX1; adding it at single precision also sets INEX2.
    (cpu, bus) = try elementaryCPU([0xF210, 0x4C00, 0xF210, 0x4C22])
    cpu[address: 0] = 0x2000
    try bus.writeLong(0x4001_0001, at: 0x2000) // 1.0E−1
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == FP(exponent: 0x3FFB, significand: 0xCCCC_CCCC_CCCC_CCCD) && cpu.floatingPointStatus == 0x0108)
    cpu.floatingPointControl = 0x40
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == FP(exponent: 0x3FFC, significand: 0xCCCC_CD00_0000_0000) && cpu.floatingPointStatus == 0x0308)
    // More than seventeen digits asked for: seventeen and OPERR.
    (cpu, bus) = try elementaryCPU([0xF211, 0x6C14])
    cpu[address: 1] = 0x2010; cpu.floatingPointRegisters[0] = .integer(2)
    try cpu.step(memory: &bus)
    #expect(try bus.readLong(at: 0x2010) == 0x0000_0002 && cpu.floatingPointStatus == 0x2080)
}
