// Shared between the menu bar app (which samples) and the widget (which displays).
import Foundation

/// What macOS does unaided, MEASURED ON THIS MACHINE. Every "is this better than
/// not installing anything" judgement in the UI is made against this line.
///
/// This was three literals — 2310 rpm, a 1200-5779 range, 24.2% — taken from one
/// MacBookPro18,3 and compiled into the daemon, this file, the widget and
/// advisor.py. On that machine they are right; on any other they are not
/// approximately right, they are confidently wrong, and they were drawn as a
/// labelled reference line on the one chart that answers "is this worth
/// installing". The daemon now observes macOS continuously — its normal idle
/// state is "released", so running IS the measurement — and publishes the result
/// per fan. Nothing here is a constant any more, and where there is no
/// measurement yet the honest output is nothing at all, not a plausible number.
///
/// It lives here rather than next to FanConfig because the widget target
/// compiles only `Widget` + `Model.swift` (project.yml) and draws the marker too.
enum Stock {
    /// The share of a fan's own range that macOS was observed holding it at, or
    /// nil where the daemon has not gathered enough evidence to say. Callers
    /// MUST treat nil as "draw nothing" rather than substituting a default —
    /// that substitution is the entire defect this replaces.
    static func dutyPct(_ snap: Snapshot, fan i: Int) -> Double? {
        guard i >= 0, i < snap.stockPct.count else { return nil }
        let p = snap.stockPct[i]
        return p >= 0 ? p : nil
    }

    /// The same figure as an rpm, as MEASURED — never reconstructed from the
    /// percentage, which would turn a stopped fan into its reported minimum.
    static func rpm(_ snap: Snapshot, fan i: Int) -> Double? {
        guard dutyPct(snap, fan: i) != nil,
              i >= 0, i < snap.stockRpm.count else { return nil }
        let r = snap.stockRpm[i]
        return r >= 0 ? r : nil
    }
}

/// The non-SMC half of a system panel. Collected by SysSampler (App/SysStats.swift);
/// declared here because this is the file the widget target compiles too.
struct SysStats: Codable {
    var cpuUser: Double = 0
    var cpuSystem: Double = 0
    var cpuIdle: Double = 100
    /// Bytes.
    var memUsed: Double = 0
    var memTotal: Double = 0
    var diskFree: Double = 0
    var diskTotal: Double = 0
    var diskName: String = ""
    /// Bytes per second.
    var diskRead: Double = 0
    var diskWrite: Double = 0
    var netDown: Double = 0
    var netUp: Double = 0
    var netIP: String = ""

    // --- the detail widget's extras ---
    /// Busy percent per core. macOS reports 8 on this M1 Pro, not the 8P+2E the
    /// spec sheet lists — host_processor_info exposes what it exposes.
    var cores: [Double] = []
    var load: [Double] = []              // 1 / 5 / 15 minute
    /// Swap, which is the memory signal worth alarming on. The used PERCENTAGE
    /// is not: macOS keeps memory full by design and 84% is an ordinary Tuesday,
    /// so colouring that red cries wolf. Measured here at the same moment: 84%
    /// used, and 7.2 GB of 8.6 GB swap in use — the second number is the one
    /// that means the machine is struggling, and it was not on the panel at all.
    var swapUsed: Double = 0
    var swapTotal: Double = 0
    /// Highest-CPU processes VISIBLE TO US. See SysSampler.topProcesses.
    var topProcs: [ProcRow] = []
    var uptime: Double = 0
    var machine: String = ""             // "Apple M1 Pro"
    var osVersion: String = ""
}
extension SysStats {
    enum K: String, CodingKey { case cpuUser, cpuSystem, cpuIdle, memUsed, memTotal, diskFree, diskTotal, diskName, diskRead, diskWrite, netDown, netUp, netIP, cores, load, swapUsed, swapTotal, topProcs, uptime, machine, osVersion }
    init(from decoder: Decoder) throws {
        let d = Lenient(c: try decoder.container(keyedBy: K.self))
        cpuUser = d.get(.cpuUser, 0)
        cpuSystem = d.get(.cpuSystem, 0)
        cpuIdle = d.get(.cpuIdle, 100)
        memUsed = d.get(.memUsed, 0)
        memTotal = d.get(.memTotal, 0)
        diskFree = d.get(.diskFree, 0)
        diskTotal = d.get(.diskTotal, 0)
        diskName = d.get(.diskName, "")
        diskRead = d.get(.diskRead, 0)
        diskWrite = d.get(.diskWrite, 0)
        netDown = d.get(.netDown, 0)
        netUp = d.get(.netUp, 0)
        netIP = d.get(.netIP, "")
        cores = d.get(.cores, [Double]())
        load = d.get(.load, [Double]())
        swapUsed = d.get(.swapUsed, 0)
        swapTotal = d.get(.swapTotal, 0)
        topProcs = d.get(.topProcs, [ProcRow]())
        uptime = d.get(.uptime, 0)
        machine = d.get(.machine, "")
        osVersion = d.get(.osVersion, "")
    }
}


/// What the machine is ACTUALLY doing, derived from a `Snapshot` — i.e. from
/// measurements — rather than from the config being edited.
///
/// This distinction is the whole point. The settings window only ever displayed
/// `SettingsView.cfg`, which is an unapplied DRAFT, so two panes could describe
/// two different things at the same moment and neither had to be true: with
/// 全速模式 on, the curve pane said 全速模式开启中 while the fans pane said
/// 曲线 / 按所选传感器的温度调速 next to a live temperature implying it was in
/// effect. Five mechanisms can decide a fan's speed — 全速模式, 预冷, the
/// per-fan mode, the rule engine, and the daemon's own floors — and the
/// precedence existed only inside control_step().
///
/// Declared here because both targets compile this file, so the window and the
/// widget cannot drift apart. The order of the tests below is load-bearing and
/// has already been corrected once: 强制满转 is checked OUTSIDE the curve test,
/// because the daemon applies force_max_above_c in constant mode too.
struct ControlStatus {
    enum Kind { case refused, released, alwaysMax, forcedMax, constant, belowCurve, curve }
    var kind: Kind
    /// One line, always true of the machine right now.
    var headline: String
    /// Why, or what it means. nil when the headline says everything.
    var detail: String?
    /// A temporary hold in force. Kept SEPARATE from the ladder rather than
    /// folded into it: a precool is a FLOOR, so the curve is still in effect
    /// and both statements are true at once. Replacing the curve line with
    /// "临时提速" would be the same overstatement in the other direction.
    var hold: String?
    /// An override is masking whatever the curve says.
    var overriding: Bool { kind == .alwaysMax || kind == .forcedMax }
    /// Nothing is being commanded — macOS owns the fans.
    var released: Bool { kind == .released }

    static func of(_ snap: Snapshot) -> ControlStatus {
        var s = ladder(snap)
        if let until = snap.precoolUntil, until > Date() {
            let mins = Int((until.timeIntervalSinceNow / 60).rounded(.up))
            let pct = snap.precoolPct.map { String(format: "%.0f%%", $0) } ?? ""
            s.hold = String(format: String(localized: "临时提速 %@ · 还有 %lld 分钟"), pct, mins)
        }
        return s
    }

    private static func ladder(_ snap: Snapshot) -> ControlStatus {
        // BEFORE everything, including the released test. When the firmware
        // refuses to hand the fans over, "未接管" is true but useless — it reads
        // as a setting, and the profile pane goes on showing the profile that
        // was picked. Seen on an M4: mode 3, result 0x82. Say what happened.
        if snap.armRefused != 0 {
            let hex = String(format: "0x%02x", snap.armRefused)
            return ControlStatus(
                kind: .refused,
                headline: String(localized: "接管失败 · 固件拒绝了控制权"),
                // The MODE is the diagnosis; the result byte is just the
                // symptom. Someone reading "0x82" learns nothing; someone
                // reading "系统模式(3)" can search for it and find the answer.
                detail: snap.armMode == 3
                    ? String(format: String(localized: "这台 Mac 的固件把风扇锁在系统模式(mode 3,%@),不接受手动控制。风扇仍由 macOS 管,不会因此变热。"), hex)
                    : String(format: String(localized: "SMC 拒绝了写入(%@,当前模式 %lld)。风扇仍由 macOS 管。"), hex, snap.armMode),
                hold: nil)
        }

        let rpm = snap.fans.map { $0.stopped ? String(localized: "停转") : String(format: "%.0f", $0.actual) }
                           .joined(separator: " / ")
        // A FORMAT, not a bare prefix. Chinese needs no separator here and
        // English does, and the tempting fix — translating 风扇1 as "Fan 1 "
        // with a trailing space — puts the correctness of three headlines in a
        // character that is invisible in the .strings file, invisible in review,
        // and deleted by any editor that trims trailing whitespace. Its loss
        // renders "Fan 1Force max" and no test would catch it. Two independent
        // translators reached for exactly that fix, which is how sure a trap it
        // is. Here the separator lives between two visible tokens instead.
        let who = { (s: String) -> String in
            snap.perFan ? String(format: String(localized: "风扇1%@"), s) : s
        }

        // FIRST, and on the measurement rather than on any config field. This
        // one boolean covers standby, an expired precool, mode:"off", and a fan
        // released because its sensors matched nothing — none of which the
        // config can tell you about.
        guard snap.fans.contains(where: { $0.manual }) else {
            // Say WHY when the daemon has told us. A standby is a deliberate
            // hand-back with an end time; "未接管" alone reads like a fault.
            if let until = snap.standbyUntil, until > Date() {
                let mins = Int((until.timeIntervalSinceNow / 60).rounded(.up))
                return ControlStatus(kind: .released,
                                     headline: String(format: String(localized: "已交还给 macOS · 还有 %lld 分钟"), mins),
                                     detail: String(format: String(localized: "期间 fanctl 不介入,转速由 macOS 决定 · %@ rpm"), rpm))
            }
            return ControlStatus(kind: .released,
                                 headline: String(localized: "未接管 · 风扇完全由 macOS 决定"),
                                 detail: snap.fans.isEmpty ? nil
                                     : String(format: String(localized: "当前 %@ rpm"), rpm))
        }
        if snap.alwaysMax {
            return ControlStatus(kind: .alwaysMax,
                                 headline: String(localized: "全速模式 · 所有风扇被无条件命令到最高"),
                                 detail: String(format: String(localized: "%@ rpm — 曲线与每风扇模式都不参与"), rpm))
        }
        if let fm = snap.forceMax, let h = snap.hottest, h >= fm {
            return ControlStatus(kind: .forcedMax,
                                 headline: who(String(format: String(localized: "强制满转 · 最热 %@° 已到 %@°"),
                                                      fmt(h), fmt(fm))),
                                 detail: String(format: String(localized: "%@ rpm — 超过这个温度就忽略曲线"), rpm))
        }
        if snap.curveLow == nil, let h = snap.hottest {
            // No curve published means fan 1 is not following one.
            return ControlStatus(kind: .constant,
                                 headline: String(localized: "定速 · 不随温度变化"),
                                 detail: String(format: String(localized: "%@ rpm · 最热 %@°"), rpm, fmt(h)))
        }
        if let lo = snap.curveLow, let hi = snap.curveHigh, let h = snap.hottest {
            if h < lo {
                return ControlStatus(kind: .belowCurve,
                                     headline: who(String(format: String(localized: "低于曲线起点 %@° · 风扇已交还系统"),
                                                          fmt(lo))),
                                     detail: String(format: String(localized: "最热 %@° · %@ rpm"), fmt(h), rpm))
            }
            return ControlStatus(kind: .curve,
                                 headline: who(String(format: String(localized: "曲线控制 %@–%@°"),
                                                      fmt(lo), fmt(hi))),
                                 detail: String(format: String(localized: "最热 %@° · %@ rpm"), fmt(h), rpm))
        }
        return ControlStatus(kind: .curve, headline: String(localized: "接管中"), detail: "\(rpm) rpm")
    }

    private static func fmt(_ v: Double) -> String { String(format: "%.0f", v) }
}

/// Decoding that tolerates a file written by an older build.
///
/// Swift's synthesized `init(from:)` calls `decode`, NOT the property default,
/// so ONE new non-Optional field makes every previous status.json fail to decode
/// outright. Measured: `Shared.read()` then returns nil, `history.seed()`
/// no-ops, and the hour of temperature trend that seed() exists to carry across
/// a restart is silently dropped — on every deploy that adds a field. Invisible
/// except as a blank chart.
///
/// Conforming types decode each added key with `d.get(...)`, which falls back to
/// the value the struct was built with.
struct Lenient<K: CodingKey> {
    let c: KeyedDecodingContainer<K>
    /// `try?` flattens the double optional, so a missing key, an explicit null
    /// and a wrong type all arrive here as one nil — which is exactly the three
    /// cases that must fall back.
    func get<T: Decodable>(_ k: K, _ fallback: T) -> T {
        (try? c.decodeIfPresent(T.self, forKey: k)) ?? fallback
    }
}

struct ProcRow: Codable, Identifiable {
    var name: String
    /// Percent of ONE core, the same convention Activity Monitor uses: a
    /// process with several busy threads legitimately exceeds 100.
    var cpu: Double
    /// Bytes, from ri_phys_footprint — the field Activity Monitor labels 内存.
    /// It came free: the same rusage call that gives the CPU ticks carries it.
    /// Only meaningful when `count == 1`; see the widget for why.
    var mem: Double = 0
    /// How many processes share this name.
    var count: Int = 1
    var id: String { name }

    enum K: String, CodingKey { case name, cpu, mem, count }
    init(name: String, cpu: Double, mem: Double = 0, count: Int = 1) {
        self.name = name; self.cpu = cpu; self.mem = mem; self.count = count
    }
    init(from decoder: Decoder) throws {
        let d = Lenient(c: try decoder.container(keyedBy: K.self))
        name = d.get(.name, "")
        cpu = d.get(.cpu, 0)
        mem = d.get(.mem, 0)
        count = d.get(.count, 1)
    }
}

struct FanState: Codable {
    var actual: Double
    var target: Double
    var min: Double
    var max: Double
    var manual: Bool

    /// Percent of the fan's own range, clamped at both ends: macOS parks these
    /// fans below their reported minimum when idle, and they overshoot the
    /// reported maximum under load, so the raw ratio yields both -26% and 101%.
    var pct: Double {
        guard max > min else { return 0 }
        return Swift.min(100, Swift.max(0, (actual - min) / (max - min) * 100))
    }
    var stopped: Bool { actual < 1 }
}

struct Snapshot: Codable {
    var cpu: Double?
    var gpu: Double?
    var hottest: Double?
    var hottestKey: String
    var fans: [FanState]
    var date: Date = Date()
    /// One value per minute, oldest first, up to the last hour. Each is the PEAK
    /// of that minute: the widget refreshes every few minutes, so an average
    /// would hide exactly the excursions worth seeing.
    var history: [Double] = []
    var historyCPU: [Double] = []
    var historyGPU: [Double] = []
    /// A summary of the config actually in force, resolved for fan 0.
    /// `curveLow`/`curveHigh`/`forceMax` are drawn by StatusCard; `minDuty` is
    /// not drawn anywhere — it is kept because `materiallyDiffers` needs it to
    /// notice a floor change, which does alter what the fans do. A FansCard
    /// block that showed all four was tried and removed: three extra rows push
    /// the large layout past 345pt and the panel clips its own title.
    var curveLow: Double? = nil
    var curveHigh: Double? = nil
    var minDuty: Double? = nil
    var forceMax: Double? = nil
    /// True when the fans are configured separately, so the curve numbers above
    /// describe fan 0 rather than the machine.
    var perFan: Bool = false
    /// A temporary hold the daemon is honouring, read from its world-readable
    /// mirror (/var/run/fanctl.status). Published into the snapshot so the
    /// widget gets it through the existing channel rather than needing file
    /// access of its own.
    ///
    /// Without these the status line said 曲线控制 while the fans were pinned
    /// at a precool floor, and the menu's 全速模式 checkbox reported itself on
    /// during a standby that made it do nothing.
    var precoolUntil: Date? = nil
    var precoolPct: Double? = nil
    var standbyUntil: Date? = nil
    /// What macOS itself was observed holding each fan at, as a share of that
    /// fan's own range; -1 where the daemon has not measured enough yet. Indexed
    /// like `fans`. Published by the daemon rather than derived here: the widget
    /// is sandboxed and cannot read /etc, and the lookup needs the temperature
    /// that only exists inside the control loop.
    var stockPct: [Double] = []
    /// The same figure in rpm, as measured. Kept separate rather than derived:
    /// 0% of a 1200-5779 fan is 1200 rpm by arithmetic and 0 rpm in fact —
    /// macOS parks these below their own reported minimum — so deriving it
    /// would print "原厂 ~1200 rpm" beside a fan that is standing still.
    var stockRpm: [Double] = []
    /// Non-zero when the firmware refused to hand the fans over. This is the one
    /// state in which every other line on the panel would be describing a plan
    /// rather than the machine.
    var armRefused: Int = 0
    /// The mode the firmware is holding instead. 3 means "system", i.e. the
    /// fans are not available to anything but the firmware.
    var armMode: Int = 0
    /// 全速模式. Published rather than inferred: the mode is expressed as a flat
    /// 100% curve `[[40,100],[120,100]]`, so a panel reading `curveLow/High`
    /// announced "曲线控制中 40–120°C" — describing an unconditional maximum as
    /// a temperature band, and it would have said "低于曲线起点(40°C)" on a
    /// cold machine that was in fact at full speed.
    var alwaysMax: Bool = false
    /// macOS's own thermal-pressure verdict. This is the signal the system uses
    /// to decide whether to throttle, so it answers the question the fan curve
    /// exists to affect — and unlike CPU frequency it needs no privileges.
    /// nominal / fair / serious / critical
    var thermalState: String = "unknown"
    /// Fraction of the last hour spent above nominal. One instantaneous reading
    /// says little; the share of time under pressure is the number that matters.
    var pressureShare: Double = 0
    /// Battery. TB0T/TB1T/TB2T read ~32C while the die is in the 80s, which is
    /// unmistakably a cell rather than silicon — unlike the 148 other unlabelled
    /// T* keys, this one can be identified with confidence.
    var batteryTemp: Double? = nil
    var batteryCycles: Int? = nil
    var batteryHealth: Int? = nil
    /// Charge, 0-100. Distinct from `batteryHealth`, and the one a reader means
    /// by "the battery percentage": the panel showed health as a bare 100% next
    /// to a power icon while the battery was actually at 80%.
    var batteryCharge: Int? = nil
    var batteryCharging: Bool = false
    var onBattery: Bool = false
    /// Internal SSD, via the NVMe SMART user client — a labelled source, unlike
    /// the unnamed T* SMC keys. Sampled every ~30s: it moves slowly and each
    /// read opens an IOKit plugin interface.
    var driveTemp: Double? = nil
    var drivePercentUsed: Int? = nil
    var driveTBW: Double? = nil          // terabytes written
    var drivePowerOnHours: Int? = nil
    var driveMediaErrors: Int? = nil
    var driveCriticalWarning: Int? = nil
    /// PSTR is system total power and PSVR tracks the SoC rail — the pairing was
    /// confirmed against the Apple Silicon SMC power driver in the Linux kernel.
    /// Logged because a thermal record without power cannot distinguish "cooler
    /// because idle" from "cooler because the fans are working".
    var systemW: Double? = nil
    var socW: Double? = nil
    /// CPU load, memory, disk and network — see SysStats.swift.
    var sys: SysStats? = nil
    /// PDTR is what the adapter is delivering. Not shown anywhere — it is here so
    /// fanpower.py can read every rail it needs from this file. Without it that
    /// experiment depended on a separate compiled SMC reader living in /tmp whose
    /// source was not in this repository, which made it unreproducible from a
    /// clean checkout and was a sixth copy of the SMC client besides.
    var adapterW: Double? = nil
}
extension Snapshot {
    enum K: String, CodingKey { case cpu, gpu, hottest, hottestKey, fans, date, history, historyCPU, historyGPU, curveLow, curveHigh, minDuty, forceMax, perFan, alwaysMax,
        precoolUntil, precoolPct, standbyUntil, stockPct, stockRpm, armRefused, armMode, thermalState, pressureShare, batteryTemp, batteryCycles, batteryHealth, batteryCharge, batteryCharging, onBattery, driveTemp, drivePercentUsed, driveTBW, drivePowerOnHours, driveMediaErrors, driveCriticalWarning, systemW, socW, sys, adapterW }
    /// See `Lenient`. Every key falls back to the value a fresh Snapshot has, so
    /// a status.json from an older build still decodes instead of taking the
    /// whole file down with it.
    init(from decoder: Decoder) throws {
        let d = Lenient(c: try decoder.container(keyedBy: K.self))
        cpu = d.get(.cpu, nil)
        gpu = d.get(.gpu, nil)
        hottest = d.get(.hottest, nil)
        hottestKey = d.get(.hottestKey, "")
        fans = d.get(.fans, [FanState]())
        date = d.get(.date, Date())
        history = d.get(.history, [])
        historyCPU = d.get(.historyCPU, [])
        historyGPU = d.get(.historyGPU, [])
        curveLow = d.get(.curveLow, nil)
        curveHigh = d.get(.curveHigh, nil)
        minDuty = d.get(.minDuty, nil)
        forceMax = d.get(.forceMax, nil)
        perFan = d.get(.perFan, false)
        alwaysMax = d.get(.alwaysMax, false)
        precoolUntil = d.get(.precoolUntil, nil as Date?)
        precoolPct = d.get(.precoolPct, nil as Double?)
        standbyUntil = d.get(.standbyUntil, nil as Date?)
        // Both of these were added to the struct and NOT to this list, which is
        // the one place that silently costs nothing at compile time: the encoder
        // is synthesised from the stored properties and wrote them fine, so the
        // JSON on disk was correct and every reader — window, widget, renderer —
        // decoded them as empty and drew no reference line at all.
        stockPct = d.get(.stockPct, [Double]())
        stockRpm = d.get(.stockRpm, [Double]())
        armRefused = d.get(.armRefused, 0)
        armMode = d.get(.armMode, 0)
        thermalState = d.get(.thermalState, "unknown")
        pressureShare = d.get(.pressureShare, 0)
        batteryTemp = d.get(.batteryTemp, nil)
        batteryCycles = d.get(.batteryCycles, nil)
        batteryHealth = d.get(.batteryHealth, nil)
        batteryCharge = d.get(.batteryCharge, nil)
        batteryCharging = d.get(.batteryCharging, false)
        onBattery = d.get(.onBattery, false)
        driveTemp = d.get(.driveTemp, nil)
        drivePercentUsed = d.get(.drivePercentUsed, nil)
        driveTBW = d.get(.driveTBW, nil)
        drivePowerOnHours = d.get(.drivePowerOnHours, nil)
        driveMediaErrors = d.get(.driveMediaErrors, nil)
        driveCriticalWarning = d.get(.driveCriticalWarning, nil)
        systemW = d.get(.systemW, nil)
        socW = d.get(.socW, nil)
        sys = d.get(.sys, nil)
        adapterW = d.get(.adapterW, nil)
    }
}


/// Collapses the 2-second sample stream into the per-minute peaks the widget draws.
struct History {
    private var minutes: [Double] = []
    private var currentPeak: Double = 0
    private var currentMinute: Int = -1
    private let keep = 60

    /// Restores the series across a restart. Without this every redeploy — and
    /// every login — shows the widget a blank trend for the first minutes.
    mutating func seed(_ values: [Double]) {
        guard minutes.isEmpty, !values.isEmpty else { return }
        minutes = Array(values.suffix(keep))
    }

    mutating func add(_ value: Double, at date: Date = Date()) {
        let minute = Int(date.timeIntervalSince1970 / 60)
        if minute != currentMinute {
            if currentMinute >= 0 {
                minutes.append(currentPeak)
                if minutes.count > keep { minutes.removeFirst(minutes.count - keep) }
            }
            currentMinute = minute
            currentPeak = value
        } else {
            currentPeak = Swift.max(currentPeak, value)
        }
    }

    /// Includes the minute in progress, so a freshly started app is not blank.
    var values: [Double] { currentMinute >= 0 ? minutes + [currentPeak] : minutes }
}

/// Where the widget looks for data. A widget extension may be sandboxed and
/// unable to open AppleSMCKeysEndpoint itself, so the menu bar app — not
/// sandboxed, and sampling every 2s anyway — publishes what it already has.
enum Shared {
    static let widgetBundleID = "local.fanbar.widget"
    private static let relative = "Library/Application Support/FanBar/status.json"

    /// The widget's `kind`. Declared by the extension, named by the app when it
    /// pushes a reload — so it lives here, in the file both targets compile,
    /// rather than as the same literal in two places.
    static let widgetKind = "local.fanbar.widget.v2"
    /// The detail widget. A distinct kind is what makes it a separate entry
    /// in the gallery rather than a second size of the same one.
    static let detailWidgetKind = "local.fanbar.detail.v1"

    /// Inside the widget's sandbox, homeDirectoryForCurrentUser resolves to the
    /// extension's own container, so the same relative path lands in the right
    /// place on both sides. This is why no App Group is needed.
    static var readURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
    }

    /// The menu bar app is not sandboxed, so it must write into the widget's
    /// container explicitly — plus a plain copy under the real home directory,
    /// which is what a human or a shell script would look for.
    static var writeURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(relative),
            home.appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/\(relative)")
        ]
    }

    static func write(_ snap: Snapshot) {
        guard let data = try? JSONEncoder().encode(snap) else { return }
        for url in writeURLs {
            // 0700 explicitly, not the umask default. On a machine where the app
            // runs before the widget extension ever has, this call is what
            // CREATES the container directory; containermanagerd then adopts it
            // in place — measured: it adds its metadata and xattrs to the
            // existing directory rather than relocating it — but it does NOT
            // tighten the mode, leaving a real container at 0755 where every
            // other one on the system is 0700. Temperatures and fan speeds are
            // not secrets, but they are this user's, and readable by every other
            // account on the machine is not where they should land by accident.
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? data.write(to: url, options: .atomic)   // never observe a partial file
        }
    }

    static func read() -> Snapshot? {
        guard let d = try? Data(contentsOf: readURL) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: d)
    }
}


extension Snapshot {
    /// Whether anything a viewer could SEE has changed. Thresholds are set at
    /// roughly the display's own resolution: the widget prints temperature to
    /// the degree and rpm to the hundred, so smaller movements would wake the
    /// extension to redraw an identical panel.
    ///
    /// A nil `previous` means nothing has been pushed yet, which is always
    /// material.
    /// Fields whose change the widget can SHOW. The config summary is drawn by
    /// StatusCard and by FansCard, and it moves only when the config file
    /// changes — so comparing it costs at most one extra reload per 应用, and
    /// omitting it left the panel quoting the previous profile's curve on an
    /// idle machine until the 300s timeline fallback.
    private static func configSummary(_ s: Snapshot) -> [Double?] {
        [s.curveLow, s.curveHigh, s.minDuty, s.forceMax,
         s.perFan ? 1 : 0, s.alwaysMax ? 1 : 0]
    }

    static func materiallyDiffers(_ s: Snapshot, _ previous: Snapshot?) -> Bool {
        guard let p = previous else { return true }
        if configSummary(s) != configSummary(p) { return true }
        if s.thermalState != p.thermalState { return true }
        // Control changing hands is the single most important thing the panel
        // says, so it is reported regardless of how little the numbers moved.
        // Comparing the [Bool] arrays also covers a change in fan count.
        if s.fans.map(\.manual) != p.fans.map(\.manual) { return true }
        // cpu and gpu, not just hottest. `hottest` tracks a Tp0* key on this
        // machine, so a GPU-bound job can take the GPU from 45C to 75C with
        // hottest, the fans and the thermal state all flat — and the chart's
        // whole orange series, the largest thing on the panel, would sit stale.
        for (a, b) in [(s.hottest, p.hottest), (s.cpu, p.cpu), (s.gpu, p.gpu)]
        where abs((a ?? 0) - (b ?? 0)) >= 1.0 { return true }
        for (a, b) in zip(s.fans, p.fans) where abs(a.actual - b.actual) >= 100 { return true }

        // The detail widget's entire content lives in `sys`, and none of it was
        // considered here. Worst case traced: rclone at 99% CPU and 116 MB/s
        // with the die parked and the fans stopped — every thermal figure inside
        // its threshold, so no push, so that panel showed a five-minute-old
        // per-core chart and process list while the machine was flat out.
        guard let a = s.sys, let b = p.sys else { return s.sys != nil || p.sys != nil }
        if abs((100 - a.cpuIdle) - (100 - b.cpuIdle)) >= 5 { return true }
        if b.memTotal > 0, abs(a.memUsed - b.memUsed) / b.memTotal >= 0.01 { return true }
        if abs(a.swapUsed - b.swapUsed) >= 200_000_000 { return true }
        // Who is at the top matters more than by how much.
        if a.topProcs.map(\.name) != b.topProcs.map(\.name) { return true }
        // Rates: an order of magnitude, not a fixed delta, because these span
        // KB/s to hundreds of MB/s.
        for (x, y) in [(a.netDown, b.netDown), (a.netUp, b.netUp),
                       (a.diskRead, b.diskRead), (a.diskWrite, b.diskWrite)]
        where abs(x - y) >= Swift.max(1e5, 0.5 * Swift.max(x, y)) { return true }
        return false
    }
}


/// Temperature → colour, in the file both targets compile. The widget had its
/// own copy because FanWidgetView's Palette is private; two tables of the same
/// thresholds is one edit away from disagreeing about what "hot" looks like.
enum Heat {
    static func tint(_ c: Double) -> (r: Double, g: Double, b: Double)? {
        switch c {
        case ..<75:  return nil                      // caller uses .secondary
        case ..<86:  return (0.05, 0.64, 0.05)
        case ..<94:  return (0.93, 0.63, 0.00)
        default:     return (0.89, 0.29, 0.28)
        }
    }
}

/// macOS's own throttling verdict, as a vocabulary rather than four scattered
/// dictionaries. `ProcessInfo.thermalState` is the source; `Sampler` stores its
/// raw name so the value survives into the log and the widget's JSON.
///
/// The two predicates are deliberately different and both are used:
/// `isPressured` is "above nominal", for counting how much of an hour was
/// unhappy; `isSevere` is the narrower pair worth interrupting someone over.
/// They used to be written five ways across four files, and one of them
/// (advisor.py) already disagreed about whether "" counts.
enum Pressure {
    /// Short form for a dense row. `long` adds 受限 for the badge, which stands
    /// alone with no "热压力" label in front of it.
    static func short(_ s: String) -> String {
        // Looked up explicitly: these reach the screen as a String (a card row,
        // an alert body), never through Text's LocalizedStringKey initialiser,
        // so a table value does not localise on its own. An unrecognised state
        // is the daemon's raw name and must NOT be translated.
        guard let zh = ["nominal": "正常", "fair": "轻度",
                        "serious": "受限", "critical": "严重"][s] else { return s }
        return String(localized: String.LocalizationValue(zh))
    }
    static func long(_ s: String) -> String {
        guard let zh = ["fair": "轻度受限", "serious": "受限",
                        "critical": "严重受限"][s] else { return s }
        return String(localized: String.LocalizationValue(zh))
    }
    /// Above nominal. "" and "unknown" are absences of a reading, not verdicts.
    static func isPressured(_ s: String) -> Bool {
        !["nominal", "unknown", ""].contains(s)
    }
    /// Worth a notification. Narrower than `isPressured` on purpose: "fair" is
    /// routine under load and alerting on it would train the user to ignore it.
    static func isSevere(_ s: String) -> Bool {
        s == "serious" || s == "critical"
    }
}

/// The history log's column order — the one place it is written down.
///
/// The header line and every reader's column index both derive from this, so a
/// column cannot be inserted here and forgotten somewhere else. Before, the
/// order lived in three places and `Sessions` read it by bare subscript
/// (`$0[4]` for fan0) while advisor.py read it by name: inserting a column
/// would have left the menu quietly reporting a different field's numbers, with
/// no error and a header that no longer described its own rows.
enum HistoryColumn: String, CaseIterable {
    case time, hottest, cpu, gpu, fan0, fan1, duty0, manual, pressure
    case driveC, batteryC, systemW, socW

    private static let order =
        Dictionary(uniqueKeysWithValues: allCases.enumerated().map { ($1, $0) })
    /// Position in a logged row. Total, because `self` is always in `allCases`.
    var idx: Int { HistoryColumn.order[self]! }

    static let header = allCases.map(\.rawValue).joined(separator: ",") + "\n"
}

/// Appends one row every LOG_INTERVAL to a CSV, so a training run that finished
/// overnight can still be looked at. The in-memory trend only covers an hour and
/// is lost on restart; this is the record that survives.
///
/// Rotation is by size, not by age: a fixed retention window would silently drop
/// exactly the long run someone wants to inspect.
final class HistoryLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FanBar/history.csv")
    private static let maxBytes = 20 * 1024 * 1024      // ~2 months at 10s
    static let header = HistoryColumn.header

    private var last = Date.distantPast
    private let interval: TimeInterval = 10

    func record(_ s: Snapshot) {
        guard Date().timeIntervalSince(last) >= interval else { return }
        last = Date()

        let f = { (d: Double?) in d.map { String(format: "%.1f", $0) } ?? "" }
        let fan0 = s.fans.first, fan1 = s.fans.count > 1 ? s.fans[1] : nil
        // Keyed by column, not positional. A positional array plus an assert
        // would not have worked: deploy.sh only ever builds -configuration
        // Release, where Swift compiles assert out, so the guard would be armed
        // in no binary that runs. Keyed, adding a case without adding a value
        // blanks that one field instead of shifting every later column left —
        // which is the failure that reads as data rather than as an error.
        let v: [HistoryColumn: String] = [
            .time:     String(Int(Date().timeIntervalSince1970)),
            .hottest:  f(s.hottest),
            .cpu:      f(s.cpu),
            .gpu:      f(s.gpu),
            .fan0:     fan0.map { String(format: "%.0f", $0.actual) } ?? "",
            .fan1:     fan1.map { String(format: "%.0f", $0.actual) } ?? "",
            // The DRIVEN fan's duty and "is fanctl in charge", not fan 0's.
            // With fan 0 released (mode: off, or a sensor typo) every row said
            // manual=0 and quoted the speed of the fan macOS owns — so
            // advisor.py's `armed` filter found nothing for a session fanctl
            // controlled from end to end, and 高负载记录 quoted stock RPM.
            .duty0:    (s.fans.filter(\.manual).map(\.pct).max() ?? fan0?.pct)
                           .map { String(format: "%.0f", $0) } ?? "",
            .manual:   s.fans.contains(where: \.manual) ? "1" : "0",
            .pressure: s.thermalState,
            .driveC:   f(s.driveTemp),
            .batteryC: f(s.batteryTemp),
            .systemW:  f(s.systemW),
            .socW:     f(s.socW),
        ]
        let row = HistoryColumn.allCases.map { v[$0] ?? "" }.joined(separator: ",") + "\n"

        let fm = FileManager.default
        try? fm.createDirectory(at: HistoryLog.url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if !fm.fileExists(atPath: HistoryLog.url.path) {
            try? (HistoryLog.header + row).write(to: HistoryLog.url, atomically: true, encoding: .utf8)
            return
        }
        guard let h = try? FileHandle(forWritingTo: HistoryLog.url) else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        // try? form: the non-throwing FileHandle.write raises an uncatchable
        // ObjC exception on a full disk, which would take the app down.
        try? h.write(contentsOf: Data(row.utf8))
        if size > HistoryLog.maxBytes { rotate() }
    }

    /// Keeps the newer half rather than truncating to nothing, so rotation never
    /// costs more than it has to.
    ///
    /// Copies the second half as bytes. Reading the whole 20 MB into a String
    /// and splitting it into ~300k Substrings cost 366 ms on the main thread and
    /// tripled the app's footprint (+21 MB against a 15 MB baseline); seeking to
    /// the midpoint and copying the tail is 15.4 ms with no spike. Same result —
    /// this never inspected the discarded half.
    private func rotate() {
        guard let h = try? FileHandle(forReadingFrom: HistoryLog.url) else { return }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)
        try? h.seek(toOffset: UInt64(size / 2))
        guard let half = try? h.readToEnd() else { return }

        // Resume at the first whole row after the midpoint. No newline in the
        // second half means one enormous line — a partial write or a truncation
        // — which would otherwise make rotation a permanent no-op and let the
        // file grow without bound. Start over with just the header.
        guard let nl = half.firstIndex(of: UInt8(ascii: "\n")) else {
            try? HistoryLog.header.write(to: HistoryLog.url, atomically: true, encoding: .utf8)
            return
        }
        var kept = Data(HistoryLog.header.utf8)
        kept.append(contentsOf: half[half.index(after: nl)...])
        try? kept.write(to: HistoryLog.url, options: .atomic)
    }
}
