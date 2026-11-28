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
    @usableFromInline var entries: [UInt64: Entry] = [:]
    @usableFromInline struct Slot {
        @usableFromInline var key: UInt64 = .max
        @usableFromInline var entry = Entry(physicalPage: 0, writable: false, modified: false)
        @inlinable init() {}
    }
    @usableFromInline let slots: UnsafeMutablePointer<Slot>

    @inlinable public init() {
        slots = .allocate(capacity: 256)
        slots.initialize(repeating: Slot(), count: 256)
    }
    deinit {
        slots.deinitialize(count: 256)
        slots.deallocate()
    }
    @inlinable public func flush() {
        if !entries.isEmpty {
            entries.removeAll(keepingCapacity: true)
            for index in 0..<256 { slots[index].key = .max }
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
        @inlinable var slots: UnsafeMutablePointer<Slot> { reference._withUnsafeGuaranteedRef { $0.slots } }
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
    @usableFromInline let cache: MC68040TranslationCache.Handle
    @usableFromInline let slots: UnsafeMutablePointer<MC68040TranslationCache.Slot>
    @usableFromInline let enabled: Bool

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
        slots = cache.slots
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

    @inlinable mutating func translate(_ address: UInt32, write: Bool) throws -> UInt32 {
        guard enabled else { return address }
        for index in 0..<4 {
            let register = transparentRegister(index)
            guard register & 0x8000 != 0 else { continue }
            let mask = (register >> 16) & 0xFF
            guard (address >> 24) | mask == (register >> 24) | mask else { continue }
            let field = (register >> 13) & 3
            guard field >= 2 || (field == 1) == supervisor else { continue }
            if write && register & 4 != 0 { throw fault(address, write) }
            return address
        }
        let pageShift: UInt32 = largePages ? 13 : 12
        let key = UInt64(supervisor ? 1 : 0) << 32 | UInt64(address >> pageShift)
        let offset = address & ((1 << pageShift) - 1)
        // Front cache avoids hashing on repeated instruction/data page accesses. Keep
        // the backing cache so collisions do not change guest-visible flush semantics.
        let slot = slots.advanced(by: Int(key & 255))
        if slot.pointee.key == key {
            let entry = slot.pointee.entry
            if !write || (entry.writable && entry.modified) { return entry.physicalPage | offset }
        }
        if let entry = cache.cache.entries[key], !write || (entry.writable && entry.modified) {
            slot.pointee.key = key
            slot.pointee.entry = entry
            return entry.physicalPage | offset
        }
        let entry = try walk(address, write: write)
        cache.cache.entries[key] = entry
        slot.pointee.key = key
        slot.pointee.entry = entry
        return entry.physicalPage | offset
    }

    @inlinable mutating func descriptor(at address: UInt32, setting bits: UInt32) throws -> UInt32 {
        let value = try base.pointee.readLong(at: address)
        if value & bits != bits { try base.pointee.writeLong(value | bits, at: address) }
        return value | bits
    }

    @inlinable mutating func walk(_ address: UInt32, write: Bool) throws -> MC68040TranslationCache.Entry {
        var writeProtected = false
        let root = try base.pointee.readLong(at: rootPointer &+ (address >> 25) * 4)
        guard root & 2 != 0 else { throw fault(address, write) }
        let rootDescriptor = try descriptor(at: rootPointer &+ (address >> 25) * 4, setting: 8)
        writeProtected = writeProtected || rootDescriptor & 4 != 0
        let pointerTable = rootDescriptor & 0xFFFF_FE00
        let pointerAddress = pointerTable &+ ((address >> 18) & 0x7F) * 4
        let pointer = try base.pointee.readLong(at: pointerAddress)
        guard pointer & 2 != 0 else { throw fault(address, write) }
        let pointerDescriptor = try descriptor(at: pointerAddress, setting: 8)
        writeProtected = writeProtected || pointerDescriptor & 4 != 0
        let pageTable = pointerDescriptor & (largePages ? 0xFFFF_FF80 : 0xFFFF_FF00)
        var pageAddress = pageTable &+ (largePages ? (address >> 13) & 0x1F : (address >> 12) & 0x3F) * 4
        var page = try base.pointee.readLong(at: pageAddress)
        if page & 3 == 2 { // indirect descriptor
            pageAddress = page & 0xFFFF_FFFC
            page = try base.pointee.readLong(at: pageAddress)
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

    @inlinable public mutating func readByte(at address: UInt32) throws -> UInt8 {
        try base.pointee.readByte(at: translate(address, write: false))
    }
    @inlinable public mutating func readWord(at address: UInt32) throws -> UInt16 {
        try base.pointee.readWord(at: translate(address, write: false))
    }
    @inlinable public mutating func readLong(at address: UInt32) throws -> UInt32 {
        try base.pointee.readLong(at: translate(address, write: false))
    }
    @inlinable public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        try base.pointee.writeByte(value, at: translate(address, write: true))
    }
    @inlinable public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try base.pointee.writeWord(value, at: translate(address, write: true))
    }
    @inlinable public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try base.pointee.writeLong(value, at: translate(address, write: true))
    }
    @inlinable public mutating func resetDevices() { base.pointee.resetDevices() }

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
