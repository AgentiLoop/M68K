// Manual: M68000PRM section 8 (instruction format summary) and Appendix A (processor instruction
//   summary).

@usableFromInline enum MC68040Decoding {
    /// The instruction group of an opcode: the index of the first pattern below that matches,
    /// which is the `case` that executes it in `executeInstruction`.
    @usableFromInline static func decodeClass(_ opcode: UInt16) -> UInt8 {
        switch opcode {
        case 0x1000...0x3FFF: return 0
        case _ where opcode & 0xF0F8 == 0x50C8: return 1
        case _ where opcode & 0xF0F8 == 0x50F8 && (2...4).contains(opcode & 7): return 43
        case _ where opcode & 0xF000 == 0x5000: return 2
        case _ where opcode & 0xF100 == 0x7000: return 3
        case 0x6000...0x6FFF: return 4
        case 0x4E75: return 5
        case 0xF200...0xF23F: return 6
        case 0xF240...0xF27F where opcode & 0x3F <= 0x3C: return 7
        case 0xF280...0xF2FF where opcode & 0x20 == 0: return 8
        case 0xF300...0xF37F: return 9
        case 0x4E71: return 10
        case 0xF548...0xF54F, 0xF568...0xF56F: return 11
        case 0xF500...0xF51F: return 12
        case _ where opcode & 0xF138 == 0x0108: return 13
        case 0xF600...0xF627: return 14
        case 0x4AFC, 0x4848...0x484F: return 15
        case 0xA000...0xAFFF: return 16
        case 0x4E72: return 17
        case 0x4E74: return 18
        case 0x4E76: return 19
        case 0x4E77: return 20
        case _ where (opcode & 0xFFC0 == 0x40C0 || opcode & 0xFFC0 == 0x42C0
            || opcode & 0xFFC0 == 0x44C0 || opcode & 0xFFC0 == 0x4AC0 || opcode & 0xFFC0 == 0x4800)
            && opcode & 0x0038 != 0x0008: return 21
        case _ where (opcode & 0xF1C0 == 0x4180 || opcode & 0xF1C0 == 0x4100) && opcode & 0x0038 != 0x0008: return 22
        case _ where opcode & 0xF1F8 == 0xC140 || opcode & 0xF1F8 == 0xC148 || opcode & 0xF1F8 == 0xC188: return 23
        case _ where (opcode & 0xF130 == 0xD100 || opcode & 0xF130 == 0x9100 || opcode & 0xF138 == 0xB108)
            && opcode & 0x00C0 != 0x00C0: return 24
        case _ where opcode & 0xF1F0 == 0xC100 || opcode & 0xF1F0 == 0x8100: return 25
        case _ where opcode & 0xF1F0 == 0x8140 || opcode & 0xF1F0 == 0x8180: return 44
        case _ where opcode & 0xF9C0 == 0x00C0 && opcode & 0x0600 != 0x0600: return 45
        case _ where opcode & 0xF9C0 == 0x08C0 && opcode & 0x0600 != 0: return 46
        case _ where opcode & 0xFF00 == 0x0E00 && opcode & 0x00C0 != 0x00C0: return 47
        case _ where opcode & 0xFFC0 == 0x4EC0 || opcode & 0xFFC0 == 0x4E80 || (opcode & 0xF1C0 == 0x41C0 && opcode & 0x0038 != 0): return 26
        case _ where opcode & 0xFFC0 == 0x46C0: return 27
        case 0x4E40...0x4E4F: return 28
        case 0x4E60...0x4E6F, 0x4E70, 0x4E73: return 29
        case 0x4E7A, 0x4E7B: return 30
        case _ where opcode & 0xFF00 == 0xF400 && opcode & 0x0018 != 0: return 31
        case _ where opcode & 0xB0C0 == 0x80C0 || opcode & 0xFF80 == 0x4C00: return 32
        case _ where opcode & 0xF000 == 0x8000 || opcode & 0xF000 == 0x9000
            || opcode & 0xF000 == 0xB000 || opcode & 0xF000 == 0xC000 || opcode & 0xF000 == 0xD000: return 33
        case _ where (opcode & 0xFF00 == 0x0800 || opcode & 0xF100 == 0x0100) && opcode & 0x0038 != 0x0008: return 34
        case _ where (opcode & 0xFF00 == 0x0000 || opcode & 0xFF00 == 0x0200
            || opcode & 0xFF00 == 0x0400 || opcode & 0xFF00 == 0x0600
            || opcode & 0xFF00 == 0x0A00 || opcode & 0xFF00 == 0x0C00)
            && opcode & 0x00C0 != 0x00C0: return 35
        case _ where opcode & 0xF000 == 0x4000: return 36
        case _ where opcode & 0xF8C0 == 0xE8C0: return 37
        case _ where opcode & 0xF000 == 0xE000: return 38
        default: return 39
        }
    }

    /// `decodeClass` for all 65,536 opcodes, built once and shared by every CPU value.
    @usableFromInline struct Decoder: Equatable, @unchecked Sendable {
        @usableFromInline let table: UnsafePointer<UInt8>
        @usableFromInline static let shared = Decoder()
        init() {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            for opcode in 0...UInt16.max { storage[Int(opcode)] = MC68040.decodeClass(opcode) }
            table = UnsafePointer(storage)
        }

        @usableFromInline static let mc68020 = Decoder(model: .mc68020, floatingPoint: false)
        @usableFromInline static let mc68020FloatingPoint = Decoder(model: .mc68020, floatingPoint: true)
        @usableFromInline static let mc68030 = Decoder(model: .mc68030, floatingPoint: false)
        @usableFromInline static let mc68030FloatingPoint = Decoder(model: .mc68030, floatingPoint: true)
        /// The MC68020/MC68030 table: the 68040's with the F-line regrouped. The FPU
        /// instructions stay if a coprocessor is fitted, with FSAVE/FRESTORE in its frame
        /// formats (41); $F000–$F03F is the MC68030's memory management (42); everything
        /// else, the 68040's MOVE16, CINV/CPUSH, PFLUSH and PTEST included, is line F (40).
        init(model: MC68040.Model, floatingPoint: Bool) {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            storage.initialize(from: Self.shared.table, count: 65_536)
            if model == .mc68020 {
                for opcode in 0x06C0...0x06FF { storage[opcode] = 48 }
            }
            for opcode in 0xF000...0xFFFF {
                let group = storage[opcode]
                switch group {
                case 6, 7, 8: if !floatingPoint { storage[opcode] = 40 }
                case 9: storage[opcode] = floatingPoint ? 41 : 40
                default: storage[opcode] = model == .mc68030 && opcode <= 0xF03F ? 42 : 40
                }
            }
            table = UnsafePointer(storage)
        }

        @usableFromInline static let mc68060 = Decoder(mc68060Table: ())
        /// The MC68060 table: the 68040's, every 68040 instruction kept (PTEST included, which a
        /// real MC68060 lacks), with PLPAR/PLPAW added (49, MC68060UM D-24: $F5C8+An and
        /// $F588+An) and LPSTOP (50, $F800 $01C0 #data, MC68060UM D-20). The instructions whose
        /// execution depends on MC68060 state, the floating-point ones (PCR.DFP, the MC68LC060)
        /// and those the MC68060 leaves to its software package (MOVEP, CHK2/CMP2, CAS/CAS2,
        /// MULx.L/DIVx.L), go to 51, `MC68040.mc68060Gate`, which decides before they run as
        /// on the 68040.
        init(mc68060Table: Void) {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            storage.initialize(from: Self.shared.table, count: 65_536)
            for opcode in 0...0xFFFF {
                switch storage[opcode] {
                case 6, 7, 8, 9, 13, 45, 46: storage[opcode] = 51
                default: break
                }
            }
            for opcode in 0x4C00...0x4C7F where storage[opcode] == 32 { storage[opcode] = 51 }
            for register in 0..<8 {
                storage[0xF588 + register] = 49
                storage[0xF5C8 + register] = 49
            }
            storage[0xF800] = 50
            table = UnsafePointer(storage)
        }
        @inlinable static func == (lhs: Decoder, rhs: Decoder) -> Bool { true }
    }

}
