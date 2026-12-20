// Compiled blocks for `MC68040.run`: runs of the instructions MC68040BlockCompiler compiles,
// found by their address and checked against memory before each run.

#if arch(arm64)
/// The C entry points compiled code calls; each finds the cache from its context pointer.
private let blockLoad: @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32) -> UInt64 = { context, address, info in
    Unmanaged<MC68040BlockCache>.fromOpaque(context)._withUnsafeGuaranteedRef { $0.loader(address, info) }
}
private let blockInterpret: @convention(c) (UnsafeMutableRawPointer, UInt32) -> UInt32 = { context, index in
    Unmanaged<MC68040BlockCache>.fromOpaque(context)._withUnsafeGuaranteedRef { $0.interpreter(index) }
}
private let blockControl: @convention(c) (UnsafeMutableRawPointer, UInt32) -> UInt32 = { context, control in
    Unmanaged<MC68040BlockCache>.fromOpaque(context)._withUnsafeGuaranteedRef { $0.controlRegister(control) }
}
private let blockStore: @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32, UInt32) -> UInt32 = { context, address, value, info in
    Unmanaged<MC68040BlockCache>.fromOpaque(context)._withUnsafeGuaranteedRef { $0.storer(address, value, info) }
}
#endif

/// The blocks one processor has compiled. Passed to `MC68040.run(…, blocks:)`, it lets the
/// run loop execute a run of compiled instructions as host code instead of one at a time.
/// A block stops where the run's limit falls (it is given the limit). Its words are checked
/// against memory before every use (by page version, or read again as the interpreter would
/// fetch them), so code the guest rewrote is compiled again.
///
/// Compiled code reads and writes memory through the run's own bus (translation included),
/// telling the bus before each access how many of the run's instructions are done, as the
/// interpreter does. An access that throws ends the block before its instruction, with
/// nothing of that instruction kept but the accesses already made, and the run loop throws
/// the error as the interpreter would have. A store whose translation faults while the 68040
/// holds such stores back (`defersWriteFaults`) is held back as the interpreter holds it: the
/// instruction completes, the block ends, and the run loop takes the access fault. After an instruction that made the bus need
/// attention, or wrote into the block's own words, the block ends. Only a store at the
/// addresses the block runs from counts as one into its words: a store through another
/// address of the same memory (an alias in the machine's map, or a second mapping of the
/// page) reaches the block's later instructions only once the block has ended, as a store
/// does not reach the 68040's own instruction cache.
/// On hosts other than arm64 the initializer fails and nothing changes.
public final class MC68040BlockCache: @unchecked Sendable {
    @usableFromInline struct Slot {
        @usableFromInline var pc: UInt32 = 1          // odd: never an instruction address
        @usableFromInline var supervisor = false
        @usableFromInline var count: UInt8 = 0        // instructions; 0: nothing worth compiling here
        @usableFromInline var words: UInt8 = 0
        @usableFromInline var entry: UInt = 0
        /// The 4 KB physical page of the words and its `codeVersion` when they last matched
        /// memory; `versioned` false when the bus gave none.
        @usableFromInline var codePage: UInt32 = 0
        @usableFromInline var version: UInt64 = 0
        @usableFromInline var versioned = false
        /// The first word, also in `words`: kept here so that a lookup reads only the slot.
        @usableFromInline var opcode: UInt16 = 0
        @usableFromInline init(pc: UInt32 = 1, supervisor: Bool = false, count: UInt8 = 0, words: UInt8 = 0, entry: UInt = 0,
                               opcode: UInt16 = 0) {
            self.pc = pc; self.supervisor = supervisor; self.count = count; self.words = words; self.entry = entry
            self.opcode = opcode
        }
    }

    /// A compiled block: the register block and the cache in, instructions done out.
    @usableFromInline typealias Entry = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?, UInt32) -> UInt32
    @usableFromInline static let slotBits = 19
    @usableFromInline static let longest = 32
    @usableFromInline let slots: UnsafeMutablePointer<Slot>
    @usableFromInline let words: UnsafeMutablePointer<UInt16>
    @usableFromInline let registers = MC68040RegisterBlock()
    #if arch(arm64)
    private let arena: CodeArena
    private var generation = 0
    /// The compiler's working arrays and the words gathered for a block, kept from one
    /// compile to the next.
    private var scratch = MC68040BlockCompiler.Scratch()
    @usableFromInline var gathered: [UInt16] = []
    #endif

    /// While a block runs: the run's bus, how many of the run's instructions were done
    /// before the block, and the addresses of the block's words.
    @exclusivity(unchecked) @usableFromInline var bus: UnsafeMutableRawPointer?
    @exclusivity(unchecked) @usableFromInline var executedBefore = 0
    @exclusivity(unchecked) @usableFromInline var codeLow: UInt32 = 0, codeHigh: UInt32 = 0
    /// The error an access of the block threw, for the run loop to throw at that instruction.
    @exclusivity(unchecked) @usableFromInline var fault: (any Error)?
    /// The memory helpers for the bus type `busType` (made by `bind`).
    @usableFromInline var busType: ObjectIdentifier?
    /// Not optional, and not checked for exclusive access: an optional function is stored
    /// generalized and read back through a thunk made for every call.
    @exclusivity(unchecked) @usableFromInline var loader: (UInt32, UInt32) -> UInt64 = { _, _ in 1 << 32 }
    @exclusivity(unchecked) @usableFromInline var storer: (UInt32, UInt32, UInt32) -> UInt32 = { _, _, _ in 1 }
    @exclusivity(unchecked) @usableFromInline var interpreter: (UInt32) -> UInt32 = { _ in 1 }
    /// While a block runs: the processor it runs for (the interpreter helper works on it).
    @exclusivity(unchecked) @usableFromInline var processor: UnsafeMutablePointer<MC68040>?

    @usableFromInline var compiledCount = 0, runCount = 0, instructionCount = 0, interpretedCount = 0, chainCount = 0
    /// Whether a block goes straight on into the next compiled one (see `run`). Same result
    /// either way; off is the reference, and what MC68040s without efficiency get.
    public var chaining = false
    /// Whether compiled loads and stores use the bus's `directMemory()` themselves for pages
    /// an access through the bus has shown to be plain memory (see `MC68040BlockCompiler.load`).
    /// Same result either way; off is the reference.
    /// Code is compiled for one setting: changing it forgets every block.
    public var directMemoryAccess = false {
        didSet {
            #if arch(arm64)
            if directMemoryAccess != oldValue { slots.update(repeating: Slot(), count: 1 << Self.slotBits) }
            #endif
        }
    }
    /// The direct memory the table was filled for, the translation epoch it holds for, and a
    /// counter for pages the bus keeps none for.
    @usableFromInline var directBase: UnsafeMutableRawPointer?
    @usableFromInline var directStart: UInt32 = 0, directBytes: UInt32 = 0
    @usableFromInline var directCounters: UnsafeMutablePointer<UInt32>?
    @usableFromInline var directEpoch: UInt32 = 0
    /// The translation cache that epoch counts for: every processor's starts again at 0, so a
    /// table filled for one processor must not be taken as current for another.
    @usableFromInline var directCache: UnsafeMutableRawPointer?
    @usableFromInline let spareCounter = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
    /// Blocks entered straight from the block before them (chaining), without the run loop.
    public var chained: Int { chainCount }
    /// Stores compiled code made straight into the bus's direct memory.
    public var directStores: Int { directStoreCount }
    @usableFromInline var directStoreCount = 0
    /// Of `instructions`, those a block ran by calling the interpreter (not compiled).
    public var interpreted: Int { interpretedCount }
    /// Blocks compiled, runs of them and instructions they completed.
    public var compiled: Int { compiledCount }
    public var runs: Int { runCount }
    public var instructions: Int { instructionCount }

    public init?() {
        #if arch(arm64)
        guard let arena = CodeArena() else { return nil }
        self.arena = arena
        slots = .allocate(capacity: 1 << Self.slotBits)
        slots.initialize(repeating: Slot(), count: 1 << Self.slotBits)
        words = .allocate(capacity: (1 << Self.slotBits) * Self.longest)
        words.initialize(repeating: 0, count: (1 << Self.slotBits) * Self.longest)
        registers.setHelper(MC68040BlockCompiler.loadHelper, unsafeBitCast(blockLoad, to: UInt.self))
        registers.setHelper(MC68040BlockCompiler.storeHelper, unsafeBitCast(blockStore, to: UInt.self))
        registers.setHelper(MC68040BlockCompiler.interpretHelper, unsafeBitCast(blockInterpret, to: UInt.self))
        registers.setHelper(MC68040BlockCompiler.controlHelper, unsafeBitCast(blockControl, to: UInt.self))
        #else
        return nil
        #endif
    }

    deinit {
        spareCounter.deallocate()
        slots.deallocate()
        words.deallocate()
    }

    /// For every opcode: the words of the compiled instruction it starts, 0 for none.
    @usableFromInline static let lengths: [UInt8] = {
        #if arch(arm64)
        (0...0xFFFF).map { UInt8(MC68040BlockCompiler.length(UInt16($0))) }
        #else
        [UInt8](repeating: 0, count: 0x1_0000)
        #endif
    }()

    /// Whether an instruction starting with `opcode` is compiled.
    @inlinable static func compilable(_ opcode: UInt16) -> Bool { lengths[Int(opcode)] != 0 }

    /// The memory helpers, for a run whose bus is `MC68040TranslatingBus<Base>`.
    @inlinable func bind<Base: M68KBus>(_: Base.Type) {
        typealias Bus = MC68040TranslatingBus<Base>
        loader = { [unowned(unsafe) self] address, info in
            let bus = self.bus.unsafelyUnwrapped.assumingMemoryBound(to: Bus.self)
            bus.pointee.runProgress(self.executedBefore + Int(info >> 8))
            // MOVES: the access in the space SFC names, the current one restored after it.
            let alternate = info & 8 != 0
            let saved = alternate ? bus.pointee.selectFunctionCode(self.processor.unsafelyUnwrapped.pointee.sourceFunctionCode) : nil
            defer { if let saved { _ = bus.pointee.selectFunctionCode(saved) } }
            do {
                let value: UInt32
                switch info & 7 {
                case 1: value = UInt32(try bus.pointee.readByte(at: address))
                case 2: value = UInt32(try MC68040.readOperandWord(at: address, memory: &bus.pointee))
                default: value = try MC68040.readOperandLong(at: address, memory: &bus.pointee)
                }
                if self.directBase != nil && !alternate { self.fillDirect(bus, address: address, write: false) }
                return UInt64(value) | (bus.pointee.needsAttention ? 1 << 33 : 0)
            } catch {
                self.fault = error
                return 1 << 32
            }
        }
        storer = { [unowned(unsafe) self] address, value, info in
            let bus = self.bus.unsafelyUnwrapped.assumingMemoryBound(to: Bus.self)
            bus.pointee.runProgress(self.executedBefore + Int(info >> 8))
            let size = info & 7
            let alternate = info & 8 != 0
            let saved = alternate ? bus.pointee.selectFunctionCode(self.processor.unsafelyUnwrapped.pointee.destinationFunctionCode) : nil
            defer { if let saved { _ = bus.pointee.selectFunctionCode(saved) } }
            do {
                switch size {
                case 1: try bus.pointee.writeByte(UInt8(truncatingIfNeeded: value), at: address)
                case 2: try MC68040.writeOperandWord(UInt16(truncatingIfNeeded: value), at: address, memory: &bus.pointee)
                default: try MC68040.writeOperandLong(value, at: address, memory: &bus.pointee)
                }
            } catch {
                self.fault = error
                return 1
            }
            // A store whose translation faulted and that the 68040 holds back in a write-back
            // register (`defersWriteFaults`): the instruction completes, the block ends after
            // it, and the run loop takes the access fault as the interpreter does.
            if bus.pointee.pendingWrite != nil { return 2 }
            let ownCode = address < self.codeHigh && address &+ size > self.codeLow
            if self.directBase != nil && !ownCode && !alternate { self.fillDirect(bus, address: address, write: true) }
            return bus.pointee.needsAttention || ownCode ? 2 : 0
        }
        interpreter = { [unowned(unsafe) self] index in
            // Exactly what the run loop does for an instruction it does not run as a block:
            // the registers back into the processor, `execute`, the registers out again.
            let bus = self.bus.unsafelyUnwrapped.assumingMemoryBound(to: Bus.self)
            let cpu = self.processor.unsafelyUnwrapped
            bus.pointee.runProgress(self.executedBefore + Int(index))
            self.registers.store(into: &cpu.pointee)
            // A store the 68040 holds back is left in the bus's `pendingWrite`, as in the run
            // loop: the block ends after this instruction and the run loop takes it.
            do {
                try cpu.pointee.execute(memory: &bus.pointee)
            } catch {
                self.fault = error
                return 1
            }
            cpu.pointee.instructionException = 0
            self.registers.load(from: cpu.pointee)
            self.interpretedCount &+= 1
            // An instruction that changed the translation (MOVEC, PFLUSH) empties the table.
            if bus.pointee.cache.epoch != self.directEpoch { self.flushDirect() }
            return 0
        }
        busType = ObjectIdentifier(Base.self)
    }

    /// Empties the direct memory table.
    @inlinable func flushDirect() {
        registers.base.advanced(by: MC68040RegisterBlock.directTableOffset).initializeMemory(
            as: UInt8.self, repeating: 0, count: MC68040RegisterBlock.directEntries * MC68040RegisterBlock.directEntryBytes)
    }

    /// After an access to `address` through the bus succeeded: when it lies in plain memory,
    /// its logical page goes into the direct table for reading, or for writing too once a
    /// store there succeeded (so the translation already allows it, with its history bits
    /// set). Only whole 4 KB pages of the direct memory are entered.
    @inlinable func fillDirect<Base: M68KBus>(_ bus: UnsafeMutablePointer<MC68040TranslatingBus<Base>>, address: UInt32, write: Bool) {
        guard let base = directBase, bus.pointee.alternateFunctionCode == nil,
              let physical = try? bus.pointee.translate(address, write: write) else { return }
        let offset = physical &- directStart
        guard offset < directBytes, directBytes - (offset & ~0xFFF) >= 0x1000 else { return }
        let page = address >> 12
        let tag = page << 1 &+ (bus.pointee.supervisor ? 2 : 1)
        let entry = registers.base.advanced(by: MC68040RegisterBlock.directTableOffset
                                            + Int(page & UInt32(MC68040RegisterBlock.directEntries - 1)) * MC68040RegisterBlock.directEntryBytes)
        if entry.load(as: UInt32.self) != tag {
            entry.storeBytes(of: 0, toByteOffset: 4, as: UInt32.self)
            entry.storeBytes(of: UInt(bitPattern: base + Int(offset & ~0xFFF)), toByteOffset: 8, as: UInt.self)
            let counter = directCounters.map { $0 + Int(offset >> 12) } ?? spareCounter
            entry.storeBytes(of: UInt(bitPattern: counter), toByteOffset: 16, as: UInt.self)
            entry.storeBytes(of: tag, as: UInt32.self)
        }
        if write { entry.storeBytes(of: tag, toByteOffset: 4, as: UInt32.self) }
    }

    /// MOVEC's value of control register `control` (one of `MC68040BlockCompiler
    /// .controlRegisters`), in supervisor mode: the processor's own, except the active stack
    /// pointer, which the register block holds as A7 while the block runs.
    @usableFromInline func controlRegister(_ control: UInt32) -> UInt32 {
        let cpu = processor.unsafelyUnwrapped
        let master = cpu.pointee.status & 0x1000 != 0
        switch control {
        case 0x000: return cpu.pointee.sourceFunctionCode
        case 0x001: return cpu.pointee.destinationFunctionCode
        case 0x002: return cpu.pointee.cacheControlRegister
        case 0x003: return cpu.pointee.translationControlRegister
        case 0x004: return cpu.pointee.instructionTransparentTranslationRegister0
        case 0x005: return cpu.pointee.instructionTransparentTranslationRegister1
        case 0x006: return cpu.pointee.dataTransparentTranslationRegister0
        case 0x007: return cpu.pointee.dataTransparentTranslationRegister1
        case 0x800: return cpu.pointee.userStackPointer
        case 0x801: return cpu.pointee.vectorBaseRegister
        case 0x803: return master ? registers[address: 7] : cpu.pointee.masterStackPointer
        case 0x804: return master ? cpu.pointee.interruptStackPointer : registers[address: 7]
        case 0x805: return cpu.pointee.mmuStatusRegister
        case 0x806: return cpu.pointee.userRootPointer
        default: return cpu.pointee.supervisorRootPointer
        }
    }

    /// The error a block's access threw, once: the run loop throws it as the instruction at
    /// the PC would have, the block's instructions before it being done.
    @inlinable func takeFault() -> (any Error)? {
        guard let error = fault else { return nil }
        fault = nil
        return error
    }

    /// Run the block at the processor's PC, whose first word is `opcode`, if there is one
    /// of at most `limit` instructions; `executed` of the run's instructions are done. The
    /// result is how many it completed; 0 when there was none (or its first instruction
    /// must be left to the interpreter), and the caller runs the instruction itself. After
    /// a run, `takeFault()` is the error an access threw, if any.
    ///
    /// With `chaining`, a block that ends where another block is already compiled, on a page
    /// unchanged since, goes straight on into it, the registers staying in the register block:
    /// the run loop's fetch, checks and the copies of the registers are made once for the
    /// chain. It chains only where the run loop would itself run that block next: no fault,
    /// no device asking for attention, the same interrupt mask and privilege level, no trace,
    /// not stopped, the same translation, room left in the limit and no host routine claiming
    /// the next instruction. A miss costs a table compare: nothing is fetched or compiled.
    @inlinable func run<Base: M68KBus, Routines: M68KHostRoutines>(_ cpu: inout MC68040, opcode: UInt16, limit: Int, executed: Int,
                                                                  memory: inout MC68040TranslatingBus<Base>, routines: Routines,
                                                                  chaining: Bool) -> Int {
        #if arch(arm64)
        guard var found = block(at: cpu.programCounter, opcode: opcode, supervisor: cpu.status & 0x2000 != 0,
                                limit: limit, memory: &memory) else { return 0 }
        if busType != ObjectIdentifier(Base.self) { bind(Base.self) }
        let context = cpu.status & 0x2700
        let epoch = memory.cache.epoch
        registers.load(from: cpu)
        let direct = directMemoryAccess ? memory.base.pointee.directMemory() : nil
        let translations = memory.cache.reference.toOpaque()
        if direct?.base != directBase || (directBase != nil && (epoch != directEpoch || translations != directCache)) { flushDirect() }
        directBase = direct?.base
        if let direct {
            directStart = direct.physicalStart
            directBytes = direct.bytes
            directCounters = direct.pageCounters
            directEpoch = epoch
            directCache = translations
            registers.base.storeBytes(of: UInt32(cpu.status & 0x2000 != 0 ? 2 : 1),
                                      toByteOffset: MC68040RegisterBlock.directTagBiasOffset, as: UInt32.self)
        }
        let usesDirect = direct != nil
        var total = 0
        withUnsafeMutablePointer(to: &cpu) { processorPointer in withUnsafeMutablePointer(to: &memory) { pointer in
            processor = processorPointer
            defer { processor = nil }
            bus = UnsafeMutableRawPointer(pointer)
            defer { bus = nil }
            while true {
                executedBefore = executed + total
                codeLow = found.low
                codeHigh = found.high
                if usesDirect {
                    registers.base.storeBytes(of: found.low, toByteOffset: MC68040RegisterBlock.codeLowOffset, as: UInt32.self)
                    registers.base.storeBytes(of: found.high, toByteOffset: MC68040RegisterBlock.codeHighOffset, as: UInt32.self)
                }
                let done = Int(unsafeBitCast(found.entry, to: Entry.self)(registers.base, Unmanaged.passUnretained(self).toOpaque(),
                                                                          UInt32(limit - total)))
                total += done
                runCount &+= 1
                guard chaining, done > 0, total < limit, fault == nil, !pointer.pointee.needsAttention,
                      pointer.pointee.pendingWrite == nil,
                      pointer.pointee.cache.epoch == epoch else { break }
                let status = registers.status
                let cpu = processorPointer
                guard status & 0x2700 == context, status & 0xC000 == 0, !cpu.pointee.stopped, !cpu.pointee.tracePending,
                      cpu.pointee.mayRunCompiledBlocks,
                      let next = compiledBlock(at: registers.programCounter, supervisor: status & 0x2000 != 0, memory: &pointer.pointee),
                      !routines.claims(next.opcode) else { break }
                found = (next.entry, next.low, next.high)
                chainCount &+= 1
            }
        } }
        registers.store(into: &cpu)
        if usesDirect, case let directStores = registers.base.load(fromByteOffset: MC68040RegisterBlock.directStoresOffset,
                                                                       as: UInt32.self), directStores != 0 {
            registers.base.storeBytes(of: 0, toByteOffset: MC68040RegisterBlock.directStoresOffset, as: UInt32.self)
            memory.base.pointee.noteDirectStores(Int(directStores))
            directStoreCount &+= Int(directStores)
        }
        instructionCount &+= total
        return total
        #else
        return 0
        #endif
    }

    /// The block already compiled at `pc`, when its page has not changed since its words last
    /// matched memory: no fetch, no compiling. Nil otherwise (the run loop then decides).
    @inlinable func compiledBlock<Base: M68KBus>(at pc: UInt32, supervisor: Bool, memory: inout MC68040TranslatingBus<Base>)
        -> (entry: UnsafeRawPointer, low: UInt32, high: UInt32, opcode: UInt16)? {
        #if arch(arm64)
        var index = Int((pc >> 1) ^ ((pc >> 19) &* 0x2F1B) ^ (supervisor ? 0x15555 : 0)) & ((1 << Self.slotBits) - 1)
        if slots[index].pc != pc || slots[index].supervisor != supervisor { index ^= 1 }
        let slot = slots + index
        guard slot.pointee.pc == pc, slot.pointee.supervisor == supervisor, slot.pointee.versioned, slot.pointee.count >= 1,
              let entry = UnsafeRawPointer(bitPattern: slot.pointee.entry),
              let physical = try? memory.translate(pc, write: false), physical >> 12 == slot.pointee.codePage,
              memory.base.pointee.codeVersion(at: physical) == slot.pointee.version else { return nil }
        return (entry, pc, pc &+ UInt32(slot.pointee.words) * 2, slot.pointee.opcode)
        #else
        return nil
        #endif
    }

    /// The compiled block at `pc` (first word `opcode`), compiled or checked against memory
    /// as needed, if it is at least one instruction and at most `limit`: its code and the
    /// addresses of its words.
    @inlinable func block<Base: M68KBus>(at pc: UInt32, opcode: UInt16, supervisor: Bool, limit: Int,
                                         memory: inout MC68040TranslatingBus<Base>) -> (entry: UnsafeRawPointer, low: UInt32, high: UInt32)? {
        #if arch(arm64)
        // The address bits above the table's span are mixed in, and the privilege level: code
        // at the same offset in different 512 KB stretches (the kernel's, a program's, a
        // library's) would otherwise take each other's slots and compile again and again.
        var index = Int((pc >> 1) ^ ((pc >> 19) &* 0x2F1B) ^ (supervisor ? 0x15555 : 0)) & ((1 << Self.slotBits) - 1)
        // Two places for a block: its own slot and the next one's (an entry point is seldom
        // two bytes from another, so the neighbour is usually free). Taken over by a block
        // only when its own slot holds another and the neighbour is free or already its own.
        if slots[index].pc != pc || slots[index].supervisor != supervisor {
            let other = index ^ 1
            if (slots[other].pc == pc && slots[other].supervisor == supervisor) || (slots[other].pc == 1 && slots[index].pc != 1) {
                index = other
            }
        }
        let slot = slots + index
        let stored = words + index * Self.longest
        // The page's version, read before the words are: a write after this changes it.
        var codePage: UInt32 = 0, version: UInt64?
        if let physical = try? memory.translate(pc, write: false) {
            codePage = physical >> 12
            version = memory.base.pointee.codeVersion(at: physical)
        }
        var fresh = slot.pointee.pc == pc && slot.pointee.supervisor == supervisor && stored[0] == opcode
        let unwritten = fresh && slot.pointee.versioned && slot.pointee.codePage == codePage && slot.pointee.version == version
        if fresh && !unwritten {
            // The rest of the words, read as the interpreter would fetch them.
            for word in 1..<max(1, Int(slot.pointee.words)) where (try? memory.readAlignedWord(at: pc &+ UInt32(word * 2))) != stored[word] {
                fresh = false
                break
            }
        }
        if !fresh {
            // Words in the same 4 KB page only: reading ahead must not reach a page the
            // interpreter would not have touched.
            let room = min(Self.longest, Int(0x1000 - (pc & 0xFFF)) / 2)
            var found = gathered
            gathered = []
            found.removeAll(keepingCapacity: true)
            defer { gathered = found }
            var instructions = 0
            if version != nil {
                // RAM or ROM: read the page on, and let the compiler take what it compiles
                // (an instruction's extension words can be more than its first word says).
                found.append(opcode)
                while found.count < room, let word = try? memory.readAlignedWord(at: pc &+ UInt32(found.count * 2)) {
                    found.append(word)
                }
                instructions = Self.longest
            } else {
            gather: while found.count < room {
                let address = pc &+ UInt32(found.count * 2)
                let first: UInt16
                if found.isEmpty { first = opcode } else if let word = try? memory.readAlignedWord(at: address) { first = word } else { break }
                let length = Int(Self.lengths[Int(first)])
                guard length > 0, found.count + length <= room else { break }
                var instruction = [first]
                for extra in 1..<max(1, length) {
                    guard let word = try? memory.readAlignedWord(at: address &+ UInt32(extra * 2)) else { break gather }
                    instruction.append(word)
                }
                found += instruction
                instructions += 1
                // BRA, BSR, RTS, JSR, JMP (MC68040BlockCompiler.endsBlock)
                if first & 0xFE00 == 0x6000 || first == 0x4E75 || first & 0xFF80 == 0x4E80
                    || first & 0xFFF8 == 0x46C0 || first == 0x46FC || first == 0x007C || first == 0x027C || first == 0x0A7C { break }
            }
            }
            compile(slot, stored, pc: pc, supervisor: supervisor, words: found, instructions: instructions)
        }
        // The words match memory now: the page as it stands vouches for them.
        slot.pointee.codePage = codePage
        slot.pointee.version = version ?? 0
        slot.pointee.versioned = version != nil
        let count = Int(slot.pointee.count)
        guard count >= 1, limit >= 1, let entry = UnsafeRawPointer(bitPattern: slot.pointee.entry) else { return nil }
        return (entry, pc, pc &+ UInt32(slot.pointee.words) * 2)
        #else
        return nil
        #endif
    }

    @usableFromInline func compile(_ slot: UnsafeMutablePointer<Slot>, _ stored: UnsafeMutablePointer<UInt16>, pc: UInt32,
                                   supervisor: Bool, words found: [UInt16], instructions: Int) {
        #if arch(arm64)
        var entry: UInt = 0
        var instructions = instructions, kept = found.count
        if !found.isEmpty {
            // An instruction whose extension words the compiler does not take (a full-format
            // index word, say) ends the block before it.
            let (count, used) = MC68040BlockCompiler.assemble(found, pc: pc, interpreting: true, directAccess: directMemoryAccess,
                                                              scratch: &scratch)
            instructions = count
            // Nothing compiled still keeps the first word: the slot then knows this address
            // has nothing worth compiling, instead of trying again on every visit.
            kept = max(used, 1)
            if count >= 1 { entry = UInt(bitPattern: arena.install(scratch.asm.code)) }
        }
        if entry != 0 {
            if arena.generation != generation {
                // The arena started over: every other block's code is gone.
                generation = arena.generation
                slots.update(repeating: Slot(), count: 1 << Self.slotBits)
            }
            compiledCount &+= 1
        }
        for index in 0..<kept { stored[index] = found[index] }
        slot.pointee = Slot(pc: pc, supervisor: supervisor, count: UInt8(instructions), words: UInt8(kept), entry: entry,
                            opcode: found.first ?? 0)
        #endif
    }
}
