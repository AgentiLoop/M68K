import Darwin
import Testing
@testable import M68K

// What the tests of `run` share: a bus that lists its accesses, and the comparison of
// `run` with as many calls of `step`.

struct BusFault: M68KAccessFault, Equatable {
    let faultAddress: UInt32
    let faultIsWrite: Bool
}

struct Unmapped: Error, Equatable {
    let address: UInt32
}

/// 128 KiB of memory that lists every access made to it. An access to `faults` is a bus
/// error, one beyond the memory stops the host, and a write to `device` asks for attention.
struct RecordingBus: M68KBus {
    struct Access: Equatable {
        var write: Bool
        var size: UInt8
        var address: UInt32
        var value: UInt32
    }

    static let size: UInt32 = 0x2_0000
    static let faults: Range<UInt32> = 0x1_8000..<0x1_8040
    static let device: Range<UInt32> = 0x1_C000..<0x1_C040
    var ram = [UInt8](repeating: 0, count: Int(size))
    var log: [Access] = []
    var needsAttention = false

    private mutating func access(_ address: UInt32, size: UInt32, write: Bool) throws {
        guard address <= Self.size - size else { throw Unmapped(address: address) }
        if address < Self.faults.upperBound && address &+ size > Self.faults.lowerBound {
            throw BusFault(faultAddress: address, faultIsWrite: write)
        }
        if write && address < Self.device.upperBound && address &+ size > Self.device.lowerBound { needsAttention = true }
    }

    private mutating func read(_ address: UInt32, size: UInt32) throws -> UInt32 {
        try access(address, size: size, write: false)
        var value: UInt32 = 0
        for index in 0..<size { value = value << 8 | UInt32(ram[Int(address + index)]) }
        log.append(Access(write: false, size: UInt8(size), address: address, value: value))
        return value
    }

    private mutating func write(_ value: UInt32, _ address: UInt32, size: UInt32) throws {
        try access(address, size: size, write: true)
        for index in 0..<size { ram[Int(address + index)] = UInt8(truncatingIfNeeded: value >> (8 * (size - 1 - index))) }
        log.append(Access(write: true, size: UInt8(size), address: address, value: value))
    }

    mutating func readByte(at address: UInt32) throws -> UInt8 { UInt8(try read(address, size: 1)) }
    mutating func readWord(at address: UInt32) throws -> UInt16 { UInt16(try read(address, size: 2)) }
    mutating func readLong(at address: UInt32) throws -> UInt32 { try read(address, size: 4) }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws { try write(UInt32(value), address, size: 1) }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws { try write(UInt32(value), address, size: 2) }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws { try write(value, address, size: 4) }

    mutating func put(_ value: UInt32, at address: UInt32) {
        for index in 0..<4 { ram[Int(address) + index] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * index)) }
    }
    mutating func put(_ words: [UInt16], at address: UInt32) {
        for (index, word) in words.enumerated() {
            ram[Int(address) + index * 2] = UInt8(word >> 8)
            ram[Int(address) + index * 2 + 1] = UInt8(word & 0xFF)
        }
    }
}

struct Generator {
    var state: UInt64
    mutating func next() -> UInt32 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return UInt32(truncatingIfNeeded: state >> 33)
    }
    mutating func below(_ limit: Int) -> Int { Int(next() % UInt32(limit)) }
    mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
}

/// Runs the same machine twice, once with `run` in batches of `counts` and once with as
/// many calls of `step`, and compares after every batch. The result is the number of
/// instructions done.
@discardableResult
func compareRunWithStep(_ cpu: () -> MC68040, _ bus: RecordingBus, counts: () -> Int, instructions: Int,
                     _ comment: Comment, routines: any M68KHostRoutines = NoHostRoutines(), writesOnly: Bool = false) -> Int {
    // Two processors made alike and not one copied: copies share their translation cache.
    var batched = cpu(), stepped = cpu()
    var batchedBus = bus, steppedBus = bus
    var total = 0
    while total < instructions {
        var executed = -1
        var thrown: (any Error)?, expected: (any Error)?
        do { try batched.run(memory: &batchedBus, instructions: counts(), executed: &executed, routines: routines) } catch { thrown = error }
        var done = 0
        do {
            while done < executed {
                // `run` returns after the instruction that asked for attention, not later.
                if steppedBus.needsAttention { Issue.record("ran on although the bus needed attention: \(comment)"); return total }
                try stepped.step(memory: &steppedBus)
                done += 1
            }
            if thrown != nil { try stepped.step(memory: &steppedBus) }
        } catch { expected = error }
        total += executed
        guard thrown.map({ "\($0)" }) == expected.map({ "\($0)" }) else {
            Issue.record("after \(total) instructions run threw \(String(describing: thrown)), step \(String(describing: expected)): \(comment)")
            return total
        }
        let sameMemory = batchedBus.ram.withUnsafeBytes { lhs in
            steppedBus.ram.withUnsafeBytes { rhs in
                lhs.count == rhs.count && (lhs.isEmpty || memcmp(lhs.baseAddress!, rhs.baseAddress!, lhs.count) == 0)
            }
        }
        guard batched == stepped, sameMemory, batchedBus.needsAttention == steppedBus.needsAttention else {
            Issue.record("after \(total) instructions the processors or memories differ: \(comment)")
            return total
        }
        // A host routine need not repeat the reads of its own instruction words.
        let batchedLog = writesOnly ? batchedBus.log.filter(\.write) : batchedBus.log
        let steppedLog = writesOnly ? steppedBus.log.filter(\.write) : steppedBus.log
        guard batchedLog == steppedLog else {
            let first = zip(batchedLog, steppedLog).enumerated().first { $0.element.0 != $0.element.1 }
            Issue.record("after \(total) instructions the accesses differ (\(batchedLog.count) and \(steppedLog.count), first \(String(describing: first))): \(comment)")
            return total
        }
        if thrown != nil { break }
        batchedBus.log.removeAll(keepingCapacity: true)
        steppedBus.log.removeAll(keepingCapacity: true)
        batchedBus.needsAttention = false
        steppedBus.needsAttention = false
    }
    return total
}

/// Handlers: bus error, address error and illegal instruction stay where they are; trace returns.
func vectors(_ bus: inout RecordingBus) {
    for (vector, handler) in [(2, 0x3000), (3, 0x3010), (4, 0x3020), (9, 0x3030)] as [(UInt32, UInt32)] {
        bus.put(handler, at: vector * 4)
    }
    bus.put([0x60FE], at: 0x3000)
    bus.put([0x60FE], at: 0x3010)
    bus.put([0x60FE], at: 0x3020)
    bus.put([0x4E73], at: 0x3030)
}

/// Every page maps to itself (4 KB pages; tables at $1E000), except: $10000 is not
/// resident, $11000 is write-protected and $12000 is the memory of $13000.
func tables(_ bus: inout RecordingBus) {
    bus.put(0x0001_E202, at: 0x1E000)
    bus.put(0x0001_E402, at: 0x1E200)
    for page in 0..<32 as Range<UInt32> { bus.put(page << 12 | 1, at: 0x1E400 + page * 4) }
    bus.put(0, at: 0x1E400 + 0x10 * 4)
    bus.put(0x0001_1005, at: 0x1E400 + 0x11 * 4)
    bus.put(0x0001_3001, at: 0x1E400 + 0x12 * 4)
}
