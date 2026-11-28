/// MC68040 functional subset: integer state, reset, NOP, MOVEQ, branches and RTS.
/// No machine-specific mapping is applied; accesses use the supplied bus directly.
/// References: Motorola MC68040UM sections 2.2, 7.3, 8.2.10; M68000PRM
/// instruction entries for Bcc, BRA, BSR, MOVEQ, NOP and RTS.
/// MMU, cache, FPU, timing and exception processing remain unimplemented.
public struct MC68040: Equatable, Sendable {
    @usableFromInline var dataRegisters = MC68000.Registers()
    @usableFromInline var addressRegisters = MC68000.Registers()
    @usableFromInline var status: UInt16 = 0x2700
    public var programCounter: UInt32 = 0
    public var userStackPointer: UInt32 = 0
    public var interruptStackPointer: UInt32 = 0
    public var masterStackPointer: UInt32 = 0
    public var vectorBaseRegister: UInt32 = 0

    /// Deterministic host initialization, not hardware power-on register contents.
    @inlinable public init() {}

    /// Host/debugger access; retain T1, T0, S, M, interrupt mask and CCR only.
    @inlinable public var statusRegister: UInt16 {
        get { status }
        set { status = newValue & 0xF71F }
    }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { dataRegisters[index] }
        set { dataRegisters[index] = newValue }
    }

    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set).
    @inlinable public subscript(address index: Int) -> UInt32 {
        get {
            precondition((0..<8).contains(index))
            if index != 7 { return addressRegisters[index] }
            if status & 0x2000 == 0 { return userStackPointer }
            return status & 0x1000 == 0 ? interruptStackPointer : masterStackPointer
        }
        set {
            precondition((0..<8).contains(index))
            if index != 7 { addressRegisters[index] = newValue }
            else if status & 0x2000 == 0 { userStackPointer = newValue }
            else if status & 0x1000 == 0 { interruptStackPointer = newValue }
            else { masterStackPointer = newValue }
        }
    }

    public enum ExecutionError: Error, Equatable {
        case traceNotImplemented
    }

    /// Executes one instruction from the documented subset; no cycle count is supplied.
    /// Trace-enabled execution is rejected before fetching. Unsupported opcodes and odd
    /// instruction addresses throw host diagnostics, not emulated exceptions. An odd
    /// branch/return target faults on the next step (no prefetch is modelled).
    /// CPU state commits only on success; bus reads and partial writes cannot be undone.
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws {
        guard status & 0xC000 == 0 else { throw ExecutionError.traceNotImplemented }
        let opcode = try memory.readAlignedWord(at: programCounter)
        let base = programCounter &+ 2
        var next = self
        next.programCounter = base
        switch opcode {
        case 0x4E71: break // NOP
        case 0x4E75: // RTS; data operands need not be aligned.
            next.programCounter = try Self.readOperandLong(at: self[address: 7], memory: &memory)
            next[address: 7] = self[address: 7] &+ 4
        case _ where opcode & 0xF100 == 0x7000:
            let value = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode))))
            next[data: Int((opcode >> 9) & 7)] = value
            next.status &= 0xFFF0
            if value == 0 { next.status |= 4 }
            if value & 0x8000_0000 != 0 { next.status |= 8 }
        case 0x6000...0x6FFF:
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
                let stack = self[address: 7] &- 4
                try Self.writeOperandLong(next.programCounter, at: stack, memory: &memory)
                next[address: 7] = stack
            }
            if condition <= 1 || conditionHolds(condition) {
                next.programCounter = base &+ displacement
            }
        default:
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }
        self = next
    }

    @inlinable func conditionHolds(_ condition: Int) -> Bool {
        let n = status & 8 != 0, z = status & 4 != 0
        let v = status & 2 != 0, c = status & 1 != 0
        switch condition {
        case 2: return !c && !z
        case 3: return c || z
        case 4: return !c
        case 5: return c
        case 6: return !z
        case 7: return z
        case 8: return !v
        case 9: return v
        case 10: return !n
        case 11: return n
        case 12: return n == v
        case 13: return n != v
        case 14: return !z && n == v
        default: return z || n != v
        }
    }

    /// Split non-long-aligned operands into aligned bus accesses (MC68040UM 7.3).
    @inlinable static func readOperandLong<Bus: M68KBus>(at address: UInt32, memory: inout Bus) throws -> UInt32 {
        if address & 3 == 0 { return try memory.readLong(at: address) }
        if address & 1 == 0 {
            let high = try memory.readWord(at: address)
            return UInt32(high) << 16 | UInt32(try memory.readWord(at: address &+ 2))
        }
        let high = try memory.readByte(at: address)
        let middle = try memory.readWord(at: address &+ 1)
        let low = try memory.readByte(at: address &+ 3)
        return UInt32(high) << 24 | UInt32(middle) << 8 | UInt32(low)
    }

    @inlinable static func writeOperandLong<Bus: M68KBus>(_ value: UInt32, at address: UInt32, memory: inout Bus) throws {
        if address & 3 == 0 { try memory.writeLong(value, at: address) }
        else if address & 1 == 0 {
            try memory.writeWord(UInt16(value >> 16), at: address)
            try memory.writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
        } else {
            try memory.writeByte(UInt8(value >> 24), at: address)
            try memory.writeWord(UInt16(truncatingIfNeeded: value >> 8), at: address &+ 1)
            try memory.writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 3)
        }
    }

    /// Integer-register portion of external reset, not the RESET instruction.
    /// Reads physical vectors at 0 and 4, clears VBR/trace/master, enters supervisor
    /// interrupt mode at mask 7. Unspecified register contents are retained here.
    /// No prefetch, timing, MMU/cache/FPU reset or double-bus-fault halt is modelled.
    /// A bus error is a host diagnostic and leaves this value unchanged; the machine
    /// remains responsible for resetting its own devices.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws {
        let stackPointer = try memory.readLong(at: 0)
        let entry = try memory.readLong(at: 4)
        status = (status & 0x001F) | 0x2700
        vectorBaseRegister = 0
        interruptStackPointer = stackPointer
        programCounter = entry
    }
}
