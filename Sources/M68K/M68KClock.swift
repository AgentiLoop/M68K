// Manual: none: host conversion between CPU clocks, instructions and time.

/// The frequency of the clock a CPU runs from, for converting between CPU clocks,
/// instructions and time. It holds no machine's behaviour: the machine picks a frequency
/// (any value, or one of the constants below) and paces its CPU with the conversions.
///
/// `MC68000.step` returns each instruction's time in CPU clocks, so `seconds(forClocks:)`
/// gives its duration and `clocks(inSeconds:)` the budget of a time slice. `MC68020`,
/// `MC68030` and `MC68040` are untimed; for them `instructions(inSeconds:clocksPerInstruction:)`
/// gives the count to pass to `run`, with the average number of clocks per instruction as the
/// machine has calibrated it for its processor and memory speed.
public struct M68KClock: Equatable, Sendable {
    public var hertz: Double

    @inlinable public init(hertz: Double) {
        precondition(hertz > 0)
        self.hertz = hertz
    }

    @inlinable public init(megahertz: Double) {
        self.init(hertz: megahertz * 1_000_000)
    }

    @inlinable public var megahertz: Double { hertz / 1_000_000 }

    /// The time `clocks` CPU clocks take.
    @inlinable public func seconds(forClocks clocks: Int) -> Double { Double(clocks) / hertz }

    /// The whole CPU clocks in `seconds`. The fraction lost is the caller's to carry over.
    @inlinable public func clocks(inSeconds seconds: Double) -> Int { Int(seconds * hertz) }

    /// The whole instructions in `seconds` at `clocksPerInstruction` clocks each on average.
    @inlinable public func instructions(inSeconds seconds: Double, clocksPerInstruction: Double) -> Int {
        precondition(clocksPerInstruction > 0)
        return Int(seconds * hertz / clocksPerInstruction)
    }
}

/// Frequencies of 68000-family CPUs in computers and game systems, named by their value in
/// megahertz. Those derived from a video crystal are exact; the round ones are the nominal
/// figures the machines were sold with.
extension M68KClock {
    /// 28.37516 MHz ÷ 4: Amiga with a 68000, PAL.
    public static let mhz7_09379 = M68KClock(hertz: 28_375_160.0 / 4)
    /// 28.63636 MHz ÷ 4, twice the NTSC colour subcarrier: Amiga with a 68000, NTSC.
    public static let mhz7_15909 = M68KClock(hertz: 315_000_000.0 / 88 * 2)
    /// 53.203424 MHz ÷ 7: Sega Mega Drive, PAL.
    public static let mhz7_600489 = M68KClock(hertz: 53_203_424.0 / 7)
    /// 53.693175 MHz ÷ 7: Sega Genesis/Mega Drive, NTSC.
    public static let mhz7_670454 = M68KClock(hertz: 315_000_000.0 / 88 * 15 / 7)
    /// 15.6672 MHz ÷ 2: Macintosh 128K to Macintosh Classic.
    public static let mhz7_8336 = M68KClock(hertz: 7_833_600)
    /// Atari ST.
    public static let mhz8 = M68KClock(hertz: 8_000_000)
    /// Sharp X68000; Sega System 16 and Capcom CPS-1 arcade boards.
    public static let mhz10 = M68KClock(hertz: 10_000_000)
    /// 24 MHz ÷ 2: SNK Neo Geo.
    public static let mhz12 = M68KClock(hertz: 12_000_000)
    /// Sega CD/Mega-CD.
    public static let mhz12_5 = M68KClock(hertz: 12_500_000)
    /// 26.590906 MHz ÷ 2: Atari Jaguar's 68000.
    public static let mhz13_295453 = M68KClock(hertz: 13_295_453)
    /// 28.37516 MHz ÷ 2: Amiga 1200 (68EC020), PAL.
    public static let mhz14_18758 = M68KClock(hertz: 28_375_160.0 / 2)
    /// 28.63636 MHz ÷ 2: Amiga 1200 (68EC020), NTSC.
    public static let mhz14_31818 = M68KClock(hertz: 315_000_000.0 / 88 * 4)
    /// Macintosh II, IIx, IIcx, SE/30 and LC.
    public static let mhz15_6672 = M68KClock(hertz: 15_667_200)
    /// Macintosh Portable; Amiga 3000 (16 MHz model); Atari Falcon030.
    public static let mhz16 = M68KClock(hertz: 16_000_000)
    /// Macintosh IIsi.
    public static let mhz20 = M68KClock(hertz: 20_000_000)
    /// Macintosh IIci and Quadra 700; Amiga 3000; NeXT Computer, NeXTcube and NeXTstation.
    public static let mhz25 = M68KClock(hertz: 25_000_000)
    /// Macintosh Quadra 950; NeXTstation Turbo.
    public static let mhz33 = M68KClock(hertz: 33_000_000)
    /// Macintosh IIfx and Quadra 840AV.
    public static let mhz40 = M68KClock(hertz: 40_000_000)
}
