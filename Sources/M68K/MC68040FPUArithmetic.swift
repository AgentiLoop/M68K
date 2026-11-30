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

    /// Unbiased exponent and significand with bit 63 set, for a finite non-zero value.
    /// A real 68040 traps denormalized and unnormalized operands to vector 55, where
    /// Motorola's FPSP (x_unsupp.sa) normalizes them and lets the operation finish; this
    /// does the same without the trap. Every extended exponent, zero included, has the
    /// same weight, so normalizing is a shift alone.
    var normalized: (exponent: Int, significand: UInt64) {
        let shift = significand.leadingZeroBitCount
        return (biasedExponent - 16383 - shift, significand << shift)
    }

    /// Magnitude ordering key: zero below every finite value, infinity above.
    var magnitude: (Int, UInt64) { isZero ? (Int.min, 0) : isInfinite ? (Int.max, 0) : normalized }

    @available(macOS 15.0, *)
    static func jam(_ value: UInt128, by shift: Int) -> UInt128 {
        if shift <= 0 { return value }
        if shift >= 128 { return value == 0 ? 0 : 1 }
        return (value >> shift) | (value & ((UInt128(1) << shift) - 1) == 0 ? 0 : 1)
    }

    // The leading bit is at 66, leaving three guard/round/sticky bits.
    @available(macOS 15.0, *)
    static func rounded(sign: Bool, exponent: Int, significand: UInt128, precision: Int,
                        mode: Int, flags: inout UInt32) -> Self {
        if significand == 0 { return .zero(sign) }
        var exponent = exponent, significand = significand
        let top = 127 - significand.leadingZeroBitCount
        if top > 66 { significand = jam(significand, by: top - 66) }
        else { significand <<= 66 - top }
        exponent += top - 66
        // Underflow with the trap disabled, as FPSP x_unfl.sa: denormalize to the rounding
        // precision's threshold exponent (sgl $3F81, dbl $3C01, ext 0), then round.
        let minimum = precision == 24 ? -126 : precision == 53 ? -1022 : -16383
        let tiny = exponent < minimum
        if tiny { significand = jam(significand, by: minimum - exponent); exponent = minimum }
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
        if tiny { flags |= discarded != 0 ? 0x0820 : 0x0800 } // UNFL; accrued UNFL only if inexact
        if retained >> precision != 0 { retained >>= 1; exponent += 1 }
        let maximum = precision == 24 ? 127 : precision == 53 ? 1023 : 16383
        if exponent > maximum {
            flags |= 0x1248 // OVFL, INEX2, accrued OVFL/INEX
            if mode == 0 || (mode == 2 && sign) || (mode == 3 && !sign) { return .infinity(sign) }
            return .init(exponent: UInt16(maximum + 16383) | (sign ? 0x8000 : 0),
                         significand: UInt64.max << (64 - precision))
        }
        if retained == 0 { return .zero(sign) }
        // A tiny result stays at the threshold exponent with leading zero bits.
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
        let unary = [0, 0x18, 0x1A].contains(operation)
        if source.isNaN || (!unary && destination.isNaN) {
            let s = source.quieted(flags: &flags)
            let d = unary ? destination : destination.quieted(flags: &flags)
            return !unary && destination.isNaN ? d : s
        }
        var s = source
        if operation == 0x18 { s.exponent &= 0x7FFF }
        if operation == 0x1A || operation == 0x28 { s.exponent ^= 0x8000 }
        if unary {
            if s.isZero { return .zero(s.negative) }
            if s.isInfinite { return s }
            return rounded(sign: s.negative, exponent: s.normalized.exponent,
                           significand: UInt128(s.normalized.significand) << 3, precision: precision, mode: mode, flags: &flags)
        }
        let d = destination
        let sn = s.normalized, dn = d.normalized
        let sign = s.negative != d.negative
        func invalid() -> Self { flags |= 0x2080; return .init() }
        if operation == 0x22 || operation == 0x28 {
            if s.isInfinite || d.isInfinite {
                if s.isInfinite && d.isInfinite && sign { return invalid() }
                return s.isInfinite ? s : d
            }
            if s.isZero && d.isZero { return .zero(sign ? mode == 2 : d.negative) }
            let se = s.isZero ? -32768 : sn.exponent
            let de = d.isZero ? -32768 : dn.exponent
            let exponent = max(se, de)
            let a = jam(UInt128(sn.significand) << 3, by: exponent - se)
            let b = jam(UInt128(dn.significand) << 3, by: exponent - de)
            let magnitude = sign ? (a >= b ? a - b : b - a) : a + b
            let negative = magnitude == 0 ? mode == 2 : a > b ? s.negative : d.negative
            return rounded(sign: negative, exponent: exponent, significand: magnitude,
                               precision: precision, mode: mode, flags: &flags)
        }
        if operation == 0x23 {
            if (s.isZero && d.isInfinite) || (s.isInfinite && d.isZero) { return invalid() }
            if s.isInfinite || d.isInfinite { return .infinity(sign) }
            if s.isZero || d.isZero { return .zero(sign) }
            let product = UInt128(sn.significand) * UInt128(dn.significand)
            return rounded(sign: sign, exponent: sn.exponent + dn.exponent,
                               significand: jam(product, by: 60), precision: precision, mode: mode, flags: &flags)
        }
        if operation == 0x20 {
            if (s.isZero && d.isZero) || (s.isInfinite && d.isInfinite) { return invalid() }
            if d.isInfinite { return .infinity(sign) }
            if s.isInfinite { return .zero(sign) }
            if s.isZero { flags |= 0x0410; return .infinity(sign) }
            if d.isZero { return .zero(sign) }
            var remainder = UInt128(dn.significand), quotient: UInt128 = 0
            let divisor = UInt128(sn.significand)
            var exponent = dn.exponent - sn.exponent
            if remainder < divisor { remainder <<= 1; exponent -= 1 }
            for _ in 0..<67 {
                quotient <<= 1
                if remainder >= divisor { remainder -= divisor; quotient |= 1 }
                remainder <<= 1
            }
            if remainder != 0 { quotient |= 1 }
            return rounded(sign: sign, exponent: exponent,
                               significand: quotient, precision: precision, mode: mode, flags: &flags)
        }
        throw MC68040.FPUError.unsupportedArithmetic(operation)
    }

    /// FINT/FINTRZ as FPSP sint.sa: the integer in extended precision, INEX2 when bits are lost.
    @available(macOS 15.0, *)
    static func integral(_ source: Self, mode: Int, flags: inout UInt32) -> Self {
        if source.isNaN { return source.quieted(flags: &flags) }
        if source.isInfinite { return source }
        if source.isZero { return .zero(source.negative) }
        let (exponent, significand) = source.normalized
        let sign: UInt16 = source.negative ? 0x8000 : 0
        if exponent >= 63 { return .init(exponent: UInt16(exponent + 16383) | sign, significand: significand) }
        // Integer part in the high 64 bits, fraction (with sticky) in the low 64.
        let fixed = jam(UInt128(significand) << 64, by: 63 - exponent)
        var integer = UInt64(fixed >> 64)
        let fraction = UInt64(truncatingIfNeeded: fixed), half = UInt64(1) << 63
        if fraction != 0 {
            flags |= 0x0208 // INEX2 and accrued INEX
            let increment = mode == 0 ? (fraction > half || (fraction == half && integer & 1 != 0))
                : mode == 2 ? source.negative : mode == 3 ? !source.negative : false
            if increment { integer += 1 }
        }
        if integer == 0 { return .zero(source.negative) }
        let shift = integer.leadingZeroBitCount
        return .init(exponent: UInt16(16383 + 63 - shift) | sign, significand: integer << shift)
    }

    /// FMOVE to a byte, word or long: rounded in the FPCR mode. Out-of-range values and
    /// infinities store the largest integer of their sign and NaNs the top significand
    /// bits, both with OPERR, as FPSP x_operr.sa does for the 68040.
    @available(macOS 15.0, *)
    func integerBits(_ bits: Int, mode: Int, flags: inout UInt32) -> UInt32 {
        let mask = UInt32.max >> (32 - bits), minimum = UInt32(1) << (bits - 1)
        if isNaN { flags |= 0x2080; return UInt32(truncatingIfNeeded: significand >> (64 - bits)) }
        var inexact: UInt32 = 0
        let whole = Self.integral(self, mode: mode, flags: &inexact)
        if whole.isZero { flags |= inexact; return 0 }
        let (exponent, significand) = whole.normalized
        let magnitude = whole.isInfinite || exponent > 31 ? UInt64.max : significand >> (63 - exponent)
        if magnitude > UInt64(negative ? minimum : minimum - 1) {
            flags |= 0x2080 // OPERR and accrued IOP, without INEX
            return negative ? minimum : minimum - 1
        }
        flags |= inexact
        let value = UInt32(magnitude)
        return (negative ? ~value &+ 1 : value) & mask
    }

    /// FMOVE to single or double: IEEE bits after rounding in the FPCR mode.
    @available(macOS 15.0, *)
    func binaryBits(double: Bool, mode: Int, flags: inout UInt32) -> UInt64 {
        let fractionBits = double ? 52 : 23, bias = double ? 1023 : 127
        let sign: UInt64 = negative ? 1 << (double ? 63 : 31) : 0
        let special = sign | UInt64(bias * 2 + 1) << fractionBits
        if isNaN { return special | (quieted(flags: &flags).significand << 1) >> (64 - fractionBits) }
        if isInfinite { return special }
        if isZero { return sign }
        let value = Self.rounded(sign: negative, exponent: normalized.exponent,
                                 significand: UInt128(normalized.significand) << 3,
                                 precision: fractionBits + 1, mode: mode, flags: &flags)
        if value.isInfinite { return special }
        let fraction = value.significand >> (63 - fractionBits) // integer bit at fractionBits
        // A leading zero means a denormal at the threshold exponent: biased exponent zero.
        if value.significand >> 63 == 0 { return sign | fraction }
        return sign | UInt64(value.biasedExponent - 16383 + bias) << fractionBits | (fraction & ((1 << fractionBits) - 1))
    }

    static func compare(_ destination: Self, _ source: Self, flags: inout UInt32) -> UInt32 {
        if source.isNaN || destination.isNaN {
            _ = source.quieted(flags: &flags); _ = destination.quieted(flags: &flags)
            return 0x0100_0000
        }
        let d = destination.magnitude, s = source.magnitude
        if d == s && (destination.negative == source.negative || destination.isZero) { return 0x0400_0000 }
        if destination.negative != source.negative { return destination.negative ? 0x0800_0000 : 0 }
        return (d < s) != destination.negative ? 0x0800_0000 : 0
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
