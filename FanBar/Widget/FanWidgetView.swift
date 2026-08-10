// Notification Center widget — a small panel of cards, in the system-monitor
// idiom: each card is icon + title, a headline value on the right, then its own
// content. Sections keep unrelated numbers from reading as one list.
//
// Chart conventions. Two series (CPU, GPU) means a legend is mandatory and both
// are also direct-labelled, so identity is never carried by colour alone. The
// hues are categorical slots 1 and 2 from the reference palette, validated for
// light and dark surfaces (six checks, worst adjacent CVD ΔE 24.7 / 26.8 — the
// target is ≥ 8). Thin 1.5pt lines over soft fills, no grid, no axis furniture:
// a sparkline's job is shape; the numbers are read from the legend beneath it.
// Text wears ink tokens throughout; only the marks and their swatches are tinted.
//
// It never touches the SMC — a widget extension is sandboxed and cannot open
// AppleSMCKeysEndpoint. FanBar publishes status.json into this extension's own
// container. WidgetKit refreshes on a system budget, so the reading is minutes
// old by design; the age is shown rather than hidden.

import WidgetKit
import SwiftUI

struct FanEntry: TimelineEntry {
    let date: Date
    let snap: Snapshot?
}

struct Provider: TimelineProvider {
    private func load() -> FanEntry { FanEntry(date: Date(), snap: Shared.read()) }
    func placeholder(in context: Context) -> FanEntry { load() }
    func getSnapshot(in context: Context, completion: @escaping (FanEntry) -> Void) { completion(load()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<FanEntry>) -> Void) {
        // The deadline is only the fallback for when FanBar is not running to
        // push. While it is, its reloadTimelines call is what keeps this
        // current — measured, WidgetKit honours those immediately and does not
        // coalesce them at a 15 s cadence, so the app's floor is the real
        // control. Left long on purpose: when the app IS gone the data is stale
        // whatever we do, and AgeText keeps saying so without any reload.
        completion(Timeline(entries: [load()], policy: .after(Date().addingTimeInterval(300))))
    }
}

// MARK: - palette

enum Palette {
    /// Categorical slots 1 and 2. Both variants passed all six checks against
    /// their own surface; do not substitute by eye.
    static func cpu(_ dark: Bool) -> Color {
        dark ? Color(red: 0.224, green: 0.529, blue: 0.898)    // #3987e5
             : Color(red: 0.165, green: 0.471, blue: 0.839)    // #2a78d6
    }
    static func gpu(_ dark: Bool) -> Color {
        dark ? Color(red: 0.851, green: 0.349, blue: 0.149)    // #d95926
             : Color(red: 0.922, green: 0.408, blue: 0.204)    // #eb6834
    }
    /// Status, not a series: it always ships beside its own digits. Thresholds
    /// live in Model.swift's `Heat` so the detail widget shares them.
    static func heat(_ c: Double) -> Color {
        guard let t = Heat.tint(c) else { return .secondary }
        return Color(red: t.r, green: t.g, blue: t.b)
    }
}

// MARK: - type scale

/// The same four steps the detail widget uses. Sizes used to be chosen per call
/// site and bottomed out at 9pt in `.tertiary`; small and low-contrast compound,
/// and on a light background that combination hid every figure that carried a
/// unit — target rpm, drive wear, throttled share, curve range.
///
/// The floor is `caption`, and it is for text with no number in it.
enum WT {
    static let hero: CGFloat = 14      // the one headline figure per card
    static let title: CGFloat = 12     // card titles
    static let value: CGFloat = 11     // figures with units
    static let body: CGFloat = 10      // labels beside a figure
    static let caption: CGFloat = 9    // no-number text only
}

// MARK: - building blocks

/// How old the reading is — and it must be built from the DATE, not from a
/// string computed in `body`.
///
/// WidgetKit evaluates `body` once per timeline entry and archives the
/// rendering; `Date()` inside it freezes at that moment. The age was computed
/// that way, so it read 刚刚 permanently, no matter how stale the panel had
/// become — the reading looked current when it was minutes old, which is worse
/// than showing no age at all. `Text(_:style:.relative)` is the one construct
/// the system keeps ticking with no reload, so it stays true between pushes and
/// keeps counting even if FanBar stops running entirely.
/// Verified on this machine, macOS 27, zh-Hans: `.relative` renders "45秒",
/// "1分钟 30秒", "1小时 2分钟" — no direction word, so appending 前 is right and
/// does not produce 前前. (`.offset` is the one carrying a sign.)
///
/// It always emits TWO components, so this is much wider than the "刚刚" it
/// replaced, and widest exactly when it matters — FanBar gone, age in hours.
/// Hence no fixedSize and a negative layout priority: in the medium footer it
/// must yield to "fanctl 接管中", not truncate it.
private struct AgeText: View {
    let since: Date
    var size: CGFloat = WT.body
    /// The medium footer is the tightest row in the widget; there 前 is dropped
    /// so the interval itself survives rather than being elided into "2小时 2…前".
    var suffix = true
    var body: some View {
        HStack(spacing: 0) {
            // Right-aligned inside a box it does not control. A relative Text
            // reserves room for its WIDEST future value so the layout does not
            // twitch as it counts — sensible, but it left "22秒" at the left of
            // a box wide enough for "59分钟 59秒" and stranded 前 at the far
            // edge of the card. Aligning the glyphs to the trailing edge puts
            // them back against the suffix whatever width is reserved.
            //
            // Not reproducible in preview.sh: ImageRenderer draws the value it
            // has, not the space the live view reserves.
            Text(since, style: .relative)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            if suffix { Text("前") }
        }
        .font(.system(size: size)).monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1).minimumScaleFactor(0.8)
        .layoutPriority(-1)
    }
}

/// fan icon + rpm (or 停转) + duty. Rendered at two sizes in two cards; the only
/// real difference was the point sizes, and the large one additionally labels
/// the number "RPM".
private struct FanReadout: View {
    let fan: FanState
    var compact = false
    var showUnit = false
    private var s: CGFloat { compact ? 0 : 1 }      // one point bigger when not compact

    var body: some View {
        HStack(spacing: compact ? 5 : 5) {
            Image(systemName: "fanblades").font(.system(size: WT.caption + s))
                .foregroundStyle(.tertiary)
            Text(fan.stopped ? String(localized: "停转") : String(format: "%.0f", fan.actual))
                .font(.system(size: WT.value + 2 * s, weight: .medium, design: .rounded))
                .monospacedDigit().lineLimit(1).fixedSize()
            if showUnit && !fan.stopped {
                // fixedSize like its two siblings. Without it this is the only
                // flexible text in the row, so it absorbs every width shortfall
                // — and an English card title ("Temperature" for 温度) is wide
                // enough to squeeze it, at which point it wraps to R/P/M on
                // three lines and adds 46pt to the large layout, past the box.
                Text("RPM").font(.system(size: WT.body)).foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: compact ? 2 : 4)
            Text(String(format: "%.0f%%", fan.pct))
                .font(.system(size: WT.body + s, design: .rounded))
                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
    }
}

/// Who is driving the fans. Two cards drew this dot-plus-label by hand, and the
/// only difference was the dot's diameter and the text size.
private struct ControlDot: View {
    let manual: Bool
    var size: CGFloat = 5
    /// Drops the "fanctl " prefix. Inside the fanctl widget the word carries no
    /// information, and it costs ~40pt on the one row that does not have it:
    /// the medium footer, where a pressure badge left the age rendering as a
    /// bare "2…". The large StatusCard keeps the full form — it has the room,
    /// and there the word distinguishes fanctl from macOS at a glance.
    var compact = false
    var body: some View {
        HStack(spacing: size) {
            Circle().fill(manual ? Color.accentColor : Color.secondary)
                .frame(width: size, height: size)
            // BOTH branches. "系统自动" is four glyphs — wider than the compact
            // manual form — so shortening only the manual one left the row over
            // budget in exactly half of its states, which is the half an idle
            // machine is in.
            Text(manual ? (compact ? "接管中" : "fanctl 接管中")
                        : (compact ? "系统" : "系统自动"))
                .font(.system(size: size + 5)).foregroundStyle(.secondary)
        }
    }
}

/// A labelled bar with the two numbers that define it. Used capacity, used
/// memory — anything where "how much of the whole" is the question and the two
/// endpoints are worth naming.
private struct GaugeRow: View {
    let leading: String
    let trailing: String
    /// 0…1. Tinted by how full it is, on the same thresholds as the heat scale:
    /// a bar you have to read the number off is not doing its job.
    let fraction: Double
    var warnAbove: Double = 0.85

    private var tint: Color {
        fraction >= 0.95 ? Color(red: 0.89, green: 0.29, blue: 0.28)
            : fraction >= warnAbove ? Color(red: 0.93, green: 0.63, blue: 0.00)
            : .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(leading).font(.system(size: WT.body, weight: .medium, design: .rounded))
                    .monospacedDigit().lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                Text(trailing).font(.system(size: WT.body, design: .rounded))
                    .monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(height: 4)
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)), height: 4)
                }
            }
            .frame(height: 4)
        }
    }
}

/// Bytes and bytes-per-second, at the smallest unit that keeps the number short.
/// A panel that says "0.02 GB/s" is harder to read than one that says "20 MB/s".
enum Fmt {
    /// DECIMAL units — for storage, which is sold and reported (`df -H`, Finder)
    /// that way. Memory and swap are binary and must not use this: it turned a
    /// 16.00 GiB machine into "17GB".
    static func size(_ b: Double) -> String {
        b >= 1e12 ? String(format: "%.1f TB", b / 1e12)
            : b >= 1e9  ? String(format: "%.1f GB", b / 1e9)
            : b >= 1e6  ? String(format: "%.0f MB", b / 1e6)
            : String(format: "%.0f KB", b / 1e3)
    }
    /// Binary units — memory, swap.
    static func mem(_ b: Double) -> String {
        b >= 1_073_741_824 ? String(format: "%.1f GB", b / 1_073_741_824)
                           : String(format: "%.0f MB", b / 1_048_576)
    }
    static func rate(_ b: Double) -> String {
        b >= 1e6 ? String(format: "%.1f MB/s", b / 1e6)
            : b >= 1e3 ? String(format: "%.0f KB/s", b / 1e3)
            : "0 KB/s"
    }
}

/// CPU time split. Three stacked segments rather than three numbers: the shape
/// says "busy with what" at a glance, and idle is drawn too so the bar is always
/// full and the eye has a fixed frame of reference.
private struct LoadBar: View {
    let user: Double
    let system: Double

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                Capsule().fill(Color.accentColor)
                    .frame(width: geo.size.width * CGFloat(min(user, 100) / 100))
                Capsule().fill(Color(red: 0.89, green: 0.45, blue: 0.10))
                    .frame(width: geo.size.width * CGFloat(min(system, 100) / 100))
                Capsule().fill(.quaternary)
            }
        }
        .frame(height: 4)
    }
}

private struct Card<Content: View>: View {
    let icon: String
    let title: String
    var trailing: String? = nil
    var trailingColor: Color = .secondary
    /// When the trailing slot is the reading's age, pass the DATE, not a
    /// preformatted string — see `AgeText`.
    var trailingAge: Date? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: WT.value, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(title).font(.system(size: WT.title, weight: .semibold)).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: WT.hero, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(trailingColor)
                        .lineLimit(1).fixedSize()
                } else if let trailingAge {
                    AgeText(since: trailingAge, size: WT.value)
                }
            }
            content
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(.quaternary.opacity(0.45)))
    }
}

/// Two filled series on a shared scale. Never two y-axes: both are temperatures
/// in the same unit, so one scale is the honest encoding.
private struct Trend: View {
    let series: [(values: [Double], color: Color)]

    var body: some View {
        GeometryReader { geo in
            let all = series.flatMap(\.values)
            let lo = all.min() ?? 0, hi = all.max() ?? 1
            let span = Swift.max(hi - lo, 15)          // floor, or a quiet hour reads as noise
            let base = Swift.min(lo, hi - span)
            // ONE time base for every series. `step` used to be computed per
            // series, so two series of different length were drawn on different
            // scales while sharing an axis: after a sensor change (or a restart
            // that seeded only one of them) a 7-sample GPU line and a 47-sample
            // CPU line both spanned the full width, and a 1-sample series became
            // a flat full-width line asserting an hour of constant temperature
            // from two seconds of data. Series are right-aligned because the
            // last sample of each IS now; a shorter one starts further right.
            let longest = Swift.max(series.map(\.values.count).max() ?? 0, 2)
            let step = geo.size.width / CGFloat(longest - 1)
            ZStack {
                ForEach(Array(series.enumerated()), id: \.offset) { _, s in
                    let pts = s.values
                    let x0 = geo.size.width - CGFloat(pts.count - 1) * step
                    let y = { (v: Double) in
                        geo.size.height * (1 - CGFloat((v - base) / span)) * 0.9
                            + geo.size.height * 0.05
                    }
                    Path { p in
                        guard pts.count >= 2 else { return }
                        p.move(to: CGPoint(x: x0, y: geo.size.height))
                        for (i, v) in pts.enumerated() {
                            p.addLine(to: CGPoint(x: x0 + CGFloat(i) * step, y: y(v)))
                        }
                        p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [s.color.opacity(0.22), s.color.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                    Path { p in
                        // A single sample is a dot's worth of information and is
                        // drawn as nothing rather than as a full-width claim.
                        guard pts.count >= 2 else { return }
                        for (i, v) in pts.enumerated() {
                            let pt = CGPoint(x: x0 + CGFloat(i) * step, y: y(v))
                            i == 0 ? p.move(to: pt) : p.addLine(to: pt)
                        }
                    }
                    .stroke(s.color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                }
            }
        }
    }
}

/// The badge's colour. The wording is `Pressure.long`; shown only when the state
/// is NOT nominal, since a badge that is always present stops being read.
private func pressureTint(_ s: String) -> Color {
    switch s {
    case "fair":     return Color(red: 0.93, green: 0.63, blue: 0.00)
    case "serious":  return Color(red: 0.89, green: 0.45, blue: 0.10)
    case "critical": return Color(red: 0.89, green: 0.29, blue: 0.28)
    default:         return .secondary
    }
}

/// Legend and direct label in one row — identity never rests on colour alone.
private struct LegendRow: View {
    let color: Color, label: String, value: String
    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9)
            Text(label).font(.system(size: WT.value)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).font(.system(size: WT.value, weight: .medium, design: .rounded))
                .monospacedDigit().lineLimit(1).fixedSize()
        }
    }
}

/// Two label/value pairs on ONE line. Medium is ~141pt tall and every metric on
/// its own row simply does not fit — shrinking the type to make it fit produced
/// a card whose title was sheared off. Pairing related figures is the editorial
/// choice that actually buys the space.
///
/// No colour swatch, deliberately: a swatch means "this series is in the chart
/// above", and none of these are plotted.
private struct DualRow: View {
    let a: (String, String), b: (String, String)?
    var body: some View {
        HStack(spacing: 0) {
            cell(a)
            if let b {
                Spacer(minLength: 6)
                cell(b)
            }
        }
    }
    private func cell(_ p: (String, String)) -> some View {
        HStack(spacing: 4) {
            Text(p.0).font(.system(size: WT.body)).foregroundStyle(.secondary).fixedSize()
            Text(p.1).font(.system(size: WT.body, weight: .medium, design: .rounded))
                .monospacedDigit().lineLimit(1).fixedSize()
        }
    }
}

/// Duty within the fan's own range. The tick marks what macOS runs unaided —
/// without it, a bar at 24% and one at 70% look like the same kind of thing, and
/// "better than doing nothing" is invisible.
///
/// `stock` is nil until the daemon has measured this machine, and then there is
/// no tick. It used to be a constant (24.2%, from one MacBookPro18,3) drawn on
/// every Mac, which made the comparison confidently wrong exactly where the
/// widget is most persuasive: a small panel with no room to qualify anything.
private struct DutyBar: View {
    let pct: Double
    var stock: Double? = nil
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 4)
                Capsule().fill(.tint)
                    .frame(width: geo.size.width * CGFloat(min(max(pct, 0), 100) / 100), height: 4)
                if let stock {
                    Rectangle().fill(.secondary.opacity(0.75))
                        .frame(width: 1, height: 8)
                        .offset(x: geo.size.width * CGFloat(stock / 100))
                }
            }
            .frame(height: 8)
        }
        .frame(height: 8)
    }
}

// MARK: - cards

private enum CardSize { case small, medium, large }

private struct TempCard: View {
    /// One series per family that is CURRENTLY being read, falling back to the
    /// hottest series. Keyed on the live value rather than on whether the
    /// history array is empty: a history only grows, so a family that stops
    /// being read freezes instead of emptying.
    private var trendSeries: [([Double], Color)] {
        var out: [([Double], Color)] = []
        if snap.cpu != nil { out.append((snap.historyCPU, Palette.cpu(dark))) }
        if snap.gpu != nil { out.append((snap.historyGPU, Palette.gpu(dark))) }
        return out.isEmpty ? [(snap.history, Palette.heat(snap.hottest ?? 0))] : out
    }

    let snap: Snapshot
    let dark: Bool
    var size: CardSize = .medium

    var body: some View {
        // A DISTINCT KEY, and a deliberately short one. Card titles are
        // .fixedSize(): a title that does not fit widens the CARD, and the card
        // widens the row past the widget's bounds — it never truncates. 温度 is
        // two characters, "Temperature" is eleven, and translating it in place
        // pushed the small family 50pt over its 123pt box and cut the medium's
        // second card off at the edge. The short form is the only one that fits
        // beside the reading at every family size.
        Card(icon: "cpu", title: String(localized: "temp.card.title",
                                        defaultValue: "温度",
                                        comment: "Temperature card title; must fit beside the reading in a 123pt small widget"),
             trailing: snap.hottest.map { String(format: "%.1f°C", $0) },
             trailingColor: Palette.heat(snap.hottest ?? 0)) {
            VStack(alignment: .leading, spacing: 3) {
                // The real brand string, not a literal. This said "Apple M1 Pro"
                // on every machine — correct on the one it was written on, and
                // an outright lie on anyone else's, in the one place a widget
                // claims to be telling you about YOUR hardware. `sys.machine`
                // carries machdep.cpu.brand_string and is already in the JSON.
                if size == .large, let m = snap.sys?.machine, !m.isEmpty {
                    Text(m).font(.system(size: WT.body)).foregroundStyle(.secondary)
                }
                // The CPU/GPU pair when there is one, otherwise the hottest
                // series. A config steering off TCM*/Te0* — families calibrate
                // genuinely selects here — leaves both of those empty forever,
                // and the largest element on the panel was a blank rectangle
                // under a live headline temperature.
                Trend(series: trendSeries)
                .frame(minHeight: 26, maxHeight: size == .small ? 32 : .infinity)
                // Legend and chart are driven by the SAME predicate, per series.
                // They used to disagree: the chart tested whether the history
                // arrays were empty, the legend whether the value was nil. A
                // history only ever grows, so a family that stops being read
                // leaves a FROZEN line rather than an empty one — a sparkline
                // of yesterday's temperatures under a live headline, and it
                // survived restarts because the snapshot seeds it back.
                if let v = snap.cpu {
                    LegendRow(color: Palette.cpu(dark), label: "CPU",
                              value: String(format: "%.0f°", v))
                }
                if let v = snap.gpu {
                    LegendRow(color: Palette.gpu(dark), label: "GPU",
                              value: String(format: "%.0f°", v))
                }
                if snap.cpu == nil && snap.gpu == nil {
                    // Naming the key beats printing "CPU —" for a sensor that is
                    // neither: on such a config the FourCC is the only honest
                    // label available.
                    LegendRow(color: Palette.heat(snap.hottest ?? 0), label: snap.hottestKey,
                              value: snap.hottest.map { String(format: "%.0f°", $0) } ?? "—")
                }
                if size != .small, snap.driveTemp != nil || snap.batteryTemp != nil {
                    Divider().opacity(0.4)
                    // At large the drive has a card of its own, so repeating its
                    // temperature here would be the third place the same number
                    // appears. Battery has no card either way.
                    DualRow(a: (String(localized: "电池"),
                                snap.batteryTemp.map { String(format: "%.0f°", $0) } ?? "—"),
                            b: size == .large ? nil
                               : (String(localized: "硬盘"),
                                  snap.driveTemp.map { String(format: "%.0f°", $0) } ?? "—"))
                }
                if size == .small {
                    // Small has no room for a second card, but a fan widget that
                    // never shows an RPM is missing its own point.
                    Spacer(minLength: 4)
                    Divider().opacity(0.5)
                    ForEach(Array(snap.fans.enumerated()), id: \.offset) { i, f in
                        FanReadout(fan: f, compact: true)
                    }
                }
            }
        }
    }
}

private struct FansCard: View {
    let snap: Snapshot
    /// The reading's age, shown in the medium layout's footer. A Date, not a
    /// string — see `AgeText`.
    var footerAge: Date? = nil
    /// Drive wear and battery health. Off at large, where DiskCard shows the
    /// first and the footer the second.
    var showExtras = true
    /// Medium is only ~155pt tall; two fans with a target line each plus a footer
    /// overflows it and clips the card title. The target readout is the first
    /// thing to go — it is diagnostic detail, not the headline.
    var showTargets = true

    var body: some View {
        Card(icon: "fan", title: String(localized: "FAN")) {
            VStack(alignment: .leading, spacing: showTargets ? 9 : 5) {
                ForEach(Array(snap.fans.enumerated()), id: \.offset) { i, f in
                    VStack(alignment: .leading, spacing: 4) {
                        FanReadout(fan: f, showUnit: showTargets)
                        DutyBar(pct: f.pct, stock: Stock.dutyPct(snap, fan: i))
                        if showTargets {
                            // `manual`, not `stopped`. A released fan is not idle — macOS holds
                    // these flat at ~2500 rpm from 65C up — so keying on "actual < 1"
                    // labelled it 目标 N rpm, reading as fanctl's command when the
                    // number is F<i>Tg written by the system controller.
                    Text(f.manual ? String(format: String(localized: "目标 %.0f rpm"), f.target)
                                  : String(localized: "已交还系统"))
                                .font(.system(size: WT.body)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                // Only where there is no DiskCard — at large it owns the wear
                // figure. "已用", not "寿命": this is NVMe PERCENTAGE_USED, the
                // share of rated endurance CONSUMED, so 22 means 78 left.
                // Labelled "寿命" next to "电池 100%", which IS a remaining
                // figure, it read as "the drive is down to 22%" — the exact
                // opposite of the truth, on a health number.
                if showExtras, snap.drivePercentUsed != nil || snap.batteryHealth != nil {
                    Spacer(minLength: 1)
                    Divider().opacity(0.4)
                    DualRow(a: (String(localized: "硬盘已用"),
                                snap.drivePercentUsed.map { "\($0)%" } ?? "—"),
                            b: (String(localized: "电池约"),
                                snap.batteryHealth.map { "\($0)%" } ?? "—"))
                }
                Spacer(minLength: 0)
                if let footerAge {
                    Spacer(minLength: 2)
                    // Three things competing for 144.5pt. Measured: with a
                    // pressure badge present the row wanted 327pt against a
                    // 312.5pt card — it truncated 接管中 (which AgeText's own
                    // note says must never happen) at fair/critical, and at
                    // serious it collapsed the age to a bare ellipsis. The
                    // badge is the shortest form, the control state is bounded
                    // and wins the space, and the age yields last.
                    HStack(spacing: 4) {
                        ControlDot(manual: snap.fans.contains { $0.manual },
                                   compact: Pressure.isPressured(snap.thermalState))
                            .fixedSize()
                        if Pressure.isPressured(snap.thermalState) {
                            Text(Pressure.short(snap.thermalState))
                                .font(.system(size: WT.body, weight: .medium))
                                .fixedSize()
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Capsule().fill(pressureTint(snap.thermalState).opacity(0.2)))
                                .foregroundStyle(pressureTint(snap.thermalState))
                        }
                        Spacer(minLength: 2)
                        AgeText(since: footerAge, suffix: false)
                    }
                }
            }
        }
    }
}

/// Storage: the SSD's own temperature and wear beside how full it is. They
/// belong on one card because they answer the same question from two directions
/// — how much room is left, and how much life is left.
private struct DiskCard: View {
    let snap: Snapshot

    var body: some View {
        Card(icon: "internaldrive", title: snap.sys?.diskName.isEmpty == false
                                          ? snap.sys!.diskName : String(localized: "存储"),
             trailing: snap.driveTemp.map { String(format: "%.0f°C", $0) },
             trailingColor: Palette.heat(snap.driveTemp ?? 0)) {
            VStack(alignment: .leading, spacing: 5) {
                if let s = snap.sys, s.diskTotal > 0 {
                    GaugeRow(leading: String(localized: "可用 ") + Fmt.size(s.diskFree),
                             trailing: String(localized: "共 ") + Fmt.size(s.diskTotal),
                             fraction: 1 - s.diskFree / s.diskTotal)
                    HStack(spacing: 4) {
                        Text(String(localized: "R ") + Fmt.rate(s.diskRead))
                        Spacer(minLength: 4)
                        Text(String(localized: "W ") + Fmt.rate(s.diskWrite))
                    }
                    .font(.system(size: WT.body, design: .rounded))
                    .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                // PERCENTAGE_USED, spelled out. See the note in FansCard.
                if let u = snap.drivePercentUsed {
                    Text(String(format: String(localized: "已用寿命 %lld%%"), u)
                         + (snap.driveTBW.map { String(format: String(localized: "   写入 %.0f TB"), $0) } ?? ""))
                        .font(.system(size: WT.body)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// CPU time and memory. One card, because on this machine they are the two
/// numbers that explain a temperature — the fan curve reacts to heat, and this
/// is where the heat comes from.
private struct LoadCard: View {
    let snap: Snapshot

    var body: some View {
        Card(icon: "cpu", title: String(localized: "负载"),
             trailing: snap.sys.map { String(format: "%.0f%%", 100 - $0.cpuIdle) }) {
            VStack(alignment: .leading, spacing: 6) {
                if let s = snap.sys {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            LegendDot(color: .accentColor,
                                      label: String(localized: "cpu.user",
                                                    defaultValue: "用户",
                                                    comment: "User CPU time"),
                                      value: String(format: "%.0f%%", s.cpuUser))
                            Spacer(minLength: 4)
                            LegendDot(color: Color(red: 0.89, green: 0.45, blue: 0.10),
                                      // A DISTINCT KEY, because 系统 is two
                                      // different words here. Everywhere else in
                                      // this product it answers "who owns the
                                      // fans" and is rendered "macOS"; here it
                                      // is kernel CPU time and must be "System".
                                      // Sharing one key gave "User 45% macOS 12%".
                                      label: String(localized: "cpu.system",
                                                    defaultValue: "系统",
                                                    comment: "Kernel CPU time, beside the user share"),
                                      value: String(format: "%.0f%%", s.cpuSystem))
                        }
                        LoadBar(user: s.cpuUser, system: s.cpuSystem)
                    }
                    if s.memTotal > 0 {
                        GaugeRow(leading: String(localized: "内存 ") + Fmt.mem(s.memUsed),
                                 trailing: String(localized: "共 ") + Fmt.mem(s.memTotal),
                                 fraction: s.memUsed / s.memTotal)
                    }
                }
            }
        }
    }
}

private struct LegendDot: View {
    let color: Color
    let label: String
    let value: String
    var body: some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 6, height: 6)
            Text(label).font(.system(size: WT.body)).foregroundStyle(.secondary)
            Text(value).font(.system(size: WT.body, weight: .medium, design: .rounded))
                .monospacedDigit()
        }
        .lineLimit(1).fixedSize()
    }
}

private struct StatusCard: View {
    let snap: Snapshot
    let age: Date?

    private var pressure: String { Pressure.short(snap.thermalState) }

    var body: some View {
        Card(icon: "gauge.with.dots.needle.33percent", title: String(localized: "状态"),
             trailingAge: age) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // One definition of "what is happening", shared with the
                    // settings window (ControlStatus in Model.swift). This card
                    // was where the ladder was worked out; keeping a second copy
                    // here is how the two would start disagreeing.
                    let st = ControlStatus.of(snap)
                    ControlDot(manual: !st.released, size: 6)
                    Spacer()
                    Text(st.hold ?? st.headline)
                        .font(.system(size: WT.body))
                        .foregroundStyle(st.hold != nil ? Color.orange : Color.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                // Second line: figures with nowhere else to live. macOS's own
                // throttling verdict leads, because it is the one number that
                // says whether any of this is costing performance.
                HStack(spacing: 10) {
                    Text("热压力 \(pressure)")
                    Text("受限 \(Int(snap.pressureShare * 100))%")
                    // TBW moved to the disk card; battery has no card of its
                    // own, so its health lives here with its cycle count.
                    if let h = snap.batteryHealth { Text("电池约 \(h)%") }
                    if let c = snap.batteryCycles { Text("循环 \(c)次") }
                    Spacer()
                }
                .font(.system(size: WT.body)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

// MARK: - entry

struct FanWidgetView: View {
    @Environment(\.widgetFamily) private var envFamily
    @Environment(\.colorScheme) var scheme
    let entry: FanEntry
    /// Set only by the preview renderer; \.widgetFamily is read-only so it
    /// cannot be injected the usual way.
    var familyOverride: WidgetFamily? = nil
    private var family: WidgetFamily { familyOverride ?? envFamily }

    /// When the reading was taken. Handed to AgeText as a Date so the system can
    /// keep it ticking; formatting it here would freeze it at render time.
    private var age: Date? { entry.snap?.date }

    var body: some View {
        if let snap = entry.snap, !snap.fans.isEmpty {
            let dark = scheme == .dark
            switch family {
            case .systemSmall:
                TempCard(snap: snap, dark: dark, size: .small)
            case .systemLarge:
                // Two columns, four cards, one footer. The reference this is
                // modelled on fits five cards with detail rows, but it is a
                // free-floating panel; a Notification Center widget is fixed at
                // ~340x372pt, so each card gets roughly a third of that area and
                // the detail has to be chosen rather than included.
                //
                // What survives: the temperature chart (this is a fan tool, and
                // the trend is the thing the curve is judged by), fan state,
                // then load and storage — the two that explain a temperature.
                //
                // No network card. There was one, and it was written and never
                // placed — four cards plus the footer already fill the height,
                // and throughput explains nothing about heat. The figures are
                // still sampled and published in status.json.
                VStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        TempCard(snap: snap, dark: dark, size: .large)
                        FansCard(snap: snap, showExtras: false)
                    }
                    .layoutPriority(1)
                    HStack(alignment: .top, spacing: 8) {
                        LoadCard(snap: snap)
                        DiskCard(snap: snap)
                    }
                    StatusCard(snap: snap, age: age).fixedSize(horizontal: false, vertical: true)
                }
            default:
                HStack(alignment: .top, spacing: 8) {
                    TempCard(snap: snap, dark: dark, size: .medium)
                    // No 硬盘已用/电池约 row here. Measured: with it the medium
                    // layout wants 160pt in a 155pt family box and WidgetKit
                    // cuts the difference at its own rounded rect. Those two
                    // figures live on the large widget's DiskCard and in the
                    // detail widget; the fan speeds are what this size is for.
                    FansCard(snap: snap, footerAge: age,
                             showExtras: false, showTargets: false)
                }
            }
        } else {
            VStack(spacing: 5) {
                Image(systemName: "fan.slash").font(.title3).foregroundStyle(.tertiary)
                Text("无数据").font(.caption).foregroundStyle(.secondary)
                Text("请先启动 FanBar").font(.system(size: WT.body)).foregroundStyle(.secondary)
            }
        }
    }
}
