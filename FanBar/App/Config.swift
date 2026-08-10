// The daemon's on-disk configuration, plus the presets offered in Settings.
import Foundation

/// One fan's departure from the shared settings. Every field is optional and
/// omitted when nil, which is exactly the daemon's inheritance rule: a "fans"
/// entry starts from the top level and states only what differs. Writing the
/// full set instead would freeze each fan at the values current when it was
/// first touched, so a later curve edit would apply to nothing.
struct FanOverride: Codable, Equatable {
    var name: String? = nil               // the user's label, ignored by the daemon
    var mode: String? = nil               // "curve" | "constant" | "off"
    var rpm: Double? = nil                // used when mode == "constant"
    var sensors: [String]? = nil
    var curve: [[Double]]? = nil
    var curve_battery: [[Double]]? = nil
    var force_max_above_c: Double? = nil
    var min_duty_pct: Double? = nil
}

/// What a given fan will actually do, after inheritance is resolved. This is the
/// shape the UI edits; `FanConfig` is the shape that goes to disk.
struct ResolvedFan: Equatable {
    var name: String
    var mode: FanMode
    var rpm: Double
    var sensors: [String]
    var curve: [[Double]]
    var curve_battery: [[Double]]?
    var force_max_above_c: Double
    var min_duty_pct: Double
}

enum FanMode: String, CaseIterable {
    case curve, constant, off

    /// The daemon accepts "auto" as a synonym for "off" (fanctl.m parse_fan).
    /// Resolving it to `.curve` here showed 曲线 selected for a fan that was
    /// released, and the next edit would have armed it.
    init?(config v: String) {
        if v == "auto" { self = .off; return }
        guard let m = FanMode(rawValue: v) else { return nil }
        self = m
    }

    var label: String {
        switch self {
        case .curve:    return String(localized: "曲线")
        case .constant: return String(localized: "定速")
        case .off:      return String(localized: "交给系统")
        }
    }
    var icon: String {
        switch self {
        case .curve:    return "chart.xyaxis.line"
        case .constant: return "gauge.with.needle"
        case .off:      return "applelogo"
        }
    }
    var blurb: String {
        switch self {
        case .curve:    return String(localized: "按所选传感器的温度调速")
        case .constant: return String(localized: "始终保持固定转速,不随温度变化")
        case .off:      return String(localized: "不接管这把风扇,完全由 macOS 决定")
        }
    }
}

struct FanConfig: Codable, Equatable {
    var poll_ms: Int
    var sensors: [String]
    var ema_alpha_up: Double
    var ema_alpha_down: Double
    var ramp_rpm_per_s: Double
    var hysteresis_c: Double
    var force_max_above_c: Double
    var precool_pct: Double
    var min_duty_pct: Double
    var curve: [[Double]]
    /// Present only when the user has configured a battery curve. The app must
    /// round-trip it: without this field JSONDecoder drops it on load and
    /// JSONEncoder omits it on save, so selecting any preset would erase it.
    var curve_battery: [[Double]]? = nil
    /// Per-fan overrides. Absent means "one policy for every fan", which is what
    /// every config written before this existed says.
    var fans: [FanOverride]? = nil
    /// Fixed speed for the whole machine, used when the top level itself is in
    /// constant mode. Optional so a curve-only config does not carry a stray key.
    var mode: String? = nil
    var rpm: Double? = nil

    static let path = "/etc/fanctl.json"


    static func load() -> FanConfig? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(FanConfig.self, from: d)
    }

    /// Spelled out because `init(from:)` below suppresses the synthesized
    /// memberwise one. Deliberately WITHOUT defaults for the ten daemon
    /// settings: `Preset.cooling` is the single place those numbers live, and a
    /// second copy here is exactly the pair-of-lists-that-must-agree-by-hand
    /// that this file's own notes warn about.
    init(poll_ms: Int, sensors: [String],
         ema_alpha_up: Double, ema_alpha_down: Double,
         ramp_rpm_per_s: Double, hysteresis_c: Double,
         force_max_above_c: Double, precool_pct: Double,
         min_duty_pct: Double, curve: [[Double]],
         curve_battery: [[Double]]? = nil, fans: [FanOverride]? = nil,
         mode: String? = nil, rpm: Double? = nil) {
        self.poll_ms = poll_ms
        self.sensors = sensors
        self.ema_alpha_up = ema_alpha_up
        self.ema_alpha_down = ema_alpha_down
        self.ramp_rpm_per_s = ramp_rpm_per_s
        self.hysteresis_c = hysteresis_c
        self.force_max_above_c = force_max_above_c
        self.precool_pct = precool_pct
        self.min_duty_pct = min_duty_pct
        self.curve = curve
        self.curve_battery = curve_battery
        self.fans = fans
        self.mode = mode
        self.rpm = rpm
    }

    enum K: String, CodingKey {
        case poll_ms, sensors, ema_alpha_up, ema_alpha_down, ramp_rpm_per_s
        case hysteresis_c, force_max_above_c, precool_pct, min_duty_pct
        case curve, curve_battery, fans, mode, rpm
    }

    /// Every field defaulted, because the daemon defaults every field: a config
    /// trimmed to `{"curve": [...]}` runs perfectly, and the synthesized decoder
    /// used to reject it. `load()` then returned nil, which made 全速模式 a
    /// silent no-op and made the settings pane show a preset as installed —
    /// so the first 应用 replaced the user's file with that preset.
    init(from decoder: Decoder) throws {
        let d = Lenient(c: try decoder.container(keyedBy: K.self))
        // Preset.cooling IS the daemon's config_defaults, value for value —
        // poll_ms 2000, ema 0.25/0.05, ramp 300, hysteresis 4, force_max 96,
        // min_duty 30, precool 70, the same 5-point curve, Tp0*/Tg0*. Anything
        // this file falls back to must be what fanctl.m falls back to, or a
        // trimmed config would display as something the daemon is not running.
        let dflt = Preset.default.config
        poll_ms           = d.get(.poll_ms, dflt.poll_ms)
        sensors           = d.get(.sensors, dflt.sensors)
        ema_alpha_up      = d.get(.ema_alpha_up, dflt.ema_alpha_up)
        ema_alpha_down    = d.get(.ema_alpha_down, dflt.ema_alpha_down)
        ramp_rpm_per_s    = d.get(.ramp_rpm_per_s, dflt.ramp_rpm_per_s)
        hysteresis_c      = d.get(.hysteresis_c, dflt.hysteresis_c)
        force_max_above_c = d.get(.force_max_above_c, dflt.force_max_above_c)
        precool_pct       = d.get(.precool_pct, dflt.precool_pct)
        min_duty_pct      = d.get(.min_duty_pct, dflt.min_duty_pct)
        curve             = d.get(.curve, dflt.curve)
        curve_battery     = d.get(.curve_battery, nil as [[Double]]?)
        fans              = d.get(.fans, nil as [FanOverride]?)
        mode              = d.get(.mode, nil as String?)
        rpm               = d.get(.rpm, nil as Double?)
        // A single entry is the same policy for every fan — which is also what
        // the top level means. Keeping both shapes alive gave the panes two
        // different places to read from and one place to write to, so the fan
        // card and the curve editor disagreed and the write reached neither.
        if fans?.count == 1 { makeUniform() }
        // An EMPTY array reads as uniform, so nothing in the UI could clear it,
        // while the daemon refuses it — every 应用 failed until the file was
        // hand-edited. It carries no information, so it is simply dropped.
        if fans?.isEmpty == true { fans = nil }
    }

    /// The daemon reserves `_`-prefixed keys as user annotation and skips them
    /// (`warn_unknown_keys`). The shipped fanctl.json has a `_comment`, and
    /// re-encoding a decoded struct deleted it on the first 应用 — so the app
    /// destroyed the one thing the daemon promised to leave alone. Merged back
    /// from the file being replaced rather than modelled, since their contents
    /// are none of this program's business.
    func json() -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let mine = try? e.encode(self) else { return nil }
        guard let onDisk = try? Data(contentsOf: URL(fileURLWithPath: FanConfig.path)),
              let old = try? JSONSerialization.jsonObject(with: onDisk) as? [String: Any],
              var out = try? JSONSerialization.jsonObject(with: mine) as? [String: Any]
        else { return mine }
        var kept = false
        for (k, v) in old where k.hasPrefix("_") { out[k] = v; kept = true }
        guard kept else { return mine }
        return (try? JSONSerialization.data(withJSONObject: out,
                                            options: [.prettyPrinted, .sortedKeys])) ?? mine
    }

    /// What the daemon will ACTUALLY command for a curve, given its floor.
    ///
    /// `control_step` applies `if (duty > 0 && duty < min_duty_pct) duty =
    /// min_duty_pct`. `max(curve, floor)` does not reproduce it: every preset's
    /// vertices already clear the floor, so the floor only bites BETWEEN them,
    /// and the `duty > 0` guard makes the curve genuinely discontinuous at its
    /// foot. The geometry is therefore synthesized — a vertical step at the
    /// foot, and a vertex wherever a segment crosses the floor.
    ///
    /// Shared by the curve chart and the profile thumbnails so a profile cannot
    /// be previewed as one thing and drawn as another.
    static func effectiveCurve(_ rows: [[Double]], floor: Double) -> [(t: Double, p: Double)] {
        let src = rows.compactMap { $0.count == 2 ? (t: $0[0], p: $0[1]) : nil }
        guard src.count >= 2 else { return [] }
        func applied(_ d: Double) -> Double { d > 0 && d < floor ? floor : d }

        var out: [(t: Double, p: Double)] = [(src[0].t, applied(src[0].p))]
        // Below the foot the fan is handed back; one hair above it the floor
        // applies. Drawing that transition as a ramp is the misleading part.
        if src[0].p == 0, floor > 0 { out.append((src[0].t, floor)) }
        for i in 1..<src.count {
            let a = src[i-1], b = src[i]
            if (a.p < floor) != (b.p < floor), b.p != a.p {
                let cross = a.t + (floor - a.p) / (b.p - a.p) * (b.t - a.t)
                if cross > a.t, cross < b.t { out.append((cross, floor)) }
            }
            out.append((b.t, applied(b.p)))
        }
        return out
    }

    var points: [(t: Double, p: Double)] {
        curve.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    }

    // MARK: - per-fan resolution
    //
    // These mirror `fan_conf()` and `parse_fan()` in fanctl.m. If the two ever
    // disagree the UI shows one thing and the machine does another, so the rule
    // is stated once here and nowhere else in the app.

    /// True when every fan shares the top-level settings — the shape of every
    /// config written before per-fan support existed.
    var isUniform: Bool { (fans?.count ?? 0) <= 1 }

    /// The top level, which is also fan 0's starting point.
    private var base: ResolvedFan {
        ResolvedFan(name: "", mode: FanMode(config: mode ?? "") ?? .curve,
                    rpm: rpm ?? 0, sensors: Array(sensors.prefix(8)), curve: curve,
                    curve_battery: curve_battery,
                    force_max_above_c: force_max_above_c, min_duty_pct: min_duty_pct)
    }

    /// What fan `i` will actually do. With no "fans" array — or exactly one
    /// entry — every fan gets the same answer, and a fan beyond the end of the
    /// array falls back to entry 0. Both rules are the daemon's, not a guess.
    func resolved(_ i: Int) -> ResolvedFan {
        var r = base
        guard let fans, !fans.isEmpty else { return r }
        let o = fans[(fans.count == 1 || i >= fans.count) ? 0 : i]
        if let v = o.name              { r.name = v }
        if let v = o.mode              { r.mode = FanMode(config: v) ?? r.mode }
        if let v = o.rpm               { r.rpm = v }
        // Matching parse_fan: an empty list is not honoured, and only the first
        // eight prefixes are read.
        if let v = o.sensors, !v.isEmpty { r.sensors = Array(v.prefix(8)) }
        if let v = o.curve             { r.curve = v }
        if let v = o.curve_battery     { r.curve_battery = v }
        if let v = o.force_max_above_c { r.force_max_above_c = v }
        if let v = o.min_duty_pct      { r.min_duty_pct = v }
        return r
    }

    /// Rewrites fan `i` to `r`, storing only what differs from the top level so
    /// the file stays readable and later shared edits still reach this fan.
    mutating func setFan(_ i: Int, _ r: ResolvedFan, of count: Int) {
        var list = fans ?? []
        // `count` comes from the caller's idea of how many fans there are, `i`
        // from a selection that a profile switch can outlive. Grow for both.
        let need = Swift.max(count, i + 1)
        var seed = list.first ?? FanOverride()
        seed.name = nil
        while list.count < need { list.append(list.isEmpty ? FanOverride() : seed) }
        let b = base
        var o = FanOverride()
        o.name              = r.name.isEmpty ? nil : r.name
        o.mode              = r.mode == b.mode ? nil : r.mode.rawValue
        // Kept whenever it is a real speed, not only while constant is selected:
        // switching a fan to 曲线 and back used to erase the speed the user had
        // chosen, and the picker then re-seeded a different one.
        o.rpm               = r.rpm > 0 ? r.rpm : nil
        o.sensors           = r.sensors == b.sensors ? nil : r.sensors
        o.curve             = r.curve == b.curve ? nil : r.curve
        o.curve_battery     = r.curve_battery == b.curve_battery ? nil : r.curve_battery
        o.force_max_above_c = r.force_max_above_c == b.force_max_above_c ? nil : r.force_max_above_c
        o.min_duty_pct      = r.min_duty_pct == b.min_duty_pct ? nil : r.min_duty_pct
        list[i] = o
        fans = list
    }

    /// Collapses back to one shared policy, keeping fan 0's settings as the
    /// shared ones so switching the toggle off does not silently change what the
    /// machine is doing.
    /// Collapses to one shared policy, keeping fan 0's settings as the shared
    /// ones. `name` is the one thing that cannot survive — there is no
    /// top-level field for it — so it is preserved as fan 0's own override
    /// rather than deleted from a file the user wrote it into.
    mutating func makeUniform() {
        guard let fans, !fans.isEmpty else { return }
        let r = resolved(0)
        mode              = r.mode == .curve ? nil : r.mode.rawValue
        rpm               = r.rpm > 0 ? r.rpm : nil
        sensors           = r.sensors
        curve             = r.curve
        curve_battery     = r.curve_battery
        force_max_above_c = r.force_max_above_c
        min_duty_pct      = r.min_duty_pct
        self.fans = r.name.isEmpty ? nil : [FanOverride(name: r.name)]
    }

    /// Splits a shared policy into one entry per fan. Every entry starts empty,
    /// which inherits — so this changes the file's shape without changing a
    /// single thing the machine does.
    mutating func makePerFan(fanCount: Int) {
        guard fanCount > 1, (fans?.count ?? 0) < fanCount else { return }
        var list = fans ?? []
        // A one-entry array applied to EVERY fan, so growing it with empty
        // (inheriting) entries silently changed what fans 1.. do. `init(from:)`
        // folds that shape into the top level, so `list` is empty here in
        // practice — the replication is what makes that true rather than
        // depending on it.
        var seed = list.first ?? FanOverride()
        seed.name = nil          // a label belongs to one fan, never to a copy
        while list.count < fanCount { list.append(seed) }
        fans = list
    }

    /// Temperatures must strictly increase and duty must not decrease, matching
    /// what the daemon enforces — the UI should never offer something `apply`
    /// will reject.
    static func curvePointsValid(_ rows: [[Double]]) -> Bool {
        let p = rows.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        guard p.count == rows.count, p.count >= 2, p.count <= 16 else { return false }
        for i in p.indices {
            // Mirror parse_curve exactly, including the temperature range and the
            // finiteness test: every comparison against NaN is false, so an
            // unchecked NaN passes an ordering test and is then refused by the
            // daemon.
            if !p[i].0.isFinite || p[i].0 < -50 || p[i].0 > 150 { return false }
            if !p[i].1.isFinite || p[i].1 < 0 || p[i].1 > 100 { return false }
            if i > 0 && (p[i].0 <= p[i-1].0 || p[i].1 < p[i-1].1) { return false }
        }
        return true
    }

    var curveIsValid: Bool { FanConfig.curvePointsValid(curve) }

    /// Everything `apply` will parse, not just the curve currently on screen.
    /// The daemon rejects the whole config if any one curve is malformed, so a
    /// footer that only checked the visible one greyed in the wrong direction.
    var allCurvesValid: Bool {
        guard FanConfig.curvePointsValid(curve) else { return false }
        if let cb = curve_battery, !FanConfig.curvePointsValid(cb) { return false }
        for o in fans ?? [] {
            if let c = o.curve, !FanConfig.curvePointsValid(c) { return false }
            if let c = o.curve_battery, !FanConfig.curvePointsValid(c) { return false }
        }
        return true
    }

    /// A curve that is 100% at every temperature. Distinct from `precool`,
    /// which expires: this is configuration, so it survives sleep, a daemon
    /// reload and a reboot. It is a visible mode rather than a timer you forget.
    /// Every fan at 100%, not just the top-level curve. It used to read only
    /// `curve`, so a machine in 定速 or 交给系统 — or one fan with its own curve
    /// — reported the mode as ON while nothing was at full speed. The one
    /// feature whose whole purpose is emergency cooling was silently inert.
    var isAlwaysMax: Bool {
        let n = Swift.max(fans?.count ?? 1, 1)
        return (0..<n).allSatisfy { i in
            let r = resolved(i)
            guard r.mode == .curve else { return false }
            var curves = [r.curve]
            if let cb = r.curve_battery, cb.count >= 2 { curves.append(cb) }
            return curves.allSatisfy { rows in
                let p = rows.compactMap { $0.count == 2 ? $0[1] : nil }
                return p.count == rows.count && !p.isEmpty && p.allSatisfy { $0 >= 100 }
            }
        }
    }

    func alwaysMax() -> FanConfig {
        var c = self
        // Two points because the daemon requires at least two with strictly
        // ascending temperatures; both at 100% means the interpolation is flat.
        c.curve = [[40, 100], [120, 100]]
        // The daemon switches to curve_battery whenever it has two or more
        // points and the machine is unplugged, so leaving it alone made 全速模式
        // do nothing on battery while the menu item showed itself ticked. The
        // stash restores the user's original when the mode is turned off.
        if let cb = c.curve_battery, cb.count >= 2 { c.curve_battery = c.curve }
        c.mode = nil                          // a constant would ignore the curve
        c.rpm = nil
        // Per-fan overrides of the three things that could keep a fan off full
        // speed. The rest — name, sensors, floors — is the user's and is kept.
        c.fans = c.fans?.map { o in
            var o = o
            o.mode = nil; o.rpm = nil; o.curve = nil; o.curve_battery = nil
            return o
        }
        return c
    }

    /// Undoes `alwaysMax()` and nothing else.
    ///
    /// Restoring the stash wholesale threw away every edit made while the mode
    /// was on — and those edits are not decorative: `min_duty_pct`,
    /// `force_max_above_c`, `ramp_rpm_per_s` and `precool_pct` are all still
    /// honoured by the daemon at 100% duty, and the pane leaves them editable.
    /// The sharper case was the battery curve: `alwaysMax()` overwrites it, so
    /// 删除电池曲线 would succeed and then be silently undone on exit.
    ///
    /// So this restores exactly the fields `alwaysMax()` touches — curve,
    /// curve_battery, mode, rpm, and the same four per fan — and keeps
    /// everything else as it is now.
    func exitingAlwaysMax(restoring stash: FanConfig) -> FanConfig {
        var c = self
        c.curve = stash.curve
        c.curve_battery = stash.curve_battery
        c.mode = stash.mode
        c.rpm = stash.rpm
        if let mine = c.fans {
            c.fans = mine.enumerated().map { i, o in
                var o = o
                let from = (stash.fans?.indices.contains(i) == true) ? stash.fans?[i] : nil
                // Absent in the stash means this fan was split off while the
                // mode was on; leaving these nil makes it inherit the restored
                // shared curve, which is what a fresh split means.
                o.mode = from?.mode
                o.rpm = from?.rpm
                o.curve = from?.curve
                o.curve_battery = from?.curve_battery
                return o
            }
        }
        return c
    }

    /// Where the pre-toggle configuration is kept, so switching the mode off
    /// restores what was there rather than guessing a default.
    static let stashURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FanBar/before-fullspeed.json")

    func stash() {
        try? FileManager.default.createDirectory(
            at: FanConfig.stashURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? json()?.write(to: FanConfig.stashURL, options: .atomic)
    }

    static func unstash() -> FanConfig? {
        guard let d = try? Data(contentsOf: stashURL) else { return nil }
        return try? JSONDecoder().decode(FanConfig.self, from: d)
    }

    static var presetNames: [String] { Preset.allCases.map(\.rawValue) }

    static func preset(_ name: String) -> FanConfig? { Preset(rawValue: name)?.config }

    /// `preset(_:)` plus the battery curve carried over from whatever is
    /// currently installed. Use this when the result is going to be APPLIED;
    /// `preset(_:)` alone is the pure profile, which is what identity
    /// comparisons want.
    ///
    /// The battery curve is an independent setting, not part of the profile
    /// being selected, so a preset switch must not silently drop it.
    ///
    /// Validated first. The daemon tolerates a malformed battery curve when it
    /// LOADS one (warns, runs without it) but `apply` refuses any config that
    /// contains one — so blindly copying a hand-edited bad curve would make
    /// every future preset switch fail, permanently and with no visible
    /// symptom.
    /// The battery curve AND the per-fan layout are independent settings, not
    /// part of the profile being selected. A "fans" entry stores only what
    /// DIFFERS from the shared policy, so carrying it across means "apply this
    /// profile to every fan, keep the differences I set" — which is what the
    /// picker looks like it does. Dropping it silently reset the fan pane.
    static func presetToApply(_ name: String) -> FanConfig? {
        guard let c = preset(name) else { return nil }
        return FanConfig.load().map { c.carryingSettings(from: $0) } ?? c
    }

    /// A preset replaces the shared policy. The battery curve and the per-fan
    /// layout are independent settings that happen to live in the same file, so
    /// they come across — a "fans" entry stores only what DIFFERS, which makes
    /// carrying it mean "apply this profile to every fan, keep my differences".
    ///
    /// Takes the source explicitly. Reading /etc/fanctl.json here instead threw
    /// away per-fan edits made in the pane but not yet applied: picking a preset
    /// collapsed the split the user had just set up.
    func carryingSettings(from other: FanConfig) -> FanConfig {
        var c = self
        // Only what THIS configuration leaves unsaid. Overwriting unconditionally
        // was right for a built-in preset (which defines neither) and wrong for a
        // saved profile that deliberately captured one — the same picker gesture
        // then kept or discarded a battery curve depending on whether the
        // profile happened to carry an unrelated "fans" array.
        if c.curve_battery == nil, let cb = other.curve_battery,
           FanConfig.curvePointsValid(cb) { c.curve_battery = cb }
        if c.fans == nil { c.fans = other.fans }
        return c
    }

    /// Which preset this matches, or nil for a hand-edited curve.
    ///
    /// Pure — six struct comparisons, no I/O. It used to call `preset(_:)`,
    /// which read /etc/fanctl.json for a battery curve that the next line then
    /// overwrote: six wasted synchronous reads per call, from a SwiftUI getter
    /// re-evaluated on every state change.
    var presetName: String? {
        // Identity is judged the same way selection works: a profile is "this
        // one" when everything it defines matches. Neither the battery curve nor
        // the per-fan layout is part of a preset's identity — comparing them made
        // every per-fan config "自定义", which the rule engine reads as "a human
        // chose this", so turning on per-fan control silently disabled every
        // automatic rule.
        for n in Preset.allCases where n.config.carryingSettings(from: self) == self {
            return n.rawValue
        }
        return nil
    }
}


/// Named strategies rather than arbitrary curves. Each is a different answer to
/// the same trade, and the numbers come from what was measured on this machine:
/// macOS holds ~2310 rpm (24% of range) flat from 65C to 107C, the idle hot spot
/// oscillates 64-74C, and a 4-round paired benchmark found the aggressive
/// profile 5.5C cooler with no measurable change in completion time and +0.15 W
/// of total system power.
///
/// The name, the curve and the one-line description are held together here on
/// purpose. They used to be a `presetNames` array, a `switch` over string
/// literals, and a separate `presetBlurb` dictionary in Settings.swift — three
/// lists that had to agree by hand. Renaming a preset dropped its blurb
/// silently, made `RuleSet.fallback` unresolvable (so the rule engine did
/// nothing, with no error anywhere), and crashed the settings pane on a
/// force-unwrapped `preset("降温优先")!`. All three are now compile errors.
///
/// The raw values are the on-disk strings in rules.json; decode through
/// `Preset(rawValue:)` so an unknown one is a nil, not a trap.
enum Preset: String, CaseIterable {
    // These rawValues are IDENTITY, not display text. They are written to
    // /etc/fanctl.json as `presetName`, to rules.json as `fallback` and as every
    // rule's target, and matched back by string equality. Localising them would
    // silently break every saved rule and every stored profile on an English
    // system — rules.json on this machine literally contains "恒速中档".
    //
    // Display goes through `label` below. Never render a rawValue.
    case quiet     = "静音"
    case nearStock = "接近原厂"
    case balanced  = "平衡"
    case cooling   = "降温优先"
    case steady    = "恒速中档"
    case training  = "训练模式"

    /// What a person sees. Separate from the rawValue for the reason above; the
    /// key here IS the Chinese, so an absent translation falls back to it.
    var label: String {
        switch self {
        case .quiet:     return String(localized: "静音")
        case .nearStock: return String(localized: "接近原厂")
        case .balanced:  return String(localized: "平衡")
        case .cooling:   return String(localized: "降温优先")
        case .steady:    return String(localized: "恒速中档")
        case .training:  return String(localized: "训练模式")
        }
    }

    /// The profile the app falls back to when there is nothing installed to read.
    static let `default` = Preset.cooling

    /// One line each, saying what the profile is FOR rather than restating its numbers.
    var blurb: String {
        switch self {
        case .quiet:     return String(localized: "尽量不介入,只在明显过热时才升速 —— 最接近安静,代价是温度最高")
        case .nearStock: return String(localized: "模仿 macOS 的策略,但不等到 108°C 才反应")
        case .balanced:  return String(localized: "中等介入点,噪音与温度折中")
        case .cooling:   return String(localized: "空闲静音,一有负载就顶上;实测比原厂低 5.5°C,性能无差异")
        case .steady:    return String(localized: "刻意做平:转速几乎不变,同样的平均转速下比忽快忽慢更不易察觉")
        case .training:  return String(localized: "长时间满载用:刚离开空闲带就介入,90°C 前到满转,临时提速 85%")
        }
    }

    /// Pure — no I/O. `FanConfig.presetToApply(_:)` is the variant that carries
    /// the installed battery curve across.
    var config: FanConfig {
        var c = FanConfig(poll_ms: 2000, sensors: ["Tp0*", "Tg0*"],
                          ema_alpha_up: 0.25, ema_alpha_down: 0.05,
                          ramp_rpm_per_s: 300, hysteresis_c: 4,
                          force_max_above_c: 96, precool_pct: 70,
                          min_duty_pct: 30, curve: [])
        switch self {
        case .quiet:
            // Stays out of the way until the machine is genuinely hot, then rises
            // slowly. Above stock wherever it is armed, but only just.
            c.curve = [[86, 0], [94, 35], [100, 65], [106, 100]]
            c.force_max_above_c = 107
            c.ramp_rpm_per_s = 200
        case .nearStock:
            // Mirrors what macOS does, with the one difference that matters: it
            // does not wait until 108C to react.
            c.curve = [[84, 0], [96, 30], [104, 60], [108, 100]]
            c.force_max_above_c = 109
        case .balanced:
            c.curve = [[77, 0], [85, 45], [91, 75], [97, 100]]
            c.force_max_above_c = 98
        case .cooling:
            c.curve = [[72, 0], [78, 40], [84, 70], [90, 90], [94, 100]]
            c.force_max_above_c = 96
        case .steady:
            // Deliberately flat: a fan that never changes speed is far less
            // noticeable than one that does, even at the same average RPM.
            c.curve = [[70, 0], [74, 45], [92, 48], [98, 100]]
            c.force_max_above_c = 99
            c.hysteresis_c = 6
        case .training:
            // For a long sustained load: engages just above the idle band and is
            // at full speed before the die reaches 90C.
            c.curve = [[74, 0], [78, 55], [84, 80], [90, 100]]
            c.force_max_above_c = 92
            c.precool_pct = 85
            c.ramp_rpm_per_s = 500
        }
        return c
    }
}
