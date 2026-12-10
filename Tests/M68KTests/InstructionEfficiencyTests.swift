import Testing
@testable import M68K

@Test func modelDecoderTablesMatchPatterns() {
    for model in [MC68040.Model.mc68020, .mc68030] {
        for floatingPoint in [false, true] {
            let decoder: MC68040.Decoder = model == .mc68020
                ? (floatingPoint ? .mc68020FloatingPoint : .mc68020)
                : (floatingPoint ? .mc68030FloatingPoint : .mc68030)
            for opcode in UInt16.min...UInt16.max {
                var expected = MC68040.decodeClass(opcode)
                if model == .mc68020 && opcode & 0xFFC0 == 0x06C0 { expected = 48 }
                if opcode >= 0xF000 {
                    switch expected {
                    case 6, 7, 8: if !floatingPoint { expected = 40 }
                    case 9: expected = floatingPoint ? 41 : 40
                    default: expected = model == .mc68030 && opcode <= 0xF03F ? 42 : 40
                    }
                }
                #expect(decoder.table[Int(opcode)] == expected)
            }
        }
    }
}

@Test func bitFieldFirstOneMatchesBitScan() throws {
    var cpu = MC68040()
    for width in 1...32 {
        let mask = (UInt64(1) << width) - 1
        for first in 0...width {
            let field: UInt64 = first == width ? 0 : (mask >> first)
            for offset in [Int32.min, -32, 0, 31, Int32.max] {
                cpu.statusRegister = 0x271F
                _ = try cpu.finishBitField(operation: 5, field: field, width: width, offset: offset, dn: 3)
                #expect(cpu[data: 3] == UInt32(bitPattern: offset &+ Int32(first)))
                let flags: UInt16 = 0x2710 | (field == 0 ? 4 : 0) | (first == 0 ? 8 : 0)
                #expect(cpu.statusRegister == flags)
            }
        }
    }
}
