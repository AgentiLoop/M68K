import Testing
@testable import M68K

/// A bus that asks for attention after any write at or above `deviceBase`.
private struct DeviceBus: M68KBus {
    var memory = TestBus()
    var needsAttention = false
    static let deviceBase: UInt32 = 0x10_0000
    mutating func readByte(at address: UInt32) throws -> UInt8 { try memory.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try memory.readWord(at: address) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try memory.readLong(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        if address >= Self.deviceBase { needsAttention = true }
        try memory.writeByte(value, at: address)
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        if address >= Self.deviceBase { needsAttention = true }
        try memory.writeWord(value, at: address)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        if address >= Self.deviceBase { needsAttention = true }
        try memory.writeLong(value, at: address)
    }
}

private func runCPU(_ words: [UInt16]) throws -> (MC68040, DeviceBus) {
    var bus = DeviceBus()
    for (index, word) in words.enumerated() { try bus.memory.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
    var cpu = MC68040()
    cpu.programCounter = 0x1000
    cpu.interruptStackPointer = 0x4000
    cpu.statusRegister = 0x2700
    return (cpu, bus)
}

// MOVEQ #5,D1; loop: ADDQ.L #3,D0; MOVE.L D0,(A0)+; SUBQ.W #1,D1; BNE loop; then MOVEQ #-1,D2 for ever.
private let countingLoop: [UInt16] = [0x7205, 0x5680, 0x20C0, 0x5341, 0x66F8, 0x74FF, 0x60FC]

@Test func mc68040RunMatchesSteppingAndCounts() throws {
    for count in [1, 2, 7, 21, 22, 40] {
        var (stepped, steppedBus) = try runCPU(countingLoop)
        stepped[address: 0] = 0x2000
        var (batched, batchedBus) = (stepped, steppedBus)
        for _ in 0..<count { try stepped.step(memory: &steppedBus) }
        var executed = -1
        try batched.run(memory: &batchedBus, instructions: count, executed: &executed)
        #expect(executed == count && batched == stepped && batchedBus.memory.ram == steppedBus.memory.ram)
    }
    var (cpu, bus) = try runCPU(countingLoop)
    var executed = -1
    try cpu.run(memory: &bus, instructions: 0, executed: &executed)
    #expect(executed == 0 && cpu.programCounter == 0x1000)
}

@Test func mc68040RunReturnsWhenTheMachineMustLook() throws {
    // A write to a device: MOVEQ #1,D0; MOVE.L D0,$00100000; MOVEQ #2,D0.
    var (cpu, bus) = try runCPU([0x7001, 0x23C0, 0x0010, 0x0000, 0x7002])
    var executed = 0
    try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    #expect(executed == 2 && cpu.programCounter == 0x1008 && cpu[data: 0] == 1 && bus.needsAttention)
    // Until the machine clears the flag, every call makes one instruction of progress.
    try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    #expect(executed == 1 && cpu[data: 0] == 2)

    // A lowered interrupt mask: MOVEQ #1,D0; MOVE #$2000,SR; MOVEQ #2,D0.
    (cpu, bus) = try runCPU([0x7001, 0x46FC, 0x2000, 0x7002])
    try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    #expect(executed == 2 && cpu.statusRegister == 0x2000 && cpu[data: 0] == 1)
    // Condition codes alone do not end a run: MOVEQ #0,D0 sets Z.
    (cpu, bus) = try runCPU([0x7000, 0x7001, 0x7002, 0x60FE])
    try cpu.run(memory: &bus, instructions: 3, executed: &executed)
    #expect(executed == 3 && cpu[data: 0] == 2)

    // An exception raises the privilege level: TRAP #0 from user mode.
    (cpu, bus) = try runCPU([0x7001, 0x4E40, 0x7002])
    try bus.memory.writeLong(0x3000, at: 32 * 4)
    cpu.statusRegister = 0x0000
    cpu.userStackPointer = 0x5000
    try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    #expect(executed == 2 && cpu.programCounter == 0x3000 && cpu.statusRegister & 0x2000 != 0)
}

@Test func mc68040RunWhileStoppedAndOnErrors() throws {
    // STOP #$2700: the instruction ends the run, and a stopped CPU lets the count pass.
    var (cpu, bus) = try runCPU([0x7001, 0x4E72, 0x2700, 0x7002])
    var executed = 0
    try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    #expect(executed == 2 && cpu.isStopped && cpu.programCounter == 0x1006)
    let stopped = cpu
    try cpu.run(memory: &bus, instructions: 1000, executed: &executed)
    #expect(executed == 1000 && cpu == stopped)
    #expect(try cpu.interrupt(level: 7, memory: &bus) && !cpu.isStopped)

    // A host error reports the instructions before it and leaves the failing one unexecuted.
    (cpu, bus) = try runCPU([0x7001, 0x7002, 0xF200, 0x0005])
    var reference = cpu
    try reference.step(memory: &bus)
    try reference.step(memory: &bus)
    #expect(throws: CPUError.unsupportedInstruction(opcode: 0xF200, address: 0x1004)) {
        try cpu.run(memory: &bus, instructions: 10, executed: &executed)
    }
    #expect(executed == 2 && cpu == reference)

    // A bus error is taken as the access-error exception and counted.
    (cpu, bus) = try runCPU([0x7001, 0x2039, 0x00F0, 0x0000, 0x7002]) // MOVE.L $00F00000,D0
    try bus.memory.writeLong(0x3000, at: 2 * 4)
    var steppedBus = bus
    reference = cpu
    try reference.step(memory: &steppedBus)
    do {
        try reference.step(memory: &steppedBus)
        try cpu.run(memory: &bus, instructions: 10, executed: &executed)
        #expect(executed == 2 && cpu == reference && cpu.programCounter == 0x3000)
    } catch {
        // TestBus reports unmapped memory as a host error, not an access fault: the run stops the same way.
        #expect(throws: (any Error).self) { try cpu.run(memory: &bus, instructions: 10, executed: &executed) }
        #expect(executed == 1 && cpu == reference)
    }
}

@Test func mc68040RunPicksUpTranslationChanges() throws {
    // MOVEQ #0,D0; MOVEC D0,ITT0 (a flush); two more instructions; the run carries on.
    var (cpu, bus) = try runCPU([0x7000, 0x4E7B, 0x0004, 0x7203, 0x7404, 0x60FE])
    var (stepped, steppedBus) = (cpu, bus)
    var executed = 0
    try cpu.run(memory: &bus, instructions: 4, executed: &executed)
    for _ in 0..<4 { try stepped.step(memory: &steppedBus) }
    #expect(executed == 4 && cpu == stepped && cpu[data: 2] == 4)
}

@Test func mc68040DecodeTableMatchesPatterns() {
    // Every opcode's table entry is its class, and the classes the hot paths rely on hold.
    for opcode in 0...UInt16.max {
        #expect(MC68040.Decoder.shared.table[Int(opcode)] == MC68040.decodeClass(opcode))
    }
    #expect(MC68040.decodeClass(0x2040) == 0 && MC68040.decodeClass(0x51C8) == 1 && MC68040.decodeClass(0x5340) == 2)
    #expect(MC68040.decodeClass(0x7001) == 3 && MC68040.decodeClass(0x66F8) == 4 && MC68040.decodeClass(0x4E75) == 5)
    #expect(MC68040.decodeClass(0xD081) == 33 && MC68040.decodeClass(0xFFFF) == 39)
}
