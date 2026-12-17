// Manual: M68000PRM section 4 (integer instructions) and section 6 (supervisor instructions);
//   MC68000UM section 8 (timing).

@usableFromInline enum MC68000Instructions {
    /// ORI/ANDI/SUBI/ADDI/EORI (including to CCR/SR) and BTST/BCHG/BCLR/BSET.
    @inlinable static func immediateOrBit<Bus: M68KBus>(_ cpu: inout MC68000, _ opcode: UInt16, memory: inout Bus) throws {
        let instructionAddress = cpu.programCounter
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        var cursor = instructionAddress &+ 2
        let dynamic = opcode & 0x0100 != 0
        if dynamic && mode == 1 { // MOVEP Dx,(d16,Ay) / (d16,Ay),Dx: alternate bytes, high first
            let data = Int((opcode >> 9) & 7)
            let base = cpu[address: register] &+ MC68000.signExtendWord(try cpu.extensionWord(cursor: &cursor, memory: &memory))
            let count = opcode & 0x0040 != 0 ? 4 : 2
            if opcode & 0x0080 != 0 {
                let value = cpu[data: data]
                for index in 0..<count {
                    let byte = UInt8(truncatingIfNeeded: value >> UInt32((count - 1 - index) * 8))
                    try memory.writeByte(byte, at: base &+ UInt32(index * 2))
                }
            } else {
                var value: UInt32 = 0
                for index in 0..<count {
                    value = value << 8 | UInt32(try memory.readByte(at: base &+ UInt32(index * 2)))
                }
                cpu[data: data] = count == 4 ? value : (cpu[data: data] & 0xFFFF_0000) | value
            }
            cpu.programCounter = cursor
            cpu.clocks += count == 4 ? 24 : 16
            return
        }
        if dynamic || opcode & 0x0F00 == 0x0800 {
            let operation = Int((opcode >> 6) & 3) // BTST, BCHG, BCLR, BSET
            let legal = operation == 0
                ? mode != 1 && (mode != 7 || register <= (dynamic ? 4 : 3))
                : MC68000.isDataAlterable(mode, register)
            guard legal else { throw unsupported }
            let number = dynamic
                ? cpu[data: Int((opcode >> 9) & 7)]
                : UInt32(try cpu.extensionWord(cursor: &cursor, memory: &memory) & 0xFF)
            let size = mode == 0 ? 4 : 1 // Dn: bit mod 32; memory: byte, bit mod 8
            let target = try cpu.moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
            let value = try cpu.read(target, size: size, memory: &memory)
            let bit = UInt32(1) << (number % UInt32(size * 8))
            if value & bit == 0 { cpu.status |= 0x04 } else { cpu.status &= ~0x04 }
            if operation != 0 {
                let result = operation == 1 ? value ^ bit : operation == 2 ? value & ~bit : value | bit
                try cpu.write(result, to: target, size: size, memory: &memory)
            }
            cpu.programCounter = cursor
            // BTST 6 on Dn, 4 + operand in memory (10 for an immediate operand in both test
            // sets; table 8-8 gives 8). BCHG and BSET 8, BCLR 10 on Dn (2 less for a bit
            // below 16), 8 + operand in memory. A bit number in an extension word adds 4.
            let base: Int
            if mode == 0 {
                base = operation == 0 ? 6 : (operation == 2 ? 10 : 8) - (number % 32 < 16 ? 2 : 0)
            } else if mode == 7 && register == 4 {
                base = 10
            } else {
                base = (operation == 0 ? 4 : 8) + MC68000.operandClocks(mode, register, size: 1)
            }
            cpu.clocks += dynamic ? base : base + 4
            return
        }

        let kind = Int((opcode >> 9) & 7) // 0 OR, 1 AND, 2 SUB, 3 ADD, 5 EOR
        let sizeBits = Int((opcode >> 6) & 3)
        guard sizeBits != 3, [0, 1, 2, 3, 5].contains(kind) else { throw unsupported }
        if mode == 7 && register == 4 { // to CCR (byte) or SR (word, privileged)
            guard [0, 1, 5].contains(kind), sizeBits <= 1 else { throw unsupported }
            if sizeBits == 1 && cpu.status & 0x2000 == 0 {
                throw MC68000.Trap(vector: 8, returnAddress: instructionAddress)
            }
            let fieldMask: UInt16 = sizeBits == 0 ? 0x00FF : 0xFFFF
            let operand = try cpu.extensionWord(cursor: &cursor, memory: &memory) & fieldMask
            switch kind {
            case 0: cpu.statusRegister = cpu.status | operand
            case 1: cpu.statusRegister = cpu.status & (operand | ~fieldMask)
            default: cpu.statusRegister = cpu.status ^ operand
            }
            cpu.programCounter = cursor
            cpu.clocks += 20
            return
        }
        guard MC68000.isDataAlterable(mode, register) else { throw unsupported }
        let size = [1, 2, 4][sizeBits]
        let high = try cpu.extensionWord(cursor: &cursor, memory: &memory)
        var source = size == 1 ? UInt32(high & 0xFF) : UInt32(high)
        if size == 4 { source = source << 16 | UInt32(try cpu.extensionWord(cursor: &cursor, memory: &memory)) }
        let target = try cpu.moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
        let destination = try cpu.read(target, size: size, memory: &memory)
        let result: UInt32
        switch kind {
        case 0: result = destination | source; cpu.setLogicFlags(result, size: size)
        case 1: result = destination & source; cpu.setLogicFlags(result, size: size)
        case 5: result = destination ^ source; cpu.setLogicFlags(result, size: size)
        default: result = cpu.addSub(destination, source, size: size, subtract: kind == 2)
        }
        try cpu.write(result, to: target, size: size, memory: &memory)
        cpu.programCounter = cursor
        if mode == 0 { // 16 for every long operation (table 8-5 prints 14 for ANDI.L)
            cpu.clocks += size == 4 ? 16 : 8
        } else {
            cpu.clocks += (size == 4 ? 20 : 12) + MC68000.operandClocks(mode, register, size: size)
        }
    }

    /// Group $4 instructions other than LEA/JMP/JSR/NOP/RTS (handled in `execute`).
    @inlinable static func miscellaneous<Bus: M68KBus>(_ cpu: inout MC68000, _ opcode: UInt16, memory: inout Bus) throws {
        let instructionAddress = cpu.programCounter
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        let privilege = MC68000.Trap(vector: 8, returnAddress: instructionAddress)
        let supervisor = cpu.status & 0x2000 != 0
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        var cursor = instructionAddress &+ 2
        switch opcode {
        case 0x4AFC, 0x4E7A, 0x4E7B:
            // ILLEGAL, and MOVEC (68010+), which Kickstart executes to detect the CPU type.
            throw MC68000.Trap(vector: 4, returnAddress: instructionAddress)
        case 0x4E70: // RESET: privileged; resets the devices on the bus, not the CPU.
            guard supervisor else { throw privilege }
            cpu.prefetchedOpcode = try memory.readAlignedWord(at: cursor)
            memory.resetDevices()
            cpu.clocks += 132
        case 0x4E72: // STOP #imm: load SR and wait for an interrupt.
            guard supervisor else { throw privilege }
            cpu.statusRegister = try cpu.extensionWord(cursor: &cursor, memory: &memory)
            cpu.stopped = true
            cpu.clocks += 4
        case 0x4E73: // RTE
            guard supervisor else { throw privilege }
            let stackPointer = cpu.supervisorStackPointer
            let savedStatus = try memory.readAlignedWord(at: stackPointer)
            let target = try memory.readAlignedLong(at: stackPointer &+ 2)
            cpu.supervisorStackPointer = stackPointer &+ 6
            cpu.statusRegister = savedStatus
            cpu.programCounter = target
            cpu.clocks += 20
            return
        case 0x4E76: // TRAPV
            if cpu.status & 0x02 != 0 { throw MC68000.Trap(vector: 7, returnAddress: cursor) }
            cpu.clocks += 4
        case 0x4E77: // RTR
            let stackPointer = cpu[address: 7]
            let condition = try memory.readAlignedWord(at: stackPointer)
            let target = try memory.readAlignedLong(at: stackPointer &+ 2)
            cpu[address: 7] = stackPointer &+ 6
            cpu.status = (cpu.status & 0xFF00) | (condition & 0x1F)
            cpu.programCounter = target
            cpu.clocks += 20
            return
        case 0x4840...0x4847: // SWAP
            let value = cpu[data: register]
            let swapped = value << 16 | value >> 16
            cpu[data: register] = swapped
            cpu.setLogicFlags(swapped, size: 4)
            cpu.clocks += 4
        case 0x4880...0x4887: // EXT.W
            let value = UInt32(UInt16(bitPattern: Int16(Int8(bitPattern: UInt8(truncatingIfNeeded: cpu[data: register])))))
            cpu[data: register] = (cpu[data: register] & 0xFFFF_0000) | value
            cpu.setLogicFlags(value, size: 2)
            cpu.clocks += 4
        case 0x48C0...0x48C7: // EXT.L
            let value = MC68000.signExtendWord(UInt16(truncatingIfNeeded: cpu[data: register]))
            cpu[data: register] = value
            cpu.setLogicFlags(value, size: 4)
            cpu.clocks += 4
        case 0x4E40...0x4E4F: // TRAP #n
            throw MC68000.Trap(vector: 32 + register + (opcode & 8 != 0 ? 8 : 0), returnAddress: cursor)
        case 0x4E50...0x4E57: // LINK An,#d16
            let displacement = MC68000.signExtendWord(try cpu.extensionWord(cursor: &cursor, memory: &memory))
            let stackPointer = cpu[address: 7] &- 4
            try memory.writeAlignedLong(register == 7 ? stackPointer : cpu[address: register], at: stackPointer)
            cpu[address: 7] = stackPointer
            cpu[address: register] = stackPointer
            cpu[address: 7] = stackPointer &+ displacement
            cpu.clocks += 16
        case 0x4E58...0x4E5F: // UNLK An
            let base = cpu[address: register]
            let value = try memory.readAlignedLong(at: base)
            cpu[address: 7] = base &+ 4
            cpu[address: register] = value
            cpu.clocks += 12
        case 0x4E60...0x4E6F: // MOVE An,USP / MOVE USP,An
            guard supervisor else { throw privilege }
            if opcode & 8 == 0 { cpu.userStackPointer = cpu[address: register] }
            else { cpu[address: register] = cpu.userStackPointer }
            cpu.clocks += 4
        case _ where opcode & 0xFFC0 == 0x4840: // PEA
            guard MC68000.isControl(mode, register) else { throw unsupported }
            guard case .memory(let address) = try cpu.moveOperand(
                mode: mode, register: register, size: 4, cursor: &cursor, memory: &memory
            ) else { throw unsupported }
            let stackPointer = cpu[address: 7] &- 4
            try memory.writeAlignedLong(address, at: stackPointer)
            cpu[address: 7] = stackPointer
            cpu.clocks += MC68000.controlClocks(mode, register) + 8
        case _ where opcode & 0xFFC0 == 0x4800: // NBCD <ea>
            guard MC68000.isDataAlterable(mode, register) else { throw unsupported }
            let target = try cpu.moveOperand(mode: mode, register: register, size: 1, cursor: &cursor, memory: &memory)
            let value = try cpu.read(target, size: 1, memory: &memory)
            try cpu.write(cpu.decimal(0, value, subtract: true), to: target, size: 1, memory: &memory)
            cpu.clocks += mode == 0 ? 6 : 8 + MC68000.operandClocks(mode, register, size: 1)
        case _ where opcode & 0xF1C0 == 0x4180: // CHK.W <ea>,Dn: trap 6 if Dn < 0 or Dn > bound
            guard MC68000.isDataAddressing(mode, register) else { throw unsupported }
            let source = try cpu.moveOperand(mode: mode, register: register, size: 2, cursor: &cursor, memory: &memory)
            let bound = Int16(bitPattern: UInt16(try cpu.read(source, size: 2, memory: &memory)))
            let value = Int16(bitPattern: UInt16(truncatingIfNeeded: cpu[data: Int((opcode >> 9) & 7)]))
            // Z, V and C are documented as undefined, and N as undefined without a trap. As
            // the 68000's microcode leaves them: Z, V and C clear, N set for a negative register.
            cpu.status = (cpu.status & ~0x0F) | (value < 0 ? 0x08 : 0)
            cpu.clocks += MC68000.operandClocks(mode, register, size: 2)
            if value < 0 || value > bound {
                // The upper bound is tested first, as bound - register in 16 bits, and that
                // trap is 2 clocks shorter; an overflow of the subtraction counts as above.
                let difference = Int(bound) - Int(value)
                if difference < 0 || difference > 0x7FFF { cpu.clocks -= 2 }
                throw MC68000.Trap(vector: 6, returnAddress: cursor, condition: cpu.status & 0xFF, registers: cpu)
            }
            cpu.clocks += 10
        case _ where opcode & 0xFB80 == 0x4880: // MOVEM
            try cpu.moveMultiple(opcode, cursor: &cursor, memory: &memory)
        case _ where opcode & 0xFFC0 == 0x40C0: // MOVE SR,<ea> (unprivileged on the 68000)
            guard MC68000.isDataAlterable(mode, register) else { throw unsupported }
            let target = try cpu.moveOperand(mode: mode, register: register, size: 2, cursor: &cursor, memory: &memory)
            if mode != 0 { _ = try cpu.read(target, size: 2, memory: &memory) } // read before written, as CLR
            try cpu.write(UInt32(cpu.status), to: target, size: 2, memory: &memory)
            cpu.clocks += mode == 0 ? 6 : 8 + MC68000.operandClocks(mode, register, size: 2)
        case _ where opcode & 0xFDC0 == 0x44C0: // MOVE <ea>,CCR / MOVE <ea>,SR
            guard MC68000.isDataAddressing(mode, register) else { throw unsupported }
            let toStatus = opcode & 0x0200 != 0
            if toStatus && !supervisor { throw privilege }
            let source = try cpu.moveOperand(mode: mode, register: register, size: 2, cursor: &cursor, memory: &memory)
            let value = UInt16(try cpu.read(source, size: 2, memory: &memory))
            if toStatus { cpu.statusRegister = value } else { cpu.status = (cpu.status & 0xFF00) | (value & 0x1F) }
            cpu.clocks += 12 + MC68000.operandClocks(mode, register, size: 2)
        case _ where opcode & 0xFFC0 == 0x4AC0: // TAS (Amiga chip-bus RMW quirks not modelled)
            guard MC68000.isDataAlterable(mode, register) else { throw unsupported }
            let target = try cpu.moveOperand(mode: mode, register: register, size: 1, cursor: &cursor, memory: &memory)
            let value = try cpu.read(target, size: 1, memory: &memory)
            cpu.setLogicFlags(value, size: 1)
            try cpu.write(value | 0x80, to: target, size: 1, memory: &memory)
            // Both test sets have 10 + operand for memory; table 8-6 prints 14 + operand.
            cpu.clocks += mode == 0 ? 4 : 10 + MC68000.operandClocks(mode, register, size: 1)
        case _ where (opcode & 0xF900 == 0x4000 || opcode & 0xFF00 == 0x4A00) && opcode & 0x00C0 != 0x00C0:
            // NEGX, CLR, NEG, NOT, TST
            guard MC68000.isDataAlterable(mode, register) else { throw unsupported }
            let size = [1, 2, 4][Int((opcode >> 6) & 3)]
            let target = try cpu.moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
            switch (opcode >> 9) & 7 {
            case 1: // CLR: the 68000 reads a memory operand before clearing it (M68000PRM, CLR)
                if mode != 0 { _ = try cpu.read(target, size: size, memory: &memory) }
                try cpu.write(0, to: target, size: size, memory: &memory)
                cpu.status = (cpu.status & 0xFFF0) | 0x04
            case 5: // TST
                cpu.setLogicFlags(try cpu.read(target, size: size, memory: &memory), size: size)
            case 3: // NOT
                let result = ~(try cpu.read(target, size: size, memory: &memory)) & MC68000.sizeMask(size)
                try cpu.write(result, to: target, size: size, memory: &memory)
                cpu.setLogicFlags(result, size: size)
            default: // 0 NEGX, 2 NEG
                let value = try cpu.read(target, size: size, memory: &memory)
                let result = cpu.addSub(0, value, size: size, subtract: true, extend: (opcode >> 9) & 7 == 0)
                try cpu.write(result, to: target, size: size, memory: &memory)
            }
            if (opcode >> 9) & 7 == 5 { // TST only reads
                cpu.clocks += 4 + MC68000.operandClocks(mode, register, size: size)
            } else if mode == 0 {
                cpu.clocks += size == 4 ? 6 : 4
            } else {
                cpu.clocks += (size == 4 ? 12 : 8) + MC68000.operandClocks(mode, register, size: size)
            }
        default:
            throw unsupported
        }
        cpu.programCounter = cursor
    }

    /// MOVEM: register list to memory (control or predecrement) or memory to registers
    /// (control or postincrement). Words loaded into registers are sign-extended.
    @inlinable static func moveMultiple<Bus: M68KBus>(_ cpu: inout MC68000, _ opcode: UInt16, cursor: inout UInt32,
                                       memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let toRegisters = opcode & 0x0400 != 0
        let size: UInt32 = opcode & 0x0040 != 0 ? 4 : 2
        let legal = toRegisters
            ? MC68000.isControl(mode, register) || mode == 3
            : (MC68000.isControl(mode, register) && !(mode == 7 && register >= 2)) || mode == 4
        guard legal else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
        }
        let list = try cpu.extensionWord(cursor: &cursor, memory: &memory)
        // To registers 8 + the mode's time, to memory 4 + (-(An) as (An)); 4 clocks per word moved.
        cpu.clocks += (toRegisters ? 8 : 4) + MC68000.operandClocks(mode == 4 ? 2 : mode, register, size: 2)
            + list.nonzeroBitCount * Int(size) * 2
        if mode == 4 { // predecrement: bit 0 = A7 ... bit 15 = D0, stored downwards
            var address = cpu[address: register]
            for bit in 0..<16 where list & (1 << bit) != 0 {
                let index = 15 - bit
                let value = index < 8 ? cpu[data: index] : cpu[address: index - 8]
                address &-= size
                if size == 4 { try memory.writeAlignedLong(value, at: address) }
                else { try memory.writeAlignedWord(UInt16(truncatingIfNeeded: value), at: address) }
            }
            cpu[address: register] = address
            return
        }
        var address: UInt32
        if mode == 3 {
            address = cpu[address: register]
        } else {
            guard case .memory(let base) = try cpu.moveOperand(
                mode: mode, register: register, size: Int(size), cursor: &cursor, memory: &memory
            ) else { preconditionFailure("Control addressing yields a memory operand") }
            address = base
        }
        for index in 0..<16 where list & (1 << index) != 0 {
            if toRegisters {
                let value = size == 4
                    ? try memory.readAlignedLong(at: address)
                    : MC68000.signExtendWord(try memory.readAlignedWord(at: address))
                if index < 8 { cpu[data: index] = value } else { cpu[address: index - 8] = value }
            } else {
                let value = index < 8 ? cpu[data: index] : cpu[address: index - 8]
                if size == 4 { try memory.writeAlignedLong(value, at: address) }
                else { try memory.writeAlignedWord(UInt16(truncatingIfNeeded: value), at: address) }
            }
            address &+= size
        }
        if mode == 3 { cpu[address: register] = address }
    }

    /// OR ($8), EOR/CMPM ($B, opmodes 4–6), AND ($C), MULU/MULS, DIVU/DIVS and EXG.
    @inlinable static func logical<Bus: M68KBus>(_ cpu: inout MC68000, _ opcode: UInt16, memory: inout Bus) throws {
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let upper = Int((opcode >> 9) & 7)
        let opmode = Int((opcode >> 6) & 7)
        let group = opcode >> 12
        var cursor = cpu.programCounter &+ 2

        if group == 0xC, [0x0140, 0x0148, 0x0188].contains(opcode & 0x01F8) { // EXG
            switch opcode & 0x01F8 {
            case 0x0140: (cpu[data: upper], cpu[data: register]) = (cpu[data: register], cpu[data: upper])
            case 0x0148:
                let value = cpu[address: upper]
                cpu[address: upper] = cpu[address: register]
                cpu[address: register] = value
            default:
                let value = cpu[data: upper]
                cpu[data: upper] = cpu[address: register]
                cpu[address: register] = value
            }
            cpu.programCounter = cursor
            cpu.clocks += 6
            return
        }

        if opmode == 3 || opmode == 7 { // MULU/MULS ($C), DIVU/DIVS ($8)
            guard group != 0xB, MC68000.isDataAddressing(mode, register) else { throw unsupported }
            let operand = try cpu.moveOperand(mode: mode, register: register, size: 2, cursor: &cursor, memory: &memory)
            let source = UInt16(try cpu.read(operand, size: 2, memory: &memory))
            let destination = cpu[data: upper]
            let signed = opmode == 7
            if group == 0xC {
                let product = signed
                    ? UInt32(bitPattern: Int32(Int16(bitPattern: source)) * Int32(Int16(bitPattern: UInt16(truncatingIfNeeded: destination))))
                    : UInt32(source) * (destination & 0xFFFF)
                cpu[data: upper] = product
                cpu.setLogicFlags(product, size: 4)
                // 38 clocks and 2 for each 1 in the source (MULU), or for each change between
                // neighbouring bits of the source with a 0 appended (MULS).
                let pattern = signed ? source ^ (source << 1) : source
                cpu.clocks += 38 + 2 * pattern.nonzeroBitCount + MC68000.operandClocks(mode, register, size: 2)
            } else {
                cpu.clocks += MC68000.operandClocks(mode, register, size: 2)
                // Division by zero: N, Z, V and C are clear in the stacked SR (SingleStepTests set).
                guard source != 0 else { throw MC68000.Trap(vector: 5, returnAddress: cursor, condition: cpu.status & 0x10, registers: cpu) }
                cpu.clocks += MC68000.divisionClocks(destination, source, signed: signed)
                let quotient: Int64, remainder: Int64
                if signed {
                    let dividend = Int64(Int32(bitPattern: destination)), divisor = Int64(Int16(bitPattern: source))
                    quotient = dividend / divisor
                    remainder = dividend % divisor
                } else {
                    quotient = Int64(destination / UInt32(source))
                    remainder = Int64(destination % UInt32(source))
                }
                let overflow = signed ? quotient < -32768 || quotient > 32767 : quotient > 0xFFFF
                if overflow {
                    // Destination unchanged; V set, C clear. N and Z are documented as
                    // undefined: the 68000's microcode leaves N set and Z clear.
                    cpu.status = (cpu.status & 0xFFF0) | 0x0A
                } else {
                    let result = UInt32(UInt16(truncatingIfNeeded: remainder)) << 16
                        | UInt32(UInt16(truncatingIfNeeded: quotient))
                    cpu[data: upper] = result
                    cpu.setLogicFlags(result & 0xFFFF, size: 2)
                }
            }
            cpu.programCounter = cursor
            return
        }

        if group == 0xB && mode == 1 { // CMPM (Ay)+,(Ax)+: NZVC from (Ax) - (Ay), X unchanged
            let size = [1, 2, 4][opmode & 3]
            let sourceOperand = try cpu.moveOperand(mode: 3, register: register, size: size, cursor: &cursor, memory: &memory)
            let source = try cpu.read(sourceOperand, size: size, memory: &memory)
            let destinationOperand = try cpu.moveOperand(mode: 3, register: upper, size: size, cursor: &cursor, memory: &memory)
            let destination = try cpu.read(destinationOperand, size: size, memory: &memory)
            let extend = cpu.status & 0x10
            _ = cpu.addSub(destination, source, size: size, subtract: true)
            cpu.status = (cpu.status & ~0x10) | extend
            cpu.programCounter = cursor
            cpu.clocks += size == 4 ? 20 : 12
            return
        }

        let size = [1, 2, 4][opmode & 3]
        let toEffectiveAddress = opmode >= 4
        let legal = toEffectiveAddress
            ? (group == 0xB ? MC68000.isDataAlterable(mode, register) : MC68000.isMemoryAlterable(mode, register))
            : group != 0xB && MC68000.isDataAddressing(mode, register)
        guard legal else { throw unsupported }
        let operand = try cpu.moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
        let other = cpu[data: upper] & MC68000.sizeMask(size)
        let value = try cpu.read(operand, size: size, memory: &memory)
        let result = group == 0x8 ? value | other : group == 0xC ? value & other : value ^ other
        try cpu.write(result, to: toEffectiveAddress ? operand : .data(upper), size: size, memory: &memory)
        cpu.setLogicFlags(result, size: size)
        cpu.programCounter = cursor
        cpu.clocks += MC68000.operationClocks(mode, register, size: size, toMemory: toEffectiveAddress && mode != 0)
    }

    /// ASL/ASR, LSL/LSR, ROXL/ROXR, ROL/ROR on Dn (count 1–8 or Dn mod 64) and on memory words.
    @inlinable static func shift<Bus: M68KBus>(_ cpu: inout MC68000, _ opcode: UInt16, memory: inout Bus) throws {
        var cursor = cpu.programCounter &+ 2
        let left = opcode & 0x0100 != 0
        let sizeBits = Int((opcode >> 6) & 3)
        let type: Int, size: Int, count: Int
        let target: MC68000.MoveOperand
        if sizeBits == 3 {
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard opcode & 0x0800 == 0, MC68000.isMemoryAlterable(mode, register) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            type = Int((opcode >> 9) & 3)
            size = 2
            count = 1
            target = try cpu.moveOperand(mode: mode, register: register, size: 2, cursor: &cursor, memory: &memory)
        } else {
            type = Int((opcode >> 3) & 3)
            size = [1, 2, 4][sizeBits]
            let field = Int((opcode >> 9) & 7)
            count = opcode & 0x20 != 0 ? Int(cpu[data: field] & 63) : (field == 0 ? 8 : field)
            target = .data(Int(opcode & 7))
        }
        let mask = MC68000.sizeMask(size)
        let sign = UInt32(1) << (size * 8 - 1)
        var value = try cpu.read(target, size: size, memory: &memory)
        var extend = cpu.status & 0x10 != 0
        var carry = type == 2 ? extend : false // count 0: ROX copies X to C, others clear C
        var overflow = false
        for _ in 0..<count {
            let outgoing = left ? value & sign != 0 : value & 1 != 0
            let incoming: Bool
            switch type {
            case 0: incoming = !left && value & sign != 0 // ASR replicates the sign bit
            case 1: incoming = false
            case 2: incoming = extend
            default: incoming = outgoing
            }
            let shifted = left
                ? ((value << 1) & mask) | (incoming ? 1 : 0)
                : (value >> 1) | (incoming ? sign : 0)
            if type == 0 && left && (shifted ^ value) & sign != 0 { overflow = true }
            value = shifted
            carry = outgoing
            if type != 3 { extend = outgoing }
        }
        try cpu.write(value, to: target, size: size, memory: &memory)
        cpu.status &= 0xFFE0
        if extend { cpu.status |= 0x10 }
        if value & sign != 0 { cpu.status |= 0x08 }
        if value == 0 { cpu.status |= 0x04 }
        if overflow { cpu.status |= 0x02 }
        if carry { cpu.status |= 0x01 }
        cpu.programCounter = cursor
        if sizeBits == 3 {
            cpu.clocks += 8 + MC68000.operandClocks(Int((opcode >> 3) & 7), Int(opcode & 7), size: 2)
        } else {
            cpu.clocks += (size == 4 ? 8 : 6) + 2 * count
        }
    }

}
