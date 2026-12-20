// Manuals: Motorola M68060 User's Manual (MC68060UM/AD, NXP-hosted MC68060UM.pdf), sections 3
//   (programming model, PCR), 4.7.3 (PLPA), 6.5 and 6.7 (floating-point exceptions and state
//   frames), 7.4 (BUSCR), 8 (exception processing) and appendix D (MOVEC, PLPA, LPSTOP);
//   "Porting software from an MC68040 to an MC68060" (NXP MC68060RPT.pdf); M68000PRM.

/// Functional (untimed) MC68060, with the same `reset`, `step`, `run` and `interrupt` shape as
/// `MC68040`, whose core it runs. It is a superset of the MC68040, larger than the real chip,
/// so that it can replace an MC68040 in any machine: nothing the 68040 has is removed.
///
/// Kept from the 68040 although a real MC68060 drops them (MC68060RPT section 5): the master
/// and interrupt stack pointers with M and the throwaway frame, both trace bits T1 and T0 and
/// the 68040's trace rules, MOVEC of MSP ($803), ISP ($804) and MMUSR ($805), PTEST, and the
/// 68040's format $7 access error frame and FSAVE frames (see `usesMC68060ExceptionFrames`).
///
/// Added from the MC68060 (MC68060UM appendix D, sections 3, 4.7.3, 7.4):
/// - MOVEC of BUSCR ($008) and PCR ($808). PCR reads $0430 (MC68060) or $0431 (MC68LC060,
///   `hasFloatingPointUnit: false`) in bits 31–16 and the revision in bits 15–8; EDEBUG, DFP
///   and ESS are written. Setting DFP makes floating-point instructions take the
///   floating-point disabled exception (vector 11, format $4).
/// - CACR keeps EDC, NAD, ESB, DPI, FOC, EBC, EIC, NAI and FIC; TC keeps NAD to DUI. Stored.
/// - PLPAR/PLPAW (An) and LPSTOP #data.
/// - RTE also accepts format $4; FRESTORE also accepts the MC68060's 12-byte IDLE and EXCP
///   frames; exceptions copy BUSCR's L and LE to SL and SLE.
///
/// The instructions the MC68060 leaves to Motorola's M68060SP (64-bit MULx.L/DIVx.L, MOVEP,
/// CHK2, CMP2, CAS2, misaligned CAS, the transcendental functions, FMOVECR, FScc, FDBcc,
/// FTRAPcc, the extended/packed immediate and dynamic-list forms) are executed here, as the
/// 68040 core executes them. `takesUnimplementedInstructionExceptions` makes them take the
/// MC68060's exceptions instead, for systems that install the M68060SP. Not modelled: the
/// caches, branch cache, store buffer, superscalar timing, bus locking and the EXCP state.
public struct MC68060: Equatable, Sendable {
    @usableFromInline var core: MC68040

    /// An MC68060, or with `hasFloatingPointUnit: false` an MC68LC060/MC68EC060 (PCR
    /// identification $0431). `revision` goes to PCR bits 15–8 (MC68060UM 3.2.2.5: "The first
    /// revision is 00000000"). Deterministic host initialization, not power-on contents.
    @inlinable public init(hasFloatingPointUnit: Bool = true, revision: UInt8 = 1) {
        core = MC68040(model: .mc68060, floatingPointUnit: hasFloatingPointUnit ? .onChip : .none)
        core.processorConfiguration |= UInt32(revision) << 8
    }

    @inlinable public subscript(data index: Int) -> UInt32 {
        get { core[data: index] }
        set { core[data: index] = newValue }
    }
    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set), as on the 68040.
    @inlinable public subscript(address index: Int) -> UInt32 {
        get { core[address: index] }
        set { core[address: index] = newValue }
    }
    @inlinable public var programCounter: UInt32 { get { core.programCounter } set { core.programCounter = newValue } }
    /// T1, T0, S, M, the interrupt mask and CCR.
    @inlinable public var statusRegister: UInt16 { get { core.statusRegister } set { core.statusRegister = newValue } }
    @inlinable public var userStackPointer: UInt32 { get { core.userStackPointer } set { core.userStackPointer = newValue } }
    @inlinable public var interruptStackPointer: UInt32 { get { core.interruptStackPointer } set { core.interruptStackPointer = newValue } }
    @inlinable public var masterStackPointer: UInt32 { get { core.masterStackPointer } set { core.masterStackPointer = newValue } }
    /// The interrupt stack pointer, the MC68060's name for the stack it has (SSP).
    @inlinable public var supervisorStackPointer: UInt32 {
        get { core.interruptStackPointer }
        set { core.interruptStackPointer = newValue }
    }
    /// MMUSR as PTEST or MOVEC left it (68040 register, kept).
    @inlinable public var mmuStatusRegister: UInt32 { get { core.mmuStatusRegister } set { core.mmuStatusRegister = newValue } }
    @inlinable public var vectorBaseRegister: UInt32 { get { core.vectorBaseRegister } set { core.vectorBaseRegister = newValue } }
    @inlinable public var sourceFunctionCode: UInt32 { get { core.sourceFunctionCode } set { core.sourceFunctionCode = newValue } }
    @inlinable public var destinationFunctionCode: UInt32 { get { core.destinationFunctionCode } set { core.destinationFunctionCode = newValue } }
    /// EDC, NAD, ESB, DPI, FOC, EBC, EIC, NAI and FIC; storage only.
    @inlinable public var cacheControlRegister: UInt32 { get { core.cacheControlRegister } set { core.cacheControlRegister = newValue } }
    /// E (15) and P (14) as on the 68040; NAD to DUI (13–1) are stored only.
    @inlinable public var translationControlRegister: UInt32 {
        get { core.translationControlRegister }
        set { core.translationControlRegister = newValue }
    }
    @inlinable public var userRootPointer: UInt32 { get { core.userRootPointer } set { core.userRootPointer = newValue } }
    @inlinable public var supervisorRootPointer: UInt32 { get { core.supervisorRootPointer } set { core.supervisorRootPointer = newValue } }
    @inlinable public var instructionTransparentTranslationRegister0: UInt32 {
        get { core.instructionTransparentTranslationRegister0 }
        set { core.instructionTransparentTranslationRegister0 = newValue }
    }
    @inlinable public var instructionTransparentTranslationRegister1: UInt32 {
        get { core.instructionTransparentTranslationRegister1 }
        set { core.instructionTransparentTranslationRegister1 = newValue }
    }
    @inlinable public var dataTransparentTranslationRegister0: UInt32 {
        get { core.dataTransparentTranslationRegister0 }
        set { core.dataTransparentTranslationRegister0 = newValue }
    }
    @inlinable public var dataTransparentTranslationRegister1: UInt32 {
        get { core.dataTransparentTranslationRegister1 }
        set { core.dataTransparentTranslationRegister1 = newValue }
    }
    /// PCR: identification and revision (read only), EDEBUG, DFP and ESS.
    @inlinable public var processorConfigurationRegister: UInt32 {
        get { core.processorConfiguration }
        set { core.processorConfiguration = (core.processorConfiguration & 0xFFFF_FF00) | (newValue & 0x83) }
    }
    /// BUSCR: L, SL, LE and SLE.
    @inlinable public var busControlRegister: UInt32 {
        get { core.busControl }
        set { core.busControl = newValue & 0xF000_0000 }
    }
    @inlinable public var isStopped: Bool { core.isStopped }
    /// FP0–FP7; assignment requires exactly eight registers.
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
    /// False (the default): the instructions the MC68060 leaves to the M68060SP are executed
    /// here, as on an MC68040. True: they take the unimplemented integer instruction (61),
    /// floating-point unimplemented instruction (11, format $2) or unimplemented effective
    /// address (60) exception, as the hardware does.
    @inlinable public var takesUnimplementedInstructionExceptions: Bool {
        get { core.takesUnimplementedInstructionExceptions }
        set { core.takesUnimplementedInstructionExceptions = newValue }
    }
    /// False (the default): the 68040's format $7 access error frame and FSAVE frames, so
    /// 68040 handlers work unchanged. True: the MC68060's format $4 frame with the fault
    /// status long word, restarting the instruction, and its 12-byte FSAVE frames.
    @inlinable public var usesMC68060ExceptionFrames: Bool {
        get { core.usesMC68060ExceptionFrames }
        set { core.usesMC68060ExceptionFrames = newValue }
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

    /// External reset: ISP from address 0, PC from address 4; VBR, CACR, TC's E and MC68060
    /// bits, BUSCR and PCR's EDEBUG, DFP and ESS cleared; the TTRs disabled.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws { try core.reset(memory: &memory) }
    /// Executes one instruction; see `MC68040.step`.
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws { try core.step(memory: &memory) }
    /// Executes up to `count` instructions; see `MC68040.run`.
    @inlinable public mutating func run<Bus: M68KBus>(memory: inout Bus, instructions count: Int, executed: inout Int) throws {
        try core.run(memory: &memory, instructions: count, executed: &executed)
    }
    /// `run`, offering every instruction to `routines` first; see `M68KHostRoutines`.
    @inlinable public mutating func run<Bus: M68KBus, Routines: M68KHostRoutines>(memory: inout Bus, instructions count: Int,
                                                                                 executed: inout Int, routines: Routines) throws {
        try core.run(memory: &memory, instructions: count, executed: &executed, routines: routines)
    }
    /// `run`, also running the instructions `blocks` has compiled as host code, while the
    /// MC68060 behaves as an MC68040 (FPU enabled, `takesUnimplementedInstructionExceptions`
    /// off); otherwise the blocks are left aside and every instruction is interpreted.
    @inlinable public mutating func run<Bus: M68KBus, Routines: M68KHostRoutines>(memory: inout Bus, instructions count: Int,
                                                                                 executed: inout Int, routines: Routines,
                                                                                 blocks: MC68040BlockCache?) throws {
        try core.run(memory: &memory, instructions: count, executed: &executed, routines: routines, blocks: blocks)
    }
    /// The `MC68040` value this processor runs on, for code written against `MC68040` (a
    /// machine's processor wrapper, host routines, debuggers). It remains an MC68060: its
    /// `step`, `run` and MOVEC behave as this type's, so a machine can hold an MC68060 where it
    /// held an MC68040 and change nothing else.
    @inlinable public var mc68040Core: MC68040 {
        get { core }
        set { core = newValue }
    }
    /// Presents an interrupt, autovectored or with the device's `vector`; see `MC68040.interrupt`.
    @discardableResult
    @inlinable public mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8? = nil, memory: inout Bus) throws -> Bool {
        try core.interrupt(level: level, vector: vector, memory: &memory)
    }
}

extension MC68040 {
    /// MC68060UM 7.4: on an exception L and LE are copied to SL and SLE (which the processor
    /// never clears) and cleared.
    @inlinable mutating func shadowBusLockForException() {
        busControl = (busControl & 0x5000_0000) | ((busControl & 0xA000_0000) >> 1)
    }

    /// The access error exception (MC68060UM 8.2.1, 8.4.4): vector 2 with the eight-word format
    /// $4 frame, SR, the faulting instruction's address, $4008, the fault address and the FSLW.
    @usableFromInline mutating func enterMC68060AccessFault<Bus: M68KBus>(address: UInt32, pc: UInt32, faultStatus: UInt32,
                                                                         memory: inout Bus) throws {
        shadowBusLockForException()
        let savedStatus = status
        status = (status | 0x2000) & ~0xC000
        let stack = self[address: 7] &- 16
        try Self.writeOperandWord(savedStatus, at: stack, memory: &memory)
        try Self.writeOperandLong(pc, at: stack &+ 2, memory: &memory)
        try Self.writeOperandWord(0x4008, at: stack &+ 6, memory: &memory)
        try Self.writeOperandLong(address, at: stack &+ 8, memory: &memory)
        try Self.writeOperandLong(faultStatus, at: stack &+ 12, memory: &memory)
        programCounter = try Self.readOperandLong(at: vectorBaseRegister &+ 8, memory: &memory)
        self[address: 7] = stack
    }

    /// Decides, for an instruction the MC68060 table sends here (group 51), whether it runs as
    /// on the 68040 (its 68040 group is returned) or takes an MC68060 exception (nil, the
    /// exception taken). `self.programCounter` is the address after the opcode word.
    @usableFromInline mutating func mc68060Gate<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                             memory: inout Bus) throws -> UInt8? {
        let group = Decoder.shared.table[Int(opcode)]
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let unimplementedIntegerVector: UInt16 = 61, unimplementedEffectiveAddressVector: UInt16 = 60
        switch group {
        case 6, 7, 8, 9:
            let disabled = floatingPointUnit == .none || processorConfiguration & 2 != 0
            if disabled {
                // FSAVE/FRESTORE in user mode remain privilege violations.
                if group == 9 && status & 0x2000 == 0 { return group }
                guard let span = try mc68060FloatingPointSpan(opcode, group: group, disabledFrame: true, memory: &memory) else {
                    throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
                }
                try enterMC68060FloatingPointDisabled(nextInstruction: span.nextInstruction, effectiveAddress: span.effectiveAddress,
                                                      instructionAddress: instructionAddress, memory: &memory)
                return nil
            }
            guard takesUnimplementedInstructionExceptions else { return group }
            if group == 6 {
                let word = try memory.readAlignedWord(at: programCounter)
                let immediateSource = mode == 7 && register == 4
                let sourceFormat = (word >> 10) & 7
                let extendedOrPackedImmediate = word & 0xA000 == 0 && word & 0x4000 != 0 && immediateSource
                    && (sourceFormat == 2 || sourceFormat == 3)
                let immediateControlList = word & 0xE000 == 0x8000 && immediateSource && sourceFormat.nonzeroBitCount > 1
                let dynamicRegisterList = word & 0xC000 == 0xC000 && word & 0x0800 != 0
                if extendedOrPackedImmediate || immediateControlList || dynamicRegisterList {
                    try enterShortException(vector: unimplementedEffectiveAddressVector, savedPC: instructionAddress, memory: &memory)
                    return nil
                }
                let constantROM = word & 0xFC00 == 0x5C00
                let unimplementedOperation = word & 0xA000 == 0 && Self.mc68060UnimplementedOperations.contains(word & 0x7F)
                guard constantROM || unimplementedOperation else { return group }
            } else if group != 7 {
                return group // FBcc, FSAVE and FRESTORE are implemented.
            }
            guard let span = try mc68060FloatingPointSpan(opcode, group: group, disabledFrame: false, memory: &memory) else {
                return group
            }
            // MC68060UM 6.5.1: format $2, the next PC and the operand's address; the M68060SP
            // finds the instruction through FPIAR.
            floatingPointInstructionAddress = instructionAddress
            try enterFormat2Exception(vector: 11, savedPC: span.nextInstruction, instructionAddress: span.effectiveAddress,
                                      memory: &memory)
            return nil
        case 13, 45:
            // MOVEP, CHK2 and CMP2.
            guard takesUnimplementedInstructionExceptions else { return group }
            try enterShortException(vector: unimplementedIntegerVector, savedPC: instructionAddress, memory: &memory)
            return nil
        case 46:
            // CAS2 always, CAS when its operand is not aligned to its size.
            guard takesUnimplementedInstructionExceptions else { return group }
            let sizeField = (opcode >> 9) & 3
            let operandSize = sizeField == 1 ? 1 : sizeField == 2 ? 2 : 4
            var misaligned = mode == 7 && register == 4
            if !misaligned && operandSize > 1 && ((2...6).contains(mode) || (mode == 7 && register <= 1)) {
                var scratch = self
                var cursor = programCounter &+ 2
                if case .memory(let address) = try scratch.operand(mode: mode, register: register, size: operandSize,
                                                                   cursor: &cursor, opcode: opcode, memory: &memory) {
                    misaligned = address & UInt32(operandSize - 1) != 0
                }
            }
            guard misaligned else { return group }
            try enterShortException(vector: unimplementedIntegerVector, savedPC: instructionAddress, memory: &memory)
            return nil
        case 32:
            // MULU.L/MULS.L with a 64-bit product, DIVU.L/DIVS.L with a 64-bit dividend.
            guard takesUnimplementedInstructionExceptions else { return group }
            let word = try memory.readAlignedWord(at: programCounter)
            guard word & 0x83F8 == 0, word & 0x0400 != 0 else { return group }
            try enterShortException(vector: unimplementedIntegerVector, savedPC: instructionAddress, memory: &memory)
            return nil
        default:
            return group
        }
    }

    /// Table 6-11: the monadic and dyadic operations the MC68060 FPU leaves to the M68060SP.
    @usableFromInline static let mc68060UnimplementedOperations: Set<UInt16> = [
        0x02, 0x06, 0x08, 0x09, 0x0A, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x14, 0x15, 0x16,
        0x19, 0x1C, 0x1D, 0x1E, 0x1F, 0x21, 0x25, 0x26, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
    ]

    /// The address of the next instruction and of the memory operand (0 for a register,
    /// immediate or no operand) of a floating-point instruction, read without running it; An
    /// is not changed. For the floating-point disabled frame an extended operand at -(An) is
    /// given as An-4 (MC68060UM 8.2.4). Nil for an encoding the FPU does not accept.
    @usableFromInline func mc68060FloatingPointSpan<Bus: M68KBus>(_ opcode: UInt16, group: UInt8, disabledFrame: Bool,
                                                                 memory: inout Bus) throws -> (nextInstruction: UInt32, effectiveAddress: UInt32)? {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        var cursor = programCounter
        var operandBytes = 0
        switch group {
        case 6:
            let word = try memory.readAlignedWord(at: cursor)
            cursor &+= 2
            if word & 0xC000 == 0x8000 {
                let controlRegisterCount = Int(((word >> 10) & 7).nonzeroBitCount)
                guard controlRegisterCount > 0 else { return nil }
                operandBytes = controlRegisterCount * 4
            } else if word & 0xC000 == 0xC000 {
                let registerList = word & 0x0800 != 0 ? UInt8(truncatingIfNeeded: self[data: Int((word >> 4) & 7)])
                                                     : UInt8(truncatingIfNeeded: word)
                operandBytes = registerList.nonzeroBitCount * 12
            } else if word & 0xE000 == 0x6000 {
                operandBytes = [4, 4, 12, 12, 2, 8, 1, 12][Int((word >> 10) & 7)]
            } else if word & 0xFC00 == 0x5C00 {
                operandBytes = 0
            } else if word & 0xA000 == 0 {
                if word & 0x4000 != 0 {
                    let sourceFormat = Int((word >> 10) & 7)
                    guard sourceFormat != 7 else { return nil }
                    operandBytes = [4, 4, 12, 12, 2, 8, 1][sourceFormat]
                }
            } else {
                return nil
            }
        case 7:
            cursor &+= 2 // the predicate
            if mode == 1 {
                cursor &+= 2 // FDBcc's displacement
            } else if mode == 7 && register >= 2 {
                guard register <= 4 else { return nil }
                cursor &+= register == 2 ? 2 : register == 3 ? 4 : 0 // FTRAPcc's operand
            } else {
                operandBytes = 1
            }
        case 8:
            cursor &+= opcode & 0x40 == 0 ? 2 : 4
        default:
            operandBytes = 12
        }
        guard operandBytes > 0, mode >= 2 else { return (cursor, 0) }
        if mode == 7 && register == 4 {
            cursor &+= UInt32(max(2, operandBytes))
            return (cursor, 0)
        }
        var scratch = self
        guard case .memory(var address) = try scratch.operand(mode: mode, register: register, size: operandBytes,
                                                              cursor: &cursor, opcode: opcode, memory: &memory) else { return nil }
        if disabledFrame && mode == 4 && operandBytes == 12 { address &+= 8 }
        return (cursor, address)
    }

    /// The floating-point disabled exception (MC68060UM 8.2.4, 8.4.4): vector 11, format $4:
    /// SR, the next instruction, $402C, the operand's address and the instruction's address.
    @usableFromInline mutating func enterMC68060FloatingPointDisabled<Bus: M68KBus>(nextInstruction: UInt32, effectiveAddress: UInt32,
                                                                                   instructionAddress: UInt32,
                                                                                   memory: inout Bus) throws {
        instructionException = 11
        shadowBusLockForException()
        let savedStatus = status
        if savedStatus & 0x2000 == 0 { _ = memory.selectTranslation(supervisor: true) }
        status = (status | 0x2000) & ~0xC000
        let stack = self[address: 7] &- 16
        try Self.writeOperandWord(savedStatus, at: stack, memory: &memory)
        try Self.writeOperandLong(nextInstruction, at: stack &+ 2, memory: &memory)
        try Self.writeOperandWord(0x4000 | 11 * 4, at: stack &+ 6, memory: &memory)
        try Self.writeOperandLong(effectiveAddress, at: stack &+ 8, memory: &memory)
        try Self.writeOperandLong(instructionAddress, at: stack &+ 12, memory: &memory)
        programCounter = try Self.readOperandLong(at: vectorBaseRegister &+ 11 * 4, memory: &memory)
        self[address: 7] = stack
    }

    /// MOVEC on the MC68060 model: the MC68060's SFC, DFC, CACR, TC, ITT0, ITT1, DTT0, DTT1,
    /// BUSCR, USP, VBR, URP, SRP and PCR (MC68060UM D-21), and the 68040's MSP, ISP and MMUSR.
    /// Any other control register is an illegal instruction. The caller has checked S.
    @usableFromInline mutating func mc68060MoveControl<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                                    memory: inout Bus) throws {
        let word = try memory.readAlignedWord(at: programCounter)
        let generalRegister = Int((word >> 12) & 7)
        let isAddressRegister = word & 0x8000 != 0
        let loadsControlRegister = opcode == 0x4E7B
        let source = isAddressRegister ? self[address: generalRegister] : self[data: generalRegister]
        let value: UInt32
        switch word & 0x0FFF {
        case 0x000: if loadsControlRegister { sourceFunctionCode = source }; value = sourceFunctionCode
        case 0x001: if loadsControlRegister { destinationFunctionCode = source }; value = destinationFunctionCode
        case 0x002: if loadsControlRegister { cacheControlRegister = source }; value = cacheControlRegister
        case 0x003: if loadsControlRegister { translationControlRegister = source }; value = translationControlRegister
        case 0x004:
            if loadsControlRegister { instructionTransparentTranslationRegister0 = source }
            value = instructionTransparentTranslationRegister0
        case 0x005:
            if loadsControlRegister { instructionTransparentTranslationRegister1 = source }
            value = instructionTransparentTranslationRegister1
        case 0x006: if loadsControlRegister { dataTransparentTranslationRegister0 = source }; value = dataTransparentTranslationRegister0
        case 0x007: if loadsControlRegister { dataTransparentTranslationRegister1 = source }; value = dataTransparentTranslationRegister1
        case 0x008: if loadsControlRegister { busControl = source & 0xF000_0000 }; value = busControl
        case 0x800: if loadsControlRegister { userStackPointer = source }; value = userStackPointer
        case 0x801: if loadsControlRegister { vectorBaseRegister = source }; value = vectorBaseRegister
        case 0x803: if loadsControlRegister { masterStackPointer = source }; value = masterStackPointer
        case 0x804: if loadsControlRegister { interruptStackPointer = source }; value = interruptStackPointer
        case 0x805: if loadsControlRegister { mmuStatusRegister = source }; value = mmuStatusRegister
        case 0x806: if loadsControlRegister { userRootPointer = source }; value = userRootPointer
        case 0x807: if loadsControlRegister { supervisorRootPointer = source }; value = supervisorRootPointer
        case 0x808:
            if loadsControlRegister { processorConfiguration = (processorConfiguration & 0xFFFF_FF00) | (source & 0x83) }
            value = processorConfiguration
        default:
            throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        }
        if !loadsControlRegister {
            if isAddressRegister { self[address: generalRegister] = value } else { self[data: generalRegister] = value }
        }
        programCounter &+= 2
    }

    /// RTE on the MC68060 model: the 68040's formats $0 and $1 (8 bytes; a throwaway frame
    /// gives only SR and the frame proper follows on the stack it selects), $2 and $3 (12) and
    /// $7 (60), and the MC68060's $4 (16, MC68060UM 8.4.4). Access error frames ($4, $7) hold
    /// the faulting instruction, which runs again. Any other format takes the format error
    /// exception, the invalid frame left in place (MC68060UM 8.2.7).
    @usableFromInline mutating func mc68060ReturnFromException<Bus: M68KBus>(instructionAddress: UInt32, memory: inout Bus) throws {
        while true {
            let stack = self[address: 7]
            let restoredStatus = try Self.readOperandWord(at: stack, memory: &memory)
            let restoredProgramCounter = try Self.readOperandLong(at: stack &+ 2, memory: &memory)
            let format = try Self.readOperandWord(at: stack &+ 6, memory: &memory) >> 12
            let frameBytes: UInt32
            switch format {
            case 0, 1: frameBytes = 8
            case 2, 3: frameBytes = 12
            case 4: frameBytes = 16
            case 7: frameBytes = 60
            default:
                try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
                return
            }
            self[address: 7] = stack &+ frameBytes
            statusRegister = restoredStatus
            if format != 1 {
                programCounter = restoredProgramCounter
                return
            }
        }
    }

    /// FSAVE and FRESTORE on the MC68060 model. FSAVE writes the 68040's 4-byte NULL ($00000000)
    /// or IDLE ($41000000) frame (MC68040UM 9.7.1), or with `usesMC68060ExceptionFrames` the
    /// MC68060's three longs with $00 (NULL) or $60 (IDLE) in bits 15–8 of the first
    /// (MC68060UM 6.7). FRESTORE takes either: a first long of $41xxxxxx is a 68040 IDLE frame
    /// (4 bytes); one whose top byte is zero is a MC68060 IDLE or EXCP frame (12 bytes) when bits
    /// 15–8 are $60 or $E0, and a NULL frame when they are $00 (12 bytes with
    /// `usesMC68060ExceptionFrames`, else 4). NULL resets the FPU: NaNs in FP0–FP7, FPCR, FPSR
    /// and FPIAR zero. The 68040's busy frames ($41 with size $30 or $60) are not supported
    /// and throw, as on the 68040; any other frame takes the format error exception with An
    /// unchanged. EXCP restores IDLE: the exception state is not modelled. Supervisor only.
    @usableFromInline mutating func mc68060SaveRestore<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                                    memory: inout Bus) throws {
        let restoring = opcode & 0x40 != 0
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let invalid = CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
        guard mode == 2 || mode == 5 || mode == 6 || mode == (restoring ? 3 : 4)
            || (mode == 7 && register <= (restoring ? 3 : 1)) else { throw invalid }
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let mc68060FrameBytes: UInt32 = 12, mc68040FrameBytes: UInt32 = 4
        var cursor = programCounter
        if restoring {
            var frameAddress = self[address: register]
            if mode != 3 {
                var addressed = self
                guard case .memory(let resolved) = try addressed.operand(mode: mode, register: register, size: 4,
                                                                         cursor: &cursor, opcode: opcode, memory: &memory) else {
                    throw invalid
                }
                frameAddress = resolved
            }
            let firstLong = try Self.readOperandLong(at: frameAddress, memory: &memory)
            let frameBytes: UInt32
            if firstLong >> 24 == 0x41 {
                guard (firstLong >> 16) & 0xFF == 0 else { throw invalid } // 68040 busy frames
                floatingPointNull = false
                frameBytes = mc68040FrameBytes
            } else if firstLong >> 24 == 0 {
                switch (firstLong >> 8) & 0xFF {
                case 0x00:
                    fpRegisters = FPRegisterFile()
                    floatingPointControl = 0
                    floatingPointStatus = 0
                    floatingPointInstructionAddress = 0
                    floatingPointNull = true
                    frameBytes = usesMC68060ExceptionFrames ? mc68060FrameBytes : mc68040FrameBytes
                case 0x60, 0xE0:
                    floatingPointNull = false
                    frameBytes = mc68060FrameBytes
                default:
                    try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
                    return
                }
            } else {
                try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
                return
            }
            if mode == 3 { self[address: register] = frameAddress &+ frameBytes }
        } else {
            let frameBytes = usesMC68060ExceptionFrames ? mc68060FrameBytes : mc68040FrameBytes
            guard case .memory(let frameAddress) = try operand(mode: mode, register: register, size: Int(frameBytes),
                                                               cursor: &cursor, opcode: opcode, memory: &memory) else {
                throw invalid
            }
            if usesMC68060ExceptionFrames {
                try Self.writeOperandLong(floatingPointNull ? 0 : 0x0000_6000, at: frameAddress, memory: &memory)
                try Self.writeOperandLong(0, at: frameAddress &+ 4, memory: &memory)
                try Self.writeOperandLong(0, at: frameAddress &+ 8, memory: &memory)
            } else {
                try Self.writeOperandLong(floatingPointNull ? 0 : 0x4100_0000, at: frameAddress, memory: &memory)
            }
        }
        programCounter = cursor
    }

    /// PLPAR (An) and PLPAW (An) (MC68060UM 4.7.3, D-23): An becomes the physical address of
    /// the logical address in An, in the data space DFC names, translated as a read or a write.
    /// A fault takes the access error exception with the PC of the PLPA. Supervisor only.
    @usableFromInline mutating func mc68060LoadPhysicalAddress<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                                            memory: inout Bus) throws {
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let addressRegister = Int(opcode & 7)
        let simulatesWrite = opcode & 0x40 == 0
        let supervisorSpace = destinationFunctionCode & 4 != 0
        if let physicalAddress = try memory.loadPhysicalAddress(self[address: addressRegister], write: simulatesWrite,
                                                                supervisor: supervisorSpace) {
            self[address: addressRegister] = physicalAddress
        }
    }

    /// LPSTOP #data (MC68060UM D-20): $F800 $01C0 and the immediate word, which is loaded into
    /// SR before the processor stops as STOP does. The broadcast cycle is not made. Supervisor
    /// only; another second word is an unassigned F-line opcode.
    @usableFromInline mutating func mc68060LowPowerStop<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                                     memory: inout Bus) throws {
        let secondWord = try memory.readAlignedWord(at: programCounter)
        guard secondWord == 0x01C0 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress) }
        guard status & 0x2000 != 0 else {
            try enterShortException(vector: 8, savedPC: instructionAddress, memory: &memory)
            return
        }
        let immediate = try memory.readAlignedWord(at: programCounter &+ 2)
        programCounter &+= 4
        statusRegister = immediate
        stopped = true
    }
}
