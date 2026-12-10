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
    /// The processor this value behaves as: `MC68040()` is a 68040; `MC68020` and `MC68030`
    /// each hold a value set to theirs. The models share the integer core and differ in
    /// control registers, exception frames, the F-line and memory management.
    @usableFromInline enum Model: UInt8, Sendable { case mc68020, mc68030, mc68040 }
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
    @inlinable public var translationControlRegister: UInt32 {
        get { translationControl }
        set { translationControl = newValue & 0xC000; translationCache.cache.flush() }
    }

    /// CACR enable bits only (MC68040UM 4.2); cache storage/timing is not modelled.
    /// As an MC68030 the bits kept are WA, DBE, FD, ED, IBE, FI and EI; as an MC68020, F and
    /// E. The clear bits read as zero. System software tells the models apart by these.
    @inlinable public var cacheControlRegister: UInt32 {
        get { cacheControl }
        set { cacheControl = newValue & (model == .mc68040 ? 0x8000_8000 : model == .mc68030 ? 0x3313 : 0x0003) }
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
        }
    }

    /// Host/debugger access; retain T1, T0, S, M, interrupt mask and CCR only.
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

    /// A7 selects USP in user mode, otherwise ISP (M clear) or MSP (M set).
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
                try cpu.execute(memory: &bus)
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
                    while true {
                        instructionAddress = cpu.programCounter
                        // Without tracing the instruction word is read here, and the common
                        // simple instructions are run by `executeFast`.
                        if cpu.status & 0xC000 == 0 && !cpu.stopped && !cpu.tracePending {
                            let fetched: Result<UInt16, any Error>
                            do { fetched = .success(try bus.readAlignedWord(at: instructionAddress)) }
                            catch { fetched = .failure(error) }
                            if case .success(let opcode) = fetched, fast[Int(opcode)] != 0 {
                                try cpu.executeFast(opcode, kind: fast[Int(opcode)], memory: &bus)
                            } else {
                                try cpu.execute(memory: &bus, fetched: fetched)
                            }
                        } else {
                            try cpu.execute(memory: &bus)
                        }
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
    @inlinable mutating func takeAccessFault<Bus: M68KBus>(address: UInt32, write: Bool, pc: UInt32, memory: inout Bus,
                                                          translationSupervisor: Bool? = nil) throws {
        let user = status & 0x2000 == 0
        try translated(memory: &memory, supervisor: true) { cpu, bus in
            if cpu.model != .mc68040 {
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
            let ssw: UInt16 = (translationSupervisor == nil ? 0 : 0x0400) | (write ? 0 : 0x0100) | 0x0020 | (userSpace ? 1 : 5)
            try Self.writeOperandWord(ssw, at: stack &+ 12, memory: &bus)
            try Self.writeOperandLong(address, at: stack &+ 20, memory: &bus)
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
    /// an MC68020/MC68030 has the bus-fault frame (as MAME's m68ki_exception_address_error
    /// stacks it), with a read of the program space in its SSW; that of the 68040 a format
    /// $2 frame whose address field is the odd address less one. Any other error is rethrown,
    /// and so is an address error whose own vector is odd.
    @usableFromInline mutating func takeInstructionFault<Bus: M68KBus>(_ error: any Error, memory: inout Bus) throws {
        var next = self
        switch error {
        case CPUError.unsupportedInstruction(let opcode, _) where !stopsOnIllegalInstruction:
            try next.enterShortException(vector: opcode >= 0xF000 ? 11 : 4, savedPC: programCounter, memory: &memory)
        case CPUError.addressError(let address, _) where !stopsOnAddressError:
            if model == .mc68040 {
                try next.enterFormat2Exception(vector: 3, savedPC: programCounter, instructionAddress: address & ~1, memory: &memory)
            } else {
                let statusWord: UInt16 = 0x0040 | 0x0020 | (status & 0x2000 == 0 ? 2 : 6)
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

    /// The instruction group of an opcode: the index of the first pattern below that matches,
    /// which is the `case` that executes it in `executeInstruction`.
    @usableFromInline static func decodeClass(_ opcode: UInt16) -> UInt8 {
        switch opcode {
        case 0x1000...0x3FFF: return 0
        case _ where opcode & 0xF0F8 == 0x50C8: return 1
        case _ where opcode & 0xF0F8 == 0x50F8 && (2...4).contains(opcode & 7): return 43
        case _ where opcode & 0xF000 == 0x5000: return 2
        case _ where opcode & 0xF100 == 0x7000: return 3
        case 0x6000...0x6FFF: return 4
        case 0x4E75: return 5
        case 0xF200...0xF23F: return 6
        case 0xF240...0xF27F where opcode & 0x3F <= 0x3C: return 7
        case 0xF280...0xF2FF where opcode & 0x20 == 0: return 8
        case 0xF300...0xF37F: return 9
        case 0x4E71: return 10
        case 0xF548...0xF54F, 0xF568...0xF56F: return 11
        case 0xF500...0xF51F: return 12
        case _ where opcode & 0xF138 == 0x0108: return 13
        case 0xF600...0xF627: return 14
        case 0x4AFC, 0x4848...0x484F: return 15
        case 0xA000...0xAFFF: return 16
        case 0x4E72: return 17
        case 0x4E74: return 18
        case 0x4E76: return 19
        case 0x4E77: return 20
        case _ where (opcode & 0xFFC0 == 0x40C0 || opcode & 0xFFC0 == 0x42C0
            || opcode & 0xFFC0 == 0x44C0 || opcode & 0xFFC0 == 0x4AC0 || opcode & 0xFFC0 == 0x4800)
            && opcode & 0x0038 != 0x0008: return 21
        case _ where (opcode & 0xF1C0 == 0x4180 || opcode & 0xF1C0 == 0x4100) && opcode & 0x0038 != 0x0008: return 22
        case _ where opcode & 0xF1F8 == 0xC140 || opcode & 0xF1F8 == 0xC148 || opcode & 0xF1F8 == 0xC188: return 23
        case _ where (opcode & 0xF130 == 0xD100 || opcode & 0xF130 == 0x9100 || opcode & 0xF138 == 0xB108)
            && opcode & 0x00C0 != 0x00C0: return 24
        case _ where opcode & 0xF1F0 == 0xC100 || opcode & 0xF1F0 == 0x8100: return 25
        case _ where opcode & 0xF1F0 == 0x8140 || opcode & 0xF1F0 == 0x8180: return 44
        case _ where opcode & 0xF9C0 == 0x00C0 && opcode & 0x0600 != 0x0600: return 45
        case _ where opcode & 0xF9C0 == 0x08C0 && opcode & 0x0600 != 0: return 46
        case _ where opcode & 0xFF00 == 0x0E00 && opcode & 0x00C0 != 0x00C0: return 47
        case _ where opcode & 0xFFC0 == 0x4EC0 || opcode & 0xFFC0 == 0x4E80 || (opcode & 0xF1C0 == 0x41C0 && opcode & 0x0038 != 0): return 26
        case _ where opcode & 0xFFC0 == 0x46C0: return 27
        case 0x4E40...0x4E4F: return 28
        case 0x4E60...0x4E6F, 0x4E70, 0x4E73: return 29
        case 0x4E7A, 0x4E7B: return 30
        case _ where opcode & 0xFF00 == 0xF400 && opcode & 0x0018 != 0: return 31
        case _ where opcode & 0xB0C0 == 0x80C0 || opcode & 0xFF80 == 0x4C00: return 32
        case _ where opcode & 0xF000 == 0x8000 || opcode & 0xF000 == 0x9000
            || opcode & 0xF000 == 0xB000 || opcode & 0xF000 == 0xC000 || opcode & 0xF000 == 0xD000: return 33
        case _ where (opcode & 0xFF00 == 0x0800 || opcode & 0xF100 == 0x0100) && opcode & 0x0038 != 0x0008: return 34
        case _ where (opcode & 0xFF00 == 0x0000 || opcode & 0xFF00 == 0x0200
            || opcode & 0xFF00 == 0x0400 || opcode & 0xFF00 == 0x0600
            || opcode & 0xFF00 == 0x0A00 || opcode & 0xFF00 == 0x0C00)
            && opcode & 0x00C0 != 0x00C0: return 35
        case _ where opcode & 0xF000 == 0x4000: return 36
        case _ where opcode & 0xF8C0 == 0xE8C0: return 37
        case _ where opcode & 0xF000 == 0xE000: return 38
        default: return 39
        }
    }

    /// `decodeClass` for all 65,536 opcodes, built once and shared by every CPU value.
    @usableFromInline struct Decoder: Equatable, @unchecked Sendable {
        @usableFromInline let table: UnsafePointer<UInt8>
        @usableFromInline static let shared = Decoder()
        init() {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            for opcode in 0...UInt16.max { storage[Int(opcode)] = MC68040.decodeClass(opcode) }
            table = UnsafePointer(storage)
        }

        @usableFromInline static let mc68020 = Decoder(model: .mc68020, floatingPoint: false)
        @usableFromInline static let mc68020FloatingPoint = Decoder(model: .mc68020, floatingPoint: true)
        @usableFromInline static let mc68030 = Decoder(model: .mc68030, floatingPoint: false)
        @usableFromInline static let mc68030FloatingPoint = Decoder(model: .mc68030, floatingPoint: true)
        /// The MC68020/MC68030 table: the 68040's with the F-line regrouped. The FPU
        /// instructions stay if a coprocessor is fitted, with FSAVE/FRESTORE in its frame
        /// formats (41); $F000–$F03F is the MC68030's memory management (42); everything
        /// else, the 68040's MOVE16, CINV/CPUSH, PFLUSH and PTEST included, is line F (40).
        init(model: Model, floatingPoint: Bool) {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            storage.initialize(from: Self.shared.table, count: 65_536)
            if model == .mc68020 {
                for opcode in 0x06C0...0x06FF { storage[opcode] = 48 }
            }
            for opcode in 0xF000...0xFFFF {
                let group = storage[opcode]
                switch group {
                case 6, 7, 8: if !floatingPoint { storage[opcode] = 40 }
                case 9: storage[opcode] = floatingPoint ? 41 : 40
                default: storage[opcode] = model == .mc68030 && opcode <= 0xF03F ? 42 : 40
                }
            }
            table = UnsafePointer(storage)
        }
        @inlinable static func == (lhs: Decoder, rhs: Decoder) -> Bool { true }
    }

    /// Runs the instruction on this value in place. `previous`, the one copy made per
    /// instruction, serves the reads of pre-instruction state and restores it on a throw.
    /// `fetched` is the reading of the instruction word when the caller has made it
    /// already, as a value or as the error it threw.
    @inlinable mutating func execute<Bus: M68KBus>(memory: inout Bus, fetched: Result<UInt16, any Error>? = nil) throws {
        guard !stopped else { return }
        let previous = self
        do { try previous.executeInstruction(into: &self, memory: &memory, fetched: fetched) }
        catch {
            self = previous
            try takeInstructionFault(error, memory: &memory)
        }
    }

    /// The instructions of which loops that copy and fill memory are made, for which
    /// `executeBlockMove` stands in: MOVE.L (Ay)+,(Ax)+, MOVE.L Dy,(Ax)+ and DBF Dn,<label>.
    @inlinable @inline(__always) static func movesBlock(_ opcode: UInt16) -> Bool {
        opcode & 0xF1F8 == 0x20D8 || opcode & 0xF1F8 == 0x20C0 || opcode & 0xFFF8 == 0x51C8
    }

    /// As `execute` for an instruction word of `movesBlock` while neither trace bit is set:
    /// the same accesses in the same order and the same state afterwards, also when an
    /// access throws. It makes no copy of the processor and decodes nothing more.
    /// `executeFast` calls it. Measured on a loop of 32 moves and a DBF over plain memory:
    /// 11 ns an instruction instead of 20.
    @inlinable mutating func executeBlockMove<Bus: M68KBus>(_ opcode: UInt16, memory: inout Bus) throws {
        let base = programCounter &+ 2
        if opcode & 0xF000 == 0x5000 {
            // DBF: nothing changes before the displacement is read.
            do {
                let displacement = Self.signExtend(try memory.readAlignedWord(at: base))
                let register = Int(opcode & 7)
                let count = UInt16(truncatingIfNeeded: self[data: register]) &- 1
                self[data: register] = (self[data: register] & 0xFFFF_0000) | UInt32(count)
                programCounter = count != 0xFFFF ? base &+ displacement : base &+ 2
            } catch {
                try takeInstructionFault(error, memory: &memory)
            }
            return
        }
        let sourceRegister = Int(opcode & 7), destinationRegister = Int((opcode >> 9) & 7)
        let fromMemory = opcode & 0x0018 != 0
        // The address registers as they were, for an access that throws. With one register
        // as source and destination both are the same value.
        let source = fromMemory ? self[address: sourceRegister] : 0
        let destination = self[address: destinationRegister]
        do {
            let value: UInt32
            if fromMemory {
                self[address: sourceRegister] = source &+ 4
                value = try Self.readOperandLong(at: source, memory: &memory)
            } else {
                value = self[data: sourceRegister]
            }
            // The source's increment precedes the destination's address, as in `execute`.
            let address = self[address: destinationRegister]
            self[address: destinationRegister] = address &+ 4
            try Self.writeOperandLong(value, at: address, memory: &memory)
            status &= 0xFFF0
            if value == 0 { status |= 4 }
            if value & 0x8000_0000 != 0 { status |= 8 }
            programCounter = base
        } catch {
            self[address: destinationRegister] = destination
            if fromMemory { self[address: sourceRegister] = source }
            try takeInstructionFault(error, memory: &memory)
        }
    }

    /// Which instructions `executeFast` runs, and as what: 0 for none of them. Only
    /// instructions that every model decodes alike and that are legal, so that the table
    /// serves the MC68020, the MC68030 and the MC68040.
    @usableFromInline static func fastClass(_ opcode: UInt16) -> UInt8 {
        let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
        if movesBlock(opcode) { return 1 }
        switch decodeClass(opcode) {
        case 0:
            let byte = opcode >> 12 == 1
            let destinationMode = Int((opcode >> 6) & 7), destinationRegister = Int((opcode >> 9) & 7)
            guard !(byte && (mode == 1 || destinationMode == 1)), mode != 7 || register <= 4,
                  destinationMode != 7 || destinationRegister <= 1 else { return 0 }
            return 2
        case 1:
            return 3
        case 2:
            guard opcode & 0x00C0 != 0x00C0, mode != 7 || register <= 1, !(mode == 1 && opcode & 0x00C0 == 0) else { return 0 }
            return mode == 1 ? 10 : 4
        case 4:
            guard (opcode >> 8) & 15 != 1, opcode & 0xFF != 0xFF else { return 0 }
            return opcode & 0xFF != 0 ? 11 : 5
        case 3:
            return 8
        case 36:
            let s = Int((opcode >> 6) & 3), group = opcode & 0xFF00
            guard s != 3, group == 0x4000 || group == 0x4200 || group == 0x4400 || group == 0x4600 || group == 0x4A00 else { return 0 }
            let test = group == 0x4A00
            guard mode != 7 || register <= (test ? 4 : 1), mode != 1 || (test && s != 0) else { return 0 }
            return 6
        case 33:
            let group = opcode & 0xF000
            let opmode = Int((opcode >> 6) & 7)
            let addressForm = opmode & 3 == 3
            let toEA = opmode >= 4 && !addressForm
            let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
            let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
            if addressForm && (group == 0x8000 || group == 0xC000) { return 0 }
            if mode == 7 && register > (toEA ? 1 : 4) { return 0 }
            if toEA && mode == 1 { return 0 }
            if toEA && mode == 0 && group != 0xB000 { return 0 }
            if mode == 1 && (size == 1 || logical) { return 0 }
            return 7
        case 38:
            return opcode & 0x00C0 != 0x00C0 ? 9 : 0
        default:
            return 0
        }
    }

    /// `fastClass` for all 65,536 opcodes, built once.
    @usableFromInline struct FastPath: @unchecked Sendable {
        @usableFromInline let table: UnsafePointer<UInt8>
        @usableFromInline static let shared = FastPath()
        init() {
            let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            for opcode in 0...UInt16.max { storage[Int(opcode)] = MC68040.fastClass(opcode) }
            table = UnsafePointer(storage)
        }
    }

    /// As `execute` for an instruction word of `fastClass` kind `kind`, while neither
    /// trace bit is set: the same accesses in the same order and the same state
    /// afterwards, also when an access throws. `execute` copies the whole processor for
    /// every instruction, to have the state before it at hand; here the instruction works
    /// on the processor itself, and what it changed before an access threw is put back:
    /// the program counter, the status and the two address registers its word names.
    /// Data registers are written only after the last access. Measured over plain memory
    /// (`runTiming`): 7 ns an instruction instead of 17 on a loop that fills 16-bit pixels,
    /// 8 instead of 18 on one that makes them from bytes.
    /// `operand` with the modes of most instructions decoded in place: the data and address
    /// registers, (An), (An)+, -(An) and (d16,An). The others are left to `operand`.
    @inlinable @inline(__always) mutating func fastOperand<Bus: M68KBus>(mode: Int, register: Int, size: Int, cursor: inout UInt32,
                                                                      opcode: UInt16, memory: inout Bus) throws -> Operand {
        switch mode {
        case 0: return .data(register)
        case 1: return .address(register)
        case 2: return .memory(self[address: register])
        case 3:
            let address = self[address: register]
            self[address: register] = address &+ UInt32(size == 1 && register == 7 ? 2 : size)
            return .memory(address)
        case 4:
            let address = self[address: register] &- UInt32(size == 1 && register == 7 ? 2 : size)
            self[address: register] = address
            return .memory(address)
        case 5:
            let displacement = Self.signExtend(try memory.readAlignedWord(at: cursor))
            cursor &+= 2
            return .memory(self[address: register] &+ displacement)
        default:
            return try operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
        }
    }

    @inlinable mutating func executeFast<Bus: M68KBus>(_ opcode: UInt16, kind: UInt8, memory: inout Bus) throws {
        let base = programCounter &+ 2
        let register = Int(opcode & 7)
        switch kind {
        case 1:
            try executeBlockMove(opcode, memory: &memory)
            return
        case 8:
            // MOVEQ
            let value = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode))))
            self[data: Int((opcode >> 9) & 7)] = value
            status &= 0xFFF0
            if value == 0 { status |= 4 }
            if value & 0x8000_0000 != 0 { status |= 8 }
            programCounter = base
            return
        case 9:
            // ASd/LSd/ROXd/ROd on Dn.
            let left = opcode & 0x0100 != 0
            let size = 1 << Int((opcode >> 6) & 3)
            let shift = Int((opcode >> 3) & 3)
            let field = Int((opcode >> 9) & 7)
            let count = opcode & 0x20 != 0 ? Int(self[data: field] & 63) : (field == 0 ? 8 : field)
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let sign = (mask >> 1) &+ 1
            var value = self[data: register] & mask
            var extend = status & 0x10 != 0
            var carry = false, overflow = false
            for _ in 0..<count {
                let outBit = left ? value & sign != 0 : value & 1 != 0
                let original = value
                switch shift {
                case 0: // AS
                    value = left ? (value << 1) & mask : (value >> 1) | (value & sign)
                    if left && (original ^ value) & sign != 0 { overflow = true }
                case 1: // LS
                    value = left ? (value << 1) & mask : value >> 1
                case 2: // ROX
                    let inBit: UInt32 = extend ? 1 : 0
                    value = left ? ((value << 1) & mask) | inBit : (value >> 1) | (inBit != 0 ? sign : 0)
                default: // RO
                    value = left ? ((value << 1) & mask) | (outBit ? 1 : 0) : (value >> 1) | (outBit ? sign : 0)
                }
                carry = outBit
                if shift != 3 { extend = outBit }
            }
            if count == 0 && shift == 2 { carry = extend }
            status &= shift == 3 || count == 0 ? 0xFFF0 : 0xFFE0
            if count != 0 && shift != 3 && extend { status |= 0x10 }
            if value == 0 { status |= 4 }
            if value & sign != 0 { status |= 8 }
            if overflow { status |= 2 }
            if carry { status |= 1 }
            self[data: register] = (self[data: register] & ~mask) | (value & mask)
            programCounter = base
            return
        case 10:
            // ADDQ / SUBQ to an address register: the whole register, no condition codes.
            let quick = UInt32((opcode >> 9) & 7 == 0 ? 8 : (opcode >> 9) & 7)
            self[address: register] = opcode & 0x0100 != 0 ? self[address: register] &- quick : self[address: register] &+ quick
            programCounter = base
            return
        case 11:
            // Bcc / BRA with a byte displacement
            let condition = Int((opcode >> 8) & 15)
            programCounter = condition == 0 || conditionHolds(condition)
                ? base &+ UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode)))) : base
            return
        default:
            break
        }
        // The instructions that access memory. What they may have changed when an access throws:
        let instructionAddress = programCounter, statusBefore = status
        let other = Int((opcode >> 9) & 7)
        let registerBefore = self[address: register], otherBefore = self[address: other]
        let mode = Int((opcode >> 3) & 7)
        do {
            // From here on this value is what `execute` calls `next`.
            programCounter = base
            switch kind {
            case 2:
                // MOVE / MOVEA
                let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
                let destinationMode = Int((opcode >> 6) & 7)
                var cursor = base
                let source = try fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let value = try read(source, size: size, memory: &memory)
                // Source updates precede destination decoding, as on the MC68000.
                let destination = try fastOperand(mode: destinationMode, register: other, size: size,
                                              cursor: &cursor, opcode: opcode, memory: &memory)
                if destinationMode == 1 {
                    self[address: other] = size == 2 ? Self.signExtend(UInt16(value)) : value
                } else {
                    try write(value, to: destination, size: size, memory: &memory)
                    status &= 0xFFF0
                    if value == 0 { status |= 4 }
                    if value & (UInt32(1) << UInt32(size * 8 - 1)) != 0 { status |= 8 }
                }
                programCounter = cursor
            case 3:
                // DBcc
                let displacement = Self.signExtend(try memory.readAlignedWord(at: base))
                programCounter = base &+ 2
                if !conditionHolds(Int((opcode >> 8) & 15)) {
                    let count = UInt16(truncatingIfNeeded: self[data: register]) &- 1
                    self[data: register] = (self[data: register] & 0xFFFF_0000) | UInt32(count)
                    if count != 0xFFFF { programCounter = base &+ displacement }
                }
            case 4:
                // ADDQ / SUBQ
                let size = 1 << Int((opcode >> 6) & 3)
                var cursor = base
                let ea = try fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let quick = UInt32(other == 0 ? 8 : other)
                let subtract = opcode & 0x0100 != 0
                if mode == 1 {
                    self[address: register] = subtract ? self[address: register] &- quick : self[address: register] &+ quick
                } else {
                    let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                    let sign: UInt32 = size == 1 ? 0x80 : size == 2 ? 0x8000 : 0x8000_0000
                    let operand = try read(ea, size: size, memory: &memory)
                    let result = (subtract ? operand &- quick : operand &+ quick) & mask
                    let carry = subtract ? quick > operand : UInt64(operand) + UInt64(quick) > UInt64(mask)
                    let overflow = (subtract ? operand ^ quick : ~(operand ^ quick)) & (operand ^ result) & sign != 0
                    status &= 0xFFE0
                    if result == 0 { status |= 4 }
                    if result & sign != 0 { status |= 8 }
                    if overflow { status |= 2 }
                    if carry { status |= 0x11 }
                    try write(result, to: ea, size: size, memory: &memory)
                }
                programCounter = cursor
            case 5:
                // Bcc / BRA with a byte or word displacement
                let short = UInt8(truncatingIfNeeded: opcode)
                let displacement: UInt32
                var following = base
                if short == 0 {
                    displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                    following = base &+ 2
                } else {
                    displacement = UInt32(bitPattern: Int32(Int8(bitPattern: short)))
                }
                let condition = Int((opcode >> 8) & 15)
                programCounter = condition == 0 || conditionHolds(condition) ? base &+ displacement : following
            case 6:
                // NEGX / CLR / NEG / NOT / TST
                let group = opcode & 0xFF00
                let size = 1 << Int((opcode >> 6) & 3)
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                var cursor = base
                let ea = try fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let operand = try group == 0x4200 ? 0 : read(ea, size: size, memory: &memory)
                var result = operand
                switch group {
                case 0x4000:
                    let extend: UInt32 = statusBefore & 0x10 != 0 ? 1 : 0
                    result = (0 &- operand &- extend) & mask
                    let wasZero = statusBefore & 4
                    let sign = (mask >> 1) &+ 1
                    status &= 0xFFE0
                    if result == 0 { status |= wasZero }
                    if result & sign != 0 { status |= 8 }
                    if operand & result & sign != 0 { status |= 2 }
                    if operand != 0 || extend != 0 { status |= 0x11 }
                case 0x4400:
                    result = (0 &- operand) & mask
                    setArithmeticFlags(0, operand, result, mask: mask, subtract: true)
                case 0x4600:
                    result = ~operand & mask
                    setLogicFlags(result, mask: mask)
                default: // CLR (no read on the 68040) and TST
                    setLogicFlags(result, mask: mask)
                }
                if group != 0x4A00 { try write(result, to: ea, size: size, memory: &memory) }
                programCounter = cursor
            default:
                // OR/SUB/CMP/EOR/AND/ADD and SUBA/CMPA/ADDA
                let group = opcode & 0xF000
                let opmode = Int((opcode >> 6) & 7)
                let addressForm = opmode & 3 == 3
                let toEA = opmode >= 4 && !addressForm
                let compare = group == 0xB000 && !toEA
                let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
                let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
                var cursor = base
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                let ea = try fastOperand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let eaValue = try read(ea, size: size, memory: &memory)
                let width: UInt32 = addressForm ? .max : mask
                let sign: UInt32 = width == 0xFF ? 0x80 : width == 0xFFFF ? 0x8000 : 0x8000_0000
                let source: UInt32, operand: UInt32
                if toEA {
                    source = self[data: other] & mask
                    operand = eaValue
                } else if addressForm {
                    source = size == 2 ? Self.signExtend(UInt16(eaValue)) : eaValue
                    operand = self[address: other]
                } else {
                    source = eaValue
                    operand = self[data: other] & mask
                }
                let result: UInt32
                if logical {
                    result = group == 0x8000 ? operand | source : group == 0xC000 ? operand & source : operand ^ source
                    status &= 0xFFF0
                    if result == 0 { status |= 4 }
                    if result & sign != 0 { status |= 8 }
                } else {
                    let add = group == 0xD000
                    result = (add ? operand &+ source : operand &- source) & width
                    if compare || !addressForm {
                        let carry = add ? UInt64(operand) + UInt64(source) > UInt64(width) : source > operand
                        let overflow = (add ? ~(operand ^ source) : operand ^ source) & (operand ^ result) & sign != 0
                        status &= compare ? 0xFFF0 : 0xFFE0
                        if result == 0 { status |= 4 }
                        if result & sign != 0 { status |= 8 }
                        if overflow { status |= 2 }
                        if carry { status |= compare ? 1 : 0x11 }
                    }
                }
                if compare {
                } else if addressForm {
                    self[address: other] = result
                } else if toEA {
                    try write(result, to: ea, size: size, memory: &memory)
                } else {
                    self[data: other] = (self[data: other] & ~mask) | result
                }
                programCounter = cursor
            }
        } catch {
            programCounter = instructionAddress
            status = statusBefore
            self[address: register] = registerBefore
            self[address: other] = otherBefore
            try takeInstructionFault(error, memory: &memory)
        }
    }

    /// `self` is the state before the instruction; `next` starts equal to it and receives the effects.
    @inlinable func executeInstruction<Bus: M68KBus>(into next: inout MC68040, memory: inout Bus,
                                                    fetched: Result<UInt16, any Error>? = nil) throws {
        var opcode = try fetched?.get() ?? memory.readAlignedWord(at: programCounter)
        // M68000PM BKPT (4-53): CPU-space acknowledgement supplies the instruction
        // word on 020/030. Extensions still come from the original instruction stream.
        // The 040 acknowledges too, but always takes the illegal-instruction exception.
        if opcode & 0xFFF8 == 0x4848 {
            let replacement = memory.acknowledgeBreakpoint(model == .mc68040 ? 0 : UInt8(opcode & 7))
            if model != .mc68040, let replacement {
                guard replacement & 0xFFF8 != 0x4848 else {
                    throw ExecutionError.recursiveBreakpointNotImplemented
                }
                opcode = replacement
            }
        }
        let base = programCounter &+ 2
        var floatingBranchTaken = false
        next.programCounter = base
        next.instructionException = 0
        // One table load and an indexed jump: `decodeClass` holds the patterns, in the order
        // that decides between overlapping ones.
        switch decoder.table[Int(opcode)] {
        // Most frequent instructions first: guarded cases are tested in order, and none of
        // the cases below matches these opcodes, so the order does not change decoding.
        case 0:
            // MOVE / MOVEA, all addressing modes incl. 68020+ indexing (M68000PRM 4-116–4-120).
            let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
            let sourceMode = Int((opcode >> 3) & 7), sourceRegister = Int(opcode & 7)
            let destinationMode = Int((opcode >> 6) & 7), destinationRegister = Int((opcode >> 9) & 7)
            guard !(size == 1 && (sourceMode == 1 || destinationMode == 1)),
                  sourceMode != 7 || sourceRegister <= 4,
                  destinationMode != 7 || destinationRegister <= 1 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            var cursor = base
            let source = try next.operand(mode: sourceMode, register: sourceRegister, size: size,
                                          cursor: &cursor, opcode: opcode, memory: &memory)
            let value = try next.read(source, size: size, memory: &memory)
            // Source updates precede destination decoding, as on the MC68000.
            let destination = try next.operand(mode: destinationMode, register: destinationRegister, size: size,
                                               cursor: &cursor, opcode: opcode, memory: &memory)
            if destinationMode == 1 {
                next[address: destinationRegister] = size == 2 ? Self.signExtend(UInt16(value)) : value
            } else {
                try next.write(value, to: destination, size: size, memory: &memory)
                next.status &= 0xFFF0
                if value == 0 { next.status |= 4 }
                if value & (UInt32(1) << UInt32(size * 8 - 1)) != 0 { next.status |= 8 }
            }
            next.programCounter = cursor
        case 1:
            // DBcc Dn,<label>: low word counts down to -1 (M68000PRM).
            let displacement = Self.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = base &+ 2
            if !conditionHolds(Int((opcode >> 8) & 15)) {
                let register = Int(opcode & 7)
                let count = UInt16(truncatingIfNeeded: self[data: register]) &- 1
                next[data: register] = (self[data: register] & 0xFFFF_0000) | UInt32(count)
                if count != 0xFFFF { next.programCounter = base &+ displacement }
            }
        case 2:
            // ADDQ/SUBQ and Scc (M68000PRM); TRAPcc is group 43.
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let scc = opcode & 0x00C0 == 0x00C0
            let size = scc ? 1 : 1 << Int((opcode >> 6) & 3)
            guard mode != 7 || register <= 1, !(mode == 1 && (scc || size == 1)) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            if scc {
                try next.write(conditionHolds(Int((opcode >> 8) & 15)) ? 0xFF : 0, to: ea, size: 1, memory: &memory)
            } else {
                let quick = UInt32((opcode >> 9) & 7 == 0 ? 8 : (opcode >> 9) & 7)
                let subtract = opcode & 0x0100 != 0
                if mode == 1 {
                    next[address: register] = subtract ? next[address: register] &- quick : next[address: register] &+ quick
                } else {
                    let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                    let sign: UInt32 = size == 1 ? 0x80 : size == 2 ? 0x8000 : 0x8000_0000
                    let operand = try next.read(ea, size: size, memory: &memory)
                    let result = (subtract ? operand &- quick : operand &+ quick) & mask
                    let carry = subtract ? quick > operand : UInt64(operand) + UInt64(quick) > UInt64(mask)
                    let overflow = (subtract ? operand ^ quick : ~(operand ^ quick)) & (operand ^ result) & sign != 0
                    next.status &= 0xFFE0
                    if result == 0 { next.status |= 4 }
                    if result & sign != 0 { next.status |= 8 }
                    if overflow { next.status |= 2 }
                    if carry { next.status |= 0x11 }
                    try next.write(result, to: ea, size: size, memory: &memory)
                }
            }
            next.programCounter = cursor
        case 3:
            let value = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: opcode))))
            next[data: Int((opcode >> 9) & 7)] = value
            next.status &= 0xFFF0
            if value == 0 { next.status |= 4 }
            if value & 0x8000_0000 != 0 { next.status |= 8 }
        case 4:
            let short = UInt8(truncatingIfNeeded: opcode)
            let displacement: UInt32
            if short == 0 {
                displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                next.programCounter = base &+ 2
            } else if short == 0xFF {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                displacement = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            } else {
                displacement = UInt32(bitPattern: Int32(Int8(bitPattern: short)))
            }
            let condition = Int((opcode >> 8) & 15)
            if condition == 1 {
                let stack = self[address: 7] &- 4
                try Self.writeOperandLong(next.programCounter, at: stack, memory: &memory)
                next[address: 7] = stack
            }
            if condition <= 1 || conditionHolds(condition) {
                next.programCounter = base &+ displacement
            }
        case 5: // RTS; data operands need not be aligned.
            next.programCounter = try Self.readOperandLong(at: self[address: 7], memory: &memory)
            next[address: 7] = self[address: 7] &+ 4
        case 6:
            try next.floatingPointInstruction(opcode, instructionAddress: programCounter, memory: &memory)
        case 7:
            // FScc, FDBcc and FTRAPcc share an extension word holding the predicate.
            let predicate = try memory.readAlignedWord(at: base)
            guard predicate & 0xFFE0 == 0 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            if mode == 1 {
                // FDBcc Dn,<label>: as DBcc, with the displacement counted from its own
                // address (MAME m68kfpu.cpp fdbcc).
                let displacement = Self.signExtend(try memory.readAlignedWord(at: base &+ 2))
                next.programCounter = base &+ 4
                if !(try next.floatingPointConditionHolds(Int(predicate))) {
                    let count = UInt16(truncatingIfNeeded: self[data: register]) &- 1
                    next[data: register] = (self[data: register] & 0xFFFF_0000) | UInt32(count)
                    if count != 0xFFFF { next.programCounter = base &+ 2 &+ displacement }
                }
            } else if mode == 7 && register >= 2 {
                // FTRAPcc with a word, a long or no operand: vector 7, as TRAPV.
                var cursor = base &+ 2
                for _ in 0..<(register == 2 ? 1 : register == 3 ? 2 : 0) {
                    _ = try memory.readAlignedWord(at: cursor)
                    cursor &+= 2
                }
                next.programCounter = cursor
                if try next.floatingPointConditionHolds(Int(predicate)) {
                    try next.enterFormat2Exception(vector: 7, savedPC: cursor, instructionAddress: programCounter, memory: &memory)
                }
            } else {
                // FScc <ea>: the byte becomes all ones when the predicate holds.
                var cursor = base &+ 2
                let target = try next.operand(mode: mode, register: register, size: 1,
                                              cursor: &cursor, opcode: opcode, memory: &memory)
                let holds = try next.floatingPointConditionHolds(Int(predicate))
                try next.write(holds ? 0xFF : 0, to: target, size: 1, memory: &memory)
                next.programCounter = cursor
            }
        case 8:
            // FBcc with a word or long displacement from the extension word's address.
            let displacement: UInt32
            if opcode & 0x40 == 0 {
                displacement = UInt32(bitPattern: Int32(Int16(bitPattern: try memory.readAlignedWord(at: base))))
                next.programCounter = base &+ 2
            } else {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                displacement = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            }
            floatingBranchTaken = try next.floatingPointConditionHolds(Int(opcode & 0x1F))
            if floatingBranchTaken { next.programCounter = base &+ displacement }
        case 9:
            // MC68040UM 9.7.1: four-byte null/idle frames, supervisor only.
            let restore = opcode & 0x40 != 0
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let valid = mode == 2 || mode == 5 || mode == 6
                || mode == (restore ? 3 : 4) || (mode == 7 && register <= (restore ? 3 : 1))
            guard valid else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            var cursor = base
            guard case .memory(let address) = try next.operand(mode: mode, register: register, size: 4,
                                                                cursor: &cursor, opcode: opcode, memory: &memory) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            if restore {
                let header = try Self.readOperandLong(at: address, memory: &memory)
                switch header >> 16 {
                case _ where header >> 24 == 0: // Null-frame size byte is undefined (MC68040UM Fig. 9-10b).
                    next.fpRegisters = FPRegisterFile()
                    next.floatingPointControl = 0
                    next.floatingPointStatus = 0
                    next.floatingPointInstructionAddress = 0
                    next.floatingPointNull = true
                case 0x4100:
                    next.floatingPointNull = false
                case 0x4130, 0x4160:
                    // Pending-operation frames need exception/pipeline emulation, not an idle restore.
                    throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
                default:
                    next = self
                    try next.enterShortException(vector: 14, savedPC: programCounter, memory: &memory)
                    next.tracePending = traces(opcode, base: base, after: next)
                    return
                }
            } else {
                try Self.writeOperandLong(floatingPointNull ? 0 : 0x4100_0000, at: address, memory: &memory)
            }
            next.programCounter = cursor
        case 10: break // NOP
        case 11:
            // PTESTW/PTESTR (An) (MC68040UM 3.5): translate using DFC and set MMUSR.
            // Sets R and the physical page on success, B on a fault; T/S/U/M/W detail is minimal.
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            let logical = self[address: Int(opcode & 7)]
            let write = opcode & 0x20 == 0
            let supervisor = destinationFunctionCode & 4 != 0
            var result = memory.ptest(logical, write: write, supervisor: supervisor) ?? ((logical & 0xFFFF_F000) | 1)
            if translationControl & 0x8000 == 0 && result & 2 == 0 { result = (logical & 0xFFFF_F000) | 1 }
            next.mmuStatusRegister = result
        case 12:
            // PFLUSHN/PFLUSH/PFLUSHAN/PFLUSHA (MC68040UM 3.4.1): privileged; this core has no
            // architectural ATC; the host translation cache is simply flushed.
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
            } else {
                next.translationCache.cache.flush()
            }
        case 13:
            // MOVEP Dx,(d16,Ay) / (d16,Ay),Dx: alternate bytes, high byte first (M68000PRM 4-133).
            let dx = Int((opcode >> 9) & 7), ay = Int(opcode & 7)
            let opmode = (opcode >> 6) & 7
            let count = opmode & 1 != 0 ? 4 : 2
            let address = self[address: ay] &+ Self.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = base &+ 2
            if opmode >= 6 {
                let value = self[data: dx]
                for index in 0..<count {
                    try memory.writeByte(UInt8(truncatingIfNeeded: value >> UInt32((count - 1 - index) * 8)), at: address &+ UInt32(index * 2))
                }
            } else {
                var value: UInt32 = 0
                for index in 0..<count { value = value << 8 | UInt32(try memory.readByte(at: address &+ UInt32(index * 2))) }
                next[data: dx] = count == 4 ? value : (self[data: dx] & 0xFFFF_0000) | value
            }
        case 14:
            // MOVE16 (MC68040UM 9-?; M68000PRM 4-144): 16-byte aligned line copy.
            // Low four address bits are ignored; postincrement adds 16.
            let source: UInt32, destination: UInt32
            if opcode & 0xFFF8 == 0xF620 {
                let word = try memory.readAlignedWord(at: base)
                guard word & 0x8FFF == 0x8000 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
                let ax = Int(opcode & 7), ay = Int((word >> 12) & 7)
                source = self[address: ax]
                destination = self[address: ay]
                next[address: ax] = source &+ 16
                next[address: ay] = (ax == ay ? source : destination) &+ 16
                next.programCounter = base &+ 2
            } else if opcode < 0xF620 {
                let ay = Int(opcode & 7)
                let absolute = try Self.fetchLong(at: base, memory: &memory)
                next.programCounter = base &+ 4
                let mode = (opcode >> 3) & 3
                let register = self[address: ay]
                (source, destination) = mode & 1 == 0 ? (register, absolute) : (absolute, register)
                if mode & 2 == 0 { next[address: ay] = register &+ 16 }
            } else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            let sourceLine = source & ~15, destinationLine = destination & ~15
            let first = try memory.readLong(at: sourceLine)
            let second = try memory.readLong(at: sourceLine &+ 4)
            let third = try memory.readLong(at: sourceLine &+ 8)
            let fourth = try memory.readLong(at: sourceLine &+ 12)
            try memory.writeLong(first, at: destinationLine)
            try memory.writeLong(second, at: destinationLine &+ 4)
            try memory.writeLong(third, at: destinationLine &+ 8)
            try memory.writeLong(fourth, at: destinationLine &+ 12)
        case 15: // ILLEGAL, and BKPT without replacement (or any BKPT on 68040)
            try next.enterShortException(vector: 4, savedPC: programCounter, memory: &memory)
        case 16: // Line 1010 emulator: Macintosh toolbox traps (vector 10).
            try next.enterShortException(vector: 10, savedPC: programCounter, memory: &memory)
        case 17: // STOP #imm (privileged)
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            let value = try memory.readAlignedWord(at: base)
            next.programCounter = base &+ 2
            next.statusRegister = value
            next.stopped = true
        case 18: // RTD #d16
            let displacement = Self.signExtend(try memory.readAlignedWord(at: base))
            next.programCounter = try Self.readOperandLong(at: self[address: 7], memory: &memory)
            next[address: 7] = self[address: 7] &+ 4 &+ displacement
        case 19: // TRAPV
            if status & 2 != 0 {
                try next.enterFormat2Exception(vector: 7, savedPC: base, instructionAddress: programCounter, memory: &memory)
            }
        case 20: // RTR
            let stack = self[address: 7]
            let condition = try Self.readOperandWord(at: stack, memory: &memory)
            next.programCounter = try Self.readOperandLong(at: stack &+ 2, memory: &memory)
            next[address: 7] = stack &+ 6
            next.status = (status & 0xFF00) | (condition & 0x1F)
        case 21:
            // MOVE from SR (privileged), MOVE from/to CCR, TAS and NBCD (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let kind = opcode & 0xFFC0
            guard mode != 7 || register <= (kind == 0x44C0 ? 4 : 1) else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            if kind == 0x40C0 && status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            var cursor = base
            let size = kind == 0x4AC0 || kind == 0x4800 ? 1 : 2
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            switch kind {
            case 0x40C0: try next.write(UInt32(status), to: ea, size: 2, memory: &memory)
            case 0x42C0: try next.write(UInt32(status & 0x1F), to: ea, size: 2, memory: &memory)
            case 0x44C0:
                let value = try next.read(ea, size: 2, memory: &memory)
                next.status = (next.status & 0xFF00) | UInt16(value & 0x1F)
            case 0x4AC0:
                let value = try next.read(ea, size: 1, memory: &memory)
                next.setLogicFlags(value, mask: 0xFF)
                try next.write(value | 0x80, to: ea, size: 1, memory: &memory)
            default:
                let value = try next.read(ea, size: 1, memory: &memory)
                let result = next.decimal(0, value, subtract: true)
                try next.write(result, to: ea, size: 1, memory: &memory)
            }
            next.programCounter = cursor
        case 22:
            // CHK.W / CHK.L <ea>,Dn: format $2 frame, vector 6 (M68000PRM 4-69).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 7 || register <= 4 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
            let long = opcode & 0x0080 == 0
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: long ? 4 : 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let raw = try next.read(ea, size: long ? 4 : 2, memory: &memory)
            let dn = next[data: Int((opcode >> 9) & 7)]
            let bound = long ? Int64(Int32(bitPattern: raw)) : Int64(Int16(bitPattern: UInt16(raw)))
            let value = long ? Int64(Int32(bitPattern: dn)) : Int64(Int16(bitPattern: UInt16(truncatingIfNeeded: dn)))
            next.programCounter = cursor
            if value < 0 || value > bound {
                next.status = (next.status & ~8) | (value < 0 ? 8 : 0)
                try next.enterFormat2Exception(vector: 6, savedPC: cursor, instructionAddress: programCounter, memory: &memory)
            }
        case 23:
            // EXG Dx,Dy / Ax,Ay / Dx,Ay.
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            switch opcode & 0x01F8 {
            case 0x0140: (next[data: x], next[data: y]) = (self[data: y], self[data: x])
            case 0x0148: (next[address: x], next[address: y]) = (self[address: y], self[address: x])
            default: (next[data: x], next[address: y]) = (self[address: y], self[data: x])
            }
        case 24:
            // ADDX/SUBX Dy,Dx or -(Ay),-(Ax); CMPM (Ay)+,(Ax)+.
            let size = 1 << Int((opcode >> 6) & 3)
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            var cursor = base
            if opcode & 0xF000 == 0xB000 {
                let source = try next.operand(mode: 3, register: y, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let s = try next.read(source, size: size, memory: &memory)
                let destination = try next.operand(mode: 3, register: x, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let d = try next.read(destination, size: size, memory: &memory)
                next.setArithmeticFlags(d, s, (d &- s) & mask, mask: mask, subtract: true, compare: true)
                break
            }
            let memoryForm = opcode & 8 != 0
            let source = try next.operand(mode: memoryForm ? 4 : 0, register: y, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let s = try next.read(source, size: size, memory: &memory)
            let destination = try next.operand(mode: memoryForm ? 4 : 0, register: x, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let d = try next.read(destination, size: size, memory: &memory)
            let extend: UInt32 = status & 0x10 != 0 ? 1 : 0
            let subtract = opcode & 0xF000 == 0x9000
            let result = (subtract ? d &- s &- extend : d &+ s &+ extend) & mask
            let sign = (mask >> 1) &+ 1
            let carry = subtract ? UInt64(s) + UInt64(extend) > UInt64(d) : UInt64(d) + UInt64(s) + UInt64(extend) > UInt64(mask)
            let overflow = (subtract ? d ^ s : ~(d ^ s)) & (d ^ result) & sign != 0
            let zero = next.status & 4
            next.status &= 0xFFE0
            if result == 0 { next.status |= zero }
            if result & sign != 0 { next.status |= 8 }
            if overflow { next.status |= 2 }
            if carry { next.status |= 0x11 }
            try next.write(result, to: destination, size: size, memory: &memory)
        case 25:
            // ABCD / SBCD Dy,Dx or -(Ay),-(Ax).
            let x = Int((opcode >> 9) & 7), y = Int(opcode & 7)
            var cursor = base
            let memoryForm = opcode & 8 != 0
            let source = try next.operand(mode: memoryForm ? 4 : 0, register: y, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
            let s = try next.read(source, size: 1, memory: &memory)
            let destination = try next.operand(mode: memoryForm ? 4 : 0, register: x, size: 1, cursor: &cursor, opcode: opcode, memory: &memory)
            let d = try next.read(destination, size: 1, memory: &memory)
            let result = next.decimal(d, s, subtract: opcode & 0xF000 == 0x8000)
            try next.write(result, to: destination, size: 1, memory: &memory)
        case 26:
            // Non-indexed control modes (M68000PRM 2.2 and JMP/JSR/LEA).
            // Resolve before changing A7, including JSR (A7) and LEA (A7),A7.
            let mode = (opcode >> 3) & 7
            let register = Int(opcode & 7)
            let target: UInt32
            if mode == 2 {
                target = self[address: register]
            } else if mode == 5 || (mode == 7 && (register == 0 || register == 2)) {
                let extensionWord = try memory.readAlignedWord(at: base)
                let displacement = UInt32(bitPattern: Int32(Int16(bitPattern: extensionWord)))
                let origin: UInt32 = mode == 5 ? self[address: register] : register == 2 ? base : 0
                target = origin &+ displacement
                next.programCounter = base &+ 2
            } else if mode == 7 && register == 1 {
                let high = try memory.readAlignedWord(at: base)
                let low = try memory.readAlignedWord(at: base &+ 2)
                target = UInt32(high) << 16 | UInt32(low)
                next.programCounter = base &+ 4
            } else if mode == 6 || (mode == 7 && register == 3) {
                // (d8,An,Xn)/(d8,PC,Xn) brief and full 68020+ formats, including memory indirection.
                var cursor = base
                target = try indexedAddress(base: mode == 6 ? self[address: register] : base, cursor: &cursor,
                                            opcode: opcode, memory: &memory)
                next.programCounter = cursor
            } else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            if opcode & 0xF1C0 == 0x41C0 {
                next[address: Int((opcode >> 9) & 7)] = target
            } else {
                if opcode & 0xFFC0 == 0x4E80 {
                    let stack = self[address: 7] &- 4
                    try Self.writeOperandLong(next.programCounter, at: stack, memory: &memory)
                    next[address: 7] = stack
                }
                next.programCounter = target
            }
        case 27:
            // MOVE <ea>,SR: any data addressing mode (M68000PRM 6-19–6-20).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 1, mode != 7 || register <= 4 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            var cursor = base
            let ea = try next.operand(mode: mode, register: register, size: 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let value = UInt16(try next.read(ea, size: 2, memory: &memory))
            next.programCounter = cursor
            // Commit source A7 updates to its original bank before changing S/M.
            next.statusRegister = value
        case 28:
            try next.enterShortException(vector: 32 + (opcode & 15), savedPC: base, memory: &memory)
        case 29:
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
            } else if opcode == 0x4E70 {
                memory.resetDevices()
            } else if opcode == 0x4E73 {
                if model != .mc68040 {
                    try next.returnFromException(instructionAddress: programCounter, memory: &memory)
                    break
                }
                while true {
                    let stack = next[address: 7]
                    let restoredStatus = try Self.readOperandWord(at: stack, memory: &memory)
                    let restoredPC = try Self.readOperandLong(at: stack &+ 2, memory: &memory)
                    let format = try Self.readOperandWord(at: stack &+ 6, memory: &memory) >> 12
                    // Format 0 and 1 (four-word), 2 and 3 (six-word) frames (MC68040UM 8.4).
                    // Format $7 (access error) restarts the faulted instruction; write-backs are not replayed.
                    guard format <= 3 || format == 7 else {
                        // MC68040UM 8.2.7: preserve the invalid frame and save the RTE PC.
                        try next.enterShortException(vector: 14, savedPC: programCounter, memory: &memory)
                        break
                    }
                    next[address: 7] = stack &+ (format <= 1 ? 8 : format == 7 ? 60 : 12)
                    next.statusRegister = restoredStatus
                    // A throwaway frame gives only SR; the frame proper is on the stack it selects.
                    if format != 1 {
                        next.programCounter = restoredPC
                        break
                    }
                }
            } else {
                let register = Int(opcode & 7)
                if opcode & 8 == 0 { next.userStackPointer = self[address: register] }
                else { next[address: register] = userStackPointer }
            }
        case 30:
            // MOVEC subset: CACR, TC, TTRs and the existing stack/vector registers.
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                break
            }
            if model != .mc68040 {
                try next.moveControl(opcode, instructionAddress: programCounter, memory: &memory)
                break
            }
            let extensionWord = try memory.readAlignedWord(at: base)
            let control = extensionWord & 0x0FFF
            let register = Int((extensionWord >> 12) & 7)
            let addressRegister = extensionWord & 0x8000 != 0
            let value: UInt32
            switch control {
            case 0x002: value = cacheControlRegister
            case 0x003: value = translationControlRegister
            case 0x004: value = instructionTransparentTranslationRegister0
            case 0x005: value = instructionTransparentTranslationRegister1
            case 0x006: value = dataTransparentTranslationRegister0
            case 0x007: value = dataTransparentTranslationRegister1
            case 0x800: value = userStackPointer
            case 0x000: value = sourceFunctionCode
            case 0x001: value = destinationFunctionCode
            case 0x805: value = mmuStatusRegister
            case 0x806: value = userRootPointer
            case 0x807: value = supervisorRootPointer
            case 0x801: value = vectorBaseRegister
            case 0x803: value = masterStackPointer
            case 0x804: value = interruptStackPointer
            default:
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            if opcode == 0x4E7A {
                if addressRegister { next[address: register] = value }
                else { next[data: register] = value }
            } else {
                let source = addressRegister ? self[address: register] : self[data: register]
                switch control {
                case 0x002: next.cacheControlRegister = source
                case 0x003: next.translationControlRegister = source
                case 0x004: next.instructionTransparentTranslationRegister0 = source
                case 0x005: next.instructionTransparentTranslationRegister1 = source
                case 0x006: next.dataTransparentTranslationRegister0 = source
                case 0x007: next.dataTransparentTranslationRegister1 = source
                case 0x800: next.userStackPointer = source
                case 0x000: next.sourceFunctionCode = source
                case 0x001: next.destinationFunctionCode = source
                case 0x805: next.mmuStatusRegister = source
                case 0x806: next.userRootPointer = source
                case 0x807: next.supervisorRootPointer = source
                case 0x801: next.vectorBaseRegister = source
                case 0x803: next.masterStackPointer = source
                default: next.interruptStackPointer = source
                }
            }
            next.programCounter = base &+ 2
        case 31:
            // CINV/CPUSH, all cache selections and line/page/all scopes (M68000PRM 6-3–6-9).
            // This functional core has no cached lines or deferred writes: all accesses
            // go directly to the bus, so no data transfer or invalidation is needed.
            // Do not dereference An: it identifies a physical cache tag, not an operand.
            if status & 0x2000 == 0 {
                try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
            }
        case 32:
            // MULU/MULS.W, DIVU/DIVS.W and the 32-bit MULx.L/DIVx.L forms (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            guard mode != 1, mode != 7 || register <= 4 else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            var cursor = base
            let long = opcode & 0xF000 == 0x4000
            var word: UInt16 = 0
            if long {
                word = try memory.readAlignedWord(at: base)
                cursor = base &+ 2
                guard word & 0x83F8 == 0 else { throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter) }
            }
            let ea = try next.operand(mode: mode, register: register, size: long ? 4 : 2, cursor: &cursor, opcode: opcode, memory: &memory)
            let source = try next.read(ea, size: long ? 4 : 2, memory: &memory)
            let multiply = long ? opcode & 0x40 == 0 : opcode & 0xF000 == 0xC000
            let signed = long ? word & 0x0800 != 0 : opcode & 0x0100 != 0
            next.status &= 0xFFF0
            if multiply {
                if long {
                    let dl = Int((word >> 12) & 7), dh = Int(word & 7)
                    let product: UInt64 = signed
                        ? UInt64(bitPattern: Int64(Int32(bitPattern: next[data: dl])) * Int64(Int32(bitPattern: source)))
                        : UInt64(next[data: dl]) * UInt64(source)
                    let low = UInt32(truncatingIfNeeded: product)
                    if word & 0x0400 != 0 {
                        next[data: dh] = UInt32(truncatingIfNeeded: product >> 32)
                        next[data: dl] = low
                        if product == 0 { next.status |= 4 }
                        if product >> 63 != 0 { next.status |= 8 }
                    } else {
                        next[data: dl] = low
                        let overflow = signed ? Int64(bitPattern: product) != Int64(Int32(bitPattern: low)) : product >> 32 != 0
                        if overflow { next.status |= 2 }
                        if low == 0 { next.status |= 4 }
                        if low & 0x8000_0000 != 0 { next.status |= 8 }
                    }
                } else {
                    let dn = Int((opcode >> 9) & 7)
                    let product: UInt32 = signed
                        ? UInt32(bitPattern: Int32(Int16(bitPattern: UInt16(truncatingIfNeeded: next[data: dn]))) * Int32(Int16(bitPattern: UInt16(source))))
                        : (next[data: dn] & 0xFFFF) * source
                    next[data: dn] = product
                    if product == 0 { next.status |= 4 }
                    if product & 0x8000_0000 != 0 { next.status |= 8 }
                }
                next.programCounter = cursor
                break
            }
            if source == 0 {
                next.programCounter = cursor
                try next.enterFormat2Exception(vector: 5, savedPC: cursor, instructionAddress: programCounter, memory: &memory)
                break
            }
            if long {
                let dq = Int((word >> 12) & 7), dr = Int(word & 7)
                let wide = word & 0x0400 != 0
                if signed {
                    let dividend = wide ? Int64(bitPattern: UInt64(next[data: dr]) << 32 | UInt64(next[data: dq])) : Int64(Int32(bitPattern: next[data: dq]))
                    let divisor = Int64(Int32(bitPattern: source))
                    if dividend == Int64.min && divisor == -1 { next.status |= 2 } else {
                        let quotient = dividend / divisor, remainder = dividend % divisor
                        if quotient < Int64(Int32.min) || quotient > Int64(Int32.max) { next.status |= 2 } else {
                            if dr != dq { next[data: dr] = UInt32(truncatingIfNeeded: remainder) }
                            next[data: dq] = UInt32(truncatingIfNeeded: quotient)
                            if quotient == 0 { next.status |= 4 }
                            if quotient < 0 { next.status |= 8 }
                        }
                    }
                } else {
                    let dividend = wide ? UInt64(next[data: dr]) << 32 | UInt64(next[data: dq]) : UInt64(next[data: dq])
                    let quotient = dividend / UInt64(source), remainder = dividend % UInt64(source)
                    if quotient > UInt64(UInt32.max) { next.status |= 2 } else {
                        if dr != dq { next[data: dr] = UInt32(remainder) }
                        next[data: dq] = UInt32(quotient)
                        if quotient == 0 { next.status |= 4 }
                        if quotient & 0x8000_0000 != 0 { next.status |= 8 }
                    }
                }
            } else {
                let dn = Int((opcode >> 9) & 7)
                if signed {
                    let dividend = Int64(Int32(bitPattern: next[data: dn]))
                    let divisor = Int64(Int16(bitPattern: UInt16(source)))
                    let quotient = dividend / divisor, remainder = dividend % divisor
                    if quotient < -32768 || quotient > 32767 { next.status |= 2 } else {
                        next[data: dn] = UInt32(UInt16(truncatingIfNeeded: remainder)) << 16 | UInt32(UInt16(truncatingIfNeeded: quotient))
                        if quotient == 0 { next.status |= 4 }
                        if quotient < 0 { next.status |= 8 }
                    }
                } else {
                    let quotient = next[data: dn] / source, remainder = next[data: dn] % source
                    if quotient > 0xFFFF { next.status |= 2 } else {
                        next[data: dn] = remainder << 16 | quotient
                        if quotient == 0 { next.status |= 4 }
                        if quotient & 0x8000 != 0 { next.status |= 8 }
                    }
                }
            }
            next.programCounter = cursor
        case 33:
            // OR/SUB/CMP/EOR/AND/ADD and SUBA/CMPA/ADDA, all addressing modes (M68000PRM).
            // DIV/MUL, ADDX/SUBX, CMPM, ABCD/SBCD, EXG and PACK/UNPK are other groups.
            let group = opcode & 0xF000
            let opmode = Int((opcode >> 6) & 7)
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let dn = Int((opcode >> 9) & 7)
            let addressForm = opmode & 3 == 3
            let toEA = opmode >= 4 && !addressForm
            let compare = group == 0xB000 && !toEA
            let logical = group == 0x8000 || group == 0xC000 || (group == 0xB000 && toEA)
            let size = addressForm ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3)
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            if addressForm && (group == 0x8000 || group == 0xC000) { throw unsupported }
            if mode == 7 && register > (toEA ? 1 : 4) { throw unsupported }
            if toEA && mode == 1 { throw unsupported }
            if toEA && mode == 0 && group != 0xB000 { throw unsupported }
            if mode == 1 && (size == 1 || logical) { throw unsupported }
            var cursor = base
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let eaValue = try next.read(ea, size: size, memory: &memory)
            let width: UInt32 = addressForm ? .max : mask
            let sign: UInt32 = width == 0xFF ? 0x80 : width == 0xFFFF ? 0x8000 : 0x8000_0000
            let source: UInt32, operand: UInt32
            if toEA {
                source = next[data: dn] & mask
                operand = eaValue
            } else if addressForm {
                source = size == 2 ? Self.signExtend(UInt16(eaValue)) : eaValue
                operand = next[address: dn]
            } else {
                source = eaValue
                operand = next[data: dn] & mask
            }
            let result: UInt32
            if logical {
                result = group == 0x8000 ? operand | source : group == 0xC000 ? operand & source : operand ^ source
                next.status &= 0xFFF0
                if result == 0 { next.status |= 4 }
                if result & sign != 0 { next.status |= 8 }
            } else {
                let add = group == 0xD000
                result = (add ? operand &+ source : operand &- source) & width
                if compare || !addressForm {
                    let carry = add ? UInt64(operand) + UInt64(source) > UInt64(width) : source > operand
                    let overflow = (add ? ~(operand ^ source) : operand ^ source) & (operand ^ result) & sign != 0
                    next.status &= compare ? 0xFFF0 : 0xFFE0
                    if result == 0 { next.status |= 4 }
                    if result & sign != 0 { next.status |= 8 }
                    if overflow { next.status |= 2 }
                    if carry { next.status |= compare ? 1 : 0x11 }
                }
            }
            if compare {
            } else if addressForm {
                next[address: dn] = result
            } else if toEA {
                try next.write(result, to: ea, size: size, memory: &memory)
            } else {
                next[data: dn] = (next[data: dn] & ~mask) | result
            }
            next.programCounter = cursor
        case 34:
            // BTST/BCHG/BCLR/BSET on Dn (bit mod 32) or memory bytes (bit mod 8) (M68000PRM).
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let dynamic = opcode & 0x0100 != 0
            let operation = (opcode >> 6) & 3
            let highestSpecial = operation == 0 ? (dynamic ? 4 : 3) : 1
            guard mode != 7 || register <= highestSpecial else {
                throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            }
            var cursor = base
            let bitNumber: UInt32
            if dynamic {
                bitNumber = self[data: Int((opcode >> 9) & 7)]
            } else {
                bitNumber = UInt32(try memory.readAlignedWord(at: base))
                cursor = base &+ 2
            }
            let size = mode == 0 ? 4 : 1
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let mask = UInt32(1) << (bitNumber & (mode == 0 ? 31 : 7))
            let original = try next.read(ea, size: size, memory: &memory)
            next.status = (next.status & ~4) | (original & mask == 0 ? 4 : 0)
            switch operation {
            case 1: try next.write(original ^ mask, to: ea, size: size, memory: &memory)
            case 2: try next.write(original & ~mask, to: ea, size: size, memory: &memory)
            case 3: try next.write(original | mask, to: ea, size: size, memory: &memory)
            default: break
            }
            next.programCounter = cursor
        case 35:
            // ORI/ANDI/SUBI/ADDI/EORI/CMPI, including ORI/ANDI/EORI to CCR/SR (M68000PRM).
            let kind = opcode & 0xFF00
            let s = Int((opcode >> 6) & 3), size = 1 << s
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            if mode == 7 && register == 4 {
                guard kind == 0x0000 || kind == 0x0200 || kind == 0x0A00, s < 2 else { throw unsupported }
                if s == 1 && status & 0x2000 == 0 {
                    try next.enterShortException(vector: 8, savedPC: programCounter, memory: &memory)
                    break
                }
                let immediate = try memory.readAlignedWord(at: base)
                let value = s == 0 ? immediate & 0xFF : immediate
                let current = s == 0 ? status & 0xFF : status
                let result = kind == 0 ? current | value : kind == 0x0200 ? current & value : current ^ value
                if s == 0 { next.status = (status & 0xFF00) | (result & 0x1F) } else { next.statusRegister = result }
                next.programCounter = base &+ 2
                break
            }
            let compare = kind == 0x0C00
            guard mode != 1, mode != 7 || register <= (compare ? 3 : 1) else { throw unsupported }
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            var cursor = base
            let source: UInt32
            if size == 4 {
                source = try Self.fetchLong(at: cursor, memory: &memory)
                cursor &+= 4
            } else {
                source = UInt32(try memory.readAlignedWord(at: cursor)) & mask
                cursor &+= 2
            }
            let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
            let operand = try next.read(ea, size: size, memory: &memory)
            let result: UInt32
            switch kind {
            case 0x0000, 0x0200, 0x0A00:
                result = kind == 0 ? operand | source : kind == 0x0200 ? operand & source : operand ^ source
                next.setLogicFlags(result, mask: mask)
            case 0x0600:
                result = (operand &+ source) & mask
                next.setArithmeticFlags(operand, source, result, mask: mask, subtract: false)
            default:
                result = (operand &- source) & mask
                next.setArithmeticFlags(operand, source, result, mask: mask, subtract: true, compare: compare)
            }
            if !compare { try next.write(result, to: ea, size: size, memory: &memory) }
            next.programCounter = cursor
        case 36:
            // Miscellaneous subset (M68000PRM): NEGX/CLR/NEG/NOT/TST, SWAP, PEA, EXT/EXTB, MOVEM,
            // LINK and UNLK. CHK, MOVE CCR, TAS, NBCD, MULL/DIVL and BKPT are other groups.
            let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
            let s = Int((opcode >> 6) & 3)
            let group = opcode & 0xFF00
            let unsupported = CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
            var cursor = base
            if s != 3 && (group == 0x4000 || group == 0x4200 || group == 0x4400 || group == 0x4600 || group == 0x4A00) {
                let size = 1 << s
                let test = group == 0x4A00
                guard mode != 7 || register <= (test ? 4 : 1), mode != 1 || (test && size != 1) else { throw unsupported }
                let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
                let ea = try next.operand(mode: mode, register: register, size: size, cursor: &cursor, opcode: opcode, memory: &memory)
                let operand = try group == 0x4200 ? 0 : next.read(ea, size: size, memory: &memory)
                var result = operand
                switch group {
                case 0x4000:
                    let extend: UInt32 = status & 0x10 != 0 ? 1 : 0
                    result = (0 &- operand &- extend) & mask
                    let wasZero = status & 4
                    let sign = (mask >> 1) &+ 1
                    next.status &= 0xFFE0
                    if result == 0 { next.status |= wasZero }
                    if result & sign != 0 { next.status |= 8 }
                    if operand & result & sign != 0 { next.status |= 2 }
                    if operand != 0 || extend != 0 { next.status |= 0x11 }
                case 0x4400:
                    result = (0 &- operand) & mask
                    next.setArithmeticFlags(0, operand, result, mask: mask, subtract: true)
                case 0x4600:
                    result = ~operand & mask
                    next.setLogicFlags(result, mask: mask)
                default: // CLR (no read on the 68040) and TST
                    next.setLogicFlags(result, mask: mask)
                }
                if !test { try next.write(result, to: ea, size: size, memory: &memory) }
            } else if opcode & 0xFFF8 == 0x4840 { // SWAP
                let value = self[data: register]
                let result = value << 16 | value >> 16
                next[data: register] = result
                next.setLogicFlags(result, mask: .max)
            } else if opcode & 0xFFC0 == 0x4840 { // PEA
                guard mode == 2 || mode == 5 || mode == 6 || (mode == 7 && register <= 3) else { throw unsupported }
                guard case .memory(let address) = try next.operand(mode: mode, register: register, size: 4, cursor: &cursor,
                                                                  opcode: opcode, memory: &memory) else { throw unsupported }
                let stack = next[address: 7] &- 4
                try Self.writeOperandLong(address, at: stack, memory: &memory)
                next[address: 7] = stack
            } else if opcode & 0xFFF8 == 0x4880 || opcode & 0xFFF8 == 0x48C0 || opcode & 0xFFF8 == 0x49C0 { // EXT.W/EXT.L/EXTB.L
                let value = self[data: register]
                let byte = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: value))))
                switch opcode & 0xFFF8 {
                case 0x4880:
                    next[data: register] = (value & 0xFFFF_0000) | (byte & 0xFFFF)
                    next.setLogicFlags(byte, mask: 0xFFFF)
                case 0x48C0:
                    let word = Self.signExtend(UInt16(truncatingIfNeeded: value))
                    next[data: register] = word
                    next.setLogicFlags(word, mask: .max)
                default:
                    next[data: register] = byte
                    next.setLogicFlags(byte, mask: .max)
                }
            } else if opcode & 0xFB80 == 0x4880 { // MOVEM
                let toRegisters = opcode & 0x0400 != 0
                let size = opcode & 0x40 != 0 ? 4 : 2
                let valid = toRegisters ? mode == 2 || mode == 3 || mode == 5 || mode == 6 || (mode == 7 && register <= 3)
                    : mode == 2 || mode == 4 || mode == 5 || mode == 6 || (mode == 7 && register <= 1)
                guard valid else { throw unsupported }
                let list = try memory.readAlignedWord(at: base)
                cursor = base &+ 2
                let step = UInt32(size)
                if mode == 4 {
                    // Mask bit 0 = A7 … bit 15 = D0, stored downwards. The 68020+ stores the
                    // initial register value decremented by the operand size (M68000PRM MOVEM).
                    let initial = self[address: register]
                    var address = initial
                    for bit in 0..<16 where list & (UInt16(1) << bit) != 0 {
                        let index = 15 - bit
                        address &-= step
                        let value = index == register + 8 ? initial &- step
                            : index < 8 ? self[data: index] : self[address: index - 8]
                        try next.write(value, to: .memory(address), size: size, memory: &memory)
                    }
                    next[address: register] = address
                } else {
                    var address: UInt32
                    if mode == 3 {
                        address = self[address: register]
                    } else {
                        guard case .memory(let resolved) = try next.operand(mode: mode, register: register, size: size, cursor: &cursor,
                                                                           opcode: opcode, memory: &memory) else { throw unsupported }
                        address = resolved
                    }
                    for index in 0..<16 where list & (UInt16(1) << index) != 0 {
                        if toRegisters {
                            let raw = try next.read(.memory(address), size: size, memory: &memory)
                            let value = size == 2 ? Self.signExtend(UInt16(raw)) : raw
                            if index < 8 { next[data: index] = value } else { next[address: index - 8] = value }
                        } else {
                            let value = index < 8 ? self[data: index] : self[address: index - 8]
                            try next.write(value, to: .memory(address), size: size, memory: &memory)
                        }
                        address &+= step
                    }
                    if mode == 3 { next[address: register] = address }
                }
            } else if opcode & 0xFFF8 == 0x4E50 || opcode & 0xFFF8 == 0x4808 { // LINK.W / LINK.L
                let displacement: UInt32
                if opcode & 0xFFF8 == 0x4E50 {
                    displacement = Self.signExtend(try memory.readAlignedWord(at: base))
                    cursor = base &+ 2
                } else {
                    displacement = try Self.fetchLong(at: base, memory: &memory)
                    cursor = base &+ 4
                }
                let stack = self[address: 7] &- 4
                try Self.writeOperandLong(register == 7 ? stack : self[address: register], at: stack, memory: &memory)
                next[address: 7] = stack
                next[address: register] = stack
                next[address: 7] = stack &+ displacement
            } else if opcode & 0xFFF8 == 0x4E58 { // UNLK
                let stack = self[address: register]
                let value = try Self.readOperandLong(at: stack, memory: &memory)
                next[address: 7] = stack &+ 4
                next[address: register] = value
            } else {
                throw unsupported
            }
            next.programCounter = cursor
        case 37:
            try next.bitField(opcode, base: base, memory: &memory)
        case 38:
            // ASd/LSd/ROXd/ROd on Dn (byte/word/long) and on memory words (M68000PRM 4-22 etc.).
            let left = opcode & 0x0100 != 0
            var size: Int, kind: Int, count: Int
            var cursor = base
            var target: Operand
            if opcode & 0x00C0 == 0x00C0 {
                let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
                guard (2...6).contains(mode) || (mode == 7 && register <= 1) else {
                    throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
                }
                size = 2
                kind = Int((opcode >> 9) & 3)
                count = 1
                target = try next.operand(mode: mode, register: register, size: 2, cursor: &cursor, opcode: opcode, memory: &memory)
            } else {
                size = 1 << Int((opcode >> 6) & 3)
                kind = Int((opcode >> 3) & 3)
                let field = Int((opcode >> 9) & 7)
                count = opcode & 0x20 != 0 ? Int(self[data: field] & 63) : (field == 0 ? 8 : field)
                target = .data(Int(opcode & 7))
            }
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let sign = (mask >> 1) &+ 1
            var value = try next.read(target, size: size, memory: &memory)
            var extend = status & 0x10 != 0
            var carry = false, overflow = false
            for _ in 0..<count {
                let outBit = left ? value & sign != 0 : value & 1 != 0
                let original = value
                switch kind {
                case 0: // AS
                    value = left ? (value << 1) & mask : (value >> 1) | (value & sign)
                    if left && (original ^ value) & sign != 0 { overflow = true }
                case 1: // LS
                    value = left ? (value << 1) & mask : value >> 1
                case 2: // ROX
                    let inBit: UInt32 = extend ? 1 : 0
                    value = left ? ((value << 1) & mask) | inBit : (value >> 1) | (inBit != 0 ? sign : 0)
                default: // RO
                    value = left ? ((value << 1) & mask) | (outBit ? 1 : 0) : (value >> 1) | (outBit ? sign : 0)
                }
                carry = outBit
                if kind != 3 { extend = outBit }
            }
            if count == 0 && kind == 2 { carry = extend }
            next.status &= kind == 3 || count == 0 ? 0xFFF0 : 0xFFE0
            if count != 0 && kind != 3 && extend { next.status |= 0x10 }
            if value == 0 { next.status |= 4 }
            if value & sign != 0 { next.status |= 8 }
            if overflow { next.status |= 2 }
            if carry { next.status |= 1 }
            try next.write(value, to: target, size: size, memory: &memory)
            next.programCounter = cursor
        case 40: // Line 1111 emulator: no coprocessor answers (vector 11). MC68020/MC68030 only.
            try next.enterShortException(vector: 11, savedPC: programCounter, memory: &memory)
        case 41:
            try next.coprocessorSaveRestore(opcode, instructionAddress: programCounter, memory: &memory)
        case 42:
            try next.memoryManagementInstruction(opcode, instructionAddress: programCounter, memory: &memory)
        case 43:
            // TRAPcc with no operand, a word or a long (M68000PRM): vector 7, format $2 frame.
            var cursor = base
            for _ in 0..<(opcode & 7 == 2 ? 1 : opcode & 7 == 3 ? 2 : 0) {
                _ = try memory.readAlignedWord(at: cursor)
                cursor &+= 2
            }
            next.programCounter = cursor
            if conditionHolds(Int((opcode >> 8) & 15)) {
                try next.enterFormat2Exception(vector: 7, savedPC: cursor, instructionAddress: programCounter, memory: &memory)
            }
        case 44:
            try next.packUnpack(opcode, memory: &memory)
        case 45:
            try next.compareBounds(opcode, instructionAddress: programCounter, memory: &memory)
        case 46:
            try next.compareAndSwap(opcode, instructionAddress: programCounter, memory: &memory)
        case 47:
            try next.moveSpace(opcode, instructionAddress: programCounter, memory: &memory)
        case 48:
            try next.moduleCallReturn(opcode, instructionAddress: programCounter, memory: &memory)
        default:
            throw CPUError.unsupportedInstruction(opcode: opcode, address: programCounter)
        }
        next.tracePending = traces(opcode, base: base, after: next, floatingBranchTaken: floatingBranchTaken)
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
        if model == .mc68040 {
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
            let shift = UInt32(offset) & 31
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
            var index = 0
            while index < width && field & (msb >> UInt64(index)) == 0 { index += 1 }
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
            let low = (d & 0x0F) - (s & 0x0F) - x
            binary = (d & 0xF0) - (s & 0xF0) + low
            result = binary
            var correction = 0
            if low & 0xF0 != 0 { result -= 6; correction = 6 }
            if (d - s - x) & 0x100 != 0 { result -= 0x60 }
            carry = (d - s - correction - x) & 0x300 != 0
            overflow = binary & 0x80 != 0 && result & 0x80 == 0
        } else {
            let low = (d & 0x0F) + (s & 0x0F) + x
            binary = (d & 0xF0) + (s & 0xF0) + low
            result = binary
            if low > 9 { result += 6 }
            carry = result & 0x3F0 > 0x90
            if carry { result += 0x60 }
            overflow = binary & 0x80 == 0 && result & 0x80 != 0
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
        if address & 3 == 0 { return try memory.readLong(at: address) }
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
        let stackPointer = try memory.readLong(at: 0)
        let entry = try memory.readLong(at: 4)
        status = (status & 0x001F) | 0x2700
        vectorBaseRegister = 0
        cacheControl = 0
        if model == .mc68030 { translationControl &= 0x7FFF_FFFF } // The MC68030's E is bit 31.
        else { translationControl &= 0x4000 } // Reset clears E but preserves P (MC68040UM 3.1.2).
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
