// Elementary functions for the instructions a real MC68040 leaves to software (Motorola's
// FPSP, M68000PRM section 5): computed on a 128-bit significand and rounded once to the
// FPCR precision. Results are mathematically rounded; they are not claimed to match the
// FPSP or an MC68881 bit for bit, and trigonometric arguments are reduced against π held
// to full precision rather than the FPSP's two-piece approximation.

/// A working float: value = ±significand × 2^(exponent − 127).
@available(macOS 15.0, *)
struct WideFloat {
    var negative = false
    /// Unbiased exponent of bit 127.
    var exponent = 0
    /// Bit 127 is set unless the value is zero. The lowest bit is sticky: every operation
    /// ORs what it drops into it, so the final rounding still sees an inexact result.
    var significand: UInt128 = 0

    static let one = WideFloat(1), two = WideFloat(2)
    // floor(constant × 2^127 / 2^exponent), generated with mpmath at 400 bits.
    static let ln2 = WideFloat(exponent: -1, significand: 0xB17217F7D1CF79ABC9E3B39803F2F6AF)
    static let ln10 = WideFloat(exponent: 1, significand: 0x935D8DDDAAA8AC16EA56D62B82D30A28)
    static let pi = WideFloat(exponent: 1, significand: 0xC90FDAA22168C234C4C6628B80DC1CD1)
    static let halfPi = WideFloat(exponent: 0, significand: 0xC90FDAA22168C234C4C6628B80DC1CD1)
    static let sqrt2 = WideFloat(exponent: 0, significand: 0xB504F333F9DE6484597D89B3754ABE9F)

    init(negative: Bool = false, exponent: Int = 0, significand: UInt128 = 0) {
        self.negative = negative
        self.exponent = exponent
        self.significand = significand
    }

    init(_ integer: Int) {
        let magnitude = UInt128(integer.magnitude)
        guard magnitude != 0 else { self.init(); return }
        let shift = magnitude.leadingZeroBitCount
        self.init(negative: integer < 0, exponent: 127 - shift, significand: magnitude << UInt128(shift))
    }

    /// A finite register value; denormalized and unnormalized ones are normalized.
    init(_ register: MC68040.FPRegister) {
        guard !register.isZero else { self.init(negative: register.negative); return }
        let (exponent, significand) = register.normalized
        self.init(negative: register.negative, exponent: exponent, significand: UInt128(significand) << 64)
    }

    var isZero: Bool { significand == 0 }
    var magnitude: WideFloat { WideFloat(negative: false, exponent: exponent, significand: significand) }

    func scaled(by power: Int) -> WideFloat {
        isZero ? self : WideFloat(negative: negative, exponent: exponent + power, significand: significand)
    }

    /// The nearest integer, for magnitudes below 2^62.
    var nearestInteger: Int {
        if isZero || exponent < -1 { return 0 }
        let fractionBits = UInt128(127 - exponent)
        let integer = Int(significand >> fractionBits) + Int(significand >> (fractionBits - 1) & 1)
        return negative ? -integer : integer
    }

    static prefix func - (value: WideFloat) -> WideFloat {
        WideFloat(negative: !value.negative, exponent: value.exponent, significand: value.significand)
    }

    static func + (a: WideFloat, b: WideFloat) -> WideFloat {
        if a.isZero { return b }
        if b.isZero { return a }
        let aLarger = a.exponent != b.exponent ? a.exponent > b.exponent : a.significand >= b.significand
        let (x, y) = aLarger ? (a, b) : (b, a)
        let shift = x.exponent - y.exponent
        let kept = shift >= 128 ? 0 : y.significand >> UInt128(shift)
        let lost = shift >= 128 || y.significand << UInt128(128 - shift) != 0
        if x.negative == y.negative {
            let (sum, carry) = x.significand.addingReportingOverflow(kept)
            let sticky: UInt128 = lost ? 1 : 0
            if carry {
                return WideFloat(negative: x.negative, exponent: x.exponent + 1,
                                 significand: (sum >> 1) | (sum & 1) | sticky | (1 << 127))
            }
            return WideFloat(negative: x.negative, exponent: x.exponent, significand: sum | sticky)
        }
        var difference = x.significand - kept
        // What was dropped from y makes the true difference smaller: borrow, then mark it.
        if lost { difference = (difference - 1) | 1 }
        if difference == 0 { return WideFloat() }
        let leading = difference.leadingZeroBitCount
        return WideFloat(negative: x.negative, exponent: x.exponent - leading, significand: difference << UInt128(leading))
    }

    static func - (a: WideFloat, b: WideFloat) -> WideFloat { a + (-b) }

    static func * (a: WideFloat, b: WideFloat) -> WideFloat {
        if a.isZero || b.isZero { return WideFloat() }
        let (high, low) = a.significand.multipliedFullWidth(by: b.significand)
        let negative = a.negative != b.negative
        if high >> 127 != 0 {
            return WideFloat(negative: negative, exponent: a.exponent + b.exponent + 1, significand: high | (low != 0 ? 1 : 0))
        }
        return WideFloat(negative: negative, exponent: a.exponent + b.exponent,
                         significand: (high << 1) | (low >> 127) | (low << 1 != 0 ? 1 : 0))
    }

    /// `b` must not be zero.
    static func / (a: WideFloat, b: WideFloat) -> WideFloat {
        if a.isZero { return WideFloat() }
        let atLeastOne = a.significand >= b.significand
        let dividend = atLeastOne ? (high: a.significand >> 1, low: a.significand << 127) : (high: a.significand, low: UInt128(0))
        let (quotient, remainder) = b.significand.dividingFullWidth(dividend)
        return WideFloat(negative: a.negative != b.negative, exponent: a.exponent - b.exponent - (atLeastOne ? 0 : 1),
                         significand: quotient | (remainder != 0 ? 1 : 0))
    }

    /// Square root of the magnitude: a Double estimate refined by Newton's iteration.
    var squareRoot: WideFloat {
        if isZero { return self }
        let odd = exponent & 1
        let leading = Double(UInt64(truncatingIfNeeded: significand >> 64)) * 0x1p-63 * (odd == 1 ? 2 : 1)
        let estimate = leading.squareRoot()
        var root = WideFloat(exponent: (exponent - odd) / 2 + Int(estimate.exponent),
                             significand: UInt128(estimate.significandBitPattern | 1 << 52) << 75)
        for _ in 0..<3 { root = (root + magnitude / root).scaled(by: -1) }
        return root
    }

    // MARK: Series

    /// e^r − 1 for |r| below about 0.4.
    static func expm1Series(_ r: WideFloat) -> WideFloat {
        var term = r, sum = r
        for n in 2..<64 {
            term = term * r / WideFloat(n)
            sum = sum + term
            if term.isZero || term.exponent < sum.exponent - 132 { break }
        }
        return sum
    }

    static func exp(_ x: WideFloat) -> WideFloat {
        if x.isZero { return one }
        // Beyond ±2^16 the result is far outside the extended range either way.
        if x.exponent > 16 { return WideFloat(exponent: x.negative ? -(1 << 20) : 1 << 20, significand: 1 << 127) }
        let multiple = (x / ln2).nearestInteger
        return (one + expm1Series(x - WideFloat(multiple) * ln2)).scaled(by: multiple)
    }

    static func expm1(_ x: WideFloat) -> WideFloat { x.exponent < -2 ? expm1Series(x) : exp(x) - one }

    /// atanh(z) = z + z³/3 + z⁵/5 + … for |z| below about 0.2.
    static func atanhSeries(_ z: WideFloat) -> WideFloat {
        let square = z * z
        var power = z, sum = z
        for n in stride(from: 3, to: 160, by: 2) {
            power = power * square
            sum = sum + power / WideFloat(n)
            if power.isZero || power.exponent < sum.exponent - 132 { break }
        }
        return sum
    }

    /// Natural logarithm of a positive value: ln(m × 2^e) = e ln 2 + 2 atanh((m − 1)/(m + 1)).
    static func ln(_ x: WideFloat) -> WideFloat {
        var mantissa = WideFloat(exponent: 0, significand: x.significand), exponent = x.exponent
        if mantissa.significand > sqrt2.significand { mantissa.exponent = -1; exponent += 1 }
        let z = (mantissa - one) / (mantissa + one)
        return WideFloat(exponent) * ln2 + atanhSeries(z).scaled(by: 1)
    }

    /// ln(1 + x) for x above −1.
    static func ln1p(_ x: WideFloat) -> WideFloat {
        x.exponent < -2 ? atanhSeries(x / (two + x)).scaled(by: 1) : ln(one + x)
    }

    static func sineSeries(_ r: WideFloat) -> WideFloat {
        let square = r * r
        var term = r, sum = r
        for n in stride(from: 3, to: 80, by: 2) {
            term = -(term * square / WideFloat(n * (n - 1)))
            sum = sum + term
            if term.isZero || term.exponent < sum.exponent - 132 { break }
        }
        return sum
    }

    static func cosineSeries(_ r: WideFloat) -> WideFloat {
        let square = r * r
        var term = one, sum = one
        for n in stride(from: 2, to: 80, by: 2) {
            term = -(term * square / WideFloat(n * (n - 1)))
            sum = sum + term
            if term.isZero || term.exponent < -132 { break }
        }
        return sum
    }

    /// |x| = quadrant × π/2 + remainder with |remainder| ≤ π/4, by long division against π/2
    /// held to enough bits that the remainder keeps its accuracy at any exponent. Only the
    /// upper 64 significand bits of `x` are used: arguments are register values.
    static func reduceByHalfPi(_ x: WideFloat) -> (quadrant: Int, remainder: WideFloat) {
        if x.exponent < -1 { return (0, x.magnitude) }
        let halfPi = x.exponent <= 250 ? BigFixed.halfPiShort : BigFixed.halfPiLong
        let words = halfPi.count
        let mantissa = UInt64(truncatingIfNeeded: x.significand >> 64)
        var r = [UInt64](repeating: 0, count: words)
        var quotient = 0
        if x.exponent == -1 {
            r[words - 2] = mantissa
        } else {
            r[words - 1] = mantissa >> 63
            r[words - 2] = mantissa << 1
            for step in stride(from: x.exponent, through: 0, by: -1) {
                if !BigFixed.less(r, halfPi) { BigFixed.subtract(&r, halfPi); quotient |= 1 }
                if step > 0 { BigFixed.shiftLeft(&r); quotient = (quotient << 1) & 0xFF }
            }
        }
        var folded = halfPi
        BigFixed.subtract(&folded, r)
        let fold = BigFixed.less(folded, r)
        if fold { r = folded; quotient += 1 }
        var remainder = BigFixed.leading(r)
        remainder.exponent -= 64 * (words - 1)
        remainder.negative = fold
        return (quotient & 3, remainder)
    }

    static func sineAndCosine(_ x: WideFloat) -> (sine: WideFloat, cosine: WideFloat) {
        let (quadrant, r) = reduceByHalfPi(x)
        let s = sineSeries(r), c = cosineSeries(r)
        let (sine, cosine) = quadrant == 0 ? (s, c) : quadrant == 1 ? (c, -s) : quadrant == 2 ? (-s, -c) : (-c, s)
        return (x.negative ? -sine : sine, cosine)
    }

    static func atan(_ x: WideFloat) -> WideFloat {
        var t = x.magnitude
        let inverted = t.exponent >= 0
        if inverted { t = one / t }
        // atan(t) = 2 atan(t / (1 + √(1 + t²))): halve the angle until t is below 1/8.
        var doublings = 0
        while !t.isZero && t.exponent >= -3 {
            t = t / (one + (one + t * t).squareRoot)
            doublings += 1
        }
        let square = t * t
        var power = t, sum = t
        for n in stride(from: 3, to: 160, by: 2) {
            power = -(power * square)
            sum = sum + power / WideFloat(n)
            if power.isZero || power.exponent < sum.exponent - 132 { break }
        }
        var angle = sum.scaled(by: doublings)
        if inverted { angle = halfPi - angle }
        return x.negative ? -angle : angle
    }
}

/// Unsigned big integers as little-endian 64-bit words, for π and for decimal conversion.
@available(macOS 15.0, *)
enum BigFixed {
    /// π/2 with one integer word: 512 and 16,704 fraction bits.
    static let halfPiShort = machinHalfPi(words: 9)
    static let halfPiLong = machinHalfPi(words: 262)
    static let fiveToThe27: UInt64 = 7_450_580_596_923_828_125

    /// Both of the same length.
    static func less(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for index in stride(from: a.count - 1, through: 0, by: -1) where a[index] != b[index] { return a[index] < b[index] }
        return false
    }

    static func subtract(_ a: inout [UInt64], _ b: [UInt64]) {
        var borrow = false
        for index in a.indices {
            let (first, overflow1) = a[index].subtractingReportingOverflow(b[index])
            let (second, overflow2) = first.subtractingReportingOverflow(borrow ? 1 : 0)
            a[index] = second
            borrow = overflow1 || overflow2
        }
    }

    static func add(_ a: inout [UInt64], _ b: [UInt64]) {
        var carry = false
        for index in a.indices {
            let (first, overflow1) = a[index].addingReportingOverflow(b[index])
            let (second, overflow2) = first.addingReportingOverflow(carry ? 1 : 0)
            a[index] = second
            carry = overflow1 || overflow2
        }
    }

    /// One bit, within the same length.
    static func shiftLeft(_ a: inout [UInt64]) {
        var carry: UInt64 = 0
        for index in a.indices {
            let next = a[index] >> 63
            a[index] = a[index] << 1 | carry
            carry = next
        }
    }

    /// Divides words 0...top in place and returns the remainder.
    @discardableResult
    static func divide(_ a: inout [UInt64], by divisor: UInt64, top: Int) -> UInt64 {
        var remainder: UInt64 = 0
        for index in stride(from: top, through: 0, by: -1) {
            (a[index], remainder) = divisor.dividingFullWidth((remainder, a[index]))
        }
        return remainder
    }

    static func multiply(_ a: inout [UInt64], by factor: UInt64) {
        var carry: UInt64 = 0
        for index in a.indices {
            let (high, low) = a[index].multipliedFullWidth(by: factor)
            let (sum, overflow) = low.addingReportingOverflow(carry)
            a[index] = sum
            carry = high &+ (overflow ? 1 : 0)
        }
        if carry != 0 { a.append(carry) }
    }

    static func multiplyByFive(_ a: inout [UInt64], toThe power: Int) {
        for _ in 0..<power / 27 { multiply(&a, by: fiveToThe27) }
        var rest: UInt64 = 1
        for _ in 0..<power % 27 { rest *= 5 }
        multiply(&a, by: rest)
    }

    /// The quotient replaces `a`; the result is whether any remainder was dropped.
    static func divideByFive(_ a: inout [UInt64], toThe power: Int) -> Bool {
        var sticky = false
        for _ in 0..<power / 27 { sticky = divide(&a, by: fiveToThe27, top: a.count - 1) != 0 || sticky }
        var rest: UInt64 = 1
        for _ in 0..<power % 27 { rest *= 5 }
        return divide(&a, by: rest, top: a.count - 1) != 0 || sticky
    }

    static func shiftedLeft(_ a: [UInt64], by bits: Int) -> [UInt64] {
        var result = [UInt64](repeating: 0, count: bits / 64) + a + [0]
        let small = UInt64(bits % 64)
        if small != 0 {
            for index in stride(from: result.count - 1, through: bits / 64, by: -1) {
                result[index] = result[index] << small | (index > 0 ? result[index - 1] >> (64 - small) : 0)
            }
        }
        return result
    }

    /// Shifts right in place; the result is whether any set bit was dropped.
    static func shiftRight(_ a: inout [UInt64], by bits: Int) -> Bool {
        let whole = min(bits / 64, a.count), small = UInt64(bits % 64)
        var sticky = a[..<whole].contains { $0 != 0 }
        a.removeFirst(whole)
        if a.isEmpty { a = [0]; return sticky }
        if small != 0 {
            sticky = a[0] << (64 - small) != 0 || sticky
            for index in a.indices {
                a[index] = a[index] >> small | (index + 1 < a.count ? a[index + 1] << (64 - small) : 0)
            }
        }
        return sticky
    }

    /// The integer as a WideFloat: its leading 128 bits, with anything below them sticky.
    static func leading(_ a: [UInt64]) -> WideFloat {
        guard let top = a.lastIndex(where: { $0 != 0 }) else { return WideFloat() }
        let shift = UInt128(a[top].leadingZeroBitCount)
        var significand = (UInt128(a[top]) << 64 | UInt128(top >= 1 ? a[top - 1] : 0)) << shift
        var below = top >= 3 && a[..<(top - 2)].contains { $0 != 0 }
        if top >= 2 {
            significand |= UInt128(a[top - 2]) >> (64 - shift)
            below = below || UInt128(a[top - 2]) << (64 + shift) != 0
        }
        return WideFloat(exponent: 64 * top + 63 - Int(shift), significand: significand | (below ? 1 : 0))
    }

    /// atan(1/n) with `words` − 1 fraction words, by its alternating series.
    static func arctangentOfReciprocal(_ n: UInt64, words: Int) -> [UInt64] {
        var power = [UInt64](repeating: 0, count: words)
        power[words - 1] = 1
        var top = words - 1
        divide(&power, by: n, top: top)
        var sum = power, odd: UInt64 = 3, subtracting = true
        while true {
            while top > 0 && power[top] == 0 { top -= 1 }
            divide(&power, by: n * n, top: top)
            if top == 0 && power[0] == 0 { return sum }
            var term = power
            divide(&term, by: odd, top: top)
            if subtracting { subtract(&sum, term) } else { add(&sum, term) }
            subtracting.toggle()
            odd += 2
        }
    }

    /// π/2 = 8 atan(1/5) − 2 atan(1/239) (Machin), with one guard word dropped.
    static func machinHalfPi(words: Int) -> [UInt64] {
        var result = arctangentOfReciprocal(5, words: words + 1)
        for _ in 0..<3 { shiftLeft(&result) }
        var second = arctangentOfReciprocal(239, words: words + 1)
        shiftLeft(&second)
        subtract(&result, second)
        return Array(result.dropFirst())
    }
}

@available(macOS 15.0, *)
extension MC68040.FPRegister {
    /// 10^n for n in 0...27, the powers of ten an extended significand holds exactly.
    static func exactPowerOfTen(_ n: Int) -> UInt128 { (0..<n).reduce(UInt128(1)) { power, _ in power * 10 } }

    /// The operations FSINH ($02) through FCOS ($1D) of M68000PRM table 5-1 that the
    /// MC68040 does not execute itself. Exact cases (zeros, 2^integer, 10^0…10^27 and
    /// their logarithms) return exactly; everything else is inexact.
    static func elementary(_ operation: Int, _ source: Self, precision: Int, mode: Int, flags: inout UInt32) -> Self {
        typealias W = WideFloat
        if source.isNaN { return source.quieted(flags: &flags) }
        func invalid() -> Self { flags |= 0x2080; return .init() }
        func divideByZero(_ negative: Bool) -> Self { flags |= 0x0410; return .infinity(negative) }
        func finish(_ value: W) -> Self {
            rounded(sign: value.negative, exponent: value.exponent - 61, significand: value.significand | 1,
                    precision: precision, mode: mode, flags: &flags)
        }
        func exact(_ significand: UInt128, exponent: Int) -> Self {
            rounded(sign: false, exponent: exponent, significand: significand, precision: precision, mode: mode, flags: &flags)
        }
        let negative = source.negative, zero = source.isZero, infinite = source.isInfinite
        let (exponent, significand) = zero || infinite ? (0, 0) : source.normalized
        let isOne = !zero && !infinite && exponent == 0 && significand == 1 << 63
        let aboveOne = infinite || (!zero && exponent >= 0 && !isOne)
        let x = infinite ? W() : W(source)
        switch operation {
        case 0x0E, 0x0F: // FSIN, FTAN
            if zero { return source }
            if infinite { return invalid() }
            let (sine, cosine) = W.sineAndCosine(x)
            return finish(operation == 0x0E ? sine : sine / cosine)
        case 0x1D: // FCOS
            if zero { return .integer(1) }
            if infinite { return invalid() }
            return finish(W.sineAndCosine(x).cosine)
        case 0x0A: // FATAN
            if zero { return source }
            if infinite { return finish(negative ? -W.halfPi : W.halfPi) }
            return finish(W.atan(x))
        case 0x0C: // FASIN
            if zero { return source }
            if aboveOne { return invalid() }
            if isOne { return finish(negative ? -W.halfPi : W.halfPi) }
            return finish(W.atan(x / ((W.one - x) * (W.one + x)).squareRoot))
        case 0x1C: // FACOS
            if aboveOne { return invalid() }
            if isOne { return negative ? finish(W.pi) : .zero(false) }
            return finish(W.atan(((W.one - x) / (W.one + x)).squareRoot).scaled(by: 1))
        case 0x02: // FSINH = (E + E/(E + 1))/2 with E = e^|x| − 1
            if zero || infinite { return source }
            let e = W.expm1(x.magnitude)
            let half = (e + e / (e + W.one)).scaled(by: -1)
            return finish(negative ? -half : half)
        case 0x19: // FCOSH
            if zero { return .integer(1) }
            if infinite { return .infinity(false) }
            let e = W.exp(x.magnitude)
            return finish((e + W.one / e).scaled(by: -1))
        case 0x09: // FTANH = E/(E + 2) with E = e^(2|x|) − 1
            if zero { return source }
            if infinite { return .integer(negative ? -1 : 1) }
            let e = W.expm1(x.magnitude.scaled(by: 1))
            let quotient = e / (e + W.two)
            return finish(negative ? -quotient : quotient)
        case 0x0D: // FATANH = ln(1 + 2|x|/(1 − |x|))/2
            if zero { return source }
            if aboveOne { return invalid() }
            if isOne { return divideByZero(negative) }
            let a = x.magnitude
            let half = W.ln1p(a.scaled(by: 1) / (W.one - a)).scaled(by: -1)
            return finish(negative ? -half : half)
        case 0x10: // FETOX
            if zero { return .integer(1) }
            if infinite { return negative ? .zero(false) : source }
            return finish(W.exp(x))
        case 0x08: // FETOXM1
            if zero { return source }
            if infinite { return negative ? .integer(-1) : source }
            return finish(W.expm1(x))
        case 0x11, 0x12: // FTWOTOX, FTENTOX
            if zero { return .integer(1) }
            if infinite { return negative ? .zero(false) : source }
            if exponent >= 63 || (exponent >= 0 && significand << UInt64(exponent + 1) == 0) {
                // An integer exponent: 2^n is always exact, 10^n while it fits 64 bits.
                let n = exponent > 20 ? 1 << 20 : Int(significand >> UInt64(63 - exponent))
                if operation == 0x11 { return exact(1 << 66, exponent: negative ? -n : n) }
                if !negative && n <= 27 { return exact(exactPowerOfTen(n), exponent: 66) }
            }
            return finish(W.exp(x * (operation == 0x11 ? W.ln2 : W.ln10)))
        case 0x14, 0x15, 0x16: // FLOGN, FLOG10, FLOG2
            if zero { return divideByZero(true) }
            if negative { return invalid() }
            if infinite { return source }
            if isOne { return .zero(false) }
            if operation == 0x16 && significand == 1 << 63 { return .integer(Int32(exponent)) }
            if operation == 0x15, let power = (1...27).first(where: {
                let ten = exactPowerOfTen($0)
                return UInt128(significand) << 64 == ten << UInt128(ten.leadingZeroBitCount) && exponent == 127 - ten.leadingZeroBitCount
            }) { return .integer(Int32(power)) }
            let natural = W.ln(x)
            return finish(operation == 0x14 ? natural : natural / (operation == 0x15 ? W.ln10 : W.ln2))
        case 0x06: // FLOGNP1
            if zero { return source }
            if infinite { return negative ? invalid() : source }
            if negative && aboveOne { return invalid() }
            if negative && isOne { return divideByZero(true) }
            return finish(W.ln1p(x))
        default:
            preconditionFailure("not an elementary function")
        }
    }

    /// FSINCOS: both results from one argument reduction.
    static func sineAndCosine(_ source: Self, precision: Int, mode: Int, flags: inout UInt32) -> (sine: Self, cosine: Self) {
        if source.isNaN { let quiet = source.quieted(flags: &flags); return (quiet, quiet) }
        if source.isZero { return (source, .integer(1)) }
        if source.isInfinite { flags |= 0x2080; return (.init(), .init()) }
        let (sine, cosine) = WideFloat.sineAndCosine(WideFloat(source))
        func finish(_ value: WideFloat) -> Self {
            rounded(sign: value.negative, exponent: value.exponent - 61, significand: value.significand | 1,
                    precision: precision, mode: mode, flags: &flags)
        }
        return (finish(sine), finish(cosine))
    }
}
