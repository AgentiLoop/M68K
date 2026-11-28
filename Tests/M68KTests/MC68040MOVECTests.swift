import Testing
import M68K

@Test func mc68040MOVECTransfersAndAliases() throws {
    // M68000PRM 6-22–6-23; MC68040UM 4.2.
    let controls: [(UInt16, WritableKeyPath<MC68040, UInt32>)] = [
        (0x002, \.cacheControlRegister), (0x800, \.userStackPointer),
        (0x801, \.vectorBaseRegister), (0x803, \.masterStackPointer),
        (0x804, \.interruptStackPointer)
    ]
    for (selector, key) in controls {
        for general in 0..<16 {
            for write in [false, true] {
                for master: UInt16 in [0, 0x1000] {
                    for flags: UInt16 in 0..<32 {
                        for value: UInt32 in [0, 0x8000_0000, 0x8000, 0x7FFF_7FFF, .max] {
                            var cpu = MC68040()
                            cpu.programCounter = 0xFFFF_FFFE
                            cpu.statusRegister = 0x2700 | master | flags
                            cpu.userStackPointer = 0x1111_1111
                            cpu.interruptStackPointer = 0x2222_2222
                            cpu.masterStackPointer = 0x3333_3333
                            cpu.vectorBaseRegister = 0x4444_4444
                            cpu.cacheControlRegister = .max
                            for r in 0..<8 {
                                cpu[data: r] = 0xAA00_0000 | UInt32(r)
                                if r < 7 { cpu[address: r] = 0xBB00_0000 | UInt32(r) }
                            }
                            if write {
                                if general < 8 { cpu[data: general] = value }
                                else { cpu[address: general - 8] = value }
                            } else { cpu[keyPath: key] = value }
                            var expected = cpu
                            if write {
                                let source = general < 8 ? cpu[data: general] : cpu[address: general - 8]
                                expected[keyPath: key] = selector == 2 ? source & 0x8000_8000 : source
                            } else {
                                let source = cpu[keyPath: key]
                                if general < 8 { expected[data: general] = source }
                                else { expected[address: general - 8] = source }
                            }
                            expected.programCounter = 2
                            var bus = MOVEC040Bus()
                            bus.words[0xFFFF_FFFE] = write ? 0x4E7B : 0x4E7A
                            bus.words[0] = UInt16(general << 12) | selector
                            let originalWords = bus.words
                            try cpu.step(memory: &bus)
                            #expect(cpu == expected)
                            #expect(bus.accesses == [0xFFFF_FFFE, 0])
                            #expect(bus.words == originalWords)
                            #expect(cpu.cacheControlRegister & 0x7FFF_7FFF == 0)
                        }
                    }
                }
            }
        }
    }
}

@Test func mc68040MOVECUnsupportedSelectorsAndFetchFailures() throws {
    for opcode: UInt16 in [0x4E7A, 0x4E7B] {
        for selector: UInt16 in 0..<4096 where ![2, 3, 4, 5, 6, 7, 0x800, 0x801, 0x803, 0x804].contains(selector) {
            var cpu = MC68040()
            let before = cpu
            var bus = MOVEC040Bus(words: [0: opcode, 2: 0xF000 | selector])
            #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses == [0, 2])
        }
        for fail in 1...2 {
            var cpu = MC68040()
            cpu[data: 0] = .max
            cpu.cacheControlRegister = 0x8000
            let before = cpu
            var bus = MOVEC040Bus(words: [0: opcode, 2: 2], fail: fail)
            #expect(throws: MOVEC040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses.count == fail)
        }
    }
}

@Test func mc68040MOVECPrivilegeFramesAndFaults() throws {
    for opcode: UInt16 in [0x4E7A, 0x4E7B] {
        for master: UInt16 in [0, 0x1000] {
            var initial = MC68040()
            initial.programCounter = 0x100
            initial.statusRegister = master | 0x1F
            initial.userStackPointer = 0x700
            initial.interruptStackPointer = 0x800
            initial.masterStackPointer = 0x900
            initial.vectorBaseRegister = 0x1000
            initial.cacheControlRegister = .max
            let stack: UInt32 = master == 0 ? 0x7F8 : 0x8F8
            // No extension word exists: privilege failure precedes its fetch.
            let words: [UInt32: UInt16] = [0x100: opcode, 0x1020: 0, 0x1022: 0x200]
            var successful = MOVEC040Bus(words: words)
            var cpu = initial
            try cpu.step(memory: &successful)
            var expected = initial
            expected.statusRegister |= 0x2000
            expected[address: 7] = stack
            expected.programCounter = 0x200
            #expect(cpu == expected)
            #expect(successful.words[stack] == initial.statusRegister)
            #expect(successful.words[stack + 2] == 0)
            #expect(successful.words[stack + 4] == 0x100)
            #expect(successful.words[stack + 6] == 32)
            #expect(successful.accesses == [0x100, stack, stack + 2, stack + 4, stack + 6, 0x1020])
            for fail in 1...successful.accesses.count {
                cpu = initial
                var bus = MOVEC040Bus(words: words, fail: fail)
                #expect(throws: MOVEC040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == initial)
                #expect(bus.accesses == Array(successful.accesses.prefix(fail)))
                #expect(bus.words[stack] == (fail > 2 ? initial.statusRegister : nil))
                #expect(bus.words[stack + 2] == (fail > 3 ? 0 : nil))
                #expect(bus.words[stack + 4] == (fail > 4 ? 0x100 : nil))
                #expect(bus.words[stack + 6] == (fail > 5 ? 32 : nil))
            }
        }
    }
}

@Test func mc68040CACRMaskAndReset() throws {
    for bit in 0..<32 {
        var cpu = MC68040()
        cpu.cacheControlRegister = UInt32(1) << bit
        #expect(cpu.cacheControlRegister == (bit == 31 || bit == 15 ? UInt32(1) << bit : 0))
    }
    var initial = MC68040()
    initial.cacheControlRegister = .max
    initial.vectorBaseRegister = 0x1234
    initial.statusRegister = 0x371F
    for fail in 1...2 {
        var cpu = initial
        var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100], fail: fail)
        #expect(throws: MOVEC040Bus.Fault.access) { try cpu.reset(memory: &bus) }
        #expect(cpu == initial)
    }
    var cpu = initial
    var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100])
    try cpu.reset(memory: &bus)
    var expected = initial
    expected.cacheControlRegister = 0
    expected.vectorBaseRegister = 0
    expected.interruptStackPointer = 0x800
    expected.programCounter = 0x100
    expected.statusRegister = 0x271F
    #expect(cpu == expected)
    cpu = initial
    bus = MOVEC040Bus(words: [0: 0x4E70])
    try cpu.step(memory: &bus)
    expected = initial
    expected.programCounter = 2
    #expect(cpu == expected) // RESET instruction is external-device reset only.
    #expect(bus.resets == 1)
}
@Test func mc68040TranslationControlTransfersAndGuard() throws {
    for master: UInt16 in [0, 0x1000] {
        for general in 0..<16 {
            for value: UInt32 in [0, 0x4000, 0x8000, 0xC000, 0xFFFF_3FFF, .max] {
                var cpu = MC68040()
                cpu.statusRegister = 0x271F | master
                cpu.programCounter = 0xFFFF_FFFE
                if general < 8 { cpu[data: general] = value }
                else { cpu[address: general - 8] = value }
                var expected = cpu
                expected.translationControlRegister = value
                expected.programCounter = 2
                var bus = MOVEC040Bus(words: [0xFFFF_FFFE: 0x4E7B, 0: UInt16(general << 12) | 3])
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
                #expect(cpu.translationControlRegister == value & 0xC000)
                #expect(bus.accesses == [0xFFFF_FFFE, 0])
                bus = MOVEC040Bus(words: [2: 0x4E7A, 4: UInt16(general << 12) | 3])
                if value & 0x8000 != 0 {
                    #expect(throws: MC68040.ExecutionError.addressTranslationNotImplemented) { try cpu.step(memory: &bus) }
                    #expect(cpu == expected)
                    #expect(bus.accesses.isEmpty)
                    // Host clears E to allow testing register readback without claiming translation.
                    cpu.translationControlRegister &= 0x4000
                }
                expected = cpu
                let result = value & 0x4000
                if general < 8 { expected[data: general] = result }
                else { expected[address: general - 8] = result }
                expected.programCounter = 6
                try cpu.step(memory: &bus)
                #expect(cpu == expected)
                #expect(bus.accesses == [2, 4])
            }
        }
    }
    for opcode: UInt16 in [0x4E7A, 0x4E7B] {
        for fail in 1...2 {
            var cpu = MC68040()
            cpu.translationControlRegister = 0x4000
            cpu[data: 0] = .max
            let before = cpu
            var bus = MOVEC040Bus(words: [0: opcode, 2: 3], fail: fail)
            #expect(throws: MOVEC040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
        }
    }
}

@Test func mc68040TranslationControlMaskResetAndDisabledExecution() throws {
    for value: UInt32 in 0...0xFFFF {
        var cpu = MC68040()
        cpu.translationControlRegister = 0xFFFF_0000 | value
        #expect(cpu.translationControlRegister == value & 0xC000)
    }
    for control: UInt32 in [0, 0x4000, 0x8000, 0xC000] {
        var initial = MC68040()
        initial.translationControlRegister = control
        initial.programCounter = 0x1234
        for fail in 1...2 {
            var cpu = initial
            var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100], fail: fail)
            #expect(throws: MOVEC040Bus.Fault.access) { try cpu.reset(memory: &bus) }
            #expect(cpu == initial)
        }
        var cpu = initial
        var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100, 0x100: 0x4E70])
        try cpu.reset(memory: &bus)
        var expected = initial
        expected.translationControlRegister = control & 0x4000
        expected.interruptStackPointer = 0x800
        expected.programCounter = 0x100
        #expect(cpu == expected)
        try cpu.step(memory: &bus)
        expected.programCounter = 0x102
        #expect(cpu == expected)
        #expect(bus.resets == 1)
    }
}

private var ttr040Controls: [(UInt16, WritableKeyPath<MC68040, UInt32>)] { [
    (4, \.instructionTransparentTranslationRegister0),
    (5, \.instructionTransparentTranslationRegister1),
    (6, \.dataTransparentTranslationRegister0),
    (7, \.dataTransparentTranslationRegister1)
] }

@Test func mc68040TTRTransfersIsolationAndFaults() throws {
    for (selector, key) in ttr040Controls {
        for general in 0..<16 {
            for master: UInt16 in [0, 0x1000] {
                for flags: UInt16 in 0..<32 {
                    for value: UInt32 in [0, 4, 0x8000, 0x8004, 0x807F_C040, 0x500F_C040, .max] {
                        var cpu = MC68040()
                        cpu.programCounter = 0xFFFF_FFFE
                        cpu.statusRegister = 0x2700 | master | flags
                        for (other, otherKey) in ttr040Controls {
                            cpu[keyPath: otherKey] = UInt32(other) << 24 | 0xC040
                        }
                        if general < 8 { cpu[data: general] = value }
                        else { cpu[address: general - 8] = value }
                        var expected = cpu
                        expected[keyPath: key] = value
                        expected.programCounter = 2
                        var bus = MOVEC040Bus(words: [0xFFFF_FFFE: 0x4E7B, 0: UInt16(general << 12) | selector])
                        let words = bus.words
                        try cpu.step(memory: &bus)
                        #expect(cpu == expected)
                        #expect(cpu[keyPath: key] == value & 0xFFFF_E364)
                        #expect(bus.words == words)
                        #expect(bus.accesses == [0xFFFF_FFFE, 0])
                        // Protected configurations are deliberately outside this execution subset.
                        // Disable E through host access solely to exercise MOVEC readback.
                        if value & 0x8004 == 0x8004 { cpu[keyPath: key] &= ~0x8000 }
                        expected = cpu
                        let result = cpu[keyPath: key]
                        if general < 8 { expected[data: general] = result }
                        else { expected[address: general - 8] = result }
                        expected.programCounter = 6
                        bus = MOVEC040Bus(words: [2: 0x4E7A, 4: UInt16(general << 12) | selector])
                        try cpu.step(memory: &bus)
                        #expect(cpu == expected)
                        #expect(bus.accesses == [2, 4])
                    }
                }
            }
        }
        for opcode: UInt16 in [0x4E7A, 0x4E7B] {
            for fail in 1...2 {
                var cpu = MC68040()
                cpu[keyPath: key] = 0x807F_C040
                cpu[data: 0] = .max
                let before = cpu
                var bus = MOVEC040Bus(words: [0: opcode, 2: selector], fail: fail)
                #expect(throws: MOVEC040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == before)
                #expect(bus.accesses.count == fail)
            }
        }
    }
}

@Test func mc68040TTRMasksAndProtectionBoundary() throws {
    for (_, key) in ttr040Controls {
        for bit in 0..<32 {
            var cpu = MC68040()
            let value = UInt32(1) << bit
            cpu[keyPath: key] = value
            let reserved = [0, 1, 3, 4, 7, 10, 11, 12].contains(bit)
            #expect(cpu[keyPath: key] == (reserved ? 0 : value))
        }
        for low: UInt32 in 0...0xFFFF {
            var cpu = MC68040()
            cpu[keyPath: key] = 0xA55A_0000 | low
            #expect(cpu[keyPath: key] == 0xA55A_0000 | (low & 0xE364))
        }
        for mode: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
            for value: UInt32 in [0, 4, 0x8000, 0x8004, 0x807F_C040, .max] {
                var cpu = MC68040()
                cpu.statusRegister = mode
                cpu[keyPath: key] = value
                let before = cpu
                var bus = MOVEC040Bus(words: [0: 0x4E71])
                if value & 0x8004 == 0x8004 {
                    #expect(throws: MC68040.ExecutionError.transparentTranslationProtectionNotImplemented) { try cpu.step(memory: &bus) }
                    #expect(cpu == before)
                    #expect(bus.accesses.isEmpty)
                } else {
                    try cpu.step(memory: &bus)
                    var expected = before
                    expected.programCounter = 2
                    #expect(cpu == expected)
                    #expect(bus.accesses == [0])
                }
            }
        }
        var cpu = MC68040()
        cpu[keyPath: key] = 0x00FF_C040
        cpu.translationControlRegister = 0x8000
        let before = cpu
        var bus = MOVEC040Bus()
        #expect(throws: MC68040.ExecutionError.addressTranslationNotImplemented) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.accesses.isEmpty) // TTRs do not bypass the unimplemented paged-MMU guard.
    }
}

@Test func mc68040TTRResetAndPrivilege() throws {
    var initial = MC68040()
    initial.statusRegister = 0x371F
    initial.translationControlRegister = 0xC000
    for (selector, key) in ttr040Controls { initial[keyPath: key] = UInt32(selector) << 24 | 0xFFFF }
    for fail in 1...2 {
        var cpu = initial
        var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100], fail: fail)
        #expect(throws: MOVEC040Bus.Fault.access) { try cpu.reset(memory: &bus) }
        #expect(cpu == initial)
    }
    var cpu = initial
    var bus = MOVEC040Bus(words: [0: 0, 2: 0x800, 4: 0, 6: 0x100])
    try cpu.reset(memory: &bus)
    var expected = initial
    expected.statusRegister = 0x271F
    expected.translationControlRegister = 0x4000
    expected.interruptStackPointer = 0x800
    expected.programCounter = 0x100
    for (_, key) in ttr040Controls { expected[keyPath: key] &= ~0x8000 }
    #expect(cpu == expected)
    for (_, key) in ttr040Controls { cpu[keyPath: key] = 0x807F_C040 }
    expected = cpu
    expected.programCounter = 0x102
    bus = MOVEC040Bus(words: [0x100: 0x4E70])
    try cpu.step(memory: &bus)
    #expect(cpu == expected)
    #expect(bus.resets == 1) // RESET instruction must not disable the TTRs.
    for opcode: UInt16 in [0x4E7A, 0x4E7B] {
        cpu.statusRegister = 0x1F
        cpu.programCounter = 0x100
        cpu.interruptStackPointer = 0x800
        initial = cpu
        expected = cpu
        expected.statusRegister = 0x201F
        expected.interruptStackPointer = 0x7F8
        expected.programCounter = 0x200
        let words: [UInt32: UInt16] = [0x100: opcode, 0x20: 0, 0x22: 0x200]
        bus = MOVEC040Bus(words: words) // No extension fetch on privilege violation.
        try cpu.step(memory: &bus)
        #expect(cpu == expected)
        #expect(bus.accesses == [0x100, 0x7F8, 0x7FA, 0x7FC, 0x7FE, 0x20])
        for fail in 1...6 {
            cpu = initial
            bus = MOVEC040Bus(words: words, fail: fail)
            #expect(throws: MOVEC040Bus.Fault.access) { try cpu.step(memory: &bus) }
            #expect(cpu == initial)
        }
    }
}




private struct MOVEC040Bus: M68KBus {
    enum Fault: Error { case access }
    var words: [UInt32: UInt16] = [:]
    var fail: Int? = nil
    var accesses: [UInt32] = []
    var resets = 0
    mutating func record(_ address: UInt32) throws {
        accesses.append(address)
        if accesses.count == fail { throw Fault.access }
    }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        try record(address)
        guard let value = words[address] else { throw Fault.access }
        return value
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 {
        try record(address)
        guard let high = words[address], let low = words[address &+ 2] else { throw Fault.access }
        return UInt32(high) << 16 | UInt32(low)
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try record(address)
        words[address] = value
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try record(address)
        words[address] = UInt16(value >> 16)
        words[address &+ 2] = UInt16(truncatingIfNeeded: value)
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { throw Fault.access }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Fault.access }
    mutating func resetDevices() { resets += 1 }
}
