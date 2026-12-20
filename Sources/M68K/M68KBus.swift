// Manual: MC68040UM section 7 (bus operation: byte, word, long and line transfers, bus errors and
//   RESET); MC68000UM section 5 (signal and bus operation description).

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
    mutating func longRead(at address: UInt32) throws -> UInt32
    mutating func writeByte(_ value: UInt8, at address: UInt32) throws
    mutating func writeWord(_ value: UInt16, at address: UInt32) throws
    mutating func writeLong(_ value: UInt32, at address: UInt32) throws
    /// The CPU executed RESET and drives its reset line: every device returns to its
    /// power-on state. The CPU itself and the contents of memory are not affected. The
    /// default does nothing.
    mutating func resetDevices()
    /// CPU-space BKPT acknowledge, not a normal memory read. Return a replacement opcode
    /// for MC68020/MC68030, or nil for BERR/no responder (illegal instruction exception).
    /// MC68040 passes zero (its acknowledge address), ignores the response, and takes
    /// the illegal instruction exception. No bus-cycle timing is modeled.
    mutating func acknowledgeBreakpoint(_ number: UInt8) -> UInt16?
    /// MC68040 PTEST hook: the MMU wrapper answers with an MMUSR value computed from
    /// physical memory; plain buses return nil.
    mutating func ptest(_ address: UInt32, write: Bool, supervisor: Bool) -> UInt32?
    /// MC68060 PLPAR/PLPAW hook (MC68060UM 4.7.3): the MMU wrapper translates `address` in
    /// the supervisor or user data space as a read or write would, setting the history bits
    /// and throwing the translation fault an access would, and answers the physical address.
    /// Plain buses return nil, and the address register is left as it was.
    mutating func loadPhysicalAddress(_ address: UInt32, write: Bool, supervisor: Bool) throws -> UInt32?
    /// MC68030 PTEST and PLOAD hook: the MMU wrapper searches the translation tables for
    /// `address` in the address space of `functionCode`, through at most `levels` tables,
    /// and answers with an MMUSR value and the address of the last descriptor it read.
    /// `updating` sets the used and modified bits as an access would. Plain buses return nil.
    mutating func searchTranslationTables(for address: UInt32, functionCode: UInt32, levels: Int,
                                          write: Bool, updating: Bool) -> (status: UInt16, descriptor: UInt32)?
    /// Select the MOVES operand function code, returning a code that restores the prior
    /// selection. The default preserves the legacy privilege-only hook; MMUs can override
    /// it to implement processor-specific alternate address spaces.
    mutating func selectFunctionCode(_ functionCode: UInt32) -> UInt32?
    /// Select user or supervisor translation, returning the previous privilege.
    mutating func selectTranslation(supervisor: Bool) -> Bool?
    /// True once
    /// instructions, such as which interrupt it presents. `MC68040.run` returns after the
    /// instruction that set it; the machine clears it. A bus that never sets it (the
    /// default) must do such work some other way, or call `step` per instruction.
    var needsAttention: Bool { get }
    /// Told by `MC68040.run` before each instruction of a run: how many of the run's
    /// instructions are done. A machine that lets device time fall behind during a run can
    /// bring it up to exactly this instruction when a device is touched. The default does
    /// nothing.
    mutating func runProgress(_ executed: Int)
    /// A value that stays the same for as long as the 4 KB page of physical memory holding
    /// `address` is not written by anything (the CPU, DMA, the host), or nil when the bus
    /// cannot tell. Compiled code (`MC68040BlockCache`) uses it to skip comparing a block's
    /// words with memory. A value must never come back for different contents while the
    /// same `MC68040BlockCache` is in use (a new bus with the same cache must not start its
    /// counting over). The default is nil.
    mutating func codeVersion(at address: UInt32) -> UInt64?
    /// Plain memory compiled code may read and write itself instead of calling the bus (see
    /// `M68KDirectMemory`), or nil (the default): every access goes through the bus. Asked
    /// before each run of compiled blocks; the answer must hold until that run returns.
    mutating func directMemory() -> M68KDirectMemory?
    /// Told after a run of compiled blocks how many stores it made into `directMemory()`
    /// itself, which the bus did not see one by one. The default does nothing.
    mutating func noteDirectStores(_ count: Int)
}

/// Main memory as compiled code may use it directly: `bytes` bytes, big-endian, at host
/// address `base`, which are the physical addresses from `physicalStart`. A store there must
/// have no effect but the bytes stored, the 4 KB page's counter at `pageCounters` advancing
/// (when the bus keeps them, see `codeVersion`), and the count `noteDirectStores` is told.
public struct M68KDirectMemory: @unchecked Sendable {
    public let base: UnsafeMutableRawPointer
    public let physicalStart: UInt32
    public let bytes: UInt32
    /// One counter per 4 KB page from `physicalStart`, or nil.
    public let pageCounters: UnsafeMutablePointer<UInt32>?

    @inlinable public init(base: UnsafeMutableRawPointer, physicalStart: UInt32, bytes: UInt32,
                           pageCounters: UnsafeMutablePointer<UInt32>?) {
        self.base = base
        self.physicalStart = physicalStart
        self.bytes = bytes
        self.pageCounters = pageCounters
    }
}

extension M68KBus {
    @inlinable public mutating func resetDevices() {}
    @inlinable public mutating func acknowledgeBreakpoint(_ number: UInt8) -> UInt16? { nil }
    @inlinable public mutating func ptest(_ address: UInt32, write: Bool, supervisor: Bool) -> UInt32? { nil }
    @inlinable public mutating func loadPhysicalAddress(_ address: UInt32, write: Bool, supervisor: Bool) throws -> UInt32? { nil }
    @inlinable public mutating func searchTranslationTables(for address: UInt32, functionCode: UInt32, levels: Int,
                                                            write: Bool, updating: Bool) -> (status: UInt16, descriptor: UInt32)? { nil }
    @inlinable public mutating func selectFunctionCode(_ functionCode: UInt32) -> UInt32? {
        selectTranslation(supervisor: functionCode & 4 != 0).map { $0 ? 5 : 1 }
    }
    @inlinable public mutating func selectTranslation(supervisor: Bool) -> Bool? { nil }
    @inlinable public var needsAttention: Bool { false }
    @inlinable public mutating func runProgress(_ executed: Int) {}
    @inlinable public mutating func codeVersion(at address: UInt32) -> UInt64? { nil }
    @inlinable public mutating func directMemory() -> M68KDirectMemory? { nil }
    @inlinable public mutating func noteDirectStores(_ count: Int) {}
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
        return try longRead(at: address)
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
