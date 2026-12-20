// Manual: MC68040UM section 2 (the integer unit's programming model: D0–D7, A0–A7 and the
//   three stack pointers behind A7, PC, SR and its CCR).

/// The 68040's integer registers at a fixed address, for compiled code to work on through a
/// single host register. `MC68040` is a value copied for every instruction, so it has no
/// address of its own; a block of compiled code runs between `load(from:)` and
/// `store(into:)`.
///
/// Layout, in bytes: D0–D7 at 0, A0–A7 at 32 (A7 the stack pointer SR selects), the PC at
/// 64, SR at 68 as a 32-bit word, then `helperCount` host addresses compiled code calls, then
/// 16 scratch words.
public final class MC68040RegisterBlock: @unchecked Sendable {
    public static let dataOffset = 0, addressOffset = 32, pcOffset = 64, statusOffset = 68
    public static let helperOffset = 72, helperCount = 8
    /// 16 words compiled code may use for values it is not ready to put in registers yet.
    public static let scratchOffset = helperOffset + helperCount * 8
    /// The running block's first and last-plus-one word addresses (a store there ends it),
    /// and the stores compiled code made straight into memory.
    public static let codeLowOffset = scratchOffset + 16 * 4, codeHighOffset = codeLowOffset + 4
    public static let directStoresOffset = codeLowOffset + 8
    /// One plus the supervisor bit: what a direct table tag adds to the page number shifted
    /// left once.
    public static let directTagBiasOffset = directStoresOffset + 4
    /// The direct memory table: `directEntries` entries of `directEntryBytes`, indexed by the
    /// logical 4 KB page's low bits. Each: the read tag and the write tag (32 bits each: the
    /// logical page number shifted left once, the supervisor bit, plus one; 0 is empty), the
    /// host address of the page, the address of its counter (or of a dummy one).
    public static let directTableOffset = (directTagBiasOffset + 4 + 31) / 32 * 32
    public static let directEntries = 64, directEntryBytes = 32
    public static let bytes = directTableOffset + directEntries * directEntryBytes

    /// 16-byte aligned; never moves.
    public let base: UnsafeMutableRawPointer

    public init() {
        base = .allocate(byteCount: Self.bytes, alignment: 16)
        base.initializeMemory(as: UInt8.self, repeating: 0, count: Self.bytes)
    }

    deinit { base.deallocate() }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { base.load(fromByteOffset: Self.dataOffset + index * 4, as: UInt32.self) }
        set { base.storeBytes(of: newValue, toByteOffset: Self.dataOffset + index * 4, as: UInt32.self) }
    }

    @inlinable public subscript(address index: Int) -> UInt32 {
        get { base.load(fromByteOffset: Self.addressOffset + index * 4, as: UInt32.self) }
        set { base.storeBytes(of: newValue, toByteOffset: Self.addressOffset + index * 4, as: UInt32.self) }
    }

    @inlinable public var programCounter: UInt32 {
        get { base.load(fromByteOffset: Self.pcOffset, as: UInt32.self) }
        set { base.storeBytes(of: newValue, toByteOffset: Self.pcOffset, as: UInt32.self) }
    }

    @inlinable public var status: UInt16 {
        get { UInt16(truncatingIfNeeded: base.load(fromByteOffset: Self.statusOffset, as: UInt32.self)) }
        set { base.storeBytes(of: UInt32(newValue), toByteOffset: Self.statusOffset, as: UInt32.self) }
    }

    /// Host address `index` (0..<helperCount), as compiled code finds it.
    public func setHelper(_ index: Int, _ address: UInt) {
        precondition((0..<Self.helperCount).contains(index))
        base.storeBytes(of: address, toByteOffset: Self.helperOffset + index * 8, as: UInt.self)
    }

    /// Copy the processor's registers in, A7 as SR selects it.
    @inlinable public func load(from cpu: MC68040) {
        base.storeBytes(of: cpu.dataRegisters.storage, toByteOffset: Self.dataOffset, as: SIMD8<UInt32>.self)
        base.storeBytes(of: cpu.addressRegisters.storage, toByteOffset: Self.addressOffset, as: SIMD8<UInt32>.self)
        self[address: 7] = cpu[address: 7]
        programCounter = cpu.programCounter
        status = cpu.status
    }

    /// Copy the registers back. Compiled code never changes S or M, so A7 goes back to the
    /// stack pointer it came from; the rest of SR (the condition codes, the interrupt mask a
    /// MOVE to SR set) is taken back.
    @inlinable public func store(into cpu: inout MC68040) {
        var addresses = base.load(fromByteOffset: Self.addressOffset, as: SIMD8<UInt32>.self)
        cpu[address: 7] = addresses[7]
        addresses[7] = cpu.addressRegisters.storage[7]
        cpu.dataRegisters.storage = base.load(fromByteOffset: Self.dataOffset, as: SIMD8<UInt32>.self)
        cpu.addressRegisters.storage = addresses
        cpu.programCounter = programCounter
        cpu.status = cpu.status & 0x3000 | status & ~0x3000
    }
}
