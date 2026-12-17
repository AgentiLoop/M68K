// Manual: M68000PRM sections 4 and 5 (MC68020/MC68030 integer and floating-point instructions);
//   MC68030UM section 9 (MMU); MC68881UM (MC68881/MC68882 floating-point coprocessor).

/// The floating-point coprocessor fitted beside an MC68020 or MC68030. With `.none` the
/// floating-point instructions take the line F exception (vector 11). The two parts differ
/// here only in the size of the idle frame FSAVE writes.
public enum M68KFloatingPointCoprocessor: Sendable {
    case none, mc68881, mc68882
}

/// Functional (untimed) MC68020, with the same `reset`, `step`, `run` and `interrupt` shape
/// as `MC68040`, whose integer core it runs. What differs from the 68040: MOVEC knows SFC,
/// DFC, CACR (E and F bits), USP, VBR, CAAR, MSP and ISP; a bus error reported by the
/// machine (`M68KAccessFault`) takes vector 2 with a format $B frame holding the faulted
/// instruction's address, the fault address and a data-fault SSW, the rest zero, and RTE
/// from it runs the instruction again; RTE also accepts formats $1, $9 and $A; the F-line
/// is the coprocessor's or the line F exception. There is no memory management (no
/// MC68851). CALLM and RTM are not implemented and take the illegal instruction exception,
/// as BKPT does with nothing answering its acknowledge cycle.
///
/// The bus decides how many address bits it decodes, so an MC68EC020 is this type on a bus
/// that decodes 24.
public struct MC68020: Equatable, Sendable {
    @usableFromInline var core: MC68040

    /// Deterministic host initialization, not hardware power-on register contents.
    @inlinable public init(coprocessor: M68KFloatingPointCoprocessor = .none) {
        core = MC68040(model: .mc68020, floatingPointUnit: coprocessor.unit)
    }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { core[data: index] }
        set { core[data: index] = newValue }
    }
    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set).
    @inlinable public subscript(address index: Int) -> UInt32 {
        get { core[address: index] }
        set { core[address: index] = newValue }
    }
    @inlinable public var programCounter: UInt32 { get { core.programCounter } set { core.programCounter = newValue } }
    @inlinable public var statusRegister: UInt16 { get { core.statusRegister } set { core.statusRegister = newValue } }
    @inlinable public var userStackPointer: UInt32 { get { core.userStackPointer } set { core.userStackPointer = newValue } }
    @inlinable public var interruptStackPointer: UInt32 { get { core.interruptStackPointer } set { core.interruptStackPointer = newValue } }
    @inlinable public var masterStackPointer: UInt32 { get { core.masterStackPointer } set { core.masterStackPointer = newValue } }
    @inlinable public var vectorBaseRegister: UInt32 { get { core.vectorBaseRegister } set { core.vectorBaseRegister = newValue } }
    @inlinable public var sourceFunctionCode: UInt32 { get { core.sourceFunctionCode } set { core.sourceFunctionCode = newValue } }
    @inlinable public var destinationFunctionCode: UInt32 { get { core.destinationFunctionCode } set { core.destinationFunctionCode = newValue } }
    /// E and F only; cache storage and timing are not modelled.
    @inlinable public var cacheControlRegister: UInt32 { get { core.cacheControlRegister } set { core.cacheControlRegister = newValue } }
    @inlinable public var cacheAddressRegister: UInt32 { get { core.cacheAddress } set { core.cacheAddress = newValue } }
    @inlinable public var isStopped: Bool { core.isStopped }
    /// FP0–FP7 of the coprocessor; assignment requires exactly eight registers.
    @inlinable public var floatingPointRegisters: [MC68040.FPRegister] {
        get { core.floatingPointRegisters }
        set { core.floatingPointRegisters = newValue }
    }
    @inlinable public var floatingPointControl: UInt32 { get { core.floatingPointControl } set { core.floatingPointControl = newValue } }
    @inlinable public var floatingPointStatus: UInt32 { get { core.floatingPointStatus } set { core.floatingPointStatus = newValue } }
    @inlinable public var floatingPointInstructionAddress: UInt32 {
        get { core.floatingPointInstructionAddress }
        set { core.floatingPointInstructionAddress = newValue }
    }

    /// External reset: ISP from address 0, PC from address 4, VBR and CACR cleared.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws { try core.reset(memory: &memory) }
    /// Executes one instruction; see `MC68040.step`.
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws { try core.step(memory: &memory) }
    /// Executes up to `count` instructions; see `MC68040.run`.
    @inlinable public mutating func run<Bus: M68KBus>(memory: inout Bus, instructions count: Int, executed: inout Int) throws {
        try core.run(memory: &memory, instructions: count, executed: &executed)
    }
    /// Presents an interrupt, autovectored or with the device's `vector`; see `MC68040.interrupt`.
    @discardableResult
    @inlinable public mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8? = nil, memory: inout Bus) throws -> Bool {
        try core.interrupt(level: level, vector: vector, memory: &memory)
    }
    /// False (hardware behaviour): an unassigned opcode takes the illegal instruction or
    /// line F exception. True: `step` throws `CPUError.unsupportedInstruction`.
    @inlinable public var stopsOnIllegalInstruction: Bool {
        get { core.stopsOnIllegalInstruction }
        set { core.stopsOnIllegalInstruction = newValue }
    }
    /// False (hardware behaviour): an instruction at an odd address takes the address error
    /// exception. True: `step` throws `CPUError.addressError`.
    @inlinable public var stopsOnAddressError: Bool {
        get { core.stopsOnAddressError }
        set { core.stopsOnAddressError = newValue }
    }
}

/// Functional (untimed) MC68030: an `MC68020` (see there) with CACR's data cache bits and
/// the on-chip memory management of MC68030MMU.swift: PMOVE, PFLUSH, PLOAD, PTEST, the
/// translation tables TC describes and the transparent translation registers. A fault of
/// the translation takes the same format $B bus-error frame as a fault of the machine's.
/// An MC68EC030 has no memory management; this type does not model that part.
public struct MC68030: Equatable, Sendable {
    @usableFromInline var core: MC68040

    /// Deterministic host initialization, not hardware power-on register contents.
    @inlinable public init(coprocessor: M68KFloatingPointCoprocessor = .none) {
        core = MC68040(model: .mc68030, floatingPointUnit: coprocessor.unit)
    }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { core[data: index] }
        set { core[data: index] = newValue }
    }
    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set).
    @inlinable public subscript(address index: Int) -> UInt32 {
        get { core[address: index] }
        set { core[address: index] = newValue }
    }
    @inlinable public var programCounter: UInt32 { get { core.programCounter } set { core.programCounter = newValue } }
    @inlinable public var statusRegister: UInt16 { get { core.statusRegister } set { core.statusRegister = newValue } }
    @inlinable public var userStackPointer: UInt32 { get { core.userStackPointer } set { core.userStackPointer = newValue } }
    @inlinable public var interruptStackPointer: UInt32 { get { core.interruptStackPointer } set { core.interruptStackPointer = newValue } }
    @inlinable public var masterStackPointer: UInt32 { get { core.masterStackPointer } set { core.masterStackPointer = newValue } }
    @inlinable public var vectorBaseRegister: UInt32 { get { core.vectorBaseRegister } set { core.vectorBaseRegister = newValue } }
    @inlinable public var sourceFunctionCode: UInt32 { get { core.sourceFunctionCode } set { core.sourceFunctionCode = newValue } }
    @inlinable public var destinationFunctionCode: UInt32 { get { core.destinationFunctionCode } set { core.destinationFunctionCode = newValue } }
    /// WA, DBE, FD, ED, IBE, FI and EI only; cache storage and timing are not modelled.
    @inlinable public var cacheControlRegister: UInt32 { get { core.cacheControlRegister } set { core.cacheControlRegister = newValue } }
    @inlinable public var cacheAddressRegister: UInt32 { get { core.cacheAddress } set { core.cacheAddress = newValue } }
    @inlinable public var isStopped: Bool { core.isStopped }
    /// FP0–FP7 of the coprocessor; assignment requires exactly eight registers.
    @inlinable public var floatingPointRegisters: [MC68040.FPRegister] {
        get { core.floatingPointRegisters }
        set { core.floatingPointRegisters = newValue }
    }
    @inlinable public var floatingPointControl: UInt32 { get { core.floatingPointControl } set { core.floatingPointControl = newValue } }
    @inlinable public var floatingPointStatus: UInt32 { get { core.floatingPointStatus } set { core.floatingPointStatus = newValue } }
    @inlinable public var floatingPointInstructionAddress: UInt32 {
        get { core.floatingPointInstructionAddress }
        set { core.floatingPointInstructionAddress = newValue }
    }

    /// TC: E, SRE, FCL, PS, IS and TIA–TID. Host access; it does not check the fields as
    /// PMOVE does.
    @inlinable public var translationControlRegister: UInt32 {
        get { core.translationControl }
        set { core.translationControl = newValue & 0x83FF_FFFF; core.translationCache.cache.flush() }
    }
    /// CRP: L/U, limit and DT in the upper long, the table address in the lower.
    @inlinable public var cpuRootPointer: UInt64 {
        get { core.cpuRoot }
        set { core.cpuRoot = newValue & 0xFFFF_0003_FFFF_FFF0; core.translationCache.cache.flush() }
    }
    /// SRP, used for supervisor accesses when TC.SRE is set.
    @inlinable public var supervisorRootPointer: UInt64 {
        get { core.supervisorRoot }
        set { core.supervisorRoot = newValue & 0xFFFF_0003_FFFF_FFF0; core.translationCache.cache.flush() }
    }
    @inlinable public var transparentTranslationRegister0: UInt32 {
        get { core.instructionTranslation0 }
        set { core.instructionTranslation0 = newValue & 0xFFFF_8777; core.translationCache.cache.flush() }
    }
    @inlinable public var transparentTranslationRegister1: UInt32 {
        get { core.instructionTranslation1 }
        set { core.instructionTranslation1 = newValue & 0xFFFF_8777; core.translationCache.cache.flush() }
    }
    /// MMUSR as PTEST left it: B, L, S, W, I, M, T and the number of levels.
    @inlinable public var mmuStatusRegister: UInt16 {
        get { UInt16(truncatingIfNeeded: core.mmuStatusRegister) }
        set { core.mmuStatusRegister = UInt32(newValue & 0xEE47) }
    }

    /// External reset: ISP from address 0, PC from address 4, VBR and CACR cleared, and
    /// the E bits of TC, TT0 and TT1.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws { try core.reset(memory: &memory) }
    /// Executes one instruction; see `MC68040.step`.
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws { try core.step(memory: &memory) }
    /// Executes up to `count` instructions; see `MC68040.run`.
    @inlinable public mutating func run<Bus: M68KBus>(memory: inout Bus, instructions count: Int, executed: inout Int) throws {
        try core.run(memory: &memory, instructions: count, executed: &executed)
    }
    /// Presents an interrupt, autovectored or with the device's `vector`; see `MC68040.interrupt`.
    @discardableResult
    @inlinable public mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8? = nil, memory: inout Bus) throws -> Bool {
        try core.interrupt(level: level, vector: vector, memory: &memory)
    }
    /// False (hardware behaviour): an unassigned opcode takes the illegal instruction or
    /// line F exception. True: `step` throws `CPUError.unsupportedInstruction`.
    @inlinable public var stopsOnIllegalInstruction: Bool {
        get { core.stopsOnIllegalInstruction }
        set { core.stopsOnIllegalInstruction = newValue }
    }
    /// False (hardware behaviour): an instruction at an odd address takes the address error
    /// exception. True: `step` throws `CPUError.addressError`.
    @inlinable public var stopsOnAddressError: Bool {
        get { core.stopsOnAddressError }
        set { core.stopsOnAddressError = newValue }
    }
}

extension M68KFloatingPointCoprocessor {
    @usableFromInline var unit: MC68040.FloatingPointUnit {
        switch self {
        case .none: return .none
        case .mc68881: return .mc68881
        case .mc68882: return .mc68882
        }
    }
}
