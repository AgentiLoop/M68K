// Manual: M68000PRM section 4 (integer instructions); MC68040UM section 2 (integer unit).

@usableFromInline enum MC68040IntegerInstructions {
    @inlinable static func execute<Bus: M68KBus>(_ cpu: MC68040, opcode: UInt16, group: UInt8,
                                                base: UInt32, into next: inout MC68040, memory: inout Bus) throws {
        switch group {
        case 32:
            // MULU/MULS.W, DIVU/DIVS.W and the 32-bit MULx.L/DIVx.L forms (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 1, mode != 7 || register <= 4 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            var cursor = base
            let long = opcode & 0xF000 == 0x4000
            var word: UInt16 = 0
            if long {
                word = try memory.readAlignedWord(at: base)
                cursor = base &+ 2
                guard word & 0x83F8 == 0 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter) }
            }
            let ea = try next.operand(mode: mode, register: register, size: long ? 4 : 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let source = try next.read(ea, size: long ? 4 : 2, memory: &memory)
            let multiply = long ? opcode & 0x40 == 0 : opcode & 0xF000 == 0xC000
            let signed = long ? word & 0x0800 != 0 : opcode & 0x0100 != 0
            next.status &= 0xFFF0
            if multiply {
                if long {
                    let dl = Int((word >> 12) & 7), dh = Int(word & 7)
                    let product: UInt64 = signed
                        ? UInt64(bitPattern: Int64(Int32(bitPattern: next[data: dl])) * Int64(Int32(bitPattern: source)))
                        : UInt64(next[data: dl]) * UInt64(source)
                    let low = UInt32(truncatingIfNeeded: product)
                    if word & 0x0400 != 0 {
                        next[data: dh] = UInt32(truncatingIfNeeded: product >> 32)
                        next[data: dl] = low
                        if product == 0 { next.status |= 4 }
                        if product >> 63 != 0 { next.status |= 8 }
                    } else {
                        next[data: dl] = low
                        let overflow = signed ? Int64(bitPattern: product) != Int64(Int32(bitPattern: low)) : product >> 32 != 0
                        if overflow { next.status |= 2 }
                        if low == 0 { next.status |= 4 }
                        if low & 0x8000_0000 != 0 { next.status |= 8 }
                    }
                } else {
                    let dn = Int((opcode >> 9) & 7)
                    let product: UInt32 = signed
                        ? UInt32(bitPattern: Int32(Int16(bitPattern: UInt16(truncatingIfNeeded: next[data: dn]))) * Int32(Int16(bitPattern: UInt16(source))))
                        : (next[data: dn] & 0xFFFF) * source
                    next[data: dn] = product
                    if product == 0 { next.status |= 4 }
                    if product & 0x8000_0000 != 0 { next.status |= 8 }
                }
                next.programCounter = cursor
                break
            }
            if source == 0 {
                next.programCounter = cursor
                try next.enterFormat2Exception(vector: 5, savedPC: cursor, instructionAddress: cpu.programCounter, memory: &memory)
                break
            }
            if long {
                let dq = Int((word >> 12) & 7), dr = Int(word & 7)
                let wide = word & 0x0400 != 0
                if signed {
                    let dividend = wide ? Int64(bitPattern: UInt64(next[data: dr]) << 32 | UInt64(next[data: dq])) : Int64(Int32(bitPattern: next[data: dq]))
                    let divisor = Int64(Int32(bitPattern: source))
                    if dividend == Int64.min && divisor == -1 { next.status |= 2 } else {
                        let quotient = dividend / divisor, remainder = dividend % divisor
                        if quotient < Int64(Int32.min) || quotient > Int64(Int32.max) { next.status |= 2 } else {
                            if dr != dq { next[data: dr] = UInt32(truncatingIfNeeded: remainder) }
                            next[data: dq] = UInt32(truncatingIfNeeded: quotient)
                            if quotient == 0 { next.status |= 4 }
                            if quotient < 0 { next.status |= 8 }
                        }
                    }
                } else {
                    let dividend = wide ? UInt64(next[data: dr]) << 32 | UInt64(next[data: dq]) : UInt64(next[data: dq])
                    let quotient = dividend / UInt64(source), remainder = dividend % UInt64(source)
                    if quotient > UInt64(UInt32.max) { next.status |= 2 } else {
                        if dr != dq { next[data: dr] = UInt32(remainder) }
                        next[data: dq] = UInt32(quotient)
                        if quotient == 0 { next.status |= 4 }
                        if quotient & 0x8000_0000 != 0 { next.status |= 8 }
                    }
                }
            } else {
                let dn = Int((opcode >> 9) & 7)
                if signed {
                    let dividend = Int64(Int32(bitPattern: next[data: dn]))
                    let divisor = Int64(Int16(bitPattern: UInt16(source)))
                    let quotient = dividend / divisor, remainder = dividend % divisor
                    if quotient < -32768 || quotient > 32767 { next.status |= 2 } else {
                        next[data: dn] = UInt32(UInt16(truncatingIfNeeded: remainder)) << 16 | UInt32(UInt16(truncatingIfNeeded: quotient))
                        if quotient == 0 { next.status |= 4 }
                        if quotient < 0 { next.status |= 8 }
                    }
                } else {
                    let quotient = next[data: dn] / source, remainder = next[data: dn] % source
                    if quotient > 0xFFFF { next.status |= 2 } else {
                        next[data: dn] = remainder << 16 | quotient
                        if quotient == 0 { next.status |= 4 }
                        if quotient & 0x8000 != 0 { next.status |= 8 }
                    }
                }
            }
            next.programCounter = cursor
        case 33:
            // OR/SUB/CMP/EOR/AND/ADD and SUBA/CMPA/ADDA, all addressing modes (M68000PRM).
            // DIV/MUL, ADDX/SUBX, CMPM, ABCD/SBCD, EXG and PACK/UNPK are other groups.
            let group = opcode & 0xF000
            let opmode = Int((opcode >> 6) & 7)
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let dn = Int((opcode >> 9) & 7)
            let addressForm = opmode & 3 == 3
            let toEA = opmode >= 4 && !addressForm
            let compare = group == 0xB000 && !toEA
            let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
            let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            if addressForm && (group == 0x8000 || group == 0xC000) { throw unsupported }
            if mode == 7 && register > (toEA ? 1 : 4) { throw unsupported }
            if toEA && mode == 1 { throw unsupported }
            if toEA && mode == 0 && group != 0xB000 { throw unsupported }
            if mode == 1 && (size == 1 || logical) { throw unsupported }
            var cursor = base
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let eaValue = try next.read(ea, size: size, memory: &memory)
            let width: UInt32 = addressForm ? .max : mask
            let sign: UInt32 = width == 0xFF ? 0x80 : width == 0xFFFF ? 0x8000 : 0x8000_0000
            let source: UInt32, operand: UInt32
            if toEA {
                source = next[data: dn] & mask
                operand = eaValue
            } else if addressForm {
                source = size == 2 ? MC68040.signExtend(UInt16(eaValue)) : eaValue
                operand = next[address: dn]
            } else {
                source = eaValue
                operand = next[data: dn] & mask
            }
            let result: UInt32
            if logical {
                result = group == 0x8000 ? operand | source : group == 0xC000 ? operand & source : operand ^ source
                next.status &= 0xFFF0
                if result == 0 { next.status |= 4 }
                if result & sign != 0 { next.status |= 8 }
            } else {
                let add = group == 0xD000
                result = (add ? operand &+ source : operand &- source) & width
                if compare || !addressForm {
                    let carry = add ? UInt64(operand) + UInt64(source) > UInt64(width) : source > operand
                    let overflow = (add ? ~(operand ^ source) : operand ^ source) & (operand ^ result) & sign != 0
                    next.status &= compare ? 0xFFF0 : 0xFFE0
                    if result == 0 { next.status |= 4 }
                    if result & sign != 0 { next.status |= 8 }
                    if overflow { next.status |= 2 }
                    if carry { next.status |= compare ? 1 : 0x11 }
                }
            }
            if compare {
            } else if addressForm {
                next[address: dn] = result
            } else if toEA {
                try next.write(result, to: ea, size: size, memory: &memory)
            } else {
                next[data: dn] = (next[data: dn] & ~mask) | result
            }
            next.programCounter = cursor
        case 34:
            // BTST/BCHG/BCLR/BSET on Dn (bit mod 32) or memory bytes (bit mod 8) (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let dynamic = opcode & 0x0100 != 0
            let operation = (opcode >> 6) & 3
            let highestSpecial = operation == 0 ? (dynamic ? 4 : 3) : 1
            guard mode != 7 || register <= highestSpecial else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            var cursor = base
            let bitNumber: UInt32
            if dynamic {
                bitNumber = cpu[data: Int((opcode >> 9) & 7)]
            } else {
                bitNumber = UInt32(try memory.readAlignedWord(at: base))
                cursor = base &+ 2
            }
            let size = mode == 0 ? 4 : 1
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let mask = UInt32(1) << (bitNumber & (mode == 0 ? 31 : 7))
            let original = try next.read(ea, size: size, memory: &memory)
            next.status = (next.status & ~4) | (original & mask == 0 ? 4 : 0)
            switch operation {
            case 1: try next.write(original ^ mask, to: ea, size: size, memory: &memory)
            case 2: try next.write(original & ~mask, to: ea, size: size, memory: &memory)
            case 3: try next.write(original | mask, to: ea, size: size, memory: &memory)
            default: break
            }
            next.programCounter = cursor
        case 35:
            // ORI/ANDI/SUBI/ADDI/EORI/CMPI, including ORI/ANDI/EORI to CCR/SR (M68000PRM).
            let kind = opcode & 0xFF00
            let s = Int((opcode >> 6) & 3), size = 1 << s
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            if mode == 7 && register == 4 {
                guard kind == 0x0000 || kind == 0x0200 || kind == 0x0A00, s < 2 else { throw unsupported }
                if s == 1 && cpu.status & 0x2000 == 0 {
                    try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                    break
                }
                let immediate = try memory.readAlignedWord(at: base)
                let value = s == 0 ? immediate & 0xFF : immediate
                let current = s == 0 ? cpu.status & 0xFF : cpu.status
                let result = kind == 0 ? current | value : kind == 0x0200 ? current & value : current ^ value
                if s == 0 { next.status = (cpu.status & 0xFF00) | (result & 0x1F) } else { next.statusRegister = result }
                next.programCounter = base &+ 2
                break
            }
            let compare = kind == 0x0C00
            guard mode != 1, mode != 7 || register <= (compare ? 3 : 1) else { throw unsupported }
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            var cursor = base
            let source: UInt32
            if size == 4 {
                source = try MC68040.fetchLong(at: cursor, memory: &memory)
                cursor &+= 4
            } else {
                source = UInt32(try memory.readAlignedWord(at: cursor)) & mask
                cursor &+= 2
            }
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let operand = try next.read(ea, size: size, memory: &memory)
            let result: UInt32
            switch kind {
            case 0x0000, 0x0200, 0x0A00:
                result = kind == 0 ? operand | source : kind == 0x0200 ? operand & source : operand ^ source
                next.setLogicFlags(result, mask: mask)
            case 0x0600:
                result = (operand &+ source) & mask
                next.setArithmeticFlags(operand, source, result, mask: mask, subtract: false)
            default:
                result = (operand &- source) & mask
                next.setArithmeticFlags(operand, source, result, mask: mask, subtract: true, compare: compare)
            }
            if !compare { try next.write(result, to: ea, size: size, memory: &memory) }
            next.programCounter = cursor
        case 36:
            // Miscellaneous subset (M68000PRM): NEGX/CLR/NEG/NOT/TST, SWAP, PEA, EXT/EXTB, MOVEM,
            // LINK and UNLK. CHK, MOVE CCR, TAS, NBCD, MULL/DIVL and BKPT are other groups.
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let s = Int((opcode >> 6) & 3)
            let group = opcode & 0xFF00
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            var cursor = base
            if s != 3 && (group == 0x4000 || group == 0x4200 || group == 0x4400 || group == 0x4600 || group == 0x4A00) {
                let size = 1 << s
                let test = group == 0x4A00
                guard mode != 7 || register <= (test ? 4 : 1), mode != 1 || (test && size != 1) else { throw unsupported }
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let operand = try group == 0x4200 ? 0 : next.read(ea, size: size, memory: &memory)
                var result = operand
                switch group {
                case 0x4000:
                    let extend: UInt32 = cpu.status & 0x10 != 0 ? 1 : 0
                    result = (0 &- operand &- extend) & mask
                    let wasZero = cpu.status & 4
                    let sign = (mask >> 1) &+ 1
                    next.status &= 0xFFE0
                    if result == 0 { next.status |= wasZero }
                    if result & sign != 0 { next.status |= 8 }
                    if operand & result & sign != 0 { next.status |= 2 }
                    if operand != 0 || extend != 0 { next.status |= 0x11 }
                case 0x4400:
                    result = (0 &- operand) & mask
                    next.setArithmeticFlags(0, operand, result, mask: mask, subtract: true)
                case 0x4600:
                    result = ~operand & mask
                    next.setLogicFlags(result, mask: mask)
                default: // CLR (no read on the 68040) and TST
                    next.setLogicFlags(result, mask: mask)
                }
                if !test { try next.write(result, to: ea, size: size, memory: &memory) }
            } else if opcode & 0xFFF8 == 0x4840 { // SWAP
                let value = cpu[data: register]
                let result = value << 16 | value >> 16
                next[data: register] = result
                next.setLogicFlags(result, mask: .max)
            } else if opcode & 0xFFC0 == 0x4840 { // PEA
                guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3) else { throw unsupported }
                guard case .memory(let address) = try next.operand(mode: mode, register: register, size: 4, cursor: &cursor,
                                                                  opcode: opcode, memory: &memory) else { throw unsupported }
                let stack = next[address: 7] &- 4
                try MC68040.writeOperandLong(address, at: stack, memory: &memory)
                next[address: 7] = stack
            } else if opcode & 0xFFF8 == 0x4880 || opcode & 0xFFF8 == 0x48C0 || opcode & 0xFFF8 == 0x49C0 { // EXT.W/EXT.L/EXTB.L
                let value = cpu[data: register]
                let byte = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: value))))
                switch opcode & 0xFFF8 {
                case 0x4880:
                    next[data: register] = (value & 0xFFFF_0000) | (byte & 0xFFFF)
                    next.setLogicFlags(byte, mask: 0xFFFF)
                case 0x48C0:
                    let word = MC68040.signExtend(UInt16(truncatingIfNeeded: value))
                    next[data: register] = word
                    next.setLogicFlags(word, mask: .max)
                default:
                    next[data: register] = byte
                    next.setLogicFlags(byte, mask: .max)
                }
            } else if opcode & 0xFB80 == 0x4880 { // MOVEM
                let toRegisters = opcode & 0x0400 != 0
                let size = opcode & 0x40 != 0 ? 4 : 2
                let valid = toRegisters ? mode == 2 || mode == 3 || mode == 5 || mode == 6 || (mode == 7 && register <= 3)
                    : mode == 2 || mode == 4 || mode == 5 || mode == 6 || (mode == 7 && register <= 1)
                guard valid else { throw unsupported }
                let list = try memory.readAlignedWord(at: base)
                cursor = base &+ 2
                let step = UInt32(size)
                if mode == 4 {
                    // Mask bit 0 = A7 … bit 15 = D0, stored downwards. The 68020+ stores the
                    // initial register value decremented by the operand size (M68000PRM MOVEM).
                    let initial = cpu[address: register]
                    var address = initial
                    for bit in 0..<16 where list & (UInt16(1) << bit) != 0 {
                        let index = 15 - bit
                        address &-= step
                        let value = index == register + 8 ? initial &- step
                            : index < 8 ? cpu[data: index] : cpu[address: index - 8]
                        try next.write(value, to: .memory(address), size: size, memory: &memory)
                    }
                    next[address: register] = address
                } else {
                    var address: UInt32
                    if mode == 3 {
                        address = cpu[address: register]
                    } else {
                        guard case .memory(let resolved) = try next.operand(mode: mode, register: register, size: size, cursor: &cursor,
                                                                           opcode: opcode, memory: &memory) else { throw unsupported }
                        address = resolved
                    }
                    for index in 0..<16 where list & (UInt16(1) << index) != 0 {
                        if toRegisters {
                            let raw = try next.read(.memory(address), size: size, memory: &memory)
                            let value = size == 2 ? MC68040.signExtend(UInt16(raw)) : raw
                            if index < 8 { next[data: index] = value } else { next[address: index - 8] = value }
                        } else {
                            let value = index < 8 ? cpu[data: index] : cpu[address: index - 8]
                            try next.write(value, to: .memory(address), size: size, memory: &memory)
                        }
                        address &+= step
                    }
                    if mode == 3 { next[address: register] = address }
                }
            } else if opcode & 0xFFF8 == 0x4E50 || opcode & 0xFFF8 == 0x4808 { // LINK.W / LINK.L
                let displacement: UInt32
                if opcode & 0xFFF8 == 0x4E50 {
                    displacement = MC68040.signExtend(try memory.readAlignedWord(at: base))
                    cursor = base &+ 2
                } else {
                    displacement = try MC68040.fetchLong(at: base, memory: &memory)
                    cursor = base &+ 4
                }
                let stack = cpu[address: 7] &- 4
                try MC68040.writeOperandLong(register == 7 ? stack : cpu[address: register], at: stack, memory: &memory)
                next[address: 7] = stack
                next[address: register] = stack
                next[address: 7] = stack &+ displacement
            } else if opcode & 0xFFF8 == 0x4E58 { // UNLK
                let stack = cpu[address: register]
                let value = try MC68040.readOperandLong(at: stack, memory: &memory)
                next[address: 7] = stack &+ 4
                next[address: register] = value
            } else {
                throw unsupported
            }
            next.programCounter = cursor
        case 37:
            try next.bitField(opcode, base: base, memory: &memory)
        case 38:
            // ASd/LSd/ROXd/ROd on Dn (byte/word/long) and on memory words (M68000PRM 4-22 etc.).
            let left = opcode & 0x0100 != 0
            var size: Int, kind: Int, count: Int
            var cursor = base
            var target: MC68040.Operand
            if opcode & 0x00C0 == 0x00C0 {
                let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
                guard (2...6).contains(mode) || (mode == 7 && register <= 1) else {
                    throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
                }
                size = 2
                kind = Int((opcode >> 9) & 3)
                count = 1
                target = try next.operand(mode: mode, register: register, size: 2, cursor: &cursor, opcode: opcode, memory: &memory)
            } else {
                size = 1 << Int((opcode >> 6) & 3)
                kind = Int((opcode >> 3) & 3)
                let field = Int((opcode >> 9) & 7)
                count = opcode & 0x20 != 0 ? Int(cpu[data: field] & 63) : (field == 0 ? 8 : field)
                target = .data(Int(opcode & 7))
            }
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let sign = (mask >> 1) &+ 1
            var value = try next.read(target, size: size, memory: &memory)
            var extend = cpu.status & 0x10 != 0
            var carry = false, overflow = false
            for _ in 0..<count {
                let outBit = left ? value & sign != 0 : value & 1 != 0
                let original = value
                switch kind {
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
                if kind != 3 { extend = outBit }
            }
            if count == 0 && kind == 2 { carry = extend }
            next.status &= kind == 3 || count == 0 ? 0xFFF0 : 0xFFE0
            if count != 0 && kind != 3 && extend { next.status |= 0x10 }
            if value == 0 { next.status |= 4 }
            if value & sign != 0 { next.status |= 8 }
            if overflow { next.status |= 2 }
            if carry { next.status |= 1 }
            try next.write(value, to: target, size: size, memory: &memory)
            next.programCounter = cursor
        default: preconditionFailure("Expected an integer instruction group in 32...38")
        }
    }
}
