import Testing
import M68K

@Test func mc68040MoveQuickEveryRegisterImmediateAndCCR() throws {
    for register in 0..<8 {
        for immediate in 0..<256 {
            for flags: UInt16 in 0..<32 {
                var bus = Execution040Bus()
                bus.put([0x7000 | UInt16(register << 9) | UInt16(immediate)], at: 0x4080_0100)
                var cpu = MC68040()
                cpu.programCounter = 0x4080_0100
                cpu.statusRegister = 0x371F & ~0x1F | flags
                for index in 0..<8 { cpu[data: index] = 0x1234_5678 }
                var expected = cpu
                expected[data: register] = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(immediate))))
                expected.statusRegister = 0x3700 | (flags & 0x10) | (immediate == 0 ? 4 : immediate >= 128 ? 8 : 0)
                expected.programCounter += 2
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
            }
        }
    }
}

@Test func mc68040BranchesEveryConditionCCRAndDisplacementSize() throws {
    let masks: [UInt16] = [0xFFFF, 0, 0x0505, 0xFAFA, 0x5555, 0xAAAA, 0x0F0F, 0xF0F0,
                           0x3333, 0xCCCC, 0x00FF, 0xFF00, 0xCC33, 0x33CC, 0x0C03, 0xF3FC]
    let forms: [(UInt16, [UInt16], UInt32)] = [
        (6, [], 6), (0x80, [], 0xFFFF_FF80), (0xFE, [], 0xFFFF_FFFE),
        (0, [0], 0), (0, [0x8000], 0xFFFF_8000), (0, [0x7FFE], 0x7FFE),
        (0xFF, [0, 0], 0), (0xFF, [0x8000, 0], 0x8000_0000),
        (0xFF, [0x7FFF, 0xFFFE], 0x7FFF_FFFE), (0xFF, [0xFFFF, 0xFFFE], 0xFFFF_FFFE)
    ]
    for condition in 0..<16 where condition != 1 {
        for flags: UInt16 in 0..<32 {
            for (marker, extensionWords, displacement) in forms {
                var bus = Execution040Bus()
                bus.put([0x6000 | UInt16(condition << 8) | marker] + extensionWords, at: 0xFFFF_FFFC)
                var cpu = MC68040()
                cpu.programCounter = 0xFFFF_FFFC
                cpu.statusRegister = 0x2700 | flags
                var expected = cpu
                let taken = masks[condition] & (UInt16(1) << (flags & 15)) != 0
                expected.programCounter = taken ? 0xFFFF_FFFE &+ displacement
                    : 0xFFFF_FFFE &+ UInt32(extensionWords.count * 2)
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
                #expect(bus.accesses.count == extensionWords.count + 1)
            }
        }
    }
}

@Test func mc68040SubroutineRoundTripsEveryStackBankAndAlignment() throws {
    for status: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
        for stack: UInt32 in [0, 1, 2, 3, 0x8123_4500, 0x8123_4501, 0x8123_4502, 0x8123_4503] {
            for words: [UInt16] in [[0x611E], [0x6100, 0x001E], [0x61FF, 0, 0x001E]] {
                var bus = Execution040Bus()
                bus.put(words, at: 0x4080_0100)
                bus.put([0x4E75], at: 0x4080_0120)
                var cpu = MC68040()
                cpu.programCounter = 0x4080_0100
                cpu.statusRegister = status | 0x1F
                cpu.userStackPointer = 0x1111
                cpu.interruptStackPointer = 0x2222
                cpu.masterStackPointer = 0x3333
                cpu[address: 7] = stack
                var expected = cpu
                expected.programCounter += UInt32(words.count * 2)
                let returnPC = expected.programCounter
                try cpu.step(memory: &bus)
                #expect(cpu.programCounter == 0x4080_0120)
                #expect(cpu[address: 7] == stack &- 4)
                for index in 0..<4 {
                    #expect(bus.bytes[stack &- 4 &+ UInt32(index)] == UInt8(truncatingIfNeeded: returnPC >> (24 - index * 8)))
                }
                let sizes = stack & 3 == 0 ? [4] : stack & 1 == 0 ? [2, 2] : [1, 2, 1]
                #expect(bus.accesses.filter(\.write).map(\.size) == sizes)
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
            }
        }
    }
}

@Test func mc68040NOPAndUnsupportedExecutionDiagnostics() throws {
    var bus = Execution040Bus()
    bus.put([0x4E71], at: 0xFFFF_FFFE)
    var cpu = MC68040()
    cpu.programCounter = 0xFFFF_FFFE
    cpu.statusRegister = 0x371F
    var expected = cpu
    expected.programCounter = 0
    try cpu.step(memory: &bus)
    #expect(cpu == expected)
    for opcode: UInt16 in [0x7100, 0x7FFF, 0x4AFC, 0x4E72, 0xA000, 0xF000] {
        bus.put([opcode], at: 0)
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
        #expect(cpu == expected)
    }
    for trace: UInt16 in [0x4000, 0x8000, 0xC000] {
        cpu.statusRegister = trace
        expected = cpu
        bus.accesses = []
        #expect(throws: MC68040.ExecutionError.traceNotImplemented) { try cpu.step(memory: &bus) }
        #expect(cpu == expected)
        #expect(bus.accesses.isEmpty)
    }
    cpu.statusRegister = 0
    cpu.programCounter = 1
    expected = cpu
    #expect(throws: CPUError.addressError(address: 1, isWrite: false)) { try cpu.step(memory: &bus) }
    #expect(cpu == expected)
    #expect(bus.accesses.isEmpty)
}

@Test func mc68040OddBranchAndReturnTargetsDiagnoseOnNextFetch() throws {
    for opcode: UInt16 in [0x6001, 0x4E75] {
        var bus = Execution040Bus()
        bus.put([opcode], at: 0x100)
        bus.put([0, 0x103], at: 0x200)
        var cpu = MC68040()
        cpu.programCounter = 0x100
        cpu[address: 7] = 0x200
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x103)
        let before = cpu
        let accesses = bus.accesses.count
        #expect(throws: CPUError.addressError(address: 0x103, isWrite: false)) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.accesses.count == accesses)
    }
}

@Test func mc68040BusFailuresRollbackCPUNotEarlierWrites() throws {
    // Each long BSR fetch and each misaligned stack write; RTS fetch and stack reads.
    for opcode: UInt16 in [0x61FF, 0x4E75, 0x66FF] {
        let count = opcode == 0x61FF ? 6 : opcode == 0x4E75 ? 4 : 3
        for fail in 1...count {
            var bus = Execution040Bus()
            bus.put([opcode, 0, 0x001E], at: 0x100)
            bus.put([0, 0x120], at: 0x201)
            bus.failOnAccess = fail
            var cpu = MC68040()
            cpu.programCounter = 0x100
            cpu.statusRegister = 0x2704 // BNE not taken still decodes its extension.
            cpu[address: 7] = opcode == 0x61FF ? 0x205 : 0x201
            let before = cpu
            #expect(throws: Execution040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses.count == fail)
            if opcode == 0x61FF && fail == 6 {
                #expect(bus.bytes[0x203] == 1) // Earlier word write of return PC $106 remains.
                #expect(bus.bytes[0x204] == 0x20) // Final byte write failed.
            }
        }
    }
}

private struct Execution040Bus: M68KBus {
    enum Fault: Error { case access }
    struct Access { var address: UInt32; var size: Int; var write: Bool }
    var bytes: [UInt32: UInt8] = [:]
    var accesses: [Access] = []
    var failOnAccess: Int?

    mutating func put(_ words: [UInt16], at address: UInt32) {
        for (index, word) in words.enumerated() {
            bytes[address &+ UInt32(index * 2)] = UInt8(word >> 8)
            bytes[address &+ UInt32(index * 2 + 1)] = UInt8(truncatingIfNeeded: word)
        }
    }
    mutating func access(_ address: UInt32, size: Int, write: Bool) throws {
        #expect(address % UInt32(size) == 0)
        accesses.append(Access(address: address, size: size, write: write))
        if accesses.count == failOnAccess { throw Fault.access }
    }
    mutating func read(_ address: UInt32, size: Int) throws -> UInt32 {
        try access(address, size: size, write: false)
        var value: UInt32 = 0
        for index in 0..<size {
            guard let byte = bytes[address &+ UInt32(index)] else { throw Fault.access }
            value = value << 8 | UInt32(byte)
        }
        return value
    }
    mutating func write(_ value: UInt32, at address: UInt32, size: Int) throws {
        try access(address, size: size, write: true)
        for index in 0..<size {
            bytes[address &+ UInt32(index)] = UInt8(truncatingIfNeeded: value >> ((size - index - 1) * 8))
        }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { UInt8(try read(address, size: 1)) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { UInt16(try read(address, size: 2)) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try read(address, size: 4) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try write(UInt32(value), at: address, size: 1) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try write(UInt32(value), at: address, size: 2) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try write(value, at: address, size: 4) }
}
