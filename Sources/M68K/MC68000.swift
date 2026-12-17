// Manual: MC68000UM section 6 (exception processing) and section 8 (instruction execution times,
//   tables 8-1 to 8-14); M68000PRM sections 1 and 2 (programming model, addressing modes).

public enum CPUError: Error, Equatable {
    case unsupportedInstruction(opcode: UInt16, address: UInt32)
    /// A word or long access to an odd address (24-bit), thrown instead of taking the
    /// exception when `stopsOnAddressError` is set or while an exception frame is written.
    case addressError(address: UInt32, isWrite: Bool)
}

/// Functional MC68000. It knows nothing about the machine around it: every memory access goes
/// through the `M68KBus` passed to each call, and the machine presents interrupts with
/// `interrupt(level:memory:)`. `step` returns the time each instruction takes in CPU clocks,
/// from tables 8-1 to 8-14 of the MC68000 User's Manual (MC68000UM); where both
/// SingleStepTests sets have another figure than the printed table, a comment says so. The
/// bus cycles inside an instruction and the prefetch queue are not modelled.
///
/// The members are `@inlinable` so that a client module compiles the generic code
/// specialized for its own bus type.
public struct MC68000: Equatable, Sendable {
    /// Eight 32-bit registers stored inside the CPU value itself, so that copying the CPU
    /// (every instruction works on a copy and commits it on success) is a plain memory copy
    /// with no allocation or reference counting.
    @usableFromInline struct Registers: Equatable, Sendable {
        /// A vector rather than eight fields: indexing it compiles to one load or store,
        /// where indexing fields through a raw pointer copied the struct first.
        @usableFromInline var storage = SIMD8<UInt32>()

        @inlinable init() {}

        @inlinable subscript(index: Int) -> UInt32 {
            @inline(__always) get {
                precondition((0..<8).contains(index))
                return storage[index & 7]
            }
            @inline(__always) set {
                precondition((0..<8).contains(index))
                storage[index & 7] = newValue
            }
        }
    }

    @usableFromInline var dataRegisters = Registers()
    /// A0–A6; A7 is `userStackPointer` or `supervisorStackPointer` (the eighth slot is unused).
    @usableFromInline var addressRegisters = Registers()
    @usableFromInline var status: UInt16 = 0x2700
    public var programCounter: UInt32 = 0
    public var userStackPointer: UInt32 = 0
    public var supervisorStackPointer: UInt32 = 0
    /// Set by STOP; the CPU executes nothing until an accepted interrupt clears it.
    @inlinable public var isStopped: Bool { stopped }
    /// The opcode after a RESET instruction, fetched before the devices were reset, as the
    /// 68000's prefetch does. Software relies on it when the reset changes the memory map
    /// under the running code (`RESET` followed by a one-word `JMP (An)`).
    @usableFromInline var prefetchedOpcode: UInt16?
    @usableFromInline var stopped = false
    /// CPU clocks of the instruction in progress. `step` returns the sum and clears it, so
    /// it is 0 whenever a caller can see the CPU and never takes part in a comparison.
    @usableFromInline var clocks = 0
    /// CPU clocks from accepting an interrupt to the first instruction of its handler.
    public static let interruptClocks = 44
    /// When false (hardware behaviour), unassigned opcodes and invalid addressing modes take the
    /// illegal-instruction exception (vector 4, stacked PC = the opcode's address). When true,
    /// `step` throws `CPUError.unsupportedInstruction` instead, for decoder diagnostics.
    public var stopsOnIllegalInstruction = false
    /// When false (hardware behaviour), a word/long access to an odd address takes the address
    /// error exception (vector 3, 14-byte group 0 frame). When true, `step` throws
    /// `CPUError.addressError` instead. Either way the bus never sees the access.
    public var stopsOnAddressError = false
    /// When false (hardware behaviour), an error the bus throws that conforms to
    /// `M68KAccessFault` (the machine asserting /BERR) takes the bus error exception (vector 2,
    /// 14-byte group 0 frame). When true, `step` rethrows it. Other bus errors are always rethrown.
    public var stopsOnBusError = false
    /// When false (hardware behaviour), an instruction started with SR's T bit set is followed
    /// by the trace exception. When true, `step` ends with the instruction, as the
    /// SingleStepTests sets record it.
    public var stopsBeforeTrace = false

    /// Deterministic host initialization, not a claim about hardware power-on register values.
    @inlinable public init() {}

    /// Host/debugger access. Only the MC68000's implemented status bits are retained.
    @inlinable public var statusRegister: UInt16 {
        get { status }
        set { status = newValue & 0xA71F }
    }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { dataRegisters[index] }
        set { dataRegisters[index] = newValue }
    }

    /// A7 selects SSP or USP according to the status register's supervisor bit.
    @inlinable public subscript(address index: Int) -> UInt32 {
        get {
            precondition((0..<8).contains(index))
            if index == 7 {
                return status & 0x2000 != 0 ? supervisorStackPointer : userStackPointer
            }
            return addressRegisters[index]
        }
        set {
            precondition((0..<8).contains(index))
            if index == 7 {
                if status & 0x2000 != 0 { supervisorStackPointer = newValue }
                else { userStackPointer = newValue }
            } else {
                addressRegisters[index] = newValue
            }
        }
    }

    /// External machine reset, not the RESET opcode: loads SSP from address 0 and PC from
    /// address 4. General registers and CCR are retained. The machine resets its own devices.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws {
        let stackPointer = try memory.readAlignedLong(at: 0)
        let entry = try memory.readAlignedLong(at: 4)
        status = (status & 0x001F) | 0x2700
        prefetchedOpcode = nil
        supervisorStackPointer = stackPointer
        programCounter = entry
    }

    /// Executes one supported instruction and returns the CPU clocks it took (0 while the
    /// CPU is stopped). PC is the next instruction address on success.
    /// On failure CPU registers remain unchanged; earlier bus writes are not rolled back.
    /// Errors are host diagnostics, not hardware exception processing.
    /// Group 1/2 exceptions (TRAP, privilege violation, divide by zero, illegal, line A/F)
    /// are processed by pushing PC and SR on the supervisor stack and jumping through the
    /// vector table. A bus error (`M68KAccessFault`) takes vector 2 with the registers as they
    /// were before the instruction; a real 68000 has by then made part of the instruction's
    /// changes, which is why its handlers do not return to the instruction either.
    /// Trace: when SR's T bit is set as an instruction starts, the trace exception (vector 9)
    /// follows it, with the next instruction's address stacked. It also follows TRAP, TRAPV,
    /// CHK and a division by zero (stacking their handler's address), and ends STOP; it does
    /// not follow an illegal instruction, line A/F, a privilege violation or an address error.
    @discardableResult
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws -> Int {
        guard !isStopped else { return 0 }
        let prefetched = prefetchedOpcode
        prefetchedOpcode = nil
        let instructionAddress = programCounter
        var traced = status & 0x8000 != 0 && !stopsBeforeTrace
        do {
            do {
                try execute(prefetched: prefetched, memory: &memory)
                // A jump to an odd address faults at once: the 68000 fetches the first word
                // at the target before the instruction ends, with the jump still in IR.
                if programCounter & 1 != 0, instructionAddress & 1 == 0, !stopsOnAddressError {
                    let opcode = try prefetched ?? memory.readAlignedWord(at: instructionAddress)
                    // A branch (Bcc, BRA, BSR) stacks its own address + 2 instead of the target;
                    // Rob Northen's Copylock sums its code up to that address.
                    try enterAddressError(accessAddress: programCounter, write: false, instruction: opcode,
                                          stackedPC: opcode & 0xF000 == 0x6000 ? instructionAddress &+ 2 : nil, memory: &memory)
                    clocks += 50
                    traced = false
                }
            } catch let trap as Trap {
                if let registers = trap.registers { self = registers }
                if let condition = trap.condition { status = (status & 0xFF00) | condition }
                try enterException(vector: trap.vector, returnAddress: trap.returnAddress, memory: &memory)
                // CHK 40, division by zero 38, the others (illegal, privilege, TRAP, TRAPV,
                // line A and F) 34; `registers` brought the operand's time with them.
                clocks += trap.vector == 6 ? 40 : trap.vector == 5 ? 38 : 34
                traced = traced && (5...7 ~= trap.vector || 32...47 ~= trap.vector)
            } catch CPUError.unsupportedInstruction(_, let address) where !stopsOnIllegalInstruction {
                try enterException(vector: 4, returnAddress: address, memory: &memory)
                clocks += 34
                traced = false
            } catch CPUError.addressError(let address, let isWrite) where !stopsOnAddressError {
                try enterAddressError(accessAddress: address, write: isWrite, memory: &memory)
                clocks += 50
                traced = false
            } catch let fault as any M68KAccessFault where !stopsOnBusError {
                clocks = 0
                try enterAddressError(accessAddress: fault.faultAddress, write: fault.faultIsWrite, vector: 2, memory: &memory)
                clocks += 50
                traced = false
            }
            if traced {
                stopped = false
                prefetchedOpcode = nil
                try enterException(vector: 9, returnAddress: programCounter, memory: &memory)
                clocks += 34
            }
        } catch {
            clocks = 0
            prefetchedOpcode = prefetched
            throw error
        }
        let used = clocks
        clocks = 0
        return used
    }

    /// Group 0 frame (MC68000UM 6.3.9.1), from SSP upwards: special status word (R/W bit 4,
    /// I/N bit 3 = 0, function code bits 0–2; the undocumented upper bits are those of the
    /// instruction register), access address (all 32 bits), instruction register, SR, PC.
    /// `instruction` is the opcode of a jump whose target is odd; for a fetch at an odd PC
    /// that no instruction led to, the instruction register is stacked as 0. The stacked PC is
    /// the faulting address for an odd opcode fetch, else the instruction address + 2 (real
    /// hardware stacks a value 2–10 bytes past it). A fault while writing this frame (odd SSP)
    /// would halt a real 68000; here `CPUError.addressError` is thrown. `stackedPC`, if given,
    /// replaces the stacked PC. A bus error (`vector` 2) has the same frame.
    @inlinable mutating func enterAddressError<Bus: M68KBus>(accessAddress: UInt32, write: Bool,
                                            instruction: UInt16? = nil, stackedPC: UInt32? = nil,
                                            vector: UInt32 = 3, memory: inout Bus) throws {
        let fetch = !write && accessAddress == programCounter
        let opcode = try instruction ?? (fetch ? 0 : memory.readAlignedWord(at: programCounter))
        let supervisor: UInt16 = status & 0x2000 != 0 ? 4 : 0
        let special = (opcode & 0xFFE0) | (write ? 0 : 0x10) | supervisor | (fetch ? 2 : 1)
        var next = self
        next.status = (status | 0x2000) & 0x7FFF
        let stackPointer = next.supervisorStackPointer &- 14
        try memory.writeAlignedLong(stackedPC ?? (fetch ? programCounter : programCounter &+ 2), at: stackPointer &+ 10)
        try memory.writeAlignedWord(status, at: stackPointer &+ 8)
        try memory.writeAlignedWord(opcode, at: stackPointer &+ 6)
        try memory.writeAlignedLong(accessAddress, at: stackPointer &+ 2)
        try memory.writeAlignedWord(special, at: stackPointer)
        next.supervisorStackPointer = stackPointer
        next.programCounter = try memory.readAlignedLong(at: vector * 4)
        self = next
    }

    /// Presents an interrupt at `level` (1–7). It is accepted when the level is 7 or above the
    /// SR interrupt mask: SR and PC are stacked, the mask is raised to `level`, STOP is ended
    /// and execution continues at the vector. Returns whether accepted. `vector` is the number
    /// the interrupting device puts on the bus in the acknowledge cycle; nil is an autovector
    /// (/VPA: 24 + level). A machine whose acknowledge cycle ends in a bus error passes 24, the
    /// spurious interrupt, and one whose device has no vector programmed gets 15 from it.
    /// Level 7 is treated as level-sensitive here; real hardware makes it edge-triggered.
    @discardableResult
    @inlinable public mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8? = nil, memory: inout Bus) throws -> Bool {
        guard (1...7).contains(level), level == 7 || level > Int((status >> 8) & 7) else { return false }
        var next = self
        next.stopped = false
        next.prefetchedOpcode = nil
        try next.enterException(vector: vector.map(Int.init) ?? 24 + level, returnAddress: programCounter, memory: &memory)
        next.status = (next.status & 0xF8FF) | UInt16(level) << 8
        self = next
        return true
    }

    /// Pending exception raised by an instruction. CPU state is as before the instruction
    /// when it is thrown, with two exceptions: `condition`, if given, replaces the CCR before
    /// stacking (CHK sets N, a division by zero clears N, Z, V and C), and `registers`, if
    /// given, are the registers after the operand was fetched (CHK and the divisions trap
    /// after `(An)+` or `-(An)` has changed An).
    @usableFromInline struct Trap: Error {
        @usableFromInline let vector: Int
        @usableFromInline let returnAddress: UInt32
        @usableFromInline var condition: UInt16?
        @usableFromInline var registers: MC68000?

        @inlinable init(vector: Int, returnAddress: UInt32, condition: UInt16? = nil, registers: MC68000? = nil) {
            self.vector = vector
            self.returnAddress = returnAddress
            self.condition = condition
            self.registers = registers
        }
    }

    /// 68000 short exception frame: SR at SSP, return PC at SSP+2. Enters supervisor, clears trace.
    @inlinable mutating func enterException<Bus: M68KBus>(vector: Int, returnAddress: UInt32,
                                         memory: inout Bus) throws {
        var next = self
        next.status = (status | 0x2000) & 0x7FFF
        let stackPointer = next.supervisorStackPointer &- 6
        try memory.writeAlignedLong(returnAddress, at: stackPointer &+ 2)
        try memory.writeAlignedWord(status, at: stackPointer)
        next.supervisorStackPointer = stackPointer
        next.programCounter = try memory.readAlignedLong(at: UInt32(vector * 4))
        self = next
    }

    @inlinable static func sizeMask(_ size: Int) -> UInt32 {
        size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
    }

    @inlinable static func isDataAlterable(_ mode: Int, _ register: Int) -> Bool {
        mode != 1 && (mode != 7 || register <= 1)
    }

    @inlinable static func isMemoryAlterable(_ mode: Int, _ register: Int) -> Bool {
        mode >= 2 && (mode != 7 || register <= 1)
    }

    @inlinable static func isDataAddressing(_ mode: Int, _ register: Int) -> Bool {
        mode != 1 && (mode != 7 || register <= 4)
    }

    @inlinable static func isControl(_ mode: Int, _ register: Int) -> Bool {
        mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3)
    }

    /// Clocks to calculate an effective address and fetch its operand (MC68000UM table 8-1):
    /// one bus cycle of 4 clocks per extension word and per operand word, plus 2 for the
    /// decrement of `-(An)` and for the index of `d8(An,Xn)`. Register operands take none.
    @inlinable static func operandClocks(_ mode: Int, _ register: Int, size: Int) -> Int {
        let clocks: Int
        switch mode {
        case 0, 1: return 0
        case 2, 3: clocks = 4
        case 4: clocks = 6
        case 5: clocks = 8
        case 6: clocks = 10
        default: clocks = register == 0 || register == 2 ? 8 : register == 1 ? 12 : register == 3 ? 10 : 4
        }
        return size == 4 ? clocks + 4 : clocks
    }

    /// Clocks of LEA for a control addressing mode (table 8-10); PEA takes 8 more, and MOVEM's
    /// and JMP's times are derived in place.
    @inlinable static func controlClocks(_ mode: Int, _ register: Int) -> Int {
        switch mode {
        case 2: return 4
        case 5: return 8
        case 6: return 12
        default: return register == 1 || register == 3 ? 12 : 8
        }
    }

    /// N and Z from the result, V and C cleared, X unchanged.
    @inlinable mutating func setLogicFlags(_ value: UInt32, size: Int) {
        status &= 0xFFF0
        if value & Self.sizeMask(size) == 0 { status |= 0x04 }
        if value & (UInt32(1) << (size * 8 - 1)) != 0 { status |= 0x08 }
    }

    /// Add or subtract with XNZVC flags. With `extend`, X is added/subtracted too and Z is
    /// only cleared (never set), as for ADDX/SUBX/NEGX.
    @inlinable mutating func addSub(_ destination: UInt32, _ source: UInt32, size: Int,
                                 subtract: Bool, extend: Bool = false) -> UInt32 {
        let mask = Self.sizeMask(size)
        let sign = UInt32(1) << (size * 8 - 1)
        let d = destination & mask, s = source & mask
        let x: UInt64 = extend && status & 0x10 != 0 ? 1 : 0
        let wide = subtract ? UInt64(d) &- UInt64(s) &- x : UInt64(d) + UInt64(s) + x
        let result = UInt32(truncatingIfNeeded: wide) & mask
        let carry = subtract ? UInt64(s) + x > UInt64(d) : wide > UInt64(mask)
        let overflow = subtract
            ? (s ^ d) & (d ^ result) & sign != 0
            : (s ^ result) & (d ^ result) & sign != 0
        let keptZero = status & 0x04
        status &= 0xFFE0
        if carry { status |= 0x11 }
        if result & sign != 0 { status |= 0x08 }
        if overflow { status |= 0x02 }
        if result == 0 { status |= extend ? keptZero : 0x04 }
        return result
    }

    @inlinable mutating func execute<Bus: M68KBus>(prefetched: UInt16?, memory: inout Bus) throws {
        let instructionAddress = programCounter
        let opcode = try prefetched ?? memory.readAlignedWord(at: instructionAddress)
        let nextWord = instructionAddress &+ 2

        switch opcode {
        case 0x1000...0x3FFF: // MOVE / MOVEA
            var next = self
            try next.move(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF1C0 == 0x41C0 || opcode & 0xFF80 == 0x4E80: // LEA / JSR / JMP
            let mode = Int((opcode >> 3) & 7)
            let register = Int(opcode & 7)
            guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
            }
            var next = self
            var cursor = nextWord
            // These control modes compute an address without reading it or changing An.
            guard case .memory(let target) = try next.moveOperand(
                mode: mode, register: register, size: 4, cursor: &cursor, memory: &memory
            ) else {
                preconditionFailure("Control addressing was validated before decoding")
            }
            if opcode & 0xF1C0 == 0x41C0 { // LEA
                next[address: Int((opcode >> 9) & 7)] = target
                next.programCounter = cursor
                next.clocks += Self.controlClocks(mode, register)
            } else {
                // JMP: (An) 8, d16 10, d8 14, xxx.W 10, xxx.L 12; JSR takes 8 more.
                let jump = mode == 2 ? 8 : mode == 6 || (mode == 7 && register == 3) ? 14
                    : mode == 7 && register == 1 ? 12 : 10
                next.clocks += opcode & 0xFFC0 == 0x4E80 ? jump + 8 : jump
                // JSR resolves the target before changing A7, and fetches from it before it
                // pushes: nothing is pushed when the target is odd.
                if opcode & 0xFFC0 == 0x4E80, target & 1 == 0 {
                    let stackPointer = next[address: 7] &- 4
                    try memory.writeAlignedLong(cursor, at: stackPointer)
                    next[address: 7] = stackPointer
                }
                next.programCounter = target
            }
            self = next
        case 0x4E71: // NOP
            programCounter = nextWord
            clocks += 4
        case 0x4E75: // RTS
            let stackPointer = self[address: 7]
            let target = try memory.readAlignedLong(at: stackPointer)
            self[address: 7] = stackPointer &+ 4
            programCounter = target
            clocks += 16
        case _ where opcode & 0xF100 == 0x7000: // MOVEQ #imm,Dn
            let register = Int((opcode >> 9) & 7)
            let immediate = Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode)))
            dataRegisters[register] = UInt32(bitPattern: immediate)
            status &= 0xFFF0 // Preserve X and the supervisor byte; clear NZVC.
            if immediate < 0 { status |= 0x0008 }
            if immediate == 0 { status |= 0x0004 }
            programCounter = nextWord
            clocks += 4
        case _ where opcode & 0xF000 == 0x6000: // BRA, BSR, Bcc
            let condition = Int((opcode >> 8) & 15)
            let shortDisplacement = UInt8(truncatingIfNeeded: opcode)
            let displacement: Int32
            let returnAddress: UInt32
            if shortDisplacement == 0 {
                displacement = Int32(Int16(bitPattern: try memory.readAlignedWord(at: nextWord)))
                returnAddress = nextWord &+ 2
            } else {
                // On the 68000, $FF is -1, not a 68020 long displacement marker.
                displacement = Int32(Int8(bitPattern: shortDisplacement))
                returnAddress = nextWord
            }
            let target = nextWord &+ UInt32(bitPattern: displacement)
            if condition == 1 { // BSR
                let stackPointer = self[address: 7] &- 4
                try memory.writeAlignedLong(returnAddress, at: stackPointer)
                self[address: 7] = stackPointer
                programCounter = target
                clocks += 18
            } else if condition == 0 || conditionHolds(condition) {
                programCounter = target
                clocks += 10
            } else {
                programCounter = returnAddress
                clocks += shortDisplacement == 0 ? 12 : 8
            }
        case _ where opcode & 0xF000 == 0x5000 && opcode & 0x00C0 != 0x00C0, // ADDQ / SUBQ
             _ where opcode & 0xB000 == 0x9000: // SUB/SUBA ($9xxx), ADD/ADDA ($Dxxx)
            var next = self
            try next.arithmetic(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF0F8 == 0x50C8: // DBcc Dn,<label>
            let displacement = Self.signExtendWord(try memory.readAlignedWord(at: nextWord))
            if conditionHolds(Int((opcode >> 8) & 15)) {
                programCounter = nextWord &+ 2
                clocks += 12
            } else {
                // Only the low word of Dn counts; the loop ends when it reaches -1.
                let register = Int(opcode & 7)
                let counter = UInt16(truncatingIfNeeded: dataRegisters[register]) &- 1
                dataRegisters[register] = (dataRegisters[register] & 0xFFFF_0000) | UInt32(counter)
                programCounter = counter == 0xFFFF ? nextWord &+ 2 : nextWord &+ displacement
                clocks += counter == 0xFFFF ? 14 : 10
            }
        case _ where opcode & 0xF000 == 0xB000 && [0, 1, 2, 3, 7].contains((opcode >> 6) & 7),
             _ where opcode & 0xFF00 == 0x0C00 && opcode & 0x00C0 != 0x00C0: // CMP / CMPA / CMPI
            var next = self
            try next.compare(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF000 == 0x0000: // immediate logic/arithmetic, bit operations
            var next = self
            try next.immediateOrBit(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF000 == 0x4000:
            var next = self
            try next.miscellaneous(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF0C0 == 0x50C0: // Scc (DBcc matched above)
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard Self.isDataAlterable(mode, register) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
            }
            var next = self
            var cursor = nextWord
            let target = try next.moveOperand(mode: mode, register: register, size: 1, cursor: &cursor, memory: &memory)
            let holds = conditionHolds(Int((opcode >> 8) & 15))
            // The 68000 reads a memory destination before it writes it (the 8 + operand clocks).
            if mode != 0 { _ = try next.read(target, size: 1, memory: &memory) }
            try next.write(holds ? 0xFF : 0, to: target, size: 1, memory: &memory)
            next.programCounter = cursor
            next.clocks += mode == 0 ? (holds ? 6 : 4) : 8 + Self.operandClocks(mode, register, size: 1)
            self = next
        case _ where opcode & 0xB1F0 == 0x8100: // SBCD ($8), ABCD ($C): Dy,Dx or -(Ay),-(Ax)
            var next = self
            var cursor = nextWord
            let size = 1, x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            let memoryForm = opcode & 8 != 0
            let sourceOperand = memoryForm
                ? try next.moveOperand(mode: 4, register: y, size: size, cursor: &cursor, memory: &memory) : .data(y)
            let source = try next.read(sourceOperand, size: size, memory: &memory)
            let target = memoryForm
                ? try next.moveOperand(mode: 4, register: x, size: size, cursor: &cursor, memory: &memory) : .data(x)
            let destination = try next.read(target, size: size, memory: &memory)
            let result = next.decimal(destination, source, subtract: opcode & 0x4000 == 0)
            try next.write(result, to: target, size: size, memory: &memory)
            next.programCounter = cursor
            next.clocks += memoryForm ? 18 : 6
            self = next
        case _ where opcode & 0xB000 == 0x8000, // OR/DIV ($8), AND/MUL/EXG ($C)
             _ where opcode & 0xF000 == 0xB000: // EOR (CMP opmodes matched above)
            var next = self
            try next.logical(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF000 == 0xE000:
            var next = self
            try next.shift(opcode, memory: &memory)
            self = next
        case _ where opcode & 0xF000 == 0xA000:
            throw Trap(vector: 10, returnAddress: instructionAddress) // line A emulator
        case _ where opcode & 0xF000 == 0xF000:
            throw Trap(vector: 11, returnAddress: instructionAddress) // line F emulator
        default:
            throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        }
    }

    /// BCD add/subtract with X for ABCD, SBCD and NBCD. C and X = decimal carry/borrow, Z cleared
    /// if the result is nonzero (else unchanged); N and V follow the 68000's undocumented results.
    @inlinable mutating func decimal(_ destination: UInt32, _ source: UInt32, subtract: Bool) -> UInt32 {
        let x: Int = status & 0x10 != 0 ? 1 : 0
        let d = Int(destination & 0xFF), s = Int(source & 0xFF)
        var result: Int
        let binary: Int
        let carry: Bool, overflow: Bool
        if subtract {
            // A digit at a time: a low digit that borrows steps back over the six unused
            // codes, and the high digit does the same when the plain binary difference
            // borrows. C and X are the borrow left once the low digit is corrected. Operands
            // need not be valid BCD. V is set when the binary difference has bit 7 and the
            // decimal result does not.
            binary = d - s - x
            var low = (d & 0x0F) - (s & 0x0F) - x
            if low < 0 { low -= 6 }
            var high = (d >> 4) - (s >> 4) + (low >> 4)
            carry = high < 0
            if binary < 0 { high -= 6 }
            result = high << 4 | low & 0x0F
            overflow = binary & ~result & 0x80 != 0
        } else {
            // The plain binary sum, then a decimal adjust: 6 more when the units digits
            // came to more than 9, and $60 more (with C and X) when the adjusted sum is
            // past $9F. Operands need not be valid BCD. V is set when the decimal result
            // has bit 7 and the plain binary sum does not.
            binary = d + s + x
            result = binary
            if (d & 0x0F) + (s & 0x0F) + x > 9 { result += 0x06 }
            carry = result > 0x9F
            if carry { result += 0x60 }
            overflow = ~binary & result & 0x80 != 0
        }
        result &= 0xFF
        status &= ~0x1B // keep Z
        if carry { status |= 0x11 }
        if result & 0x80 != 0 { status |= 0x08 }
        if overflow { status |= 0x02 }
        if result != 0 { status &= ~0x04 }
        return UInt32(result)
    }

    /// ORI/ANDI/SUBI/ADDI/EORI (including to CCR/SR) and BTST/BCHG/BCLR/BSET.
    @inlinable mutating func immediateOrBit<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        try MC68000Instructions.immediateOrBit(&self, opcode, memory: &memory)
    }

    /// Group $4 instructions other than LEA/JMP/JSR/NOP/RTS (handled in `execute`).
    @inlinable mutating func miscellaneous<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        try MC68000Instructions.miscellaneous(&self, opcode, memory: &memory)
    }

    /// MOVEM: register list to memory (control or predecrement) or memory to registers
    /// (control or postincrement). Words loaded into registers are sign-extended.
    @inlinable mutating func moveMultiple<Bus: M68KBus>(_ opcode: UInt16, cursor: inout UInt32,
                                       memory: inout Bus) throws {
        try MC68000Instructions.moveMultiple(&self, opcode, cursor: &cursor, memory: &memory)
    }

    /// OR ($8), EOR/CMPM ($B, opmodes 4–6), AND ($C), MULU/MULS, DIVU/DIVS and EXG.
    @inlinable mutating func logical<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        try MC68000Instructions.logical(&self, opcode, memory: &memory)
    }

    /// Clocks of ADD, SUB, AND, OR and EOR between a data register and an operand (table 8-4).
    /// To a register: 4 + operand for bytes and words; 6 + operand for longs, 8 when the
    /// operand is a register or immediate. To memory: 8 + operand, 12 + operand for longs.
    @inlinable static func operationClocks(_ mode: Int, _ register: Int, size: Int, toMemory: Bool) -> Int {
        let operand = operandClocks(mode, register, size: size)
        if toMemory { return (size == 4 ? 12 : 8) + operand }
        if size != 4 { return 4 + operand }
        return mode <= 1 || (mode == 7 && register == 4) ? 8 + operand : 6 + operand
    }

    /// Clocks of DIVU or DIVS without the operand fetch, for a divisor that is not 0. The
    /// 68000 divides bit by bit and the time depends on the operands; this follows Jorge
    /// Cwik's description of the microcode and matches every division in the m68000 test
    /// set. DIVU: 10 on overflow, else 76 to 136. DIVS: 16 or 18 on an overflow seen at
    /// once, else 120 to 156.
    @inlinable static func divisionClocks(_ dividend: UInt32, _ divisor: UInt16, signed: Bool) -> Int {
        if !signed {
            if dividend >> 16 >= UInt32(divisor) { return 10 }
            var steps = 38
            var remainder = dividend
            let shifted = UInt32(divisor) << 16
            for _ in 0..<15 {
                let carry = remainder & 0x8000_0000 != 0
                remainder <<= 1
                if carry {
                    remainder &-= shifted
                } else {
                    steps += 2
                    if remainder >= shifted {
                        remainder &-= shifted
                        steps -= 1
                    }
                }
            }
            return steps * 2
        }
        let negativeDividend = dividend & 0x8000_0000 != 0, negativeDivisor = divisor & 0x8000 != 0
        let magnitude = negativeDividend ? 0 &- dividend : dividend
        let divisorMagnitude = UInt32(negativeDivisor ? 0 &- divisor : divisor)
        var steps = negativeDividend ? 7 : 6
        if magnitude >> 16 >= divisorMagnitude { return (steps + 2) * 2 }
        steps += 55
        if !negativeDivisor { steps += negativeDividend ? 1 : -1 }
        var quotient = magnitude / divisorMagnitude
        for _ in 0..<15 {
            if quotient & 0x8000 == 0 { steps += 1 }
            quotient <<= 1
        }
        return steps * 2
    }

    /// ASL/ASR, LSL/LSR, ROXL/ROXR, ROL/ROR on Dn (count 1–8 or Dn mod 64) and on memory words.
    @inlinable mutating func shift<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        try MC68000Instructions.shift(&self, opcode, memory: &memory)
    }

    @usableFromInline enum MoveOperand {
        case data(Int), address(Int), memory(UInt32), immediate(UInt32)
    }

    /// CMP <ea>,Dn; CMPA <ea>,An; CMPI #imm,<ea>. Sets NZVC from destination - source; X is unchanged.
    @inlinable mutating func compare<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7)
        let register = Int(opcode & 7)
        let immediateForm = opcode & 0xF000 == 0x0000
        let opmode = Int((opcode >> 6) & 7)
        let size: Int
        let legal: Bool
        if immediateForm {
            size = [1, 2, 4][opmode & 3]
            legal = mode != 1 && (mode != 7 || register <= 1) // data alterable
        } else {
            size = opmode == 3 ? 2 : opmode == 7 ? 4 : [1, 2, 4][opmode]
            legal = (mode != 7 || register <= 4) && !(mode == 1 && size == 1)
        }
        guard legal else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }

        var cursor = programCounter &+ 2
        var bits = size * 8
        var source: UInt32
        let destination: UInt32
        if immediateForm {
            let high = try extensionWord(cursor: &cursor, memory: &memory)
            source = size == 1 ? UInt32(high & 0xFF) : UInt32(high)
            if size == 4 { source = source << 16 | UInt32(try extensionWord(cursor: &cursor, memory: &memory)) }
            let operand = try moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
            destination = try read(operand, size: size, memory: &memory)
        } else {
            let operand = try moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
            source = try read(operand, size: size, memory: &memory)
            let upper = Int((opcode >> 9) & 7)
            if opmode == 3 || opmode == 7 { // CMPA compares all 32 bits of An
                if size == 2 { source = Self.signExtendWord(UInt16(source)) }
                destination = self[address: upper]
                bits = 32
            } else {
                destination = self[data: upper] & (size == 4 ? 0xFFFF_FFFF : (UInt32(1) << bits) - 1)
            }
        }

        let mask: UInt32 = bits == 32 ? 0xFFFF_FFFF : (UInt32(1) << bits) - 1
        let sign = UInt32(1) << (bits - 1)
        let result = (destination &- source) & mask
        status &= 0xFFF0
        if source > destination { status |= 0x01 }
        if (source ^ destination) & (destination ^ result) & sign != 0 { status |= 0x02 }
        if result == 0 { status |= 0x04 }
        if result & sign != 0 { status |= 0x08 }
        programCounter = cursor
        let operand = Self.operandClocks(mode, register, size: size)
        if immediateForm { // CMPI: Dn 8 (long 14), memory 8 (long 12) + operand
            clocks += mode == 0 ? (size == 4 ? 14 : 8) : (size == 4 ? 12 : 8) + operand
        } else { // CMP 4 + operand (long 6); CMPA 6 + operand
            clocks += (bits == 32 ? 6 : 4) + operand
        }
    }

    /// ADD, ADDA, ADDQ, SUB, SUBA, SUBQ, ADDX and SUBX.
    @inlinable mutating func arithmetic<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7)
        let register = Int(opcode & 7)
        let upper = Int((opcode >> 9) & 7)
        let opmode = Int((opcode >> 6) & 7)
        let quick = opcode & 0xF000 == 0x5000
        let subtract = quick ? opcode & 0x0100 != 0 : opcode & 0x4000 == 0
        let addressForm = !quick && opmode & 3 == 3 // ADDA / SUBA
        let size = addressForm ? (opmode == 3 ? 2 : 4) : [1, 2, 4][opmode & 3]
        let toEffectiveAddress = quick || (!addressForm && opmode >= 4)
        if !quick && !addressForm && opmode >= 4 && mode <= 1 {
            // ADDX/SUBX Dy,Dx or -(Ay),-(Ax): source register is the low field.
            var cursor = programCounter &+ 2
            let source: UInt32, destination: UInt32
            let target: MoveOperand
            if mode == 0 {
                source = self[data: register]
                target = .data(upper)
                destination = self[data: upper]
            } else {
                let sourceOperand = try moveOperand(mode: 4, register: register, size: size, cursor: &cursor, memory: &memory)
                source = try read(sourceOperand, size: size, memory: &memory)
                target = try moveOperand(mode: 4, register: upper, size: size, cursor: &cursor, memory: &memory)
                destination = try read(target, size: size, memory: &memory)
            }
            let result = addSub(destination, source, size: size, subtract: subtract, extend: true)
            try write(result, to: target, size: size, memory: &memory)
            programCounter = cursor
            clocks += mode == 0 ? (size == 4 ? 8 : 4) : (size == 4 ? 30 : 18)
            return
        }
        let legal: Bool
        if toEffectiveAddress {
            let alterable = mode <= 6 || (mode == 7 && register <= 1)
            // Register modes of the Dn,<ea> form encode ADDX/SUBX instead.
            legal = alterable && (quick ? !(mode == 1 && size == 1) : mode >= 2)
        } else {
            legal = (mode != 7 || register <= 4) && !(mode == 1 && size == 1)
        }
        guard legal else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }

        var cursor = programCounter &+ 2
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
        let source: UInt32
        let target: MoveOperand
        if quick {
            source = UInt32(upper == 0 ? 8 : upper)
            target = try moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
        } else if toEffectiveAddress {
            source = self[data: upper] & mask
            target = try moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
        } else {
            let operand = try moveOperand(mode: mode, register: register, size: size, cursor: &cursor, memory: &memory)
            source = try read(operand, size: size, memory: &memory)
            target = addressForm ? .address(upper) : .data(upper)
        }

        if case .address(let index) = target {
            // Address destinations use all 32 bits and leave the condition codes unchanged.
            let operand = addressForm && size == 2 ? Self.signExtendWord(UInt16(source)) : source
            self[address: index] = subtract ? self[address: index] &- operand : self[address: index] &+ operand
            programCounter = cursor
            if quick { // ADDQ/SUBQ to An: 8 for both sizes (table 8-5 prints 4 for ADDQ.W)
                clocks += 8
            } else if size == 2 { // ADDA.W/SUBA.W
                clocks += 8 + Self.operandClocks(mode, register, size: 2)
            } else {
                clocks += Self.operationClocks(mode, register, size: 4, toMemory: false)
            }
            return
        }

        let destination = try read(target, size: size, memory: &memory)
        let result = (subtract ? destination &- source : destination &+ source) & mask
        let sign = UInt32(1) << (size * 8 - 1)
        let carry = subtract ? source > destination : result < destination
        let overflow = subtract
            ? (source ^ destination) & (destination ^ result) & sign != 0
            : (source ^ result) & (destination ^ result) & sign != 0
        try write(result, to: target, size: size, memory: &memory)
        status &= 0xFFE0
        if carry { status |= 0x11 } // X and C
        if result & sign != 0 { status |= 0x08 }
        if result == 0 { status |= 0x04 }
        if overflow { status |= 0x02 }
        programCounter = cursor
        if quick { // ADDQ/SUBQ: Dn 4 (long 8), memory 8 (long 12) + operand
            clocks += mode == 0 ? (size == 4 ? 8 : 4) : (size == 4 ? 12 : 8) + Self.operandClocks(mode, register, size: size)
        } else {
            clocks += Self.operationClocks(mode, register, size: size, toMemory: toEffectiveAddress)
        }
    }

    @inlinable func read<Bus: M68KBus>(_ operand: MoveOperand, size: Int, memory: inout Bus) throws -> UInt32 {
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
        switch operand {
        case .data(let register): return self[data: register] & mask
        case .address(let register): return self[address: register] & mask
        case .immediate(let value): return value & mask
        case .memory(let address):
            switch size {
            case 1: return UInt32(try memory.readByte(at: address))
            case 2: return UInt32(try memory.readAlignedWord(at: address))
            default: return try memory.readAlignedLong(at: address)
            }
        }
    }

    @inlinable mutating func write<Bus: M68KBus>(_ value: UInt32, to operand: MoveOperand, size: Int,
                                memory: inout Bus) throws {
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
        switch operand {
        case .data(let register): self[data: register] = (self[data: register] & ~mask) | value
        case .address(let register): self[address: register] = value
        case .memory(let address):
            switch size {
            case 1: try memory.writeByte(UInt8(value), at: address)
            case 2: try memory.writeAlignedWord(UInt16(value), at: address)
            default: try memory.writeAlignedLong(value, at: address)
            }
        case .immediate: preconditionFailure("Immediate operands are not writable")
        }
    }

    @inlinable mutating func move<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
        let sourceMode = Int((opcode >> 3) & 7)
        let sourceRegister = Int(opcode & 7)
        let destinationMode = Int((opcode >> 6) & 7)
        let destinationRegister = Int((opcode >> 9) & 7)
        guard !(size == 1 && (sourceMode == 1 || destinationMode == 1)),
              sourceMode != 7 || sourceRegister <= 4,
              destinationMode != 7 || destinationRegister <= 1 else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }

        var cursor = programCounter &+ 2
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
        let source = try moveOperand(mode: sourceMode, register: sourceRegister,
                                     size: size, cursor: &cursor, memory: &memory)
        let value: UInt32
        switch source {
        case .data(let register): value = self[data: register] & mask
        case .address(let register): value = self[address: register] & mask
        case .immediate(let immediate): value = immediate & mask
        case .memory(let address):
            switch size {
            case 1: value = UInt32(try memory.readByte(at: address))
            case 2: value = UInt32(try memory.readAlignedWord(at: address))
            default: value = try memory.readAlignedLong(at: address)
            }
        }

        // Source updates precede destination decoding, including shared address registers.
        let destination = try moveOperand(mode: destinationMode, register: destinationRegister,
                                          size: size, cursor: &cursor, memory: &memory)
        switch destination {
        case .data(let register):
            self[data: register] = (self[data: register] & ~mask) | value
        case .address(let register):
            self[address: register] = size == 2 ? Self.signExtendWord(UInt16(value)) : value
        case .memory(let address):
            switch size {
            case 1: try memory.writeByte(UInt8(value), at: address)
            case 2: try memory.writeAlignedWord(UInt16(value), at: address)
            default: try memory.writeAlignedLong(value, at: address)
            }
        case .immediate:
            preconditionFailure("MOVE destination was validated before decoding")
        }
        if destinationMode != 1 {
            status &= 0xFFF0
            if value == 0 { status |= 4 }
            if value & (UInt32(1) << (size * 8 - 1)) != 0 { status |= 8 }
        }
        programCounter = cursor
        // 4 + source + destination (table 8-2 and 8-3); a `-(An)` destination has no extra 2.
        clocks += 4 + Self.operandClocks(sourceMode, sourceRegister, size: size)
            + Self.operandClocks(destinationMode == 4 ? 2 : destinationMode, destinationRegister, size: size)
    }

    @inlinable static func signExtendWord(_ word: UInt16) -> UInt32 {
        UInt32(bitPattern: Int32(Int16(bitPattern: word)))
    }

    @inlinable func extensionWord<Bus: M68KBus>(cursor: inout UInt32, memory: inout Bus) throws -> UInt16 {
        let word = try memory.readAlignedWord(at: cursor)
        cursor &+= 2
        return word
    }

    @inlinable func indexedAddress<Bus: M68KBus>(base: UInt32, cursor: inout UInt32,
                                memory: inout Bus) throws -> UInt32 {
        let word = try extensionWord(cursor: &cursor, memory: &memory)
        let register = Int((word >> 12) & 7)
        var index = word & 0x8000 == 0 ? self[data: register] : self[address: register]
        if word & 0x0800 == 0 { index = Self.signExtendWord(UInt16(truncatingIfNeeded: index)) }
        // MC68000 ignores bits 10...8; no scaled or full-extension addressing.
        let displacement = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: word))))
        return base &+ index &+ displacement
    }

    /// Called only after MOVE's source and destination mode legality has been checked.
    @inlinable mutating func moveOperand<Bus: M68KBus>(mode: Int, register: Int, size: Int,
                                      cursor: inout UInt32, memory: inout Bus) throws -> MoveOperand {
        let increment = UInt32(size == 1 && register == 7 ? 2 : size)
        switch mode {
        case 0: return .data(register)
        case 1: return .address(register)
        case 2: return .memory(self[address: register])
        case 3:
            let address = self[address: register]
            self[address: register] &+= increment
            return .memory(address)
        case 4:
            self[address: register] &-= increment
            return .memory(self[address: register])
        case 5:
            let displacement = try Self.signExtendWord(extensionWord(cursor: &cursor, memory: &memory))
            return .memory(self[address: register] &+ displacement)
        case 6:
            return try .memory(indexedAddress(base: self[address: register], cursor: &cursor, memory: &memory))
        default:
            switch register {
            case 0:
                return try .memory(Self.signExtendWord(extensionWord(cursor: &cursor, memory: &memory)))
            case 1:
                let high = try extensionWord(cursor: &cursor, memory: &memory)
                let low = try extensionWord(cursor: &cursor, memory: &memory)
                return .memory(UInt32(high) << 16 | UInt32(low))
            case 2:
                let base = cursor
                let displacement = try Self.signExtendWord(extensionWord(cursor: &cursor, memory: &memory))
                return .memory(base &+ displacement)
            case 3:
                let base = cursor
                return try .memory(indexedAddress(base: base, cursor: &cursor, memory: &memory))
            case 4:
                let high = try extensionWord(cursor: &cursor, memory: &memory)
                if size != 4 { return .immediate(UInt32(high)) }
                let low = try extensionWord(cursor: &cursor, memory: &memory)
                return .immediate(UInt32(high) << 16 | UInt32(low))
            default:
                preconditionFailure("MOVE mode was validated before decoding")
            }
        }
    }

    @inlinable func conditionHolds(_ condition: Int) -> Bool {
        let carry = status & 1 != 0
        let overflow = status & 2 != 0
        let zero = status & 4 != 0
        let negative = status & 8 != 0
        switch condition {
        case 0: return true // T
        case 1: return false // F
        case 2: return !carry && !zero // HI
        case 3: return carry || zero // LS
        case 4: return !carry // CC
        case 5: return carry // CS
        case 6: return !zero // NE
        case 7: return zero // EQ
        case 8: return !overflow // VC
        case 9: return overflow // VS
        case 10: return !negative // PL
        case 11: return negative // MI
        case 12: return negative == overflow // GE
        case 13: return negative != overflow // LT
        case 14: return !zero && negative == overflow // GT
        case 15: return zero || negative != overflow // LE
        default: preconditionFailure("Expected a condition code in 0...15")
        }
    }
}
