// Collects CPU load, memory, disk and network — the numbers a system-monitor
// panel shows that do not come from the SMC. The SysStats struct itself lives in
// Model.swift, which is the file the widget target also compiles.
//
// All four are counters, not gauges: the kernel reports totals since boot, so a
// rate needs the previous reading. That is the only reason this is a class.
//
// Measured cost per collect: CPU ticks 0.013ms, load 0.001, memory 0.002, disk
// capacity 0.06, disk I/O 0.112, network 0.049 — negligible against the 8.6ms
// SMC sweep. topProcesses() is the exception and was mis-stated here for a
// while: after the switch to sysctl enumeration it walks ~659 processes at
// 4.63ms median and 22.71ms at the tail, so it runs every 5th tick rather than
// every one. (Disk capacity looks expensive on the FIRST call, ~16ms, while the
// volume cache is cold.)

import Foundation
import IOKit

final class SysSampler {
    /// ri_user_time and ri_system_time are in MACH ABSOLUTE TIME UNITS, not
    /// nanoseconds. On this arm64 Mac the timebase is 125/3, so one tick is
    /// 41.667 ns and treating them as nanoseconds under-reports CPU by 41.6x —
    /// a busy process reads 3.7% instead of 155%. That is a plausible number,
    /// not a crash: cross-checked against `ps -o pcpu`, which agreed with the
    /// converted figure to 0.4 percentage points and not at all with the raw one.
    private static let tickNs: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    private var lastCPU: (user: Double, sys: Double, idle: Double, nice: Double)?
    private var lastCores: [(user: Double, sys: Double, idle: Double, nice: Double)] = []
    private var lastProcs: [pid_t: UInt64] = [:]
    private var lastProcAt = Date.distantPast
    private var cachedProcs: [ProcRow] = []
    private var procTick = 0
    private var lastIO: (read: Double, write: Double, at: Date)?
    private var lastNet: (rx: Double, tx: Double, at: Date)?
    /// Capacity moves slowly and the name never moves; both are refreshed on the
    /// same ~30s cadence as the drive's SMART data rather than every tick.
    private var capacity: (free: Double, total: Double, name: String)?
    private var capacityTick = 0

    func sample() -> SysStats {
        var s = SysStats()

        if let now = Self.cpuTicks() {
            if let p = lastCPU {
                let du = now.user - p.user, ds = now.sys - p.sys
                let di = now.idle - p.idle, dn = now.nice - p.nice
                let total = du + ds + di + dn
                if total > 0 {
                    // nice folds into user: the split the panel shows is
                    // user/system/idle, and nice time is user time.
                    s.cpuUser = (du + dn) / total * 100
                    s.cpuSystem = ds / total * 100
                    s.cpuIdle = di / total * 100
                }
            }
            lastCPU = now
        }

        if let m = Self.memory() {
            s.memUsed = m.used
            s.memTotal = m.total
        }

        if capacityTick % 15 == 0 { capacity = Self.capacity() }
        capacityTick += 1
        if let c = capacity {
            s.diskFree = c.free
            s.diskTotal = c.total
            s.diskName = c.name
        }

        let now = Date()
        if let io = Self.diskIO() {
            if let p = lastIO {
                let dt = now.timeIntervalSince(p.at)
                if dt > 0 {
                    s.diskRead = Swift.max(0, (io.read - p.read) / dt)
                    s.diskWrite = Swift.max(0, (io.write - p.write) / dt)
                }
            }
            lastIO = (io.read, io.write, now)
        }
        s.cores = coreBusy()
        var la = [Double](repeating: 0, count: 3)
        getloadavg(&la, 3)
        s.load = la
        if let sw = Self.swap() {
            s.swapUsed = sw.used
            s.swapTotal = sw.total
        }
        // Every 5th tick = 10s, not every 2s. Re-measured after the switch to
        // sysctl enumeration: 4.63ms median, 22.71ms at p100 over ~659 pids, on
        // the main thread, on top of the 8.6ms SMC sweep. It feeds a widget that
        // is pushed at best every 30s, so paying it five times over is waste.
        if procTick % 5 == 0 { cachedProcs = topProcesses() }
        procTick += 1
        s.topProcs = cachedProcs
        s.uptime = Self.uptime()
        s.machine = Self.sysctlStr("machdep.cpu.brand_string")
        let v = ProcessInfo.processInfo.operatingSystemVersion
        s.osVersion = "\(v.majorVersion).\(v.minorVersion)"

        if let n = Self.network() {
            if let p = lastNet {
                let dt = now.timeIntervalSince(p.at)
                if dt > 0 {
                    // if_data's byte counters are u_int32_t, so they wrap every
                    // 4 GB — about 34 seconds of sustained gigabit. Unwrapping
                    // at the 32-bit boundary keeps the rate right through a
                    // wrap; clamping to 0 instead (as this did) would report a
                    // dead link in the middle of the fastest transfer.
                    s.netDown = Self.rate(n.rx, p.rx, dt)
                    s.netUp = Self.rate(n.tx, p.tx, dt)
                }
            }
            lastNet = (n.rx, n.tx, now)
            s.netIP = n.ip
        }
        return s
    }

    /// Bytes per second across a counter that may have wrapped. `if_data` is
    /// 32-bit; an interface being reconfigured also resets it, which is
    /// indistinguishable from a wrap and shows up as one harmless tick.
    private static func rate(_ now: Double, _ prev: Double, _ dt: Double) -> Double {
        var d = now - prev
        if d < 0 { d += 4_294_967_296 }        // 2^32
        return Swift.max(0, d / dt)
    }

    /// Busy percent per core, from the same tick deltas the aggregate uses.
    private func coreBusy() -> [Double] {
        let now = Self.coreTicks()
        defer { lastCores = now }
        guard now.count == lastCores.count, !now.isEmpty else { return [] }
        return (0..<now.count).map { i in
            let du = now[i].user - lastCores[i].user
            let ds = now[i].sys - lastCores[i].sys
            let di = now[i].idle - lastCores[i].idle
            let dn = now[i].nice - lastCores[i].nice
            let tot = du + ds + di + dn
            return tot > 0 ? (du + ds + dn) / tot * 100 : 0
        }
    }

    /// Highest-CPU processes, ONLY the ones this uid may query.
    ///
    /// proc_pid_rusage refuses processes owned by another user: measured 3,825
    /// denials in 13,185 calls, about 190 of 659 processes, 29%. Every root,
    /// _windowserver and postgres process is among them. WindowServer is usually the busiest thing on a Mac and it is
    /// exactly what cannot be seen here, so the widget labels this "你的进程"
    /// rather than implying a system-wide ranking. Covering the rest would mean
    /// the root daemon collecting and publishing it, which is a new channel and
    /// not something a display widget should grow on its own.
    private func topProcesses(limit: Int = 3) -> [ProcRow] {
        let now = Date()
        let dt = now.timeIntervalSince(lastProcAt)
        let pids = Self.allPids()
        guard !pids.isEmpty else { return [] }

        var current: [pid_t: UInt64] = [:]
        var rows: [ProcRow] = []
        for pid in pids {
            var ru = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ru) { p -> Int32 in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard ok == 0 else { continue }          // another user's process
            let ticks = ru.ri_user_time &+ ru.ri_system_time
            current[pid] = ticks
            guard dt > 0, let was = lastProcs[pid], ticks > was else { continue }
            let pct = Double(ticks - was) * Self.tickNs / 1e9 / dt * 100
            if pct < 0.05 { continue }               // below one tick of resolution
            // Checked, and the buffer is per-iteration: proc_name writes
            // nothing on failure, so a shared buffer left the PREVIOUS
            // process's name in place and the row was attributed to it — CPU
            // and footprint summed into a program that had not run.
            var nameBuf = [CChar](repeating: 0, count: 256)
            guard proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 else { continue }
            rows.append(ProcRow(name: String(cString: nameBuf), cpu: pct,
                                mem: Double(ru.ri_phys_footprint)))
        }
        lastProcs = current
        lastProcAt = now
        // Summed by name, not listed by pid. Chrome and mdworker run twenty
        // processes each; a per-pid list showed three identical
        // "mdworker_shared 0.1%" rows and pushed the one that mattered off the
        // panel. What a reader wants is "how much is this program costing me".
        var byName: [String: (cpu: Double, mem: Double, n: Int)] = [:]
        for r in rows {
            byName[r.name, default: (0, 0, 0)].cpu += r.cpu
            // MAX, not sum: a summed footprint over 44 Chrome renderers is a
            // number no other tool reports. The largest single process is at
            // least a figure the reader can find in Activity Monitor.
            byName[r.name, default: (0, 0, 0)].mem =
                Swift.max(byName[r.name]?.mem ?? 0, r.mem)
            byName[r.name, default: (0, 0, 0)].n += 1
        }
        return byName.map { ProcRow(name: $0.key, cpu: $0.value.cpu,
                                    mem: $0.value.mem, count: $0.value.n) }
            .sorted { $0.cpu > $1.cpu }
            .prefix(limit)
            .filter { $0.cpu >= 0.5 }        // below this is scheduler noise
            .map { $0 }
    }

    /// Every pid on the machine, via sysctl — the source `ps` and Activity
    /// Monitor read.
    ///
    /// NOT `proc_listallpids`, which is what this used and which is not what its
    /// name says. Measured on this machine: it returned 144 pids while sysctl
    /// returned 576, and the 432 it omitted included 263 whose CPU we have every
    /// right to read — among them the single busiest process on the machine, an
    /// rclone sitting at 80-96%. Querying that same pid directly worked fine, so
    /// the shortfall is in the enumeration, not in permissions.
    static func allPids() -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Processes come and go between the sizing call and the fetch, so ask
        // for headroom rather than exactly what was reported.
        var buf = [kinfo_proc](repeating: kinfo_proc(),
                               count: size / MemoryLayout<kinfo_proc>.stride + 64)
        size = buf.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [] }
        let n = size / MemoryLayout<kinfo_proc>.stride
        return (0..<n).map { buf[$0].kp_proc.p_pid }.filter { $0 > 0 }
    }

    // MARK: - sources

    private static func coreTicks() -> [(user: Double, sys: Double, idle: Double, nice: Double)] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var n: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                  &count, &info, &n) == KERN_SUCCESS,
              let inf = info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: inf),
                          vm_size_t(Int(n) * MemoryLayout<integer_t>.size))
        }
        return (0..<Int(count)).map { i in
            let b = i * Int(CPU_STATE_MAX)
            return (Double(inf[b + Int(CPU_STATE_USER)]),
                    Double(inf[b + Int(CPU_STATE_SYSTEM)]),
                    Double(inf[b + Int(CPU_STATE_IDLE)]),
                    Double(inf[b + Int(CPU_STATE_NICE)]))
        }
    }

    private static func swap() -> (used: Double, total: Double)? {
        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        var mib: [Int32] = [CTL_VM, VM_SWAPUSAGE]
        guard sysctl(&mib, 2, &xsw, &size, nil, 0) == 0 else { return nil }
        return (Double(xsw.xsu_used), Double(xsw.xsu_total))
    }

    private static func uptime() -> TimeInterval {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Date().timeIntervalSince1970 - Double(tv.tv_sec)
    }

    private static func sysctlStr(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buf, &size, nil, 0)
        return String(cString: buf)
    }

    private static func cpuTicks() -> (user: Double, sys: Double, idle: Double, nice: Double)? {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size
                                           / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return nil }
        return (Double(info.cpu_ticks.0), Double(info.cpu_ticks.1),
                Double(info.cpu_ticks.2), Double(info.cpu_ticks.3))
    }

    private static func memory() -> (used: Double, total: Double)? {
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        var vm = vm_statistics64_data_t()
        let r = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        // Activity Monitor's "memory used": anonymous minus purgeable, plus
        // wired, plus what the compressor holds. Free pages alone are
        // meaningless on a machine that uses everything as cache.
        let used = (Double(vm.internal_page_count) - Double(vm.purgeable_count)
                    + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
        return (used, Double(ProcessInfo.processInfo.physicalMemory))
    }

    private static func capacity() -> (free: Double, total: Double, name: String)? {
        let url = URL(fileURLWithPath: "/")
        // volumeAvailableCapacity, NOT ForImportantUsage: the plain figure is
        // what `df` and the Finder report (23.1 GB here). ForImportantUsage adds
        // purgeable space and read 30.0 GB — a number the user cannot verify
        // anywhere else.
        guard let v = try? url.resourceValues(forKeys: [
                .volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeNameKey]),
              let free = v.volumeAvailableCapacity,
              let total = v.volumeTotalCapacity else { return nil }
        return (Double(free), Double(total), v.volumeName ?? String(localized: "启动磁盘"))
    }

    private static func diskIO() -> (read: Double, write: Double)? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var r = 0.0, w = 0.0
        while case let drive = IOIteratorNext(it), drive != 0 {
            defer { IOObjectRelease(drive) }
            guard let p = IORegistryEntryCreateCFProperty(
                    drive, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any] else { continue }
            r += (p["Bytes (Read)"] as? Double) ?? 0
            w += (p["Bytes (Write)"] as? Double) ?? 0
        }
        return (r, w)
    }

    private static func network() -> (rx: Double, tx: Double, ip: String)? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var rx = 0.0, tx = 0.0, ip = ""
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let name = String(cString: cur.pointee.ifa_name)
            // en* only: lo0 would double-count every local connection, and the
            // utun/awdl interfaces carry the same traffic a second time.
            guard name.hasPrefix("en") else { continue }
            guard let family = cur.pointee.ifa_addr?.pointee.sa_family else { continue }
            if family == UInt8(AF_LINK),
               let d = cur.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                rx += Double(d.pointee.ifi_ibytes)
                tx += Double(d.pointee.ifi_obytes)
            }
            if family == UInt8(AF_INET), ip.isEmpty, let sa = cur.pointee.ifa_addr {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host,
                               socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    ip = String(cString: host)
                }
            }
        }
        return (rx, tx, ip)
    }
}
