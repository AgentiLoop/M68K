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
    for opcode: UInt16 in [0x7100, 0x7FFF, 0xF000] {
        bus.put([opcode], at: 0)
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
        #expect(cpu == expected)
    }
    cpu.statusRegister = 0
    cpu.programCounter = 1
    expected = cpu
    bus.accesses = []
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
@Test func mc68040NonIndexedControlAddresses() throws {
    // Explicit EA encodings and signed results, independent of the decoder.
    for register in 0..<8 {
        for pc: UInt32 in [0x4080_0100, 0xFFFF_FFFE] {
            for origin: UInt32 in [0x8123_4567, 0xFFFF_FFF0, 0] {
                let forms: [(UInt16, [UInt16], UInt32)] = [
                    (0x10 | UInt16(register), [], origin),
                    (0x28 | UInt16(register), [0x8000], origin &- 0x8000),
                    (0x28 | UInt16(register), [0x7FFF], origin &+ 0x7FFF),
                    (0x38, [0x8000], 0xFFFF_8000), (0x38, [0x7FFF], 0x7FFF),
                    (0x39, [0xFEDC, 0xBA98], 0xFEDC_BA98),
                    (0x3A, [0x8000], pc &+ 2 &- 0x8000),
                    (0x3A, [0x60], pc &+ 0x62)
                ]
                for (ea, extensions, target) in forms {
                    for operation in 0..<10 {
                        var bus = Execution040Bus()
                        let opcode: UInt16 = operation == 0 ? 0x4EC0 : operation == 1 ? 0x4E80
                            : 0x41C0 | UInt16((operation - 2) << 9)
                        bus.put([opcode | ea] + extensions, at: pc)
                        var cpu = MC68040()
                        cpu.programCounter = pc
                        cpu.statusRegister = 0x371F
                        cpu[address: 7] = 0x9000_0205
                        cpu[address: register] = origin
                        var expected = cpu
                        let returnPC = pc &+ UInt32(2 + extensions.count * 2)
                        if operation >= 2 {
                            expected[address: operation - 2] = target
                            expected.programCounter = returnPC
                        } else {
                            expected.programCounter = target
                            if operation == 1 { expected[address: 7] = cpu[address: 7] &- 4 }
                        }
                        try cpu.step(memory: &bus)
                        #expect(cpu == expected)
                        #expect(bus.accesses.filter { !$0.write }.count == extensions.count + 1)
                        if operation == 1 {
                            for byte in 0..<4 {
                                #expect(bus.bytes[expected[address: 7] &+ UInt32(byte)] == UInt8(truncatingIfNeeded: returnPC >> (24 - byte * 8)))
                            }
                        } else { #expect(bus.accesses.allSatisfy { !$0.write }) }
                    }
                }
            }
        }
    }
}

@Test func mc68040JSRA7EveryStackBankAndAlignment() throws {
    for status: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
        for stack: UInt32 in [0, 1, 2, 3, 0x8123_4500, 0x8123_4501, 0x8123_4502, 0x8123_4503] {
            var bus = Execution040Bus()
            bus.put([0x4E97], at: 0x100) // JSR (A7): target is the original A7.
            var cpu = MC68040()
            cpu.programCounter = 0x100
            cpu.statusRegister = status | 0x1F
            cpu.userStackPointer = 0x1111
            cpu.interruptStackPointer = 0x2222
            cpu.masterStackPointer = 0x3333
            cpu[address: 7] = stack
            var expected = cpu
            expected.programCounter = stack
            expected[address: 7] = stack &- 4
            try cpu.step(memory: &bus)
            #expect(cpu == expected)
            let sizes = stack & 3 == 0 ? [4] : stack & 1 == 0 ? [2, 2] : [1, 2, 1]
            #expect(bus.accesses.filter(\.write).map(\.size) == sizes)
            if stack & 1 != 0 {
                #expect(throws: CPUError.addressError(address: stack, isWrite: false)) { try cpu.step(memory: &bus) }
                #expect(cpu == expected)
            } else {
                bus.put([0x4E75], at: stack)
                expected[address: 7] = stack
                expected.programCounter = 0x102
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
            }
        }
    }
}

@Test func mc68040ControlRejectsUnsupportedModesWithoutOperands() throws {
    for operation: UInt16 in [0x4EC0, 0x4E80, 0x41C0, 0x4FC0] {
        for ea: UInt16 in 0..<64 {
            if (0x10...0x17).contains(ea) || (0x28...0x2F).contains(ea) || (0x30...0x3B).contains(ea) { continue }
            var bus = Execution040Bus()
            bus.put([operation | ea], at: 0x100)
            var cpu = MC68040()
            cpu.programCounter = 0x100
            let before = cpu
            #expect(throws: CPUError.unsupportedInstruction(opcode: operation | ea, address: 0x100)) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses.count == 1)
        }
    }
}

@Test func mc68040ControlBusFailuresPreserveCPUAndPriorWrites() throws {
    for opcode: UInt16 in [0x4EB9, 0x4EF9, 0x41F9] {
        for fail in 1...(opcode == 0x4EB9 ? 6 : 3) {
            var bus = Execution040Bus()
            bus.put([opcode, 0x8123, 0x4567], at: 0x100)
            bus.put([0xAAAA, 0xAAAA], at: 0x201)
            bus.failOnAccess = fail
            var cpu = MC68040()
            cpu.programCounter = 0x100
            cpu[address: 7] = 0x205
            let before = cpu
            #expect(throws: Execution040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses.count == fail)
            if fail == 6 {
                #expect(bus.bytes[0x201] == 0)
                #expect(bus.bytes[0x202] == 0)
                #expect(bus.bytes[0x203] == 1)
                #expect(bus.bytes[0x204] == 0xAA)
            }
        }
    }
}

@Test func mc68040RegisterArithmeticExhaustiveBytes() throws {
    for operation: UInt16 in [0x9000, 0xB000, 0xD000] {
        for left: UInt32 in 0...255 {
            for right: UInt32 in 0...255 {
                for flags: UInt16 in [0, 0x1F] {
                    var cpu = MC68040()
                    cpu.statusRegister = 0x2700 | flags
                    cpu[data: 0] = 0xABCD_1200 | left
                    cpu[data: 1] = 0x7654_3200 | right
                    try check040Arithmetic(cpu, opcode: operation | 1, bits: 8, source: 1, destination: 0)
                }
            }
        }
    }
}

@Test func mc68040RegisterArithmeticSizesRegistersAndAliases() throws {
    for (size, bits) in [8, 16, 32].enumerated() {
        let sign = UInt32(1) << (bits - 1)
        let mask = UInt32.max >> (32 - bits)
        let values: [UInt32] = [0, 1, sign - 1, sign, sign + 1, mask - 1, mask, 0xA5A5_5A5A]
        for operation: UInt16 in [0x9000, 0xB000, 0xD000] {
            for source in 0..<8 {
                for destination in 0..<8 {
                    for left in values {
                        for right in values {
                            for flags: UInt16 in 0..<32 {
                                var cpu = MC68040()
                                cpu.programCounter = 0xFFFF_FFFE
                                cpu.statusRegister = 0x3700 | flags
                                cpu.userStackPointer = 0x1111_1111
                                cpu.interruptStackPointer = 0x2222_2222
                                cpu.masterStackPointer = 0x3333_3333
                                cpu.vectorBaseRegister = 0x8123_4567
                                for index in 0..<8 { cpu[data: index] = UInt32(index) * 0x1234_567 }
                                for index in 0..<7 { cpu[address: index] = UInt32(index) * 0x7654_321 }
                                cpu[data: source] = right
                                cpu[data: destination] = left
                                let opcode = operation | UInt16(destination << 9) | UInt16(size << 6) | UInt16(source)
                                try check040Arithmetic(cpu, opcode: opcode, bits: bits, source: source, destination: destination)
                            }
                        }
                    }
                }
            }
        }
    }
}

private func check040Arithmetic(_ initial: MC68040, opcode: UInt16, bits: Int, source: Int, destination: Int) throws {
    // Independent signed-range oracle, rather than the implementation's bitwise overflow formula.
    let modulus = Int64(1) << bits
    let half = modulus / 2
    let mask = UInt32(modulus - 1)
    let left = Int64(initial[data: destination] & mask)
    let right = Int64(initial[data: source] & mask)
    let signedLeft = left >= half ? left - modulus : left
    let signedRight = right >= half ? right - modulus : right
    let add = opcode >> 12 == 0xD
    let compare = opcode >> 12 == 0xB
    let unsignedResult = add ? left + right : left - right
    let signedResult = add ? signedLeft + signedRight : signedLeft - signedRight
    let result = UInt32(truncatingIfNeeded: unsignedResult) & mask
    let carry = unsignedResult < 0 || unsignedResult >= modulus
    var expected = initial
    expected.programCounter &+= 2
    var flags: UInt16 = compare ? initial.statusRegister & 0x10 : carry ? 0x10 : 0
    if carry { flags |= 1 }
    if signedResult < -half || signedResult >= half { flags |= 2 }
    if result == 0 { flags |= 4 }
    if Int64(result) >= half { flags |= 8 }
    expected.statusRegister = (initial.statusRegister & 0xFFE0) | flags
    if !compare { expected[data: destination] = (initial[data: destination] & ~mask) | result }
    var cpu = initial
    var bus = Execution040Bus()
    bus.put([opcode], at: cpu.programCounter)
    let bytes = bus.bytes
    try cpu.step(memory: &bus)
    #expect(cpu == expected)
    #expect(bus.bytes == bytes)
    #expect(bus.accesses.count == 1)
    #expect(bus.accesses.first?.address == initial.programCounter)
}

@Test func mc68040RegisterArithmeticDecodeBoundariesAndFetchFaults() throws {
    for operation: UInt16 in [0x8000, 0x9000, 0xB000, 0xC000, 0xD000] {
        for low: UInt16 in 0..<0x1000 {
            let opcode = operation | low
            let opmode = (low >> 6) & 7, mode = (low >> 3) & 7, register = low & 7
            let addressForm = opmode & 3 == 3, toEA = opmode >= 4 && !addressForm
            let logical = operation == 0x8000 || operation == 0xC000 || (operation == 0xB000 && toEA)
            let byte = !addressForm && opmode & 3 == 0
            // MULx.W/DIVx.W ($8/$C opmodes 3 and 7) are decoded separately.
            if (operation == 0x8000 || operation == 0xC000) && addressForm && (mode != 1 && (mode != 7 || register <= 4)) { continue }
            // ADDX/SUBX/CMPM/ABCD/SBCD/EXG/PACK/UNPK reuse the register-pair encodings and are decoded separately.
            if toEA && mode <= 1 {
                let pair = operation == 0x9000 || operation == 0xD000 || operation == 0xB000 || opmode == 4
                    || (operation == 0xC000 && (opmode == 5 || (opmode == 6 && mode == 1)))
                    || (operation == 0x8000 && (opmode == 5 || opmode == 6))
                if pair { continue }
            }
            let invalid = (addressForm && (operation == 0x8000 || operation == 0xC000))
                || (mode == 7 && register > (toEA ? 1 : 4)) || (toEA && mode == 1)
                || (toEA && mode == 0 && operation != 0xB000) || (mode == 1 && (byte || logical))
            var cpu = MC68040()
            cpu.statusRegister = 0x371F
            cpu.programCounter = 0x4080_0100
            let before = cpu
            var bus = Execution040Bus()
            bus.put([opcode], at: cpu.programCounter)
            if !invalid {
                bus.failOnAccess = 1
                #expect(throws: Execution040Bus.Fault.access) { try cpu.step(memory: &bus) }
            } else {
                #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: before.programCounter)) { try cpu.step(memory: &bus) }
            }
            #expect(cpu == before)
            #expect(bus.accesses.count == 1)
        }
    }
}

@Test func mc68040MemoryArithmeticAndLogic() throws {
    func run(_ words: [UInt16], _ setup: (inout MC68040, inout TestBus) -> Void) throws -> (MC68040, TestBus) {
        var bus = TestBus()
        for (offset, word) in words.enumerated() {
            bus.ram[0x1000 + offset * 2] = UInt8(word >> 8)
            bus.ram[0x1001 + offset * 2] = UInt8(truncatingIfNeeded: word)
        }
        var cpu = MC68040()
        cpu.programCounter = 0x1000
        setup(&cpu, &bus)
        try cpu.step(memory: &bus)
        return (cpu, bus)
    }
    // CMP.L -(A0),D0 (Quadra 700 ROM at $2E0C): equal sets Z, A0 predecremented.
    var (cpu, bus) = try run([0xB0A0]) { cpu, bus in
        cpu[address: 0] = 0x2004; cpu[data: 0] = 0x1234_5678; cpu.statusRegister = 0x2710
        bus.ram.replaceSubrange(0x2000..<0x2004, with: [0x12, 0x34, 0x56, 0x78])
    }
    #expect(cpu[address: 0] == 0x2000)
    #expect(cpu.statusRegister == 0x2714)
    // ADD.W D1,(A2): memory destination with carry and X.
    (cpu, bus) = try run([0xD352]) { cpu, bus in
        cpu[data: 1] = 2; cpu[address: 2] = 0x2000; bus.ram[0x2000] = 0xFF; bus.ram[0x2001] = 0xFF
    }
    #expect(bus.ram[0x2000] == 0 && bus.ram[0x2001] == 1)
    #expect(cpu.statusRegister & 0x1F == 0x11)
    // SUBA.W #2,A3 sign-extends and leaves flags alone.
    (cpu, _) = try run([0x96FC, 0xFFFF]) { cpu, _ in cpu[address: 3] = 0x10; cpu.statusRegister = 0x271F }
    #expect(cpu[address: 3] == 0x11)
    #expect(cpu.statusRegister == 0x271F)
    // CMPA.W #$8000,A4 compares the sign-extended long.
    (cpu, _) = try run([0xB8FC, 0x8000]) { cpu, _ in cpu[address: 4] = 0xFFFF_8000; cpu.statusRegister = 0x2700 }
    #expect(cpu.statusRegister == 0x2704)
    // AND.L (A5)+,D2 / OR.B #$80,D3 / EOR.W D4,D5.
    (cpu, _) = try run([0xC49D]) { cpu, bus in
        cpu[address: 5] = 0x2000; cpu[data: 2] = 0xF0F0_F0F0; cpu.statusRegister = 0x2713
        bus.ram.replaceSubrange(0x2000..<0x2004, with: [0xFF, 0, 0xFF, 0])
    }
    #expect(cpu[data: 2] == 0xF000_F000 && cpu[address: 5] == 0x2004 && cpu.statusRegister == 0x2718)
    (cpu, _) = try run([0x863C, 0x0080]) { cpu, _ in cpu[data: 3] = 0x1234_5601 }
    #expect(cpu[data: 3] == 0x1234_5681 && cpu.statusRegister & 0xF == 8)
    (cpu, _) = try run([0xB945]) { cpu, _ in cpu[data: 4] = 0xFFFF; cpu[data: 5] = 0xAAAA_FFFF }
    #expect(cpu[data: 5] == 0xAAAA_0000 && cpu.statusRegister & 0xF == 4)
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

/// Trace (MC68040UM 8.4.2): format $2 frame on vector 9 after the traced instruction.
@Test func mc68040TraceTakesFormat2Exception() throws {
    // T1 traces a NOP; T0 traces NOP and BRA but not an untaken BNE (8.2.6).
    for (status, opcode, traced): (UInt16, UInt16, Bool) in [
        (0xA700, 0x4E71, true), (0x6700, 0x4E71, true), (0x6700, 0x6004, true),
        (0x6704, 0x6604, false), (0x6700, 0x6604, true), (0x2700, 0x6004, false),
    ] {
        var bus = Execution040Bus()
        bus.put([opcode], at: 0x1000)
        bus.put([0x0000, 0x4000], at: 0x24) // vector 9 -> $4000
        var cpu = MC68040()
        cpu.statusRegister = status
        cpu.programCounter = 0x1000
        cpu[address: 7] = 0x8000
        try cpu.step(memory: &bus)
        let next: UInt32 = opcode == 0x4E71 ? 0x1002 : opcode == 0x6004 || status & 4 == 0 ? 0x1006 : 0x1002
        func word(_ address: Int) -> UInt16 {
            UInt16(bus.bytes[UInt32(address)] ?? 0) << 8 | UInt16(bus.bytes[UInt32(address + 1)] ?? 0)
        }
        if traced {
            #expect(cpu.programCounter == 0x4000)
            #expect(cpu.statusRegister & 0xC000 == 0 && cpu.statusRegister & 0x2000 != 0)
            #expect(cpu[address: 7] == 0x8000 - 12)
            #expect(word(0x8000 - 12) == status)
            #expect(word(0x8000 - 10) == UInt16(next >> 16) && word(0x8000 - 8) == UInt16(next & 0xFFFF))
            #expect(word(0x8000 - 6) == 0x2024)
            #expect(word(0x8000 - 2) == 0x1000)
        } else {
            #expect(cpu.programCounter == next)
            #expect(cpu[address: 7] == 0x8000)
        }
    }
}
