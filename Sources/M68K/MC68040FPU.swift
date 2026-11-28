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
        } else if word & 0xE000 == 0x6000 {
            // Extended stores are bit-exact; other destination formats remain explicit stops.
            guard word & 0x1C7F == 0x0800, mode >= 2,
                  mode != 7 || register <= 1 else { throw invalid }
            guard case .memory(let address) = try operand(mode: mode, register: register, size: 12,
                                                          cursor: &cursor, opcode: opcode, memory: &memory) else { throw invalid }
            let value = floatingPointRegisters[Int((word >> 7) & 7)]
            try Self.writeExtended(value, at: address, memory: &memory)
            floatingPointInstructionAddress = instructionAddress
        } else if word & 0xA000 == 0 {
            guard #available(macOS 15.0, *) else { throw FPUError.arithmeticRequiresMacOS15 }
            let encodedOperation = Int(word & 0x7F)
            let operation: Int
            let precision: Int
            switch encodedOperation {
            case 0x40, 0x44: operation = 0; precision = encodedOperation == 0x40 ? 24 : 53
            case 0x58, 0x5C: operation = 0x18; precision = encodedOperation == 0x58 ? 24 : 53
            case 0x5A, 0x5E: operation = 0x1A; precision = encodedOperation == 0x5A ? 24 : 53
            case 0x60, 0x64: operation = 0x20; precision = encodedOperation == 0x60 ? 24 : 53
            case 0x62, 0x66: operation = 0x22; precision = encodedOperation == 0x62 ? 24 : 53
            case 0x63, 0x67: operation = 0x23; precision = encodedOperation == 0x63 ? 24 : 53
            case 0x68, 0x6C: operation = 0x28; precision = encodedOperation == 0x68 ? 24 : 53
            case 0, 0x18, 0x1A, 0x20, 0x22, 0x23, 0x28, 0x38, 0x3A:
                operation = encodedOperation
                switch (floatingPointControl >> 6) & 3 {
                case 0: precision = 64
                case 1: precision = 24
                case 2: precision = 53
                default: throw invalid
                }
            default: throw invalid
            }
            let source: FPRegister
            if word & 0x4000 == 0 {
                guard opcode & 0x3F == 0 else { throw invalid }
                source = floatingPointRegisters[Int((word >> 10) & 7)]
            } else {
                let format = Int((word >> 10) & 7)
                guard [0, 1, 2, 4, 5, 6].contains(format), mode != 1,
                      mode != 7 || register <= 4,
                      mode != 0 || [0, 1, 4, 6].contains(format) else { throw invalid }
                let size = [4, 4, 12, 0, 2, 8, 1][format]
                let ea: Operand
                if mode == 7 && register == 4 && size > 4 {
                    ea = .memory(cursor); cursor &+= UInt32(size)
                } else {
                    ea = try operand(mode: mode, register: register, size: size,
                                     cursor: &cursor, opcode: opcode, memory: &memory)
                }
                if format == 2 || format == 5 {
                    guard case .memory(let address) = ea else { throw invalid }
                    if format == 2 { source = try Self.readExtended(at: address, memory: &memory) }
                    else {
                        let high = try Self.readOperandLong(at: address, memory: &memory)
                        let low = try Self.readOperandLong(at: address &+ 4, memory: &memory)
                        source = .binary(UInt64(high) << 32 | UInt64(low), double: true)
                    }
                } else {
                    let raw = try read(ea, size: size, memory: &memory)
                    switch format {
                    case 0: source = .integer(Int32(bitPattern: raw))
                    case 1: source = .binary(UInt64(raw), double: false)
                    case 4: source = .integer(Int32(Int16(bitPattern: UInt16(raw))))
                    default: source = .integer(Int32(Int8(bitPattern: UInt8(raw))))
                    }
                }
            }
            let destination = Int((word >> 7) & 7)
            var flags: UInt32 = 0
            let result: FPRegister?
            let condition: UInt32
            if operation == 0x38 {
                result = nil
                condition = try FPRegister.compare(floatingPointRegisters[destination], source, flags: &flags)
            } else if operation == 0x3A {
                try source.checkedNormal()
                result = nil
                condition = source.quieted(flags: &flags).conditionCodes
            } else {
                result = try FPRegister.calculate(operation, source: source,
                    destination: floatingPointRegisters[destination], precision: precision,
                    mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
                condition = result!.conditionCodes
            }
            // Enabled traps need architectural pending-operation frames; never silently ignore them.
            if flags & floatingPointControl & 0xFF00 != 0 { throw FPUError.enabledException(flags) }
            floatingPointStatus = (floatingPointStatus & 0x00FF_00F8) | condition | flags
            floatingPointInstructionAddress = instructionAddress
            if let result { floatingPointRegisters[destination] = result }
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
