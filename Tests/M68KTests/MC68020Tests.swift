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

/// One instruction at $1000 in supervisor mode with ISP = $8000.
private func run020(_ words: [UInt16], coprocessor: M68KFloatingPointCoprocessor = .none,
                    _ setup: (inout MC68020, inout TestBus) -> Void = { _, _ in }) throws -> (MC68020, TestBus) {
    var bus = TestBus()
    put16(&bus, words, at: 0x1000)
    var cpu = MC68020(coprocessor: coprocessor)
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    setup(&cpu, &bus)
    try cpu.step(memory: &bus)
    return (cpu, bus)
}

@Test func mc68020And68030ControlRegisters() throws {
    // MOVEC D0,CACR; MOVEC CACR,D1; MOVEC D0,CAAR; MOVEC CAAR,A1: the bits CACR keeps tell
    // the models apart.
    var bus = TestBus()
    put16(&bus, [0x4E7B, 0x0002, 0x4E7A, 0x1002, 0x4E7B, 0x0802, 0x4E7A, 0x9802], at: 0x1000)
    var small = MC68020()
    small.programCounter = 0x1000
    small[data: 0] = 0xFFFF_FFFF
    for _ in 0..<4 { try small.step(memory: &bus) }
    #expect(small[data: 1] == 0x0003 && small[address: 1] == 0xFFFF_FFFF && small.cacheAddressRegister == 0xFFFF_FFFF)
    var large = MC68030()
    large.programCounter = 0x1000
    large[data: 0] = 0xFFFF_FFFF
    for _ in 0..<2 { try large.step(memory: &bus) }
    #expect(large[data: 1] == 0x3313 && large.cacheControlRegister == 0x3313)
    // TC ($003) is a 68040 control register: an illegal instruction here.
    let (cpu, after) = try run020([0x4E7B, 0x0003]) { _, bus in put32(&bus, 0x2000, 4 * 4) }
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == 0x7FF8)
    #expect(get32(after, 0x7FFA) == 0x1000 && get16(after, 0x7FFE) == 0x0010)
    // MOVEC is privileged.
    let (user, _) = try run020([0x4E7A, 0x0801]) { cpu, bus in
        cpu.statusRegister = 0
        put32(&bus, 0x2000, 8 * 4)
    }
    #expect(user.programCounter == 0x2000 && user.statusRegister & 0x2000 != 0)
}

@Test func mc68020FLineIsTheCoprocessorsOrLineF() throws {
    // FMOVE.L FPCR,D0 with no coprocessor: vector 11, the instruction's address stacked.
    var (cpu, bus) = try run020([0xF200, 0xB000]) { _, bus in put32(&bus, 0x2000, 11 * 4) }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x002C)
    (cpu, bus) = try run020([0xF200, 0xB000], coprocessor: .mc68881) { cpu, _ in cpu.floatingPointControl = 0x30 }
    #expect(cpu[data: 0] == 0x30 && cpu.programCounter == 0x1004)
    // The 68040's MOVE16 (A0)+,(A1)+ and PFLUSHA are line F as well, also with a coprocessor.
    for opcode: UInt16 in [0xF620, 0xF518] {
        (cpu, _) = try run020([opcode, 0x9000], coprocessor: .mc68882) { _, bus in put32(&bus, 0x2000, 11 * 4) }
        #expect(cpu.programCounter == 0x2000)
    }
    var large = MC68030()
    large.programCounter = 0x1000
    large.interruptStackPointer = 0x8000
    bus = TestBus()
    put16(&bus, [0xF518], at: 0x1000)
    put32(&bus, 0x2000, 11 * 4)
    try large.step(memory: &bus)
    #expect(large.programCounter == 0x2000)
    // BKPT #0 is an illegal instruction.
    (cpu, bus) = try run020([0x4848]) { _, bus in put32(&bus, 0x2000, 4 * 4) }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FFA) == 0x1000)
}

@Test func mc6888xStateFrames() throws {
    let units: [(M68KFloatingPointCoprocessor, Int, UInt32)] = [(.mc68881, 28, 0x1F18_0000), (.mc68882, 60, 0x1F38_0000)]
    for (coprocessor, size, header) in units {
        var bus = TestBus()
        // FSAVE -(A7); FMOVE.L FPCR,D0; FSAVE -(A7); FRESTORE (A7)+; FRESTORE (A7)+
        put16(&bus, [0xF327, 0xF200, 0xB000, 0xF327, 0xF35F, 0xF35F], at: 0x1000)
        put32(&bus, 0xDEAD_BEEF, 0x7FFC)
        var cpu = MC68020(coprocessor: coprocessor)
        cpu.programCounter = 0x1000
        cpu.interruptStackPointer = 0x8000
        try cpu.step(memory: &bus)
        #expect(cpu[address: 7] == 0x7FFC && get32(bus, 0x7FFC) == 0) // null frame
        try cpu.step(memory: &bus)
        try cpu.step(memory: &bus)
        let frame = 0x7FFC - size
        #expect(cpu[address: 7] == UInt32(frame) && get32(bus, frame) == header)
        #expect(get32(bus, frame + 4) == 0x0000_FFFF && get32(bus, frame + 8) == 0)
        #expect(get32(bus, frame + size - 4) == 0x7C00_FFFF) // BIU flags: nothing pending (MC68881UM 6.4.2.2)
        cpu.floatingPointControl = 0x30
        try cpu.step(memory: &bus)
        #expect(cpu[address: 7] == 0x7FFC && cpu.floatingPointControl == 0x30) // idle: state kept
        try cpu.step(memory: &bus)
        #expect(cpu[address: 7] == 0x8000 && cpu.floatingPointControl == 0 && cpu.programCounter == 0x100C)
    }
    // FRESTORE (A0) of a 68040 idle frame: format error, nothing restored.
    let (cpu, bus) = try run020([0xF350], coprocessor: .mc68881) { cpu, bus in
        cpu[address: 0] = 0x3000
        put32(&bus, 0x4100_0000, 0x3000)
        put32(&bus, 0x2000, 14 * 4)
    }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FFA) == 0x1000 && get16(bus, 0x7FFE) == 0x0038)
    // FSAVE is privileged.
    let (user, _) = try run020([0xF327], coprocessor: .mc68881) { cpu, bus in
        cpu.statusRegister = 0
        cpu.userStackPointer = 0x6000
        put32(&bus, 0x2000, 8 * 4)
    }
    #expect(user.programCounter == 0x2000 && user.userStackPointer == 0x6000)
}

@Test func mc68020ReturnsThroughItsFrameFormats() throws {
    for (format, size) in [(0, 8), (2, 12), (9, 20), (0xA, 32), (0xB, 92)] {
        let (cpu, _) = try run020([0x4E73]) { cpu, bus in
            cpu[address: 7] = 0x4000
            put16(&bus, [0x0015], at: 0x4000)
            put32(&bus, 0x3000, 0x4002)
            put16(&bus, [UInt16(format) << 12], at: 0x4006)
        }
        #expect(cpu.programCounter == 0x3000 && cpu.statusRegister == 0x0015)
        #expect(cpu.interruptStackPointer == UInt32(0x4000 + size))
    }
    // A throwaway frame on the interrupt stack gives only SR; the frame proper is on the
    // master stack that SR selects.
    var (cpu, bus) = try run020([0x4E73]) { cpu, bus in
        cpu[address: 7] = 0x4000
        cpu.masterStackPointer = 0x5000
        put16(&bus, [0x3000, 0, 0, 0x1000], at: 0x4000)
        put16(&bus, [0x2004, 0x0000, 0x3000, 0x0000], at: 0x5000)
    }
    #expect(cpu.programCounter == 0x3000 && cpu.statusRegister == 0x2004)
    #expect(cpu.interruptStackPointer == 0x4008 && cpu.masterStackPointer == 0x5008)
    // The 68040's format $7 is a format error on an MC68020.
    (cpu, bus) = try run020([0x4E73]) { cpu, bus in
        cpu[address: 7] = 0x4000
        put16(&bus, [0x2000, 0x0000, 0x3000, 0x7008], at: 0x4000)
        put32(&bus, 0x2000, 14 * 4)
    }
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == 0x3FF8)
    #expect(get32(bus, 0x3FFA) == 0x1000 && get16(bus, 0x3FFE) == 0x0038)
}

/// `TestBus` with a bus error (/BERR) for $400000–$4FFFFF.
private struct BusErrorBus: M68KBus {
    struct BusError: M68KAccessFault {
        let faultAddress: UInt32
        let faultIsWrite: Bool
    }
    var inner = TestBus()
    func check(_ address: UInt32, write: Bool) throws {
        if (0x40_0000..<0x50_0000).contains(address & 0xFF_FFFF) { throw BusError(faultAddress: address, faultIsWrite: write) }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try check(address, write: false); return try inner.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try check(address, write: false); return try inner.readWord(at: address) }
    mutating func longRead(at address: UInt32) throws -> UInt32 { try check(address, write: false); return try inner.longRead(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try check(address, write: true); try inner.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try check(address, write: true); try inner.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try check(address, write: true); try inner.writeLong(value, at: address) }
}

@Test func mc68020BusErrorTakesALongFrameAndRTERunsTheInstructionAgain() throws {
    var bus = BusErrorBus()
    put16(&bus.inner, [0x2010, 0x2080], at: 0x1000)                    // MOVE.L (A0),D0; MOVE.L D0,(A0)
    put16(&bus.inner, [0x207C, 0x0000, 0x3000, 0x4E73], at: 0x2000)    // handler: MOVEA.L #$3000,A0; RTE
    put32(&bus.inner, 0x2000, 2 * 4)
    put32(&bus.inner, 0xCAFE_BABE, 0x3000)
    var cpu = MC68020()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu[address: 0] = 0x0040_0000
    try cpu.step(memory: &bus)
    let frame = 0x8000 - 92
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == UInt32(frame))
    #expect(get16(bus.inner, frame) == 0x2700 && get32(bus.inner, frame + 2) == 0x1000)
    #expect(get16(bus.inner, frame + 6) == 0xB008 && get16(bus.inner, frame + 10) == 0x0155)
    #expect(get32(bus.inner, frame + 16) == 0x0040_0000)
    for _ in 0..<3 { try cpu.step(memory: &bus) }
    #expect(cpu[data: 0] == 0xCAFE_BABE && cpu.programCounter == 0x1002 && cpu[address: 7] == 0x8000)
    // A write fault has RW clear in the SSW.
    cpu[address: 0] = 0x0040_0010
    try cpu.step(memory: &bus)
    #expect(get16(bus.inner, frame + 10) == 0x0115 && get32(bus.inner, frame + 16) == 0x0040_0010)
}

@Test func mc68020ConditionalTraps() throws {
    // TRAPT: vector 7 with a format $2 frame: the next PC, then the instruction's address.
    var (cpu, bus) = try run020([0x50FC]) { _, bus in put32(&bus, 0x2000, 7 * 4) }
    #expect(cpu.programCounter == 0x2000 && cpu[address: 7] == 0x7FF4)
    #expect(get32(bus, 0x7FF6) == 0x1002 && get16(bus, 0x7FFA) == 0x201C && get32(bus, 0x7FFC) == 0x1000)
    // TRAPF.W and TRAPF.L only skip their operand.
    (cpu, _) = try run020([0x51FA, 0x1234])
    #expect(cpu.programCounter == 0x1004 && cpu[address: 7] == 0x8000)
    (cpu, _) = try run020([0x51FB, 0x1234, 0x5678])
    #expect(cpu.programCounter == 0x1006)
    // TRAPEQ.W with Z set stacks the address behind the operand.
    (cpu, bus) = try run020([0x57FA, 0x1234]) { cpu, bus in
        cpu.statusRegister = 0x2704
        put32(&bus, 0x2000, 7 * 4)
    }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FF6) == 0x1004)
}

@Test func mc68020PackAndUnpack() throws {
    // PACK D0,D1,#0: $0305 -> $35 in D1's low byte.
    var (cpu, bus) = try run020([0x8340, 0x0000]) { cpu, _ in cpu[data: 0] = 0x0305; cpu[data: 1] = 0x1234_5678 }
    #expect(cpu[data: 1] == 0x1234_5635 && cpu.programCounter == 0x1004)
    // UNPK D1,D2,#$3030: $35 -> "35".
    (cpu, _) = try run020([0x8581, 0x3030]) { cpu, _ in cpu[data: 1] = 0x35; cpu[data: 2] = 0xFFFF_FFFF }
    #expect(cpu[data: 2] == 0xFFFF_3335)
    // PACK -(A0),-(A1),#0 takes two bytes and stores one.
    (cpu, bus) = try run020([0x8348, 0x0000]) { cpu, bus in
        cpu[address: 0] = 0x3002; cpu[address: 1] = 0x3011
        bus.ram[0x3000] = 0x03; bus.ram[0x3001] = 0x05
    }
    #expect(bus.ram[0x3010] == 0x35 && cpu[address: 0] == 0x3000 && cpu[address: 1] == 0x3010)
    // UNPK -(A0),-(A1),#$3030 takes one byte and stores two.
    (cpu, bus) = try run020([0x8388, 0x3030]) { cpu, bus in
        cpu[address: 0] = 0x3001; cpu[address: 1] = 0x3012
        bus.ram[0x3000] = 0x35
    }
    #expect(get16(bus, 0x3010) == 0x3335 && cpu[address: 0] == 0x3000 && cpu[address: 1] == 0x3010)
}

@Test func mc68020CompareAgainstBounds() throws {
    // CMP2.B (A0),D0 with bounds $10...$20.
    for (value, flags) in [(0x15, 0), (0x10, 4), (0x20, 4), (0x25, 1), (0x0F, 1)] as [(UInt32, UInt16)] {
        let (cpu, _) = try run020([0x00D0, 0x0000]) { cpu, bus in
            cpu[address: 0] = 0x3000; cpu[data: 0] = 0xFFFF_FF00 | value
            bus.ram[0x3000] = 0x10; bus.ram[0x3001] = 0x20
            cpu.statusRegister = 0x271A
        }
        #expect(cpu.statusRegister == 0x271A | flags && cpu.programCounter == 0x1004)
    }
    // Signed bounds -16...16.
    for (value, flags) in [(0x00, 0), (0xF8, 0), (0x80, 1), (0x11, 1)] as [(UInt32, UInt16)] {
        let (cpu, _) = try run020([0x00D0, 0x0000]) { cpu, bus in
            cpu[address: 0] = 0x3000; cpu[data: 0] = value
            bus.ram[0x3000] = 0xF0; bus.ram[0x3001] = 0x10
        }
        #expect(cpu.statusRegister & 5 == flags)
    }
    // CHK2.W (A0),A1: the bounds are sign-extended and compared with all of A1; outside
    // them it takes the CHK exception.
    var (cpu, bus) = try run020([0x02D0, 0x9800]) { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[address: 1] = 0xFFFF_FFF0
        put16(&bus, [0xFFE0, 0x0010], at: 0x3000)
    }
    #expect(cpu.statusRegister & 5 == 0 && cpu.programCounter == 0x1004)
    (cpu, bus) = try run020([0x02D0, 0x9800]) { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[address: 1] = 0x0001_0000
        put16(&bus, [0xFFE0, 0x0010], at: 0x3000)
        put32(&bus, 0x2000, 6 * 4)
    }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x7FF6) == 0x1004 && get16(bus, 0x7FFA) == 0x2018)
    #expect(get32(bus, 0x7FFC) == 0x1000)
}

@Test func mc68020CompareAndSwap() throws {
    // CAS.W D0,D1,(A0): equal, so the update operand is stored.
    var (cpu, bus) = try run020([0x0CD0, 0x0040]) { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[data: 0] = 0x1234; cpu[data: 1] = 0xBEEF
        put16(&bus, [0x1234], at: 0x3000)
    }
    #expect(get16(bus, 0x3000) == 0xBEEF && cpu.statusRegister & 0xF == 4 && cpu[data: 0] == 0x1234)
    // Different: the compare operand's low word receives the memory operand.
    (cpu, bus) = try run020([0x0CD0, 0x0040]) { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[data: 0] = 0xAAAA_1234; cpu[data: 1] = 0xBEEF
        put16(&bus, [0x1235], at: 0x3000)
    }
    #expect(get16(bus, 0x3000) == 0x1235 && cpu.statusRegister & 4 == 0 && cpu[data: 0] == 0xAAAA_1235)
    // CAS2.L D0:D1,D2:D3,(A0):(A1) stores both updates, or loads both compare operands.
    let setup: (inout MC68020, inout TestBus) -> Void = { cpu, bus in
        cpu[address: 0] = 0x3000; cpu[address: 1] = 0x3010
        cpu[data: 0] = 1; cpu[data: 1] = 2; cpu[data: 2] = 0x1111_1111; cpu[data: 3] = 0x2222_2222
        put32(&bus, 1, 0x3000)
    }
    (cpu, bus) = try run020([0x0EFC, 0x8080, 0x90C1]) { cpu, bus in setup(&cpu, &bus); put32(&bus, 2, 0x3010) }
    #expect(get32(bus, 0x3000) == 0x1111_1111 && get32(bus, 0x3010) == 0x2222_2222)
    #expect(cpu.statusRegister & 4 != 0 && cpu.programCounter == 0x1006)
    (cpu, bus) = try run020([0x0EFC, 0x8080, 0x90C1]) { cpu, bus in setup(&cpu, &bus); put32(&bus, 7, 0x3010) }
    #expect(get32(bus, 0x3000) == 1 && get32(bus, 0x3010) == 7 && cpu[data: 0] == 1 && cpu[data: 1] == 7)
    #expect(cpu.statusRegister & 4 == 0)
    // The 68040 has the same instructions.
    var bus040 = TestBus()
    put16(&bus040, [0x0CD0, 0x0040, 0x1234], at: 0x1000)
    var cpu040 = MC68040()
    cpu040.programCounter = 0x1000
    cpu040[address: 0] = 0x1004; cpu040[data: 0] = 0x1234; cpu040[data: 1] = 0xBEEF
    try cpu040.step(memory: &bus040)
    #expect(get16(bus040, 0x1004) == 0xBEEF)
}

@Test func mc68020MoveToAndFromAnAddressSpace() throws {
    // MOVES.L D0,(A0)+.
    var (cpu, bus) = try run020([0x0E98, 0x0800]) { cpu, _ in cpu[address: 0] = 0x3000; cpu[data: 0] = 0xCAFE_BABE }
    #expect(get32(bus, 0x3000) == 0xCAFE_BABE && cpu[address: 0] == 0x3004 && cpu.programCounter == 0x1004)
    // MOVES.W (A0),A1 sign-extends; the flags stay.
    (cpu, bus) = try run020([0x0E50, 0x9000]) { cpu, bus in
        cpu[address: 0] = 0x3000
        put16(&bus, [0x8001], at: 0x3000)
        cpu.statusRegister = 0x271F
    }
    #expect(cpu[address: 1] == 0xFFFF_8001 && cpu.statusRegister == 0x271F)
    // MOVES.B (A0),D1 changes the low byte only.
    (cpu, _) = try run020([0x0E10, 0x1000]) { cpu, bus in cpu[address: 0] = 0x3000; bus.ram[0x3000] = 0x7F; cpu[data: 1] = 0x1122_3344 }
    #expect(cpu[data: 1] == 0x1122_337F)
    // Privileged.
    (cpu, bus) = try run020([0x0E90, 0x0800]) { cpu, bus in
        cpu.statusRegister = 0
        cpu[address: 0] = 0x3000; cpu[data: 0] = 1
        put32(&bus, 0x2000, 8 * 4)
    }
    #expect(cpu.programCounter == 0x2000 && get32(bus, 0x3000) == 0)
}
