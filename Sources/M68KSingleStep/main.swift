import Foundation
import M68K

// Runs the MC68000 against the two SingleStepTests sets for the 68000. Each test is a single
// instruction with the complete state of the registers and memory before and after, and the
// number of CPU clocks it takes.
//
//   github.com/SingleStepTests/680x0, folder 68000/v1: `.json.gz` files, about 8,000 tests per
//     operation, generated with a reference emulator.
//   github.com/SingleStepTests/m68000, folder v1: `.json.bin` files, 2,500 tests per
//     operation, generated with MAME's 68000, which is built from the chip's microcode.
//
// Neither was measured on a 68000, and they disagree with each other in places, so a difference
// is a question to settle with the Motorola manuals rather than a verdict. The tests are not
// part of this repository; download them and pass the folder.
//
//   swift run -c release M68KSingleStep [--show N] [--address-errors] [--clocks] [--only TEXT]
//                                       <folder | file.json[.gz] | file.json.bin>...
//
// A test passes when D0–D7, A0–A6, USP, SSP, SR, PC and every listed byte of memory match
// and nothing else was written. The bus cycles and the prefetch queue are not compared (this
// core models neither). Tests in which the 68000 took an address error are counted apart:
// "exact" when everything matches, "state only" when everything but the seven words of the
// exception frame does, "wrong" otherwise. The clocks `step` returns are compared with the
// test's length and counted in the last two columns; they do not make a test fail. The exit
// status is 0 when no test failed and none is "wrong".
// `--show N` lists the first N failures of each file, `--address-errors` those among the
// address-error tests instead, and `--clocks` the tests whose time differs instead of the
// failures; `--only TEXT` runs the tests whose name contains TEXT.

/// 16 MiB of RAM over the whole 24-bit address space, remembering what was written.
struct Memory: M68KBus {
    var bytes = [UInt8](repeating: 0, count: 1 << 24)
    var written: [UInt32] = []

    mutating func readByte(at address: UInt32) throws -> UInt8 { bytes[Int(address & 0xFF_FFFF)] }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        UInt16(bytes[Int(address & 0xFF_FFFF)]) << 8 | UInt16(bytes[Int((address &+ 1) & 0xFF_FFFF)])
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        bytes[Int(address & 0xFF_FFFF)] = value
        written.append(address & 0xFF_FFFF)
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        let high = address & 0xFF_FFFF
        let low = (address &+ 1) & 0xFF_FFFF
        bytes.withUnsafeMutableBufferPointer { bytes in
            bytes[Int(high)] = UInt8(value >> 8)
            bytes[Int(low)] = UInt8(value & 0xFF)
        }
        written.append(high)
        written.append(low)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(value & 0xFFFF), at: address &+ 2)
    }
}

/// The processor and the listed memory before or after a test. `pc` is the address of the
/// instruction that executes next.
struct State {
    /// D0–D7, A0–A6, USP, SSP.
    var registers = [UInt32](repeating: 0, count: 17)
    var sr: UInt16 = 0
    var pc: UInt32 = 0
    /// The two words at `pc`.
    var prefetch: [UInt16] = []
    var ram: [(address: UInt32, value: UInt8)] = []
}

struct Test {
    var name = ""
    var initial = State()
    var final = State()
    /// CPU clocks the instruction takes.
    var length = 0
    /// Function code and address of each read bus cycle, in order.
    var reads: [(function: Int, address: Int)] = []
}

struct FormatError: Error, CustomStringConvertible {
    var description: String
}

/// The `.json` form of the 680x0 set, gzipped or not.
func loadJSON(_ url: URL) throws -> [Test] {
    var data = try Data(contentsOf: url)
    if url.pathExtension == "gz" {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
    }
    func number(_ state: [String: Any], _ key: String) -> UInt32 {
        UInt32(truncatingIfNeeded: (state[key] as? NSNumber)?.int64Value ?? 0)
    }
    let registerKeys = (0..<8).map { "d\($0)" } + (0..<7).map { "a\($0)" } + ["usp", "ssp"]
    func state(_ json: [String: Any]) -> State {
        var state = State(registers: registerKeys.map { number(json, $0) })
        state.sr = UInt16(truncatingIfNeeded: number(json, "sr"))
        state.pc = number(json, "pc")
        state.prefetch = (json["prefetch"] as? [NSNumber] ?? []).map { UInt16(truncatingIfNeeded: $0.intValue) }
        state.ram = (json["ram"] as? [[NSNumber]] ?? []).map {
            (UInt32(truncatingIfNeeded: $0[0].int64Value) & 0xFF_FFFF, UInt8(truncatingIfNeeded: $0[1].intValue))
        }
        return state
    }
    return (try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []).compactMap { json in
        guard let initial = json["initial"] as? [String: Any], let final = json["final"] as? [String: Any] else { return nil }
        let reads = (json["transactions"] as? [[Any]] ?? []).filter { $0.count >= 4 && $0[0] as? String == "r" }
            .map { (function: ($0[2] as? NSNumber)?.intValue ?? 0, address: ($0[3] as? NSNumber)?.intValue ?? 0) }
        return Test(name: json["name"] as? String ?? "", initial: state(initial), final: state(final),
                    length: (json["length"] as? NSNumber)?.intValue ?? 0, reads: reads)
    }
}

/// The `.json.bin` form of the m68000 set: little-endian records, as its `decode.py` reads
/// them. That set records as PC the address of the next prefetch, which is 4 past the
/// instruction that executes next; 4 is subtracted here.
func loadBinary(_ url: URL) throws -> [Test] {
    let contents = try Data(contentsOf: url)
    return try contents.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
        var position = 0
        func long() throws -> UInt32 {
            guard position + 4 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            defer { position += 4 }
            return UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position, as: UInt32.self))
        }
        func record(_ magic: UInt32) throws {
            guard position + 8 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            position += 8
            guard UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position - 4, as: UInt32.self)) == magic else {
                throw FormatError(description: "\(url.lastPathComponent): unexpected record at byte \(position - 4)")
            }
        }
        func state() throws -> State {
            try record(0x0123_4567)
            var state = State()
            guard position + 88 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            for index in 0..<17 {
                state.registers[index] = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + index * 4, as: UInt32.self))
            }
            state.sr = UInt16(truncatingIfNeeded: UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 68, as: UInt32.self)))
            state.pc = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 72, as: UInt32.self)) &- 4
            state.prefetch = [UInt16(truncatingIfNeeded: UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 76, as: UInt32.self))),
                              UInt16(truncatingIfNeeded: UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 80, as: UInt32.self)))]
            let ramCount = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 84, as: UInt32.self))
            position += 88
            guard Int(ramCount) <= (data.count - position) / 6 else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            state.ram = Array(unsafeUninitializedCapacity: Int(ramCount) * 2) { buffer, count in
                for index in 0..<Int(ramCount) {
                    let address = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position, as: UInt32.self)) & 0xFF_FFFF
                    // A word of memory: high byte at the even address.
                    buffer.initializeElement(at: index * 2, to: (address, data[position + 5]))
                    buffer.initializeElement(at: index * 2 + 1, to: (address | 1, data[position + 4]))
                    position += 6
                }
                count = Int(ramCount) * 2
            }
            return state
        }
        guard try long() == 0x1A3F_5D71 else { throw FormatError(description: "\(url.lastPathComponent) is not a test file") }
        var tests: [Test] = []
        let testCount = try long()
        // Each test needs 20 header bytes, two 96-byte states and 16 cycle-header bytes.
        tests.reserveCapacity(min(Int(testCount), (data.count - position) / 228))
        for _ in 0..<testCount {
            try record(0xABC1_2367)
            try record(0x89AB_CDEF)
            let length = Int(try long())
            guard position + length <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            let name = String(decoding: data[position..<position + length], as: UTF8.self)
            position += length
            var test = Test(name: name, initial: try state(), final: try state())
            try record(0x4567_89AB)
            guard position + 8 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
            let cycleHeader = UInt64(littleEndian: data.loadUnaligned(fromByteOffset: position, as: UInt64.self))
            test.length = Int(UInt32(truncatingIfNeeded: cycleHeader))
            let cycleCount = UInt32(cycleHeader >> 32)
            position += 8
            let cycleStart = position
            for _ in 0..<cycleCount {
                guard position + 5 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
                let kind = data[position]
                position += 5 // kind and its length in clocks
                guard kind != 0 else { continue } // idle
                guard position + 8 <= data.count else { throw FormatError(description: "\(url.lastPathComponent) is truncated") }
                if kind == 2 {
                    let function = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position, as: UInt32.self))
                    let address = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self))
                    if test.reads.isEmpty { test.reads.reserveCapacity(min(Int(cycleCount), (data.count - cycleStart) / 25)) }
                    test.reads.append((Int(function), Int(address)))
                }
                position += 20 // function, address, data bus, UDS, LDS
            }
            tests.append(test)
        }
        return tests
    }
}

struct Tally {
    var tests = 0
    var passed = 0
    var failed = 0
    /// Address-error tests: all, those matching exactly, and those matching outside the frame.
    var addressErrors = 0
    var addressErrorsExact = 0
    var addressErrorsState = 0
    /// Tests whose time in CPU clocks differs from the test's length: those without an
    /// address error, and those with one.
    var clocksWrong = 0
    var addressErrorClocksWrong = 0
    var examples: [String] = []

    static func + (a: Tally, b: Tally) -> Tally {
        Tally(tests: a.tests + b.tests, passed: a.passed + b.passed, failed: a.failed + b.failed,
              addressErrors: a.addressErrors + b.addressErrors, addressErrorsExact: a.addressErrorsExact + b.addressErrorsExact,
              addressErrorsState: a.addressErrorsState + b.addressErrorsState,
              clocksWrong: a.clocksWrong + b.clocksWrong,
              addressErrorClocksWrong: a.addressErrorClocksWrong + b.addressErrorClocksWrong, examples: [])
    }
}

func run(_ url: URL, show: Int, showFrames: Bool, showClocks: Bool, only: String?) throws -> Tally {
    var tally = Tally()
    let tests = try url.pathExtension == "bin" ? loadBinary(url) : loadJSON(url)
    guard !tests.isEmpty else { return tally }
    var start = tests.startIndex
    if let only {
        guard let first = tests.firstIndex(where: { $0.name.contains(only) }) else { return tally }
        start = first
    }
    var memory = Memory()
    var listed = Set<UInt32>()
    let registerNames = (0..<8).map { "D\($0)" } + (0..<7).map { "A\($0)" } + ["USP", "SSP"]
    let nameLog = ProcessInfo.processInfo.environment["M68K_NAMES"] != nil ? FileHandle.standardError : nil
    var differences: [String] = []
    var frameDifferences: [String] = []
    for index in start..<tests.endIndex {
        let test = tests[index]
        if let only, !test.name.contains(only) { continue }
        let initial = test.initial, final = test.final
        // Clear what the previous test left behind.
        memory.bytes.withUnsafeMutableBufferPointer { bytes in
            for address in memory.written { bytes[Int(address)] = 0 }
        }
        memory.written.removeAll(keepingCapacity: true)

        var cpu = MC68000()
        cpu.stopsBeforeTrace = true
        cpu.statusRegister = initial.sr
        for index in 0..<8 { cpu[data: index] = initial.registers[index] }
        for index in 0..<7 { cpu[address: index] = initial.registers[8 + index] }
        cpu.userStackPointer = initial.registers[15]
        cpu.supervisorStackPointer = initial.registers[16]
        cpu.programCounter = initial.pc
        // The two prefetched words are the instruction's first two words.
        for (index, word) in initial.prefetch.enumerated() { try memory.writeWord(word, at: initial.pc &+ UInt32(index * 2)) }
        for (address, value) in initial.ram { try memory.writeByte(value, at: address) }
        let setUp = memory.written.count

        // For finding a test that crashes the core: the last name printed is the culprit.
        nameLog?.write(Data((test.name + "\n").utf8))
        // The 68000 took an address error if it read the vector at addresses 12 and 14 and then
        // fetched two words of the handler (an instruction that reads its operand there
        // fetches one word afterwards).
        let reads = test.reads
        var isAddressError = false
        if let vector = reads.indices.dropLast().last(where: { reads[$0].address == 12 && reads[$0 + 1].address == 14 }) {
            var instructionReads = 0
            for read in reads[(vector + 2)...] where read.function == 6 {
                instructionReads += 1
                if instructionReads > 2 { break }
            }
            isAddressError = instructionReads == 2
        }
        differences.removeAll(keepingCapacity: true)
        frameDifferences.removeAll(keepingCapacity: true)
        var hasDifferences = false
        var hasFrameDifferences = false
        let collectDifferences = tally.examples.count < show && !showClocks && isAddressError == showFrames
        func recordDifference(_ text: @autoclosure () -> String, inFrame: Bool = false) {
            if inFrame { hasFrameDifferences = true } else { hasDifferences = true }
            guard collectDifferences else { return }
            if inFrame {
                if differences.count + frameDifferences.count < 8 { frameDifferences.append(text()) }
            } else if differences.count < 8 {
                differences.append(text())
            }
        }
        var clocks = 0
        do { clocks = try cpu.step(memory: &memory) } catch { recordDifference("threw \(error)") }

        for index in 0..<17 {
            let value: UInt32
            switch index {
            case 0..<8: value = cpu[data: index]
            case 8..<15: value = cpu[address: index - 8]
            case 15: value = cpu.userStackPointer
            default: value = cpu.supervisorStackPointer
            }
            if value != final.registers[index] {
                recordDifference(String(format: "%@=%08X not %08X", registerNames[index], value, final.registers[index]))
            }
        }
        if cpu.statusRegister != final.sr & 0xA71F {
            recordDifference(String(format: "SR=%04X not %04X", cpu.statusRegister, final.sr))
        }
        if cpu.programCounter != final.pc { recordDifference(String(format: "PC=%08X not %08X", cpu.programCounter, final.pc)) }

        // Memory: every listed byte, and no write to an unlisted one. The seven words of an
        // address-error frame are reported apart.
        if !hasDifferences || (collectDifferences && differences.count < 8) {
            let frame = final.registers[16] & 0xFF_FFFF
            let checkWrites = memory.written.count > setUp && (!hasDifferences || (collectDifferences && differences.count < 8))
            for (address, value) in final.ram {
                guard memory.bytes[Int(address)] != value else { continue }
                recordDifference(String(format: "(%06X)=%02X not %02X", address, memory.bytes[Int(address)], value),
                                 inFrame: isAddressError && address &- frame < 14)
                if hasDifferences && (!collectDifferences || differences.count >= 8) { break }
            }
            if checkWrites && (!hasDifferences || (collectDifferences && differences.count < 8)) {
                listed.removeAll(keepingCapacity: true)
                listed.formUnion(final.ram.lazy.map { $0.address })
                for address in memory.written.dropFirst(setUp) where !listed.contains(address) {
                    recordDifference(String(format: "stray write to %06X", address))
                    if !collectDifferences || differences.count >= 8 { break }
                }
            }
        }

        tally.tests += 1
        if isAddressError {
            tally.addressErrors += 1
            if !hasDifferences { tally.addressErrorsState += 1 }
            if !hasDifferences && !hasFrameDifferences { tally.addressErrorsExact += 1 }
        } else if !hasDifferences {
            tally.passed += 1
        } else {
            tally.failed += 1
        }
        if clocks != test.length {
            if isAddressError { tally.addressErrorClocksWrong += 1 } else { tally.clocksWrong += 1 }
        }
        if tally.examples.count < show, isAddressError == showFrames {
            var all = differences + (isAddressError ? frameDifferences.prefix(8 - differences.count).map { "frame " + $0 } : [])
            if showClocks { all = clocks == test.length ? [] : ["\(clocks) clocks not \(test.length)"] }
            if !all.isEmpty {
                tally.examples.append("    \(test.name)\(isAddressError ? " [address error]" : ""): " + all.prefix(8).joined(separator: ", "))
            }
        }
    }
    return tally
}

var arguments = CommandLine.arguments.dropFirst()
var show = 0
var only: String?
var showFrames = false
var showClocks = false
while let first = arguments.first, first.hasPrefix("--") {
    arguments.removeFirst()
    if first == "--show", let value = arguments.first.flatMap({ Int($0) }) { show = value; arguments.removeFirst() }
    else if first == "--only", !arguments.isEmpty { only = arguments.removeFirst() }
    else if first == "--address-errors" { showFrames = true }
    else if first == "--clocks" { showClocks = true }
    else { arguments = [] }
}
guard !arguments.isEmpty else {
    print("Usage: M68KSingleStep [--show N] [--address-errors] [--clocks] [--only TEXT] <folder | file.json[.gz] | file.json.bin>...")
    exit(2)
}
let suffixes = [".json", ".json.gz", ".json.bin"]
func label(_ file: URL) -> String {
    let name = file.lastPathComponent
    for suffix in suffixes.reversed() where name.hasSuffix(suffix) { return String(name.dropLast(suffix.count)) }
    return name
}
var files: [URL] = []
for argument in arguments {
    let url = URL(fileURLWithPath: argument)
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
        files += try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { file in
                let name = file.lastPathComponent
                return suffixes.contains { name.hasSuffix($0) }
            }
    } else {
        files.append(url)
    }
}
files = files.map { (file: $0, name: $0.lastPathComponent) }.sorted { $0.name < $1.name }.map(\.file)

// One file per core; results are printed in file order.
final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var tallies: [Int: Result<Tally, Error>] = [:]
    func set(_ index: Int, _ value: Result<Tally, Error>) { lock.lock(); tallies[index] = value; lock.unlock() }
    func get(_ index: Int) -> Result<Tally, Error>? { lock.lock(); defer { lock.unlock() }; return tallies[index] }
}
/// Not on the main actor, unlike top-level code: the closure runs on Dispatch's worker threads.
nonisolated func runAll(_ list: [URL], show: Int, showFrames: Bool, showClocks: Bool, only: String?) -> Results {
    let results = Results()
    DispatchQueue.concurrentPerform(iterations: list.count) { index in
        results.set(index, Result { try run(list[index], show: show, showFrames: showFrames, showClocks: showClocks, only: only) })
    }
    return results
}
let results = runAll(files, show: show, showFrames: showFrames, showClocks: showClocks, only: only)
var total = Tally()
var unreadable = false
print("file                  tests  passed  failed | address errors: exact  state only  wrong | clocks wrong: plain  address errors")
for (index, file) in files.enumerated() {
    switch results.get(index) {
    case .success(let tally)?:
        total = total + tally
        let state = tally.addressErrorsState - tally.addressErrorsExact, wrong = tally.addressErrors - tally.addressErrorsState
        print(label(file).padding(toLength: 20, withPad: " ", startingAt: 0)
              + String(format: "%7d %7d %7d | %21d %11d %6d | %19d %15d", tally.tests, tally.passed, tally.failed,
                       tally.addressErrorsExact, state, wrong, tally.clocksWrong, tally.addressErrorClocksWrong))
        for example in tally.examples { print(example) }
    case .failure(let error)?:
        unreadable = true
        print("\(label(file)): \(error)")
    case nil: break
    }
}
print("total".padding(toLength: 20, withPad: " ", startingAt: 0)
      + String(format: "%7d %7d %7d | %21d %11d %6d | %19d %15d", total.tests, total.passed, total.failed,
               total.addressErrorsExact, total.addressErrorsState - total.addressErrorsExact,
               total.addressErrors - total.addressErrorsState, total.clocksWrong, total.addressErrorClocksWrong))
exit(!unreadable && total.failed == 0 && total.addressErrors == total.addressErrorsState ? 0 : 1)
