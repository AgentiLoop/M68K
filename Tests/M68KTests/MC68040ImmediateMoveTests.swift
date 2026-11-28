import Testing
import M68K

@Test func mc68040ImmediateMoveRegistersSizesFlagsAndBanks() throws {
    for prefix: UInt16 in [0x103C, 0x303C, 0x203C, 0x307C, 0x207C] {
        let bits = prefix == 0x103C ? 8 : prefix >> 12 == 3 ? 16 : 32
        let address = prefix & 0x40 != 0
        let modulus = UInt64(1) << bits
        for register in 0..<8 {
            for mode: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
                for flags: UInt16 in 0..<32 {
                    for immediate: UInt32 in [0, 1, 0x7F, 0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF, 0x10000, 0x7FFF_FFFF, 0x8000_0000, .max] {
                        var cpu = MC68040()
                        cpu.programCounter = 0xFFFF_FFFC
                        cpu.statusRegister = mode | 0x700 | flags
                        cpu.userStackPointer = 0x1111_1111
                        cpu.interruptStackPointer = 0x2222_2222
                        cpu.masterStackPointer = 0x3333_3333
                        for r in 0..<8 {
                            cpu[data: r] = 0xA5A5_5A00 | UInt32(r)
                            if r < 7 { cpu[address: r] = 0xBBBB_0000 | UInt32(r) }
                        }
                        let result = UInt32(UInt64(immediate) % modulus)
                        var expected = cpu
                        expected.programCounter = bits == 32 ? 2 : 0
                        if address {
                            expected[address: register] = bits == 16 && result >= 0x8000 ? result | 0xFFFF_0000 : result
                        } else {
                            expected[data: register] = UInt32(UInt64(cpu[data: register]) / modulus * modulus) | result
                            expected.statusRegister = (cpu.statusRegister & 0xFFF0) | (result == 0 ? 4 : 0) | (UInt64(result) >= modulus / 2 ? 8 : 0)
                        }
                        var bus = ImmediateMove040Bus(words: [
                            0xFFFF_FFFC: prefix | UInt16(register << 9),
                            0xFFFF_FFFE: bits == 32 ? UInt16(immediate >> 16) : UInt16(truncatingIfNeeded: immediate),
                            0: UInt16(truncatingIfNeeded: immediate)
                        ])
                        let original = bus.words
                        try cpu.step(memory: &bus)
                        #expect(cpu == expected)
                        #expect(bus.words == original)
                        #expect(bus.reads == (bits == 32 ? [0xFFFF_FFFC, 0xFFFF_FFFE, 0] : [0xFFFF_FFFC, 0xFFFF_FFFE]))
                    }
                }
            }
        }
    }
}

@Test func mc68040ImmediateMoveAllWordValues() throws {
    for prefix: UInt16 in [0x103C, 0x303C, 0x307C] {
        for word: UInt32 in 0...0xFFFF {
            var cpu = MC68040()
            cpu[data: 0] = 0x1234_5678
            cpu.statusRegister = 0x271F
            var bus = ImmediateMove040Bus(words: [0: prefix, 2: UInt16(word)])
            try cpu.step(memory: &bus)
            if prefix == 0x307C {
                #expect(cpu[address: 0] == (word < 0x8000 ? word : word | 0xFFFF_0000))
                #expect(cpu.statusRegister == 0x271F)
            } else {
                let value = prefix == 0x103C ? word % 256 : word
                #expect(cpu[data: 0] == (prefix == 0x103C ? 0x1234_5600 : 0x1234_0000) | value)
                #expect(cpu.statusRegister == 0x2710 | (value == 0 ? 4 : 0) | (value >= (prefix == 0x103C ? 128 : 32768) ? 8 : 0))
            }
        }
    }
}

@Test func mc68040ImmediateMoveFetchFailuresAndDecodeBoundaries() throws {
    for prefix: UInt16 in [0x103C, 0x303C, 0x203C, 0x307C, 0x207C] {
        for register in 0..<8 {
            for fail in 1...(prefix >> 12 == 2 ? 3 : 2) {
                var cpu = MC68040()
                cpu.statusRegister = 0x371F
                cpu[data: register] = .max
                cpu[address: register] = 0x8765_4321
                let before = cpu
                var bus = ImmediateMove040Bus(words: [0: prefix | UInt16(register << 9), 2: 0x8000, 4: 0x1234], fail: fail)
                #expect(throws: ImmediateMove040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == before)
                #expect(bus.reads.count == fail)
            }
        }
    }
    // Invalid MOVE-family encodings (M68000PRM 4-116–4-120) are rejected before operand access.
    for opcode: UInt16 in 0x1000...0x3FFF {
        let byte = opcode >> 12 == 1
        let sourceMode = (opcode >> 3) & 7, sourceRegister = opcode & 7
        let destinationMode = (opcode >> 6) & 7, destinationRegister = (opcode >> 9) & 7
        let invalid = (byte && (sourceMode == 1 || destinationMode == 1))
            || (sourceMode == 7 && sourceRegister > 4) || (destinationMode == 7 && destinationRegister > 1)
        if !invalid { continue }
        var cpu = MC68040()
        let before = cpu
        var bus = ImmediateMove040Bus(words: [0: opcode])
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.reads == [0])
    }
}

private struct ImmediateMove040Bus: M68KBus {
    enum Fault: Error { case access }
    var words: [UInt32: UInt16]
    var fail: Int? = nil
    var reads: [UInt32] = []
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        reads.append(address)
        if reads.count == fail { throw Fault.access }
        guard let word = words[address] else { throw Fault.access }
        return word
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { throw Fault.access }
    mutating func readLong(at address: UInt32) throws -> UInt32 { throw Fault.access }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Fault.access }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { throw Fault.access }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { throw Fault.access }
}
