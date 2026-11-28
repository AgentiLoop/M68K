import Testing
import M68K

@Test func mc68040CacheMaintenanceUncachedStateAndEncodings() throws {
    // M68000PRM 6-3–6-4 and 6-8–6-9: cache, push, scope, register fields.
    for cache: UInt16 in 0..<4 {
        for push: UInt16 in 0..<2 {
            for scope: UInt16 in 1...3 {
                for register: UInt16 in 0..<8 {
                    let opcode = 0xF400 | cache << 6 | push << 5 | scope << 3 | register
                    for master: UInt16 in [0, 0x1000] {
                        for flags: UInt16 in 0..<32 {
                            for cacr: UInt32 in [0, 0x8000, 0x8000_0000, 0x8000_8000] {
                                var cpu = MC68040()
                                cpu.programCounter = 0xFFFF_FFFE
                                cpu.statusRegister = 0x2700 | master | flags
                                cpu.cacheControlRegister = cacr
                                cpu.vectorBaseRegister = 0x1234_5678
                                cpu.userStackPointer = .max
                                cpu.interruptStackPointer = 0x9000_0001
                                cpu.masterStackPointer = 0x8000_0003
                                for r in 0..<8 {
                                    cpu[data: r] = 0xABCD_0000 | UInt32(r)
                                    if r < 7 { cpu[address: r] = 0xFFFF_FFF0 | UInt32(r) }
                                }
                                var expected = cpu
                                expected.programCounter = 0
                                var bus = Cache040Bus(words: [0xFFFF_FFFE: opcode])
                                let words = bus.words
                                try cpu.step(memory: &bus)
                                #expect(cpu == expected)
                                #expect(bus.accesses == [0xFFFF_FFFE])
                                #expect(bus.words == words)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Test func mc68040CacheMaintenanceReservedScopeAndFetchFault() throws {
    for opcode: UInt16 in 0xF400...0xF4FF {
        var cpu = MC68040()
        cpu.cacheControlRegister = .max
        let before = cpu
        var bus = Cache040Bus(words: [0: opcode], fail: 1)
        #expect(throws: Cache040Bus.Fault.access) { try cpu.step(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.accesses == [0])
        if opcode & 0x18 == 0 {
            bus = Cache040Bus(words: [0: opcode])
            // Illegal-instruction exceptions are not implemented by this core yet.
            #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0)) { try cpu.step(memory: &bus) }
            #expect(cpu == before)
            #expect(bus.accesses == [0])
        }
    }
}

@Test func mc68040CacheMaintenancePrivilegeAndPartialFrameFaults() throws {
    for opcode: UInt16 in 0xF400...0xF4FF where opcode & 0x18 != 0 {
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
            let words: [UInt32: UInt16] = [0x100: opcode, 0x1020: 0, 0x1022: 0x200]
            let accesses: [UInt32] = [0x100, stack, stack + 2, stack + 4, stack + 6, 0x1020]
            var cpu = initial
            var bus = Cache040Bus(words: words)
            try cpu.step(memory: &bus)
            var expected = initial
            expected.statusRegister |= 0x2000
            expected[address: 7] = stack
            expected.programCounter = 0x200
            #expect(cpu == expected)
            #expect(bus.accesses == accesses)
            var expectedWords = words
            expectedWords[stack] = initial.statusRegister
            expectedWords[stack + 2] = 0
            expectedWords[stack + 4] = 0x100
            expectedWords[stack + 6] = 32
            #expect(bus.words == expectedWords)
            for fail in 1...6 {
                cpu = initial
                bus = Cache040Bus(words: words, fail: fail)
                #expect(throws: Cache040Bus.Fault.access) { try cpu.step(memory: &bus) }
                #expect(cpu == initial)
                #expect(bus.accesses == Array(accesses.prefix(fail)))
                #expect(bus.words[stack] == (fail > 2 ? initial.statusRegister : nil))
                #expect(bus.words[stack + 2] == (fail > 3 ? 0 : nil))
                #expect(bus.words[stack + 4] == (fail > 4 ? 0x100 : nil))
                #expect(bus.words[stack + 6] == (fail > 5 ? 32 : nil))
            }
        }
    }
}

private struct Cache040Bus: M68KBus {
    enum Fault: Error { case access }
    var words: [UInt32: UInt16]
    var fail: Int? = nil
    var accesses: [UInt32] = []
    mutating func record(_ address: UInt32) throws {
        accesses.append(address)
        if accesses.count == fail { throw Fault.access }
    }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        try record(address)
        guard let word = words[address] else { throw Fault.access }
        return word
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
    mutating func readByte(at address: UInt32) throws -> UInt8 { throw Fault.access }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Fault.access }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { throw Fault.access }
}
