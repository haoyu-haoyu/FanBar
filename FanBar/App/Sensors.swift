// The machine's temperature sensors, enumerated rather than guessed.
//
// The daemon's config names sensor FAMILIES ("Tp0*"), not individual keys,
// because Apple's SMC FourCCs are per-model and undocumented — the Linux
// `macsmc` driver says outright that the keys "are almost random". So the only
// honest sensor picker is one that reads what this machine actually exposes and
// shows the values, letting the user recognise the die by its behaviour.
//
// Grouping is by the 3-character family prefix, which is what `sensors` in
// fanctl.json accepts. A family's temperature is its MEDIAN, matching
// `family_stats` in fanctl.m: a single hot core is not the die temperature, and
// picking by the maximum is how a stray sensor wins a scan it should not.
//
// Cost, measured on this machine rather than assumed: 2156 keys total, 210 of
// them 4-character T*, 185 readable and plausible across 46 families. One
// SMC.float is 0.156 ms (two IOConnectCallStructMethod round-trips), so a
// refresh of all 185 is ~35 ms. That is why nothing here runs on the main
// thread and why per-key values are cached instead of re-read per table row.

import Foundation

struct SensorFamily: Identifiable, Equatable {
    let prefix: String              // "Tp0" — what goes in the config
    let keys: [String]              // "Tp01", "Tp05", ... sorted
    var median: Double
    var hottest: Double
    /// Every key's live value, from the same sweep that produced the median.
    /// The table used to call SMC.float per row inside `body`, which re-read
    /// keys this sweep had already read — 29 ms per evaluation with every
    /// family expanded, on top of the sweep itself.
    var values: [String: Double]
    var id: String { prefix }

    /// The family's human name, or the bare FourCC when it has none.
    ///
    /// The lookup is explicit because this is read through Text(String), which
    /// takes the non-localising initialiser — a table value never reaches the
    /// LocalizedStringKey path on its own. An unknown prefix falls through to
    /// the FourCC, which is an identifier and must NOT be translated.
    var label: String { SensorFamily.label(prefix) }

    /// The same lookup for a bare FourCC, where there is no family value to
    /// hand — the sensor picker holds prefixes, not families. It exists so that
    /// no caller reaches into `known` directly: a raw table value is Chinese.
    static func label(_ prefix: String) -> String {
        guard let zh = SensorFamily.known[prefix] else { return prefix }
        return String(localized: String.LocalizationValue(zh))
    }

    /// The families whose meaning is established on Apple Silicon, from the
    /// public `macsmc` hwmon driver and from this project's own `calibrate`
    /// runs. Anything absent shows as its raw FourCC — a wrong label is worse
    /// than none, since the whole point is that these names are not portable.
    static let known: [String: String] = [
        // Values are DISPLAY text (the FourCC key is the identity). They reach
        // the screen through Text(String), which does not localise, so each is
        // looked up explicitly where it is read — see `label` below.
        "Tp0": "CPU 核心", "Tp1": "CPU 核心", "Tp2": "CPU 核心",
        "Tg0": "GPU", "Tg1": "GPU",
        "TB0": "电池", "TB1": "电池", "TB2": "电池",
        // Te0 is NOT here, deliberately. On this MacBookPro18,3 it is the
        // chassis — calibration measures it rising 4.2°C under a CPU burn and
        // peaking at 90.6°C, which is a case, not silicon. On an M4 the same
        // prefix is the EFFICIENCY CORES (Te05, Te09, Te0S, Te0H are published
        // in tigattack/macOS-hardware-stats). One name cannot be right for both,
        // and "机身/外壳" over a die sensor is exactly the wrong label this table
        // exists to avoid. It shows its bare FourCC instead, and calibration
        // annotates it with what it actually did on the machine in hand.
        "TCM": "内存",
        "Ts0": "触控板附近", "Ts1": "触控板附近",
        "TW0": "无线", "TH0": "存储",
    ]
}

/// What `fanctl calibrate` MEASURED on this machine.
///
/// The 14-entry `known` table above covers the families whose meaning is
/// established across Apple Silicon. The other ~32 on this Mac show as bare
/// FourCCs, and they must: the keys are per-model and undocumented, so a
/// guessed label is worse than none. But a calibration run heats the machine
/// and records what each family actually did — that is measurement, not a
/// guess, and it is the thing a person needs in order to choose a sensor.
/// It used to be printed once and thrown away.
struct Calibration: Decodable {
    struct Family: Decodable {
        let prefix: String
        let members: Int
        let cpu: Double            // median rise under the CPU load
        let gpu: Double            // …and under the GPU load
        let hottest: Double
        let chosen: Bool
    }
    let updated: Double
    let model: String
    let gpu_phase: Bool
    let families: [Family]

    var date: Date { Date(timeIntervalSince1970: updated) }

    /// A report copied from a different Mac describes different silicon and
    /// different FourCCs. Recorded so it is detectable rather than believed.
    var matchesThisMachine: Bool { model == Calibration.thisModel }

    /// Also read by the import path, to name the mismatch in the refusal.
    static let thisModel: String = {
        var n = 0
        sysctlbyname("hw.model", nil, &n, nil, 0)
        guard n > 0 else { return "?" }
        var b = [CChar](repeating: 0, count: n)
        sysctlbyname("hw.model", &b, &n, nil, 0)
        return String(cString: b)
    }()

    /// Where an IMPORTED calibration lives. Not /etc: an import needs no root,
    /// because a calibration report is read-only annotation — the thing that
    /// actually changes fan behaviour is the `sensors` list, and that still goes
    /// through the config and the one 应用 button like every other edit.
    static let importedURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FanBar/calibration.json")

    /// The calibration in force: this machine's own run first, then one someone
    /// imported.
    ///
    /// Sharing these is the only mechanism by which this project gets better on
    /// hardware its author does not own. A calibration is a property of the
    /// MODEL, not of the individual machine — the SMC key layout is identical
    /// across two Macs of the same hw.model — so one M4 owner running it once
    /// spares every other M4 owner the four-minute burn. `matchesThisMachine`
    /// is what keeps that from becoming a way to believe another model's report.
    static func load() -> Calibration? {
        if let c = decode(URL(fileURLWithPath: "/etc/fanctl.calib.json")),
           c.matchesThisMachine { return c }
        if let c = decode(importedURL), c.matchesThisMachine { return c }
        // A local report from the WRONG machine still gets returned, because the
        // sensors pane says so explicitly and that is more useful than silence.
        return decode(URL(fileURLWithPath: "/etc/fanctl.calib.json")) ?? decode(importedURL)
    }

    private static func decode(_ url: URL) -> Calibration? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Calibration.self, from: d)
    }

    /// Saves an imported report. Refuses one from another model outright — the
    /// FourCC keys are per-model and believing someone else's is the exact
    /// failure this whole subsystem exists to prevent.
    static func importFrom(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return String(localized: "读不出这个文件") }
        guard let c = try? JSONDecoder().decode(Calibration.self, from: d) else {
            return String(localized: "这不是一份标定结果")
        }
        guard c.matchesThisMachine else {
            return String(format: String(localized: "这份结果来自 %@,你这台是 %@ —— 传感器编号逐机型不同,用不了"),
                          c.model, Calibration.thisModel)
        }
        try? FileManager.default.createDirectory(
            at: importedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do { try d.write(to: importedURL, options: .atomic) }
        catch { return String(format: String(localized: "保存失败:%@"), error.localizedDescription) }
        return nil
    }

    func family(_ prefix: String) -> Family? { families.first { $0.prefix == prefix } }

    /// One line for a family, or nil when this run says nothing about it.
    func note(_ prefix: String) -> String? {
        guard let f = family(prefix) else { return nil }
        if gpu_phase {
            return String(format: String(localized: "标定 CPU %+.1f°  GPU %+.1f°"), f.cpu, f.gpu)
        }
        return String(format: String(localized: "标定 CPU %+.1f°"), f.cpu)
    }
}

enum SensorCatalog {
    private static let lock = NSLock()
    /// Key names only, so a refresh never repeats the ~2100-key enumeration.
    private static var families: [String: [String]] = [:]

    /// Full enumeration. ~0.5 s — callers must be off the main thread.
    static func scan() -> [SensorFamily] {
        lock.lock(); defer { lock.unlock() }
        // Gate on `families`, not on the last result: a sweep where every
        // reading happened to fall outside 1–125 °C would otherwise force the
        // whole 2100-key enumeration again on the next call.
        if !families.isEmpty { return refreshLocked() }
        guard SMC.open() else { return [] }

        var found: [String: [String]] = [:]
        for k in SMC.allKeys() {
            // Temperature keys begin with T by SMC convention on every Mac.
            // Without this the scan also reads ~1950 power, voltage and current
            // keys and then discards them — the same mistake the sampler made,
            // measured at 479 ms versus 8.6 ms.
            guard k.hasPrefix("T"), k.count == 4 else { continue }
            guard let v = SMC.float(k), v > 1, v < 125 else { continue }
            found[String(k.prefix(3)), default: []].append(k)
        }
        families = found.mapValues { $0.sorted() }
        return refreshLocked()
    }

    /// Re-reads the already-known keys. ~35 ms — also off the main thread.
    static func refresh() -> [SensorFamily] {
        lock.lock(); defer { lock.unlock() }
        return families.isEmpty ? [] : refreshLocked()
    }

    private static func refreshLocked() -> [SensorFamily] {
        var out: [SensorFamily] = []
        for (prefix, keys) in families {
            var values: [String: Double] = [:]
            var vals: [Double] = []
            for k in keys {
                guard let v = SMC.float(k) else { continue }
                let d = Double(v)
                if d > 1, d < 125 { values[k] = d; vals.append(d) }
            }
            guard !vals.isEmpty else { continue }
            vals.sort()
            let n = vals.count
            let mid = n % 2 == 1 ? vals[n / 2] : (vals[n / 2 - 1] + vals[n / 2]) / 2
            out.append(SensorFamily(prefix: prefix, keys: keys,
                                    median: mid, hottest: vals[n - 1], values: values))
        }
        // Hottest first: on a machine whose FourCCs are unknown, the die is the
        // family that moves and runs hot, so this puts the answer at the top.
        out.sort { $0.median > $1.median }
        return out
    }
}

/// The fans themselves, read straight from the SMC rather than from the last
/// snapshot on disk. The settings pane needs a fan's RANGE to draw a speed
/// slider at all, and it must be right the first time the window opens —
/// before any sample has been written.
struct FanHardware: Identifiable, Equatable {
    /// Position in the daemon's compacted list — `discover_fans` writes
    /// `g_fan[g_nfan]` and increments, so a skipped fan shifts every later one
    /// DOWN. This is the index `fan_conf(c, i)` uses, and therefore the index
    /// a `"fans"` entry addresses. Getting this wrong writes a per-fan setting
    /// to a fan that does not exist, silently.
    let index: Int
    /// The SMC's own fan number, which is what the F<i>Ac / F<i>Tg / F<i>Md key
    /// names are built from. The two differ exactly when a fan is skipped.
    let smcIndex: Int
    /// Not `let`: the fans pane narrows these to the range every fan it covers
    /// can satisfy. See `FansView.aggregate`.
    var min: Double
    var max: Double
    var actual: Double
    var target: Double
    var manual: Bool
    var id: Int { index }

    var pct: Double {
        guard max > min else { return 0 }
        return Swift.min(100, Swift.max(0, (actual - min) / (max - min) * 100))
    }

    /// Ranges never change, so they are read once. `nil` until a read SUCCEEDS:
    /// caching an empty result left 没有找到可控风扇 on screen for the rest of
    /// the app's life, with a 2 s timer that could never recover it.
    private static var ranges: [(smc: Int, min: Double, max: Double)]?

    /// Mirrors `discover_fans` in fanctl.m, including its `fan_probe_keys`
    /// type check. A fan the daemon skips must be skipped here too, or the two
    /// disagree about how many fans there are and every `fans[i]` the app
    /// writes addresses a different fan than the daemon reads.
    static func list() -> [FanHardware] {
        guard SMC.open() else { return [] }
        if ranges == nil {
            var r: [(smc: Int, min: Double, max: Double)] = []
            let n = Swift.min(Int(SMC.uint8("FNum") ?? 0), 8)   // MAX_FANS
            for i in 0..<n {
                guard let mn = SMC.float("F\(i)Mn"), let mx = SMC.float("F\(i)Mx"),
                      mn.isFinite, mx.isFinite, mn >= 0, mx > mn else { continue }
                // Type AND size, matching smc_check_key: a "ui8 " key reporting
                // 2 bytes is skipped by the daemon, which would shift every
                // later fan's index by one relative to this list.
                guard let md = SMC.read("F\(i)Md"), md.type == "ui8 ", md.data.count == 1,
                      let tg = SMC.read("F\(i)Tg"), tg.type == "flt ", tg.data.count == 4
                else { continue }
                r.append((i, Double(mn), Double(mx)))
            }
            if !r.isEmpty { ranges = r }
        }
        return (ranges ?? []).enumerated().map { compacted, r in
            FanHardware(index: compacted, smcIndex: r.smc, min: r.min, max: r.max,
                        actual: Double(SMC.float("F\(r.smc)Ac") ?? 0),
                        target: Double(SMC.float("F\(r.smc)Tg") ?? 0),
                        manual: SMC.uint8("F\(r.smc)Md") == 1)
        }
    }
}
