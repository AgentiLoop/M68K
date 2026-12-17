import Testing
import M68K

private func put32(_ bus: inout TestBus, _ value: UInt32, _ address: Int) {
    for i in 0..<4 { bus.ram[address + i] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * i)) }
}
private func put16(_ bus: inout TestBus, _ words: [UInt16], at address: Int) {
    for (i, word) in words.enumerated() {
        bus.ram[address + 2 * i] = UInt8(word >> 8)
        bus.ram[address + 2 * i + 1] = UInt8(truncatingIfNeeded: word)
    }
}
private func get16(_ bus: TestBus, _ address: Int) -> UInt16 {
    UInt16(bus.ram[address]) << 8 | UInt16(bus.ram[address + 1])
}
private func get32(_ bus: TestBus, _ address: Int) -> UInt32 {
    bus.ram[address..<address + 4].reduce(0) { $0 << 8 | UInt32($1) }
}

/// `TestBus` with a bus error (/TEA) for physical $100000–$1FFFFF.
private struct TEABus: M68KBus {
    struct BusError: M68KAccessFault {
        let faultAddress: UInt32
        let faultIsWrite: Bool
    }
    var inner = TestBus()
    func check(_ address: UInt32, write: Bool) throws {
        if (0x10_0000..<0x20_0000).contains(address) { throw BusError(faultAddress: address, faultIsWrite: write) }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { try check(address, write: false); return try inner.readByte(at: address) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { try check(address, write: false); return try inner.readWord(at: address) }
    mutating func longRead(at address: UInt32) throws -> UInt32 { try check(address, write: false); return try inner.longRead(at: address) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try check(address, write: true); try inner.writeByte(value, at: address) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try check(address, write: true); try inner.writeWord(value, at: address) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try check(address, write: true); try inner.writeLong(value, at: address) }
}

/// 4 KB pages. Supervisor tables at $10000/$10200/$10400: pages 0, 4 and 5 identity,
/// page 6 write-protected, $100000 identity (the bus errors there), the rest invalid.
/// User tables at $12000/$12200/$12400: page 1 -> $9000, page 2 write-protected,
/// page 8 supervisor-only, the rest invalid. Access-error vector -> $800.
private func twoSpaceBus() -> TEABus {
    var bus = TEABus()
    put32(&bus.inner, 0x0001_0202, 0x10000)
    put32(&bus.inner, 0x0001_0402, 0x10200)
    put32(&bus.inner, 0x0000_0001, 0x10400)
    put32(&bus.inner, 0x0000_4001, 0x10400 + 4 * 4)
    put32(&bus.inner, 0x0000_5001, 0x10400 + 5 * 4)
    put32(&bus.inner, 0x0000_6005, 0x10400 + 6 * 4)
    put32(&bus.inner, 0x0001_0602, 0x10200 + 4 * 4)
    put32(&bus.inner, 0x0010_0001, 0x10600)
    put32(&bus.inner, 0x0001_2202, 0x12000)
    put32(&bus.inner, 0x0001_2402, 0x12200)
    put32(&bus.inner, 0x0000_9001, 0x12400 + 1 * 4)
    put32(&bus.inner, 0x0000_A005, 0x12400 + 2 * 4)
    put32(&bus.inner, 0x0000_8081, 0x12400 + 8 * 4)
    put32(&bus.inner, 0x0000_0800, 2 * 4)
    put32(&bus.inner, 0x1234_5678, 0x9040)
    return bus
}

struct AccessErrorCase: Sendable, CustomStringConvertible {
    let description: String
    let program: [UInt16]
    var user = false
    var address: UInt32
    var sfc: UInt32 = 0
    var dfc: UInt32 = 0
    /// SSW without the SIZE field: ATC ($0400), RW ($0100), TT (bits 4–3), TM (bits 2–0).
    let status: UInt16
}

private let moveFromA0: [UInt16] = [0x2010]           // MOVE.L (A0),D0
private let moveToA0: [UInt16] = [0x2080]             // MOVE.L D0,(A0)
private let movesFromA0: [UInt16] = [0x0E90, 0x0000]  // MOVES.L (A0),D0
private let movesToA0: [UInt16] = [0x0E90, 0x0800]    // MOVES.L D0,(A0)

private let accessErrorCases: [AccessErrorCase] = [
    AccessErrorCase(description: "supervisor read, invalid page", program: moveFromA0, address: 0x7000, status: 0x0505),
    AccessErrorCase(description: "supervisor write, write-protected page", program: moveToA0, address: 0x6000, status: 0x0405),
    AccessErrorCase(description: "user read, supervisor-only page", program: moveFromA0, user: true, address: 0x8000, status: 0x0501),
    AccessErrorCase(description: "user read, invalid page", program: moveFromA0, user: true, address: 0x3000, status: 0x0501),
    AccessErrorCase(description: "user write, write-protected page", program: moveToA0, user: true, address: 0x2000, status: 0x0401),
    AccessErrorCase(description: "MOVES read of user data, invalid page", program: movesFromA0, address: 0x3000, sfc: 1, status: 0x0501),
    AccessErrorCase(description: "MOVES read of user code, invalid page", program: movesFromA0, address: 0x3000, sfc: 2, status: 0x0501),
    AccessErrorCase(description: "MOVES write of user data, write-protected page", program: movesToA0, address: 0x2000, dfc: 1, status: 0x0401),
    AccessErrorCase(description: "MOVES write of user code, write-protected page", program: movesToA0, address: 0x2000, dfc: 2, status: 0x0401),
    AccessErrorCase(description: "MOVES read of supervisor data, invalid page", program: movesFromA0, address: 0x7000, sfc: 5, status: 0x0505),
    AccessErrorCase(description: "MOVES read of supervisor code, invalid page", program: movesFromA0, address: 0x7000, sfc: 6, status: 0x0505),
    AccessErrorCase(description: "MOVES write of supervisor data, write-protected page", program: movesToA0, address: 0x6000, dfc: 5, status: 0x0405),
    // A bus error is not an ATC fault: ATC stays clear.
    AccessErrorCase(description: "supervisor read, bus error", program: moveFromA0, address: 0x10_0000, status: 0x0105),
    AccessErrorCase(description: "supervisor write, bus error", program: moveToA0, address: 0x10_0000, status: 0x0005),
]

/// MC68040UM 8.4.6.2 (Figure 8-7): ATC is set for a translation fault and clear for a bus
/// error; TM is the transfer modifier of the faulted access, which for MOVES is the
/// function code of Table 3-2 (user 1, supervisor 5) and not the privilege level in SR.
@Test(arguments: accessErrorCases, [false, true])
func mc68040AccessErrorStatusWordNamesTheFaultedSpace(fault: AccessErrorCase, running: Bool) throws {
    var bus = twoSpaceBus()
    // Supervisor code at $100 (identity); user code at logical $1000 (physical $9000).
    put16(&bus.inner, fault.program, at: fault.user ? 0x9000 : 0x100)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.userRootPointer = 0x12000
    cpu.translationControlRegister = 0x8000
    cpu.sourceFunctionCode = fault.sfc
    cpu.destinationFunctionCode = fault.dfc
    cpu.interruptStackPointer = 0x5000
    cpu.userStackPointer = 0x1F00
    cpu.statusRegister = fault.user ? 0x0000 : 0x2000
    cpu.programCounter = fault.user ? 0x1000 : 0x100
    cpu[address: 0] = fault.address
    cpu[data: 0] = 0xCAFE_BABE
    if running {
        var executed = 0
        try cpu.run(memory: &bus, instructions: 1, executed: &executed)
        #expect(executed == 1)
    } else {
        try cpu.step(memory: &bus)
    }
    let frame = 0x5000 - 60
    // A store whose translation faults completes its instruction (MC68040UM 8.4.6.5, page
    // fault example 5): the frame holds the next PC and the store waits in WB2.
    let heldStore = fault.status & 0x0500 == 0x0400
    let start: UInt32 = fault.user ? 0x1000 : 0x100
    #expect(cpu.programCounter == 0x800 && cpu.interruptStackPointer == UInt32(frame), "\(fault)")
    #expect(cpu.statusRegister & 0xFF00 == 0x2000, "\(fault)")
    #expect(get16(bus.inner, frame) & 0xFF00 == (fault.user ? 0x0000 : 0x2000), "\(fault)")
    #expect(get32(bus.inner, frame + 2) == start + (heldStore ? UInt32(fault.program.count * 2) : 0), "\(fault)")
    #expect(get16(bus.inner, frame + 16) == (heldStore ? 0x80 | fault.status & 7 : 0), "\(fault)")
    #expect(get32(bus.inner, frame + 32) == (heldStore ? fault.address : 0), "\(fault)")
    #expect(get32(bus.inner, frame + 36) == (heldStore ? 0xCAFE_BABE : 0), "\(fault)")
    #expect(get16(bus.inner, frame + 6) == 0x7008, "\(fault)")
    #expect(get16(bus.inner, frame + 12) & 0xFF9F == fault.status, "\(fault)")
    #expect(get32(bus.inner, frame + 20) == fault.address, "\(fault)")
    // Nothing was written through the protected or faulting mapping.
    #expect(get32(bus.inner, 0x6000) == 0 && get32(bus.inner, 0xA000) == 0, "\(fault)")
}

/// The fault names the space the access used: the same MOVES succeeds on the user's page 1
/// (invalid for the supervisor) and the plain supervisor read of that address faults.
@Test func mc68040MovesReadsTheUserSpaceItFaultsIn() throws {
    var bus = twoSpaceBus()
    put16(&bus.inner, movesFromA0 + moveFromA0, at: 0x100)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.userRootPointer = 0x12000
    cpu.translationControlRegister = 0x8000
    cpu.sourceFunctionCode = 1
    cpu.interruptStackPointer = 0x5000
    cpu.statusRegister = 0x2000
    cpu.programCounter = 0x100
    cpu[address: 0] = 0x1040
    try cpu.step(memory: &bus)
    #expect(cpu[data: 0] == 0x1234_5678 && cpu.programCounter == 0x104)
    try cpu.step(memory: &bus)
    let frame = 0x5000 - 60
    #expect(cpu.programCounter == 0x800 && get32(bus.inner, frame + 2) == 0x104)
    #expect(get16(bus.inner, frame + 12) & 0xFF9F == 0x0505 && get32(bus.inner, frame + 20) == 0x1040)
}
