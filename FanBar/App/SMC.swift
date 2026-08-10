// SMC access for Apple Silicon, ported from the verified C implementation.
//
// The 80-byte parameter block is addressed by explicit offsets rather than a
// Swift struct: Swift makes no C-layout guarantee, and this block is passed
// straight to a kernel user client where a wrong offset is silently wrong data.
// Offsets verified against the C original (_Static_assert sizeof == 80):
//
//   0  key(u32)   4 vers(6)   12 pLimit(16)   28 dataSize(u32)  32 dataType(u32)
//  36  attr(u8)  40 result   41 status  42 data8  44 data32(u32)  48 bytes[32]

import Foundation
import IOKit

enum SMC {
    private static let KERNEL_INDEX = 2
    private static let CMD_READ_BYTES: UInt8 = 5
    private static let CMD_READ_KEYINFO: UInt8 = 9
    private static let CMD_READ_INDEX: UInt8 = 8
    private static let SIZE = 80

    private static var conn: io_connect_t = 0
    /// One connection, several threads. The menu bar sampler reads on the main
    /// thread every 2 s while the settings pane sweeps ~2100 keys on a
    /// background queue, so `conn` was being written by one thread while
    /// another called into it. Every entry point below takes this lock; nothing
    /// outside this file touches `conn`.
    private static let lock = NSLock()

    static func open() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return openLocked()
    }

    private static func openLocked() -> Bool {
        if conn != 0 { return true }
        for name in ["AppleSMCKeysEndpoint", "AppleSMC"] {
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
            guard svc != 0 else { continue }
            let r = IOServiceOpen(svc, mach_task_self_, 0, &conn)
            IOObjectRelease(svc)
            if r == kIOReturnSuccess { return true }
        }
        return false
    }

    private static func fourCC(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for b in s.utf8.prefix(4) { v = (v << 8) | UInt32(b) }
        return v
    }

    private static func str(_ v: UInt32) -> String {
        String(bytes: [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff),
                       UInt8(v >> 8 & 0xff), UInt8(v & 0xff)], encoding: .ascii) ?? "????"
    }

    private static func call(_ input: [UInt8]) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: SIZE)
        var outSize = SIZE
        let rc = input.withUnsafeBytes { inPtr -> kern_return_t in
            out.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(conn, UInt32(KERNEL_INDEX),
                                          inPtr.baseAddress, SIZE,
                                          outPtr.baseAddress, &outSize)
            }
        }
        return rc == kIOReturnSuccess ? out : nil
    }

    private static func put32(_ buf: inout [UInt8], _ off: Int, _ v: UInt32) {
        buf[off]     = UInt8(v & 0xff)          // native little-endian, matching C
        buf[off + 1] = UInt8((v >> 8) & 0xff)
        buf[off + 2] = UInt8((v >> 16) & 0xff)
        buf[off + 3] = UInt8((v >> 24) & 0xff)
    }
    private static func get32(_ buf: [UInt8], _ off: Int) -> UInt32 {
        UInt32(buf[off]) | UInt32(buf[off + 1]) << 8
            | UInt32(buf[off + 2]) << 16 | UInt32(buf[off + 3]) << 24
    }

    /// Two round-trips: the key's size and type, then its bytes. `data` is
    /// already trimmed to the reported size, which is why no count comes back.
    static func read(_ key: String) -> (data: [UInt8], type: String)? {
        lock.lock(); defer { lock.unlock() }
        return readLocked(key)
    }

    private static func readLocked(_ key: String) -> (data: [UInt8], type: String)? {
        var inBuf = [UInt8](repeating: 0, count: SIZE)
        put32(&inBuf, 0, fourCC(key))
        inBuf[42] = CMD_READ_KEYINFO
        guard let info = call(inBuf), info[40] == 0 else { return nil }

        let size = get32(info, 28), type = get32(info, 32)
        guard size > 0, size <= 32 else { return nil }

        inBuf = [UInt8](repeating: 0, count: SIZE)
        put32(&inBuf, 0, fourCC(key))
        put32(&inBuf, 28, size)
        inBuf[42] = CMD_READ_BYTES
        guard let out = call(inBuf), out[40] == 0 else { return nil }
        return (Array(out[48..<(48 + Int(size))]), str(type))
    }

    /// Fan RPM and temperatures are 'flt ' (native-endian IEEE 754) on Apple Silicon.
    static func float(_ key: String) -> Float? {
        lock.lock(); defer { lock.unlock() }
        guard let r = readLocked(key), r.type == "flt ", r.data.count == 4 else { return nil }
        return r.data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
    }

    static func uint8(_ key: String) -> UInt8? {
        lock.lock(); defer { lock.unlock() }
        guard let r = readLocked(key), r.data.count == 1 else { return nil }
        return r.data[0]
    }

    /// Every key name the SMC exposes, for one-time sensor discovery.
    /// One lock acquisition per key, NOT one for the whole sweep. Each index
    /// read is an independent transaction, so interleaving another thread's
    /// read between two of them is harmless — whereas holding the lock across
    /// all ~2100 stalled every main-thread SMC caller (the menu bar sampler,
    /// the fan pane's speed read) for the length of the enumeration.
    static func allKeys() -> [String] {
        guard let r = read("#KEY"), r.data.count == 4 else { return [] }
        let total = UInt32(r.data[0]) << 24 | UInt32(r.data[1]) << 16
                  | UInt32(r.data[2]) << 8 | UInt32(r.data[3])
        var names: [String] = []
        names.reserveCapacity(Int(total))
        for i in 0..<total {
            var inBuf = [UInt8](repeating: 0, count: SIZE)
            inBuf[42] = CMD_READ_INDEX
            put32(&inBuf, 44, i)
            lock.lock()
            let out = call(inBuf)
            lock.unlock()
            guard let out, out[40] == 0 else { continue }
            names.append(str(get32(out, 0)))
        }
        return names
    }
}
