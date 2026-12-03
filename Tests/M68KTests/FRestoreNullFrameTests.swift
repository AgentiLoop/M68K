import Testing
@testable import M68K

// MC68040UM Figure 9-10(b), p. 9-41: null-frame version is zero;
// bits 23–16 are undefined, not a size that FRESTORE may validate.
@Test func mc68040RestoreNullIgnoresSizeByte() throws {
    for size in UInt32(0)...255 {
        for postincrement in [false, true] {
            var cpu = MC68040()
            var bus = TestBus()
            cpu.programCounter = 0x1000
            cpu.interruptStackPointer = 0x8000
            cpu[address: 0] = 0x3000
            cpu[address: 1] = 0x4000
            cpu.floatingPointControl = 0x1234
            cpu.floatingPointStatus = 0x0FFF_FFF8
            cpu.floatingPointInstructionAddress = 0x12345678
            cpu.floatingPointNull = false
            for register in 0..<8 {
                cpu.fpRegisters[register] = .init(exponent: 0x3FFF, significand: 0x8000_0000_0000_0000)
            }
            try bus.writeWord(postincrement ? 0xF358 : 0xF350, at: 0x1000) // FRESTORE (A0)[+]
            try bus.writeWord(0xF311, at: 0x1002) // FSAVE (A1)
            try bus.writeLong(size << 16, at: 0x3000)
            try bus.writeLong(0xDEAD_BEEF, at: 0x3004)
            try bus.writeLong(0x2000, at: 14 * 4)
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x1002)
            #expect(cpu[address: 0] == (postincrement ? 0x3004 : 0x3000))
            #expect(cpu.interruptStackPointer == 0x8000)
            #expect(cpu.floatingPointNull)
            #expect(cpu.floatingPointControl == 0)
            #expect(cpu.floatingPointStatus == 0)
            #expect(cpu.floatingPointInstructionAddress == 0)
            for register in 0..<8 {
                #expect(cpu.fpRegisters[register].exponent == 0x7FFF)
                #expect(cpu.fpRegisters[register].significand & 0x4000_0000_0000_0000 != 0)
            }
            if cpu.programCounter == 0x1002 {
                try cpu.step(memory: &bus)
                #expect(try bus.readLong(at: 0x4000) == 0)
            }
            #expect(try bus.readLong(at: 0x3004) == 0xDEAD_BEEF)
        }
    }
}

@Test func mc68040RestoreNullStillRequiresSupervisor() throws {
    var cpu = MC68040()
    var bus = TestBus()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu.userStackPointer = 0x7000
    cpu.statusRegister = 0
    cpu[address: 0] = 0x3000
    cpu.floatingPointControl = 0x1234
    cpu.floatingPointNull = false
    try bus.writeWord(0xF358, at: 0x1000)
    try bus.writeLong(0x00FF_0000, at: 0x3000)
    try bus.writeLong(0x2000, at: 8 * 4)
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000)
    #expect(cpu[address: 0] == 0x3000)
    #expect(cpu.userStackPointer == 0x7000)
    #expect(cpu.floatingPointControl == 0x1234)
    #expect(!cpu.floatingPointNull)
    #expect(try bus.readLong(at: cpu.interruptStackPointer + 2) == 0x1000)
}

@Test func mc68040RestoreRejectsUnknownNonzeroVersion() throws {
    for header: UInt32 in [0x0100_0000, 0x01FF_0000, 0x4200_0000, 0xFFFF_0000] {
        var cpu = MC68040()
        var bus = TestBus()
        cpu.programCounter = 0x1000
        cpu.interruptStackPointer = 0x8000
        cpu[address: 0] = 0x3000
        cpu.floatingPointControl = 0x1234
        cpu.floatingPointNull = false
        try bus.writeWord(0xF358, at: 0x1000)
        try bus.writeLong(header, at: 0x3000)
        try bus.writeLong(0x2000, at: 14 * 4)
        try cpu.step(memory: &bus)
        #expect(cpu.programCounter == 0x2000)
        #expect(cpu[address: 0] == 0x3000)
        #expect(cpu.floatingPointControl == 0x1234)
        #expect(!cpu.floatingPointNull)
        #expect(try bus.readLong(at: cpu.interruptStackPointer + 2) == 0x1000)
    }
}
