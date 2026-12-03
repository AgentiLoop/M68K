import Testing
import M68K

/// MC68040UM 3.2.5, Table 3-2: FC 0/3/4/7 bypass translation; 1/2 and 5/6
/// use user and supervisor data mappings. Code itself is deliberately nonidentity.
private func movesSpaceFixture() throws -> (MC68040, TestBus) {
    var bus = TestBus()
    try bus.writeLong(0x10202, at: 0x10000)
    try bus.writeLong(0x10402, at: 0x10200)
    try bus.writeLong(0x8001, at: 0x10400)
    try bus.writeLong(0x9001, at: 0x10404)
    try bus.writeLong(0x12202, at: 0x12000)
    try bus.writeLong(0x12402, at: 0x12200)
    try bus.writeLong(0xA001, at: 0x12404)
    try bus.writeLong(0x1234_5678, at: 0x1000)
    try bus.writeLong(0x5678_9ABC, at: 0x9000)
    try bus.writeLong(0x9ABC_DEF0, at: 0xA000)
    var cpu = MC68040()
    cpu.supervisorRootPointer = 0x10000
    cpu.userRootPointer = 0x12000
    cpu.translationControlRegister = 0x8000
    cpu.statusRegister = 0x201F
    cpu.programCounter = 0x100
    cpu[address: 0] = 0x1000
    return (cpu, bus)
}

@Test(arguments: Array(UInt32(0)...7), [false, true])
func mc68040MovesFunctionCodeMapping(functionCode: UInt32, running: Bool) throws {
    for size in [1, 2, 4] {
        for store in [false, true] {
            var (cpu, bus) = try movesSpaceFixture()
            let alternate = functionCode == 0 || functionCode == 3 || functionCode == 4 || functionCode == 7
            let target: UInt32 = alternate ? 0x1000 : functionCode & 4 == 0 ? 0xA000 : 0x9000
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : .max
            let shift = UInt32((4 - size) * 8)
            let initial = try bus.readLong(at: target)
            let expected = initial >> shift
            let sizeField: UInt16 = size == 1 ? 0 : size == 2 ? 0x40 : 0x80
            // Warm the supervisor ATC, execute MOVES, then prove code and data translation resume.
            for (i, word) in [UInt16(0x2210), 0x0E10 | sizeField, store ? 0x0800 : 0,
                              0x2410].enumerated() {
                try bus.writeWord(word, at: 0x8100 + UInt32(i * 2))
            }
            cpu.sourceFunctionCode = functionCode
            cpu.destinationFunctionCode = functionCode
            cpu[data: 0] = 0xCAFE_BABE
            if running {
                var executed = 0
                try cpu.run(memory: &bus, instructions: 3, executed: &executed)
                #expect(executed == 3)
            } else {
                for _ in 0..<3 { try cpu.step(memory: &bus) }
            }
            #expect(cpu.programCounter == 0x108)
            #expect(cpu[data: 1] == 0x5678_9ABC)
            #expect(cpu[data: 0] == (store ? 0xCAFE_BABE : (0xCAFE_BABE & ~mask) | expected))
            for address: UInt32 in [0x1000, 0x9000, 0xA000] {
                let original: UInt32 = address == 0x1000 ? 0x1234_5678 : address == 0x9000 ? 0x5678_9ABC : 0x9ABC_DEF0
                let changed = (original & ~(mask << shift)) | ((0xCAFE_BABE & mask) << shift)
                let actual = try bus.readLong(at: address)
                #expect(actual == (store && address == target ? changed : original))
            }
            #expect(cpu[data: 2] == (try bus.readLong(at: 0x9000)))
            if alternate {
                // No user table walk or descriptor history update on an alternate access.
                #expect(try bus.readLong(at: 0x12000) == 0x12202)
                #expect(try bus.readLong(at: 0x12404) == 0xA001)
                #expect(try bus.readLong(at: 0x10404) == 0x9009)
            }
        }
    }
}
