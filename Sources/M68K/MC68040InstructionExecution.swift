// Manual: M68000PRM sections 4 and 6 (integer and supervisor instructions); MC68040UM section 8
//   (exception processing).

@usableFromInline enum MC68040InstructionExecution {
    /// `self` is the state before the instruction; `next` starts equal to it and receives the effects.
    @inlinable static func executeInstruction<Bus: M68KBus>(_ cpu: MC68040, into next: inout MC68040, memory: inout Bus,
                                                    fetched: Result<UInt16, any Error>? = nil) throws {
        var opcode = try fetched?.get() ?? memory.readAlignedWord(at: cpu.programCounter)
        // M68000PM BKPT (4-53): CPU-space acknowledgement supplies the instruction
        // word on 020/030. Extensions still come from the original instruction stream.
        // The 040 acknowledges too, but always takes the illegal-instruction exception.
        if opcode & 0xFFF8 == 0x4848 {
            let replacement = memory.acknowledgeBreakpoint(cpu.isMC68040Class ? 0 : UInt8(opcode & 7))
            if !cpu.isMC68040Class, let replacement {
                guard replacement & 0xFFF8 != 0x4848 else {
                    throw MC68040.ExecutionError.recursiveBreakpointNotImplemented
                }
                opcode = replacement
            }
        }
        let base = cpu.programCounter &+ 2
        var floatingBranchTaken = false
        next.programCounter = base
        next.instructionException = 0
        // One table load and an indexed jump: `decodeClass` holds the patterns, in the order
        // that decides between overlapping ones.
        var group = cpu.decoder.table[Int(opcode)]
        if group == 51 {
            // MC68060: instructions that may take an MC68060 exception instead of running.
            // While it behaves as an MC68040 (the default) none does: take the 68040's group
            // without the call.
            if cpu.mayRunCompiledBlocks { group = MC68040Decoding.Decoder.shared.table[Int(opcode)] } else {
            guard let decided = try next.mc68060Gate(opcode, instructionAddress: cpu.programCounter, memory: &memory) else {
                next.tracePending = cpu.traces(opcode, base: base, after: next)
                return
            }
            group = decided
            }
        }
        switch group {
        // Most frequent instructions first: guarded cases are tested in order, and none of
        // the cases below matches these opcodes, so the order does not change decoding.
        case 0:
            // MOVE / MOVEA, all addressing modes incl. 68020+ indexing (M68000PRM 4-116–4-120).
            let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
            let sourceMode = Int((opcode >> 3) & 7), sourceRegister = Int(opcode & 7)
            let destinationMode = Int((opcode >> 6) & 7), destinationRegister = Int((opcode >> 9) & 7)
            guard !(size == 1 && (sourceMode == 1 || destinationMode == 1)),
                  sourceMode != 7 || sourceRegister <= 4,
                  destinationMode != 7 || destinationRegister <= 1 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            var cursor = base
            let source = try next.operand(mode: sourceMode, register: sourceRegister, size: size,
                                          cursor: &cursor, opcode: opcode, memory: &memory)
            let value = try next.read(source, size: size, memory: &memory)
            // Source updates precede destination decoding, as on the MC68000.
            let destination = try next.operand(mode: destinationMode, register: destinationRegister, size: size,
                                               cursor: &cursor, opcode: opcode, memory: &memory)
            if destinationMode == 1 {
                next[address: destinationRegister] = size == 2 ? MC68040.signExtend(UInt16(value)) : value
            } else {
                try next.write(value, to: destination, size: size, memory: &memory)
                next.status &= 0xFFF0
                if value == 0 { next.status |= 4 }
                if value & (UInt32(1) << UInt32(size * 8 - 1)) != 0 { next.status |= 8 }
            }
            next.programCounter = cursor
        case 1:
            // DBcc Dn,<label>: low word counts down to -1 (M68000PRM).
            let displacement = MC68040.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = base &+ 2
            if !cpu.conditionHolds(Int((opcode >> 8) & 15)) {
                let register = Int(opcode & 7)
                let count = UInt16(truncatingIfNeeded: cpu[data: register]) &- 1
                next[data: register] = (cpu[data: register] & 0xFFFF_0000) | UInt32(count)
                if count != 0xFFFF { next.programCounter = base &+ displacement }
            }
        case 2:
            // ADDQ/SUBQ and Scc (M68000PRM); TRAPcc is group 43.
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let scc = opcode & 0x00C0 == 0x00C0
            let size = scc ? 1 : 1 << Int((opcode >> 6) & 3)
            guard mode != 7 || register <= 1, !(mode == 1 && (scc || size == 1)) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            if scc {
                try next.write(cpu.conditionHolds(Int((opcode >> 8) & 15)) ? 0xFF : 0, to: ea, size: 1, memory: &memory)
            } else {
                let quick = UInt32((opcode >> 9) & 7 == 0 ? 8 : (opcode >> 9) & 7)
                let subtract = opcode & 0x0100 != 0
                if mode == 1 {
                    next[address: register] = subtract ? next[address: register] &- quick : next[address: register] &+ quick
                } else {
                    let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                    let sign: UInt32 = size == 1 ? 0x80 : size == 2 ? 0x8000 : 0x8000_0000
                    let operand = try next.read(ea, size: size, memory: &memory)
                    let result = (subtract ? operand &- quick : operand &+ quick) & mask
                    let carry = subtract ? quick > operand : UInt64(operand) + UInt64(quick) > UInt64(mask)
                    let overflow = (subtract ? operand ^ quick : ~(operand ^ quick)) & (operand ^ result) & sign != 0
                    next.status &= 0xFFE0
                    if result == 0 { next.status |= 4 }
                    if result & sign != 0 { next.status |= 8 }
                    if overflow { next.status |= 2 }
                    if carry { next.status |= 0x11 }
                    try next.write(result, to: ea, size: size, memory: &memory)
                }
            }
            next.programCounter = cursor
        case 3:
            let value = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode))))
            next[data: Int((opcode >> 9) & 7)] = value
            next.status &= 0xFFF0
            if value == 0 { next.status |= 4 }
            if value & 0x8000_0000 != 0 { next.status |= 8 }
        case 4:
            let short = UInt8(truncatingIfNeeded: opcode)
            let displacement: UInt32
            if short == 0 {
                displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                next.programCounter = base &+ 2
            } else if short == 0xFF {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                displacement = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            } else {
                displacement = UInt32(bitPattern: Int32(Int8(bitPattern: short)))
            }
            let condition = Int((opcode >> 8) & 15)
            if condition == 1 {
                let stack = cpu[address: 7] &- 4
                try MC68040.writeOperandLong(next.programCounter, at: stack, memory: &memory)
                next[address: 7] = stack
            }
            if condition <= 1 || cpu.conditionHolds(condition) {
                next.programCounter = base &+ displacement
            }
        case 5: // RTS; data operands need not be aligned.
            next.programCounter = try MC68040.readOperandLong(at: cpu[address: 7], memory: &memory)
            next[address: 7] = cpu[address: 7] &+ 4
        case 6:
            try next.floatingPointInstruction(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 7:
            // FScc, FDBcc and FTRAPcc share an extension word holding the predicate.
            let predicate = try memory.readAlignedWord(at: base)
            guard predicate & 0xFFE0 == 0 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter) }
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            if mode == 1 {
                // FDBcc Dn,<label>: as DBcc, with the displacement counted from its own
                // address ("the address of the displacement word", M68000PRM, FDBcc).
                let displacement = MC68040.signExtend(try memory.readAlignedWord(at: base &+ 2))
                next.programCounter = base &+ 4
                if !(try next.floatingPointConditionHolds(Int(predicate))) {
                    let count = UInt16(truncatingIfNeeded: cpu[data: register]) &- 1
                    next[data: register] = (cpu[data: register] & 0xFFFF_0000) | UInt32(count)
                    if count != 0xFFFF { next.programCounter = base &+ 2 &+ displacement }
                }
            } else if mode == 7 && register >= 2 {
                // FTRAPcc with a word, a long or no operand: vector 7, as TRAPV.
                var cursor = base &+ 2
                for _ in 0..<(register == 2 ? 1 : register == 3 ? 2 : 0) {
                    _ = try memory.readAlignedWord(at: cursor)
                    cursor &+= 2
                }
                next.programCounter = cursor
                if try next.floatingPointConditionHolds(Int(predicate)) {
                    try next.enterFormat2Exception(vector: 7, savedPC: cursor, instructionAddress: cpu.programCounter, memory: &memory)
                }
            } else {
                // FScc <ea>: the byte becomes all ones when the predicate holds.
                var cursor = base &+ 2
                let target = try next.operand(mode: mode, register: register, size: 1,
                                              cursor: &cursor, opcode: opcode, memory: &memory)
                let holds = try next.floatingPointConditionHolds(Int(predicate))
                try next.write(holds ? 0xFF : 0, to: target, size: 1, memory: &memory)
                next.programCounter = cursor
            }
        case 8:
            // FBcc with a word or long displacement from the extension word's address.
            let displacement: UInt32
            if opcode & 0x40 == 0 {
                displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                next.programCounter = base &+ 2
            } else {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                displacement = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            }
            floatingBranchTaken = try next.floatingPointConditionHolds(Int(opcode & 0x1F))
            if floatingBranchTaken { next.programCounter = base &+ displacement }
        case 9:
            if cpu.model == .mc68060 {
                try next.mc68060SaveRestore(opcode, instructionAddress: cpu.programCounter, memory: &memory)
                break
            }
            // MC68040UM 9.7.1: four-byte null/idle frames, supervisor only.
            let restore = opcode & 0x40 != 0
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let valid = mode == 2 || mode == 5 || mode == 6
                || mode == (restore ? 3 : 4) || (mode == 7 && register <= (restore ? 3 : 1))
            guard valid else { throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter) }
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            var cursor = base
            guard case .memory(let address) = try next.operand(mode: mode, register: register, size: 4,
                                                                cursor: &cursor, opcode: opcode, memory: &memory) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            if restore {
                let header = try MC68040.readOperandLong(at: address, memory: &memory)
                switch header >> 16 {
                case _ where header >> 24 == 0: // Null-frame size byte is undefined (MC68040UM Fig. 9-10b).
                    next.fpRegisters = MC68040.FPRegisterFile()
                    next.floatingPointControl = 0
                    next.floatingPointStatus = 0
                    next.floatingPointInstructionAddress = 0
                    next.floatingPointNull = true
                case 0x4100:
                    next.floatingPointNull = false
                case 0x4130, 0x4160:
                    // Pending-operation frames need exception/pipeline emulation, not an idle restore.
                    throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
                default:
                    next = cpu
                    try next.enterShortException(vector: 14, savedPC: cpu.programCounter, memory: &memory)
                    next.tracePending = cpu.traces(opcode, base: base, after: next)
                    return
                }
            } else {
                try MC68040.writeOperandLong(cpu.floatingPointNull ? 0 : 0x4100_0000, at: address, memory: &memory)
            }
            next.programCounter = cursor
        case 10: break // NOP
        case 11:
            // PTESTW/PTESTR (An) (MC68040UM 3.5): translate using DFC and set MMUSR.
            // Sets R and the physical page on success, B on a fault; T/S/U/M/W detail is minimal.
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            let logical = cpu[address: Int(opcode & 7)]
            let write = opcode & 0x20 == 0
            let supervisor = cpu.destinationFunctionCode & 4 != 0
            var result = memory.ptest(logical, write: write, supervisor: supervisor) ?? ((logical & 0xFFFF_F000) | 1)
            if cpu.translationControl & 0x8000 == 0 && result & 2 == 0 { result = (logical & 0xFFFF_F000) | 1 }
            next.mmuStatusRegister = result
        case 12:
            // PFLUSHN/PFLUSH/PFLUSHAN/PFLUSHA (MC68040UM 3.4.1): privileged; this core has no
            // architectural ATC; the host translation cache is simply flushed.
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
            } else {
                next.translationCache.cache.flush()
            }
        case 13:
            // MOVEP Dx,(d16,Ay) / (d16,Ay),Dx: alternate bytes, high byte first (M68000PRM 4-133).
            let dx = Int((opcode >> 9) & 7), ay = Int(opcode & 7)
            let opmode = (opcode >> 6) & 7
            let count = opmode & 1 != 0 ? 4 : 2
            let address = cpu[address: ay] &+ MC68040.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = base &+ 2
            if opmode >= 6 {
                let value = cpu[data: dx]
                for index in 0..<count {
                    try memory.writeByte(UInt8(truncatingIfNeeded: value >> UInt32((count - 1 - index) * 8)), at: address &+ UInt32(index * 2))
                }
            } else {
                var value: UInt32 = 0
                for index in 0..<count { value = value << 8 | UInt32(try memory.readByte(at: address &+ UInt32(index * 2))) }
                next[data: dx] = count == 4 ? value : (cpu[data: dx] & 0xFFFF_0000) | value
            }
        case 14:
            // MOVE16 (MC68040UM 9-?; M68000PRM 4-144): 16-byte aligned line copy.
            // Low four address bits are ignored; postincrement adds 16.
            let source: UInt32, destination: UInt32
            if opcode & 0xFFF8 == 0xF620 {
                let word = try memory.readAlignedWord(at: base)
                guard word & 0x8FFF == 0x8000 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter) }
                let ax = Int(opcode & 7), ay = Int((word >> 12) & 7)
                source = cpu[address: ax]
                destination = cpu[address: ay]
                next[address: ax] = source &+ 16
                next[address: ay] = (ax == ay ? source : destination) &+ 16
                next.programCounter = base &+ 2
            } else if opcode < 0xF620 {
                let ay = Int(opcode & 7)
                let absolute = try MC68040.fetchLong(at: base, memory: &memory)
                next.programCounter = base &+ 4
                let mode = (opcode >> 3) & 3
                let register = cpu[address: ay]
                (source, destination) = mode & 1 == 0 ? (register, absolute) : (absolute, register)
                if mode & 2 == 0 { next[address: ay] = register &+ 16 }
            } else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            let sourceLine = source & ~15, destinationLine = destination & ~15
            let first = try memory.longRead(at: sourceLine)
            let second = try memory.longRead(at: sourceLine &+ 4)
            let third = try memory.longRead(at: sourceLine &+ 8)
            let fourth = try memory.longRead(at: sourceLine &+ 12)
            try memory.writeLong(first, at: destinationLine)
            try memory.writeLong(second, at: destinationLine &+ 4)
            try memory.writeLong(third, at: destinationLine &+ 8)
            try memory.writeLong(fourth, at: destinationLine &+ 12)
        case 15: // ILLEGAL, and BKPT without replacement (or any BKPT on 68040)
            try next.enterShortException(vector: 4, savedPC: cpu.programCounter, memory: &memory)
        case 16: // Line 1010 emulator: Macintosh toolbox traps (vector 10).
            try next.enterShortException(vector: 10, savedPC: cpu.programCounter, memory: &memory)
        case 17: // STOP #imm (privileged)
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            let value = try memory.readAlignedWord(at: base)
            next.programCounter = base &+ 2
            next.statusRegister = value
            next.stopped = true
        case 18: // RTD #d16
            let displacement = MC68040.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = try MC68040.readOperandLong(at: cpu[address: 7], memory: &memory)
            next[address: 7] = cpu[address: 7] &+ 4 &+ displacement
        case 19: // TRAPV
            if cpu.status & 2 != 0 {
                try next.enterFormat2Exception(vector: 7, savedPC: base, instructionAddress: cpu.programCounter, memory: &memory)
            }
        case 20: // RTR
            let stack = cpu[address: 7]
            let condition = try MC68040.readOperandWord(at: stack, memory: &memory)
            next.programCounter = try MC68040.readOperandLong(at: stack &+ 2, memory: &memory)
            next[address: 7] = stack &+ 6
            next.status = (cpu.status & 0xFF00) | (condition & 0x1F)
        case 21:
            // MOVE from SR (privileged), MOVE from/to CCR, TAS and NBCD (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let kind = opcode & 0xFFC0
            guard mode != 7 || register <= (kind == 0x44C0 ? 4 : 1) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            if kind == 0x40C0 && cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            var cursor = base
            let size = kind == 0x4AC0 || kind == 0x4800 ? 1 : 2
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            switch kind {
            case 0x40C0: try next.write(UInt32(cpu.status), to: ea, size: 2, memory: &memory)
            case 0x42C0: try next.write(UInt32(cpu.status & 0x1F), to: ea, size: 2, memory: &memory)
            case 0x44C0:
                let value = try next.read(ea, size: 2, memory: &memory)
                next.status = (next.status & 0xFF00) | UInt16(value & 0x1F)
            case 0x4AC0:
                let value = try next.read(ea, size: 1, memory: &memory)
                next.setLogicFlags(value, mask: 0xFF)
                try next.write(value | 0x80, to: ea, size: 1, memory: &memory)
            default:
                let value = try next.read(ea, size: 1, memory: &memory)
                let result = next.decimal(0, value, subtract: true)
                try next.write(result, to: ea, size: 1, memory: &memory)
            }
            next.programCounter = cursor
        case 22:
            // CHK.W / CHK.L <ea>,Dn: format $2 frame, vector 6 (M68000PRM 4-69).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 7 || register <= 4 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter) }
            let long = opcode & 0x0080 == 0
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: long ? 4 : 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let raw = try next.read(ea, size: long ? 4 : 2, memory: &memory)
            let dn = next[data: Int((opcode >> 9) & 7)]
            let bound = long ? Int64(Int32(bitPattern: raw)) : Int64(Int16(bitPattern: UInt16(raw)))
            let value = long ? Int64(Int32(bitPattern: dn)) : Int64(Int16(bitPattern: UInt16(truncatingIfNeeded: dn)))
            next.programCounter = cursor
            if value < 0 || value > bound {
                next.status = (next.status & ~8) | (value < 0 ? 8 : 0)
                try next.enterFormat2Exception(vector: 6, savedPC: cursor, instructionAddress: cpu.programCounter, memory: &memory)
            }
        case 23:
            // EXG Dx,Dy / Ax,Ay / Dx,Ay.
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            switch opcode & 0x01F8 {
            case 0x0140: (next[data: x], next[data: y]) = (cpu[data: y], cpu[data: x])
            case 0x0148: (next[address: x], next[address: y]) = (cpu[address: y], cpu[address: x])
            default: (next[data: x], next[address: y]) = (cpu[address: y], cpu[data: x])
            }
        case 24:
            // ADDX/SUBX Dy,Dx or -(Ay),-(Ax); CMPM (Ay)+,(Ax)+.
            let size = 1 << Int((opcode >> 6) & 3)
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            var cursor = base
            if opcode & 0xF000 == 0xB000 {
                let source = try next.operand(mode: 3, register: y, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let s = try next.read(source, size: size, memory: &memory)
                let destination = try next.operand(mode: 3, register: x, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let d = try next.read(destination, size: size, memory: &memory)
                next.setArithmeticFlags(d, s, (d &- s) & mask, mask: mask, subtract: true, compare: true)
                break
            }
            let memoryForm = opcode & 8 != 0
            let source = try next.operand(mode: memoryForm ? 4 : 0, register: y, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let s = try next.read(source, size: size, memory: &memory)
            let destination = try next.operand(mode: memoryForm ? 4 : 0, register: x, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let d = try next.read(destination, size: size, memory: &memory)
            let extend: UInt32 = cpu.status & 0x10 != 0 ? 1 : 0
            let subtract = opcode & 0xF000 == 0x9000
            let result = (subtract ? d &- s &- extend : d &+ s &+ extend) & mask
            let sign = (mask >> 1) &+ 1
            let carry = subtract ? UInt64(s) + UInt64(extend) > UInt64(d) : UInt64(d) + UInt64(s) + UInt64(extend) > UInt64(mask)
            let overflow = (subtract ? d ^ s : ~(d ^ s)) & (d ^ result) & sign != 0
            let zero = next.status & 4
            next.status &= 0xFFE0
            if result == 0 { next.status |= zero }
            if result & sign != 0 { next.status |= 8 }
            if overflow { next.status |= 2 }
            if carry { next.status |= 0x11 }
            try next.write(result, to: destination, size: size, memory: &memory)
        case 25:
            // ABCD / SBCD Dy,Dx or -(Ay),-(Ax).
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            var cursor = base
            let memoryForm = opcode & 8 != 0
            let source = try next.operand(mode: memoryForm ? 4 : 0, register: y, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
            let s = try next.read(source, size: 1, memory: &memory)
            let destination = try next.operand(mode: memoryForm ? 4 : 0, register: x, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
            let d = try next.read(destination, size: 1, memory: &memory)
            let result = next.decimal(d, s, subtract: opcode & 0xF000 == 0x8000)
            try next.write(result, to: destination, size: 1, memory: &memory)
        case 26:
            // Non-indexed control modes (M68000PRM 2.2 and JMP/JSR/LEA).
            // Resolve before changing A7, including JSR (A7) and LEA (A7),A7.
            let mode = (opcode >> 3) & 7
            let register = Int(opcode & 7)
            let target: UInt32
            if mode == 2 {
                target = cpu[address: register]
            } else if mode == 5 || (mode == 7 && (register == 0 || register == 2)) {
                let extensionWord = try memory.readAlignedWord(at: base)
                let displacement = UInt32(bitPattern: Int32(Int16(bitPattern: extensionWord)))
                let origin: UInt32 = mode == 5 ? cpu[address: register] : register == 2 ? base : 0
                target = origin &+ displacement
                next.programCounter = base &+ 2
            } else if mode == 7 && register == 1 {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                target = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            } else if mode == 6 || (mode == 7 && register == 3) {
                // (d8,An,Xn)/(d8,PC,Xn) brief and full 68020+ formats, including memory indirection.
                var cursor = base
                target = try cpu.indexedAddress(base: mode == 6 ? cpu[address: register] : base, cursor: &cursor,
                                            opcode: opcode, memory: &memory)
                next.programCounter = cursor
            } else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            if opcode & 0xF1C0 == 0x41C0 {
                next[address: Int((opcode >> 9) & 7)] = target
            } else {
                if opcode & 0xFFC0 == 0x4E80 {
                    let stack = cpu[address: 7] &- 4
                    try MC68040.writeOperandLong(next.programCounter, at: stack, memory: &memory)
                    next[address: 7] = stack
                }
                next.programCounter = target
            }
        case 27:
            // MOVE <ea>,SR: any data addressing mode (M68000PRM 6-19–6-20).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 1, mode != 7 || register <= 4 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let value = UInt16(try next.read(ea, size: 2, memory: &memory))
            next.programCounter = cursor
            // Commit source A7 updates to its original bank before changing S/M.
            next.statusRegister = value
        case 28:
            try next.enterShortException(vector: 32 + (opcode & 15), savedPC: base, memory: &memory)
        case 29:
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
            } else if opcode == 0x4E70 {
                memory.resetDevices()
            } else if opcode == 0x4E73 {
                if cpu.model == .mc68060 {
                    try next.mc68060ReturnFromException(instructionAddress: cpu.programCounter, memory: &memory)
                    break
                }
                if cpu.model != .mc68040 {
                    try next.returnFromException(instructionAddress: cpu.programCounter, memory: &memory)
                    break
                }
                while true {
                    let stack = next[address: 7]
                    let restoredStatus = try MC68040.readOperandWord(at: stack, memory: &memory)
                    let restoredPC = try MC68040.readOperandLong(at: stack &+ 2, memory: &memory)
                    let format = try MC68040.readOperandWord(at: stack &+ 6, memory: &memory) >> 12
                    // Format 0 and 1 (four-word), 2 and 3 (six-word) frames (MC68040UM 8.4).
                    // Format $7 (access error) restarts the faulted instruction; write-backs are not replayed.
                    guard format <= 3 || format == 7 else {
                        // MC68040UM 8.2.7: preserve the invalid frame and save the RTE PC.
                        try next.enterShortException(vector: 14, savedPC: cpu.programCounter, memory: &memory)
                        break
                    }
                    next[address: 7] = stack &+ (format <= 1 ? 8 : format == 7 ? 60 : 12)
                    next.statusRegister = restoredStatus
                    // A throwaway frame gives only SR; the frame proper is on the stack it selects.
                    if format != 1 {
                        next.programCounter = restoredPC
                        break
                    }
                }
            } else {
                let register = Int(opcode & 7)
                if opcode & 8 == 0 { next.userStackPointer = cpu[address: register] }
                else { next[address: register] = cpu.userStackPointer }
            }
        case 30:
            // MOVEC subset: CACR, TC, TTRs and the existing stack/vector registers.
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
                break
            }
            if cpu.model == .mc68060 {
                try next.mc68060MoveControl(opcode, instructionAddress: cpu.programCounter, memory: &memory)
                break
            }
            if cpu.model != .mc68040 {
                try next.moveControl(opcode, instructionAddress: cpu.programCounter, memory: &memory)
                break
            }
            let extensionWord = try memory.readAlignedWord(at: base)
            let control = extensionWord & 0x0FFF
            let register = Int((extensionWord >> 12) & 7)
            let addressRegister = extensionWord & 0x8000 != 0
            let value: UInt32
            switch control {
            case 0x002: value = cpu.cacheControlRegister
            case 0x003: value = cpu.translationControlRegister
            case 0x004: value = cpu.instructionTransparentTranslationRegister0
            case 0x005: value = cpu.instructionTransparentTranslationRegister1
            case 0x006: value = cpu.dataTransparentTranslationRegister0
            case 0x007: value = cpu.dataTransparentTranslationRegister1
            case 0x800: value = cpu.userStackPointer
            case 0x000: value = cpu.sourceFunctionCode
            case 0x001: value = cpu.destinationFunctionCode
            case 0x805: value = cpu.mmuStatusRegister
            case 0x806: value = cpu.userRootPointer
            case 0x807: value = cpu.supervisorRootPointer
            case 0x801: value = cpu.vectorBaseRegister
            case 0x803: value = cpu.masterStackPointer
            case 0x804: value = cpu.interruptStackPointer
            default:
                throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
            }
            if opcode == 0x4E7A {
                if addressRegister { next[address: register] = value }
                else { next[data: register] = value }
            } else {
                let source = addressRegister ? cpu[address: register] : cpu[data: register]
                switch control {
                case 0x002: next.cacheControlRegister = source
                case 0x003: next.translationControlRegister = source
                case 0x004: next.instructionTransparentTranslationRegister0 = source
                case 0x005: next.instructionTransparentTranslationRegister1 = source
                case 0x006: next.dataTransparentTranslationRegister0 = source
                case 0x007: next.dataTransparentTranslationRegister1 = source
                case 0x800: next.userStackPointer = source
                case 0x000: next.sourceFunctionCode = source
                case 0x001: next.destinationFunctionCode = source
                case 0x805: next.mmuStatusRegister = source
                case 0x806: next.userRootPointer = source
                case 0x807: next.supervisorRootPointer = source
                case 0x801: next.vectorBaseRegister = source
                case 0x803: next.masterStackPointer = source
                default: next.interruptStackPointer = source
                }
            }
            next.programCounter = base &+ 2
        case 31:
            // CINV/CPUSH, all cache selections and line/page/all scopes (M68000PRM 6-3–6-9).
            // This functional core has no cached lines or deferred writes: all accesses
            // go directly to the bus, so no data transfer or invalidation is needed.
            // Do not dereference An: it identifies a physical cache tag, not an operand.
            if cpu.status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: cpu.programCounter, memory: &memory)
            }
        case 32...38:
            try MC68040IntegerInstructions.execute(cpu, opcode: opcode, group: group,
                                                  base: base, into: &next, memory: &memory)
        case 40: // Line 1111 emulator: no coprocessor answers (vector 11). MC68020/MC68030 only.
            try next.enterShortException(vector: 11, savedPC: cpu.programCounter, memory: &memory)
        case 41:
            try next.coprocessorSaveRestore(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 42:
            try next.memoryManagementInstruction(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 43:
            // TRAPcc with no operand, a word or a long (M68000PRM): vector 7, format $2 frame.
            var cursor = base
            for _ in 0..<(opcode & 7 == 2 ? 1 : opcode & 7 == 3 ? 2 : 0) {
                _ = try memory.readAlignedWord(at: cursor)
                cursor &+= 2
            }
            next.programCounter = cursor
            if cpu.conditionHolds(Int((opcode >> 8) & 15)) {
                try next.enterFormat2Exception(vector: 7, savedPC: cursor, instructionAddress: cpu.programCounter, memory: &memory)
            }
        case 44:
            try next.packUnpack(opcode, memory: &memory)
        case 45:
            try next.compareBounds(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 46:
            try next.compareAndSwap(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 47:
            try next.moveSpace(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 48:
            try next.moduleCallReturn(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 49:
            try next.mc68060LoadPhysicalAddress(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        case 50:
            try next.mc68060LowPowerStop(opcode, instructionAddress: cpu.programCounter, memory: &memory)
        default:
            throw CPUError.unsupportedInstruction(opcode: opcode, address: cpu.programCounter)
        }
        next.tracePending = cpu.traces(opcode, base: base, after: next, floatingBranchTaken: floatingBranchTaken)
    }

}
