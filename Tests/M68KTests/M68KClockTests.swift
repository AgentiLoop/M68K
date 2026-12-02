import Testing
import M68K

@Test func clockConvertsBetweenClocksInstructionsAndTime() {
    let classic = M68KClock.mhz7_8336
    #expect(classic.hertz == 7_833_600 && classic.megahertz == 7.8336)
    #expect(classic.clocks(inSeconds: 1.0 / 60) == 130_560)
    #expect(classic.seconds(forClocks: 7_833_600) == 1)
    #expect(M68KClock(megahertz: 25) == .mhz25)
    #expect(M68KClock.mhz25.instructions(inSeconds: 1, clocksPerInstruction: 2) == 12_500_000)
    #expect(M68KClock.mhz40.instructions(inSeconds: 0.5, clocksPerInstruction: 2.5) == 8_000_000)
}

@Test func clockConstantsDerivedFromVideoCrystals() {
    #expect(abs(M68KClock.mhz7_15909.hertz - 28_636_363.6 / 4) < 1)
    #expect(M68KClock.mhz7_09379.hertz == 7_093_790)
    #expect(abs(M68KClock.mhz7_670454.hertz - 53_693_175.0 / 7) < 2)
    #expect(abs(M68KClock.mhz7_600489.megahertz - 7.600489) < 0.000001)
    #expect(M68KClock.mhz14_31818.hertz == 2 * M68KClock.mhz7_15909.hertz)
    #expect(M68KClock.mhz14_18758.hertz == 2 * M68KClock.mhz7_09379.hertz)
}
