// Executable memory for compiled 68040 code on Apple silicon: one MAP_JIT region, written
// with this thread's write protection lifted (pthread_jit_write_protect_np) and its
// instruction cache invalidated (sys_icache_invalidate) before anything runs from it.

#if arch(arm64) && canImport(Darwin)
import Darwin

/// libSystem's instruction cache invalidation (<libkern/OSCacheControl.h>), which Swift only
/// sees through Foundation; the library does not otherwise need Foundation.
@_silgen_name("sys_icache_invalidate")
private func invalidateInstructionCache(_ start: UnsafeMutableRawPointer, _ length: Int)

/// Compiled code, appended until the region is full; then everything is forgotten at once
/// (`generation` advances, and whoever holds entry points must drop them).
final class CodeArena {
    let capacity: Int
    private let memory: UnsafeMutableRawPointer
    private var used = 0
    /// Advances each time the region starts over.
    private(set) var generation = 0

    /// Nil when the host gives no memory that can be both written and executed.
    init?(capacity: Int = 256 << 20) {
        guard let region = mmap(nil, capacity, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0),
              region != MAP_FAILED else { return nil }
        memory = region
        self.capacity = capacity
    }

    deinit { munmap(memory, capacity) }

    var bytesUsed: Int { used }

    /// Install `prefix` bytes (data kept in front of the code, such as the guest words a block
    /// was compiled from) and then `code`; the result is the address of the code.
    func install(_ code: [UInt32], prefix: [UInt8] = []) -> UnsafeRawPointer {
        let bytes = (prefix.count + 3) & ~3 + code.count * 4
        precondition(bytes <= capacity)
        if used + bytes > capacity {
            used = 0
            generation += 1
        }
        let target = memory + used
        pthread_jit_write_protect_np(0)
        prefix.withUnsafeBytes { if let from = $0.baseAddress { target.copyMemory(from: from, byteCount: $0.count) } }
        let entry = target + (prefix.count + 3) & ~3
        code.withUnsafeBytes { if let from = $0.baseAddress { entry.copyMemory(from: from, byteCount: $0.count) } }
        pthread_jit_write_protect_np(1)
        invalidateInstructionCache(target, bytes)
        used += bytes
        return UnsafeRawPointer(entry)
    }
}

#endif
