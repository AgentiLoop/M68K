import Testing
import M68K

// The MC68060 against Motorola's M68060 User's Manual (MC68060UM) and "Porting software
// from an MC68040 to an MC68060" (MC68060RPT).

private func put16(_ bus: inout TestBus, _ words: [UInt16], at address: Int) {
    for (offset, word) in words.enumerated() {
        bus.ram[address + offset * 2] = UInt8(word >> 8)
        bus.ram[address + offset * 2 + 1] = UInt8(truncatingIfNeeded: word)
    }
}
private func put32(_ bus: inout TestBus, _ value: UInt32, _ address: Int) {
    put16(&bus, [UInt16(value >> 16), UInt16(truncatingIfNeeded: value)], at: address)
}
private func get16(_ bus: TestBus, _ address: Int) -> UInt16 {
    UInt16(bus.ram[address]) << 8 | UInt16(bus.ram[address + 1])
}
private func get32(_ bus: TestBus, _ address: Int) -> UInt32 {
    UInt32(get16(bus, address)) << 16 | UInt32(get16(bus, address + 2))
}

private let programAddress = 0x2000
private let stackTop: UInt32 = 0x8000
/// Every vector N points at its own handler address, so the vector taken can be read off PC.
private func handler(_ vector: Int) -> UInt32 { UInt32(0x10000 + vector * 0x10) }

private func machine(_ program: [UInt16], hasFloatingPointUnit: Bool = true) -> (MC68060, TestBus) {
    var bus = TestBus()
    for vector in 2..<256 { put32(&bus, handler(vector), vector * 4) }
    put16(&bus, program, at: programAddress)
    var cpu = MC68060(hasFloatingPointUnit: hasFloatingPointUnit)
    cpu.programCounter = UInt32(programAddress)
    cpu.supervisorStackPointer = stackTop
    cpu.statusRegister = 0x2700
    return (cpu, bus)
}

@Test func mc68060IdentifiesItselfThroughThePCR() throws {
    // MOVEC PCR,D0; MOVEC D1,PCR; MOVEC PCR,D2
    var (cpu, bus) = machine([0x4E7A, 0x0808, 0x4E7B, 0x1808, 0x4E7A, 0x2808])
    cpu[data: 1] = 0xFFFF_FFFF
    for _ in 0..<3 { try cpu.step(memory: &bus) }
    #expect(cpu[data: 0] == 0x0430_0100)                  // MC68060, revision 1
    #expect(cpu[data: 2] == 0x0430_0183)                  // only EDEBUG, DFP and ESS are written
    put32(&bus, stackTop, 0)
    put32(&bus, UInt32(programAddress), 4)
    try cpu.reset(memory: &bus)
    #expect(cpu.processorConfigurationRegister == 0x0430_0100)
    let lowCost = MC68060(hasFloatingPointUnit: false, revision: 6)
    #expect(lowCost.processorConfigurationRegister == 0x0431_0600)
}

@Test func mc68060ControlRegistersKeepTheirMC68060Bits() throws {
    // MOVEC D0,CACR; MOVEC CACR,D1; MOVEC D4,TC; MOVEC TC,D2; MOVEC D0,BUSCR; MOVEC BUSCR,D3
    var (cpu, bus) = machine([0x4E7B, 0x0002, 0x4E7A, 0x1002, 0x4E7B, 0x4003, 0x4E7A, 0x2003,
                              0x4E7B, 0x0008, 0x4E7A, 0x3008])
    cpu[data: 0] = 0xFFFF_FFFF
    cpu[data: 4] = 0xFFFF_7FFF   // all but E, which would turn translation on
    for _ in 0..<6 { try cpu.step(memory: &bus) }
    #expect(cpu[data: 1] == 0xF880_E000)   // CABC and CUBC read as zero
    #expect(cpu[data: 2] == 0x0000_7FFE)
    #expect(cpu[data: 3] == 0xF000_0000)
}

@Test func mc68060KeepsTheMC68040ControlRegisters() throws {
    // MOVEC D1,MSP; MOVEC MSP,D2; MOVEC D1,ISP; MOVEC ISP,D3; MOVEC D1,MMUSR; MOVEC MMUSR,D4
    var (cpu, bus) = machine([0x4E7B, 0x1803, 0x4E7A, 0x2803, 0x4E7B, 0x1804, 0x4E7A, 0x3804,
                              0x4E7B, 0x1805, 0x4E7A, 0x4805])
    cpu[data: 1] = 0x6000
    for _ in 0..<6 { try cpu.step(memory: &bus) }
    #expect(cpu.masterStackPointer == 0x6000 && cpu[data: 2] == 0x6000)
    #expect(cpu.interruptStackPointer == 0x6000 && cpu[data: 3] == 0x6000)
    #expect(cpu.mmuStatusRegister == 0x6000 && cpu[data: 4] == 0x6000)
}

@Test func mc68060MovecOfCAARIsIllegalAsOnTheMC68040() throws {
    var (cpu, bus) = machine([0x4E7A, 0x0802])
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == handler(4))
    #expect(get32(bus, Int(stackTop) - 6) == UInt32(programAddress) && get16(bus, Int(stackTop) - 2) == 4 * 4)
}

@Test func mc68060KeepsTheMasterStackAndTheThrowawayFrame() throws {
    // MOVE #$3700,SR (S and M set); MOVE.L D0,-(A7) goes to MSP.
    var (cpu, bus) = machine([0x46FC, 0x3700, 0x2F00])
    cpu.masterStackPointer = 0x6000
    cpu[data: 0] = 0xCAFE_F00D
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu.masterStackPointer == 0x5FFC && get32(bus, 0x5FFC) == 0xCAFE_F00D && cpu.interruptStackPointer == stackTop)
    #expect(try cpu.interrupt(level: 7, memory: &bus))
    // Format $0 on the master stack, format $1 throwaway on the interrupt stack, M cleared.
    #expect(cpu.masterStackPointer == 0x5FF4 && get16(bus, 0x5FF4 + 6) == 31 * 4)
    #expect(cpu.interruptStackPointer == stackTop - 8 && get16(bus, Int(stackTop) - 2) == 0x1000 | 31 * 4)
    #expect(cpu.statusRegister == 0x2708 && cpu.programCounter == handler(31))   // N from the MOVE
}

@Test func mc68060KeepsBothTraceBits() throws {
    // MOVE #$E700,SR keeps T1 and T0; NOP is then traced with a format $2 frame.
    var (cpu, bus) = machine([0x46FC, 0xE700, 0x4E71])
    try cpu.step(memory: &bus)
    #expect(cpu.statusRegister == 0xE700)
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 12
    #expect(cpu.programCounter == handler(9) && get16(bus, frame + 6) == 0x2000 | 9 * 4)
    #expect(get32(bus, frame + 2) == UInt32(programAddress + 6) && get32(bus, frame + 8) == UInt32(programAddress + 4))
    // T0 alone traces a change of flow (BRA.W) but not MOVEQ (NOP synchronizes, so T0 traces it).
    (cpu, bus) = machine([0x7001, 0x6000, 0x0002])
    cpu.statusRegister = 0x6700
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == UInt32(programAddress + 2))
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == handler(9))
}

@Test func mc68060RunsTheUnimplementedIntegerInstructionsByDefault() throws {
    // MULU.L D1,D2:D3 (64-bit product); MOVEP.W D0,(0,A0); CAS2.L D0:D1,D2:D3,(A0):(A1)
    var (cpu, bus) = machine([0x4C01, 0x3402, 0x0188, 0x0000, 0x0EFC, 0x8080, 0x90C1])
    cpu[data: 1] = 0x1_0000; cpu[data: 3] = 0x1234_5678; cpu[data: 0] = 0xABCD
    cpu[address: 0] = 0x4000; cpu[address: 1] = 0x4100
    try cpu.step(memory: &bus)
    #expect(cpu[data: 2] == 0x1234 && cpu[data: 3] == 0x5678_0000)
    try cpu.step(memory: &bus)
    #expect(bus.ram[0x4000] == 0xAB && bus.ram[0x4002] == 0xCD)
    cpu[data: 0] = get32(bus, 0x4000); cpu[data: 1] = 0; cpu[data: 2] = 0x1111; cpu[data: 3] = 0x2222
    try cpu.step(memory: &bus)
    #expect(get32(bus, 0x4000) == 0x1111 && get32(bus, 0x4100) == 0x2222 && cpu.programCounter == UInt32(programAddress + 14))
}

@Test(arguments: [
    [UInt16(0x4C01), 0x3402],        // MULU.L D1,D2:D3
    [0x4C41, 0x3402],                // DIVU.L D1,D2:D3 (64-bit dividend)
    [0x0188, 0x0000],                // MOVEP.W D0,(0,A0)
    [0x00D0, 0x1000],                // CMP2.B (A0),D1
    [0x0EFC, 0x8080, 0x90C1],        // CAS2.L
    [0x0ED0, 0x0040],                // CAS.L D0,D1,(A0) with A0 misaligned
])
func mc68060TakesTheUnimplementedIntegerInstructionException(program: [UInt16]) throws {
    var (cpu, bus) = machine(program)
    cpu.takesUnimplementedInstructionExceptions = true
    cpu[data: 1] = 7; cpu[address: 0] = 0x4002; cpu[address: 1] = 0x4100
    let before = (cpu[data: 2], cpu[data: 3])
    try cpu.step(memory: &bus)
    // Vector 61, format $0, the PC of the instruction; nothing else changed.
    #expect(cpu.programCounter == handler(61))
    #expect(get32(bus, Int(stackTop) - 6) == UInt32(programAddress) && get16(bus, Int(stackTop) - 2) == 61 * 4)
    #expect((cpu[data: 2], cpu[data: 3]) == before)
}

@Test func mc68060RunsTheImplementedFormsInHardware() throws {
    // MULU.L D1,D3 (32-bit product), DIVU.L D1,D3 (32-bit dividend), aligned CAS.L D0,D1,(A0)
    var (cpu, bus) = machine([0x4C01, 0x3000, 0x4C41, 0x3003, 0x0ED0, 0x0040])
    cpu.takesUnimplementedInstructionExceptions = true
    cpu[data: 1] = 3; cpu[data: 3] = 5; cpu[address: 0] = 0x4000; cpu[data: 0] = 0; cpu[data: 1] = 3
    try cpu.step(memory: &bus)
    #expect(cpu[data: 3] == 15)
    try cpu.step(memory: &bus)
    #expect(cpu[data: 3] == 5)
    cpu[data: 1] = 0x77
    try cpu.step(memory: &bus)
    #expect(get32(bus, 0x4000) == 0x77 && cpu.programCounter == UInt32(programAddress + 12))
}

@Test func mc68060TakesTheFloatingPointUnimplementedInstructionException() throws {
    // FSIN FP0,FP1: vector 11, format $2, the next PC, no operand address; FPIAR set.
    var (cpu, bus) = machine([0xF200, 0x008E])
    cpu.takesUnimplementedInstructionExceptions = true
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 12
    #expect(cpu.programCounter == handler(11) && get16(bus, frame + 6) == 0x2000 | 11 * 4)
    #expect(get32(bus, frame + 2) == UInt32(programAddress + 4) && get32(bus, frame + 8) == 0)
    #expect(cpu.floatingPointInstructionAddress == UInt32(programAddress))
    // FSIN.L (8,A0),FP1 stacks the operand's address.
    (cpu, bus) = machine([0xF228, 0x408E, 0x0008])
    cpu.takesUnimplementedInstructionExceptions = true
    cpu[address: 0] = 0x4000
    try cpu.step(memory: &bus)
    #expect(get32(bus, frame + 2) == UInt32(programAddress + 6) && get32(bus, frame + 8) == 0x4008)
    // FMOVECR #0,FP0 and FSEQ D0 are unimplemented too.
    for program in [[UInt16(0xF200), 0x5C00], [0xF240, 0x0001]] {
        (cpu, bus) = machine(program)
        cpu.takesUnimplementedInstructionExceptions = true
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == handler(11) && get32(bus, frame + 2) == UInt32(programAddress + 4))
    }
}

@Test func mc68060TakesTheUnimplementedEffectiveAddressException() throws {
    // FMOVE.X #imm,FP0 and FMOVEM.X D0,-(A0) (a dynamic list): vector 60, format $0, this PC.
    for program in [[UInt16(0xF23C), 0x4800, 0x3FFF, 0, 0x8000, 0, 0, 0], [0xF220, 0xE800]] {
        var (cpu, bus) = machine(program)
        cpu.takesUnimplementedInstructionExceptions = true
        cpu[address: 0] = 0x4000
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == handler(60))
        #expect(get32(bus, Int(stackTop) - 6) == UInt32(programAddress) && get16(bus, Int(stackTop) - 2) == 60 * 4)
        #expect(cpu[address: 0] == 0x4000)
    }
}

@Test func mc68060RunsUnimplementedFloatingPointInstructionsByDefault() throws {
    // FMOVECR #$32,FP0 (1.0); FMOVE.X #imm,FP1
    var (cpu, bus) = machine([0xF200, 0x5C32, 0xF23C, 0x4880, 0x4000, 0, 0x8000, 0, 0, 0])
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[0] == MC68040.FPRegister(exponent: 0x3FFF, significand: 0x8000_0000_0000_0000))
    try cpu.step(memory: &bus)
    #expect(cpu.floatingPointRegisters[1] == MC68040.FPRegister(exponent: 0x4000, significand: 0x8000_0000_0000_0000))
    #expect(cpu.programCounter == UInt32(programAddress + 20))
}

@Test func mc68060FloatingPointDisabledHasTheFormat4Frame() throws {
    // MOVEC D0,PCR with DFP; FADD.L (A0),FP0
    var (cpu, bus) = machine([0x4E7B, 0x0808, 0xF210, 0x4022])
    cpu[data: 0] = 2
    cpu[address: 0] = 0x4000
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 16
    #expect(cpu.programCounter == handler(11) && get16(bus, frame + 6) == 0x4000 | 11 * 4)
    #expect(get32(bus, frame + 2) == UInt32(programAddress + 8))
    #expect(get32(bus, frame + 8) == 0x4000 && get32(bus, frame + 12) == UInt32(programAddress + 4))
    #expect(cpu[address: 0] == 0x4000)
}

@Test func mc68lc060TakesTheFloatingPointDisabledException() throws {
    // FMOVE.X FP0,-(A0): the operand's address is An-4 for an extended operand (8.2.4).
    var (cpu, bus) = machine([0xF220, 0x6800], hasFloatingPointUnit: false)
    cpu[address: 0] = 0x4000
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 16
    #expect(cpu.programCounter == handler(11) && get16(bus, frame + 6) == 0x402C)
    #expect(get32(bus, frame + 8) == 0x4000 - 4 && cpu[address: 0] == 0x4000)
}

@Test func mc68060SavesMC68040FloatingPointFramesByDefault() throws {
    // FSAVE -(A0) while NULL; FMOVE.L D0,FP0; FSAVE -(A0) while IDLE; FRESTORE (A0)+ twice.
    var (cpu, bus) = machine([0xF320, 0xF200, 0x4000, 0xF320, 0xF358, 0xF358])
    cpu[address: 0] = 0x4000
    for offset in stride(from: 0, to: 32, by: 4) { put32(&bus, 0xFFFF_FFFF, 0x4000 - 32 + offset) }
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 - 4 && get32(bus, 0x4000 - 4) == 0)
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 - 8 && get32(bus, 0x4000 - 8) == 0x4100_0000)
    try cpu.step(memory: &bus)   // IDLE
    #expect(cpu[address: 0] == 0x4000 - 4)
    cpu.floatingPointControl = 0x30
    try cpu.step(memory: &bus)   // NULL resets the FPU
    #expect(cpu[address: 0] == 0x4000 && cpu.floatingPointControl == 0)
}

@Test func mc68060FloatingPointFramesInTheMC68060Format() throws {
    var (cpu, bus) = machine([0xF320, 0xF200, 0x4000, 0xF320, 0xF358, 0xF358])
    cpu.usesMC68060ExceptionFrames = true
    cpu[address: 0] = 0x4000
    for offset in stride(from: 0, to: 32, by: 4) { put32(&bus, 0xFFFF_FFFF, 0x4000 - 32 + offset) }
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 - 12 && get32(bus, 0x4000 - 12) == 0 && get32(bus, 0x4000 - 4) == 0)
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 - 24 && get32(bus, 0x4000 - 24) == 0x0000_6000)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 - 12)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000)
}

@Test func mc68060RestoresEitherIdleFrameAndRejectsOthers() throws {
    // An MC68060 IDLE frame restores in the default mode too, and is 12 bytes long.
    var (cpu, bus) = machine([0xF358])
    cpu[address: 0] = 0x4000
    put32(&bus, 0x0000_6000, 0x4000)
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x4000 + 12 && cpu.programCounter == UInt32(programAddress + 2))
    // Frame format $41 in bits 15–8 is neither: format error with A0 unchanged.
    (cpu, bus) = machine([0xF358])
    cpu[address: 0] = 0x4000
    put32(&bus, 0x0000_4100, 0x4000)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == handler(14) && cpu[address: 0] == 0x4000)
}

@Test func mc68060ReturnsFromFormats02347AndRejectsTheOthers() throws {
    for (format, size) in [(0, 8), (2, 12), (3, 12), (4, 16), (7, 60)] {
        var (cpu, bus) = machine([0x4E73])
        let frame = Int(stackTop) - size
        put16(&bus, [0x2304], at: frame)
        put32(&bus, 0x3000, frame + 2)
        put16(&bus, [UInt16(format) << 12 | 0x8], at: frame + 6)
        cpu.supervisorStackPointer = UInt32(frame)
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x3000 && cpu.statusRegister == 0x2304 && cpu.supervisorStackPointer == stackTop)
    }
    for format in [5, 9, 0xB] {
        var (cpu, bus) = machine([0x4E73])
        put16(&bus, [UInt16(format) << 12], at: Int(stackTop) - 2)
        cpu.supervisorStackPointer = stackTop - 8
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == handler(14))
    }
}

@Test func mc68060KeepsPTest() throws {
    // PTESTR (A0) with TC disabled: the address is its own translation, R set.
    var (cpu, bus) = machine([0xF568])
    cpu[address: 0] = 0x1234_5678
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == UInt32(programAddress + 2) && cpu.mmuStatusRegister == 0x1234_5001)
}

@Test func mc68060LowPowerStop() throws {
    var (cpu, bus) = machine([0xF800, 0x01C0, 0x2500])
    try cpu.step(memory: &bus)
    #expect(cpu.isStopped && cpu.statusRegister == 0x2500 && cpu.programCounter == UInt32(programAddress + 6))
    #expect(try cpu.interrupt(level: 6, memory: &bus))
    #expect(!cpu.isStopped && cpu.programCounter == handler(30))
    // In user mode it is a privilege violation.
    (cpu, bus) = machine([0xF800, 0x01C0, 0x2500])
    cpu.userStackPointer = 0x7000
    cpu.statusRegister = 0x0000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == handler(8) && !cpu.isStopped)
}

@Test func mc68060ExceptionsShadowTheBusLock() throws {
    var (cpu, bus) = machine([0x4E40])
    cpu.busControlRegister = 0xA000_0000   // L and LE
    try cpu.step(memory: &bus)
    #expect(cpu.busControlRegister == 0x5000_0000)
}

/// `TestBus` with a bus error (/TEA) for physical $100000–$1FFFFF.
private struct TEABus: M68KBus {
    struct BusError: M68KAccessFault {
        let faultAddress: UInt32
        let faultIsWrite: Bool
    }
    var inner: TestBus
    func check(_ address: UInt32, write: Bool) throws {
        if (0x10_0000..<0x20_0000).contains(address) { throw BusError(faultAddress: address, faultIsWrite: write) }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try check(address, write: false); return try inner.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try check(address, write: false); return try inner.readWord(at: address) }
    mutating func longRead(at address: UInt32) throws -> UInt32 { try check(address, write: false); return try inner.longRead(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try check(address, write: true); try inner.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try check(address, write: true); try inner.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try check(address, write: true); try inner.writeLong(value, at: address) }
}

@Test func mc68060BusErrorHasTheMC68040FrameByDefault() throws {
    let (cpu0, inner) = machine([0x2010])   // MOVE.L (A0),D0 from $100000, which bus-errors.
    var cpu = cpu0
    var bus = TEABus(inner: inner)
    cpu[address: 0] = 0x10_0000
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 60
    #expect(cpu.programCounter == handler(2) && cpu.supervisorStackPointer == UInt32(frame))
    #expect(get16(bus.inner, frame + 6) == 0x7008 && get32(bus.inner, frame + 2) == UInt32(programAddress))
    #expect(get32(bus.inner, frame + 20) == 0x10_0000)
}

@Test func mc68060BusErrorHasTheFormat4FrameAndRestarts() throws {
    let (cpu0, inner) = machine([0x2010])
    var cpu = cpu0
    cpu.usesMC68060ExceptionFrames = true
    var bus = TEABus(inner: inner)
    cpu[address: 0] = 0x10_0000
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 16
    #expect(cpu.programCounter == handler(2) && cpu.supervisorStackPointer == UInt32(frame))
    #expect(get16(bus.inner, frame) == 0x2700 && get32(bus.inner, frame + 2) == UInt32(programAddress))
    #expect(get16(bus.inner, frame + 6) == 0x4008 && get32(bus.inner, frame + 8) == 0x10_0000)
    #expect(get32(bus.inner, frame + 12) == 0x0105_0020)   // RW read, TM supervisor data, RE
    // RTE runs the instruction again.
    put16(&bus.inner, [0x4E73], at: Int(handler(2)))
    cpu[address: 0] = 0x4000
    put32(&bus.inner, 0x600D_CAFE, 0x4000)
    try cpu.step(memory: &bus)
    try cpu.step(memory: &bus)
    #expect(cpu[data: 0] == 0x600D_CAFE && cpu.programCounter == UInt32(programAddress + 2))
}

/// 4 KB pages, supervisor tables at $20000/$20200/$20400: pages 0–31 identity except page 5
/// (invalid) and page 6 (write-protected); logical page $30 is physical $9000.
private func pagedMachine(_ program: [UInt16]) -> (MC68060, TestBus) {
    var (cpu, bus) = machine(program)
    put32(&bus, 0x0002_0202, 0x20000)
    put32(&bus, 0x0002_0402, 0x20200)
    for page in 0..<32 where page != 5 {
        put32(&bus, UInt32(page) << 12 | (page == 6 ? 5 : 1), 0x20400 + page * 4)
    }
    put32(&bus, 0x0000_9001, 0x20400 + 0x30 * 4)
    cpu.supervisorRootPointer = 0x20000
    cpu.translationControlRegister = 0x8000
    cpu.usesMC68060ExceptionFrames = true
    return (cpu, bus)
}

@Test func mc68060TranslationFaultsReportTheirCauseInTheFSLW() throws {
    // MOVE.L D0,(A0) to the write-protected page: nothing written, PC of the instruction.
    var (cpu, bus) = pagedMachine([0x2080])
    cpu[address: 0] = 0x6000
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 16
    #expect(cpu.programCounter == handler(2) && get32(bus, frame + 2) == UInt32(programAddress))
    #expect(get32(bus, frame + 8) == 0x6000 && get32(bus, frame + 12) == 0x0085_0080)   // RW write, TM 5, WP
    #expect(get32(bus, 0x6000) == 0)
    // MOVE.L (A0),D0 from the invalid page: PF.
    (cpu, bus) = pagedMachine([0x2010])
    cpu[address: 0] = 0x5000
    try cpu.step(memory: &bus)
    #expect(get32(bus, frame + 12) == 0x0105_0200)
}

@Test func mc68060LoadsPhysicalAddresses() throws {
    // PLPAR (A0); PLPAW (A1) to the write-protected page faults.
    var (cpu, bus) = pagedMachine([0xF5C8, 0xF589])
    cpu.destinationFunctionCode = 5
    cpu[address: 0] = 0x3_0123
    cpu[address: 1] = 0x6010
    try cpu.step(memory: &bus)
    #expect(cpu[address: 0] == 0x9123 && get32(bus, 0x20400 + 0x30 * 4) & 8 != 0)
    try cpu.step(memory: &bus)
    let frame = Int(stackTop) - 16
    #expect(cpu.programCounter == handler(2) && get32(bus, frame + 2) == UInt32(programAddress + 2))
    #expect(get32(bus, frame + 12) == 0x0085_0080 && cpu[address: 1] == 0x6010)
}

/// The 68040 software an MC68060 is put under: one random instruction on an MC68040 and on an
/// MC68060 from the same state must leave the same registers and memory, every opcode
/// included but those the MC68060 adds: MOVEC (BUSCR and PCR), PLPAR/PLPAW and LPSTOP.
@Test func mc68060RunsMC68040InstructionsAsTheMC68040Does() throws {
    var seed: UInt64 = 0x6806_0040
    func next() -> UInt32 {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return UInt32(truncatingIfNeeded: seed >> 33)
    }
    var compared = 0
    for _ in 0..<4_000 {
        let opcode = UInt16(truncatingIfNeeded: next())
        if opcode == 0x4E7A || opcode == 0x4E7B || opcode == 0xF800 { continue }
        if (0xF588...0xF58F).contains(opcode) || (0xF5C8...0xF5CF).contains(opcode) { continue }
        var bus = TestBus()
        for vector in 2..<256 { put32(&bus, handler(vector), vector * 4) }
        var words = [opcode]
        for _ in 0..<7 { words.append(UInt16(truncatingIfNeeded: next() & 0x0FFF)) }  // small displacements
        put16(&bus, words, at: programAddress)
        var mc68040 = MC68040()
        mc68040.stopsOnIllegalInstruction = false
        mc68040.stopsOnAddressError = false
        var mc68060 = MC68060()
        for index in 0..<8 {
            let data = next(), address = 0x4000 + (next() & 0xF_FFFC)
            mc68040[data: index] = data; mc68060[data: index] = data
            if index < 7 { mc68040[address: index] = address; mc68060[address: index] = address }
        }
        mc68040.programCounter = UInt32(programAddress); mc68060.programCounter = UInt32(programAddress)
        mc68040.statusRegister = 0x2700 | UInt16(next() & 0x101F); mc68060.statusRegister = mc68040.statusRegister
        mc68040.interruptStackPointer = stackTop; mc68060.interruptStackPointer = stackTop
        mc68040.masterStackPointer = 0x6000; mc68060.masterStackPointer = 0x6000
        mc68040.userStackPointer = 0x7000; mc68060.userStackPointer = 0x7000
        var bus040 = bus, bus060 = bus
        let result040 = Result { try mc68040.step(memory: &bus040) }
        let result060 = Result { try mc68060.step(memory: &bus060) }
        switch (result040, result060) {
        case (.success, .success): break
        case (.failure, .failure): continue
        default:
            Issue.record("opcode \(String(opcode, radix: 16)) words \(words.map { String($0, radix: 16) }): one model threw: \(result040) \(result060)")
            continue
        }
        compared += 1
        let same = (0..<8).allSatisfy { mc68040[data: $0] == mc68060[data: $0] && mc68040[address: $0] == mc68060[address: $0] }
            && mc68040.programCounter == mc68060.programCounter
            && mc68040.statusRegister == mc68060.statusRegister
            && mc68040.interruptStackPointer == mc68060.interruptStackPointer
            && mc68040.masterStackPointer == mc68060.masterStackPointer
            && mc68040.mmuStatusRegister == mc68060.mmuStatusRegister
            && mc68040.floatingPointRegisters == mc68060.floatingPointRegisters
            && mc68040.floatingPointStatus == mc68060.floatingPointStatus
            && bus040.ram == bus060.ram
        if !same { Issue.record("opcode \(String(opcode, radix: 16)) words \(words.map { String($0, radix: 16) }) differs") }
    }
    #expect(compared > 2_000)
}

@Test func mc68060RunsCompiledBlocksAsTheMC68040Does() throws {
    // MOVEQ #100,D0; loop: ADD.L D0,D1; MULU.L D0,D2:D3; SUBQ.L #1,D0; BNE loop; STOP #$2700
    let program: [UInt16] = [0x7064, 0xD280, 0x4C00, 0x3402, 0x5380, 0x66F6, 0x4E72, 0x2700]
    var (mc68060, bus060) = machine(program)
    mc68060[data: 3] = 3
    var mc68040 = MC68040()
    mc68040.programCounter = UInt32(programAddress)
    mc68040.interruptStackPointer = stackTop
    mc68040[data: 3] = 3
    var bus040 = bus060
    let blocks040 = try #require(MC68040BlockCache()), blocks060 = try #require(MC68040BlockCache())
    var executed = 0
    try mc68040.run(memory: &bus040, instructions: 1_000, executed: &executed, routines: NoHostRoutines(), blocks: blocks040)
    try mc68060.run(memory: &bus060, instructions: 1_000, executed: &executed, routines: NoHostRoutines(), blocks: blocks060)
    #expect(mc68060.isStopped && mc68040.isStopped)
    #expect((0..<8).allSatisfy { mc68060[data: $0] == mc68040[data: $0] })
    #expect(mc68060[data: 1] == 5050)
    // With the unimplemented-instruction exceptions on, MULU.L with a 64-bit product traps
    // although blocks are offered.
    (mc68060, bus060) = machine(program)
    mc68060.takesUnimplementedInstructionExceptions = true
    try mc68060.run(memory: &bus060, instructions: 3, executed: &executed, routines: NoHostRoutines(), blocks: blocks060)
    #expect(mc68060.programCounter == handler(61))
}
