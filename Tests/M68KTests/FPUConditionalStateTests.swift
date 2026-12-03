import Testing
@testable import M68K

// MC68040UM section 9.8, page 9-39: conditional instructions preserve the
// 68040 null state, unlike the MC68881/MC68882. Observe state through FSAVE.
private let conditionalPrograms: [[UInt16]] = [
    [0xF280, 0x0000],             // FNOP / FBF.W
    [0xF28F, 0x0002],             // FBT.W to the next instruction
    [0xF2CF, 0x0000, 0x0004],     // FBT.L to the next instruction
    [0xF240, 0x000F],             // FST D0
    [0xF240, 0x0000],             // FSF D0
    [0xF248, 0x000F, 0x0002],     // FDBT D0 (no decrement)
    [0xF248, 0x0000, 0x0002],     // FDBF D0 (decrement and branch)
    [0xF27C, 0x0000],             // FTRAPF
    [0xF27A, 0x0000, 0x1234],     // FTRAPF.W
    [0xF27B, 0x0000, 0x1234, 0x5678]
]

private func conditionalCPU(_ configuration: Int) -> MC68040 {
    if configuration == 4 { return MC68040() }
    return MC68040(model: configuration < 2 ? .mc68020 : .mc68030,
                   floatingPointUnit: configuration % 2 == 0 ? .mc68881 : .mc68882)
}

private func install(_ words: [UInt16], in bus: inout TestBus, at address: UInt32 = 0x1000) throws {
    for (index, word) in words.enumerated() {
        try bus.writeWord(word, at: address + UInt32(index * 2))
    }
}

@Test(arguments: 0..<5) func conditionalFPUStateAfterReset(_ configuration: Int) throws {
    for words in conditionalPrograms {
        var cpu = conditionalCPU(configuration)
        var bus = TestBus()
        try install(words + [0xF310], in: &bus) // FSAVE (A0)
        cpu.programCounter = 0x1000
        cpu[address: 0] = 0x3000
        cpu[data: 0] = 2
        cpu.floatingPointInstructionAddress = 0xABCD
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x1000 + UInt32(words.count * 2))
        #expect(cpu.floatingPointInstructionAddress == 0xABCD)
        try cpu.step(memory: &bus)
        let expected: UInt32 = configuration == 4 ? 0 : configuration % 2 == 0 ? 0x1F18_0000 : 0x1F38_0000
        #expect(try bus.readLong(at: 0x3000) == expected)
    }
}

@Test(arguments: 0..<5) func conditionalFPUStateAfterNullRestore(_ configuration: Int) throws {
    for words in conditionalPrograms {
        var cpu = conditionalCPU(configuration)
        var bus = TestBus()
        // Activate via control transfer, restore null, then execute conditional and save.
        try install([0xF200, 0xB000, 0xF350] + words + [0xF311], in: &bus)
        cpu.programCounter = 0x1000
        cpu[address: 0] = 0x3000
        cpu[address: 1] = 0x4000
        try cpu.step(memory: &bus)
        #expect(!cpu.floatingPointNull)
        try cpu.step(memory: &bus)
        #expect(cpu.floatingPointNull)
        try cpu.step(memory: &bus)
        try cpu.step(memory: &bus)
        let expected: UInt32 = configuration == 4 ? 0 : configuration % 2 == 0 ? 0x1F18_0000 : 0x1F38_0000
        #expect(try bus.readLong(at: 0x4000) == expected)
    }
}

@Test(arguments: 0..<5) func conditionalFPUStateForTakenTrap(_ configuration: Int) throws {
    var cpu = conditionalCPU(configuration)
    var bus = TestBus()
    try install([0xF27C, 0x000F], in: &bus) // FTRAPT
    try install([0xF310], in: &bus, at: 0x2000) // handler: FSAVE (A0)
    try bus.writeLong(0x2000, at: 7 * 4)
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu[address: 0] = 0x3000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000)
    #expect(try bus.readLong(at: 0x7FF6) == 0x1004)
    try cpu.step(memory: &bus)
    let expected: UInt32 = configuration == 4 ? 0 : configuration % 2 == 0 ? 0x1F18_0000 : 0x1F38_0000
    #expect(try bus.readLong(at: 0x3000) == expected)
}
