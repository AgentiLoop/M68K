import Testing
@testable import M68K

// `run` executes MOVE.L (Ay)+,(Ax)+, MOVE.L Dy,(Ax)+ and DBF with `executeBlockMove`
// instead of `execute`. These tests hold it to what `step` does: the same processor, the
// same memory and the same accesses in the same order.

@Test func blockMovesCopyAndFillAsSteppingDoes() {
    // The loops of a window server: 32 moves and a DBF, entered in the middle, and a fill.
    var bus = RecordingBus()
    vectors(&bus)
    bus.put([UInt16](repeating: 0x22D8, count: 32) + [0x51C9, 0xFFBE, 0x26C2, 0x51CB, 0xFFFC, 0x60FE], at: 0x1000)
    for index in 0..<0x400 as Range<UInt32> { bus.put(index &* 0x9E37_79B9, at: 0xA000 + index * 4) }
    for count in [1, 2, 3, 31, 32, 33, 34, 65, 66, 67, 500, 1000] {
        let done = compareRunWithStep({
            var cpu = MC68040()
            cpu.statusRegister = 0x2700
            cpu.interruptStackPointer = 0x8000
            cpu.programCounter = 0x1000 + 2 * 20
            cpu[address: 0] = 0xA000
            cpu[address: 1] = 0xC001
            cpu[address: 3] = 0xE000
            cpu[data: 1] = 0x0001_0004
            cpu[data: 2] = 0x1234_5678
            cpu[data: 3] = 0xFFFF_0007
            return cpu
        }, bus, counts: { count }, instructions: 1000, "batches of \(count)")
        #expect(done >= 1000)
    }
}

@Test func blockMovesMatchSteppingOnRandomPrograms() {
    for seed in 1...1500 as ClosedRange<UInt64> {
        var random = Generator(state: seed &* 0x9E37_79B9_7F4A_7C15)
        var bus = RecordingBus()
        for index in bus.ram.indices { bus.ram[index] = UInt8(truncatingIfNeeded: random.next()) }
        vectors(&bus)
        let translated = seed % 3 == 0
        if translated { tables(&bus) }
        // A body of block instructions with a few others between, closed by a branch back.
        var words: [UInt16] = []
        var starts: [Int] = []
        let length = 4 + random.below(36)
        for _ in 0..<length {
            starts.append(words.count)
            switch random.below(20) {
            case 0..<9: words.append(0x20D8 | UInt16(random.below(8)) << 9 | UInt16(random.below(8)))
            case 9..<13: words.append(0x20C0 | UInt16(random.below(8)) << 9 | UInt16(random.below(8)))
            case 13..<16:
                // DBF to an instruction of the body, now and then to an odd address.
                let target = random.pick(starts) * 2 + (random.below(24) == 0 ? 1 : 0)
                words += [0x51C8 | UInt16(random.below(8)), UInt16(truncatingIfNeeded: target - (words.count * 2 + 2))]
            default:
                // NOP, ADDQ.L #1,D0, MOVE.W (A0)+,(A1)+, MOVEA.L (A0)+,A1, MOVE.L (A0)+,(A1),
                // MOVE.L (A0),(A1)+, MOVE.L -(A0),(A1)+, DBNE D0 to itself, MOVE.L A0,(A1)+.
                let other = random.pick([[0x4E71], [0x5280], [0x32D8], [0x2258], [0x2298], [0x22D0], [0x22E0], [0x56C8, 0xFFFE], [0x22C8]] as [[UInt16]])
                words += other
            }
        }
        words += [0x6000, UInt16(truncatingIfNeeded: -(words.count * 2 + 2))]
        bus.put(words, at: 0x1000)
        // Pointers into data, onto the program itself, to odd addresses, and up to the
        // places that fault, ask for attention, are protected or do not exist.
        let places: [UInt32] = [0xA000, 0xA000, 0xB001, 0xC000, 0xC003, 0x1000, 0x1008, 0x0FF8, 0x7FF0, 0x1_7FF0, 0x1_8040,
                                0x1_BFF0, 0x1_C040, 0x1_FFF0, 0xFFF0, 0x1_0FF0, 0x1_1FF0, 0x1_2000, 0x1_3000]
        var addresses: [UInt32] = [], data: [UInt32] = []
        for _ in 0..<8 {
            addresses.append(random.pick(places) &+ UInt32(random.below(4)) * 4)
            data.append(random.below(4) == 0 ? random.next() : random.next() & 0xFFFF_0007)
        }
        let status = random.pick([0x2700, 0x2700, 0x2700, 0x2000, 0x0000, 0xA700, 0x6700, 0x8000] as [UInt16])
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
                if register < 7 { cpu[address: register] = addresses[register] }
                cpu[data: register] = data[register]
            }
            return cpu
        }, bus, counts: { fixed != 0 ? fixed : random.pick(sizes) }, instructions: 600,
           "seed \(seed), status \(String(status, radix: 16)), translated \(translated)")
    }
}

@Test func blockMovesTakeTranslationFaultsInTheMiddleOfACopy() {
    // A copy that runs from resident pages into one that is not, and one into a protected page.
    for (source, destination) in [(0xFF00, 0xA000), (0xA000, 0xFF80), (0xA000, 0x1_1F00), (0x1_1F00, 0x1_2F80)] as [(UInt32, UInt32)] {
        var bus = RecordingBus()
        vectors(&bus)
        tables(&bus)
        bus.put([UInt16](repeating: 0x22D8, count: 32) + [0x51C9, 0xFFBE, 0x60FE], at: 0x1000)
        for index in 0..<0x100 as Range<UInt32> { bus.put(index &* 0x0101_0101, at: source + index * 4) }
        let done = compareRunWithStep({
            var cpu = MC68040()
            cpu.supervisorRootPointer = 0x1E000
            cpu.translationControlRegister = 0x8000
            cpu.statusRegister = 0x2700
            cpu.interruptStackPointer = 0x8000
            cpu.programCounter = 0x1000
            cpu[address: 0] = source
            cpu[address: 1] = destination
            cpu[data: 1] = 40
            return cpu
        }, bus, counts: { 97 }, instructions: 400, "copy from \(String(source, radix: 16)) to \(String(destination, radix: 16))")
        #expect(done >= 400)
    }
}
