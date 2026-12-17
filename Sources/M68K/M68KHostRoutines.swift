// Manual: none: host-side replacements for guest routines.

/// Guest code that the machine runs on the host instead: `MC68040.run(memory:instructions:executed:routines:)`
/// offers each instruction to `routines` before it executes it, and a routine that knows
/// the code there may do the work of many of its instructions at once.
///
/// The contract, which only the routine can keep:
/// - It recognises its code by the instruction words read from guest memory, never by
///   address alone, and does nothing (answers false) when they differ.
/// - It leaves the processor, memory and the bus exactly as that many calls of `step`
///   would: registers, condition codes, program counter, and every write made through
///   `memory`, in the same order and with the same sizes, so that the bus's own counts and
///   side effects are the same.
/// - It adds to `executed` the instructions it has done as it does them, never more than
///   `limit`, and stops after the instruction that made `memory.needsAttention` true.
/// - An access that throws must leave the processor as it was before the instruction that
///   made it, with `programCounter` at that instruction: `run` then treats the error as
///   that instruction's (an access error exception, or the error rethrown to the host).
///
/// Routines are offered instructions only while neither trace bit is set and the
/// processor is not stopped.
public protocol M68KHostRoutines {
    /// Whether some routine may begin with the instruction word `opcode`. Asked before every
    /// instruction `run` reads itself, so it should be a comparison or two.
    func claims(_ opcode: UInt16) -> Bool

    /// Runs the routine that begins at `cpu.programCounter` with the word `opcode`, as far as
    /// `limit` instructions allow. Answers whether it did anything; `executed` has been
    /// raised by the instructions done, also when it throws.
    func run<Memory: M68KBus>(_ cpu: inout MC68040, opcode: UInt16, memory: inout Memory,
                              limit: Int, executed: inout Int) throws -> Bool
}

/// No routines: what `MC68040.run(memory:instructions:executed:)` uses.
public struct NoHostRoutines: M68KHostRoutines {
    @inlinable public init() {}
    @inlinable public func claims(_ opcode: UInt16) -> Bool { false }
    @inlinable public func run<Memory: M68KBus>(_ cpu: inout MC68040, opcode: UInt16, memory: inout Memory,
                                                limit: Int, executed: inout Int) throws -> Bool { false }
}
