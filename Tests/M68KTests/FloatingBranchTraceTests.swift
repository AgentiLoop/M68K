import Testing
@testable import M68K

// MC68040UM 8.2.6, p. 8-10: FBcc (taken), FDBcc (always) under T0.
// Earlier-model cases preserve the existing coprocessor trace behavior.
@Test func floatingBranchTraceAtFallThrough() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for long in [false, true] {
            for equal in [false, true] {
                for trace: UInt16 in [0, 0x4000, 0x8000] {
                    var bus = TestBus()
                    try bus.writeWord(long ? 0xF2C1 : 0xF281, at: 0x1000) // FBEQ
                    if long { try bus.writeLong(4, at: 0x1002) }
                    else { try bus.writeWord(2, at: 0x1002) }
                    try bus.writeLong(0x2000, at: 9 * 4)
                    var cpu = MC68040(model: model, floatingPointUnit: model == .mc68040 ? .onChip : .mc68882)
                    cpu.programCounter = 0x1000
                    cpu.interruptStackPointer = 0x8000
                    cpu.statusRegister = 0x2000 | trace
                    cpu.floatingPointStatus = equal ? 0x0400_0000 : 0
                    let sr = cpu.statusRegister
                    try cpu.step(memory: &bus)
                    let fallThrough: UInt32 = long ? 0x1006 : 0x1004
                    let traced = trace == 0x8000 || (trace == 0x4000 && model == .mc68040 && equal)
                    #expect(cpu.programCounter == (traced ? 0x2000 : fallThrough))
                    #expect(cpu.interruptStackPointer == (traced ? 0x7FF4 : 0x8000))
                    if traced {
                        #expect(try bus.readWord(at: 0x7FF4) == sr)
                        #expect(try bus.readLong(at: 0x7FF6) == fallThrough)
                        #expect(try bus.readWord(at: 0x7FFA) == 0x2024)
                        #expect(try bus.readLong(at: 0x7FFC) == 0x1000)
                        #expect(cpu.statusRegister & 0xC000 == 0)
                    }
                }
            }
        }
    }
}

@Test func floatingDecrementBranchTrace() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for equal in [false, true] {
            for count: UInt32 in [0, 1, 0xFFFF] {
                for displacement: UInt16 in [2, 8] {
                    for trace: UInt16 in [0, 0x4000, 0x8000] {
                        var bus = TestBus()
                        try bus.writeWord(0xF248, at: 0x1000) // FDBEQ D0
                        try bus.writeWord(1, at: 0x1002)
                        try bus.writeWord(displacement, at: 0x1004)
                        try bus.writeLong(0x2000, at: 9 * 4)
                        var cpu = MC68040(model: model, floatingPointUnit: model == .mc68040 ? .onChip : .mc68882)
                        cpu.programCounter = 0x1000
                        cpu.interruptStackPointer = 0x8000
                        cpu.statusRegister = 0x2000 | trace
                        cpu.floatingPointStatus = equal ? 0x0400_0000 : 0
                        cpu[data: 0] = 0xCAFE0000 | count
                        let sr = cpu.statusRegister
                        try cpu.step(memory: &bus)
                        let taken = !equal && count != 0
                        let destination: UInt32 = taken ? 0x1004 + UInt32(displacement) : 0x1006
                        let traced = trace == 0x8000 || (trace == 0x4000 && (model == .mc68040 || destination != 0x1006))
                        #expect(cpu.programCounter == (traced ? 0x2000 : destination))
                        #expect(cpu[data: 0] == 0xCAFE0000 | (equal ? count : (count &- 1) & 0xFFFF))
                        #expect(cpu.interruptStackPointer == (traced ? 0x7FF4 : 0x8000))
                        if traced {
                            #expect(try bus.readWord(at: 0x7FF4) == sr)
                            #expect(try bus.readLong(at: 0x7FF6) == destination)
                            #expect(try bus.readWord(at: 0x7FFA) == 0x2024)
                            #expect(try bus.readLong(at: 0x7FFC) == 0x1000)
                            #expect(cpu.statusRegister & 0xC000 == 0)
                        }
                    }
                }
            }
        }
    }
}
