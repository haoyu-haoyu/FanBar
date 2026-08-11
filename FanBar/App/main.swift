// FanBar — live menu bar readout for temperature and fan state.
//
// Reads the SMC directly. Reads need no privileges; the control actions shell
// out to fanctl through the native macOS authorization dialog, so no password
// ever passes through this process.

import AppKit
import Foundation
import SwiftUI
import WidgetKit
import IOKit.ps

final class Sampler {
    private let sysStats = SysSampler()
    private var driveCache: FBDriveHealth?
    private var driveTick = 0
    private var cpuKeys: [String] = []
    private var gpuKeys: [String] = []
    /// Configured families that are neither Tp* nor Tg*. Folded into `hottest`
    /// but never labelled CPU or GPU.
    private var otherKeys: [String] = []


    init?() {
        guard SMC.open() else { return nil }
        // The families the DAEMON is steering by, not a hardcoded pair. Two
        // things went wrong with `Tp0`/`Tg0` baked in: on a Mac whose FourCCs
        // differ — the machine `calibrate` exists for — `cpuKeys` came back
        // empty and the menu bar reported "无法访问 SMC", a false diagnosis that
        // also killed the widget, history.csv, the alerts and the rule engine.
        // And once fans could follow different sensors, `hottest` still tracked
        // Tp0*, so a fan curved on the GPU alone had 强制满转 announced over a
        // CPU-bound build while the daemon had that fan released.
        discoverKeys()
        // FanHardware.list() mirrors discover_fans, including its probe-key
        // type check and its MAX_FANS cap. Enumerating separately here meant
        // the menu bar could show a fan the daemon does not control, and — the
        // real bug — it rebuilt "F<i>Ac" from the COMPACTED position, so a
        // machine with an unreadable fan 1 reported F1Ac's speed against fan
        // 2's range in the title, the widget, the alerts and history.csv.
        guard !FanHardware.list().isEmpty, !allKeysEmpty else { return nil }
    }

    private var allKeysEmpty: Bool {
        cpuKeys.isEmpty && gpuKeys.isEmpty && otherKeys.isEmpty
    }

    /// The prefixes the last discovery ran against, so a `sensors` change can be
    /// noticed. Re-derived rather than fixed at launch: applying a new sensor
    /// list otherwise left the menu bar, the widget, the alerts and history.csv
    /// reading the OLD families until the app was restarted, with nothing said.
    private var keyPrefixes: [String] = []

    private func configuredPrefixes() -> [String] {
        let cfg = FanConfig.load()
        var out: [String] = []
        for i in 0..<Swift.max(cfg?.fans?.count ?? 1, 1) {
            for p in (cfg?.resolved(i).sensors ?? []) {
                let bare = p.replacingOccurrences(of: "*", with: "")
                if !bare.isEmpty, !out.contains(bare) { out.append(bare) }
            }
        }
        // The daemon's own default, so an unreadable or absent config behaves
        // the way the daemon will.
        return out.isEmpty ? ["Tp0", "Tg0"] : out.sorted()
    }

    /// Re-enumerates when the configured families change. The sweep is ~480ms,
    /// so after launch it runs on a background queue and the previous key lists
    /// stay in use until it lands — a sensor change would otherwise freeze the
    /// menu bar for half a second. `FanConfig.load()` is 0.03ms, cheap enough
    /// to ask every tick.
    private var rescanning = false

    private func discoverKeysIfNeeded() {
        let wanted = configuredPrefixes()
        guard wanted != keyPrefixes, !rescanning else { return }
        rescanning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = Sampler.scan(wanted)
            DispatchQueue.main.async {
                guard let self else { return }
                self.keyPrefixes = wanted
                (self.cpuKeys, self.gpuKeys, self.otherKeys) = found
                self.rescanning = false
            }
        }
    }

    /// Synchronous, for launch — there is nothing to display yet, so there is
    /// nothing to keep responsive.
    private func discoverKeys() {
        keyPrefixes = configuredPrefixes()
        (cpuKeys, gpuKeys, otherKeys) = Sampler.scan(keyPrefixes)
    }

    private static func scan(_ wanted: [String]) -> ([String], [String], [String]) {
        var cpu: [String] = [], gpu: [String] = [], other: [String] = []
        // Prefix FIRST, then the read. Reversed, this called SMC.float on all
        // 2156 keys and discarded the result for the ~2122 that are not
        // temperatures: measured 479ms versus 8.6ms, blocking every launch for
        // 471ms to compute nothing. The daemon always had this order
        // (discover_sensors in fanctl.m); the app was the odd one out.
        for k in SMC.allKeys() {
            guard wanted.contains(where: { k.hasPrefix($0) }) else { continue }
            guard SMC.float(k) != nil else { continue }   // must be readable AND a float
            // Only Tp*/Tg* are claimed as CPU and GPU. `calibrate` legitimately
            // selects families like TCM* and Te0* on this machine, and calling
            // a memory sensor "CPU" on the panel would be a wrong label rather
            // than a missing one. They still count towards `hottest`, which is
            // what every judgement actually uses.
            if k.hasPrefix("Tp") { cpu.append(k) }
            else if k.hasPrefix("Tg") { gpu.append(k) }
            else { other.append(k) }
        }
        return (cpu, gpu, other)
    }

    /// Labelled sources only. SSD temperature is deliberately absent: ioreg
    /// exposes no NVMe temperature on this machine, and the plausible-looking SMC
    /// candidates are guesses — a mislabelled sensor is worse than a missing one.
    private func battery() -> (temp: Double?, cycles: Int?, health: Int?,
                               onBattery: Bool, charge: Int?, charging: Bool) {
        var temp: Double?
        for k in ["TB0T", "TB1T", "TB2T"] {
            guard let v = SMC.float(k), v > 5, v < 80 else { continue }
            temp = Swift.max(temp ?? -1, Double(v))
        }
        var cycles: Int?, health: Int?
        let svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                              IOServiceMatching("AppleSmartBattery"))
        if svc != 0 {
            cycles = IORegistryEntryCreateCFProperty(svc, "CycleCount" as CFString,
                                                     kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
            // NOT "MaxCapacity": on current macOS that is normalised to 100 and
            // serves as the DENOMINATOR for CurrentCapacity, so reading it as
            // health reported a permanent 100% while System Settings showed 81%.
            // The real figure is NominalChargeCapacity / DesignCapacity, and
            // both live in the nested BatteryData dictionary rather than at the
            // top level — which is why the wrong key was the one in reach.
            // NOTE: this is NominalChargeCapacity/DesignCapacity, which gives
            // 79% here while System Settings shows 81%. A search of the whole
            // IORegistry found no property equal to 81 and no pair of exposed
            // capacities producing it, so Apple's user-visible figure is a
            // different, slowly-recomputed quantity — not our rounding. Shown
            // as an estimate everywhere rather than as "the" health number.
            if let bd = IORegistryEntryCreateCFProperty(svc, "BatteryData" as CFString,
                                                       kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
               let design = bd["DesignCapacity"] as? Int, design > 0,
               let nominal = bd["NominalChargeCapacity"] as? Int {
                health = Int((Double(nominal) / Double(design) * 100).rounded())
            }
            IOObjectRelease(svc)
        }
        var onBatt = false
        var charge: Int?
        var charging = false
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            if let src = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() {
                onBatt = (src as String) == kIOPMBatteryPowerKey
            }
            // Charge, not health. They are different numbers and the panel was
            // showing the wrong one under the label a reader assumes.
            if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
                for ps in list {
                    guard let d = IOPSGetPowerSourceDescription(blob, ps)?
                            .takeUnretainedValue() as? [String: Any] else { continue }
                    // The internal battery specifically. This took whichever
                    // source came last, and a UPS reports CurrentCapacity
                    // against its OWN MaxCapacity — an attached one would have
                    // put something like "4200%" on the panel.
                    guard d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
                    else { continue }
                    if let c = d[kIOPSCurrentCapacityKey] as? Int { charge = c }
                    if let ch = d[kIOPSIsChargingKey] as? Bool { charging = ch }
                }
            }
        }
        return (temp, cycles, health, onBatt, charge, charging)
    }

    func sample() -> Snapshot {
        // Cheap unless the configured families actually changed.
        discoverKeysIfNeeded()
        // One pass, not three. The CPU peak, the GPU peak and the overall
        // hottest all come out of the same sweep: this used to run the loop
        // below and then call peak(cpuKeys) and peak(gpuKeys), re-reading the
        // same 34 keys — 8.4ms of extra main-thread block and 68 redundant
        // IOKit round-trips every 2 seconds, ~2.9M a day.
        //
        // hottest is max(cpuPeak, gpuPeak) by construction, and scanning CPU
        // keys first preserves the old tie-break in favour of a Tp0 key.
        var cpuPeak: Double?, gpuPeak: Double?
        var hottest: Double?
        var hottestKey = "—"
        for (keys, kind) in [(cpuKeys, 0), (gpuKeys, 1), (otherKeys, 2)] {
            for k in keys {
                // Power-gated domains report nonsense, so implausible values are
                // discarded rather than folded into the maximum.
                guard let f = SMC.float(k), f > 1, f < 125 else { continue }
                let v = Double(f)
                if kind == 0      { cpuPeak = Swift.max(cpuPeak ?? v, v) }
                else if kind == 1 { gpuPeak = Swift.max(gpuPeak ?? v, v) }
                if hottest == nil || v > hottest! { hottest = v; hottestKey = k }
            }
        }
        // Order is the daemon's compacted order, so `fans[i]` here and
        // `"fans"[i]` in the config mean the same fan.
        let fans = FanHardware.list().map {
            FanState(actual: $0.actual, target: $0.target,
                     min: $0.min, max: $0.max, manual: $0.manual)
        }
        // Every 15th tick at 2s = ~30s.
        if driveTick % 15 == 0 {
            var h = FBDriveHealth()
            if fb_read_drive_health(&h) { driveCache = h }
        }
        driveTick += 1

        let b = battery()
        var snap = Snapshot(cpu: cpuPeak, gpu: gpuPeak,
                            hottest: hottest, hottestKey: hottestKey, fans: fans)
        snap.systemW = SMC.float("PSTR").map(Double.init)
        snap.socW = SMC.float("PSVR").map(Double.init)
        snap.adapterW = SMC.float("PDTR").map(Double.init)
        snap.sys = sysStats.sample()
        snap.batteryTemp = b.temp
        snap.batteryCycles = b.cycles
        snap.batteryHealth = b.health
        snap.onBattery = b.onBattery
        snap.batteryCharge = b.charge
        snap.batteryCharging = b.charging
        if let d = driveCache {
            snap.driveTemp = d.temperatureC
            snap.drivePercentUsed = Int(d.percentageUsed)
            snap.driveTBW = Double(d.dataUnitsWritten) * 512_000 / 1e12
            snap.drivePowerOnHours = Int(d.powerOnHours)
            snap.driveMediaErrors = Int(d.mediaErrors)
            snap.driveCriticalWarning = Int(d.criticalWarning)
        }
        return snap
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var timer: Timer?
    private var sampler: Sampler?
    private let menu = NSMenu()
    /// While set, refresh() leaves the title alone so a confirmation stays
    /// readable. Without this an action taken through the password-less sudo
    /// path is completely silent — the fans ramp over ~15s and the click
    /// appears to have done nothing.
    private var flashUntil: Date?
    private var settingsWindow: NSWindow?
    /// The menu is rebuilt only while it is open. It used to be rebuilt on every
    /// 2-second refresh, which also re-parsed the whole history log to populate
    /// the sessions submenu: 9.6 ms at 207 KB, and 947 ms at the 20 MB rotation
    /// cap — half a core, continuously, to redraw a menu nobody was looking at.
    private var menuIsOpen = false
    private var lastSnapshot: Snapshot?
    private var history = History()
    private var historyCPU = History()
    private var historyGPU = History()
    private var pressureSamples: [Bool] = []
    private let alerts = Alerts()
    private let history_log = HistoryLog()
    private let ruleEngine = RuleEngine()

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        sampler = Sampler()
        alerts.requestAuthorisation()
        // No .fanbarRulesChanged observer: RuleEngine now loads rules.json on
        // every poll, so a save is picked up within 5s whatever wrote it — and
        // the 15s debounce swallows that delay entirely.
        NotificationCenter.default.addObserver(forName: .fanbarUserChosePreset,
                                              object: nil, queue: .main) { [weak self] n in
            if n.userInfo?["preset"] is String { self?.ruleEngine.userChose() }
        }

        // Carry the trend across restarts rather than showing a blank chart.
        if let prev = Shared.read() {
            history.seed(prev.history)
            historyCPU.seed(prev.historyCPU)
            historyGPU.seed(prev.historyGPU)
        }
        item.menu = menu
        menu.delegate = self

        guard sampler != nil else {
            item.button?.title = "SMC ✗"
            menu.addItem(NSMenuItem(title: String(localized: "无法访问 SMC"),
                                    action: nil, keyEquivalent: ""))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: String(localized: "退出"),
                                    action: #selector(quit), keyEquivalent: "q"))
            return
        }

        // AFTER the hardware is known to work. Offering to install a root
        // daemon and THEN reporting "SMC ✗" gets the order exactly backwards:
        // fanctl is verified on one machine and the SMC key names differ
        // between models, so "this Mac is not supported" is a real outcome and
        // it has to be reached before anything is put on the system.
        DaemonInstall.offerIfNeeded()
        // Only worth asking once the machine is actually being controlled;
        // before that the answer would change nothing.
        if DaemonInstall.state() == .installed {
            FirstRun.offerIfNeeded()
            FirstRun.offerLoginItem()
        }

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        // Keep updating while a menu is open, which otherwise blocks the runloop.
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func mono(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        ])
    }

    private func refresh() {
        guard let snap = sampler?.sample() else { return }

        let t = snap.hottest.map { String(format: "%.0f°", $0) } ?? "—"
        // The fastest fan, like every other "how hard is this machine blowing"
        // site (Alerts, the widgets, fanlab, fanpower). Fan 0 specifically read
        // "off" while fan 1 was at 5779 rpm under a per-fan config — the most
        // looked-at number in the app saying the fans were not responding.
        let rpm: String
        if let fastest = snap.fans.max(by: { $0.actual < $1.actual }) {
            rpm = fastest.stopped ? "off" : String(format: "%.0f", fastest.actual)
        } else { rpm = "—" }
        if let until = flashUntil, Date() < until {
            // leave the confirmation up
        } else {
            flashUntil = nil
            item.button?.attributedTitle = mono("\(t) \(rpm)")
        }

        if let h = snap.hottest { history.add(h) }
        if let c = snap.cpu { historyCPU.add(c) }
        if let g = snap.gpu { historyGPU.add(g) }
        var stamped = snap
        stamped.history = history.values
        stamped.historyCPU = historyCPU.values
        stamped.historyGPU = historyGPU.values
        let ts = ProcessInfo.processInfo.thermalState
        stamped.thermalState = {
            switch ts {
            case .nominal:  return "nominal"
            case .fair:     return "fair"
            case .serious:  return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }()
        // 1800 samples at 2s is the last hour.
        pressureSamples.append(ts != .nominal)
        if pressureSamples.count > 1800 { pressureSamples.removeFirst(pressureSamples.count - 1800) }
        stamped.pressureShare = pressureSamples.isEmpty ? 0
            : Double(pressureSamples.filter { $0 }.count) / Double(pressureSamples.count)

        // Fan 0's RESOLVED settings, not the top-level template. Under a per-fan
        // config the template describes no fan at all — the widget drew a curve
        // and a 强制满转 threshold that nothing was following. Fan 0 is the one
        // the widget's readout is about; when the fans differ, say so rather
        // than picking one silently.
        if let cfg = FanConfig.load() {
            let r = cfg.resolved(0)
            // The curve in force, not the mains one. The daemon switches to
            // curve_battery whenever it has >= 2 points and the machine is
            // unplugged (control_step), so publishing the mains range made the
            // widget state a band the fans were not following.
            let onBatt = stamped.onBattery
            // `curvePointsValid`, not `count`: the daemon leaves `ncurve_batt`
            // at 0 when parse_curve REJECTS the curve and keeps running the
            // mains one, so counting rows announced a band it had refused.
            // mode_summary tests ncurve_batt; this is its Swift sibling.
            let batt = r.curve_battery
            let live = (onBatt && batt != nil && FanConfig.curvePointsValid(batt!))
                     ? batt! : r.curve
            let pts = live.compactMap { $0.count == 2 ? $0[0] : nil }
            if r.mode == .curve, let first = pts.first, let last = pts.last {
                stamped.curveLow = first
                stamped.curveHigh = last
            }
            stamped.minDuty = r.min_duty_pct
            // Not published for a released fan. The daemon applies
            // force_max_above_c in curve and constant mode only — a FAN_OFF fan
            // is stepped aside before any of that — so the widget announced
            // 强制满转 next to its own 系统自动 dot while the daemon logged
            // "every fan is set to 交给系统; nothing to control".
            stamped.forceMax = r.mode == .off ? nil : r.force_max_above_c
            stamped.perFan = !cfg.isUniform
            stamped.alwaysMax = cfg.isAlwaysMax
        }
        // The daemon's own view of its holds. Read here, published into the
        // snapshot, so there is exactly one reader of the mirror and the widget
        // needs no file access of its own.
        if let h = DaemonHold.read() {
            stamped.precoolUntil = h.precoolUntil
            stamped.precoolPct = h.precoolPct
            stamped.standbyUntil = h.standbyUntil
            stamped.stockPct = h.stockPct
            stamped.stockRpm = h.stockRpm
            stamped.armRefused = h.armRefused
            stamped.armMode = h.armMode
        }
        Shared.write(stamped)
        pushWidget(stamped)
        alerts.evaluate(stamped)
        history_log.record(stamped)

        // Applying a config is a privileged write; only do it on an actual
        // transition, which evaluate() already debounces.
        if let cfg = ruleEngine.evaluate(), let data = cfg.json() {
            let name = cfg.presetName ?? ""
            DispatchQueue.global().async {
                // interactive: false — a timer must never raise a password prompt.
                let (ok, msg) = FanCtl.apply(data, interactive: false)
                DispatchQueue.main.async {
                    if ok {
                        self.ruleEngine.confirmApplied()
                        self.flash(String(format: String(localized: "规则 → %@"), name))
                    } else {
                        NSLog("FanBar: rule apply failed: %@", msg)
                        if self.ruleEngine.recordFailure() {
                            self.flash(String(localized: "规则应用失败"))
                        }
                    }
                }
            }
        }
        lastSnapshot = stamped
        if menuIsOpen { rebuildMenu(stamped) }
    }

    // MARK: - widget

    /// Seconds between widget refreshes. Change it without a rebuild:
    ///   defaults write local.fanbar widgetPushSeconds -int 60   (then restart FanBar)
    ///
    /// 30 s measured at ~0.15% CPU; 15 s at 0.300%; the old push-free behaviour
    /// at 0% and up to five minutes stale.
    private lazy var widgetPushFloor: TimeInterval = {
        let v = UserDefaults.standard.double(forKey: "widgetPushSeconds")
        return v > 0 ? v : 30
    }()
    private var lastWidgetPush = Date.distantPast
    private var lastPushedSnap: Snapshot?

    /// WidgetKit will not refresh a Notification Center widget faster than the
    /// timeline policy the extension hands back — 300 s — so with no push the
    /// panel showed readings up to five minutes old. The app is already awake
    /// and sampling every 2 s, so it is the one that knows there is something
    /// new worth waking the extension for.
    ///
    /// The floor is what actually governs the rate. The material check was meant
    /// to be the main brake, on the theory that an idle machine would rarely
    /// trip it — measured, that is false here: the idle hot spot swings 13°C
    /// peak-to-peak, so it trips on nearly every tick. What it does buy is the
    /// genuinely static case, where the fans are stopped and the die is parked.
    ///
    /// The extension is not resident. Each refresh is a process launch, measured
    /// at ~30 ms of CPU, which is why the floor is in tens of seconds and not in
    /// seconds.
    private func pushWidget(_ s: Snapshot) {
        // The first sample of a launch has no previous reading to difference
        // against: cpuIdle keeps its 100 default, cores is empty, rates are 0.
        // Pushing it put "0核 · CPU 0% · 无明显占用" on the panel and then took
        // the 30s floor, so that was the widget for half a minute after every
        // deploy.
        guard s.sys == nil || !(s.sys?.cores.isEmpty ?? true) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWidgetPush) >= widgetPushFloor,
              Snapshot.materiallyDiffers(s, lastPushedSnap) else { return }
        lastWidgetPush = now
        lastPushedSnap = s
        WidgetCenter.shared.reloadTimelines(ofKind: Shared.widgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: Shared.detailWidgetKind)
    }

    // MARK: - NSMenuDelegate

    // menuWillOpen/menuDidClose are the matched pair. menuNeedsUpdate is NOT:
    // AppKit also calls it outside display — key-equivalent search, accessibility
    // clients enumerating the menu — and those paths never produce a
    // menuDidClose, so setting the flag here would latch it true and quietly
    // restore the every-2-seconds rebuild this exists to prevent.
    func menuNeedsUpdate(_ menu: NSMenu) { if let s = lastSnapshot { rebuildMenu(s) } }
    func menuWillOpen(_ menu: NSMenu) { menuIsOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuIsOpen = false }

    private func rebuildMenu(_ s: Snapshot) {
        menu.removeAllItems()

        func row(_ text: String) {
            let mi = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            mi.attributedTitle = mono(text)
            mi.isEnabled = false
            menu.addItem(mi)
        }
        // An actionable item needs `target = self` or AppKit greys it out with
        // no error at all — the failure looks like a disabled feature, not a
        // bug. Eight sites did it by hand; now none do.
        @discardableResult
        func act(_ title: String, _ sel: Selector, tag: Int = 0,
                 key: String = "", in m: NSMenu = menu) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            mi.target = self
            mi.tag = tag
            m.addItem(mi)
            return mi
        }

        row(String(format: "CPU  %@   GPU  %@",
                   s.cpu.map { String(format: "%.1f°C", $0) } ?? "—",
                   s.gpu.map { String(format: "%.1f°C", $0) } ?? "—"))
        if let h = s.hottest {
            row(String(format: String(localized: "最热 %.1f°C  (%@)"), h, s.hottestKey))
        }
        menu.addItem(.separator())

        for (i, f) in s.fans.enumerated() {
            if f.stopped {
                row(String(format: String(localized: "fan%d  停转          %@"),
                           i, f.manual ? "MANUAL" : "auto"))
            } else {
                row(String(format: "fan%d  %5.0f rpm  %3.0f%%  %@",
                           i, f.actual, f.pct, f.manual ? "MANUAL" : "auto"))
            }
        }
        let controlled = s.fans.contains { $0.manual }
        row(controlled ? String(localized: "状态  fanctl 接管中")
                       : String(localized: "状态  系统自动"))
        // macOS's own throttling verdict, and how much of the last hour it has
        // been unhappy — the share matters more than any single reading.
        row(String(format: String(localized: "热压力  %@   过去一小时受限 %.0f%%"),
                   Pressure.short(s.thermalState), s.pressureShare * 100))
        if let dt = s.driveTemp {
            var line = String(format: String(localized: "硬盘  %.0f°C"), dt)
            if let u = s.drivePercentUsed {
                line += String(format: String(localized: "  已用寿命 %d%%"), u)
            }
            if let w = s.driveTBW {
                line += String(format: String(localized: "  写入 %.0f TB"), w)
            }
            row(line)
        }
        if let bt = s.batteryTemp {
            var line = String(format: String(localized: "电池  %.1f°C  %@"), bt,
                              s.onBattery ? String(localized: "放电中")
                                          : String(localized: "外接电源"))
            if let c = s.batteryCycles, let h = s.batteryHealth {
                line += String(format: String(localized: "  循环 %d 次  容量约 %d%%"), c, h)
            }
            row(line)
        }

        menu.addItem(.separator())
        // Read once for the whole rebuild rather than once per menu item.
        let live = FanConfig.load()

        // What policy is in force, in the one place people already look. The
        // rule engine stands down when the config is 自定义 (Rules.swift), and
        // that was invisible anywhere in the UI.
        if live?.isAlwaysMax == true {
            row(String(localized: "方案  全速模式(曲线不参与)"))
        } else {
            var line = String(localized: "方案  ")
                     + (live?.presetName ?? String(localized: "自定义"))
            let rs = RuleSet.load()
            if rs.enabled, rs.rules.contains(where: { $0.enabled && !$0.process.isEmpty }) {
                line += live?.presetName == nil ? String(localized: "  (自动规则已让开)")
                                                : String(localized: "  自动规则已开")
            }
            row(line)
        }
        menu.addItem(.separator())

        // ONE verb, because that is what the daemon has: 全速(定时) was the same
        // `precool` call with 100 passed in. Two names — one sounding like
        // cooling, one like speeding up — over overlapping durations, for one
        // mechanism.
        let boost = NSMenuItem(title: String(format: String(localized: "临时提速 (%lld%%)"),
                                            Int(live?.precool_pct ?? 70)),
                               action: nil, keyEquivalent: "")
        let boostMenu = NSMenu()
        for m in [15, 30, 60] {
            act(String(format: String(localized: "%lld 分钟"), m),
                #selector(precool(_:)), tag: m, in: boostMenu)
        }
        boostMenu.addItem(.separator())
        for m in [10, 30] {
            act(String(format: String(localized: "100%% · %lld 分钟"), m),
                #selector(fullSpeed(_:)), tag: m, in: boostMenu)
        }
        boost.submenu = boostMenu
        menu.addItem(boost)
        // The duration is explicit in the title: a fixed 30 minutes was
        // surprising when the fans stopped on their own.
        // Persistent mode first, timers under it: the mode is the one people
        // reach for, and its state is visible rather than counting down unseen.
        let held = DaemonHold.read()
        let standingBy = (held?.standbyUntil).map { $0 > Date() } ?? false
        let am = act(standingBy ? String(localized: "全速模式(持续)—— 已交还系统,暂不生效")
                                : String(localized: "全速模式(持续)"),
                     #selector(toggleAlwaysMax))
        am.state = (live?.isAlwaysMax ?? false) ? .on : .off
        // Toggling it during a stand-down rewrites the config, ticks the
        // checkbox and changes nothing — the daemon checks the standby file
        // before it reads a single sensor.
        am.isEnabled = !standingBy

        // 30 minutes, not "once". `fanctl auto` releases a single time and the
        // daemon re-arms on its next 2s tick, ramping straight back — the user
        // could watch the menu's own 状态 line flip back to 接管中 while they
        // were still looking at it. `standby` takes effect before any sensor is
        // read, so it also holds against 全速模式.
        if standingBy, let u = held?.standbyUntil {
            let mins = Int((u.timeIntervalSinceNow / 60).rounded(.up))
            row(String(format: String(localized: "已交还给 macOS · 还有 %lld 分钟"), mins))
            act(String(localized: "立即收回控制"), #selector(resumeControl))
        } else {
            act(String(localized: "交还给 macOS 30 分钟"), #selector(handBack))
        }
        if let p = held?.precoolUntil, p > Date() {
            let mins = Int((p.timeIntervalSinceNow / 60).rounded(.up))
            row(String(format: String(localized: "临时提速中 %.0f%% · 还有 %d 分钟"),
                       held?.precoolPct ?? 0, mins))
            act(String(localized: "结束临时提速"), #selector(resumeControl))
        }

        menu.addItem(.separator())
        let log = NSMenuItem(title: String(localized: "高负载记录"),
                             action: nil, keyEquivalent: "")
        let logMenu = NSMenu()
        let found = Sessions.find()
        if found.isEmpty {
            let none = NSMenuItem(title: String(localized: "暂无(需持续 3 分钟以上、85°C 以上)"),
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            logMenu.addItem(none)
        } else {
            let df = DateFormatter()
            df.dateFormat = "M/d HH:mm"
            for (i, ses) in found.prefix(8).enumerated() {
                act(String(format: String(localized: "%@  %.0f分钟  峰值%.0f°  均转%.0f  受限%.0f%%"),
                           df.string(from: ses.start), ses.duration / 60,
                           ses.peak, ses.meanFan, ses.throttledShare * 100),
                    #selector(exportSession(_:)), tag: i, in: logMenu)
            }
            logMenu.addItem(.separator())
        }
        act(String(localized: "打开完整日志"), #selector(openLog), in: logMenu)
        log.submenu = logMenu
        menu.addItem(log)

        act(String(localized: "设置…"), #selector(openSettings), key: ",")
        act(String(localized: "退出 FanBar"), #selector(quit), key: "q")
    }

    /// Runs through the native authorization dialog. The password goes to macOS,
    /// never through this process.
    /// `okText` is flashed only if the command actually succeeded. The three
    /// callers used to flash unconditionally, from the main thread, BEFORE the
    /// async call ran — so a fanctl that exited 1 (an unusable state dir, a
    /// cancelled auth dialog) still put 已交还 in the menu bar while the fans
    /// stayed pinned. Every other privileged write in this app already checks:
    /// toggleAlwaysMax flashes 失败, the rule engine backs off, SettingsView
    /// sets statusIsError.
    private func privileged(_ args: [String], _ okText: String) {
        DispatchQueue.global().async {
            let (ok, out) = FanCtl.run(args)
            if !ok { NSLog("FanBar: %@ 失败: %@", args.joined(separator: " "), out) }
            DispatchQueue.main.async {
                self.flash(ok ? okText : String(localized: "失败"))
                self.refresh()
            }
        }
    }

    private func flash(_ text: String) {
        DispatchQueue.main.async {
            self.flashUntil = Date().addingTimeInterval(3)
            self.item.button?.attributedTitle = self.mono(text)
        }
    }

    @objc private func precool(_ sender: NSMenuItem) {
        privileged(["precool", "\(sender.tag)m"],
                   String(format: String(localized: "临时提速 %lldm"), sender.tag))
    }
    /// Goes through the daemon rather than around it. A bare `fanctl set` fights
    /// the running daemon — it rewrites the target every 2s, so the 200ms
    /// read-back verification loses the race and the command reports failure.
    @objc private func fullSpeed(_ sender: NSMenuItem) {
        privileged(["precool", "\(sender.tag)m", "100"],
                   String(format: String(localized: "全速 %lldm"), sender.tag))
    }
    /// Cancels whichever hold is in force. `auto` clears a precool; `standby 0`
    /// clears a stand-down. Both are idempotent, so issuing both is safe and
    /// saves the caller from having to know which one it is looking at.
    @objc private func resumeControl() {
        DispatchQueue.global().async {
            _ = FanCtl.run(["standby", "0"])
            let (ok, out) = FanCtl.run(["auto"])
            if !ok { NSLog("FanBar: 收回控制失败: %@", out) }
            DispatchQueue.main.async {
                self.flash(ok ? String(localized: "已收回控制") : String(localized: "失败"))
                self.refresh()
            }
        }
    }

    @objc private func handBack() {
        // `auto` first to clear any precool, then a bounded stand-down. Both
        // verbs are in the sudoers rule, and the daemon needs no change: it
        // checks the standby file before it reads a single sensor.
        DispatchQueue.global().async {
            _ = FanCtl.run(["auto"])
            let (ok, out) = FanCtl.run(["standby", "30m"])
            if !ok { NSLog("FanBar: standby 失败: %@", out) }
            DispatchQueue.main.async {
                self.flash(ok ? String(localized: "已交还 30 分钟") : String(localized: "失败"))
                self.refresh()
            }
        }
    }
    @objc private func openSettings() {
        if let w = settingsWindow {
            // The pane reads /etc/fanctl.json once, in onAppear, which a cached
            // window fires only on the first show. 全速模式 and the rule engine
            // both rewrite that file while this window is closed.
            NotificationCenter.default.post(name: .fanbarSettingsWillShow, object: nil)
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        // Must match SettingsView's own .frame. A window smaller than its hosted
        // view does not shrink the view, it CLIPS it — the same failure the
        // widget preview renderer was taught to reproduce.
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = String(localized: "FanBar 设置")
        w.contentView = NSHostingView(rootView: SettingsView())
        w.isReleasedWhenClosed = false
        w.center()
        settingsWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Toggling off restores the configuration that was in force before, not a
    /// guessed default — otherwise a hand-tuned curve would be silently lost.
    @objc private func toggleAlwaysMax() {
        guard let live = FanConfig.load() else { return }
        let turningOn = !live.isAlwaysMax
        let target: FanConfig?
        if turningOn {
            live.stash()
            target = live.alwaysMax()
        } else {
            // NOT presetToApply: that carries settings across from the file on
            // disk, which at this moment IS the always-max config — so its
            // 100% curve_battery came straight back and the fans stayed pinned
            // on battery while the menu showed the mode as off.
            //
            // And only the CURVE comes back: restoring the stash wholesale
            // discarded every floor/ramp/sensor edit made while the mode was on.
            target = FanConfig.unstash().map { live.exitingAlwaysMax(restoring: $0) }
                  ?? live.exitingAlwaysMax(restoring: Preset.default.config)
        }
        guard let cfg = target, let data = cfg.json() else { return }
        DispatchQueue.global().async {
            let (ok, msg) = FanCtl.apply(data)
            DispatchQueue.main.async {
                self.flash(ok ? (turningOn ? String(localized: "全速模式 开")
                                           : String(localized: "全速模式 关"))
                              : String(localized: "失败"))
                if !ok { NSLog("FanBar: %@", msg) }
                self.refresh()
            }
        }
    }

    @objc private func exportSession(_ sender: NSMenuItem) {
        let found = Sessions.find()
        guard sender.tag < found.count else { return }
        let ses = found[sender.tag]
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmm"
        let out = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/fanbar-\(df.string(from: ses.start)).csv")
        if Sessions.export(ses, to: out) {
            NSWorkspace.shared.activateFileViewerSelecting([out])
            flash(String(localized: "已导出"))
        } else {
            flash(String(localized: "导出失败"))
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.activateFileViewerSelecting([HistoryLog.url])
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)     // menu bar only, no Dock icon
app.run()
