import Testing
@testable import M68K

// Without tracing, `run` reads the instruction word itself and has `executeFast` run the
// common simple instructions on the processor in place, where `execute` copies the whole
// processor first. These tests hold `executeFast` to `execute` for every instruction word
// it claims (`fastClass`), and `run` to `step` on programs made of them.

/// The instruction words `executeFast` claims.
private let claimed: [UInt16] = (0...UInt16.max).filter { MC68040.fastClass($0) != 0 }

/// Where the address registers point: into data, onto the program, to odd addresses, and
/// up to the places that fault, ask for attention or do not exist.
private let places: [UInt32] = [0xA000, 0xA000, 0xA000, 0xB001, 0xC000, 0xC003, 0x1000, 0x1004, 0x0FFC, 0x7FF0,
                                0x1_7FF8, 0x1_7FFE, 0x1_8040, 0x1_BFFC, 0x1_C040, 0x1_FFF8, 0x1_FFFE, 0xFFFF_FFFC, 0]

private func registers(_ random: inout Generator) -> (data: [UInt32], address: [UInt32]) {
    var data: [UInt32] = [], address: [UInt32] = []
    for _ in 0..<8 {
        switch random.below(6) {
        case 0: data.append(random.next())
        case 1: data.append(UInt32(random.below(70)))
        case 2: data.append(0xFFFF_0000 | UInt32(random.below(4)))
        case 3: data.append(random.pick([0, 0x8000_0000, 0x7FFF_FFFF, 0xFFFF_FFFF, 0x8000, 0x80, 0xFFFF, 0xFF] as [UInt32]))
        default: data.append(UInt32(random.below(0x40)) * 4)
        }
        address.append(random.pick(places) &+ UInt32(random.below(6)) * 4 &- UInt32(random.below(3)) * 4)
    }
    return (data, address)
}

/// A word that follows an instruction word: a small displacement, an index word in the
/// brief or the full format, or anything.
private func extensionWord(_ random: inout Generator) -> UInt16 {
    switch random.below(8) {
    case 0, 1: return UInt16(random.below(16)) * 4
    case 2: return UInt16(truncatingIfNeeded: -Int(random.below(16)) * 2)
    case 3: return UInt16(random.next() & 0xFEFF) & 0xF8FF | UInt16(random.below(0x20)) // brief, small displacement
    case 4: return UInt16(random.next() & 0xF600) | 0x0110 | UInt16(random.below(8)) & 0x47 // full, no displacement
    case 5: return UInt16(random.next() & 0xFE00) | 0x0100 | UInt16(random.below(0x100))    // full, anything
    case 6: return UInt16(random.pick([0x0000, 0x0001, 0xA000, 0x0001_8000 >> 4, 0xFFFF, 0x7FFF, 0x8000] as [UInt32]))
    default: return UInt16(truncatingIfNeeded: random.next())
    }
}

@Test func fastPathClaimsTheInstructionsOfTheLoopsItIsFor() {
    // MOVE.W D0,(A3)+; SUBQ #1,A1; TST.L A1; BNE; CLR.W D2; MOVE.B (A2),D2; MOVE.W D2,D0; ASL.W #8,D0;
    // MOVE.B 1(A2),D1; OR.W D1,D0; ADDQ #2,A2; MOVE.L (A0)+,(A1)+; DBF; MOVEQ; CMP.L; ADDA.L.
    for opcode in [0x36C0, 0x5349, 0x4A89, 0x66F8, 0x4242, 0x1412, 0x3002, 0xE140, 0x122A, 0x8041, 0x544A,
                   0x22D8, 0x51C9, 0x7001, 0xB081, 0xD3C1] as [UInt16] {
        #expect(MC68040.fastClass(opcode) != 0, "\(String(opcode, radix: 16))")
    }
    // And none of these: BSR, Bcc with a long displacement, Scc, JSR, RTS, TRAP, MOVE to SR, STOP, RTE,
    // line A and line F, shifts of memory, MOVE.B to an address register, CMPM, MULU, EXG.
    for opcode in [0x6100, 0x61FF, 0x66FF, 0x57C0, 0x4E90, 0x4E75, 0x4E40, 0x46C0, 0x4E72, 0x4E73,
                   0xA000, 0xF200, 0xE1D0, 0x1248, 0xB308, 0xC0C0, 0xC140] as [UInt16] {
        #expect(MC68040.fastClass(opcode) == 0, "\(String(opcode, radix: 16))")
    }
    #expect(claimed.count > 20_000)
}

@Test func fastPathExecutesEveryInstructionItClaimsAsExecuteDoes() {
    // Both memories begin alike and receive the same writes for as long as the two agree.
    var slowBus = RecordingBus()
    var random = Generator(state: 0x5EED)
    for index in slowBus.ram.indices { slowBus.ram[index] = UInt8(truncatingIfNeeded: random.next()) }
    vectors(&slowBus)
    var fastBus = slowBus
    var completed = 0, trials = 0
    for opcode in claimed {
        let kind = MC68040.fastClass(opcode)
        for trial in 0..<12 {
            trials += 1
            let program = [opcode] + (0..<6).map { _ in extensionWord(&random) }
            let start: UInt32 = trial == 11 ? 0x1_7FFC : 0x1000 // the last one runs into the place that faults
            slowBus.put(program, at: start)
            fastBus.put(program, at: start)
            let (data, address) = registers(&random)
            var slow = MC68040()
            slow.stopsOnAddressError = random.below(2) == 0
            slow.stopsOnIllegalInstruction = random.below(2) == 0
            slow.interruptStackPointer = 0x8000
            slow.masterStackPointer = 0x7800
            slow.userStackPointer = random.below(4) == 0 ? 0x7001 : 0x7000
            slow.statusRegister = random.pick([0x2700, 0x2000, 0x0000, 0x3000] as [UInt16]) | UInt16(random.below(32))
            slow.programCounter = start
            for register in 0..<8 {
                slow[data: register] = data[register]
                if register < 7 || random.below(3) == 0 { slow[address: register] = address[register] }
            }
            var fast = slow
            var slowError: (any Error)?, fastError: (any Error)?
            do { try slow.execute(memory: &slowBus) } catch { slowError = error }
            // `run` reads the instruction word before it calls `executeFast`.
            do { try fast.executeFast(try fastBus.readAlignedWord(at: start), kind: kind, memory: &fastBus) } catch { fastError = error }
            if slowError == nil { completed += 1 }
            guard slow == fast, slowBus.log == fastBus.log, slowBus.needsAttention == fastBus.needsAttention,
                  slowError.map({ "\($0)" }) == fastError.map({ "\($0)" }) else {
                Issue.record("""
                    \(program.map { String($0, radix: 16) }) differs: errors \(String(describing: slowError)) and \(String(describing: fastError)), \
                    processors alike \(slow == fast), accesses \(slowBus.log) and \(fastBus.log), \
                    D \(data.map { String($0, radix: 16) }) A \(address.map { String($0, radix: 16) }) SR \(String(slow.statusRegister, radix: 16))
                    """)
                return
            }
            slowBus.log.removeAll(keepingCapacity: true)
            fastBus.log.removeAll(keepingCapacity: true)
            slowBus.needsAttention = false
            fastBus.needsAttention = false
        }
    }
    #expect(slowBus.ram == fastBus.ram)
    // Enough of the trials ran through: the rest threw, which is compared as well.
    #expect(completed * 2 > trials, "\(completed) of \(trials)")
}

/// How many words follow the instruction word, taking index words to be brief ones.
private func extensionWords(_ opcode: UInt16) -> Int {
    func operand(_ mode: Int, _ register: Int, _ size: Int) -> Int {
        switch mode {
        case 5, 6: return 1
        case 7: return register == 1 ? 2 : register == 4 ? (size == 4 ? 2 : 1) : 1
        default: return 0
        }
    }
    let mode = Int((opcode >> 3) & 7), register = Int(opcode & 7)
    switch MC68040.decodeClass(opcode) {
    case 0:
        let size = opcode >> 12 == 1 ? 1 : opcode >> 12 == 3 ? 2 : 4
        return operand(mode, register, size) + operand(Int((opcode >> 6) & 7), Int((opcode >> 9) & 7), size)
    case 1: return 1
    case 4: return opcode & 0xFF == 0 ? 1 : 0
    case 2, 36: return operand(mode, register, 1 << Int((opcode >> 6) & 3))
    case 33:
        let opmode = Int((opcode >> 6) & 7)
        return operand(mode, register, opmode & 3 == 3 ? (opmode == 3 ? 2 : 4) : 1 << (opmode & 3))
    default: return 0
    }
}

@Test func fastPathMatchesSteppingOnRandomPrograms() {
    for seed in 1...4000 as ClosedRange<UInt64> {
        var random = Generator(state: seed &* 0xD1B5_4A32_D192_ED03)
        var bus = RecordingBus()
        for index in bus.ram.indices { bus.ram[index] = UInt8(truncatingIfNeeded: random.next()) }
        vectors(&bus)
        let translated = seed % 3 == 0
        if translated { tables(&bus) }
        // A body of claimed instructions, a few others between them, closed by a branch back.
        var words: [UInt16] = []
        var starts: [Int] = []
        for _ in 0..<(6 + random.below(40)) {
            starts.append(words.count)
            if random.below(12) == 0 {
                // NOP, LEA 4(A0),A1, EXT.L D0, SWAP D1, PEA (A2), BSR to the next instruction, Scc D3.
                words += random.pick([[0x4E71], [0x43E8, 0x0004], [0x48C0], [0x4841], [0x4852], [0x6100, 0x0002], [0x56C3]] as [[UInt16]])
                continue
            }
            var opcode = random.pick(claimed)
            // Half of them from the loops the fast path is for.
            if random.below(2) == 0 {
                opcode = random.pick([0x36C0, 0x5349, 0x4A89, 0x4242, 0x1412, 0x3002, 0xE140, 0x122A, 0x8041, 0x544A,
                                      0x22D8, 0x20C0, 0x7003, 0xB081, 0xD3C1, 0x5280, 0x4A40, 0x3018, 0x2100] as [UInt16])
            }
            let kind = MC68040.decodeClass(opcode)
            if kind == 1 || kind == 4 {
                // Branches go to an instruction of the body, now and then to an odd address.
                let target = random.pick(starts) * 2 + (random.below(40) == 0 ? 1 : 0)
                let displacement = target - (words.count * 2 + 2)
                if kind == 4, displacement != 0, displacement != -1, (-128...127).contains(displacement), random.below(2) == 0 {
                    words.append(opcode & 0xFF00 | UInt16(UInt8(truncatingIfNeeded: displacement)))
                } else {
                    words += [kind == 4 ? opcode & 0xFF00 : opcode, UInt16(truncatingIfNeeded: displacement)]
                }
                continue
            }
            words.append(opcode)
            for _ in 0..<extensionWords(opcode) {
                var word = extensionWord(&random)
                if random.below(8) != 0 { word &= 0xFEFF } // mostly not the full index format, which is longer
                words.append(word)
            }
        }
        words += [0x6000, UInt16(truncatingIfNeeded: -(words.count * 2 + 2))]
        bus.put(words, at: 0x1000)
        let (data, address) = registers(&random)
        let status = random.pick([0x2700, 0x2700, 0x2700, 0x2000, 0x0000, 0x0000, 0xA700, 0x6700, 0x8000] as [UInt16]) | UInt16(random.below(32))
        let stops = (random.below(2) == 0, random.below(2) == 0)
        let start = 0x1000 + UInt32(random.pick(starts)) * 2
        let sizes = [1, 2, 3, 5, 8, 13, 40, 200]
        let fixed = random.below(3) == 0 ? random.pick(sizes) : 0
        compareRunWithStep({
            var cpu = MC68040()
            cpu.stopsOnAddressError = stops.0
            cpu.stopsOnIllegalInstruction = stops.1
            cpu.interruptStackPointer = 0x8000
            cpu.masterStackPointer = 0x7800
            cpu.userStackPointer = 0x7000
            if translated {
                cpu.supervisorRootPointer = 0x1E000
                cpu.userRootPointer = 0x1E000
                cpu.translationControlRegister = 0x8000
            }
            cpu.statusRegister = status
            cpu.programCounter = start
            for register in 0..<8 {
                if register < 7 { cpu[address: register] = address[register] }
                cpu[data: register] = data[register]
            }
            return cpu
        }, bus, counts: { fixed != 0 ? fixed : random.pick(sizes) }, instructions: 400,
           "seed \(seed), status \(String(status, radix: 16)), translated \(translated)")
    }
}

@Test func fastPathServesTheMC68020AndTheMC68030() throws {
    // The table is the MC68040's: the instructions it claims are the same on the others.
    for opcode in claimed {
        #expect(MC68040.Decoder.mc68020.table[Int(opcode)] == MC68040.decodeClass(opcode))
        #expect(MC68040.Decoder.mc68030FloatingPoint.table[Int(opcode)] == MC68040.decodeClass(opcode))
    }
    // The pixel loop on an MC68030: run and step agree.
    var bus = RecordingBus()
    vectors(&bus)
    bus.put([0x36C0, 0x5349, 0x4A89, 0x66F8, 0x60FE], at: 0x1000)
    func cpu() -> MC68030 {
        var cpu = MC68030()
        cpu.programCounter = 0x1000
        cpu.statusRegister = 0x2700
        cpu.interruptStackPointer = 0x8000
        cpu[address: 3] = 0xA000
        cpu[address: 1] = 50
        cpu[data: 0] = 0x1234
        return cpu
    }
    var batched = cpu(), stepped = cpu()
    var batchedBus = bus, steppedBus = bus
    var executed = 0
    try batched.run(memory: &batchedBus, instructions: 150, executed: &executed)
    for _ in 0..<executed { try stepped.step(memory: &steppedBus) }
    #expect(executed == 150 && batched == stepped && batchedBus.log == steppedBus.log)
}
