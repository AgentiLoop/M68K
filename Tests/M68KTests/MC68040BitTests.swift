import Testing
import M68K

@Test func mc68040RegisterBitsImmediateAndDynamic() throws {
    for operation in 0..<4 {
        for source in 0..<9 { // 8 selects the immediate form.
            for destination in 0..<8 {
                for bit: UInt32 in 0..<64 {
                    for value: UInt32 in [0, .max, 0x8000_0000, 0x5555_AAAA] {
                        for flags: UInt16 in 0..<32 {
                            var cpu = MC68040()
                            cpu.programCounter = 0xFFFF_FFFE
                            cpu.statusRegister = 0x3700 | flags
                            cpu.userStackPointer = 0x1234
                            cpu.interruptStackPointer = 0x5678
                            cpu.masterStackPointer = 0xABCD
                            for register in 0..<8 { cpu[data: register] = UInt32(register) * 0x1234 }
                            cpu[data: destination] = value
                            if source < 8 { cpu[data: source] = 0xFFFF_FFC0 | bit }
                            let number = source == 8 ? bit : cpu[data: source]
                            let original = cpu[data: destination]
                            let power = UInt32(1) << (number % 32)
                            let wasSet = original / power % 2 != 0
                            var expected = cpu
                            expected.programCounter = source == 8 ? 2 : 0
                            expected.statusRegister = (cpu.statusRegister & 0xFFFB) | (wasSet ? 0 : 4)
                            if operation == 1 { expected[data: destination] = wasSet ? original - power : original + power }
                            if operation == 2 && wasSet { expected[data: destination] = original - power }
                            if operation == 3 && !wasSet { expected[data: destination] = original + power }
                            let prefix: UInt16 = source == 8 ? 0x0800 : 0x0100 | UInt16(source << 9)
                            let opcode = prefix | UInt16(operation << 6) | UInt16(destination)
                            var bus = Bit040Bus(words: [0xFFFF_FFFE: opcode, 0: UInt16(bit)])
                            try cpu.step(memory: &bus)
                            #expect(cpu == expected)
                            #expect(bus.reads == (source == 8 ? [0xFFFF_FFFE, 0] : [0xFFFF_FFFE]))
                        }
                    }
                }
            }
        }
    }
}

@Test func mc68040RegisterBitsFetchFaultsAndDecodeBoundaries() throws {
    for operation: UInt16 in [0, 0x40, 0x80, 0xC0] {
        for prefix: UInt16 in [0x0800, 0x0100, 0x0F00] {
            let opcode = prefix | operation
            for fail in 1...(prefix == 0x0800 ? 2 : 1) {
                var cpu = MC68040()
                cpu.programCounter = 0x100
                cpu[data: 0] = .max
                let before = cpu
                var bus = Bit040Bus(words: [0x100: opcode, 0x102: 31], fail: fail)
                #expect(throws: Bit040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == before)
                #expect(bus.reads.count == fail)
            }
            // Only An (MOVEP for dynamic forms) and out-of-range mode-7 encodings remain invalid.
            for ea: UInt16 in 8..<64 where (8..<16).contains(ea) || ea > (opcode & 0xC0 == 0 ? (opcode & 0x100 != 0 ? 0x3C : 0x3B) : 0x39) {
                if opcode & 0x100 != 0 && (8..<16).contains(ea) { continue }
                var cpu = MC68040()
                cpu.programCounter = 0x100
                let before = cpu
                var bus = Bit040Bus(words: [0x100: opcode | ea])
                #expect(throws: CPUError.unsupportedInstruction(opcode: opcode | ea, address: 0x100)) { try cpu.step(memory: &bus) }
                #expect(cpu == before)
                #expect(bus.reads == [0x100])
            }
        }
    }
}

private struct Bit040Bus: M68KBus {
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
    mutating func longRead(at address: UInt32) throws -> UInt32 { throw Fault.access }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Fault.access }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { throw Fault.access }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { throw Fault.access }
}

/// A bit field in a data register whose offset comes from a register is taken modulo 32,
/// a negative offset included (M68000PRM BFEXTU, 4-44): -4 is offset 28.
@Test func mc68040RegisterBitFieldNegativeDynamicOffset() throws {
    var bus = TestBus()
    // BFEXTU D0{D1:8},D2
    for (index, byte) in [0xE9, 0xC0, 0x28, 0x48].enumerated() { bus.ram[0x1000 + index] = UInt8(byte) }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.statusRegister = 0x2700
    cpu[data: 0] = 0x1234_5678
    cpu[data: 1] = UInt32(bitPattern: -4)
    try cpu.step(memory: &bus)
    // Offset 28, width 8: bits 28-31 then 0-3 of the register, read as a field that wraps.
    #expect(cpu[data: 2] == 0x81)
    #expect(cpu.programCounter == 0x1004)
}
