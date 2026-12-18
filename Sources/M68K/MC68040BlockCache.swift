// Compiled blocks for `MC68040.run`: runs of the instructions MC68040BlockCompiler compiles,
// found by their address and checked against memory before each run.

/// The blocks one processor has compiled. Passed to `MC68040.run(…, blocks:)`, it lets the
/// run loop execute a run of register-only instructions as host code instead of one at a
/// time. A block is used only when it is at least two instructions long and fits in what
/// is left of the run; its words are read again (as the interpreter would fetch them)
/// and compared before every use, so code the guest rewrote is compiled again.
/// On hosts other than arm64 the initializer fails and nothing changes.
public final class MC68040BlockCache: @unchecked Sendable {
    private struct Slot {
        var pc: UInt32 = 1          // odd: never an instruction address
        var supervisor = false
        var count: UInt8 = 0        // 0: nothing worth compiling here
        var generation = 0
        var entry: UInt = 0
    }

    static let slotBits = 14
    static let longest = 32
    private let slots: UnsafeMutablePointer<Slot>
    private let words: UnsafeMutablePointer<UInt16>
    let registers = MC68040RegisterBlock()
    #if arch(arm64)
    private let arena: CodeArena
    #endif
    /// Blocks compiled, runs of them and instructions they completed.
    public private(set) var compiled = 0, runs = 0, instructions = 0

    public init?() {
        #if arch(arm64)
        guard let arena = CodeArena() else { return nil }
        self.arena = arena
        slots = .allocate(capacity: 1 << Self.slotBits)
        slots.initialize(repeating: Slot(), count: 1 << Self.slotBits)
        words = .allocate(capacity: (1 << Self.slotBits) * Self.longest)
        words.initialize(repeating: 0, count: (1 << Self.slotBits) * Self.longest)
        #else
        return nil
        #endif
    }

    deinit {
        slots.deallocate()
        words.deallocate()
    }

    /// For every opcode: whether the compiler makes code for it.
    @usableFromInline static let compilable: [Bool] = {
        #if arch(arm64)
        (0...0xFFFF).map { MC68040BlockCompiler.compiles(UInt16($0)) }
        #else
        [Bool](repeating: false, count: 0x1_0000)
        #endif
    }()

    /// Run the block at the processor's PC, whose first word is `opcode`, if there is one
    /// of at most `limit` instructions. The result is how many it completed; 0 when there
    /// was none and the caller runs the instruction itself.
    @usableFromInline func run<Bus: M68KBus>(_ cpu: inout MC68040, opcode: UInt16, limit: Int, memory: inout Bus) -> Int {
        #if arch(arm64)
        let pc = cpu.programCounter
        let supervisor = cpu.status & 0x2000 != 0
        let index = Int(pc >> 1) & ((1 << Self.slotBits) - 1)
        let slot = slots + index
        let stored = words + index * Self.longest
        var fresh = slot.pointee.pc == pc && slot.pointee.supervisor == supervisor
            && slot.pointee.generation == arena.generation && stored[0] == opcode
        if fresh {
            // The rest of the words, read as the interpreter would fetch them.
            for word in 1..<Int(slot.pointee.count) where (try? memory.readAlignedWord(at: pc &+ UInt32(word * 2))) != stored[word] {
                fresh = false
                break
            }
        }
        if !fresh { compile(slot, stored, pc: pc, supervisor: supervisor, opcode: opcode, memory: &memory) }
        let count = Int(slot.pointee.count)
        guard count >= 2, count <= limit, let entry = UnsafeRawPointer(bitPattern: slot.pointee.entry) else { return 0 }
        registers.load(from: cpu)
        let done = Int(unsafeBitCast(entry, to: MC68040BlockCompiler.Entry.self)(registers.base))
        registers.store(into: &cpu)
        runs &+= 1
        instructions &+= done
        return done
        #else
        return 0
        #endif
    }

    #if arch(arm64)
    private func compile<Bus: M68KBus>(_ slot: UnsafeMutablePointer<Slot>, _ stored: UnsafeMutablePointer<UInt16>, pc: UInt32,
                                       supervisor: Bool, opcode: UInt16, memory: inout Bus) {
        // Words in the same 4 KB page only: reading ahead must not cross into a page the
        // interpreter would not have touched.
        let room = min(Self.longest, Int(0x1000 - (pc & 0xFFF)) / 2)
        var opcodes = [opcode]
        while opcodes.count < room, let word = try? memory.readAlignedWord(at: pc &+ UInt32(opcodes.count * 2)),
              Self.compilable[Int(word)] {
            opcodes.append(word)
        }
        var entry: UInt = 0
        if opcodes.count >= 2 {
            let (code, count) = MC68040BlockCompiler.assemble(opcodes)
            precondition(count == opcodes.count)
            entry = UInt(bitPattern: arena.install(code))
            compiled &+= 1
        }
        for (index, word) in opcodes.enumerated() { stored[index] = word }
        slot.pointee = Slot(pc: pc, supervisor: supervisor, count: UInt8(opcodes.count), generation: arena.generation, entry: entry)
    }
    #endif
}
