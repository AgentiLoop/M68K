import Testing
import M68K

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

@Test func mc68020TakesIllegalInstructionAndAddressErrorExceptions() throws {
    // $4AFA is unassigned, $06D0 is CALLM (not implemented): vector 4, the opcode's address stacked.
    for opcode: UInt16 in [0x4AFA, 0x06D0] {
        var bus = TestBus()
        put16(&bus, [opcode, 0x0000], at: 0x1000)
        put32(&bus, 0x2000, 4 * 4)
        var cpu = MC68020()
        cpu.programCounter = 0x1000
        cpu.interruptStackPointer = 0x8000
        cpu.statusRegister = 0x8004                         // user mode, T1: an illegal instruction is not traced
        cpu.userStackPointer = 0x6000
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x2000 && cpu.statusRegister == 0x2004 && cpu.interruptStackPointer == 0x7FF8)
        #expect(get16(bus, 0x7FF8) == 0x8004 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x0010)
        // As a host diagnostic instead.
        cpu.programCounter = 0x1000
        cpu.stopsOnIllegalInstruction = true
        let before = cpu
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0x1000)) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
    }
    // An odd instruction address: vector 3 with the long bus-fault frame.
    var bus = TestBus()
    put32(&bus, 0x2000, 3 * 4)
    var cpu = MC68030()
    cpu.programCounter = 0x1001
    cpu.interruptStackPointer = 0x8000
    try cpu.step(memory: &bus)
    let frame = 0x8000 - 92
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == UInt32(frame))
    #expect(get32(bus, frame + 2) == 0x1001 && get16(bus, frame + 6) == 0xB00C)
    #expect(get16(bus, frame + 10) == 0x0066 && get32(bus, frame + 16) == 0x1001)
    cpu.programCounter = 0x1001
    cpu.stopsOnAddressError = true
    #expect(throws: CPUError.addressError(address: 0x1001, isWrite: false)) { try cpu.step(memory: &bus) }
}

@Test func mc68040TakesTheSameExceptionsWhenAsked() throws {
    var bus = TestBus()
    put16(&bus, [0x4AFA], at: 0x1000)
    put16(&bus, [0xF800], at: 0x1010)                       // an unassigned line F opcode
    put32(&bus, 0x2000, 4 * 4)
    put32(&bus, 0x2100, 11 * 4)
    put32(&bus, 0x2200, 3 * 4)
    var cpu = MC68040()
    cpu.interruptStackPointer = 0x8000
    cpu.programCounter = 0x1000
    #expect(throws: CPUError.unsupportedInstruction(opcode: 0x4AFA, address: 0x1000)) { try cpu.step(memory: &bus) }
    cpu.stopsOnIllegalInstruction = false
    cpu.stopsOnAddressError = false
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x0010)
    cpu.programCounter = 0x1010
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2100 && get32(bus, 0x7FF2) == 0x1010 && get16(bus, 0x7FF6) == 0x002C)
    // Address error: a format $2 frame with the odd address less one.
    cpu.programCounter = 0x3001
    cpu[address: 7] = 0x8000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2200 && cpu[address: 7] == 0x7FF4)
    #expect(get32(bus, 0x7FF6) == 0x3001 && get16(bus, 0x7FFA) == 0x200C && get32(bus, 0x7FFC) == 0x3000)
}

private protocol StackedCPU {
    var programCounter: UInt32 { get set }
    var statusRegister: UInt16 { get set }
    var masterStackPointer: UInt32 { get set }
    var interruptStackPointer: UInt32 { get set }
    mutating func step<Bus: M68KBus>(memory: inout Bus) throws
    mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8?, memory: inout Bus) throws -> Bool
}
extension MC68020: StackedCPU {}
extension MC68040: StackedCPU {}

private func throwawayFrame<CPU: StackedCPU>(_ initial: CPU) throws {
    var cpu = initial
    var bus = TestBus()
    put32(&bus, 0x2000, 0x45 * 4)
    put32(&bus, 0x2100, 24 * 4)
    put16(&bus, [0x4E73], at: 0x2000)                       // RTE
    cpu.programCounter = 0x1000
    cpu.statusRegister = 0x3004
    cpu.masterStackPointer = 0x6000
    cpu.interruptStackPointer = 0x8000
    let taken = try cpu.interrupt(level: 3, vector: 0x45, memory: &bus)
    #expect(taken && cpu.programCounter == 0x2000 && cpu.statusRegister == 0x2304)
    #expect(cpu.masterStackPointer == 0x5FF8 && cpu.interruptStackPointer == 0x7FF8)
    // Format 0 on the master stack, format $1 with the same SR, PC and vector on the interrupt stack.
    #expect(get16(bus, 0x5FF8) == 0x3004 && get32(bus, 0x5FFA) == 0x1000 && get16(bus, 0x5FFE) == 0x0114)
    #expect(get16(bus, 0x7FF8) == 0x3004 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x1114)
    // RTE discards the throwaway frame and returns through the master stack's.
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1000 && cpu.statusRegister == 0x3004)
    #expect(cpu.masterStackPointer == 0x6000 && cpu.interruptStackPointer == 0x8000)
    // Without M one frame on the interrupt stack; 24 is the spurious interrupt.
    cpu.statusRegister = 0x2000
    let spurious = try cpu.interrupt(level: 2, vector: 24, memory: &bus)
    #expect(spurious && cpu.programCounter == 0x2100 && cpu.statusRegister == 0x2200)
    #expect(cpu.interruptStackPointer == 0x7FF8 && cpu.masterStackPointer == 0x6000 && get16(bus, 0x7FFE) == 0x0060)
}

@Test func interruptsTakeADeviceVectorAndLeaveAThrowawayFrameForTheMasterStack() throws {
    try throwawayFrame(MC68020())
    try throwawayFrame(MC68040())
}

@Test func moveToSRTakesIndexedOperands() throws {
    var bus = TestBus()
    put16(&bus, [0x46F0, 0x0004], at: 0x1000)               // MOVE (4,A0,D0.W),SR
    put16(&bus, [0x2715], at: 0x3014)
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu[address: 0] = 0x3000; cpu[data: 0] = 0x10
    try cpu.step(memory: &bus)
    #expect(cpu.statusRegister == 0x2715 && cpu.programCounter == 0x1004)
    put16(&bus, [0x46FB, 0x1004, 0x2000], at: 0x1004)       // MOVE (4,PC,D1.W),SR with D1 = -2: the word behind it
    cpu[data: 1] = 0xFFFE
    try cpu.step(memory: &bus)
    #expect(cpu.statusRegister == 0x2000 && cpu.programCounter == 0x1008)
}

@Test func roundingFormsOfThe68040AreLineFOnACoprocessor() throws {
    var bus = TestBus()
    put16(&bus, [0xF200, 0x00E2], at: 0x1000)               // FSADD FP0,FP1
    put32(&bus, 0x2000, 11 * 4)
    var cpu = MC68030(coprocessor: .mc68882)
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x002C)
    put16(&bus, [0xF200, 0x00A2], at: 0x1000)               // FADD FP0,FP1 is the coprocessor's
    cpu.programCounter = 0x1000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1004)
}

@Test func anAddressErrorWithAnOddVectorIsADoubleFaultForTheHost() throws {
    // Vector 3 is $FFFFFFFF, as in memory a ROM has filled with ones: a real processor halts.
    var bus = TestBus()
    put32(&bus, 0xFFFF_FFFF, 3 * 4)
    var small = MC68030()
    small.programCounter = 0x1001
    small.interruptStackPointer = 0x8000
    let before030 = small
    #expect(throws: CPUError.addressError(address: 0x1001, isWrite: false)) { try small.step(memory: &bus) }
    #expect(small == before030)
    var large = MC68040()
    large.stopsOnAddressError = false
    large.programCounter = 0xFFFF_FFFF
    large.interruptStackPointer = 0x8000
    let before040 = large
    var executed = 0
    #expect(throws: CPUError.addressError(address: 0xFFFF_FFFF, isWrite: false)) {
        try large.run(memory: &bus, instructions: 100, executed: &executed)
    }
    #expect(large == before040 && executed == 0)
}
