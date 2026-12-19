// The instructions the MC68020 added that MC68040.swift did not have (PACK/UNPK, CMP2/CHK2,
// CAS/CAS2, MOVES), and what an MC68020 or MC68030 does differently from the 68040: MOVEC's
// register set, RTE's frame formats, and FSAVE/FRESTORE with an MC68881 or MC68882.
// M68000PRM instruction entries; MC68020UM and MC68030UM section 8 for the frames.
// CALLM and RTM (MC68020 only) are not implemented.
extension MC68040 {
    /// RTE on an MC68020/MC68030: formats $0, $1 (throwaway: only SR is taken from it, and
    /// the frame on the stack that SR selects follows), $2, $9, $A and $B. The bus-fault
    /// frames written by `takeAccessFault` hold the faulted instruction's address, so
    /// returning through one runs that instruction again; the internal state in them is not
    /// used. Any other format takes the format error exception (vector 14).
    @usableFromInline mutating func returnFromException<Bus: M68KBus>(instructionAddress: UInt32, memory: inout Bus) throws {
        while true {
            let stack = self[address: 7]
            let restoredStatus = try Self.readOperandWord(at: stack, memory: &memory)
            let restoredPC = try Self.readOperandLong(at: stack &+ 2, memory: &memory)
            let format = try Self.readOperandWord(at: stack &+ 6, memory: &memory) >> 12
            let size: UInt32
            switch format {
            case 0, 1: size = 8
            case 2: size = 12
            case 9: size = 20
            case 0xA: size = 32
            case 0xB: size = 92
            default:
                try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
                return
            }
            self[address: 7] = stack &+ size
            statusRegister = restoredStatus
            if format != 1 {
                programCounter = restoredPC
                return
            }
        }
    }

    /// MOVEC on an MC68020/MC68030: SFC, DFC, CACR, USP, VBR, CAAR, MSP and ISP. Any other
    /// control register is an illegal instruction (vector 4). The caller has checked S.
    @usableFromInline mutating func moveControl<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        let word = try memory.readAlignedWord(at: programCounter)
        let register = Int((word >> 12) & 7)
        let addressRegister = word & 0x8000 != 0
        let load = opcode == 0x4E7B
        let source = addressRegister ? self[address: register] : self[data: register]
        let value: UInt32
        switch word & 0x0FFF {
        case 0x000: if load { sourceFunctionCode = source }; value = sourceFunctionCode
        case 0x001: if load { destinationFunctionCode = source }; value = destinationFunctionCode
        case 0x002: if load { cacheControlRegister = source }; value = cacheControlRegister
        case 0x800: if load { userStackPointer = source }; value = userStackPointer
        case 0x801: if load { vectorBaseRegister = source }; value = vectorBaseRegister
        case 0x802: if load { cacheAddress = source }; value = cacheAddress
        case 0x803: if load { masterStackPointer = source }; value = masterStackPointer
        case 0x804: if load { interruptStackPointer = source }; value = interruptStackPointer
        default:
            try enterShortException(vector: 4, savedPC: instructionAddress, memory: &memory)
            return
        }
        if !load {
            if addressRegister { self[address: register] = value } else { self[data: register] = value }
        }
        programCounter &+= 2
    }

    /// FSAVE and FRESTORE with an MC68881 or MC68882: a null frame (4 bytes) while the
    /// coprocessor is in its reset state, otherwise an idle frame of version $1F, 28 bytes
    /// for the MC68881 and 60 for the MC68882 (M68000PRM, FSAVE). The idle frame's fields are
    /// those of MC68881/MC68882 User's Manual 6.4.2.2 and Figures 6-4 to 6-6: the format
    /// word, a command/condition word with the reserved word $FFFF, the 12-byte exceptional
    /// operand, the operand register image and the BIU flags. Nothing is pending, so the
    /// command/condition and operand images are zero, no operand byte is marked valid, and
    /// the BIU flags have bits 30-28 set (no instruction or operand access pending), bit 27
    /// set (no exception pending), bit 26 set (no operand transfer to memory pending), bit
    /// 31 clear (no protocol violation) and, as the manual says of the undefined bits, the
    /// low 16 bits set: $7C00FFFF. The MC68882's 32 bytes of internal registers are zero. A frame
    /// of another version or size is a format error (vector 14); a busy frame is not
    /// supported and throws, as the 68040's pending-operation frames do.
    @usableFromInline mutating func coprocessorSaveRestore<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        let restore = opcode & 0x40 != 0
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        guard mode == 2 || mode == 5 || mode == 6 || mode == (restore ? 3 : 4)
            || (mode == 7 && register <= (restore ? 3 : 1)) else { throw unsupported }
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let large = floatingPointUnit == .mc68882
        let idle: UInt32 = large ? 0x1F38_0000 : 0x1F18_0000
        var cursor = programCounter
        if restore {
            var address = self[address: register]
            if mode != 3 {
                guard case .memory(let resolved) = try operand(mode: mode, register: register, size: 4, cursor: &cursor,
                                                               opcode: opcode, memory: &memory) else { throw unsupported }
                address = resolved
            }
            let header = try Self.readOperandLong(at: address, memory: &memory)
            var size: UInt32 = 4
            if header >> 24 == 0 {
                fpRegisters = FPRegisterFile()
                floatingPointControl = 0
                floatingPointStatus = 0
                floatingPointInstructionAddress = 0
                floatingPointNull = true
            } else if header & 0xFFFF_0000 == idle {
                floatingPointNull = false
                size += (idle >> 16) & 0xFF
            } else if header & 0xFFFF_0000 == (large ? 0x1FD4_0000 : 0x1FB4_0000) {
                throw unsupported
            } else {
                try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
                return
            }
            if mode == 3 { self[address: register] = address &+ size }
        } else {
            let size = floatingPointNull ? 4 : 4 + Int((idle >> 16) & 0xFF)
            guard case .memory(let address) = try operand(mode: mode, register: register, size: size, cursor: &cursor,
                                                          opcode: opcode, memory: &memory) else { throw unsupported }
            try Self.writeOperandLong(floatingPointNull ? 0 : idle, at: address, memory: &memory)
            if !floatingPointNull {
                try Self.writeOperandLong(0x0000_FFFF, at: address &+ 4, memory: &memory)
                for offset in stride(from: 8, to: size - 4, by: 4) {
                    try Self.writeOperandLong(0, at: address &+ UInt32(offset), memory: &memory)
                }
                try Self.writeOperandLong(0x7C00_FFFF, at: address &+ UInt32(size - 4), memory: &memory)
            }
        }
        programCounter = cursor
    }

    /// PACK and UNPK, Dx,Dy,#adjustment or -(Ax),-(Ay),#adjustment (M68000PRM 4-157, 4-193).
    /// The two-byte operand in memory is two byte predecrements, low byte first. No flags.
    @usableFromInline mutating func packUnpack<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        let adjustment = UInt32(try memory.readAlignedWord(at: programCounter))
        var cursor = programCounter &+ 2
        let source = Int(opcode & 7), destination = Int((opcode >> 9) & 7)
        let memoryForm = opcode & 8 != 0
        if opcode & 0x0040 != 0 {
            var value = self[data: source] & 0xFFFF
            if memoryForm {
                let low = try operand(mode: 4, register: source, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                value = try read(low, size: 1, memory: &memory)
                let high = try operand(mode: 4, register: source, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                value |= try read(high, size: 1, memory: &memory) << 8
            }
            value = value &+ adjustment
            let packed = (value >> 4) & 0xF0 | value & 0x0F
            let target = memoryForm
                ? try operand(mode: 4, register: destination, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                : .data(destination)
            try write(packed, to: target, size: 1, memory: &memory)
        } else {
            var value = self[data: source] & 0xFF
            if memoryForm {
                let byte = try operand(mode: 4, register: source, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                value = try read(byte, size: 1, memory: &memory)
            }
            value = ((value & 0xF0) << 4 | value & 0x0F) &+ adjustment
            if memoryForm {
                let low = try operand(mode: 4, register: destination, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                try write(value, to: low, size: 1, memory: &memory)
                let high = try operand(mode: 4, register: destination, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
                try write(value >> 8, to: high, size: 1, memory: &memory)
            } else {
                try write(value, to: .data(destination), size: 2, memory: &memory)
            }
        }
        programCounter = cursor
    }

    /// CMP2 and CHK2 <ea>,Rn (M68000PRM 4-82, 4-72): the lower bound is at <ea>, the upper
    /// one behind it. Z is set if Rn equals a bound, C if it lies outside them; the bounds
    /// may be signed or unsigned, so "outside" is measured from the lower bound, modulo the
    /// operand size. For An the bounds are sign-extended and all 32 bits compared. N and V
    /// (undefined) are left as they were. CHK2 with C set takes the CHK exception (vector 6).
    @usableFromInline mutating func compareBounds<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3) else { throw unsupported }
        let word = try memory.readAlignedWord(at: programCounter)
        var cursor = programCounter &+ 2
        let size = 1 << Int((opcode >> 9) & 3)
        guard case .memory(let address) = try operand(mode: mode, register: register, size: size, cursor: &cursor,
                                                      opcode: opcode, memory: &memory) else { throw unsupported }
        var lower = try read(.memory(address), size: size, memory: &memory)
        var upper = try read(.memory(address &+ UInt32(size)), size: size, memory: &memory)
        var mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
        var value = self[data: Int((word >> 12) & 7)] & mask
        if word & 0x8000 != 0 {
            value = self[address: Int((word >> 12) & 7)]
            if size == 1 {
                lower = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(lower))))
                upper = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(upper))))
            } else if size == 2 {
                lower = Self.signExtend(UInt16(lower))
                upper = Self.signExtend(UInt16(upper))
            }
            mask = .max
        }
        status &= 0xFFFA
        if value == lower || value == upper { status |= 4 }
        if (value &- lower) & mask > (upper &- lower) & mask { status |= 1 }
        programCounter = cursor
        if word & 0x0800 != 0 && status & 1 != 0 {
            try enterFormat2Exception(vector: 6, savedPC: cursor, instructionAddress: instructionAddress, memory: &memory)
        }
    }

    /// CAS Dc,Du,<ea> and CAS2 Dc1:Dc2,Du1:Du2,(Rn1):(Rn2) (M68000PRM 4-67): the flags are
    /// those of CMP between the memory operand and Dc; on a match the update operand is
    /// written, otherwise Dc receives the memory operand. CAS2 updates both or neither, and
    /// when its two compare registers are the same one, that register gets the first operand.
    @usableFromInline mutating func compareAndSwap<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        let field = (opcode >> 9) & 3
        let size = field == 1 ? 1 : field == 2 ? 2 : 4
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
        var cursor = programCounter
        if mode == 7 && register == 4 {
            guard size != 1 else { throw unsupported }
            let first = try memory.readAlignedWord(at: cursor)
            let second = try memory.readAlignedWord(at: cursor &+ 2)
            cursor &+= 4
            let address1 = first & 0x8000 != 0 ? self[address: Int((first >> 12) & 7)] : self[data: Int((first >> 12) & 7)]
            let address2 = second & 0x8000 != 0 ? self[address: Int((second >> 12) & 7)] : self[data: Int((second >> 12) & 7)]
            let value1 = try read(.memory(address1), size: size, memory: &memory)
            let value2 = try read(.memory(address2), size: size, memory: &memory)
            let compare1 = self[data: Int(first & 7)] & mask, compare2 = self[data: Int(second & 7)] & mask
            setArithmeticFlags(value1, compare1, (value1 &- compare1) & mask, mask: mask, subtract: true, compare: true)
            if value1 == compare1 {
                setArithmeticFlags(value2, compare2, (value2 &- compare2) & mask, mask: mask, subtract: true, compare: true)
            }
            if value1 == compare1 && value2 == compare2 {
                try write(self[data: Int((first >> 6) & 7)], to: .memory(address1), size: size, memory: &memory)
                try write(self[data: Int((second >> 6) & 7)], to: .memory(address2), size: size, memory: &memory)
            } else {
                // MC68040UM p. 7-26: failed CAS2 writes back the second read operand.
                if model == .mc68040 {
                    try write(value2, to: .memory(address2), size: size, memory: &memory)
                }
                try write(value2, to: .data(Int(second & 7)), size: size, memory: &memory)
                try write(value1, to: .data(Int(first & 7)), size: size, memory: &memory)
            }
        } else {
            guard (2...6).contains(mode) || (mode == 7 && register <= 1) else { throw unsupported }
            let word = try memory.readAlignedWord(at: cursor)
            cursor &+= 2
            let ea = try operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let value = try read(ea, size: size, memory: &memory)
            let compare = self[data: Int(word & 7)] & mask
            setArithmeticFlags(value, compare, (value &- compare) & mask, mask: mask, subtract: true, compare: true)
            if value == compare {
                try write(self[data: Int((word >> 6) & 7)], to: ea, size: size, memory: &memory)
            } else {
                // MC68040UM p. 7-26: failed CAS still terminates with a write transfer.
                if model == .mc68040 { try write(value, to: ea, size: size, memory: &memory) }
                try write(value, to: .data(Int(word & 7)), size: size, memory: &memory)
            }
        }
        programCounter = cursor
    }

    /// MOVES Rn,<ea> and MOVES <ea>,Rn (M68000PRM 6-22; privileged): the operand is accessed
    /// in the address space DFC or SFC names. The bus hook selects the operand space,
    /// including the MC68040's untranslated alternate spaces (MC68040UM 3.2.5).
    /// The extension words and any memory indirection use the current space. An address
    /// register receives a byte or word sign-extended. No flags.
    @usableFromInline mutating func moveSpace<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        guard (2...6).contains(mode) || (mode == 7 && register <= 1) else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        }
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let word = try memory.readAlignedWord(at: programCounter)
        var cursor = programCounter &+ 2
        let size = 1 << Int((opcode >> 6) & 3)
        let ea = try operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
        let general = Int((word >> 12) & 7)
        let store = word & 0x0800 != 0
        let functionCode = store ? destinationFunctionCode : sourceFunctionCode
        let savedCode = memory.selectFunctionCode(functionCode)
        defer { if let savedCode { _ = memory.selectFunctionCode(savedCode) } }
        if store {
            let value = word & 0x8000 != 0 ? self[address: general] : self[data: general]
            try write(value, to: ea, size: size, memory: &memory)
        } else {
            let value = try read(ea, size: size, memory: &memory)
            if word & 0x8000 == 0 {
                try write(value, to: .data(general), size: size, memory: &memory)
            } else {
                self[address: general] = size == 1 ? UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(value))))
                    : size == 2 ? Self.signExtend(UInt16(value)) : value
            }
        }
        programCounter = cursor
    }
}
