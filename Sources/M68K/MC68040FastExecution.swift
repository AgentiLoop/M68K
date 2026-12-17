// Manual: M68000PRM section 4 (MOVE, MOVEA, CLR, ADDQ, SUBQ, DBcc and the other instructions copy
//   and fill loops use); MC68040UM section 2 (integer unit).

@usableFromInline enum MC68040FastExecution {
    /// The instructions of which loops that copy and fill memory are made, for which
    /// `executeBlockMove` stands in: MOVE.L (Ay)+,(Ax)+, MOVE.L Dy,(Ax)+ and DBF Dn,<label>.
    @inlinable @inline(__always) static func movesBlock(_ opcode: UInt16) -> Bool {
        opcode & 0xF1F8 == 0x20D8 || opcode & 0xF1F8 == 0x20C0 || opcode & 0xFFF8 == 0x51C8
    }

    /// Which instructions `executeFast` runs, and as what: 0 for none of them. Only
    /// instructions that every model decodes alike and that are legal, so that the table
    /// serves the MC68020, the MC68030 and the MC68040.
    @usableFromInline static func fastClass(_ opcode: UInt16) -> UInt8 {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        if movesBlock(opcode) { return 1 }
        switch MC68040.decodeClass(opcode) {
        case 0:
            let byte = opcode >> 12 == 1
            let destinationMode = Int((opcode >> 6) & 7), destinationRegister = Int((opcode >> 9) & 7)
            guard !(byte && (mode == 1 || destinationMode == 1)), mode != 7 || register <= 4,
                  destinationMode != 7 || destinationRegister <= 1 else { return 0 }
            return 2
        case 1:
            return 3
        case 2:
            guard opcode & 0x00C0 != 0x00C0, mode != 7 || register <= 1, !(mode == 1 && opcode & 0x00C0 == 0) else { return 0 }
            return mode == 1 ? 10 : 4
        case 4:
            guard (opcode >> 8) & 15 != 1, opcode & 0xFF != 0xFF else { return 0 }
            return opcode & 0xFF != 0 ? 11 : 5
        case 3:
            return 8
        case 36:
            let s = Int((opcode >> 6) & 3), group = opcode & 0xFF00
            guard s != 3, group == 0x4000 || group == 0x4200 || group == 0x4400 || group == 0x4600 || group == 0x4A00 else { return 0 }
            let test = group == 0x4A00
            guard mode != 7 || register <= (test ? 4 : 1), mode != 1 || (test && s != 0) else { return 0 }
            return 6
        case 33:
            let group = opcode & 0xF000
            let opmode = Int((opcode >> 6) & 7)
            let addressForm = opmode & 3 == 3
            let toEA = opmode >= 4 && !addressForm
            let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
            let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
            if addressForm && (group == 0x8000 || group == 0xC000) { return 0 }
            if mode == 7 && register > (toEA ? 1 : 4) { return 0 }
            if toEA && mode == 1 { return 0 }
            if toEA && mode == 0 && group != 0xB000 { return 0 }
            if mode == 1 && (size == 1 || logical) { return 0 }
            return 7
        case 38:
            return opcode & 0x00C0 != 0x00C0 ? 9 : 0
        default:
            return 0
        }
    }

    /// `fastClass` for all 65,536 opcodes, built once.
    @usableFromInline struct FastPath: @unchecked Sendable {
        @usableFromInline let table: UnsafePointer<UInt8>
        @usableFromInline static let shared = FastPath()
        init() {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            for opcode in 0...UInt16.max { storage[Int(opcode)] = MC68040.fastClass(opcode) }
            table = UnsafePointer(storage)
        }
    }

    /// As `execute` for an instruction word of `movesBlock` while neither trace bit is set:
    /// the same accesses in the same order and the same state afterwards, also when an
    /// access throws. It makes no copy of the processor and decodes nothing more.
    /// `executeFast` calls it. Measured on a loop of 32 moves and a DBF over plain memory:
    /// 11 ns an instruction instead of 20.
    @inlinable static func executeBlockMove<Bus: M68KBus>(_ cpu: inout MC68040, _ opcode: UInt16, memory: inout Bus) throws {
        let base = cpu.programCounter &+ 2
        if opcode & 0xF000 == 0x5000 {
            // DBF: nothing changes before the displacement is read.
            do {
                let displacement = MC68040.signExtend(try memory.readAlignedWord(at: base))
                let register = Int(opcode & 7)
                let count = UInt16(truncatingIfNeeded: cpu[data: register]) &- 1
                cpu[data: register] = (cpu[data: register] & 0xFFFF_0000) | UInt32(count)
                cpu.programCounter = count != 0xFFFF ? base &+ displacement : base &+ 2
            } catch {
                try cpu.takeInstructionFault(error, memory: &memory)
            }
            return
        }
        let sourceRegister = Int(opcode & 7), destinationRegister = Int((opcode >> 9) & 7)
        let fromMemory = opcode & 0x0018 != 0
        // The address registers as they were, for an access that throws. With one register
        // as source and destination both are the same value.
        let source = fromMemory ? cpu[address: sourceRegister] : 0
        let destination = cpu[address: destinationRegister]
        do {
            let value: UInt32
            if fromMemory {
                cpu[address: sourceRegister] = source &+ 4
                value = try MC68040.readOperandLong(at: source, memory: &memory)
            } else {
                value = cpu[data: sourceRegister]
            }
            // The source's increment precedes the destination's address, as in `execute`.
            let address = cpu[address: destinationRegister]
            cpu[address: destinationRegister] = address &+ 4
            try MC68040.writeOperandLong(value, at: address, memory: &memory)
            cpu.status &= 0xFFF0
            if value == 0 { cpu.status |= 4 }
            if value & 0x8000_0000 != 0 { cpu.status |= 8 }
            cpu.programCounter = base
        } catch {
            cpu[address: destinationRegister] = destination
            if fromMemory { cpu[address: sourceRegister] = source }
            try cpu.takeInstructionFault(error, memory: &memory)
        }
    }

    /// As `execute` for an instruction word of `fastClass` kind `kind`, while neither
    /// trace bit is set: the same accesses in the same order and the same state
    /// afterwards, also when an access throws. `execute` copies the whole processor for
    /// every instruction, to have the state before it at hand; here the instruction works
    /// on the processor itself, and what it changed before an access threw is put back:
    /// the program counter, the status and the two address registers its word names.
    /// Data registers are written only after the last access. Measured over plain memory
    /// (`runTiming`): 7 ns an instruction instead of 17 on a loop that fills 16-bit pixels,
    /// 8 instead of 18 on one that makes them from bytes.
    /// `operand` with the modes of most instructions decoded in place: the data and address
    /// registers, (An), (An)+, -(An) and (d16,An). The others are left to `operand`.
    @inlinable @inline(__always) static func fastOperand<Bus: M68KBus>(_ cpu: inout MC68040, mode: Int, register: Int, size: Int, cursor: inout UInt32,
                                                                      opcode: UInt16, memory: inout Bus) throws -> MC68040.Operand {
        switch mode {
        case 0: return .data(register)
        case 1: return .address(register)
        case 2: return .memory(cpu[address: register])
        case 3:
            let address = cpu[address: register]
            cpu[address: register] = address &+ UInt32(size == 1 && register == 7 ? 2 : size)
            return .memory(address)
        case 4:
            let address = cpu[address: register] &- UInt32(size == 1 && register == 7 ? 2 : size)
            cpu[address: register] = address
            return .memory(address)
        case 5:
            let displacement = MC68040.signExtend(try memory.readAlignedWord(at: cursor))
            cursor &+= 2
            return .memory(cpu[address: register] &+ displacement)
        default:
            return try cpu.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
        }
    }

    @inlinable static func executeFast<Bus: M68KBus>(_ cpu: inout MC68040, _ opcode: UInt16, kind: UInt8, memory: inout Bus) throws {
        let base = cpu.programCounter &+ 2
        let register = Int(opcode & 7)
        switch kind {
        case 1:
            try cpu.executeBlockMove(opcode, memory: &memory)
            return
        case 8:
            // MOVEQ
            let value = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode))))
            cpu[data: Int((opcode >> 9) & 7)] = value
            cpu.status &= 0xFFF0
            if value == 0 { cpu.status |= 4 }
            if value & 0x8000_0000 != 0 { cpu.status |= 8 }
            cpu.programCounter = base
            return
        case 9:
            // ASd/LSd/ROXd/ROd on Dn.
            let left = opcode & 0x0100 != 0
            let size = 1 << Int((opcode >> 6) & 3)
            let shift = Int((opcode >> 3) & 3)
            let field = Int((opcode >> 9) & 7)
            let count = opcode & 0x20 != 0 ? Int(cpu[data: field] & 63) : (field == 0 ? 8 : field)
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let sign = (mask >> 1) &+ 1
            var value = cpu[data: register] & mask
            var extend = cpu.status & 0x10 != 0
            var carry = false, overflow = false
            for _ in 0..<count {
                let outBit = left ? value & sign != 0 : value & 1 != 0
                let original = value
                switch shift {
                case 0: // AS
                    value = left ? (value << 1) & mask : (value >> 1) | (value & sign)
                    if left && (original ^ value) & sign != 0 { overflow = true }
                case 1: // LS
                    value = left ? (value << 1) & mask : value >> 1
                case 2: // ROX
                    let inBit: UInt32 = extend ? 1 : 0
                    value = left ? ((value << 1) & mask) | inBit : (value >> 1) | (inBit != 0 ? sign : 0)
                default: // RO
                    value = left ? ((value << 1) & mask) | (outBit ? 1 : 0) : (value >> 1) | (outBit ? sign : 0)
                }
                carry = outBit
                if shift != 3 { extend = outBit }
            }
            if count == 0 && shift == 2 { carry = extend }
            cpu.status &= shift == 3 || count == 0 ? 0xFFF0 : 0xFFE0
            if count != 0 && shift != 3 && extend { cpu.status |= 0x10 }
            if value == 0 { cpu.status |= 4 }
            if value & sign != 0 { cpu.status |= 8 }
            if overflow { cpu.status |= 2 }
            if carry { cpu.status |= 1 }
            cpu[data: register] = (cpu[data: register] & ~mask) | (value & mask)
            cpu.programCounter = base
            return
        case 10:
            // ADDQ / SUBQ to an address register: the whole register, no condition codes.
            let quick = UInt32((opcode >> 9) & 7 == 0 ? 8 : (opcode >> 9) & 7)
            cpu[address: register] = opcode & 0x0100 != 0 ? cpu[address: register] &- quick : cpu[address: register] &+ quick
            cpu.programCounter = base
            return
        case 11:
            // Bcc / BRA with a byte displacement
            let condition = Int((opcode >> 8) & 15)
            cpu.programCounter = condition == 0 || cpu.conditionHolds(condition)
                ? base &+ UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode)))) : base
            return
        default:
            break
        }
        // The instructions that access memory. What they may have changed when an access throws:
        let instructionAddress = cpu.programCounter, statusBefore = cpu.status
        let other = Int((opcode >> 9) & 7)
        let registerBefore = cpu[address: register], otherBefore = cpu[address: other]
        let mode = Int((opcode >> 3) & 7)
        do {
            // From here on this value is what `execute` calls `next`.
            cpu.programCounter = base
            switch kind {
            case 2:
                // MOVE / MOVEA
                let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
                let destinationMode = Int((opcode >> 6) & 7)
                var cursor = base
                let source = try cpu.fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let value = try cpu.read(source, size: size, memory: &memory)
                // Source updates precede destination decoding, as on the MC68000.
                let destination = try cpu.fastOperand(mode: destinationMode, register: other, size: size,
                                              cursor: &cursor, opcode: opcode, memory: &memory)
                if destinationMode == 1 {
                    cpu[address: other] = size == 2 ? MC68040.signExtend(UInt16(value)) : value
                } else {
                    try cpu.write(value, to: destination, size: size, memory: &memory)
                    cpu.status &= 0xFFF0
                    if value == 0 { cpu.status |= 4 }
                    if value & (UInt32(1) << UInt32(size * 8 - 1)) != 0 { cpu.status |= 8 }
                }
                cpu.programCounter = cursor
            case 3:
                // DBcc
                let displacement = MC68040.signExtend(try memory.readAlignedWord(at: base))
                cpu.programCounter = base &+ 2
                if !cpu.conditionHolds(Int((opcode >> 8) & 15)) {
                    let count = UInt16(truncatingIfNeeded: cpu[data: register]) &- 1
                    cpu[data: register] = (cpu[data: register] & 0xFFFF_0000) | UInt32(count)
                    if count != 0xFFFF { cpu.programCounter = base &+ displacement }
                }
            case 4:
                // ADDQ / SUBQ
                let size = 1 << Int((opcode >> 6) & 3)
                var cursor = base
                let ea = try cpu.fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let quick = UInt32(other == 0 ? 8 : other)
                let subtract = opcode & 0x0100 != 0
                if mode == 1 {
                    cpu[address: register] = subtract ? cpu[address: register] &- quick : cpu[address: register] &+ quick
                } else {
                    let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                    let sign: UInt32 = size == 1 ? 0x80 : size == 2 ? 0x8000 : 0x8000_0000
                    let operand = try cpu.read(ea, size: size, memory: &memory)
                    let result = (subtract ? operand &- quick : operand &+ quick) & mask
                    let carry = subtract ? quick > operand : UInt64(operand) + UInt64(quick) > UInt64(mask)
                    let overflow = (subtract ? operand ^ quick : ~(operand ^ quick)) & (operand ^ result) & sign != 0
                    cpu.status &= 0xFFE0
                    if result == 0 { cpu.status |= 4 }
                    if result & sign != 0 { cpu.status |= 8 }
                    if overflow { cpu.status |= 2 }
                    if carry { cpu.status |= 0x11 }
                    try cpu.write(result, to: ea, size: size, memory: &memory)
                }
                cpu.programCounter = cursor
            case 5:
                // Bcc / BRA with a byte or word displacement
                let short = UInt8(truncatingIfNeeded: opcode)
                let displacement: UInt32
                var following = base
                if short == 0 {
                    displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                    following = base &+ 2
                } else {
                    displacement = UInt32(bitPattern: Int32(Int8(bitPattern: short)))
                }
                let condition = Int((opcode >> 8) & 15)
                cpu.programCounter = condition == 0 || cpu.conditionHolds(condition) ? base &+ displacement : following
            case 6:
                // NEGX / CLR / NEG / NOT / TST
                let group = opcode & 0xFF00
                let size = 1 << Int((opcode >> 6) & 3)
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                var cursor = base
                let ea = try cpu.fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let operand = try group == 0x4200 ? 0 : cpu.read(ea, size: size, memory: &memory)
                var result = operand
                switch group {
                case 0x4000:
                    let extend: UInt32 = statusBefore & 0x10 != 0 ? 1 : 0
                    result = (0 &- operand &- extend) & mask
                    let wasZero = statusBefore & 4
                    let sign = (mask >> 1) &+ 1
                    cpu.status &= 0xFFE0
                    if result == 0 { cpu.status |= wasZero }
                    if result & sign != 0 { cpu.status |= 8 }
                    if operand & result & sign != 0 { cpu.status |= 2 }
                    if operand != 0 || extend != 0 { cpu.status |= 0x11 }
                case 0x4400:
                    result = (0 &- operand) & mask
                    cpu.setArithmeticFlags(0, operand, result, mask: mask, subtract: true)
                case 0x4600:
                    result = ~operand & mask
                    cpu.setLogicFlags(result, mask: mask)
                default: // CLR (no read on the 68040) and TST
                    cpu.setLogicFlags(result, mask: mask)
                }
                if group != 0x4A00 { try cpu.write(result, to: ea, size: size, memory: &memory) }
                cpu.programCounter = cursor
            default:
                // OR/SUB/CMP/EOR/AND/ADD and SUBA/CMPA/ADDA
                let group = opcode & 0xF000
                let opmode = Int((opcode >> 6) & 7)
                let addressForm = opmode & 3 == 3
                let toEA = opmode >= 4 && !addressForm
                let compare = group == 0xB000 && !toEA
                let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
                let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
                var cursor = base
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                let ea = try cpu.fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let eaValue = try cpu.read(ea, size: size, memory: &memory)
                let width: UInt32 = addressForm ? .max : mask
                let sign: UInt32 = width == 0xFF ? 0x80 : width == 0xFFFF ? 0x8000 : 0x8000_0000
                let source: UInt32, operand: UInt32
                if toEA {
                    source = cpu[data: other] & mask
                    operand = eaValue
                } else if addressForm {
                    source = size == 2 ? MC68040.signExtend(UInt16(eaValue)) : eaValue
                    operand = cpu[address: other]
                } else {
                    source = eaValue
                    operand = cpu[data: other] & mask
                }
                let result: UInt32
                if logical {
                    result = group == 0x8000 ? operand | source : group == 0xC000 ? operand & source : operand ^ source
                    cpu.status &= 0xFFF0
                    if result == 0 { cpu.status |= 4 }
                    if result & sign != 0 { cpu.status |= 8 }
                } else {
                    let add = group == 0xD000
                    result = (add ? operand &+ source : operand &- source) & width
                    if compare || !addressForm {
                        let carry = add ? UInt64(operand) + UInt64(source) > UInt64(width) : source > operand
                        let overflow = (add ? ~(operand ^ source) : operand ^ source) & (operand ^ result) & sign != 0
                        cpu.status &= compare ? 0xFFF0 : 0xFFE0
                        if result == 0 { cpu.status |= 4 }
                        if result & sign != 0 { cpu.status |= 8 }
                        if overflow { cpu.status |= 2 }
                        if carry { cpu.status |= compare ? 1 : 0x11 }
                    }
                }
                if compare {
                } else if addressForm {
                    cpu[address: other] = result
                } else if toEA {
                    try cpu.write(result, to: ea, size: size, memory: &memory)
                } else {
                    cpu[data: other] = (cpu[data: other] & ~mask) | result
                }
                cpu.programCounter = cursor
            }
        } catch {
            cpu.programCounter = instructionAddress
            cpu.status = statusBefore
            cpu[address: register] = registerBefore
            cpu[address: other] = otherBefore
            try cpu.takeInstructionFault(error, memory: &memory)
        }
    }

}
