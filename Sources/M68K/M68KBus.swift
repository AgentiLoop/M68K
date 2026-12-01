/// Everything a 68000 can address: the machine's RAM, ROM and memory-mapped devices.
///
/// A machine (Amiga, Macintosh, NeXT, …) implements this once for its memory map and passes
/// it to `MC68000.step(memory:)`. Values are big-endian; the bus decides how many of the 32
/// address bits it decodes (a 68000 drives 24). Methods are `mutating` because reads can
/// have side effects on devices. An error thrown here leaves the CPU's registers as they
/// were before the instruction and is rethrown by the CPU as a host diagnostic.
///
/// The CPU never asks for a word or long at an odd address; see `CPUError.addressError`.
public protocol M68KBus {
    mutating func readByte(at address: UInt32) throws -> UInt8
    mutating func readWord(at address: UInt32) throws -> UInt16
    mutating func readLong(at address: UInt32) throws -> UInt32
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws
    /// The CPU executed RESET and drives its reset line: every device returns to its
    /// power-on state. The CPU itself and the contents of memory are not affected. The
    /// default does nothing.
    mutating func resetDevices()
    /// MC68040 PTEST hook: the MMU wrapper answers with an MMUSR value computed from
    /// physical memory; plain buses return nil.
    mutating func ptest(_ address: UInt32, write: Bool, supervisor: Bool) -> UInt32?
    /// True once an access may have changed what the machine has to do between
    /// instructions, such as which interrupt it presents. `MC68040.run` returns after the
    /// instruction that set it; the machine clears it. A bus that never sets it (the
    /// default) must do such work some other way, or call `step` per instruction.
    var needsAttention: Bool { get }
}

extension M68KBus {
    @inlinable public mutating func resetDevices() {}
    @inlinable public mutating func ptest(_ address: UInt32, write: Bool, supervisor: Bool) -> UInt32? { nil }
    @inlinable public var needsAttention: Bool { false }
}

/// Word and long accesses as the 68000 makes them: an odd address is an address error and
/// never reaches the bus. The reported address is all 32 bits of the 68000's address, as the
/// exception frame holds them; only the low 24 would have reached the pins.
extension M68KBus {
    @inlinable @inline(__always) mutating func readAlignedWord(at address: UInt32) throws -> UInt16 {
        guard address & 1 == 0 else { throw CPUError.addressError(address: address, isWrite: false) }
        return try readWord(at: address)
    }

    @inlinable @inline(__always) mutating func readAlignedLong(at address: UInt32) throws -> UInt32 {
        guard address & 1 == 0 else { throw CPUError.addressError(address: address, isWrite: false) }
        return try readLong(at: address)
    }

    @inlinable @inline(__always) mutating func writeAlignedWord(_ value: UInt16, at address: UInt32) throws {
        guard address & 1 == 0 else { throw CPUError.addressError(address: address, isWrite: true) }
        try writeWord(value, at: address)
    }

    @inlinable @inline(__always) mutating func writeAlignedLong(_ value: UInt32, at address: UInt32) throws {
        guard address & 1 == 0 else { throw CPUError.addressError(address: address, isWrite: true) }
        try writeLong(value, at: address)
    }
}

/// A bus error signalled by the machine (MC68040 /TEA). `MC68040.step` turns it into an
/// access-error exception instead of rethrowing it.
public protocol M68KAccessFault: Error {
    var faultAddress: UInt32 { get }
    var faultIsWrite: Bool { get }
}
