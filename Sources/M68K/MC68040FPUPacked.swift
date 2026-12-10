// Packed decimal real (M68000PRM 1.6.1): sign bits, a three-digit BCD exponent with a
// fourth digit for overflow, one integer digit and sixteen fraction digits in 96 bits.
// Conversions are exact big-integer arithmetic rounded once, where Motorola's FPSP
// (decbin.sa, bindec.sa) multiplies by rounded powers of ten; the k-factor rules and
// exception flags follow bindec.sa.
@available(macOS 15.0, *)
extension MC68040.FPRegister {
    /// FMOVE.P <ea>,FPn and packed sources of arithmetic. INEX1 reports a decimal with no
    /// exact extended value; INEX2 a further loss at a narrower FPCR precision.
    static func packedDecimal(_ words: [UInt32], precision: Int, mode: Int, flags: inout UInt32) -> Self {
        let negative = words[0] >> 31 != 0
        if words[0] >> 16 & 0x7FFF == 0x7FFF {
            // Infinity or NaN: the low 64 bits are the significand as in extended format.
            let value = Self(exponent: (negative ? 0x8000 : 0) | 0x7FFF, significand: UInt64(words[1]) << 32 | UInt64(words[2]))
            return value.isNaN ? value.quieted(flags: &flags) : value
        }
        // Digits above 9 are taken at face value, as the MC68881 does.
        var digits = UInt64(words[0] & 0xF)
        for word in words[1...] {
            for shift in stride(from: UInt32(28), through: 0, by: -4) { digits = digits * 10 + UInt64(word >> shift & 0xF) }
        }
        if digits == 0 { return .zero(negative) }
        let field = words[0] >> 16
        let magnitude = Int(field >> 8 & 0xF) * 100 + Int(field >> 4 & 0xF) * 10 + Int(field & 0xF)
        // Seventeen digits read as an integer, times ten to this power.
        let power = (words[0] >> 30 & 1 != 0 ? -magnitude : magnitude) - 16
        var big = [digits], binary = power, sticky = false
        if power >= 0 {
            BigFixed.multiplyByFive(&big, toThe: power)
        } else {
            // Enough extra bits that the quotient keeps more than 128 of them.
            let extra = 3 * -power + 140
            big = BigFixed.shiftedLeft(big, by: extra)
            binary -= extra
            sticky = BigFixed.divideByFive(&big, toThe: -power)
        }
        let leading = BigFixed.leading(big)
        func round(_ precision: Int, _ flags: inout UInt32) -> Self {
            rounded(sign: negative, exponent: leading.exponent + binary - 61, significand: leading.significand | (sticky ? 1 : 0),
                    precision: precision, mode: mode, flags: &flags)
        }
        var extendedFlags: UInt32 = 0, resultFlags: UInt32 = 0
        _ = round(64, &extendedFlags)
        let result = round(precision, &resultFlags)
        if extendedFlags & 0x0200 != 0 {
            resultFlags |= 0x0108
            if precision == 64 { resultFlags &= ~0x0200 }
        }
        flags |= resultFlags
        return result
    }

    /// FMOVE.P FPn,<ea>{k}: k > 0 asks for k significant digits, k ≤ 0 for −k digits after
    /// the decimal point, in both cases between 1 and 17 digits. Rounded in the FPCR mode.
    func packedDecimal(kFactor: Int, mode: Int, flags: inout UInt32) -> [UInt32] {
        let sign: UInt32 = negative ? 0x8000_0000 : 0
        if isNaN {
            let quiet = quieted(flags: &flags)
            return [sign | 0x7FFF_0000, UInt32(quiet.significand >> 32), UInt32(truncatingIfNeeded: quiet.significand)]
        }
        if isInfinite { return [sign | 0x7FFF_0000, 0, 0] }
        if isZero { return [sign, 0, 0] }
        let (exponent, significand) = normalized
        /// floor(|value| × 10^(count − 1 − ilog)), the half-unit bit below it, and whether
        /// anything lies below that.
        func scaled(_ count: Int, _ ilog: Int) -> (integer: UInt64, half: Bool, sticky: Bool) {
            let decimal = count - 1 - ilog, binary = exponent - 62 + decimal
            var big = [significand], sticky = false
            if decimal >= 0 { BigFixed.multiplyByFive(&big, toThe: decimal) }
            if binary >= 0 { big = BigFixed.shiftedLeft(big, by: binary) }
            if decimal < 0 { sticky = BigFixed.divideByFive(&big, toThe: -decimal) }
            if binary < 0 { sticky = BigFixed.shiftRight(&big, by: -binary) || sticky }
            return (big[0] >> 1, big[0] & 1 != 0, sticky)
        }
        // The decimal exponent of the leading digit, from an estimate that is at most one off.
        var ilog = Int((Double(exponent) * 0.301_029_995_663_981_2).rounded(.down))
        var leading = scaled(1, ilog)
        while leading.integer >= 10 {
            ilog += 1
            leading = scaled(1, ilog)
        }
        while leading.integer == 0 {
            ilog -= 1
            leading = scaled(1, ilog)
        }
        var length = kFactor > 0 ? kFactor : ilog + 1 - kFactor
        if length > 17 {
            length = 17
            if kFactor > 0 { flags |= 0x2080 } // OPERR and accrued IOP
        }
        if length < 1 { length = 1 }
        var (integer, half, sticky) = scaled(length, ilog)
        if half || sticky {
            flags |= 0x0208 // INEX2 and accrued INEX
            let increment = mode == 0 ? half && (sticky || integer & 1 != 0) : mode == 2 ? negative : mode == 3 ? !negative : false
            if increment { integer += 1 }
        }
        if integer == Self.exactPowerOfTen(length) { integer /= 10; ilog += 1 }
        // Left-justified: one integer digit, then sixteen fraction digits.
        for _ in length..<17 { integer *= 10 }
        var words: [UInt32] = [sign, 0, 0]
        for index in 0..<16 {
            words[2 - index / 8] |= UInt32(integer % 10) << UInt32(index % 8 * 4)
            integer /= 10
        }
        words[0] |= UInt32(integer)
        let magnitude = UInt32(abs(ilog))
        words[0] |= (magnitude % 10) << 16 | (magnitude / 10 % 10) << 20 | (magnitude / 100 % 10) << 24 | (magnitude / 1000) << 12
        if magnitude > 999 { flags |= 0x2080 } // a fourth exponent digit
        if ilog < 0 { words[0] |= 0x4000_0000 }
        return words
    }
}
