import Testing
@testable import M68K

// The groundwork of the 68040 block compiler: the register block round-trips the processor's
// registers, and AArch64 code made by ARM64Assembler, installed in the CodeArena, runs on it.

private func loaded() -> MC68040 {
    var cpu = MC68040()
    for index in 0..<8 { cpu[data: index] = 0x1000_0000 &* UInt32(index) &+ 0x11 }
    for index in 0..<7 { cpu[address: index] = 0x2000_0000 &+ UInt32(index) &* 0x100 }
    cpu.userStackPointer = 0x0000_7000
    cpu.interruptStackPointer = 0x0000_8000
    cpu.masterStackPointer = 0x0000_9000
    cpu.programCounter = 0x0400_1234
    return cpu
}

@Test(arguments: [UInt16(0x0000), 0x2000, 0x3000, 0x2715])
func registerBlockRoundTripsEveryModesA7(status: UInt16) {
    var cpu = loaded()
    cpu.statusRegister = status
    let block = MC68040RegisterBlock()
    block.load(from: cpu)
    #expect(block[address: 7] == cpu[address: 7])
    #expect(block.status == status)
    #expect(block.programCounter == 0x0400_1234)

    var back = cpu
    block.store(into: &back)
    #expect(back == cpu)

    // Changes come back, the stack pointer SR selects among them; SR's mode bits do not.
    block[data: 3] = 0xDEAD_BEEF
    block[address: 2] = 0xCAFE_0000
    block[address: 7] = 0x0000_6000
    block.programCounter = 0x0400_2000
    block.status = status ^ 0x2000 | 0x001F
    block.store(into: &back)
    #expect(back[data: 3] == 0xDEAD_BEEF && back[address: 2] == 0xCAFE_0000)
    #expect(back[address: 7] == 0x0000_6000)
    #expect(back.programCounter == 0x0400_2000)
    #expect(back.statusRegister == status & 0xFF00 | 0x001F)
    let stacks = [back.userStackPointer, back.interruptStackPointer, back.masterStackPointer]
    #expect(stacks.filter { $0 == 0x0000_6000 }.count == 1)
}

#if arch(arm64)
@Test func assembledCodeRunsOnTheRegisterBlock() throws {
    let arena = try #require(CodeArena(capacity: 1 << 16))
    var cpu = loaded()
    cpu[data: 1] = 10
    cpu[data: 2] = 0xFFFF_FFF8
    let block = MC68040RegisterBlock()
    block.load(from: cpu)

    // D0 = D1 + 5; D2 = D2 + D1 with the carry out as the result; PC += 6.
    var a = ARM64Assembler(block: 0)
    a.ldr(8, 0, MC68040RegisterBlock.dataOffset + 4)
    a.addImm(9, 8, 5)
    a.str(9, 0, MC68040RegisterBlock.dataOffset)
    a.ldr(10, 0, MC68040RegisterBlock.dataOffset + 8)
    a.emit(0x2B08_014A) // adds w10, w10, w8
    a.str(10, 0, MC68040RegisterBlock.dataOffset + 8)
    a.cset(11, ARM64Assembler.cs)
    a.ldr(12, 0, MC68040RegisterBlock.pcOffset)
    a.addImm(12, 12, 6)
    a.str(12, 0, MC68040RegisterBlock.pcOffset)
    a.movReg(0, 11)
    a.ret()
    a.resolve()
    let entry = arena.install(a.code, prefix: [0x70, 0x05, 0xD4, 0x81])
    #expect(entry.load(fromByteOffset: -4, as: UInt8.self) == 0x70)

    let run = unsafeBitCast(entry, to: (@convention(c) (UnsafeMutableRawPointer) -> UInt32).self)
    #expect(run(block.base) == 1)
    block.store(into: &cpu)
    #expect(cpu[data: 0] == 15)
    #expect(cpu[data: 1] == 10)
    #expect(cpu[data: 2] == 2)
    #expect(cpu.programCounter == 0x0400_123A)
    #expect(cpu[address: 7] == loaded()[address: 7])
}

@Test func codeArenaStartsOverWhenFull() throws {
    let arena = try #require(CodeArena(capacity: 64))
    var a = ARM64Assembler()
    a.movImm(0, 42)
    a.ret()
    let first = arena.install(a.code)
    for _ in 0..<7 { _ = arena.install(a.code) }
    #expect(arena.generation == 0 && arena.bytesUsed == 64)
    let again = arena.install(a.code)
    #expect(arena.generation == 1 && again == first)
    let run = unsafeBitCast(again, to: (@convention(c) () -> UInt32).self)
    #expect(run() == 42)
}
#endif
