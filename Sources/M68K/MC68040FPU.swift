// Motorola M68000PM, FMOVEM (5-86 through 5-93); MC68040UM section 9.
extension MC68040 {
    @usableFromInline mutating func floatingPointInstruction<Bus: M68KBus>(
        _ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus
    ) throws {
        let word = try memory.readAlignedWord(at: programCounter)
        var cursor = programCounter &+ 2
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let invalid = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        let store = word & 0x2000 != 0
        if word & 0xC000 == 0x8000 {
            // FMOVE/MOVEM.L FPCR/FPSR/FPIAR. Control transfers do not update FPIAR.
            let selected = (0..<3).filter { word & (0x1000 >> $0) != 0 }
            guard !selected.isEmpty, word & 0x03FF == 0,
                  mode != 0 || selected.count == 1,
                  mode != 1 || selected == [2],
                  mode != 7 || register <= (store ? 1 : 4) else { throw invalid }
            let ea: Operand
            if mode == 7 && register == 4 {
                ea = .memory(cursor)
                cursor &+= UInt32(selected.count * 4)
            } else {
                ea = try operand(mode: mode, register: register, size: selected.count * 4,
                                 cursor: &cursor, opcode: opcode, memory: &memory)
            }
            for (index, control) in selected.enumerated() {
                let target: Operand
                if case .memory(let address) = ea { target = .memory(address &+ UInt32(index * 4)) }
                else { target = ea }
                if store {
                    let value = control == 0 ? floatingPointControl : control == 1 ? floatingPointStatus : floatingPointInstructionAddress
                    try write(value, to: target, size: 4, memory: &memory)
                } else {
                    let value = try read(target, size: 4, memory: &memory)
                    switch control {
                    case 0: floatingPointControl = value & 0xFFFF
                    case 1: floatingPointStatus = value & 0x0FFF_FFF8
                    default: floatingPointInstructionAddress = value
                    }
                }
            }
        } else if word & 0xC000 == 0xC000 {
            // FMOVEM.X preserves all 80 bits, including NaN payloads and unnormal values.
            let predecrement = word & 0x1000 == 0
            let dynamic = word & 0x0800 != 0
            guard word & 0x0700 == 0, !dynamic || word & 0x008F == 0,
                  predecrement == (mode == 4), !predecrement || store,
                  mode >= 2, mode != 7 || register <= (store ? 1 : 3),
                  !store || mode != 3 else { throw invalid }
            let mask = dynamic ? UInt8(truncatingIfNeeded: self[data: Int((word >> 4) & 7)]) : UInt8(truncatingIfNeeded: word)
            // The final memory image is ascending FP number even with predecrement.
            let selected = (0..<8).filter { mask & (1 << (predecrement ? $0 : 7 - $0)) != 0 }
            guard case .memory(let address) = try operand(mode: mode, register: register, size: selected.count * 12,
                                                          cursor: &cursor, opcode: opcode, memory: &memory) else { throw invalid }
            for (index, fp) in selected.enumerated() {
                let address = address &+ UInt32(index * 12)
                if store { try Self.writeExtended(floatingPointRegisters[fp], at: address, memory: &memory) }
                else { floatingPointRegisters[fp] = try Self.readExtended(at: address, memory: &memory) }
            }
        } else {
            throw invalid
        }
        floatingPointNull = false
        programCounter = cursor
    }

    static func readExtended<Bus: M68KBus>(at address: UInt32, memory: inout Bus) throws -> FPRegister {
        let exponent = UInt16(try readOperandLong(at: address, memory: &memory) >> 16)
        let high = try readOperandLong(at: address &+ 4, memory: &memory)
        let low = try readOperandLong(at: address &+ 8, memory: &memory)
        return FPRegister(exponent: exponent, significand: UInt64(high) << 32 | UInt64(low))
    }

    static func writeExtended<Bus: M68KBus>(_ value: FPRegister, at address: UInt32, memory: inout Bus) throws {
        try writeOperandLong(UInt32(value.exponent) << 16, at: address, memory: &memory)
        try writeOperandLong(UInt32(value.significand >> 32), at: address &+ 4, memory: &memory)
        try writeOperandLong(UInt32(truncatingIfNeeded: value.significand), at: address &+ 8, memory: &memory)
    }
}
