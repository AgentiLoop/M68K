import Foundation
import Testing
@testable import M68K

// Measurement, not a check: it runs only when M68K_TIMING is set, and prints what `run`
// takes for an instruction of some loops over plain memory.

private struct FlatBus: M68KBus {
    var ram = [UInt8](repeating: 0, count: 1 << 20)
    mutating func readByte(at a: UInt32) throws -> UInt8 { ram[Int(a & 0xFFFFF)] }
    mutating func readWord(at a: UInt32) throws -> UInt16 { let o = Int(a & 0xFFFFE); return UInt16(ram[o]) << 8 | UInt16(ram[o + 1]) }
    mutating func readLong(at a: UInt32) throws -> UInt32 {
        let o = Int(a & 0xFFFFC); return UInt32(ram[o]) << 24 | UInt32(ram[o + 1]) << 16 | UInt32(ram[o + 2]) << 8 | UInt32(ram[o + 3])
    }
    mutating func writeByte(_ v: UInt8, at a: UInt32) throws { ram[Int(a & 0xFFFFF)] = v }
    mutating func writeWord(_ v: UInt16, at a: UInt32) throws { let o = Int(a & 0xFFFFE); ram[o] = UInt8(v >> 8); ram[o + 1] = UInt8(v & 0xFF) }
    mutating func writeLong(_ v: UInt32, at a: UInt32) throws {
        let o = Int(a & 0xFFFFC)
        ram[o] = UInt8(v >> 24); ram[o + 1] = UInt8(truncatingIfNeeded: v >> 16); ram[o + 2] = UInt8(truncatingIfNeeded: v >> 8); ram[o + 3] = UInt8(truncatingIfNeeded: v)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["M68K_TIMING"] != nil))
func runTiming() throws {
    // Each loop ends by setting its pointers and its count anew and beginning again:
    // LEA $20000,A0; LEA $20000,A2; LEA $40000,A1; LEA $40000,A3; then the count; BRA.
    func timed(_ name: String, _ loop: [UInt16], count: [UInt16]) throws {
        var bus = FlatBus()
        var words = loop
        words += [0x41F9, 0x0002, 0x0000, 0x45F9, 0x0002, 0x0000, 0x43F9, 0x0004, 0x0000, 0x47F9, 0x0004, 0x0000] + count
        words += [0x6000, UInt16(truncatingIfNeeded: -(words.count * 2 + 2))]
        for (index, word) in words.enumerated() { try bus.writeWord(word, at: 0x1000 + UInt32(index * 2)) }
        var cpu = MC68040()
        cpu.statusRegister = 0x2700
        cpu.programCounter = 0x1000 + UInt32(loop.count * 2)
        var total = 0, executed = 0
        let start = ProcessInfo.processInfo.systemUptime
        while total < 60_000_000 { try cpu.run(memory: &bus, instructions: 256, executed: &executed); total += executed }
        let seconds = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "TIMING %@: %.2f ns an instruction (%.0f million a second)", name, seconds * 1e9 / Double(total), Double(total) / seconds / 1e6))
    }
    // MOVE.W D0,(A3)+; SUBQ #1,A1; TST.L A1; BNE: the count is in A1 (MOVEA.W #1000,A1 after the LEAs).
    try timed("fill of 16-bit pixels", [0x36C0, 0x5349, 0x4A89, 0x66F8], count: [0x327C, 0x03E8])
    // CLR.W D2; MOVE.B (A2),D2; MOVE.W D2,D0; ASL.W #8,D0; CLR.W D1; MOVE.B 1(A2),D1; OR.W D1,D0; MOVE.W D0,(A3)+; ADDQ #2,A2; SUBQ #1,A1; TST.L A1; BNE
    try timed("copy of 16-bit pixels from bytes", [0x4242, 0x1412, 0x3002, 0xE140, 0x4241, 0x122A, 0x0001, 0x8041, 0x36C0, 0x544A, 0x5349, 0x4A89, 0x66E6],
              count: [0x327C, 0x03E8])
    // 32 of MOVE.L (A0)+,(A1)+ and DBF D1.
    try timed("copy of longs", [UInt16](repeating: 0x22D8, count: 32) + [0x51C9, 0xFFBE], count: [0x323C, 0x0064])
    // What the fast path does not take: MULU.W D1,D0; SWAP D0; EXT.L D0; LEA 4(A2),A2; SUBQ.L #1,D1; BNE (MOVEQ #100,D1 as the count).
    try timed("instructions left to execute", [0xC0C1, 0x4840, 0x48C0, 0x45EA, 0x0004, 0x5381, 0x66F4], count: [0x7264])
}
