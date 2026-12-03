import Testing
import M68K

@Test func mc68040TrapFramesAndRoundTrips() throws {
    // Include user mode with M set: entering supervisor mode selects MSP.
    for mode: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
        for trap: UInt16 in 0..<16 {
            for stack: UInt32 in [0, 1, 2, 3, 0x8123_4500, 0x8123_4501, 0x8123_4502, 0x8123_4503] {
                var cpu = exception040CPU(status: mode | 0x051B)
                cpu.programCounter = 0xFFFF_FFFE
                cpu.vectorBaseRegister = trap & 1 == 0 ? 0x4080_0000 : 0xFFFF_FFF0
                if mode & 0x1000 == 0 { cpu.interruptStackPointer = stack }
                else { cpu.masterStackPointer = stack }
                let before = cpu
                let vectorOffset = UInt32(32 + trap) * 4
                var bus = Exception040Bus()
                bus.putWord(0x4E40 | trap, at: cpu.programCounter)
                bus.putLong(0x9000_0100, at: cpu.vectorBaseRegister &+ vectorOffset)
                bus.putWord(0x4E73, at: 0x9000_0100)
                try cpu.step(memory: &bus)
                var expected = before
                expected.statusRegister |= 0x2000
                expected[address: 7] = stack &- 8
                expected.programCounter = 0x9000_0100
                #expect(cpu == expected)
                #expect(bus.peek(stack &- 8, size: 2) == UInt32(before.statusRegister))
                #expect(bus.peek(stack &- 6, size: 4) == 0)
                #expect(bus.peek(stack &- 2, size: 2) == vectorOffset)
                #expect(bus.resets == 0)
                try cpu.step(memory: &bus)
                expected = before
                expected.programCounter = 0
                #expect(cpu == expected)
            }
        }
    }
}

@Test func mc68040PrivilegeViolationsSaveFaultingPCWithoutExecuting() throws {
    for opcode in Array(UInt16(0x4E60)...UInt16(0x4E6F)) + [0x4E70, 0x4E73] {
        for mode: UInt16 in [0, 0x1000] {
            var cpu = exception040CPU(status: mode | 0x031F)
            let before = cpu
            var bus = Exception040Bus()
            bus.putWord(opcode, at: cpu.programCounter)
            bus.putLong(0x9000_0100, at: cpu.vectorBaseRegister &+ 32)
            bus.putWord(0x4E73, at: 0x9000_0100)
            try cpu.step(memory: &bus)
            var expected = before
            expected.statusRegister |= 0x2000
            expected[address: 7] &-= 8
            expected.programCounter = 0x9000_0100
            #expect(cpu == expected)
            #expect(bus.peek(cpu[address: 7], size: 2) == UInt32(before.statusRegister))
            #expect(bus.peek(cpu[address: 7] &+ 2, size: 4) == before.programCounter)
            #expect(bus.peek(cpu[address: 7] &+ 6, size: 2) == 32)
            #expect(bus.resets == 0)
            #expect(bus.accesses.filter { !$0.write }.map(\.address) == [before.programCounter, before.vectorBaseRegister &+ 32])
            try cpu.step(memory: &bus)
            #expect(cpu == before)
        }
    }
}

@Test func mc68040MoveUSPAndResetPreserveUnrelatedState() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        for opcode in Array(UInt16(0x4E60)...UInt16(0x4E6F)) + [0x4E70] {
            var cpu = exception040CPU(status: mode | 0x071F)
            cpu.programCounter = 0xFFFF_FFFE
            var expected = cpu
            expected.programCounter = 0
            if opcode != 0x4E70 {
                let register = Int(opcode & 7)
                if opcode & 8 == 0 { expected.userStackPointer = cpu[address: register] }
                else { expected[address: register] = cpu.userStackPointer }
            }
            var bus = Exception040Bus()
            bus.putWord(opcode, at: cpu.programCounter)
            try cpu.step(memory: &bus)
            #expect(cpu == expected)
            #expect(bus.resets == (opcode == 0x4E70 ? 1 : 0))
            #expect(bus.accesses.count == 1)
        }
    }
}

@Test func mc68040RTERestoresStatusAfterPoppingOriginalBank() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        for restored: UInt16 in [0, 0x1000, 0x2000, 0x3000, 0xFFFF] {
            for alignment: UInt32 in 0..<4 {
                var cpu = exception040CPU(status: mode)
                cpu[address: 7] = 0xFFFF_FFFC &+ alignment
                let stack = cpu[address: 7]
                var expected = cpu
                expected[address: 7] = stack &+ 8
                expected.statusRegister = restored
                expected.programCounter = 0x8123_4567
                var bus = Exception040Bus()
                bus.putWord(0x4E73, at: cpu.programCounter)
                bus.putWord(restored, at: stack)
                bus.putLong(expected.programCounter, at: stack &+ 2)
                bus.putWord(0x03FC, at: stack &+ 6)
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
                let accessCount = bus.accesses.count
                #expect(throws: CPUError.addressError(address: expected.programCounter, isWrite: false)) { try cpu.step(memory: &bus) }
                #expect(cpu == expected)
                #expect(bus.accesses.count == accessCount)
            }
        }
    }
    for format: UInt16 in 4..<16 where format != 7 {
        for mode: UInt16 in [0x2000, 0x3000, 0xA000, 0x7000] {
            var cpu = exception040CPU(status: mode | 0x051F)
            let before = cpu
            let stack = cpu[address: 7]
            var bus = Exception040Bus()
            bus.putWord(0x4E73, at: cpu.programCounter)
            bus.putWord(0, at: stack)
            bus.putLong(0x1234, at: stack &+ 2)
            bus.putWord(format << 12, at: stack &+ 6)
            bus.putLong(0x9000_0100, at: cpu.vectorBaseRegister &+ 56)
            try cpu.step(memory: &bus)
            var expected = before
            expected.statusRegister &= 0x3FFF
            expected[address: 7] = stack &- 8
            expected.programCounter = 0x9000_0100
            #expect(cpu == expected)
            #expect(bus.peek(stack &- 8, size: 2) == UInt32(before.statusRegister))
            #expect(bus.peek(stack &- 6, size: 4) == before.programCounter)
            #expect(bus.peek(stack &- 2, size: 2) == 56)
            #expect(bus.peek(stack, size: 2) == 0)
            #expect(bus.peek(stack &+ 2, size: 4) == 0x1234)
            #expect(bus.peek(stack &+ 6, size: 2) == UInt32(format << 12))
        }
    }
}
@Test func mc68040RTEFormatErrorHandlerCanRepairAndRetry() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        var cpu = exception040CPU(status: mode | 0x001F)
        let before = cpu
        let stack = cpu[address: 7]
        var bus = Exception040Bus()
        bus.putWord(0x4E73, at: before.programCounter)
        bus.putLong(0x9000_0100, at: before.vectorBaseRegister &+ 56)
        bus.putWord(0x4E73, at: 0x9000_0100)
        bus.putWord(0x0015, at: stack)
        bus.putLong(0x1234, at: stack &+ 2)
        bus.putWord(0x4000, at: stack &+ 6)
        try cpu.step(memory: &bus)
        // Model the handler repairing the original frame, then execute its RTE.
        bus.putWord(0, at: stack &+ 6)
        try cpu.step(memory: &bus)
        #expect(cpu == before)
        try cpu.step(memory: &bus)
        var expected = before
        expected[address: 7] = stack &+ 8
        expected.statusRegister = 0x0015
        expected.programCounter = 0x1234
        #expect(cpu == expected)
    }
}

@Test func mc68040RTEFormatErrorBusFaultsPreserveCPUAndPriorWrites() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        var initial = exception040CPU(status: mode)
        initial[address: 7] = 0x8123_4500
        var setup = Exception040Bus()
        setup.putWord(0x4E73, at: initial.programCounter)
        setup.putLong(0x9000_0100, at: initial.vectorBaseRegister &+ 56)
        setup.putWord(0, at: initial[address: 7])
        setup.putLong(0x1234, at: initial[address: 7] &+ 2)
        setup.putWord(0xF000, at: initial[address: 7] &+ 6)
        var successful = initial
        var reference = setup
        try successful.step(memory: &reference)
        for fail in 1...reference.accesses.count {
            var cpu = initial
            var bus = setup
            bus.failOnAccess = fail
            #expect(throws: Exception040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == initial)
            #expect(bus.accesses.count == fail)
            var expectedBytes = setup.bytes
            for access in reference.accesses.prefix(fail - 1) where access.write {
                for byte in 0..<access.size {
                    let address = access.address &+ UInt32(byte)
                    expectedBytes[address] = reference.bytes[address]
                }
            }
            #expect(bus.bytes == expectedBytes)
        }
    }
}



@Test func mc68040NestedTrapReturnsThroughBothFrames() throws {
    var cpu = exception040CPU(status: 0x1015)
    var bus = Exception040Bus()
    bus.putWord(0x4E40, at: cpu.programCounter)
    bus.putLong(0x1000, at: cpu.vectorBaseRegister &+ 128)
    bus.putLong(0x2000, at: cpu.vectorBaseRegister &+ 132)
    bus.putWord(0x4E41, at: 0x1000)
    bus.putWord(0x4E73, at: 0x1002)
    bus.putWord(0x4E73, at: 0x2000)
    var expected = cpu
    expected.programCounter &+= 2
    try cpu.step(memory: &bus)
    let firstHandler = cpu
    try cpu.step(memory: &bus)
    #expect(cpu.masterStackPointer == firstHandler.masterStackPointer &- 8)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1002)
    #expect(cpu.masterStackPointer == firstHandler.masterStackPointer)
    try cpu.step(memory: &bus)
    #expect(cpu == expected)
}

@Test func mc68040ExceptionFaultsRollbackCPUAndKeepPriorBusEffects() throws {
    for opcode: UInt16 in [0x4E40, 0x4E70, 0x4E73] {
        for alignment: UInt32 in 0..<4 {
            var initial = exception040CPU(status: opcode == 0x4E73 ? 0x3000 : 0x1000)
            initial.masterStackPointer = 0x8123_4500 &+ alignment
            var setup = Exception040Bus()
            setup.putWord(opcode, at: initial.programCounter)
            setup.putLong(0x9000_0100, at: initial.vectorBaseRegister &+ (opcode == 0x4E40 ? 128 : 32))
            if opcode == 0x4E73 {
                setup.putWord(0x15, at: initial.masterStackPointer)
                setup.putLong(0x1234, at: initial.masterStackPointer &+ 2)
                setup.putWord(0, at: initial.masterStackPointer &+ 6)
            }
            var successful = initial
            var reference = setup
            try successful.step(memory: &reference)
            for fail in 1...reference.accesses.count {
                var cpu = initial
                var bus = setup
                bus.failOnAccess = fail
                #expect(throws: Exception040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == initial)
                #expect(bus.accesses.count == fail)
                #expect(bus.resets == 0)
                var expectedBytes = setup.bytes
                for access in reference.accesses.prefix(fail - 1) where access.write {
                    for byte in 0..<access.size {
                        let address = access.address &+ UInt32(byte)
                        expectedBytes[address] = reference.bytes[address]
                    }
                }
                #expect(bus.bytes == expectedBytes)
            }
        }
    }
}
@Test func mc68040MoveToSRImmediateAllValuesAndWrap() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        for value in UInt32(0)...0xFFFF {
            var cpu = exception040CPU(status: mode | 0x071F)
            cpu.programCounter = 0xFFFF_FFFE
            var bus = Exception040Bus()
            bus.putWord(0x46FC, at: cpu.programCounter)
            bus.putWord(UInt16(value), at: 0)
            var expected = cpu
            expected.programCounter = 2
            expected.statusRegister = UInt16(value)
            try cpu.step(memory: &bus)
            #expect(cpu == expected)
            #expect(cpu.statusRegister == UInt16(value) & 0xF71F)
            #expect(bus.accesses.map(\.address) == [0xFFFF_FFFE, 0])
        }
    }
}

@Test func mc68040MoveToSRSourceModesBanksAndFaults() throws {
    for mode: UInt16 in [0x2000, 0x3000] {
        for value: UInt16 in [0, 0x1015, 0x271F, 0x3000, 0xFFFF] {
            for register in 0..<8 {
                for origin: UInt32 in [0, 1, 0x8123_4500, 0x8123_4501, 0xFFFF_FFFF] {
                    let forms: [(UInt16, [UInt16], UInt32?, Int)] = [
                        (UInt16(register), [], nil, 0),
                        (0x10 | UInt16(register), [], origin, 0),
                        (0x18 | UInt16(register), [], origin, 2),
                        (0x20 | UInt16(register), [], origin &- 2, -2),
                        (0x28 | UInt16(register), [0x8000], origin &- 0x8000, 0),
                        (0x28 | UInt16(register), [0x7FFF], origin &+ 0x7FFF, 0),
                        (0x38, [0x8001], 0xFFFF_8001, 0),
                        (0x39, [0xFEDC, 0xBA99], 0xFEDC_BA99, 0),
                        (0x3A, [0x8000], 0x407F_8102, 0),
                        (0x3C, [value], nil, 0)
                    ]
                    for (ea, extensions, address, update) in forms {
                        var initial = exception040CPU(status: mode | 0x071F)
                        initial[address: register] = origin
                        initial[data: register] = 0xABCD_0000 | UInt32(value)
                        var setup = Exception040Bus()
                        setup.putWord(0x46C0 | ea, at: initial.programCounter)
                        for (index, word) in extensions.enumerated() {
                            setup.putWord(word, at: initial.programCounter &+ UInt32(2 + index * 2))
                        }
                        if let address { setup.putWord(value, at: address) }
                        var expected = initial
                        expected[address: register] = origin &+ UInt32(bitPattern: Int32(update))
                        expected.statusRegister = value
                        expected.programCounter &+= UInt32(2 + extensions.count * 2)
                        var cpu = initial
                        var bus = setup
                        try cpu.step(memory: &bus)
                        #expect(cpu == expected)
                        #expect(bus.bytes == setup.bytes)
                        #expect(bus.accesses.allSatisfy { !$0.write })
                        let reads = 1 + extensions.count + (address == nil ? 0 : address! & 1 == 0 ? 1 : 2)
                        #expect(bus.accesses.count == reads)
                        for fail in 1...reads {
                            var failingCPU = initial
                            var failingBus = setup
                            failingBus.failOnAccess = fail
                            #expect(throws: Exception040Bus.Fault.access) { try failingCPU.step(memory: &failingBus) }
                            #expect(failingCPU == initial)
                            #expect(failingBus.bytes == setup.bytes)
                            #expect(failingBus.accesses.count == fail)
                        }
                    }
                }
            }
        }
    }
}

@Test func mc68040MoveToSRPrivilegeFaultsBeforeSourceAccess() throws {
    let sources: [UInt16] = Array(0...7) + Array(0x10...0x2F) + [0x38, 0x39, 0x3A, 0x3C]
    for ea in sources {
        for mode: UInt16 in [0, 0x1000] {
            var initial = exception040CPU(status: mode | 0x071F)
            initial.programCounter = 0xFFFF_FFFE
            var setup = Exception040Bus()
            setup.putWord(0x46C0 | ea, at: initial.programCounter)
            setup.putLong(0x9000_0100, at: initial.vectorBaseRegister &+ 32)
            var expected = initial
            expected.statusRegister |= 0x2000
            expected[address: 7] &-= 8
            expected.programCounter = 0x9000_0100
            var cpu = initial
            var reference = setup
            try cpu.step(memory: &reference)
            #expect(cpu == expected)
            #expect(reference.peek(cpu[address: 7], size: 2) == UInt32(initial.statusRegister))
            #expect(reference.peek(cpu[address: 7] &+ 2, size: 4) == initial.programCounter)
            #expect(reference.peek(cpu[address: 7] &+ 6, size: 2) == 32)
            #expect(reference.accesses.filter { !$0.write }.map(\.address) == [initial.programCounter, initial.vectorBaseRegister &+ 32])
            for fail in 1...reference.accesses.count {
                cpu = initial
                var bus = setup
                bus.failOnAccess = fail
                #expect(throws: Exception040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == initial)
                var expectedBytes = setup.bytes
                for access in reference.accesses.prefix(fail - 1) where access.write {
                    for byte in 0..<access.size {
                        let address = access.address &+ UInt32(byte)
                        expectedBytes[address] = reference.bytes[address]
                    }
                }
                #expect(bus.bytes == expectedBytes)
            }
        }
    }
}

@Test func mc68040MoveToSRUnsupportedModesDoNotReadOperands() throws {
    // An and mode-7 registers 5–7 are invalid.
    for ea: UInt16 in Array(8...15) + [0x3D, 0x3E, 0x3F] {
        var cpu = exception040CPU(status: 0x2700)
        let before = cpu
        var bus = Exception040Bus()
        bus.putWord(0x46C0 | ea, at: cpu.programCounter)
        #expect(throws: CPUError.unsupportedInstruction(opcode: 0x46C0 | ea, address: cpu.programCounter)) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.accesses.count == 1)
    }
}



private func exception040CPU(status: UInt16) -> MC68040 {
    var cpu = MC68040()
    cpu.statusRegister = status
    cpu.programCounter = 0x4080_0100
    cpu.vectorBaseRegister = 0x8000_0000
    cpu.userStackPointer = 0x1111_1111
    cpu.interruptStackPointer = 0x2222_2222
    cpu.masterStackPointer = 0x3333_3333
    for index in 0..<8 { cpu[data: index] = 0x1234_5678 &+ UInt32(index) }
    for index in 0..<7 { cpu[address: index] = 0xABCD_EF00 &+ UInt32(index) }
    return cpu
}

private struct Exception040Bus: M68KBus {
    enum Fault: Error { case access }
    struct Access { var address: UInt32; var size: Int; var write: Bool }
    var bytes: [UInt32: UInt8] = [:]
    var accesses: [Access] = []
    var failOnAccess: Int?
    var resets = 0

    mutating func putWord(_ value: UInt16, at address: UInt32) { put(UInt32(value), at: address, size: 2) }
    mutating func putLong(_ value: UInt32, at address: UInt32) { put(value, at: address, size: 4) }
    mutating func put(_ value: UInt32, at address: UInt32, size: Int) {
        for index in 0..<size {
            bytes[address &+ UInt32(index)] = UInt8(truncatingIfNeeded: value >> ((size - index - 1) * 8))
        }
    }
    func peek(_ address: UInt32, size: Int) -> UInt32? {
        var value: UInt32 = 0
        for index in 0..<size {
            guard let byte = bytes[address &+ UInt32(index)] else { return nil }
            value = value << 8 | UInt32(byte)
        }
        return value
    }
    mutating func access(_ address: UInt32, size: Int, write: Bool) throws {
        #expect(address % UInt32(size) == 0)
        accesses.append(Access(address: address, size: size, write: write))
        if accesses.count == failOnAccess { throw Fault.access }
    }
    mutating func read(_ address: UInt32, size: Int) throws -> UInt32 {
        try access(address, size: size, write: false)
        guard let value = peek(address, size: size) else { throw Fault.access }
        return value
    }
    mutating func write(_ value: UInt32, at address: UInt32, size: Int) throws {
        try access(address, size: size, write: true)
        put(value, at: address, size: size)
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { UInt8(try read(address, size: 1)) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { UInt16(try read(address, size: 2)) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try read(address, size: 4) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try write(UInt32(value), at: address, size: 1) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try write(UInt32(value), at: address, size: 2) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try write(value, at: address, size: 4) }
    mutating func resetDevices() { resets += 1 }
}
