/// Functional (untimed) MC68040, and the integer core `MC68020` and `MC68030` run as their
/// models. No machine-specific mapping is applied; accesses use the supplied bus directly.
/// References: Motorola MC68040UM sections 2.2, 3, 7.3, 8.2, 8.4 and 9; M68000PRM
/// instruction entries. The integer instruction set, the MMU (MC68040MMU.swift), the FPU
/// (MC68040FPU*.swift), trace, interrupts and access errors are implemented; caches,
/// timing, enabled floating-point exception traps and a double bus fault's halt are not.
public struct MC68040: Equatable, Sendable {
    /// Raw Motorola extended format; the 16 memory padding bits are not register state.
    public struct FPRegister: Equatable, Sendable {
        public var exponent: UInt16
        public var significand: UInt64
        @inlinable public init(exponent: UInt16 = 0x7FFF, significand: UInt64 = .max) {
            self.exponent = exponent
            self.significand = significand
        }
    }
    /// FP0–FP7 stored inline: the CPU value is copied for every instruction (state commits
    /// only on success), and an array here would cost reference counting on each copy.
    @usableFromInline struct FPRegisterFile: Equatable, Sendable {
        @usableFromInline var storage = (FPRegister(), FPRegister(), FPRegister(), FPRegister(),
                                         FPRegister(), FPRegister(), FPRegister(), FPRegister())
        @inlinable init() {}
        @inlinable subscript(index: Int) -> FPRegister {
            get {
                precondition((0..<8).contains(index))
                return withUnsafeBytes(of: storage) {
                    $0.load(fromByteOffset: index * MemoryLayout<FPRegister>.stride, as: FPRegister.self)
                }
            }
            set {
                precondition((0..<8).contains(index))
                withUnsafeMutableBytes(of: &storage) {
                    $0.storeBytes(of: newValue, toByteOffset: index * MemoryLayout<FPRegister>.stride, as: FPRegister.self)
                }
            }
        }
        @inlinable static func == (lhs: Self, rhs: Self) -> Bool { (0..<8).allSatisfy { lhs[$0] == rhs[$0] } }
    }
    @usableFromInline var fpRegisters = FPRegisterFile()
    /// Host/debugger access to FP0–FP7; assignment requires exactly eight registers.
    public var floatingPointRegisters: [FPRegister] {
        get { (0..<8).map { fpRegisters[$0] } }
        set {
            precondition(newValue.count == 8)
            for index in 0..<8 { fpRegisters[index] = newValue[index] }
        }
    }
    public var floatingPointControl: UInt32 = 0
    public var floatingPointStatus: UInt32 = 0
    public var floatingPointInstructionAddress: UInt32 = 0
    @usableFromInline var floatingPointNull = true

    @usableFromInline var dataRegisters = MC68000.Registers()
    @usableFromInline var addressRegisters = MC68000.Registers()
    @usableFromInline var status: UInt16 = 0x2700
    public var programCounter: UInt32 = 0
    public var userStackPointer: UInt32 = 0
    public var interruptStackPointer: UInt32 = 0
    public var masterStackPointer: UInt32 = 0
    public var vectorBaseRegister: UInt32 = 0
    @usableFromInline var cacheControl: UInt32 = 0
    @usableFromInline var translationControl: UInt32 = 0
    @usableFromInline var instructionTranslation0: UInt32 = 0
    @usableFromInline var instructionTranslation1: UInt32 = 0
    @usableFromInline var dataTranslation0: UInt32 = 0
    @usableFromInline var dataTranslation1: UInt32 = 0
    /// User and supervisor root pointers (MC68040UM 3.1.1); 512-byte aligned.
    public var userRootPointer: UInt32 = 0 { didSet { userRootPointer &= 0xFFFF_FE00; translationCache.cache.flush() } }
    public var supervisorRootPointer: UInt32 = 0 { didSet { supervisorRootPointer &= 0xFFFF_FE00; translationCache.cache.flush() } }
    /// MMU status register, set by PTESTR/PTESTW (MC68040UM 3.5) and by MOVEC.
    public var mmuStatusRegister: UInt32 = 0
    /// Source/destination function code registers (3 bits), used by MOVES and PTEST.
    public var sourceFunctionCode: UInt32 = 0 { didSet { sourceFunctionCode &= 7 } }
    public var destinationFunctionCode: UInt32 = 0 { didSet { destinationFunctionCode &= 7 } }
    /// Host-side page translation cache (no ATC timing/capacity semantics), held unretained
    /// so that the per-instruction copies of this value need no reference counting.
    @usableFromInline var translationCache = MC68040TranslationCache.Handle()
    @usableFromInline var decoder = Decoder.shared
    /// The processor this value behaves as: `MC68040()` is a 68040; `MC68020`, `MC68030` and
    /// `MC68060` each hold a value set to theirs. The models share the integer core and differ
    /// in control registers, exception frames, the F-line and memory management.
    @usableFromInline enum Model: UInt8, Sendable { case mc68020, mc68030, mc68040, mc68060 }
    /// True for the MC68040 and the MC68060, which share the 68040's MMU, MOVE16, CINV/CPUSH,
    /// on-chip FPU and access-error restart model (MC68060UM 1.1, MC68060RPT section 5).
    @inlinable var isMC68040Class: Bool { model.rawValue >= Model.mc68040.rawValue }
    /// MC68060 processor configuration register (MC68060UM 3.2.2.5, Figure 3-5): the
    /// identification $0430 (MC68060) or $0431 (MC68LC060/MC68EC060) in bits 31–16, the
    /// revision number in bits 15–8, and EDEBUG (7), DFP (1) and ESS (0), the only bits MOVEC
    /// can write. Unused by the other models.
    @usableFromInline var processorConfiguration: UInt32 = 0x0430_0000
    /// MC68060 bus control register (MC68060UM 7.4, Figure 7-5): L (31), SL (30), LE (29) and
    /// SLE (28). Exceptions copy L and LE into SL and SLE and clear them. No bus lock is driven.
    @usableFromInline var busControl: UInt32 = 0
    /// MC68060 only. False (the default): the instructions the MC68060 leaves to Motorola's
    /// M68060SP (MC68060UM 8.2.4 and Table 6-11) are executed by this core, as an MC68040
    /// executes them, so 68040 software that knows nothing of the MC68060 runs unchanged.
    /// True (hardware behaviour, for systems that install the M68060SP): they take the
    /// unimplemented integer instruction exception (vector 61), the floating-point
    /// unimplemented instruction exception (vector 11, format $2) or the unimplemented
    /// effective address exception (vector 60).
    @usableFromInline var takesUnimplementedInstructionExceptions = false
    /// MC68060 only. False (the default): access errors take the 68040's format $7 frame
    /// (with the 68040's held-back store), FSAVE writes the 68040's frames, and FRESTORE
    /// takes 4-byte NULL frames, so 68040 handlers keep working. True: the MC68060's own
    /// format $4 access error frame with the FSLW (MC68060UM 8.4.4) and its 12-byte FSAVE
    /// frames (6.7). FRESTORE accepts both IDLE formats either way; RTE accepts formats
    /// $0, $1, $2, $3, $4 and $7 either way.
    @usableFromInline var usesMC68060ExceptionFrames = false
    /// The 68040's restart model, in which a store whose translation faults is held back
    /// until its instruction completes (MC68040UM 8.4.6.5). The MC68060 restarts instead.
    /// Whether compiled blocks may run: always on the other models, and on the MC68060 while
    /// its instructions all run as on the 68040 (the FPU present and enabled, the
    /// unimplemented-instruction exceptions off), which is what the block compiler assumes.
    @inlinable var mayRunCompiledBlocks: Bool {
        model != .mc68060
            || (!takesUnimplementedInstructionExceptions && processorConfiguration & 2 == 0 && floatingPointUnit != .none)
    }
    /// The MC68060's processor configuration register when this value is an MC68060 core
    /// (`MC68060.mc68040Core`), nil for the other models: how a machine holding an `MC68040`
    /// tells which processor it has.
    @inlinable public var mc68060ProcessorConfiguration: UInt32? { model == .mc68060 ? processorConfiguration : nil }
    @inlinable var defersFaultedStores: Bool { model == .mc68040 || (model == .mc68060 && !usesMC68060ExceptionFrames) }
    /// What answers the floating-point F-line: nothing (line F exception), an MC68881 or
    /// MC68882 coprocessor (they differ here in their FSAVE frames), or the 68040's own FPU.
    @usableFromInline enum FloatingPointUnit: UInt8, Sendable { case none, mc68881, mc68882, onChip }
    @usableFromInline var model = Model.mc68040
    @usableFromInline var floatingPointUnit = FloatingPointUnit.onChip
    /// MC68020/MC68030 cache address register (CAAR): storage only.
    @usableFromInline var cacheAddress: UInt32 = 0
    /// MC68030 CPU and supervisor root pointers: L/U, limit and DT in the upper long, the
    /// table address in the lower (MC68030UM section 9).
    @usableFromInline var cpuRoot: UInt64 = 0
    @usableFromInline var supervisorRoot: UInt64 = 0
    /// When true (the default of `MC68040()`, which its decoder tests and diagnostics use),
    /// an unassigned opcode or an invalid addressing mode makes `step` throw
    /// `CPUError.unsupportedInstruction`. When false (hardware behaviour, the default of
    /// `MC68020` and `MC68030`) it takes the illegal instruction exception (vector 4), or
    /// for an opcode $Fxxx the line F exception (vector 11), with the opcode's address stacked.
    public var stopsOnIllegalInstruction = true
    /// When true (the default of `MC68040()`), an instruction word at an odd address makes
    /// `step` throw `CPUError.addressError`. When false (hardware behaviour, the default of
    /// `MC68020` and `MC68030`) it takes the address error exception (vector 3).
    public var stopsOnAddressError = true
    /// Set by STOP; cleared when an interrupt is accepted.
    @usableFromInline var stopped = false
    /// Per-instruction bookkeeping for tracing: the vector of an exception the instruction
    /// took (0 = none) and whether a trace exception follows it.
    @usableFromInline var instructionException: UInt16 = 0
    @usableFromInline var tracePending = false
    @inlinable public var isStopped: Bool { stopped }


    /// TTR state (MC68040UM 3.1.3). Reserved bits read as zero.
    /// With TC disabled, addresses remain physical; cache/UPA signals are not modelled.
    @inlinable public var instructionTransparentTranslationRegister0: UInt32 {
        get { instructionTranslation0 }
        set { instructionTranslation0 = newValue & 0xFFFF_E364; translationCache.cache.flush() }
    }
    @inlinable public var instructionTransparentTranslationRegister1: UInt32 {
        get { instructionTranslation1 }
        set { instructionTranslation1 = newValue & 0xFFFF_E364; translationCache.cache.flush() }
    }
    @inlinable public var dataTransparentTranslationRegister0: UInt32 {
        get { dataTranslation0 }
        set { dataTranslation0 = newValue & 0xFFFF_E364; translationCache.cache.flush() }
    }
    @inlinable public var dataTransparentTranslationRegister1: UInt32 {
        get { dataTranslation1 }
        set { dataTranslation1 = newValue & 0xFFFF_E364; translationCache.cache.flush() }
    }

    /// TC enable/page-size state (MC68040UM 3.1.2), not address translation.
    /// As an MC68060, TC also keeps NAD, NAI, FOTC, FITC, DCO, DUO, DWO, DCI and DUI (bits
    /// 13–1, MC68060RPT Figure 3); they are stored only.
    @inlinable public var translationControlRegister: UInt32 {
        get { translationControl }
        set { translationControl = newValue & (model == .mc68060 ? 0xFFFE : 0xC000); translationCache.cache.flush() }
    }

    /// CACR enable bits only (MC68040UM 4.2); cache storage/timing is not modelled.
    /// As an MC68030 the bits kept are WA (13), DBE (12), FD (9), ED (8), IBE (4), FI (1) and
    /// EI (0); the clear bits (CD, CED, CI, CEI) read as zero (MC68030UM 6.3.1). As an MC68020, F and
    /// E. As an MC68060, EDC, NAD, ESB, DPI, FOC, EBC, EIC, NAI and FIC; CABC and CUBC (bits 22
    /// and 21) always read as zero (MC68060RPT section 5, Figure 3). The clear bits read as
    /// zero. System software tells the models apart by these.
    @inlinable public var cacheControlRegister: UInt32 {
        get { cacheControl }
        set {
            let keptBits: UInt32
            switch model {
            case .mc68020: keptBits = 0x0003
            case .mc68030: keptBits = 0x3313
            case .mc68040: keptBits = 0x8000_8000
            case .mc68060: keptBits = 0xF880_E000
            }
            cacheControl = newValue & keptBits
        }
    }

    /// Deterministic host initialization, not hardware power-on register contents.
    @inlinable public init() {}

    @usableFromInline init(model: Model, floatingPointUnit: FloatingPointUnit) {
        self.model = model
        self.floatingPointUnit = floatingPointUnit
        stopsOnIllegalInstruction = false
        stopsOnAddressError = false
        let floatingPoint = floatingPointUnit != .none
        switch model {
        case .mc68020: decoder = floatingPoint ? .mc68020FloatingPoint : .mc68020
        case .mc68030: decoder = floatingPoint ? .mc68030FloatingPoint : .mc68030
        case .mc68040: decoder = .shared
        case .mc68060:
            decoder = .mc68060
            if !floatingPoint { processorConfiguration = 0x0431_0000 }
        }
    }

    /// Host/debugger access; retain T1, T0, S, M, interrupt mask and CCR only. The MC68060
    /// model keeps T0 too (a real MC68060 has only T), as a superset of the 68040.
    @inlinable public var statusRegister: UInt16 {
        get { status }
        set { status = newValue & 0xF71F }
    }

    // The register getters, `traces`, `indexedAddress` and `read` are forced inline: called
    // out of line on a CPU held in memory, each first copies the whole 327-byte value.
    @inlinable public subscript(data index: Int) -> UInt32 {
        @inline(__always) get { dataRegisters[index] }
        @inline(__always) set { dataRegisters[index] = newValue }
    }

    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set). The MC68060 model
    /// keeps both, as the 68040 does, so that 68040 system software runs on it unchanged.
    @inlinable public subscript(address index: Int) -> UInt32 {
        @inline(__always) get {
            precondition((0..<8).contains(index))
            if index != 7 { return addressRegisters[index] }
            if status & 0x2000 == 0 { return userStackPointer }
            return status & 0x1000 == 0 ? interruptStackPointer : masterStackPointer
        }
        @inline(__always) set {
            precondition((0..<8).contains(index))
            if index != 7 { addressRegisters[index] = newValue }
            else if status & 0x2000 == 0 { userStackPointer = newValue }
            else if status & 0x1000 == 0 { interruptStackPointer = newValue }
            else { masterStackPointer = newValue }
        }
    }

    public enum ExecutionError: Error, Equatable {
        case addressTranslationNotImplemented
        case transparentTranslationProtectionNotImplemented
        case traceNotImplemented
        case stackFrameNotImplemented(format: UInt16)
        case moduleControlNotImplemented(control: UInt16)
        case recursiveBreakpointNotImplemented
    }

    /// Functional frame layout, not bus-cycle ordering or double-fault emulation.
    @inlinable mutating func enterShortException<Bus: M68KBus>(vector: UInt16, savedPC: UInt32, memory: inout Bus) throws {
        instructionException = vector
        if model == .mc68060 { shadowBusLockForException() }
        let savedStatus = status
        // The frame and the vector belong to the supervisor's address space.
        if savedStatus & 0x2000 == 0 { _ = memory.selectTranslation(supervisor: true) }
        status = (status | 0x2000) & ~0xC000
        let stack = self[address: 7] &- 8
        try Self.writeOperandWord(savedStatus, at: stack, memory: &memory)
        try Self.writeOperandLong(savedPC, at: stack &+ 2, memory: &memory)
        try Self.writeOperandWord(vector * 4, at: stack &+ 6, memory: &memory)
        programCounter = try Self.readOperandLong(at: vectorBaseRegister &+ UInt32(vector) * 4, memory: &memory)
        self[address: 7] = stack
    }

    /// Six-word format $2 frame: SR, next PC, format/vector, then the instruction address
    /// (MC68040UM 8.4.2; divide by zero, CHK, TRAPcc, TRAPV, trace).
    @inlinable mutating func enterFormat2Exception<Bus: M68KBus>(vector: UInt16, savedPC: UInt32, instructionAddress: UInt32,
                                                                memory: inout Bus) throws {
        instructionException = vector
        if model == .mc68060 { shadowBusLockForException() }
        let savedStatus = status
        if savedStatus & 0x2000 == 0 { _ = memory.selectTranslation(supervisor: true) }
        status = (status | 0x2000) & ~0xC000
        let stack = self[address: 7] &- 12
        try Self.writeOperandWord(savedStatus, at: stack, memory: &memory)
        try Self.writeOperandLong(savedPC, at: stack &+ 2, memory: &memory)
        try Self.writeOperandWord(0x2000 | vector * 4, at: stack &+ 6, memory: &memory)
        try Self.writeOperandLong(instructionAddress, at: stack &+ 8, memory: &memory)
        programCounter = try Self.readOperandLong(at: vectorBaseRegister &+ UInt32(vector) * 4, memory: &memory)
        self[address: 7] = stack
    }

    @inlinable @inline(__always) static func readOperandWord<Bus: M68KBus>(at address: UInt32, memory: inout Bus) throws -> UInt16 {
        if address & 1 == 0 { return try memory.readWord(at: address) }
        let high = try memory.readByte(at: address)
        return UInt16(high) << 8 | UInt16(try memory.readByte(at: address &+ 1))
    }

    @inlinable @inline(__always) static func writeOperandWord<Bus: M68KBus>(_ value: UInt16, at address: UInt32, memory: inout Bus) throws {
        if address & 1 == 0 { try memory.writeWord(value, at: address) }
        else {
            try memory.writeByte(UInt8(value >> 8), at: address)
            try memory.writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
        }
    }

    /// Executes one instruction; no cycle count is supplied. Unassigned opcodes and odd
    /// instruction addresses throw host diagnostics or take their exceptions, as
    /// `stopsOnIllegalInstruction` and `stopsOnAddressError` say. An odd branch or return
    /// target faults on the next step (no prefetch is modelled), so the address error's
    /// frame holds the odd address and not that of the instruction that jumped.
    /// CPU state commits only on success; bus reads and partial writes cannot be undone.
    /// With TC.E set, every access is translated by `MC68040TranslatingBus` (transparent
    /// translation registers, then the page tables); otherwise addresses are physical.
    /// A bus error reported by the machine (`M68KAccessFault`) or a translation fault takes
    /// the access-error exception (vector 2) with a format $7 frame; the stacked PC is the
    /// faulting instruction, so RTE restarts it. Write-back and pending-access fields are 0.
    @inlinable public mutating func step<Bus: M68KBus>(memory: inout Bus) throws {
        let instructionAddress = programCounter
        do {
            try translated(memory: &memory, supervisor: status & 0x2000 != 0) { cpu, bus in
                bus.defersWriteFaults = cpu.defersFaultedStores && bus.enabled
                try cpu.execute(memory: &bus)
                if let pending = bus.pendingWrite { throw pending }
                cpu.instructionException = 0
                guard cpu.tracePending else { return }
                // Trace (MC68040UM 8.2.? / 8.4.2): format $2 frame, vector 9, stacking the next
                // PC and the traced instruction's address; T1/T0 are cleared on entry.
                cpu.tracePending = false
                cpu.stopped = false
                try cpu.enterFormat2Exception(vector: 9, savedPC: cpu.programCounter,
                                              instructionAddress: instructionAddress, memory: &bus)
                cpu.instructionException = 0
            }
        } catch let fault as M68KAccessFault {
            try takeAccessFault(address: fault.faultAddress, write: fault.faultIsWrite, pc: instructionAddress, memory: &memory)
        } catch let fault as MC68040TranslationFault {
            try takeAccessFault(address: fault.address, write: fault.isWrite, pc: instructionAddress, memory: &memory,
                                translationSupervisor: fault.supervisor)
        } catch let pending as MC68040PendingWrite {
            // The instruction completed: the frame holds the next PC and the store in WB2.
            instructionException = 0
            try takeAccessFault(address: pending.fault.address, write: true, pc: programCounter, memory: &memory,
                                translationSupervisor: pending.fault.supervisor, pendingWrite: pending)
        }
    }

    /// Executes up to `count` instructions as `step` would, with one translation context
    /// for the run instead of one per instruction. `executed` receives the number done,
    /// also when an error is thrown. Returns early, after at least one instruction, when
    /// the interrupt mask or privilege level changed or the bus reports `needsAttention`,
    /// so that a machine which presents interrupts and advances devices between calls
    /// behaves exactly as if it had done so after every instruction. While stopped, the
    /// whole count passes at once.
    ///
    /// While neither trace bit is set, the common simple instructions (`fastClass`) are run
    /// by `executeFast` on the processor in place, without the copy of it that `step` makes
    /// for every instruction. Each is still counted and makes the accesses `step` would
    /// make, in the same order, in less of the host's time.
    @inlinable public mutating func run<Bus: M68KBus>(memory: inout Bus, instructions count: Int, executed: inout Int) throws {
        try run(memory: &memory, instructions: count, executed: &executed, routines: NoHostRoutines())
    }

    /// `run(memory:instructions:executed:)`, offering every instruction it reads itself to
    /// `routines` first (see `M68KHostRoutines` for what a routine must keep to).
    @inlinable public mutating func run<Bus: M68KBus, Routines: M68KHostRoutines>(memory: inout Bus, instructions count: Int,
                                                                                 executed: inout Int, routines: Routines) throws {
        try run(memory: &memory, instructions: count, executed: &executed, routines: routines, blocks: nil)
    }

    /// `run(memory:instructions:executed:routines:)`, running the register-only runs of
    /// instructions that `blocks` has compiled as host code (see `MC68040BlockCache`).
    @inlinable public mutating func run<Bus: M68KBus, Routines: M68KHostRoutines>(memory: inout Bus, instructions count: Int,
                                                                                 executed: inout Int, routines: Routines,
                                                                                 blocks: MC68040BlockCache?) throws {
        executed = 0
        while executed < count {
            if stopped && !tracePending {
                executed = count
                return
            }
            var instructionAddress = programCounter
            var interrupted = false
            do {
                try translated(memory: &memory, supervisor: status & 0x2000 != 0) { cpu, bus in
                    let context = cpu.status & 0x2700
                    let epoch = bus.cache.epoch
                    let fast = FastPath.shared.table
                    let defers = cpu.defersFaultedStores && bus.enabled
                    bus.defersWriteFaults = defers
                    while true {
                        instructionAddress = cpu.programCounter
                        bus.runProgress(executed)
                        // Without tracing the instruction word is read here, and the common
                        // simple instructions are run by `executeFast`.
                        if cpu.status & 0xC000 == 0 && !cpu.stopped && !cpu.tracePending {
                            let fetched: Result<UInt16, any Error>
                            do { fetched = .success(try bus.readAlignedWord(at: instructionAddress)) }
                            catch { fetched = .failure(error) }
                            if case .success(let opcode) = fetched {
                                var storeFaulted = false
                                if routines.claims(opcode) {
                                    // A routine cannot hold a store back: when one of its stores
                                    // faults, the instruction it stopped at runs again below as
                                    // `step` would run it.
                                    bus.defersWriteFaults = false
                                    let ran: Bool
                                    do {
                                        ran = try cpu.runHostRoutine(routines, opcode: opcode, memory: &bus, limit: count - executed,
                                                                     executed: &executed, at: &instructionAddress)
                                    } catch let fault as MC68040TranslationFault where defers && fault.isWrite {
                                        ran = false
                                        storeFaulted = true
                                    }
                                    bus.defersWriteFaults = defers
                                    if ran {
                                        if cpu.status & 0x2700 != context || cpu.stopped || bus.needsAttention {
                                            interrupted = true
                                            return
                                        }
                                        if executed >= count || bus.cache.epoch != epoch { return }
                                        continue
                                    }
                                }
                                if !storeFaulted, let blocks, cpu.mayRunCompiledBlocks, MC68040BlockCache.compilable(opcode) {
                                    let done = blocks.run(&cpu, opcode: opcode, limit: count - executed, executed: executed, memory: &bus,
                                                         routines: routines, chaining: blocks.chaining)
                                    if let fault = blocks.takeFault() {
                                        // As the faulting instruction would have thrown it.
                                        executed += done
                                        instructionAddress = cpu.programCounter
                                        throw fault
                                    }
                                    if done > 0, let pending = bus.pendingWrite {
                                        // A store held back by the block's last instruction: taken
                                        // as below, which counts that instruction.
                                        executed += done - 1
                                        throw pending
                                    }
                                    if done > 0 {
                                        // An instruction a block ran through the interpreter can
                                        // change SR's mode or the translation, or stop the processor.
                                        executed += done
                                        if cpu.status & 0x2700 != context || cpu.stopped || bus.needsAttention {
                                            interrupted = true
                                            return
                                        }
                                        if executed == count || bus.cache.epoch != epoch { return }
                                        continue
                                    }
                                }
                                let kind = storeFaulted ? 0 : fast[Int(opcode)]
                                if storeFaulted {
                                    try cpu.execute(memory: &bus)
                                } else if kind != 0 {
                                    try cpu.executeFast(opcode, kind: kind, memory: &bus)
                                } else {
                                    try cpu.execute(memory: &bus, fetched: fetched)
                                }
                            } else {
                                try cpu.execute(memory: &bus, fetched: fetched)
                            }
                        } else {
                            try cpu.execute(memory: &bus)
                        }
                        if let pending = bus.pendingWrite { throw pending }
                        cpu.instructionException = 0
                        if cpu.tracePending {
                            cpu.tracePending = false
                            cpu.stopped = false
                            try cpu.enterFormat2Exception(vector: 9, savedPC: cpu.programCounter,
                                                          instructionAddress: instructionAddress, memory: &bus)
                            cpu.instructionException = 0
                        }
                        executed += 1
                        if cpu.status & 0x2700 != context || cpu.stopped || bus.needsAttention {
                            interrupted = true
                            return
                        }
                        // A changed translation register only needs a new context.
                        if executed == count || bus.cache.epoch != epoch { return }
                    }
                }
            } catch let fault as M68KAccessFault {
                try takeAccessFault(address: fault.faultAddress, write: fault.faultIsWrite, pc: instructionAddress, memory: &memory)
                executed += 1
                return
            } catch let fault as MC68040TranslationFault {
                try takeAccessFault(address: fault.address, write: fault.isWrite, pc: instructionAddress, memory: &memory,
                                    translationSupervisor: fault.supervisor)
                executed += 1
                return
            } catch let pending as MC68040PendingWrite {
                instructionException = 0
                try takeAccessFault(address: pending.fault.address, write: true, pc: programCounter, memory: &memory,
                                    translationSupervisor: pending.fault.supervisor, pendingWrite: pending)
                executed += 1
                return
            }
            if interrupted { return }
        }
    }

    @inlinable mutating func translated<Bus: M68KBus>(memory: inout Bus, supervisor: Bool,
                                                     _ body: (inout MC68040, inout MC68040TranslatingBus<Bus>) throws -> Void) throws {
        try withUnsafeMutablePointer(to: &memory) { pointer in
            // TC.E is bit 15 on the 68040 and bit 31 on the MC68030, where bit 15 is in TIA.
            var bus = MC68040TranslatingBus(base: pointer, cpu: self, supervisor: supervisor,
                                            enabled: translationControl & (model == .mc68030 ? 0x8000_0000 : 0x8000) != 0)
            try body(&self, &bus)
        }
    }

    /// `translationSupervisor` is the space a translation fault searched, nil for a bus error.
    /// `pendingWrite` is a store held back by a completed instruction (`pc` is then the next one).
    @inlinable mutating func takeAccessFault<Bus: M68KBus>(address: UInt32, write: Bool, pc: UInt32, memory: inout Bus,
                                                          translationSupervisor: Bool? = nil,
                                                          pendingWrite: MC68040PendingWrite? = nil) throws {
        let user = status & 0x2000 == 0
        try translated(memory: &memory, supervisor: true) { cpu, bus in
            if cpu.model == .mc68060 && cpu.usesMC68060ExceptionFrames {
                let faultStatus = bus.mc68060FaultStatus(address: address, write: write, user: user,
                                                         translationSupervisor: translationSupervisor)
                try cpu.enterMC68060AccessFault(address: address, pc: pc, faultStatus: faultStatus, memory: &bus)
                return
            }
            if !cpu.isMC68040Class {
                // SSW: DF (bit 8), RW (bit 6) for reads, SIZE byte (01), FC user/supervisor data.
                let ssw: UInt16 = 0x0100 | (write ? 0 : 0x0040) | 0x0010 | (user ? 1 : 5)
                try cpu.enterLongFaultFrame(vector: 2, pc: pc, statusWord: ssw, address: address, memory: &bus)
                return
            }
            let savedStatus = cpu.status
            cpu.status = (cpu.status | 0x2000) & ~0xC000
            let stack = cpu[address: 7] &- 60
            for offset in stride(from: 0, to: 60, by: 4) { try Self.writeOperandLong(0, at: stack &+ UInt32(offset), memory: &bus) }
            try Self.writeOperandWord(savedStatus, at: stack, memory: &bus)
            try Self.writeOperandLong(pc, at: stack &+ 2, memory: &bus)
            try Self.writeOperandWord(0x7008, at: stack &+ 6, memory: &bus)
            try Self.writeOperandLong(address, at: stack &+ 8, memory: &bus)
            // SSW (MC68040UM 8.4.6.2): ATC (bit 10) for a translation fault and clear for a bus
            // error, RW (bit 8) for reads, SIZE byte (01), TT normal, TM user/supervisor data.
            // A translation fault names the space it searched: MOVES takes that from SFC/DFC
            // (Table 3-2), not from S in SR. A bus error still reports the privilege level.
            let userSpace = translationSupervisor.map { !$0 } ?? user
            let tm: UInt16 = userSpace ? 1 : 5
            // SIZE (bits 6-5): 01 byte, 10 word, 00 long.
            let size: UInt16 = pendingWrite.map { $0.size == 1 ? 1 : $0.size == 2 ? 2 : 0 } ?? 1
            let ssw: UInt16 = (translationSupervisor == nil ? 0 : 0x0400) | (write ? 0 : 0x0100) | size << 5 | tm
            try Self.writeOperandWord(ssw, at: stack &+ 12, memory: &bus)
            try Self.writeOperandLong(address, at: stack &+ 20, memory: &bus)
            if let pendingWrite {
                // MC68040UM 8.4.6.3/8.4.6.5, page fault example 5: WB1S stays 0 and WB2 holds the
                // faulted store (V, SIZE, TT normal, TM), its address and register-aligned data.
                try Self.writeOperandWord(0x80 | size << 5 | tm, at: stack &+ 16, memory: &bus)
                try Self.writeOperandLong(address, at: stack &+ 32, memory: &bus)
                try Self.writeOperandLong(pendingWrite.value, at: stack &+ 36, memory: &bus)
            }
            cpu.programCounter = try Self.readOperandLong(at: cpu.vectorBaseRegister &+ 8, memory: &bus)
            cpu[address: 7] = stack
        }
    }

    /// MC68020/MC68030 long bus-fault frame, format $B, 46 words (MC68030UM section 8): SR,
    /// `pc`, the format and vector offset, the SSW at +$0A and the fault address at +$10. The
    /// internal state is zero, so RTE can only run the instruction at `pc` again.
    @inlinable mutating func enterLongFaultFrame<Bus: M68KBus>(vector: UInt16, pc: UInt32, statusWord: UInt16,
                                                              address: UInt32, memory: inout Bus) throws {
        let savedStatus = status
        if savedStatus & 0x2000 == 0 { _ = memory.selectTranslation(supervisor: true) }
        status = (status | 0x2000) & ~0xC000
        let stack = self[address: 7] &- 92
        for offset in stride(from: 0, to: 92, by: 4) { try Self.writeOperandLong(0, at: stack &+ UInt32(offset), memory: &memory) }
        try Self.writeOperandWord(savedStatus, at: stack, memory: &memory)
        try Self.writeOperandLong(pc, at: stack &+ 2, memory: &memory)
        try Self.writeOperandWord(0xB000 | vector * 4, at: stack &+ 6, memory: &memory)
        try Self.writeOperandWord(statusWord, at: stack &+ 10, memory: &memory)
        try Self.writeOperandLong(address, at: stack &+ 16, memory: &memory)
        programCounter = try Self.readOperandLong(at: vectorBaseRegister &+ UInt32(vector) * 4, memory: &memory)
        self[address: 7] = stack
    }

    /// What an instruction that could not be executed does instead of throwing `error` to the
    /// host: the illegal instruction or line F exception for an unassigned opcode, the address
    /// error exception for an odd instruction address; see `stopsOnIllegalInstruction` and
    /// `stopsOnAddressError`. Neither is followed by a trace exception. The address error of
    /// an MC68020/MC68030 has a bus-fault frame (MC68030UM 8.1.3: vector 3, "a short or long
    /// bus fault stack frame"; the long one is written). Its SSW is that of an instruction
    /// stream fault (8.2.1): the fault bits FC and FB clear, the rerun bit RC set (RB set too
    /// when the pipe holds both stages; one stage is assumed) and the data cycle half zero.
    /// The 68040 has a format $2 frame holding the address of the instruction and the odd
    /// address with A0 cleared (MC68040UM 8.2.2). Any other error is rethrown,
    /// and so is an address error whose own vector is odd.
    @usableFromInline mutating func takeInstructionFault<Bus: M68KBus>(_ error: any Error, memory: inout Bus) throws {
        var next = self
        switch error {
        case CPUError.unsupportedInstruction(let opcode, _) where !stopsOnIllegalInstruction:
            try next.enterShortException(vector: opcode >= 0xF000 ? 11 : 4, savedPC: programCounter, memory: &memory)
        case CPUError.addressError(let address, _) where !stopsOnAddressError:
            if isMC68040Class {
                try next.enterFormat2Exception(vector: 3, savedPC: programCounter, instructionAddress: address & ~1, memory: &memory)
            } else {
                let statusWord: UInt16 = 0x2000
                try next.enterLongFaultFrame(vector: 3, pc: programCounter, statusWord: statusWord, address: address, memory: &memory)
            }
            // A handler at an odd address is an address error inside the processing of an
            // address error: a double bus fault, which halts the processor. `error` goes to
            // the host instead (the frame has been written; the registers are unchanged).
            guard next.programCounter & 1 == 0 else { throw error }
        default:
            throw error
        }
        self = next
    }

    /// Presents an interrupt with a format 0 frame (MC68040UM 8.1.3). Accepted when level is
    /// 7 or above the SR mask. `vector` is the number the interrupting device supplies in the
    /// acknowledge cycle; nil is an autovector (24 + level), and a machine whose acknowledge
    /// cycle ends in a bus error passes 24, the spurious interrupt. With M set the frame goes
    /// on the master stack, M is cleared and a throwaway frame (format $1: the same SR with
    /// S set, PC and vector) goes on the interrupt stack, from which RTE returns through both.
    @discardableResult
    @inlinable public mutating func interrupt<Bus: M68KBus>(level: Int, vector: UInt8? = nil, memory: inout Bus) throws -> Bool {
        guard (1...7).contains(level), level == 7 || level > Int((status >> 8) & 7) else { return false }
        var accepted = false
        try translated(memory: &memory, supervisor: true) { cpu, bus in
            var next = cpu
            next.stopped = false
            let number = UInt16(vector ?? UInt8(24 + level))
            try next.enterShortException(vector: number, savedPC: cpu.programCounter, memory: &bus)
            if cpu.status & 0x1000 != 0 {
                next.status &= ~0x1000
                let stack = next.interruptStackPointer &- 8
                try Self.writeOperandWord(cpu.status | 0x2000, at: stack, memory: &bus)
                try Self.writeOperandLong(cpu.programCounter, at: stack &+ 2, memory: &bus)
                try Self.writeOperandWord(0x1000 | number * 4, at: stack &+ 6, memory: &bus)
                next.interruptStackPointer = stack
            }
            next.status = (next.status & 0xF8FF) | UInt16(level) << 8
            next.instructionException = 0
            cpu = next
            accepted = true
        }
        return accepted
    }

    @usableFromInline static func decodeClass(_ opcode: UInt16) -> UInt8 {
        MC68040Decoding.decodeClass(opcode)
    }

    @usableFromInline typealias Decoder = MC68040Decoding.Decoder

    /// Runs the instruction on this value in place. `beforeInstruction`, the one copy made per
    /// instruction, serves the reads of pre-instruction state and restores it on a throw.
    /// `fetched` is the reading of the instruction word when the caller has made it
    /// already, as a value or as the error it threw.
    @inlinable mutating func execute<Bus: M68KBus>(memory: inout Bus, fetched: Result<UInt16, any Error>? = nil) throws {
        guard !stopped else { return }
        let beforeInstruction = self
        do { try beforeInstruction.executeInstruction(into: &self, memory: &memory, fetched: fetched) }
        catch {
            self = beforeInstruction
            try takeInstructionFault(error, memory: &memory)
        }
    }

    @inlinable @inline(__always) static func movesBlock(_ opcode: UInt16) -> Bool {
        MC68040FastExecution.movesBlock(opcode)
    }

    @inlinable mutating func executeBlockMove<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        try MC68040FastExecution.executeBlockMove(&self, opcode, memory: &memory)
    }

    @usableFromInline static func fastClass(_ opcode: UInt16) -> UInt8 {
        MC68040FastExecution.fastClass(opcode)
    }

    @usableFromInline typealias FastPath = MC68040FastExecution.FastPath

    @inlinable @inline(__always) mutating func fastOperand<Bus: M68KBus>(mode: Int, register: Int, size: Int, cursor: inout UInt32,
                                                                      opcode: UInt16, memory: inout Bus) throws -> Operand {
        try MC68040FastExecution.fastOperand(&self, mode: mode, register: register, size: size,
                                            cursor: &cursor, opcode: opcode, memory: &memory)
    }

    @inlinable mutating func executeFast<Bus: M68KBus>(_ opcode: UInt16, kind: UInt8, memory: inout Bus) throws {
        try MC68040FastExecution.executeFast(&self, opcode, kind: kind, memory: &memory)
    }

    /// Hands the instruction at `programCounter` to `routines`. When the routine throws,
    /// `address` becomes the instruction it stopped at, whose error it is.
    @inlinable mutating func runHostRoutine<Bus: M68KBus, Routines: M68KHostRoutines>(
        _ routines: Routines, opcode: UInt16, memory: inout Bus, limit: Int, executed: inout Int, at address: inout UInt32
    ) throws -> Bool {
        do {
            return try routines.run(&self, opcode: opcode, memory: &memory, limit: limit, executed: &executed)
        } catch {
            address = programCounter
            throw error
        }
    }

    /// `self` is the state before the instruction; `next` starts equal to it and receives the effects.
    @inlinable func executeInstruction<Bus: M68KBus>(into next: inout MC68040, memory: inout Bus,
                                                    fetched: Result<UInt16, any Error>? = nil) throws {
        try MC68040InstructionExecution.executeInstruction(self, into: &next, memory: &memory, fetched: fetched)
    }

    /// Whether the instruction just executed from this (pre-instruction) state is followed
    /// by a trace exception. T1: every instruction. T0: change of flow — taken branches,
    /// jumps, calls, returns and SR writes. An instruction that took an exception is traced
    /// only for TRAP #n, TRAPV, CHK and divide by zero (as on the MC68000 core); other
    /// exceptions (privilege, line A/F, illegal) are not. Instruction-level approximation.
    @inlinable @inline(__always) func traces(_ opcode: UInt16, base: UInt32, after next: MC68040, floatingBranchTaken: Bool = false) -> Bool {
        let mode = status & 0xC000
        guard mode != 0 else { return false }
        let vector = next.instructionException
        if vector != 0 { return (32...47).contains(vector) || (5...7).contains(vector) }
        if mode & 0x8000 != 0 { return true }
        if isMC68040Class {
            // MC68040UM 8.2.6: FBcc traces when taken, even to fall-through;
            // FDBcc always traces, including a true predicate or expired counter.
            if (0xF280...0xF2FF).contains(opcode) { return floatingBranchTaken }
            if (0xF248...0xF24F).contains(opcode) { return true }
            // MC68040UM 8.2.6: integer synchronization also triggers T0 tracing.
            switch Self.decodeClass(opcode) {
            case 10, 11, 12, 17, 30, 31, 46, 47:
                return true // NOP, PTEST, PFLUSH, STOP, MOVEC, CINV/CPUSH, CAS/CAS2, MOVES
            default: break
            }
            if (0x4E60...0x4E6F).contains(opcode) { return true } // MOVE USP
        }
        switch opcode {
        case 0x6000...0x6FFF:
            // Taken branches trace even when their target equals fall-through.
            let condition = Int((opcode >> 8) & 15)
            return condition <= 1 || conditionHolds(condition) // BRA/BSR always
        case _ where opcode & 0xF0F8 == 0x50C8:
            return !conditionHolds(Int((opcode >> 8) & 15))
                && self[data: Int(opcode & 7)] & 0xFFFF != 0 // DBcc before decrement
        case 0xF280...0xF2FF: return next.programCounter != base &+ (opcode & 0x40 == 0 ? 2 : 4) // FBcc
        case 0xF248...0xF24F: return next.programCounter != base &+ 4 // FDBcc
        case 0x4E73, 0x4E74, 0x4E75, 0x4E77, 0x007C, 0x027C, 0x0A7C: return true // RTE RTD RTS RTR, xxxI #,SR
        case _ where model == .mc68020 && opcode & 0xFFC0 == 0x06C0: return true // CALLM/RTM
        case _ where opcode & 0xFF80 == 0x4E80 || opcode & 0xFFC0 == 0x46C0: return true // JSR/JMP, MOVE to SR
        default: return false
        }
    }

    /// MC68020UM 9.7–9.8: type $00 modules, option 000 (arguments on the current stack).
    /// Type $01 requires an external CPU-space access-control interface, not a memory alias.
    @usableFromInline mutating func moduleCallReturn<Bus: M68KBus>(_ opcode: UInt16, instructionAddress: UInt32,
                                                                  memory: inout Bus) throws {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let returning = mode < 2
        var cursor = programCounter
        var argumentCount: UInt16 = 0
        let address: UInt32
        if returning {
            address = self[address: 7]
        } else {
            guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
            }
            argumentCount = try memory.readAlignedWord(at: cursor) & 0xFF
            cursor &+= 2
            guard case .memory(let resolved) = try operand(mode: mode, register: register, size: 4,
                                                          cursor: &cursor, opcode: opcode, memory: &memory) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: instructionAddress)
            }
            address = resolved
        }
        let control = try Self.readOperandWord(at: address, memory: &memory)
        let option = control >> 13, type = (control >> 8) & 0x1F
        guard (option == 0 || option == 4) && type <= 1 else {
            try enterShortException(vector: 14, savedPC: instructionAddress, memory: &memory)
            return
        }
        guard option == 0 && type == 0 else {
            throw ExecutionError.moduleControlNotImplemented(control: control)
        }
        if returning {
            let condition = try Self.readOperandWord(at: address &+ 2, memory: &memory)
            argumentCount = try Self.readOperandWord(at: address &+ 4, memory: &memory) & 0xFF
            let pc = try Self.readOperandLong(at: address &+ 12, memory: &memory)
            let data = try Self.readOperandLong(at: address &+ 16, memory: &memory)
            if mode == 0 { self[data: register] = data } else { self[address: register] = data }
            self[address: 7] = address &+ 24 &+ UInt32(argumentCount)
            status = (status & 0xFF00) | (condition & 0x1F)
            programCounter = pc
        } else {
            let entry = try Self.readOperandLong(at: address &+ 4, memory: &memory)
            let data = try Self.readOperandLong(at: address &+ 8, memory: &memory)
            let word = try memory.readAlignedWord(at: entry)
            let general = Int((word >> 12) & 7)
            let saved = word & 0x8000 == 0 ? self[data: general] : self[address: general]
            let stack = self[address: 7] &- 24
            try Self.writeOperandWord(control & 0xFF00, at: stack, memory: &memory)
            try Self.writeOperandWord(status & 0x1F, at: stack &+ 2, memory: &memory)
            try Self.writeOperandWord(argumentCount, at: stack &+ 4, memory: &memory)
            try Self.writeOperandLong(address, at: stack &+ 8, memory: &memory)
            try Self.writeOperandLong(cursor, at: stack &+ 12, memory: &memory)
            try Self.writeOperandLong(saved, at: stack &+ 16, memory: &memory)
            if word & 0x8000 == 0 { self[data: general] = data } else { self[address: general] = data }
            self[address: 7] = stack
            programCounter = entry &+ 2
        }
    }

    @inlinable @inline(__always) func conditionHolds(_ condition: Int) -> Bool {
        let n = status & 8 != 0, z = status & 4 != 0
        let v = status & 2 != 0, c = status & 1 != 0
        switch condition {
        case 0: return true
        case 1: return false
        case 2: return !c && !z
        case 3: return c || z
        case 4: return !c
        case 5: return c
        case 6: return !z
        case 7: return z
        case 8: return !v
        case 9: return v
        case 10: return !n
        case 11: return n
        case 12: return n == v
        case 13: return n != v
        case 14: return !z && n == v
        default: return z || n != v
        }
    }

    public enum Operand: Equatable, Sendable {
        case data(Int), address(Int), memory(UInt32), immediate(UInt32)
    }

    /// Decodes an effective address (M68000PRM 2.2), applying (An)+/-(An) updates to self.
    /// Extension words are read from `cursor`. Legality is checked by the caller.
    @inlinable @inline(__always) mutating func operand<Bus: M68KBus>(mode: Int, register: Int, size: Int, cursor: inout UInt32,
                                                  opcode: UInt16, memory: inout Bus) throws -> Operand {
        let step = UInt32(size == 1 && register == 7 ? 2 : size)
        switch mode {
        case 0: return .data(register)
        case 1: return .address(register)
        case 2: return .memory(self[address: register])
        case 3:
            let address = self[address: register]
            self[address: register] = address &+ step
            return .memory(address)
        case 4:
            self[address: register] = self[address: register] &- step
            return .memory(self[address: register])
        case 5:
            let displacement = Self.signExtend(try memory.readAlignedWord(at: cursor))
            cursor &+= 2
            return .memory(self[address: register] &+ displacement)
        case 6:
            return .memory(try indexedAddress(base: self[address: register], cursor: &cursor, opcode: opcode, memory: &memory))
        default:
            switch register {
            case 0:
                let address = Self.signExtend(try memory.readAlignedWord(at: cursor))
                cursor &+= 2
                return .memory(address)
            case 1:
                let address = try Self.fetchLong(at: cursor, memory: &memory)
                cursor &+= 4
                return .memory(address)
            case 2:
                let base = cursor
                let displacement = Self.signExtend(try memory.readAlignedWord(at: cursor))
                cursor &+= 2
                return .memory(base &+ displacement)
            case 3:
                return .memory(try indexedAddress(base: cursor, cursor: &cursor, opcode: opcode, memory: &memory))
            case 4:
                if size == 4 {
                    let value = try Self.fetchLong(at: cursor, memory: &memory)
                    cursor &+= 4
                    return .immediate(value)
                }
                let value = UInt32(try memory.readAlignedWord(at: cursor))
                cursor &+= 2
                return .immediate(size == 1 ? value & 0xFF : value)
            default:
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
        }
    }

    /// Brief (scaled) and full extension formats, including memory indirection (M68000PRM 2.2.6–2.2.9).
    @inlinable @inline(__always) func indexedAddress<Bus: M68KBus>(base: UInt32, cursor: inout UInt32, opcode: UInt16,
                                                               memory: inout Bus) throws -> UInt32 {
        let word = try memory.readAlignedWord(at: cursor)
        cursor &+= 2
        let register = Int((word >> 12) & 7)
        var index = word & 0x8000 == 0 ? self[data: register] : self[address: register]
        if word & 0x0800 == 0 { index = Self.signExtend(UInt16(truncatingIfNeeded: index)) }
        index = index << UInt32((word >> 9) & 3)
        if word & 0x0100 == 0 {
            return base &+ index &+ UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: word))))
        }
        let invalid = CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        let effectiveBase: UInt32 = word & 0x80 != 0 ? 0 : base
        let indexSuppressed = word & 0x40 != 0
        if indexSuppressed { index = 0 }
        let selection = word & 7
        guard word & 0x08 == 0, selection != 4, !(indexSuppressed && selection > 4) else { throw invalid }
        func displacement(_ sizeField: UInt16) throws -> UInt32 {
            switch sizeField {
            case 1: return 0
            case 2:
                let value = Self.signExtend(try memory.readAlignedWord(at: cursor))
                cursor &+= 2
                return value
            case 3:
                let value = try Self.fetchLong(at: cursor, memory: &memory)
                cursor &+= 4
                return value
            default: throw invalid
            }
        }
        let baseDisplacement = try displacement((word >> 4) & 3)
        if selection == 0 { return effectiveBase &+ baseDisplacement &+ index }
        let outer = try displacement(selection & 3 == 0 ? 1 : selection & 3)
        if selection < 4 {
            return try Self.readOperandLong(at: effectiveBase &+ baseDisplacement &+ index, memory: &memory) &+ outer
        }
        return try Self.readOperandLong(at: effectiveBase &+ baseDisplacement, memory: &memory) &+ index &+ outer
    }

    @inlinable @inline(__always) func read<Bus: M68KBus>(_ operand: Operand, size: Int, memory: inout Bus) throws -> UInt32 {
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
        switch operand {
        case .data(let register): return self[data: register] & mask
        case .address(let register): return self[address: register] & mask
        case .immediate(let value): return value & mask
        case .memory(let address):
            switch size {
            case 1: return UInt32(try memory.readByte(at: address))
            case 2: return UInt32(try Self.readOperandWord(at: address, memory: &memory))
            default: return try Self.readOperandLong(at: address, memory: &memory)
            }
        }
    }

    @inlinable @inline(__always) mutating func write<Bus: M68KBus>(_ value: UInt32, to operand: Operand, size: Int, memory: inout Bus) throws {
        let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
        switch operand {
        case .data(let register): self[data: register] = (self[data: register] & ~mask) | (value & mask)
        case .address(let register): self[address: register] = value
        case .memory(let address):
            switch size {
            case 1: try memory.writeByte(UInt8(truncatingIfNeeded: value), at: address)
            case 2: try Self.writeOperandWord(UInt16(truncatingIfNeeded: value), at: address, memory: &memory)
            default: try Self.writeOperandLong(value, at: address, memory: &memory)
            }
        case .immediate: preconditionFailure("Immediate operands are not writable")
        }
    }

    /// N and Z from the result, V and C cleared, X unchanged.
    @inlinable @inline(__always) mutating func setLogicFlags(_ result: UInt32, mask: UInt32) {
        status &= 0xFFF0
        if result & mask == 0 { status |= 4 }
        if result & ((mask >> 1) &+ 1) != 0 { status |= 8 }
    }

    /// BFTST/BFEXTU/BFCHG/BFEXTS/BFCLR/BFFFO/BFSET/BFINS (M68000PRM 4-39–4-56).
    /// A Dn field wraps within the register; a memory field uses a signed bit offset.
    @inlinable mutating func bitField<Bus: M68KBus>(_ opcode: UInt16, base: UInt32, memory: inout Bus) throws {
        let operation = Int((opcode >> 8) & 7)
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        let modifies = operation == 2 || operation == 4 || operation == 6 || operation == 7
        let validMemory = mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= (modifies ? 1 : 3))
        guard mode == 0 || validMemory else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
        let word = try memory.readAlignedWord(at: base)
        var cursor = base &+ 2
        let offsetField = UInt32((word >> 6) & 31), widthField = UInt32(word & 31)
        let offset = Int32(bitPattern: word & 0x0800 != 0 ? self[data: Int(offsetField & 7)] : offsetField)
        let widthRaw = word & 0x20 != 0 ? self[data: Int(widthField & 7)] & 31 : widthField
        let width = widthRaw == 0 ? 32 : Int(widthRaw)
        let fieldMask: UInt64 = (UInt64(1) << UInt64(width)) - 1
        let dn = Int((word >> 12) & 7)
        var field: UInt64
        if mode == 0 {
            let shift = UInt32(bitPattern: offset) & 31
            let value = self[data: register]
            let rotated = shift == 0 ? value : value << shift | value >> (32 - shift)
            field = UInt64(rotated >> UInt32(32 - width)) & fieldMask
            let result = try finishBitField(operation: operation, field: field, width: width, offset: offset, dn: dn)
            if let newField = result {
                let place = UInt32(32 - width)
                let cleared = rotated & ~UInt32(truncatingIfNeeded: fieldMask << UInt64(place))
                let updated = cleared | UInt32(truncatingIfNeeded: (newField & fieldMask) << UInt64(place))
                self[data: register] = shift == 0 ? updated : updated >> shift | updated << (32 - shift)
            }
            programCounter = cursor
            return
        }
        guard case .memory(let address) = try operand(mode: mode, register: register, size: 1, cursor: &cursor,
                                                      opcode: opcode, memory: &memory) else {
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }
        let byteAddress = address &+ UInt32(bitPattern: offset >> 3)
        let bitOffset = Int(offset & 7)
        let byteCount = (bitOffset + width + 7) / 8
        var window: UInt64 = 0
        for index in 0..<byteCount {
            window = window << 8 | UInt64(try memory.readByte(at: byteAddress &+ UInt32(index)))
        }
        let place = UInt64(byteCount * 8 - bitOffset - width)
        field = (window >> place) & fieldMask
        if let newField = try finishBitField(operation: operation, field: field, width: width, offset: offset, dn: dn) {
            window = (window & ~(fieldMask << place)) | ((newField & fieldMask) << place)
            for index in 0..<byteCount {
                let byte = UInt8(truncatingIfNeeded: window >> UInt64((byteCount - 1 - index) * 8))
                try memory.writeByte(byte, at: byteAddress &+ UInt32(index))
            }
        }
        programCounter = cursor
    }

    /// Sets NZVC from the original field, updates Dn for EXTU/EXTS/FFO, and returns the new
    /// field for CHG/CLR/SET/INS (nil when the destination is not modified).
    @inlinable mutating func finishBitField(operation: Int, field: UInt64, width: Int, offset: Int32, dn: Int) throws -> UInt64? {
        let fieldMask: UInt64 = (UInt64(1) << UInt64(width)) - 1
        let msb = UInt64(1) << UInt64(width - 1)
        let flagSource = operation == 7 ? UInt64(self[data: dn]) & fieldMask : field
        status &= 0xFFF0
        if flagSource == 0 { status |= 4 }
        if flagSource & msb != 0 { status |= 8 }
        switch operation {
        case 1: self[data: dn] = UInt32(truncatingIfNeeded: field)
        case 3:
            let extended = field & msb != 0 ? field | ~fieldMask : field
            self[data: dn] = UInt32(truncatingIfNeeded: extended)
        case 5:
            let index = (field & fieldMask).leadingZeroBitCount - (64 - width)
            self[data: dn] = UInt32(bitPattern: offset &+ Int32(index))
        case 2: return ~field & fieldMask
        case 4: return 0
        case 6: return fieldMask
        case 7: return UInt64(self[data: dn]) & fieldMask
        default: break
        }
        return nil
    }

    /// BCD add/subtract with X (ABCD, SBCD, NBCD): C and X = decimal carry/borrow, Z cleared
    /// if nonzero, else unchanged. N and V follow the MC68000 core's model.
    @inlinable mutating func decimal(_ destination: UInt32, _ source: UInt32, subtract: Bool) -> UInt32 {
        let x: Int = status & 0x10 != 0 ? 1 : 0
        let d = Int(destination & 0xFF), s = Int(source & 0xFF)
        var result: Int
        let binary: Int
        let carry: Bool, overflow: Bool
        if subtract {
            // A digit at a time: a low digit that borrows steps back over the six unused
            // codes, and the high digit does the same when the plain binary difference
            // borrows. C and X are the borrow left once the low digit is corrected. Operands
            // need not be valid BCD. V is set when the binary difference has bit 7 and the
            // decimal result does not.
            binary = d - s - x
            var low = (d & 0x0F) - (s & 0x0F) - x
            if low < 0 { low -= 6 }
            var high = (d >> 4) - (s >> 4) + (low >> 4)
            carry = high < 0
            if binary < 0 { high -= 6 }
            result = high << 4 | low & 0x0F
            overflow = binary & ~result & 0x80 != 0
        } else {
            // The plain binary sum, then a decimal adjust: 6 more when the units digits
            // came to more than 9, and $60 more (with C and X) when the adjusted sum is
            // past $9F. Operands need not be valid BCD. V is set when the decimal result
            // has bit 7 and the plain binary sum does not.
            binary = d + s + x
            result = binary
            if (d & 0x0F) + (s & 0x0F) + x > 9 { result += 0x06 }
            carry = result > 0x9F
            if carry { result += 0x60 }
            overflow = ~binary & result & 0x80 != 0
        }
        result &= 0xFF
        status &= ~0x1B
        if carry { status |= 0x11 }
        if result & 0x80 != 0 { status |= 0x08 }
        if overflow { status |= 0x02 }
        if result != 0 { status &= ~0x04 }
        return UInt32(result)
    }

    /// XNZVC for add/subtract; `compare` leaves X unchanged.
    @inlinable mutating func setArithmeticFlags(_ operand: UInt32, _ source: UInt32, _ result: UInt32,
                                               mask: UInt32, subtract: Bool, compare: Bool = false) {
        let sign = (mask >> 1) &+ 1
        let carry = subtract ? source > operand : UInt64(operand) + UInt64(source) > UInt64(mask)
        let overflow = (subtract ? operand ^ source : ~(operand ^ source)) & (operand ^ result) & sign != 0
        status &= compare ? 0xFFF0 : 0xFFE0
        if result == 0 { status |= 4 }
        if result & sign != 0 { status |= 8 }
        if overflow { status |= 2 }
        if carry { status |= compare ? 1 : 0x11 }
    }

    @inlinable @inline(__always) static func signExtend(_ word: UInt16) -> UInt32 {
        UInt32(bitPattern: Int32(Int16(bitPattern: word)))
    }

    @inlinable @inline(__always) static func fetchLong<Bus: M68KBus>(at address: UInt32, memory: inout Bus) throws -> UInt32 {
        let high = try memory.readAlignedWord(at: address)
        return UInt32(high) << 16 | UInt32(try memory.readAlignedWord(at: address &+ 2))
    }

    /// Split non-long-aligned operands into aligned bus accesses (MC68040UM 7.3).
    @inlinable @inline(__always) static func readOperandLong<Bus: M68KBus>(at address: UInt32, memory: inout Bus) throws -> UInt32 {
        if address & 3 == 0 { return try memory.longRead(at: address) }
        if address & 1 == 0 {
            let high = try memory.readWord(at: address)
            return UInt32(high) << 16 | UInt32(try memory.readWord(at: address &+ 2))
        }
        let high = try memory.readByte(at: address)
        let middle = try memory.readWord(at: address &+ 1)
        let low = try memory.readByte(at: address &+ 3)
        return UInt32(high) << 24 | UInt32(middle) << 8 | UInt32(low)
    }

    @inlinable @inline(__always) static func writeOperandLong<Bus: M68KBus>(_ value: UInt32, at address: UInt32, memory: inout Bus) throws {
        if address & 3 == 0 { try memory.writeLong(value, at: address) }
        else if address & 1 == 0 {
            try memory.writeWord(UInt16(value >> 16), at: address)
            try memory.writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
        } else {
            try memory.writeByte(UInt8(value >> 24), at: address)
            try memory.writeWord(UInt16(truncatingIfNeeded: value >> 8), at: address &+ 1)
            try memory.writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 3)
        }
    }

    /// Integer-register, CACR and TC portion of external reset, not the RESET instruction.
    /// Reads physical vectors at 0 and 4, clears VBR/CACR/trace/master and TC enable,
    /// preserves TC page size, and enters supervisor interrupt mode at mask 7.
    /// No prefetch, timing, ATC/cache storage/FPU reset or double-bus-fault halt is modelled.
    /// A bus error is a host diagnostic and leaves this value unchanged; the machine
    /// remains responsible for resetting its own devices.
    @inlinable public mutating func reset<Bus: M68KBus>(memory: inout Bus) throws {
        let stackPointer = try memory.longRead(at: 0)
        let entry = try memory.longRead(at: 4)
        status = (status & 0x001F) | 0x2700
        vectorBaseRegister = 0
        cacheControl = 0
        if model == .mc68030 { translationControl &= 0x7FFF_FFFF } // The MC68030's E is bit 31.
        else { translationControl &= 0x4000 } // Reset clears E but preserves P (MC68040UM 3.1.2).
        if model == .mc68060 {
            // MC68060UM 7.4 and 3.2.2.5: reset clears BUSCR and PCR's EDEBUG, DFP and ESS. The
            // MC68060's own TC bits (13–1) are cleared too (MC68060RPT section 5).
            translationControl &= 0xC000
            busControl = 0
            processorConfiguration &= 0xFFFF_FF00
        }
        // External reset disables all TTRs (MC68040UM 3.6.1).
        instructionTranslation0 &= ~0x8000
        instructionTranslation1 &= ~0x8000
        dataTranslation0 &= ~0x8000
        dataTranslation1 &= ~0x8000
        translationCache.cache.flush()
        interruptStackPointer = stackPointer
        programCounter = entry
    }
}
