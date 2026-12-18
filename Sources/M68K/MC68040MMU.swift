// Manual: MC68040UM section 3 (memory management unit: root pointers, TC, TTRs, table search, ATC,
//   PTEST and PFLUSH).

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// MC68040 address translation (MC68040UM section 3): transparent translation registers,
/// then the three-level root/pointer/page tables for 4 KB or 8 KB pages, with indirect page
/// descriptors and U/M history bits. Not modelled: instruction vs data TTR distinction (all
/// four TTRs apply to every access), cache modes, ATC capacity, PTEST/MMUSR, and the
/// access-error exception — an invalid or protected translation throws `MC68040TranslationFault`.
public struct MC68040TranslationFault: Error, Equatable {
    public let address: UInt32
    public let isWrite: Bool
    public let supervisor: Bool

    @inlinable public init(address: UInt32, isWrite: Bool, supervisor: Bool) {
        self.address = address
        self.isWrite = isWrite
        self.supervisor = supervisor
    }
}

/// A store held back by a translation fault (`MC68040TranslatingBus.translateWrite`), and the
/// error its completed instruction then throws to take the access-error exception.
public struct MC68040PendingWrite: Error, Equatable {
    public let fault: MC68040TranslationFault
    public let value: UInt32
    /// 1, 2 or 4 bytes.
    public let size: UInt32

    @inlinable public init(fault: MC68040TranslationFault, value: UInt32, size: UInt32) {
        self.fault = fault
        self.value = value
        self.size = size
    }
}

/// Host cache of completed page walks; shared by copies of a CPU value, flushed whenever
/// TC, a root pointer or a TTR changes and by PFLUSH. Equality ignores it.
public final class MC68040TranslationCache: Equatable, @unchecked Sendable {
    @usableFromInline struct Entry {
        @usableFromInline var physicalPage: UInt32
        @usableFromInline var writable: Bool
        @usableFromInline var modified: Bool
        @inlinable init(physicalPage: UInt32, writable: Bool, modified: Bool) {
            self.physicalPage = physicalPage
            self.writable = writable
            self.modified = modified
        }
    }
    // The cache is only touched from the thread running its CPU; skipping the runtime
    // exclusivity checks matters because `slots` is read for every instruction.
    @exclusivity(unchecked) @usableFromInline var entries: [UInt64: Entry] = [:]
    /// Direct-mapped front cache, one half per privilege level, holding page-table and
    /// transparent-translation results alike. `tag` is the logical page number plus one, so
    /// that zeroed memory is an empty cache. `writeReady` means a write needs no table
    /// update or fault.
    @usableFromInline struct Slot {
        @usableFromInline var tag: UInt32
        @usableFromInline var physicalPage: UInt32
        @usableFromInline var writeReady: Bool
    }
    @usableFromInline static let slotsPerPrivilege = 1024
    /// Allocated when translation is first enabled: most CPU values never need it.
    @exclusivity(unchecked) @usableFromInline var slots: UnsafeMutablePointer<Slot>?
    @exclusivity(unchecked) @usableFromInline var slotsUsed = false
    /// Counts flushes. Every change to a translation register flushes, so a bus built
    /// from those registers is current for as long as this stands still.
    @exclusivity(unchecked) @usableFromInline var epoch: UInt32 = 0

    @inlinable public init() {}
    deinit { free(slots) }

    @usableFromInline func allocateSlots() -> UnsafeMutablePointer<Slot> {
        let allocated = calloc(2 * Self.slotsPerPrivilege, MemoryLayout<Slot>.stride)!
            .bindMemory(to: Slot.self, capacity: 2 * Self.slotsPerPrivilege)
        slots = allocated
        return allocated
    }
    @inlinable public func flush() {
        epoch &+= 1
        if !entries.isEmpty { entries.removeAll(keepingCapacity: true) }
        if slotsUsed, let slots {
            UnsafeMutableRawPointer(slots).initializeMemory(as: UInt8.self, repeating: 0,
                                                            count: 2 * Self.slotsPerPrivilege * MemoryLayout<Slot>.stride)
            slotsUsed = false
        }
    }
    public static func == (lhs: MC68040TranslationCache, rhs: MC68040TranslationCache) -> Bool { true }

    /// Unretained reference shared by every copy of one `MC68040()` value. Copying a CPU
    /// happens on every instruction; a strong reference would retain and release each time.
    /// The cache is deliberately never freed (one small allocation per CPU created).
    @usableFromInline struct Handle: Equatable, @unchecked Sendable {
        @usableFromInline let reference: Unmanaged<MC68040TranslationCache>
        @inlinable init() { reference = .passRetained(MC68040TranslationCache()) }
        @inlinable var cache: MC68040TranslationCache { reference.takeUnretainedValue() }
        @inlinable var slots: UnsafeMutablePointer<Slot> {
            reference._withUnsafeGuaranteedRef { $0.slots ?? $0.allocateSlots() }
        }
        @inlinable var epoch: UInt32 { reference._withUnsafeGuaranteedRef { $0.epoch } }
        @inlinable static func == (lhs: Handle, rhs: Handle) -> Bool { true }
    }
}

public struct MC68040TranslatingBus<Base: M68KBus>: M68KBus {
    @usableFromInline let base: UnsafeMutablePointer<Base>
    @usableFromInline let transparent: (UInt32, UInt32, UInt32, UInt32)
    @usableFromInline var rootPointer: UInt32
    @usableFromInline let userRoot: UInt32
    @usableFromInline let supervisorRoot: UInt32
    @usableFromInline let largePages: Bool
    @usableFromInline var supervisor: Bool
    @usableFromInline var alternateFunctionCode: UInt32?
    @usableFromInline let cache: MC68040TranslationCache.Handle
    /// The front-cache half for the current privilege level.
    @usableFromInline var slots: UnsafeMutablePointer<MC68040TranslationCache.Slot>?
    @usableFromInline let pageShift: UInt32
    @usableFromInline let enabled: Bool
    /// MC68030 translation (MC68030MMU.swift): TC, and CRP and SRP as loaded. The first two
    /// of `transparent` are then TT0 and TT1.
    @usableFromInline let extended: Bool
    @usableFromInline let control: UInt32
    @usableFromInline let extendedRoots: (cpu: UInt64, supervisor: UInt64)
    /// See `translateWrite`; set by `step` and `run` for an MC68040 with TC.E set.
    @usableFromInline var defersWriteFaults = false
    @usableFromInline var pendingWrite: MC68040PendingWrite?

    @inlinable init(base: UnsafeMutablePointer<Base>, cpu: MC68040, supervisor: Bool, enabled: Bool = true) {
        self.base = base
        self.enabled = enabled
        transparent = (cpu.instructionTranslation0, cpu.instructionTranslation1, cpu.dataTranslation0, cpu.dataTranslation1)
        rootPointer = supervisor ? cpu.supervisorRootPointer : cpu.userRootPointer
        userRoot = cpu.userRootPointer
        supervisorRoot = cpu.supervisorRootPointer
        largePages = cpu.translationControl & 0x4000 != 0
        self.supervisor = supervisor
        cache = cpu.translationCache
        slots = enabled ? cache.slots.advanced(by: supervisor ? MC68040TranslationCache.slotsPerPrivilege : 0) : nil
        extended = cpu.model == .mc68030
        control = cpu.translationControl
        extendedRoots = (cpu.cpuRoot, cpu.supervisorRoot)
        pageShift = extended ? (control >> 20) & 15 : largePages ? 13 : 12
    }

    @inlinable func fault(_ address: UInt32, _ write: Bool) -> MC68040TranslationFault {
        MC68040TranslationFault(address: address, isWrite: write, supervisor: supervisor)
    }

    @inlinable func transparentRegister(_ index: Int) -> UInt32 {
        switch index {
        case 0: return transparent.0
        case 1: return transparent.1
        case 2: return transparent.2
        default: return transparent.3
        }
    }

    /// Logical to physical. The front cache answers repeated accesses to a page; the slow
    /// path applies the transparent translation registers, then the page tables.
    @inlinable @inline(__always) mutating func translate(_ address: UInt32, write: Bool) throws -> UInt32 {
        guard enabled && alternateFunctionCode == nil else { return address }
        let page = address >> pageShift
        let slot = slots.unsafelyUnwrapped.advanced(by: Int(page) & (MC68040TranslationCache.slotsPerPrivilege - 1))
        if slot.pointee.tag == page &+ 1 && (!write || slot.pointee.writeReady) {
            return slot.pointee.physicalPage | (address & ((1 << pageShift) - 1))
        }
        return try translateSlow(address, write: write)
    }

    @usableFromInline @inline(never) mutating func translateSlow(_ address: UInt32, write: Bool) throws -> UInt32 {
        if extended { return try translateSlowExtended(address, write: write) }
        let page = address >> pageShift
        let offset = address & ((1 << pageShift) - 1)
        let slot = slots.unsafelyUnwrapped.advanced(by: Int(page) & (MC68040TranslationCache.slotsPerPrivilege - 1))
        for index in 0..<4 {
            let register = transparentRegister(index)
            guard register & 0x8000 != 0 else { continue }
            let mask = (register >> 16) & 0xFF
            guard (address >> 24) | mask == (register >> 24) | mask else { continue }
            let field = (register >> 13) & 3
            guard field >= 2 || (field == 1) == supervisor else { continue }
            if write && register & 4 != 0 { throw fault(address, write) }
            // A register covers whole 16 MB blocks, so the page it matched is cacheable.
            slot.pointee.tag = page &+ 1
            slot.pointee.physicalPage = address & ~((1 << pageShift) - 1)
            slot.pointee.writeReady = register & 4 == 0
            cache.cache.slotsUsed = true
            return address
        }
        let key = UInt64(supervisor ? 1 : 0) << 32 | UInt64(page)
        var entry: MC68040TranslationCache.Entry
        if let cached = cache.cache.entries[key], !write || (cached.writable && cached.modified) {
            entry = cached
        } else {
            entry = try walk(address, write: write)
            cache.cache.entries[key] = entry
        }
        slot.pointee.tag = page &+ 1
        slot.pointee.physicalPage = entry.physicalPage
        slot.pointee.writeReady = entry.writable && entry.modified
        cache.cache.slotsUsed = true
        return entry.physicalPage | offset
    }

    @inlinable mutating func descriptor(at address: UInt32, setting bits: UInt32) throws -> UInt32 {
        let value = try base.pointee.longRead(at: address)
        if value & bits != bits { try base.pointee.writeLong(value | bits, at: address) }
        return value | bits
    }

    @inlinable mutating func walk(_ address: UInt32, write: Bool) throws -> MC68040TranslationCache.Entry {
        var writeProtected = false
        let root = try base.pointee.longRead(at: rootPointer &+ (address >> 25) * 4)
        guard root & 2 != 0 else { throw fault(address, write) }
        let rootDescriptor = try descriptor(at: rootPointer &+ (address >> 25) * 4, setting: 8)
        writeProtected = writeProtected || rootDescriptor & 4 != 0
        let pointerTable = rootDescriptor & 0xFFFF_FE00
        let pointerAddress = pointerTable &+ ((address >> 18) & 0x7F) * 4
        let pointer = try base.pointee.longRead(at: pointerAddress)
        guard pointer & 2 != 0 else { throw fault(address, write) }
        let pointerDescriptor = try descriptor(at: pointerAddress, setting: 8)
        writeProtected = writeProtected || pointerDescriptor & 4 != 0
        let pageTable = pointerDescriptor & (largePages ? 0xFFFF_FF80 : 0xFFFF_FF00)
        var pageAddress = pageTable &+ (largePages ? (address >> 13) & 0x1F : (address >> 12) & 0x3F) * 4
        var page = try base.pointee.longRead(at: pageAddress)
        if page & 3 == 2 { // indirect descriptor
            pageAddress = page & 0xFFFF_FFFC
            page = try base.pointee.longRead(at: pageAddress)
            guard page & 3 == 1 || page & 3 == 3 else { throw fault(address, write) }
        }
        guard page & 3 != 0 else { throw fault(address, write) }
        if page & 0x80 != 0 && !supervisor { throw fault(address, write) }
        writeProtected = writeProtected || page & 4 != 0
        if write && writeProtected { throw fault(address, write) }
        page = try descriptor(at: pageAddress, setting: write ? 0x18 : 0x08)
        return .init(physicalPage: page & (largePages ? 0xFFFF_E000 : 0xFFFF_F000),
                     writable: !writeProtected, modified: page & 0x10 != 0)
    }

    @inlinable @inline(__always) public mutating func readByte(at address: UInt32) throws -> UInt8 {
        try base.pointee.readByte(at: translate(address, write: false))
    }
    @inlinable @inline(__always) public mutating func readWord(at address: UInt32) throws -> UInt16 {
        try base.pointee.readWord(at: translate(address, write: false))
    }
    @inlinable @inline(__always) public mutating func longRead(at address: UInt32) throws -> UInt32 {
        try base.pointee.longRead(at: translate(address, write: false))
    }
    @inlinable @inline(__always) public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        guard let physical = try translateWrite(address, value: UInt32(value), size: 1) else { return }
        try base.pointee.writeByte(value, at: physical)
    }
    @inlinable @inline(__always) public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        guard let physical = try translateWrite(address, value: UInt32(value), size: 2) else { return }
        try base.pointee.writeWord(value, at: physical)
    }
    @inlinable @inline(__always) public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        guard let physical = try translateWrite(address, value: value, size: 4) else { return }
        try base.pointee.writeLong(value, at: physical)
    }

    /// MC68040UM 8.4.6.5, page fault example 5: a store whose translation faults does not
    /// abort its instruction; it waits in a write-back register (WB2) that the access-error
    /// handler completes. With `defersWriteFaults`, the first such store of an instruction is
    /// kept in `pendingWrite` (nil is returned, nothing is written) and the instruction runs on.
    /// A second faulting store still throws, so the instruction restarts as before.
    @inlinable @inline(__always) mutating func translateWrite(_ address: UInt32, value: UInt32, size: UInt32) throws -> UInt32? {
        guard defersWriteFaults else { return try translate(address, write: true) }
        do { return try translate(address, write: true) } catch let fault as MC68040TranslationFault {
            guard pendingWrite == nil else { throw fault }
            pendingWrite = MC68040PendingWrite(fault: fault, value: value, size: size)
            return nil
        }
    }
    @inlinable public mutating func resetDevices() { base.pointee.resetDevices() }
    @inlinable public mutating func acknowledgeBreakpoint(_ number: UInt8) -> UInt16? {
        base.pointee.acknowledgeBreakpoint(number)
    }
    @inlinable public var needsAttention: Bool { base.pointee.needsAttention }
    @inlinable public mutating func runProgress(_ executed: Int) { base.pointee.runProgress(executed) }

    /// MC68040UM 3.2.5/Table 3-2: alternate spaces bypass both TTRs and tables.
    /// The MC68030 retains its existing privilege-based translation behavior.
    @inlinable public mutating func selectFunctionCode(_ functionCode: UInt32) -> UInt32? {
        let oldCode = alternateFunctionCode ?? (supervisor ? 5 : 1)
        _ = selectTranslation(supervisor: functionCode & 4 != 0)
        let code = functionCode & 7
        alternateFunctionCode = !extended && (code & 3 == 0 || code & 3 == 3) ? code : nil
        return oldCode
    }

    @inlinable public mutating func selectTranslation(supervisor: Bool) -> Bool? {
        let oldPrivilege = self.supervisor
        self.supervisor = supervisor
        // Without the on-chip MMU (MC68020, or TC.E clear) an external MMU on the machine's
        // bus must see the privilege change too, e.g. when an exception frame is stacked.
        if !enabled { _ = base.pointee.selectTranslation(supervisor: supervisor) }
        rootPointer = supervisor ? supervisorRoot : userRoot
        if enabled { slots = cache.slots.advanced(by: supervisor ? MC68040TranslationCache.slotsPerPrivilege : 0) }
        return oldPrivilege
    }

    /// PTEST (MC68040UM 3.5): searches the TTRs and, with TC.E set, the tables of the
    /// requested privilege, reading descriptors from physical memory. Returns MMUSR:
    /// physical page | R (bit 0) on success, T (bit 1) for a TTR hit, B (bit 11) when the
    /// search bus-errors or the address is invalid. The ATC is not updated.
    @inlinable public mutating func ptest(_ address: UInt32, write: Bool, supervisor: Bool) -> UInt32? {
        let saved = (self.supervisor, rootPointer)
        defer { (self.supervisor, rootPointer) = saved }
        self.supervisor = supervisor
        rootPointer = supervisor ? supervisorRoot : userRoot
        for index in 0..<4 {
            let register = transparentRegister(index)
            guard register & 0x8000 != 0 else { continue }
            let mask = (register >> 16) & 0xFF
            guard (address >> 24) | mask == (register >> 24) | mask else { continue }
            let field = (register >> 13) & 3
            guard field >= 2 || (field == 1) == supervisor else { continue }
            return 2 | 1
        }
        guard enabled else { return (address & 0xFFFF_F000) | 1 }
        do {
            let entry = try walk(address, write: false)
            return entry.physicalPage | (entry.writable ? 0 : 4) | (entry.modified ? 0x10 : 0) | 1
        } catch {
            return 0x800
        }
    }
}
