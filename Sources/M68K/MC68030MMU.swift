// MC68030 memory management (MC68030UM section 9): PMOVE, PFLUSH, PLOAD and PTEST, the
// translation table search TC configures, and the transparent translation registers.
//
// Approximations: the bus does not tell instruction fetches from data accesses, so a table
// indexed by function code (TC.FCL) is entered with the data space's code, and a transparent
// translation register applies when its function code field matches the data or the program
// space of the current privilege level. The address translation cache is the host cache of
// MC68040MMU.swift: it has no capacity, every load of a translation register flushes it
// whatever the FD bit says, and PFLUSH flushes all of it. PTEST level 0 searches the tables
// (without updating them) instead of looking in the cache.

/// What a search of MC68030 translation tables found. `status` has MMUSR's layout: B $8000,
/// L $4000, S $2000, W $0800, I $0400, M $0200, T $0040 and the number of levels in bits 2–0.
@usableFromInline struct MC68030TableSearch {
    @usableFromInline var status: UInt16 = 0
    /// The physical address, valid when `status` has none of B, L and I.
    @usableFromInline var physical: UInt32 = 0
    /// Where the last descriptor read is.
    @usableFromInline var descriptor: UInt32 = 0
    @inlinable init() {}
}

extension MC68040TranslatingBus {
    /// Whether TT0 or TT1 maps an access transparently. `cacheable` is false when a
    /// matching register is for reads only or writes only: the page then translates
    /// differently in the two directions and cannot go into the front cache.
    @inlinable func transparentlyTranslated(_ address: UInt32, functionCode: UInt32, orProgramSpace: Bool,
                                            write: Bool) -> (matches: Bool, cacheable: Bool) {
        var cacheable = true
        for index in 0..<2 {
            let register = transparentRegister(index)
            guard register & 0x8000 != 0 else { continue }
            let mask = (register >> 16) & 0xFF
            guard (address >> 24) | mask == (register >> 24) | mask else { continue }
            let ignored = register & 7, code = (register >> 4) & 7
            guard (functionCode ^ code) & ~ignored & 7 == 0
                || (orProgramSpace && ((functionCode &+ 1) ^ code) & ~ignored & 7 == 0) else { continue }
            if register & 0x0100 == 0 { // RWM clear: R/W selects reads (1) or writes (0).
                cacheable = false
                guard (register & 0x0200 != 0) != write else { continue }
            }
            return (true, cacheable)
        }
        return (false, cacheable)
    }

    /// A descriptor's first long, and its second if it is a long-format one (else the
    /// first again, so that the address field is in the second either way); nil on a bus error.
    @inlinable mutating func readDescriptor(at location: UInt32, long: Bool) -> (UInt32, UInt32)? {
        do {
            let first = try base.pointee.readLong(at: location)
            guard long else { return (first, first) }
            return (first, try base.pointee.readLong(at: location &+ 4))
        } catch {
            return nil
        }
    }

    /// Searches the tables from CRP, or SRP for a supervisor function code when TC.SRE is
    /// set: an optional level indexed by the function code, then one per nonzero TIA–TID
    /// field, with short or long descriptors, limits, early termination, and an indirect
    /// descriptor at the last level. `levels` stops the search after that many descriptors
    /// (PTEST); `updating` sets U on the way and M on the page descriptor for a write.
    /// A root pointer or an early-termination descriptor of the page type maps the rest of
    /// the logical address onto its address; the result is kept to the page size, as the
    /// MC68030's cache keeps only a page frame.
    @inlinable mutating func searchTables(_ address: UInt32, functionCode: UInt32, write: Bool,
                                          levels: Int, updating: Bool) -> MC68030TableSearch {
        var result = MC68030TableSearch()
        let privileged = functionCode & 4 != 0
        let root = control & 0x0200_0000 != 0 && privileged ? extendedRoots.supervisor : extendedRoots.cpu
        var limit = UInt32(truncatingIfNeeded: root >> 32) // L/U and limit of the descriptor that led here
        var limited = true
        var type = limit & 3
        var table = UInt32(truncatingIfNeeded: root) & 0xFFFF_FFF0
        var consumed = (control >> 16) & 15
        if type == 1 {
            result.physical = ((address << consumed) >> consumed) &+ table
            return result
        }
        guard type != 0 else {
            result.status = 0x0400
            return result
        }
        var stage = control & 0x0100_0000 != 0 ? -1 : 0 // -1: the function code level
        var protected = false
        while true {
            var index = functionCode & 7
            var last = false
            if stage >= 0 {
                let width = (control >> UInt32(12 - 4 * stage)) & 15
                index = width == 0 ? 0 : (address << consumed) >> (32 - width)
                consumed += width
                last = stage == 3 || (control >> UInt32(8 - 4 * stage)) & 15 == 0
            }
            if limited {
                let bound = (limit >> 16) & 0x7FFF
                if limit & 0x8000_0000 != 0 ? index < bound : index > bound {
                    result.status |= 0x4400
                    break
                }
            }
            var long = type == 3
            var location = table &+ index * (long ? 8 : 4)
            guard var (first, second) = readDescriptor(at: location, long: long) else {
                result.status |= 0x8400
                break
            }
            result.descriptor = location
            result.status += 1
            if last && first & 3 >= 2 {
                // Indirect: the address of the page descriptor, short (2) or long (3).
                long = first & 3 == 3
                location = second & 0xFFFF_FFFC
                guard let page = readDescriptor(at: location, long: long) else {
                    result.status |= 0x8400
                    break
                }
                (first, second) = page
                result.descriptor = location
                result.status += 1
                if first & 3 != 1 {
                    result.status |= 0x0400
                    break
                }
            }
            if first & 3 == 0 {
                result.status |= 0x0400
                break
            }
            if long && first & 0x0100 != 0 && !privileged { result.status |= 0x2000 }
            if first & 4 != 0 {
                protected = true
                result.status |= 0x0800
            }
            if first & 3 == 1 {
                if updating && result.status & 0x2000 == 0 {
                    let history: UInt32 = write && !protected ? 0x18 : 0x08
                    if first & history != history {
                        first |= history
                        try? base.pointee.writeLong(first, at: location)
                    }
                }
                if first & 0x10 != 0 { result.status |= 0x0200 }
                let rest = consumed >= 32 ? 0 : (address << consumed) >> consumed
                result.physical = ((second & 0xFFFF_FF00) &+ rest) & ~((1 << pageShift) - 1) | address & ((1 << pageShift) - 1)
                break
            }
            if updating && first & 8 == 0 { try? base.pointee.writeLong(first | 8, at: location) }
            if Int(result.status & 7) == levels { break }
            table = second & 0xFFFF_FFF0
            type = first & 3
            limited = long
            limit = first
            stage += 1
        }
        return result
    }

    /// The slow path of `translate` for an MC68030: TT0 and TT1, then the tables.
    @usableFromInline @inline(never) mutating func translateSlowExtended(_ address: UInt32, write: Bool) throws -> UInt32 {
        let page = address >> pageShift
        let offset = address & ((1 << pageShift) - 1)
        let slot = slots.unsafelyUnwrapped.advanced(by: Int(page) & (MC68040TranslationCache.slotsPerPrivilege - 1))
        let functionCode: UInt32 = supervisor ? 5 : 1
        let direct = transparentlyTranslated(address, functionCode: functionCode, orProgramSpace: true, write: write)
        var entry = MC68040TranslationCache.Entry(physicalPage: address & ~((1 << pageShift) - 1), writable: true, modified: true)
        if !direct.matches {
            let key = UInt64(supervisor ? 1 : 0) << 32 | UInt64(page)
            if let cached = cache.cache.entries[key], !write || (cached.writable && cached.modified) {
                entry = cached
            } else {
                let found = searchTables(address, functionCode: functionCode, write: write, levels: 7, updating: true)
                guard found.status & 0xE400 == 0, !write || found.status & 0x0800 == 0 else { throw fault(address, write) }
                entry = .init(physicalPage: found.physical & ~((1 << pageShift) - 1),
                              writable: found.status & 0x0800 == 0, modified: found.status & 0x0200 != 0)
                cache.cache.entries[key] = entry
            }
        }
        if direct.cacheable {
            slot.pointee.tag = page &+ 1
            slot.pointee.physicalPage = entry.physicalPage
            slot.pointee.writeReady = entry.writable && entry.modified
            cache.cache.slotsUsed = true
        }
        return entry.physicalPage | offset
    }

    @inlinable public mutating func searchTranslationTables(for address: UInt32, functionCode: UInt32, levels: Int,
                                                            write: Bool, updating: Bool) -> (status: UInt16, descriptor: UInt32)? {
        guard extended else { return nil }
        if levels == 0 {
            if transparentlyTranslated(address, functionCode: functionCode, orProgramSpace: false, write: write).matches {
                return (0x0040, 0)
            }
            return (searchTables(address, functionCode: functionCode, write: write, levels: 7, updating: false).status & 0xFFF8, 0)
        }
        let found = searchTables(address, functionCode: functionCode, write: write, levels: levels, updating: updating)
        return (found.status, found.descriptor)
    }
}

extension MC68040 {
    /// The MC68030's $F000–$F03F instructions (privileged). PMOVE to and from TC, SRP, CRP,
    /// TT0, TT1 and MMUSR; loading TC with E set and a page size below 256 bytes, a zero
    /// TIA or fields that do not add up to 32 bits, or a root pointer with DT 0, stores the
    /// value (TC with E clear) and takes the MMU configuration exception (vector 56).
    /// PFLUSHA and PFLUSH, PLOADR/PLOADW, and PTESTR/PTESTW, which sets MMUSR and with an
    /// address register operand returns the address of the last descriptor. Other encodings
    /// and operands other than control alterable ones are line F (vector 11).
    @usableFromInline mutating func memoryManagementInstruction<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32, memory: inout Bus) throws {
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let word = try memory.readAlignedWord(at: programCounter)
        var cursor = programCounter &+ 2
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let controlAlterable = mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 1)
        let selector = (word >> 10) & 7
        // The function code operand of PFLUSH, PLOAD and PTEST.
        var functionCode: UInt32?
        switch word & 0x1F {
        case 0x10...0x17: functionCode = UInt32(word & 7)
        case 0x08...0x0F: functionCode = self[data: Int(word & 7)] & 7
        case 0: functionCode = sourceFunctionCode
        case 1: functionCode = destinationFunctionCode
        default: break
        }
        // PMOVE's operand size; 0 when the word is not a PMOVE.
        var size = 0
        switch word >> 13 {
        case 0 where word & 0xFF == 0 && (selector == 2 || selector == 3): size = 4
        case 2 where word & 0xFF == 0: size = selector == 0 ? 4 : selector == 2 || selector == 3 ? 8 : 0
        case 3 where word & 0x1DFF == 0: size = 2
        default: break
        }
        if size != 0 && controlAlterable {
            guard case .memory(let address) = try operand(mode: mode, register: register, size: size, cursor: &cursor,
                                                          opcode: opcode, memory: &memory) else { return }
            programCounter = cursor
            if word & 0x0200 != 0 {
                switch (word >> 13, selector) {
                case (0, 2): try Self.writeOperandLong(instructionTranslation0, at: address, memory: &memory)
                case (0, _): try Self.writeOperandLong(instructionTranslation1, at: address, memory: &memory)
                case (2, 0): try Self.writeOperandLong(translationControl, at: address, memory: &memory)
                case (2, _):
                    let root = selector == 2 ? supervisorRoot : cpuRoot
                    try Self.writeOperandLong(UInt32(truncatingIfNeeded: root >> 32), at: address, memory: &memory)
                    try Self.writeOperandLong(UInt32(truncatingIfNeeded: root), at: address &+ 4, memory: &memory)
                default: try Self.writeOperandWord(UInt16(truncatingIfNeeded: mmuStatusRegister), at: address, memory: &memory)
                }
                return
            }
            var valid = true
            switch (word >> 13, selector) {
            case (0, 2): instructionTranslation0 = try Self.readOperandLong(at: address, memory: &memory) & 0xFFFF_8777
            case (0, _): instructionTranslation1 = try Self.readOperandLong(at: address, memory: &memory) & 0xFFFF_8777
            case (2, 0):
                var value = try Self.readOperandLong(at: address, memory: &memory) & 0x83FF_FFFF
                if value & 0x8000_0000 != 0 {
                    var bits = ((value >> 20) & 15) + ((value >> 16) & 15)
                    for shift in stride(from: UInt32(12), through: 0, by: -4) {
                        if (value >> shift) & 15 == 0 { break }
                        bits += (value >> shift) & 15
                    }
                    valid = (value >> 20) & 15 >= 8 && (value >> 12) & 15 != 0 && bits == 32
                    if !valid { value &= 0x7FFF_FFFF }
                }
                translationControl = value
            case (2, _):
                let upper = try Self.readOperandLong(at: address, memory: &memory) & 0xFFFF_0003
                let lower = try Self.readOperandLong(at: address &+ 4, memory: &memory) & 0xFFFF_FFF0
                if selector == 2 { supervisorRoot = UInt64(upper) << 32 | UInt64(lower) }
                else { cpuRoot = UInt64(upper) << 32 | UInt64(lower) }
                valid = upper & 3 != 0
            default:
                mmuStatusRegister = UInt32(try Self.readOperandWord(at: address, memory: &memory)) & 0xEE47
                return
            }
            translationCache.cache.flush()
            if !valid {
                try enterFormat2Exception(vector: 56, savedPC: cursor, instructionAddress: instructionAddress, memory: &memory)
            }
        } else if word == 0x2400 {
            translationCache.cache.flush()
            programCounter = cursor
        } else if word & 0xF700 == 0x3000, functionCode != nil, word & 0x0800 == 0 || controlAlterable {
            if word & 0x0800 != 0 {
                _ = try operand(mode: mode, register: register, size: 4, cursor: &cursor, opcode: opcode, memory: &memory)
            }
            translationCache.cache.flush()
            programCounter = cursor
        } else if word & 0xFDE0 == 0x2000, let functionCode, controlAlterable {
            guard case .memory(let address) = try operand(mode: mode, register: register, size: 4, cursor: &cursor,
                                                          opcode: opcode, memory: &memory) else { return }
            _ = memory.searchTranslationTables(for: address, functionCode: functionCode, levels: 7,
                                               write: word & 0x0200 == 0, updating: true)
            programCounter = cursor
        } else if word >> 13 == 4, let functionCode, controlAlterable, selector != 0 || word & 0x0100 == 0 {
            guard case .memory(let address) = try operand(mode: mode, register: register, size: 4, cursor: &cursor,
                                                          opcode: opcode, memory: &memory) else { return }
            let found = memory.searchTranslationTables(for: address, functionCode: functionCode, levels: Int(selector),
                                                       write: word & 0x0200 == 0, updating: false)
            mmuStatusRegister = UInt32(found?.status ?? 0)
            if word & 0x0100 != 0 { self[address: Int((word >> 5) & 7)] = found?.descriptor ?? 0 }
            programCounter = cursor
        } else {
            try enterShortException(vector: 11, savedPC: instructionAddress, memory: &memory)
        }
    }
}
