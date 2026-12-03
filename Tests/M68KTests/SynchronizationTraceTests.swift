import Testing
@testable import M68K

// MC68040UM 8.2.6, p. 8-10: integer synchronization instructions trace under T0.
private let synchronizationPrograms: [[UInt16]] = [
    [0x4E71],                         // NOP
    [0x4E72, 0x2700],                 // STOP, clearing trace bits
    [0x4E60], [0x4E68],               // MOVE A0,USP / USP,A0
    [0x4E7A, 0x0000], [0x4E7B, 0x0000], // MOVEC SFC,D0 / D0,SFC
    [0x0E10, 0x1000], [0x0E10, 0x1800], // MOVES.B (A0),D1 / D1,(A0)
    [0x0E50, 0x1000], [0x0E90, 0x1800], // MOVES.W / MOVES.L
    [0x0AD0, 0x0040], [0x0CD0, 0x0040], [0x0ED0, 0x0040], // CAS
    [0x0CFC, 0x8080, 0x90C1], [0x0EFC, 0x8080, 0x90C1], // CAS2
    [0xF488], [0xF490], [0xF498],       // CINVL/P/A
    [0xF4A8], [0xF4B0], [0xF4B8],       // CPUSHL/P/A
    [0xF500], [0xF508], [0xF510], [0xF518], // PFLUSH variants
    [0xF548], [0xF568]                  // PTESTW / PTESTR
]

private func synchronizationSetup(_ words: [UInt16]) throws -> (MC68040, TestBus) {
    var bus = TestBus()
    for (index, word) in words.enumerated() {
        try bus.writeWord(word, at: 0x1000 + UInt32(index * 2))
    }
    try bus.writeLong(0x2000, at: 9 * 4)
    try bus.writeLong(0x2200, at: 8 * 4)
    try bus.writeLong(0x11223344, at: 0x3000)
    try bus.writeLong(0x55667788, at: 0x4000)
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.statusRegister = 0x2700
    cpu.interruptStackPointer = 0x8000
    cpu.userStackPointer = 0x9000
    cpu[address: 0] = 0x3000
    cpu[address: 1] = 0x4000
    cpu[data: 1] = 0xAABBCCDD
    return (cpu, bus)
}

@Test func synchronizationTraceFramesAndExecution() throws {
    for words in synchronizationPrograms {
        let (initial, initialBus) = try synchronizationSetup(words)
        var reference = initial, referenceBus = initialBus
        try reference.step(memory: &referenceBus)
        for trace: UInt16 in [0, 0x4000, 0x8000] {
            for run in [false, true] {
                var cpu = initial, bus = initialBus
                cpu.statusRegister |= trace
                if run {
                    var executed = 0
                    try cpu.run(memory: &bus, instructions: 1, executed: &executed)
                    #expect(executed == 1)
                } else { try cpu.step(memory: &bus) }
                let traced = trace != 0
                #expect(cpu.programCounter == (traced ? 0x2000 : reference.programCounter))
                #expect(cpu.interruptStackPointer == (traced ? 0x7FF4 : 0x8000))
                #expect(cpu.stopped == (traced ? false : reference.stopped))
                #expect(cpu.statusRegister == reference.statusRegister)
                #expect(cpu.userStackPointer == reference.userStackPointer)
                for register in 0..<7 {
                    #expect(cpu[data: register] == reference[data: register])
                    #expect(cpu[address: register] == reference[address: register])
                }
                #expect(cpu.sourceFunctionCode == reference.sourceFunctionCode)
                #expect(cpu.mmuStatusRegister == reference.mmuStatusRegister)
                #expect(try bus.readLong(at: 0x3000) == referenceBus.readLong(at: 0x3000))
                #expect(try bus.readLong(at: 0x4000) == referenceBus.readLong(at: 0x4000))
                if traced {
                    let savedStatus = reference.statusRegister | (words[0] == 0x4E72 ? 0 : trace)
                    #expect(try bus.readWord(at: 0x7FF4) == savedStatus)
                    #expect(try bus.readLong(at: 0x7FF6) == reference.programCounter)
                    #expect(try bus.readWord(at: 0x7FFA) == 0x2024)
                    #expect(try bus.readLong(at: 0x7FFC) == 0x1000)
                }
            }
        }
    }
}

@Test func synchronizationTraceDoesNotFollowPrivilegeViolation() throws {
    for words in synchronizationPrograms where ![0x4E71, 0x0AD0, 0x0CD0, 0x0ED0, 0x0CFC, 0x0EFC].contains(words[0]) {
        for trace: UInt16 in [0x4000, 0x8000] {
            var (cpu, bus) = try synchronizationSetup(words)
            cpu.statusRegister = trace
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x2200)
            #expect(cpu.interruptStackPointer == 0x7FF8)
            #expect(try bus.readLong(at: 0x7FFA) == 0x1000)
            #expect(try bus.readWord(at: 0x7FFE) == 0x0020)
            #expect(!cpu.stopped)
        }
    }
}

@Test func synchronizationTracePreservesEarlierModelBehavior() throws {
    for model: MC68040.Model in [.mc68020, .mc68030] {
        for words in synchronizationPrograms where words[0] < 0xF000 {
            let (initial, initialBus) = try synchronizationSetup(words)
            var cpu = MC68040(model: model, floatingPointUnit: .none), bus = initialBus
            cpu.programCounter = initial.programCounter
            cpu.interruptStackPointer = initial.interruptStackPointer
            cpu.userStackPointer = initial.userStackPointer
            cpu[address: 0] = initial[address: 0]
            cpu[address: 1] = initial[address: 1]
            cpu.statusRegister = 0x6700
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x1000 + UInt32(words.count * 2))
            #expect(cpu.interruptStackPointer == 0x8000)
        }
    }
}
