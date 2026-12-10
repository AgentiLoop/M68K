import Foundation
import Testing
import M68K

private struct LineBus: M68KBus {
    enum Failure: Error { case injected }
    struct Access: Equatable {
        let write: Bool
        let address: UInt32
    }
    var words = [UInt32](repeating: 0, count: 256)
    var accesses: [Access] = []
    var recording = true
    var failAt: Int? = nil
    mutating func record(write: Bool, address: UInt32) throws {
        guard recording else { return }
        accesses.append(Access(write: write, address: address))
        if accesses.count - 1 == failAt { throw Failure.injected }
    }
    mutating func readByte(at address: UInt32) throws -> UInt8 { throw Failure.injected }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        address == 0 ? 0xF620 : 0x9000 // MOVE16 (A0)+,(A1)+
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 {
        try record(write: false, address: address)
        return words[Int(address / 4)]
    }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { throw Failure.injected }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { throw Failure.injected }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try record(write: true, address: address)
        words[Int(address / 4)] = value
    }
}

@Test func move16PreservesAccessOrderAndFaults() throws {
    for destination: UInt32 in [0x100, 0x200] {
        for fault in -1..<8 {
            var bus = LineBus()
            for index in 0..<4 { bus.words[64 + index] = UInt32(index + 1) * 0x1234567 }
            let original = bus.words
            bus.failAt = fault < 0 ? nil : fault
            var cpu = MC68040()
            cpu.programCounter = 0
            cpu[address: 0] = 0x107
            cpu[address: 1] = destination + 11
            let before = cpu
            do {
                try cpu.step(memory: &bus)
                #expect(fault == -1)
                #expect(cpu.programCounter == 4)
                #expect(cpu[address: 0] == 0x117)
                #expect(cpu[address: 1] == destination + 27)
            } catch LineBus.Failure.injected {
                #expect(fault >= 0)
                #expect(cpu == before)
            }
            let expected = (0..<4).map { LineBus.Access(write: false, address: 0x100 + UInt32($0 * 4)) }
                + (0..<4).map { LineBus.Access(write: true, address: destination + UInt32($0 * 4)) }
            #expect(bus.accesses == Array(expected.prefix(fault < 0 ? 8 : fault + 1)))
            let writes = fault < 0 ? 4 : max(0, fault - 4)
            var expectedWords = original
            for index in 0..<writes { expectedWords[Int(destination / 4) + index] = original[64 + index] }
            #expect(bus.words == expectedWords)
        }
    }
}

// M68K_MOVE16_BENCHMARK=1 swift test -c release --filter move16AllocationBenchmark
@Test func move16AllocationBenchmark() throws {
    guard ProcessInfo.processInfo.environment["M68K_MOVE16_BENCHMARK"] == "1" else { return }
    var samples: [Double] = []
    var checksum: UInt64 = 0
    for _ in 0..<5 {
        var bus = LineBus()
        bus.recording = false
        bus.words[64] = 0x12345678
        var cpu = MC68040()
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<500_000 {
            cpu.programCounter = 0
            cpu[address: 0] = 0x100
            cpu[address: 1] = 0x200
            try cpu.step(memory: &bus)
        }
        samples.append(ProcessInfo.processInfo.systemUptime - start)
        checksum &+= UInt64(bus.words[128]) + UInt64(cpu.programCounter)
    }
    print("MOVE16 500000 instructions: median \(samples.sorted()[2]) seconds; checksum \(checksum); samples \(samples)")
}
