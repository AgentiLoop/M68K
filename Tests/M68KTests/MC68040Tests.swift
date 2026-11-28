import Testing
import M68K

@Test func mc68040StatusMaskAndStackBanks() {
    var cpu = MC68040()
    cpu.userStackPointer = 0x1111_0000
    cpu.interruptStackPointer = 0x2222_0000
    cpu.masterStackPointer = 0x3333_0000
    for index in 0..<8 { cpu[data: index] = UInt32(index) | 0xABCD_0000 }
    for index in 0..<7 { cpu[address: index] = UInt32(index) | 0xFEDC_0000 }
    for status: UInt16 in [0, 0x1000, 0x2000, 0x3000] {
        cpu.statusRegister = status
        let expected: UInt32 = status & 0x2000 == 0 ? 0x1111_0000
            : status & 0x1000 == 0 ? 0x2222_0000 : 0x3333_0000
        #expect(cpu[address: 7] == expected)
        cpu[address: 7] = expected + 4
        #expect(cpu.userStackPointer == (status & 0x2000 == 0 ? expected + 4 : 0x1111_0000))
        #expect(cpu.interruptStackPointer == (status == 0x2000 ? expected + 4 : 0x2222_0000))
        #expect(cpu.masterStackPointer == (status == 0x3000 ? expected + 4 : 0x3333_0000))
        cpu[address: 7] = expected
    }
    cpu.statusRegister = 0xFFFF
    #expect(cpu.statusRegister == 0xF71F)
    for index in 0..<8 { #expect(cpu[data: index] == UInt32(index) | 0xABCD_0000) }
    for index in 0..<7 { #expect(cpu[address: index] == UInt32(index) | 0xFEDC_0000) }
    var copy = cpu
    copy[data: 3] = 0
    copy[address: 4] = 0
    copy.masterStackPointer = 0
    #expect(cpu[data: 3] == 0xABCD_0003)
    #expect(cpu[address: 4] == 0xFEDC_0004)
    #expect(cpu.masterStackPointer == 0x3333_0000)
}

@Test func mc68040ResetLoadsFullWidthVectorsAndPreservesOtherIntegerState() throws {
    var bus = Reset040Bus()
    var cpu = MC68040()
    cpu.statusRegister = 0xFFFF
    cpu.vectorBaseRegister = 0x1000
    cpu.userStackPointer = 0x1111
    cpu.masterStackPointer = 0x2222
    for index in 0..<8 { cpu[data: index] = UInt32(index + 100) }
    for index in 0..<7 { cpu[address: index] = UInt32(index + 200) }
    try cpu.reset(memory: &bus)
    #expect(bus.reads == [0, 4])
    #expect(bus.deviceResets == 0)
    #expect(cpu.statusRegister == 0x271F)
    #expect(cpu.vectorBaseRegister == 0)
    #expect(cpu.programCounter == 0x4080_0000)
    #expect(cpu.interruptStackPointer == 0x8123_4560)
    #expect(cpu[address: 7] == 0x8123_4560)
    #expect(cpu.userStackPointer == 0x1111)
    #expect(cpu.masterStackPointer == 0x2222)
    for index in 0..<8 { #expect(cpu[data: index] == UInt32(index + 100)) }
    for index in 0..<7 { #expect(cpu[address: index] == UInt32(index + 200)) }
}

@Test func mc68040ResetBusFailureLeavesRegistersUnchanged() {
    for address: UInt32 in [0, 4] {
        var bus = Reset040Bus(faultAt: address)
        var cpu = MC68040()
        cpu.statusRegister = 0xF71F
        cpu.vectorBaseRegister = 0x1234
        cpu.programCounter = 0x9876
        cpu.interruptStackPointer = 0x7654
        let before = cpu
        #expect(throws: Reset040Bus.Fault.access) { try cpu.reset(memory: &bus) }
        #expect(cpu == before)
        #expect(bus.reads == (address == 0 ? [0] : [0, 4]))
    }
}

/// Reject everything except the two reset-vector longword reads.
private struct Reset040Bus: M68KBus {
    enum Fault: Error { case access }
    var faultAt: UInt32?
    var reads: [UInt32] = []
    var deviceResets = 0

    mutating func readLong(at address: UInt32) throws -> UInt32 {
        reads.append(address)
        if address == faultAt { throw Fault.access }
        switch address {
        case 0: return 0x8123_4560
        case 4: return 0x4080_0000
        default: throw Fault.access
        }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { throw Fault.access }
    mutating func readWord(at address: UInt32) throws -> UInt16 { throw Fault.access }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Fault.access }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { throw Fault.access }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { throw Fault.access }
    mutating func resetDevices() { deviceResets += 1 }
}
