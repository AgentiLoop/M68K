// Integer-only extended arithmetic: no host Double rounding of the 64-bit significand.
// Motorola M68000PRM section 3.6 and MC68040UM section 9.
extension MC68040.FPRegister {
    var negative: Bool { exponent & 0x8000 != 0 }
    var biasedExponent: Int { Int(exponent & 0x7FFF) }
    var isNaN: Bool { biasedExponent == 0x7FFF && significand & 0x7FFF_FFFF_FFFF_FFFF != 0 }
    var isInfinite: Bool { biasedExponent == 0x7FFF && !isNaN }
    var isZero: Bool { biasedExponent != 0x7FFF && significand == 0 }
    var conditionCodes: UInt32 {
        (negative ? 0x0800_0000 : 0) | (isNaN ? 0x0100_0000 : isInfinite ? 0x0200_0000 : isZero ? 0x0400_0000 : 0)
    }

    static func zero(_ negative: Bool) -> Self { .init(exponent: negative ? 0x8000 : 0, significand: 0) }
    static func infinity(_ negative: Bool) -> Self { .init(exponent: negative ? 0xFFFF : 0x7FFF, significand: 0) }

    static func integer(_ value: Int32) -> Self {
        let magnitude = UInt64(Int64(value).magnitude)
        guard magnitude != 0 else { return .zero(false) }
        let shift = magnitude.leadingZeroBitCount
        return .init(exponent: UInt16(16383 + 63 - shift) | (value < 0 ? 0x8000 : 0), significand: magnitude << shift)
    }

    static func binary(_ bits: UInt64, double: Bool) -> Self {
        let fractionBits = double ? 52 : 23, bias = double ? 1023 : 127
        let sign = bits >> (double ? 63 : 31) != 0
        let exponent = Int((bits >> fractionBits) & UInt64(bias * 2 + 1))
        let fraction = bits & ((1 << fractionBits) - 1)
        if exponent == bias * 2 + 1 {
            return .init(exponent: (sign ? 0x8000 : 0) | 0x7FFF, significand: fraction << (63 - fractionBits))
        }
        if exponent == 0 && fraction == 0 { return .zero(sign) }
        let significand = exponent == 0 ? fraction : fraction | (1 << fractionBits)
        let shift = significand.leadingZeroBitCount
        let unbiased = (exponent == 0 ? 1 : exponent) - bias + 63 - shift - fractionBits
        return .init(exponent: UInt16(unbiased + 16383) | (sign ? 0x8000 : 0), significand: significand << shift)
    }

    func checkedNormal() throws {
        if !isZero && !isInfinite && !isNaN && (biasedExponent == 0 || significand >> 63 == 0) {
            throw MC68040.FPUError.unsupportedDenormalOrUnnormal
        }
    }

    @available(macOS 15.0, *)
    static func jam(_ value: UInt128, by shift: Int) -> UInt128 {
        if shift <= 0 { return value }
        if shift >= 128 { return value == 0 ? 0 : 1 }
        return (value >> shift) | (value & ((UInt128(1) << shift) - 1) == 0 ? 0 : 1)
    }

    // The leading bit is at 66, leaving three guard/round/sticky bits.
    @available(macOS 15.0, *)
    static func rounded(sign: Bool, exponent: Int, significand: UInt128, precision: Int,
                        mode: Int, flags: inout UInt32) throws -> Self {
        if significand == 0 { return .zero(sign) }
        var exponent = exponent, significand = significand
        let top = 127 - significand.leadingZeroBitCount
        if top > 66 { significand = jam(significand, by: top - 66) }
        else { significand <<= 66 - top }
        exponent += top - 66
        // Pending underflow/unimplemented-data frames are not modelled yet. Fail explicitly.
        let minimum = precision == 24 ? -126 : precision == 53 ? -1022 : -16382
        guard exponent >= minimum else { throw MC68040.FPUError.unsupportedDenormalOrUnnormal }
        let shift = 67 - precision
        let discarded = significand & ((UInt128(1) << shift) - 1)
        var retained = significand >> shift
        if discarded != 0 {
            flags |= 0x0208 // INEX2 and accrued INEX
            let half = UInt128(1) << (shift - 1)
            let increment = mode == 0 ? (discarded > half || (discarded == half && retained & 1 != 0))
                : mode == 2 ? sign : mode == 3 ? !sign : false
            if increment { retained += 1 }
        }
        if retained >> precision != 0 { retained >>= 1; exponent += 1 }
        let maximum = precision == 24 ? 127 : precision == 53 ? 1023 : 16383
        if exponent > maximum {
            flags |= 0x1248 // OVFL, INEX2, accrued OVFL/INEX
            if mode == 0 || (mode == 2 && sign) || (mode == 3 && !sign) { return .infinity(sign) }
            return .init(exponent: UInt16(maximum + 16383) | (sign ? 0x8000 : 0),
                         significand: UInt64.max << (64 - precision))
        }
        return .init(exponent: UInt16(exponent + 16383) | (sign ? 0x8000 : 0),
                     significand: UInt64(retained) << (64 - precision))
    }

    func quieted(flags: inout UInt32) -> Self {
        var value = self
        if isNaN && significand & 0x4000_0000_0000_0000 == 0 { flags |= 0x4080 }
        if isNaN { value.significand |= 0x4000_0000_0000_0000 }
        return value
    }

    @available(macOS 15.0, *)
    static func calculate(_ operation: Int, source: Self, destination: Self, precision: Int,
                          mode: Int, flags: inout UInt32) throws -> Self {
        try source.checkedNormal()
        let unary = [0, 0x18, 0x1A].contains(operation)
        if !unary { try destination.checkedNormal() }
        if source.isNaN || (!unary && destination.isNaN) {
            let s = source.quieted(flags: &flags)
            let d = unary ? destination : destination.quieted(flags: &flags)
            return !unary && destination.isNaN ? d : s
        }
        var s = source
        if operation == 0x18 { s.exponent &= 0x7FFF }
        if operation == 0x1A || operation == 0x28 { s.exponent ^= 0x8000 }
        if unary {
            if s.isZero || s.isInfinite { return s }
            return try rounded(sign: s.negative, exponent: s.biasedExponent - 16383,
                               significand: UInt128(s.significand) << 3, precision: precision, mode: mode, flags: &flags)
        }
        let d = destination
        let sign = s.negative != d.negative
        func invalid() -> Self { flags |= 0x2080; return .init() }
        if operation == 0x22 || operation == 0x28 {
            if s.isInfinite || d.isInfinite {
                if s.isInfinite && d.isInfinite && sign { return invalid() }
                return s.isInfinite ? s : d
            }
            if s.isZero && d.isZero { return .zero(sign ? mode == 2 : d.negative) }
            let se = s.isZero ? -32768 : s.biasedExponent - 16383
            let de = d.isZero ? -32768 : d.biasedExponent - 16383
            let exponent = max(se, de)
            let a = jam(UInt128(s.significand) << 3, by: exponent - se)
            let b = jam(UInt128(d.significand) << 3, by: exponent - de)
            let magnitude = sign ? (a >= b ? a - b : b - a) : a + b
            let negative = magnitude == 0 ? mode == 2 : a > b ? s.negative : d.negative
            return try rounded(sign: negative, exponent: exponent, significand: magnitude,
                               precision: precision, mode: mode, flags: &flags)
        }
        if operation == 0x23 {
            if (s.isZero && d.isInfinite) || (s.isInfinite && d.isZero) { return invalid() }
            if s.isInfinite || d.isInfinite { return .infinity(sign) }
            if s.isZero || d.isZero { return .zero(sign) }
            let product = UInt128(s.significand) * UInt128(d.significand)
            return try rounded(sign: sign, exponent: s.biasedExponent + d.biasedExponent - 32766,
                               significand: jam(product, by: 60), precision: precision, mode: mode, flags: &flags)
        }
        if operation == 0x20 {
            if (s.isZero && d.isZero) || (s.isInfinite && d.isInfinite) { return invalid() }
            if d.isInfinite { return .infinity(sign) }
            if s.isInfinite { return .zero(sign) }
            if s.isZero { flags |= 0x0410; return .infinity(sign) }
            if d.isZero { return .zero(sign) }
            var remainder = UInt128(d.significand), quotient: UInt128 = 0
            let divisor = UInt128(s.significand)
            var exponent = d.biasedExponent - s.biasedExponent
            if remainder < divisor { remainder <<= 1; exponent -= 1 }
            for _ in 0..<67 {
                quotient <<= 1
                if remainder >= divisor { remainder -= divisor; quotient |= 1 }
                remainder <<= 1
            }
            if remainder != 0 { quotient |= 1 }
            return try rounded(sign: sign, exponent: exponent,
                               significand: quotient, precision: precision, mode: mode, flags: &flags)
        }
        throw MC68040.FPUError.unsupportedArithmetic(operation)
    }

    static func compare(_ destination: Self, _ source: Self, flags: inout UInt32) throws -> UInt32 {
        try source.checkedNormal(); try destination.checkedNormal()
        if source.isNaN || destination.isNaN {
            _ = source.quieted(flags: &flags); _ = destination.quieted(flags: &flags)
            return 0x0100_0000
        }
        if (source.isZero && destination.isZero) || source == destination
            || (source.isInfinite && destination.isInfinite && source.negative == destination.negative) { return 0x0400_0000 }
        if destination.negative != source.negative { return destination.negative ? 0x0800_0000 : 0 }
        let less = destination.biasedExponent != source.biasedExponent
            ? destination.biasedExponent < source.biasedExponent : destination.significand < source.significand
        return less != destination.negative ? 0x0800_0000 : 0
    }
}

extension MC68040 {
    public enum FPUError: Error, Equatable {
        case arithmeticRequiresMacOS15
        case unsupportedDenormalOrUnnormal
        case unsupportedArithmetic(Int)
        case enabledException(UInt32)
    }
}
