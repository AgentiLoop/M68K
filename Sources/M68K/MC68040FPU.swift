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
            let controlMask = (word >> 10) & 7 // bits 12..14 select FPSR, FPCR, FPIAR
            guard controlMask != 0, word & 0x03FF == 0,
                  mode != 0 || controlMask.nonzeroBitCount == 1,
                  mode != 1 || controlMask == 1,
                  mode != 7 || register <= (store ? 1 : 4) else { throw invalid }
            let controlCount = Int(controlMask.nonzeroBitCount)
            let ea: Operand
            if mode == 7 && register == 4 {
                ea = .memory(cursor)
                cursor &+= UInt32(controlCount * 4)
            } else {
                ea = try operand(mode: mode, register: register, size: controlCount * 4,
                                 cursor: &cursor, opcode: opcode, memory: &memory)
            }
            var index = 0
            for control in 0..<3 where controlMask & (4 >> control) != 0 {
                let target: Operand
                if case .memory(let address) = ea { target = .memory(address &+ UInt32(index * 4)) }
                else { target = ea }
                index += 1
                if store {
                    let value = control == 0 ? floatingPointControl : control == 1 ? floatingPointStatus : floatingPointInstructionAddress
                    try write(value, to: target, size: 4, memory: &memory)
                } else {
                    let value = try read(target, size: 4, memory: &memory)
                    switch control {
                    case 0: floatingPointControl = value & 0xFFFF
                    // FPSR: bits 31-28 are not defined and accrued exception bits 2-0 are not
                    // used (MC68881/MC68882 User's Manual 2.3).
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
            // The final memory image is ascending FP number even with predecrement.
            let mask = dynamic ? UInt8(truncatingIfNeeded: self[data: Int((word >> 4) & 7)]) : UInt8(truncatingIfNeeded: word)
            guard case .memory(let address) = try operand(mode: mode, register: register, size: mask.nonzeroBitCount * 12,
                                                          cursor: &cursor, opcode: opcode, memory: &memory) else { throw invalid }
            var offset: UInt32 = 0
            for fp in 0..<8 where mask & (1 << (predecrement ? fp : 7 - fp)) != 0 {
                if store { try Self.writeExtended(fpRegisters[fp], at: address &+ offset, memory: &memory) }
                else { fpRegisters[fp] = try Self.readExtended(at: address &+ offset, memory: &memory) }
                offset &+= 12
            }
        } else if word & 0xE000 == 0x6000 {
            // FMOVE FPn,<ea>. Extended stores are bit-exact. Packed decimal takes its k-factor
            // from the extension word (format 3) or from a data register (format 7).
            let format = Int((word >> 10) & 7)
            let packed = format == 3 || format == 7
            guard format != 7 || word & 0x0F == 0, packed || word & 0x7F == 0, mode != 1,
                  mode != 0 || [0, 1, 4, 6].contains(format),
                  mode != 7 || register <= 1 else { throw invalid }
            let size = [4, 4, 12, 12, 2, 8, 1, 12][format]
            let ea = try operand(mode: mode, register: register, size: size,
                                 cursor: &cursor, opcode: opcode, memory: &memory)
            let value = fpRegisters[Int((word >> 7) & 7)]
            if format == 2 {
                guard case .memory(let address) = ea else { throw invalid }
                try Self.writeExtended(value, at: address, memory: &memory)
            } else {
                guard #available(macOS 15.0, *) else { throw FPUError.arithmeticRequiresMacOS15 }
                let rounding = Int((floatingPointControl >> 4) & 3)
                var flags: UInt32 = 0
                if packed {
                    guard case .memory(let address) = ea else { throw invalid }
                    let raw = Int(format == 3 ? UInt32(word) : self[data: Int((word >> 4) & 7)]) & 0x7F
                    let words = value.packedDecimal(kFactor: raw >= 64 ? raw - 128 : raw, mode: rounding, flags: &flags)
                    if flags & floatingPointControl & 0xFF00 != 0 { throw FPUError.enabledException(flags) }
                    for (index, long) in words.enumerated() {
                        try Self.writeOperandLong(long, at: address &+ UInt32(index * 4), memory: &memory)
                    }
                } else {
                    let bits = format == 1 || format == 5
                        ? value.binaryBits(double: format == 5, mode: rounding, flags: &flags)
                        : UInt64(value.integerBits(size * 8, mode: rounding, flags: &flags))
                    if flags & floatingPointControl & 0xFF00 != 0 { throw FPUError.enabledException(flags) }
                    if format == 5 {
                        guard case .memory(let address) = ea else { throw invalid }
                        try Self.writeOperandLong(UInt32(bits >> 32), at: address, memory: &memory)
                        try Self.writeOperandLong(UInt32(truncatingIfNeeded: bits), at: address &+ 4, memory: &memory)
                    } else {
                        try write(UInt32(truncatingIfNeeded: bits), to: ea, size: size, memory: &memory)
                    }
                }
                floatingPointStatus = (floatingPointStatus & 0x0FFF_00F8) | flags
            }
            floatingPointInstructionAddress = instructionAddress
        } else if word & 0xFC00 == 0x5C00 {
            // FMOVECR #offset,FPn: a constant from the on-chip ROM table.
            guard #available(macOS 15.0, *) else { throw FPUError.arithmeticRequiresMacOS15 }
            guard opcode & 0x3F == 0, (floatingPointControl >> 6) & 3 != 3 else { throw invalid }
            var flags: UInt32 = 0
            let result = FPRegister.romConstant(Int(word & 0x7F), precision: [64, 24, 53][Int((floatingPointControl >> 6) & 3)],
                                                mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
            if flags & floatingPointControl & 0xFF00 != 0 { throw FPUError.enabledException(flags) }
            floatingPointStatus = (floatingPointStatus & 0x00FF_00F8) | result.conditionCodes | flags
            floatingPointInstructionAddress = instructionAddress
            fpRegisters[Int((word >> 7) & 7)] = result
        } else if word & 0xA000 == 0 {
            guard #available(macOS 15.0, *) else { throw FPUError.arithmeticRequiresMacOS15 }
            let encodedOperation = Int(word & 0x7F)
            // The single- and double-rounding forms (FSADD, FDMOVE, …) are the 68040's own.
            guard encodedOperation < 0x40 || floatingPointUnit == .onChip else { throw invalid }
            let operation: Int
            let precision: Int
            switch encodedOperation {
            case 0x40, 0x44: operation = 0; precision = encodedOperation == 0x40 ? 24 : 53
            case 0x41, 0x45: operation = 0x04; precision = encodedOperation == 0x41 ? 24 : 53
            case 0x58, 0x5C: operation = 0x18; precision = encodedOperation == 0x58 ? 24 : 53
            case 0x5A, 0x5E: operation = 0x1A; precision = encodedOperation == 0x5A ? 24 : 53
            case 0x60, 0x64: operation = 0x20; precision = encodedOperation == 0x60 ? 24 : 53
            case 0x62, 0x66: operation = 0x22; precision = encodedOperation == 0x62 ? 24 : 53
            case 0x63, 0x67: operation = 0x23; precision = encodedOperation == 0x63 ? 24 : 53
            case 0x68, 0x6C: operation = 0x28; precision = encodedOperation == 0x68 ? 24 : 53
            case 0...0x04, 0x06, 0x08...0x0A, 0x0C...0x12, 0x14...0x16, 0x18...0x1A, 0x1C...0x28, 0x30...0x38, 0x3A:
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
            var sourceFlags: UInt32 = 0
            if word & 0x4000 == 0 {
                guard opcode & 0x3F == 0 else { throw invalid }
                source = fpRegisters[Int((word >> 10) & 7)]
            } else {
                let format = Int((word >> 10) & 7)
                guard format != 7, mode != 1,
                      mode != 7 || register <= 4,
                      mode != 0 || [0, 1, 4, 6].contains(format) else { throw invalid }
                let size = [4, 4, 12, 12, 2, 8, 1][format]
                let ea: Operand
                if mode == 7 && register == 4 && size > 4 {
                    ea = .memory(cursor); cursor &+= UInt32(size)
                } else {
                    ea = try operand(mode: mode, register: register, size: size,
                                     cursor: &cursor, opcode: opcode, memory: &memory)
                }
                if format == 2 || format == 3 || format == 5 {
                    guard case .memory(let address) = ea else { throw invalid }
                    if format == 2 { source = try Self.readExtended(at: address, memory: &memory) }
                    else if format == 3 {
                        // Packed decimal: converted here, so its INEX1 joins the operation's flags.
                        let words = try (0..<3).map { try Self.readOperandLong(at: address &+ UInt32($0 * 4), memory: &memory) }
                        source = FPRegister.packedDecimal(words, precision: 64, mode: Int((floatingPointControl >> 4) & 3),
                                                          flags: &sourceFlags)
                    } else {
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
            var flags = sourceFlags
            let result: FPRegister?
            var cosine: (register: Int, value: FPRegister)?
            let condition: UInt32
            if operation == 0x38 {
                result = nil
                condition = FPRegister.compare(fpRegisters[destination], source, flags: &flags)
            } else if operation == 0x3A {
                result = nil
                condition = source.quieted(flags: &flags).conditionCodes
            } else if operation == 0x01 || operation == 0x03 {
                // FINT rounds in the FPCR mode, FINTRZ toward zero.
                result = FPRegister.integral(source, mode: operation == 0x03 ? 1 : Int((floatingPointControl >> 4) & 3),
                                             flags: &flags)
                condition = result!.conditionCodes
            } else if [0x04, 0x1E, 0x1F].contains(operation) {
                result = FPRegister.function(operation, source, precision: precision,
                                             mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
                condition = result!.conditionCodes
            } else if operation & 0x78 == 0x30 {
                // FSINCOS FPm,FPc:FPs. With FPc and FPs the same register the sine is kept.
                let both = FPRegister.sineAndCosine(source, precision: precision,
                                                    mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
                result = both.sine
                cosine = (operation & 7, both.cosine)
                condition = both.sine.conditionCodes
            } else if (0x02..<0x18).contains(operation) || [0x19, 0x1C, 0x1D].contains(operation) {
                result = FPRegister.elementary(operation, source, precision: precision,
                                               mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
                condition = result!.conditionCodes
            } else if [0x21, 0x25, 0x26].contains(operation) {
                var quotient: UInt32?
                result = FPRegister.remainderOrScale(operation, source: source, destination: fpRegisters[destination],
                                                     precision: precision, mode: Int((floatingPointControl >> 4) & 3),
                                                     flags: &flags, quotient: &quotient)
                condition = result!.conditionCodes
                // FMOD/FREM also report the quotient's sign and low seven bits in the FPSR.
                if let quotient, flags & floatingPointControl & 0xFF00 == 0 {
                    floatingPointStatus = (floatingPointStatus & 0xFF00_FFFF) | quotient << 16
                }
            } else {
                result = try FPRegister.calculate(operation, source: source,
                    destination: fpRegisters[destination], precision: precision,
                    mode: Int((floatingPointControl >> 4) & 3), flags: &flags)
                condition = result!.conditionCodes
            }
            // Enabled traps need architectural pending-operation frames; never silently ignore them.
            if flags & floatingPointControl & 0xFF00 != 0 { throw FPUError.enabledException(flags) }
            floatingPointStatus = (floatingPointStatus & 0x00FF_00F8) | condition | flags
            floatingPointInstructionAddress = instructionAddress
            if let cosine { fpRegisters[cosine.register] = cosine.value }
            if let result { fpRegisters[destination] = result }
        } else {
            throw invalid
        }
        floatingPointNull = false
        programCounter = cursor
    }

    /// FPU conditional predicate 0–31 on the FPSR condition codes: the equations of M68000PRM
    /// Table 3-23 (Floating-Point Conditional Tests). Predicates 16–31 signal BSUN when the
    /// codes are unordered (the table's "BSUN Bit Set" column).
    @usableFromInline mutating func floatingPointConditionHolds(_ predicate: Int) throws -> Bool {
        // MC68040UM 9.8: only the on-chip FPU preserves null state for conditionals.
        if floatingPointUnit == .mc68881 || floatingPointUnit == .mc68882 { floatingPointNull = false }
        let n = floatingPointStatus & 0x0800_0000 != 0, z = floatingPointStatus & 0x0400_0000 != 0
        let nan = floatingPointStatus & 0x0100_0000 != 0
        if predicate & 0x10 != 0 && nan {
            // As for arithmetic: an enabled trap needs a pending-operation frame, so stop.
            if floatingPointControl & 0x8000 != 0 { throw FPUError.enabledException(0x8080) }
            floatingPointStatus |= 0x8080 // BSUN and accrued IOP
        }
        switch predicate & 0x0F {
        case 0x0: return false
        case 0x1: return z
        case 0x2: return !(nan || z || n)
        case 0x3: return z || !(nan || n)
        case 0x4: return n && !(nan || z)
        case 0x5: return z || (n && !nan)
        case 0x6: return !(nan || z)
        case 0x7: return !nan
        case 0x8: return nan
        case 0x9: return nan || z
        case 0xA: return nan || !(n || z)
        case 0xB: return nan || z || !n
        case 0xC: return nan || (n && !z)
        case 0xD: return nan || z || n
        case 0xE: return !z
        default: return true
        }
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
