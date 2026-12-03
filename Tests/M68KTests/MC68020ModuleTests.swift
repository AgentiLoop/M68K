import Testing
import M68K

@Test func mc68020ModuleRegistersAndArgumentCounts() throws {
    for general in 0..<16 {
        for count: UInt16 in [0, 1, 255] {
            var bus = TestBus()
            try bus.writeWord(0x06F8, at: 0x1000) // CALLM #count,$3000.w
            try bus.writeWord(count, at: 0x1002)
            try bus.writeWord(0x3000, at: 0x1004)
            try bus.writeLong(0x4000, at: 0x3004)
            try bus.writeLong(0x5000, at: 0x3008)
            try bus.writeWord(UInt16(general) << 12, at: 0x4000)
            try bus.writeWord(0x06C0 | UInt16(general), at: 0x4002)
            var cpu = MC68020()
            cpu.programCounter = 0x1000
            cpu.userStackPointer = 0x8000
            cpu.statusRegister = 0x15
            if general < 8 { cpu[data: general] = 0x12345678 }
            else if general != 15 { cpu[address: general - 8] = 0x12345678 }
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x4002 && cpu.userStackPointer == 0x7FE8)
            if general < 8 { #expect(cpu[data: general] == 0x5000) }
            else if general != 15 { #expect(cpu[address: general - 8] == 0x5000) }
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x1006 && cpu.userStackPointer == 0x8000 + UInt32(count))
            #expect(cpu.statusRegister == 0x15)
            if general < 8 { #expect(cpu[data: general] == 0x12345678) }
            else if general != 15 { #expect(cpu[address: general - 8] == 0x12345678) }
        }
    }
}

@Test func mc68020ModuleInvalidAndUnsupportedControls() throws {
    for opcode: UInt16 in [0x06D0, 0x06C0] {
        for control: UInt16 in [0x0200, 0x1000, 0x2000, 0xE000, 0x0100, 0x8000] {
            var bus = TestBus()
            try bus.writeWord(opcode, at: 0x1000)
            try bus.writeWord(control, at: 0x3000)
            try bus.writeLong(0x2000, at: 14 * 4)
            var cpu = MC68020()
            cpu.programCounter = 0x1000
            cpu.userStackPointer = 0x3000
            cpu.interruptStackPointer = 0x8000
            cpu[address: 0] = 0x3000
            cpu.statusRegister = 0x15
            if control == 0x0100 || control == 0x8000 {
                let before = cpu
                #expect(throws: MC68040.ExecutionError.moduleControlNotImplemented(control: control)) {
                    try cpu.step(memory: &bus)
                }
                #expect(cpu == before)
            } else {
                try cpu.step(memory: &bus)
                #expect(cpu.programCounter == 0x2000 && cpu.userStackPointer == 0x3000)
                #expect(cpu.interruptStackPointer == 0x7FF8)
                #expect(try bus.readLong(at: 0x7FFA) == 0x1000)
                #expect(try bus.readWord(at: 0x7FFE) == 14 * 4)
            }
        }
    }
}

@Test func moduleInstructionsRemainIllegalOnLaterModels() throws {
    for opcode: UInt16 in [0x06D0, 0x06C0, 0x06CF] {
        var bus = TestBus()
        try bus.writeWord(opcode, at: 0x1000)
        try bus.writeLong(0x2000, at: 4 * 4)
        var cpu030 = MC68030()
        cpu030.programCounter = 0x1000
        cpu030.interruptStackPointer = 0x8000
        try cpu030.step(memory: &bus)
        #expect(cpu030.programCounter == 0x2000)
        var cpu040 = MC68040()
        cpu040.programCounter = 0x1000
        #expect(throws: CPUError.unsupportedInstruction(opcode: opcode, address: 0x1000)) {
            try cpu040.step(memory: &bus)
        }
    }
}

@Test func mc68020ModuleReturnTracesChangeOfFlow() throws {
    var bus = TestBus()
    try bus.writeWord(0x06CF, at: 0x1000) // RTM A7, discard saved data pointer.
    try bus.writeLong(0x2000, at: 0x600C)
    try bus.writeLong(0x3000, at: 9 * 4)
    var cpu = MC68020()
    cpu.programCounter = 0x1000
    cpu.userStackPointer = 0x6000
    cpu.interruptStackPointer = 0x8000
    cpu.statusRegister = 0x4000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x3000 && cpu.userStackPointer == 0x6018)
    #expect(cpu.interruptStackPointer == 0x7FF4)
    #expect(try bus.readLong(at: 0x7FF6) == 0x2000)
    #expect(try bus.readLong(at: 0x7FFC) == 0x1000)
}

// MC68020UM 9.7–9.8: type $00, option 000, 24-byte module frame.
@Test func mc68020ModuleCallAndReturn() throws {
    var bus = TestBus()
    try bus.writeWord(0x06D0, at: 0x1000) // CALLM #6,(A0)
    try bus.writeWord(6, at: 0x1002)
    try bus.writeLong(0, at: 0x3000)
    try bus.writeLong(0x4000, at: 0x3004)
    try bus.writeLong(0x5000, at: 0x3008)
    try bus.writeWord(0xA000, at: 0x4000) // Module data pointer in A2.
    try bus.writeWord(0x06CA, at: 0x4002) // RTM A2
    var cpu = MC68020()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu.statusRegister = 0x2715
    cpu[address: 0] = 0x3000
    cpu[address: 2] = 0x1234_5678
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x4002)
    #expect(cpu[address: 7] == 0x7FE8)
    #expect(cpu[address: 2] == 0x5000)
    #expect(cpu.statusRegister == 0x2715)
    #expect(try bus.readWord(at: 0x7FE8) == 0)
    #expect(try bus.readWord(at: 0x7FEA) == 0x15)
    #expect(try bus.readWord(at: 0x7FEC) == 6)
    #expect(try bus.readLong(at: 0x7FF0) == 0x3000)
    #expect(try bus.readLong(at: 0x7FF4) == 0x1004)
    #expect(try bus.readLong(at: 0x7FF8) == 0x1234_5678)
    cpu.statusRegister = 0x2700
    cpu[address: 2] = 0xFFFF_FFFF
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x1004)
    #expect(cpu[address: 7] == 0x8006)
    #expect(cpu[address: 2] == 0x1234_5678)
    #expect(cpu.statusRegister == 0x2715)
}

@Test func mc68020ModuleReturnFromPreparedFrame() throws {
    var bus = TestBus()
    try bus.writeWord(0x06C3, at: 0x1000) // RTM D3
    try bus.writeWord(0, at: 0x6000)
    try bus.writeWord(0x1F, at: 0x6002)
    try bus.writeWord(255, at: 0x6004)
    try bus.writeLong(0x2000, at: 0x600C)
    try bus.writeLong(0x8765_4321, at: 0x6010)
    var cpu = MC68020()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x8000
    cpu.userStackPointer = 0x6000
    cpu.statusRegister = 0
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x2000)
    #expect(cpu.userStackPointer == 0x6117)
    #expect(cpu.interruptStackPointer == 0x8000)
    #expect(cpu[data: 3] == 0x8765_4321)
    #expect(cpu.statusRegister == 0x1F)
}
