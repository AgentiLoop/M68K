import Foundation
import M68K

// Finds opcodes a CPU model does not decode. Every one of the 65,536 first words is
// executed once per candidate extension word (the 64 values of the top six bits with the
// rest clear, which covers the FPU command classes, MOVE16, MOVEC and PMOVE, then 32
// fixed pseudo-random words). An opcode is unassigned when every attempt throws
// `CPUError.unsupportedInstruction`; illegal and line A/F exceptions are not counted.
//
//   swift run -c release M68KOpcodeSweep [--cpu 68000|68020|68030|68040] [table68k]
//
// With a `table68k` file (an opcode table in text form, one instruction bit pattern a
// line with the CPU level it needs; not part of this repository) the opcodes the
// table lists for the CPU but this core leaves unassigned are printed by mnemonic. The
// table is another emulator's reading of the manuals, so a difference is a question for
// the Motorola manuals, not a verdict. A table entry is taken as valid for the CPU when
// its level is at most the CPU's and it is not marked unimplemented on it; its effective
// address fields are expanded with the modes in its brackets (destinations never take
// immediate or PC-relative modes, byte operations never take An as a source operand).
// FBcc conditions $20–$3F are reserved and skipped. Exit status 1 when any differ.

struct Memory: M68KBus {
    var bytes = [UInt8](repeating: 0, count: 1 << 16)
    var written: [Int] = []

    mutating func reset() {
        for index in written { bytes[index] = 0 }
        written.removeAll(keepingCapacity: true)
    }

    mutating func readByte(at address: UInt32) throws -> UInt8 { bytes[Int(address & 0xFFFF)] }
    mutating func readWord(at address: UInt32) throws -> UInt16 {
        UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }
    mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        let index = Int(address & 0xFFFF)
        written.append(index)
        bytes[index] = value
    }
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())
var cpu = "68040"
if let index = arguments.firstIndex(of: "--cpu"), index + 1 < arguments.count {
    cpu = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
}
guard let level = ["68000": 0, "68020": 2, "68030": 3, "68040": 4][cpu] else {
    print("unknown CPU \(cpu)")
    exit(2)
}

var generator: UInt32 = 0x1234_5678
let extensions: [UInt16] = (0..<64).map { UInt16($0) << 10 } + (0..<32).map { _ in
    generator = generator &* 1_664_525 &+ 1_013_904_223
    return UInt16(truncatingIfNeeded: generator >> 16)
}

func decodes(_ opcode: UInt16, extension word: UInt16, memory: inout Memory) -> Bool {
    memory.reset()
    try! memory.writeWord(opcode, at: 0x1000)
    for index in 1..<11 { try! memory.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
    func attempt(_ step: (inout Memory) throws -> Void) -> Bool {
        do { try step(&memory) } catch CPUError.unsupportedInstruction { return false } catch {}
        return true
    }
    switch level {
    case 0:
        var core = MC68000()
        core.stopsOnIllegalInstruction = true
        core.statusRegister = 0x2700; core.programCounter = 0x1000; core[address: 7] = 0x8000
        return attempt { _ = try core.step(memory: &$0) }
    case 2:
        var core = MC68020(coprocessor: .mc68881)
        core.stopsOnIllegalInstruction = true
        core.statusRegister = 0x2700; core.programCounter = 0x1000; core[address: 7] = 0x8000
        return attempt { try core.step(memory: &$0) }
    case 3:
        var core = MC68030(coprocessor: .mc68882)
        core.stopsOnIllegalInstruction = true
        core.statusRegister = 0x2700; core.programCounter = 0x1000; core[address: 7] = 0x8000
        return attempt { try core.step(memory: &$0) }
    default:
        var core = MC68040()
        core.stopsOnIllegalInstruction = true
        core.statusRegister = 0x2700; core.programCounter = 0x1000; core[address: 7] = 0x8000
        return attempt { try core.step(memory: &$0) }
    }
}

var unassigned = Set<Int>()
var memory = Memory()
for opcode in 0..<0x10000 where !extensions.contains(where: { decodes(UInt16(opcode), extension: $0, memory: &memory) }) {
    unassigned.insert(opcode)
}
print("MC\(cpu): \(unassigned.count) unassigned opcodes")

guard let path = arguments.first else {
    var start: Int?
    for opcode in 0...0x10000 {
        if opcode < 0x10000 && unassigned.contains(opcode) { start = start ?? opcode; continue }
        if let first = start { print(String(format: "%04X-%04X", first, opcode - 1)); start = nil }
    }
    exit(0)
}
guard let table = try? String(contentsOfFile: path, encoding: .utf8) else {
    print("cannot read \(path)")
    exit(2)
}

let modes: [String: [(Int, Int)]] = [
    "Dreg": (0..<8).map { (0, $0) }, "Areg": (0..<8).map { (1, $0) }, "Aind": (0..<8).map { (2, $0) },
    "Aipi": (0..<8).map { (3, $0) }, "Apdi": (0..<8).map { (4, $0) }, "Ad16": (0..<8).map { (5, $0) },
    "Ad8r": (0..<8).map { (6, $0) }, "absw": [(7, 0)], "absl": [(7, 1)], "PC16": [(7, 2)],
    "PC8r": [(7, 3)], "Immd": [(7, 4)],
]
let programModes: Set<String> = ["Immd", "PC16", "PC8r"]

/// The modes an `s` or `d` field accepts: its bracket list (`!` excludes; `X-Y` is mode
/// X's encoding read as Y, so X is what counts), else every mode.
func allowedModes(_ field: Character, in text: String) -> [(Int, Int)] {
    var names = Array(modes.keys)
    if let open = text.range(of: "\(field)["), let close = text[open.upperBound...].firstIndex(of: "]") {
        var items = text[open.upperBound..<close].split(separator: ",").map { String($0.split(separator: "-")[0]) }
        if items[0].hasPrefix("!") {
            items[0].removeFirst()
            names = names.filter { !items.contains($0) }
        } else {
            names = items
        }
    }
    if field == "d" { names = names.filter { !programModes.contains($0) } }
    return names.flatMap { modes[$0] ?? [] }
}

var differences: [String: [Int]] = [:]
for line in table.split(separator: "\n") where line.first == "0" || line.first == "1" {
    let fields = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard fields.count > 6, fields[1].count == 3 else { continue }
    let pattern = Array(fields[0].replacingOccurrences(of: " ", with: ""))
    let entryLevel = Int(String(fields[1].first!))!, removedAfter = Int(String(Array(fields[1])[1]))!
    guard entryLevel <= level, entryLevel != 5, pattern.count == 16, !pattern.contains("E") else { continue }
    if (removedAfter == 3 || removedAfter == 4) && level >= removedAfter { continue }
    let text = fields[6...].joined(separator: ":").trimmingCharacters(in: .whitespaces)
    let name = String(text.split(separator: " ")[0])
    let free = pattern.indices.filter { pattern[$0] != "0" && pattern[$0] != "1" }
    let sources = Set(allowedModes("s", in: text).map { $0.0 * 8 + $0.1 })
    let destinations = Set(allowedModes("d", in: text).map { $0.0 * 8 + $0.1 })
    for combination in 0..<(1 << free.count) {
        var opcode = 0, values: [Character: Int] = [:]
        for (index, letter) in pattern.enumerated() {
            var bit = letter == "1" ? 1 : 0
            if let position = free.firstIndex(of: index) {
                bit = (combination >> (free.count - 1 - position)) & 1
                values[letter, default: 0] = values[letter, default: 0] << 1 | bit
            }
            opcode = opcode << 1 | bit
        }
        if values["z"] == 3 { continue }
        if let mode = values["s"], let register = values["S"], !sources.contains(mode * 8 + register) { continue }
        if let mode = values["d"], let register = values["D"], !destinations.contains(mode * 8 + register) { continue }
        let byte = values["z"] == 0 || name.hasSuffix(".B")
        if byte && values["s"] == 1 && ["MOVE", "CMP", "TST", "ADD", "SUB"].contains(name.split(separator: ".")[0]) { continue }
        if name == "FBcc" && values["K", default: 0] >= 0x20 { continue }
        if unassigned.contains(opcode) { differences[name, default: []].append(opcode) }
    }
}
let count = Set(differences.values.joined()).count
print("\(count) opcodes listed in the table are unassigned")
for (name, opcodes) in differences.sorted(by: { $0.key < $1.key }) {
    print(name.padding(toLength: 10, withPad: " ", startingAt: 0), opcodes.count,
          opcodes.sorted().prefix(12).map { String(format: "%04X", $0) }.joined(separator: " "))
}
exit(count == 0 ? 0 : 1)
