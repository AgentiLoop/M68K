import Testing
@testable import M68K

// `run(memory:instructions:executed:routines:)` hands an instruction to a host routine
// that claims it. These tests hold a routine for a window server's pixel loop to what
// `step` does: the same processor, the same memory, the same writes in the same order.

/// MOVE.W D0,(A3)+ / SUBQ.W #1,A1 / TST.L A1 / BNE.B back: one pixel each time round.
let pixelLoop: [UInt16] = [0x36C0, 0x5349, 0x4A89, 0x66F8]

/// The loop run on the host, as a machine would: words checked, whole passes only, the
/// processor committed before every write that may throw.
final class PixelLoopRoutine: M68KHostRoutines, @unchecked Sendable {
    var passes = 0

    func claims(_ opcode: UInt16) -> Bool { opcode == 0x36C0 }

    func run<Memory: M68KBus>(_ cpu: inout MC68040, opcode: UInt16, memory: inout Memory,
                              limit: Int, executed: inout Int) throws -> Bool {
        let head = cpu.programCounter
        guard limit >= 4, head & 0xFFF <= 0xFF8, cpu[address: 3] & 1 == 0,
              (try? memory.readWord(at: head &+ 2)) == 0x5349,
              (try? memory.readWord(at: head &+ 4)) == 0x4A89,
              (try? memory.readWord(at: head &+ 6)) == 0x66F8 else { return false }
        let value = UInt16(truncatingIfNeeded: cpu[data: 0])
        let kept = cpu.statusRegister & 0xFFF0
        var target = cpu[address: 3], count = cpu[address: 1], done = 0
        defer {
            cpu[address: 3] = target
            cpu[address: 1] = count
            executed += done
        }
        while limit - done >= 4, target &- head >= 8 {
            try memory.writeWord(value, at: target)
            target &+= 2
            if memory.needsAttention {
                // `run` stops after the move: the flags are the move's.
                cpu.programCounter = head &+ 2
                cpu.statusRegister = kept | (value & 0x8000 != 0 ? 8 : 0) | (value == 0 ? 4 : 0)
                done += 1
                passes += 1
                return true
            }
            count &-= 1
            done += 4
            cpu.statusRegister = kept | (count & 0x8000_0000 != 0 ? 8 : 0) | (count == 0 ? 4 : 0)
            if count == 0 {
                cpu.programCounter = head &+ 8
                break
            }
        }
        passes += done / 4
        return done > 0
    }
}

@Test func pixelLoopRoutineRunsAsSteppingDoes() {
    var bus = RecordingBus()
    vectors(&bus)
    bus.put(pixelLoop + [0x60FE], at: 0x1000)
    for count in [1, 3, 4, 5, 7, 8, 9, 64, 401, 1000] {
        let routine = PixelLoopRoutine()
        let done = compareRunWithStep({
            var cpu = MC68040()
            cpu.statusRegister = 0x2710
            cpu.interruptStackPointer = 0x8000
            cpu.programCounter = 0x1000
            cpu[data: 0] = 0x1234_8001
            cpu[address: 1] = 300
            cpu[address: 3] = 0xA000
            return cpu
        }, bus, counts: { count }, instructions: 1300, "batches of \(count)", routines: routine, writesOnly: true)
        #expect(done >= 1300)
        if count >= 4 { #expect(routine.passes > 0, "batches of \(count): the routine never ran") }
    }
}

@Test func pixelLoopRoutineStopsAtFaultsAttentionAndItsOwnCode() {
    // Into a bus error, a device that asks for attention, a page that is not resident, a
    // protected page, and over the loop itself.
    let cases: [(target: UInt32, translated: Bool)] = [(0x1_7FF0, false), (0x1_BFF8, false), (0xFFF0, true),
                                                       (0x1_1FF0, true), (0x0FF0, false), (0x0FF0, true)]
    for (target, translated) in cases {
        var bus = RecordingBus()
        vectors(&bus)
        if translated { tables(&bus) }
        bus.put(pixelLoop + [0x60FE], at: 0x1000)
        let routine = PixelLoopRoutine()
        compareRunWithStep({
            var cpu = MC68040()
            if translated {
                cpu.supervisorRootPointer = 0x1E000
                cpu.translationControlRegister = 0x8000
            }
            cpu.statusRegister = 0x2700
            cpu.interruptStackPointer = 0x8000
            cpu.programCounter = 0x1000
            cpu[data: 0] = 0xFFFF_0000
            cpu[address: 1] = 40
            cpu[address: 3] = target
            return cpu
        }, bus, counts: { 97 }, instructions: 400,
           "target \(String(target, radix: 16)), translated \(translated)", routines: routine, writesOnly: true)
    }
}

@Test func pixelLoopRoutineMatchesSteppingOnRandomMachines() {
    for seed in 1...1500 as ClosedRange<UInt64> {
        var random = Generator(state: seed &* 0x9E37_79B9_7F4A_7C15)
        var bus = RecordingBus()
        for index in bus.ram.indices { bus.ram[index] = UInt8(truncatingIfNeeded: random.next()) }
        vectors(&bus)
        let translated = seed % 3 == 0
        if translated { tables(&bus) }
        // The loop, now and then with a word changed, at the end of a page, or after other code.
        var words = pixelLoop
        if random.below(8) == 0 { words[1 + random.below(3)] ^= UInt16(1 << random.below(16)) }
        let head = random.pick([0x1000, 0x1000, 0x1FF8, 0x1FFA, 0x1100] as [UInt32])
        bus.put([0x4E71, 0x4E71] + words + [0x60F4], at: head &- 4)
        let places: [UInt32] = [0xA000, 0xA000, 0xB001, 0x0FF0, head &- 6, 0x7FF0, 0x1_7FF0, 0x1_BFF0, 0xFFF0, 0x1_0FF0,
                                0x1_1FF0, 0x1_2000, 0x1_FFF0]
        let target = random.pick(places) &+ UInt32(random.below(8)) * 2
        let count = random.below(4) == 0 ? random.next() : UInt32(random.below(80))
        let value = random.next()
        let status = random.pick([0x2700, 0x2700, 0x2711, 0x2000, 0x0000, 0xA700, 0x6700, 0x8000] as [UInt16])
        let start = random.below(4) == 0 ? head &- 4 : head
        let sizes = [1, 2, 3, 4, 5, 8, 13, 40, 200]
        compareRunWithStep({
            var cpu = MC68040()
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
            cpu[data: 0] = value
            cpu[address: 1] = count
            cpu[address: 3] = target
            return cpu
        }, bus, counts: { random.pick(sizes) }, instructions: 600,
           "seed \(seed), head \(String(head, radix: 16)), target \(String(target, radix: 16)), translated \(translated)",
           routines: PixelLoopRoutine(), writesOnly: true)
    }
}
