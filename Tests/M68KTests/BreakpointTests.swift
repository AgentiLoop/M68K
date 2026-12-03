import Testing
@testable import M68K

private struct BreakpointBus: M68KBus {
    var memory = TestBus()
    var response: UInt16?
    var acknowledgements: [UInt8] = []
    var wordReads: [UInt32] = []
    mutating func acknowledgeBreakpoint(_ number: UInt8) -> UInt16? {
        acknowledgements.append(number)
        return response
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try memory.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        wordReads.append(address)
        return try memory.readWord(at: address)
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try memory.readLong(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try memory.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try memory.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try memory.writeLong(value, at: address) }
}

@Test func breakpointReplacementOpcode() throws {
    for model in [MC68040.Model.mc68020, .mc68030] {
        for number in UInt16(0)...7 {
            var bus = BreakpointBus(response: 0x203C) // MOVE.L #imm,D0
            try bus.writeWord(0x4848 | number, at: 0x1000)
            try bus.writeLong(0x89AB_CDEF, at: 0x1002)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 7] = 0x8000
            cpu.statusRegister = 0x2010
            try cpu.step(memory: &bus)
            #expect(cpu[data: 0] == 0x89AB_CDEF)
            #expect(cpu.programCounter == 0x1006)
            #expect(cpu.statusRegister == 0x2018)
            #expect(cpu[address: 7] == 0x8000)
            #expect(bus.acknowledgements == [UInt8(number)])
            #expect(bus.wordReads == [0x1000, 0x1002, 0x1004])
            #expect(try bus.memory.readWord(at: 0x1000) == 0x4848 | number)
        }
    }
}

@Test func breakpointNoResponseAnd68040() throws {
    for model in [MC68040.Model.mc68020, .mc68030, .mc68040] {
        for number in UInt16(0)...7 {
            var bus = BreakpointBus(response: model == .mc68040 ? 0x7001 : nil)
            try bus.writeWord(0x4848 | number, at: 0x1000)
            try bus.writeLong(0x2000, at: 16)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu[address: 7] = 0x8000
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x2000)
            #expect(cpu[data: 0] == 0)
            #expect(cpu[address: 7] == 0x7FF8)
            #expect(try bus.memory.readLong(at: 0x7FFA) == 0x1000)
            #expect(try bus.memory.readWord(at: 0x7FFE) == 16)
            #expect(bus.acknowledgements == [model == .mc68040 ? 0 : UInt8(number)])
        }
    }
}

@Test func breakpointReplacementTraceAndRun() throws {
    for model in [MC68040.Model.mc68020, .mc68030] {
        for trace: UInt16 in [0, 0x4000, 0x8000] {
            var bus = BreakpointBus(response: 0x6006) // BRA.S from original PC + 2
            try bus.writeWord(0x484F, at: 0x1000)
            try bus.writeLong(0x3000, at: 9 * 4)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu.statusRegister = 0x2000 | trace
            cpu[address: 7] = 0x8000
            var executed = 0
            try cpu.run(memory: &bus, instructions: 1, executed: &executed)
            #expect(executed == 1)
            #expect(cpu.programCounter == (trace == 0 ? 0x1008 : 0x3000))
            #expect(bus.acknowledgements == [7])
            if trace != 0 {
                #expect(cpu[address: 7] == 0x7FF4)
                #expect(try bus.memory.readLong(at: 0x7FF6) == 0x1008)
                #expect(try bus.memory.readWord(at: 0x7FFA) == 0x2024)
                #expect(try bus.memory.readLong(at: 0x7FFC) == 0x1000)
            }
        }
    }
}

@Test func breakpointReplacementExceptions() throws {
    for model in [MC68040.Model.mc68020, .mc68030] {
        // RESET in user mode, an unassigned word, and explicit ILLEGAL.
        for (replacement, vector): (UInt16, UInt32) in [(0x4E70, 8), (0x7100, 4), (0x4AFC, 4)] {
            var bus = BreakpointBus(response: replacement)
            try bus.writeWord(0x484B, at: 0x1000)
            try bus.writeLong(0x3000, at: vector * 4)
            var cpu = MC68040(model: model, floatingPointUnit: .none)
            cpu.programCounter = 0x1000
            cpu.statusRegister = 0x0010
            cpu.interruptStackPointer = 0x8000
            cpu.userStackPointer = 0x9000
            try cpu.step(memory: &bus)
            #expect(cpu.programCounter == 0x3000)
            #expect(cpu.userStackPointer == 0x9000)
            #expect(try bus.memory.readWord(at: 0x7FF8) == 0x0010)
            #expect(try bus.memory.readLong(at: 0x7FFA) == 0x1000)
            #expect(try bus.memory.readWord(at: 0x7FFE) == UInt16(vector * 4))
            #expect(bus.acknowledgements == [3])
        }
    }
}

@Test func breakpointRecursiveResponseIsExplicit() throws {
    var bus = BreakpointBus(response: 0x4848)
    try bus.writeWord(0x4849, at: 0x1000)
    var cpu = MC68030()
    cpu.programCounter = 0x1000
    let before = cpu
    #expect(throws: MC68040.ExecutionError.recursiveBreakpointNotImplemented) {
        try cpu.step(memory: &bus)
    }
    #expect(cpu == before)
    #expect(bus.acknowledgements == [1])
}

@Test func breakpoint68000DoesNotAcknowledge() throws {
    var bus = BreakpointBus(response: 0x7001)
    try bus.writeWord(0x484F, at: 0x1000)
    try bus.writeLong(0x3000, at: 16)
    var cpu = MC68000()
    cpu.stopsOnIllegalInstruction = false
    cpu.programCounter = 0x1000
    cpu[address: 7] = 0x8000
    try cpu.step(memory: &bus)
    #expect(cpu.programCounter == 0x3000)
    #expect(cpu[data: 0] == 0)
    #expect(bus.acknowledgements.isEmpty)
}

@Test func breakpointDefaultBusAndTranslatedUserExecution() throws {
    var plain = TestBus()
    #expect(plain.acknowledgeBreakpoint(7) == nil)
    var bus = BreakpointBus(response: 0x7001)
    try bus.writeWord(0x484E, at: 0x1000)
    var cpu = MC68040(model: .mc68030, floatingPointUnit: .none)
    cpu.programCounter = 0x1000
    cpu.statusRegister = 0
    // Enabled 030 MMU, all addresses transparent for all function codes and R/W.
    cpu.translationControl = 0x80C0_AA00
    cpu.instructionTranslation0 = 0x00FF_8177
    try cpu.step(memory: &bus)
    #expect(cpu[data: 0] == 1)
    #expect(cpu.programCounter == 0x1002)
    #expect(cpu.statusRegister == 0)
    #expect(bus.acknowledgements == [6])
}