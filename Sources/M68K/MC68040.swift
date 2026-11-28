/// MC68040 integer-register foundation, not yet an instruction-executing CPU.
/// No machine-specific mapping is applied; reset vectors use the supplied bus.
/// Reference: Motorola M68040 User's Manual, sections 2.2 and 8.2.10.
/// MMU, cache, FPU, exception processing and instruction execution remain unimplemented.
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
