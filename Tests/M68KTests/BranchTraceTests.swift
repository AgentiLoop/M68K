import Testing
@testable import M68K

// MC68040UM 8.2.6, p. 8-10: Bcc/DBcc trace under T0 when taken.
// A taken branch may have the same destination as ordinary fall-through.
@Test func integerBranchTraceAtFallThrough() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for long in [false, true] {
            for equal in [false, true] {
                for trace: UInt16 in [0, 0x4000, 0x8000] {
                    var bus = TestBus()
                    try bus.writeWord(long ? 0x67FF : 0x6700, at: 0x1000) // BEQ
                    if long { try bus.writeLong(4, at: 0x1002) }
                    else { try bus.writeWord(2, at: 0x1002) }
                    try bus.writeLong(0x2000, at: 9 * 4)
                    var cpu = MC68040(model: model, floatingPointUnit: .none)
                    cpu.programCounter = 0x1000
                    cpu.interruptStackPointer = 0x8000
                    cpu.statusRegister = 0x2000 | trace | (equal ? 4 : 0)
                    let sr = cpu.statusRegister
                    try cpu.step(memory: &bus)
                    let fallThrough: UInt32 = long ? 0x1006 : 0x1004
                    let traced = trace == 0x8000 || (trace == 0x4000 && equal)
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

@Test func decrementBranchTraceAtFallThrough() throws {
    for model: MC68040.Model in [.mc68020, .mc68030, .mc68040] {
        for equal in [false, true] {
            for count: UInt32 in [0, 1, 0xFFFF] {
                for trace: UInt16 in [0, 0x4000, 0x8000] {
                    var bus = TestBus()
                    try bus.writeWord(0x57C8, at: 0x1000) // DBEQ D0,+2
                    try bus.writeWord(2, at: 0x1002)
                    try bus.writeLong(0x2000, at: 9 * 4)
                    var cpu = MC68040(model: model, floatingPointUnit: .none)
                    cpu.programCounter = 0x1000
                    cpu.interruptStackPointer = 0x8000
                    cpu.statusRegister = 0x2000 | trace | (equal ? 4 : 0)
                    cpu[data: 0] = 0xCAFE0000 | count
                    try cpu.step(memory: &bus)
                    let taken = !equal && count != 0
                    let traced = trace == 0x8000 || (trace == 0x4000 && taken)
                    #expect(cpu.programCounter == (traced ? 0x2000 : 0x1004))
                    #expect(cpu[data: 0] == 0xCAFE0000 | (equal ? count : (count &- 1) & 0xFFFF))
                    #expect(cpu.interruptStackPointer == (traced ? 0x7FF4 : 0x8000))
                    if traced {
                        #expect(try bus.readLong(at: 0x7FF6) == 0x1004)
                        #expect(try bus.readWord(at: 0x7FFA) == 0x2024)
                        #expect(try bus.readLong(at: 0x7FFC) == 0x1000)
                    }
                }
            }
        }
    }
}
