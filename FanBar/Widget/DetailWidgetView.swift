// The second widget: everything about the machine that is not the fans.
//
// Deliberately a different idiom from FanWidgetView's cards. The reference
// dashboards this follows are full-screen terminals — 966x750 and 1035x780 —
// against the 340x372pt a Notification Center widget actually gets, about a
// seventh of the area. Cards spend that budget on padding and titles; a
// monospace grid of thin bars spends it on numbers, and roughly doubles the
// rows that fit. The style is a consequence of the size limit, not a costume.
//
// What did NOT fit, so it is absent rather than crammed: per-core temperature
// (btop shows it; we have no per-core sensor mapping anyway), a scrolling
// process table, network history sparklines, disk-by-volume breakdown.

import WidgetKit
import SwiftUI

struct DetailProvider: TimelineProvider {
    private func load() -> FanEntry { FanEntry(date: Date(), snap: Shared.read()) }
    func placeholder(in context: Context) -> FanEntry { load() }
    func getSnapshot(in context: Context, completion: @escaping (FanEntry) -> Void) {
        completion(load())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<FanEntry>) -> Void) {
        // Same reasoning as the fan widget: the deadline is only the fallback
        // for when FanBar is not running to push.
        completion(Timeline(entries: [load()], policy: .after(Date().addingTimeInterval(300))))
    }
}

// MARK: - pieces

/// A thin horizontal meter. Segmented rather than continuous: at these widths a
/// solid capsule reads as one blob, and discrete cells give the eye something to
/// count without needing the number.
private struct Meter: View {
    let fraction: Double
    var cells: Int = 10
    var tint: Color = .accentColor
    var height: CGFloat = 5

    private var lit: Int { Int((min(max(fraction, 0), 1) * Double(cells)).rounded()) }

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(0..<cells, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < lit ? tint : Color.primary.opacity(0.12))
            }
        }
        .frame(height: height)
    }
}

private func heatTint(_ pct: Double) -> Color {
    switch pct {
    case ..<50:  return .accentColor
    case ..<80:  return Color(red: 0.93, green: 0.63, blue: 0.00)
    default:     return Color(red: 0.89, green: 0.29, blue: 0.28)
    }
}

/// A section's icon. Replaces the label-plus-hairline this used to draw for
/// every section: 总计 / 已用 / 进程 / 功率 / 磁盘 all said what the number
/// beside them already showed, and each cost a line of height and a fixed
/// column of width. An icon says the same thing in 11pt of square.
private struct Glyph: View {
    let name: String
    var size: CGFloat = 11
    var body: some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 14, alignment: .leading)
    }
}

/// One type scale for the whole panel, rather than a size argument chosen per
/// call site. The first version bottomed out at 8pt in `.tertiary`, which on a
/// light background is small AND low-contrast at the same time — the two
/// compound, and every line carrying a real number was in it.
///
/// `caption` is the floor now, and it is reserved for text that carries no
/// number. Anything with digits gets `body` or larger, in `.secondary` at worst.
private func mono(_ s: String, _ size: CGFloat = WT.body,
                  _ w: Font.Weight = .regular) -> Text {
    Text(s).font(.system(size: size, weight: w, design: .monospaced))
}

/// Memory and swap in GiB; the kernel reports them in binary units and so does
/// Activity Monitor. Dividing by 1e9 turned a 16.00 GiB machine into "17GB" and
/// 13.42 GB of memory in use into "14.4" — off by 7.4% against the number the
/// reader will compare it with.
private func gib(_ b: Double) -> String { String(format: "%.1f", b / 1_073_741_824) }

/// Storage in decimal GB, which is what the disk is sold in and what `df -H`
/// and the Finder report. The two units are NOT interchangeable and the same
/// helper cannot serve both.
private func gb(_ b: Double) -> String { String(format: "%.1f", b / 1e9) }

/// Compact enough for a process row: 9.5G, 640M.
private func memShort(_ b: Double) -> String {
    b >= 1_073_741_824 ? String(format: "%.1fG", b / 1_073_741_824)
                       : String(format: "%.0fM", b / 1_048_576)
}

private func batteryGlyph(_ s: Snapshot) -> String {
    guard let c = s.batteryCharge else { return s.onBattery ? "battery.50" : "powerplug" }
    if s.batteryCharging { return "battery.100percent.bolt" }
    switch c {
    case ..<15:  return "battery.0percent"
    case ..<40:  return "battery.25percent"
    case ..<65:  return "battery.50percent"
    case ..<90:  return "battery.75percent"
    default:     return "battery.100percent"
    }
}

private func uptimeText(_ s: Double) -> String {
    let d = Int(s / 86400), h = Int(s.truncatingRemainder(dividingBy: 86400) / 3600)
    return d > 0
        ? String(format: String(localized: "%lld天%lld小时"), d, h)
        : String(format: String(localized: "%lld小时%lld分"), h,
                 Int(s.truncatingRemainder(dividingBy: 3600) / 60))
}

// MARK: - view

struct DetailWidgetView: View {
    @Environment(\.widgetFamily) private var envFamily
    let entry: FanEntry
    /// Set only by the preview renderer; \.widgetFamily is read-only.
    var familyOverride: WidgetFamily? = nil
    private var family: WidgetFamily { familyOverride ?? envFamily }

    private var large: Bool { family == .systemLarge }

    var body: some View {
        if let snap = entry.snap, let sys = snap.sys {
            // Budgeted by row, not by hope. Medium is ~141pt tall, which at
            // these sizes is about ten rows: the identity line, the CPU block
            // and one memory bar fill it exactly, so everything else is large-
            // only. The first attempt showed the same content at both sizes and
            // medium clipped its header AND its last section.
            VStack(alignment: .leading, spacing: large ? 7 : 4) {
                header(snap, sys)
                cpu(sys)
                memory(sys)
                if large {
                    // Fixed-height sections first, variable-length list LAST.
                    // The process list is 0-5 rows depending on what happens to
                    // be busy; with it in the middle, the power/disk/network
                    // rows moved every time that count changed. A panel read at
                    // a glance should keep things where they were, so the one
                    // section that breathes is the one at the bottom, growing
                    // into empty space instead of pushing anything.
                    Spacer(minLength: 2)
                    footer(snap, sys)
                    Spacer(minLength: 2)
                    processes(sys)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(spacing: 5) {
                Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                    .font(.title3).foregroundStyle(.tertiary)
                mono(String(localized: "FanBar 未运行"), 10).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // Identity, once, in the smallest type on the panel — it never changes, so
    // it should never compete for attention with the numbers that do.
    private func header(_ snap: Snapshot, _ sys: SysStats) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Circle()
                    .fill(Pressure.isPressured(snap.thermalState)
                          ? Color(red: 0.93, green: 0.63, blue: 0)
                          : Color(red: 0.05, green: 0.64, blue: 0.05))
                    .frame(width: 5, height: 5)
                mono(sys.machine.isEmpty ? "Mac" : sys.machine, WT.title, .semibold).lineLimit(1)
                Spacer(minLength: 4)
                // The age lives on THIS line, which carries only a name and a
                // temperature and has room to spare. Sharing the identity line
                // below cost the uptime: a live Text(_:style:) reserves width
                // for its widest future value — wider than the "59分钟 59秒" I
                // sized against — and the identity text, having no fixedSize,
                // was the one that gave way. It rendered "macOS 27.0 · ·".
                HStack(spacing: 0) {
                    Text(snap.date, style: .relative)
                        .multilineTextAlignment(.trailing)
                    Text("前")
                }
                .font(.system(size: WT.caption, design: .monospaced))
                .monospacedDigit().foregroundStyle(.tertiary)
                .lineLimit(1).layoutPriority(-1)
                if let h = snap.hottest {
                    mono(String(format: "%.0f°C", h), WT.title, .semibold)
                        .foregroundStyle(Palette.heat(h))
                }
            }
            // Identity and age on one line. The age had a row of its own, which
            // at 15pt was a fifth of the overrun measured below; this line
            // already existed and had room. Still present because the reading
            // is stale by design and a per-core chart with no age is the one
            // most likely to be believed.
            if large {
                mono(String(format: String(localized: "%lld核 · "), sys.cores.count)
                     + "\(Int((sys.memTotal / 1_073_741_824).rounded()))GB · "
                     + String(format: String(localized: "macOS %@ · 已开机 %@"),
                              sys.osVersion, uptimeText(sys.uptime)), WT.caption)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func cpu(_ sys: SysStats) -> some View {
        let busy = 100 - sys.cpuIdle
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Glyph(name: "cpu")
                Meter(fraction: busy / 100, tint: heatTint(busy))
                mono(String(format: "%3.0f%%", busy), WT.title, .semibold).monospacedDigit().fixedSize()
            }
            if sys.load.count == 3 {
                mono(String(format: String(localized: "负载 %.2f · %.2f · %.2f"),
                            sys.load[0], sys.load[1], sys.load[2]), WT.body)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            // Two columns of cores. Four rows for eight cores is the most this
            // layout can spend here without pushing the process list out.
            // Measured with NSHostingView.fittingSize against Apple's documented
            // macOS widget sizes (329x155 / 329x345 less 16pt margins): the
            // two-column grid needs 4 rows ~= 61pt, which put medium 18pt over
            // its box. Medium gets one row of bare meters instead — the shape of
            // the load is still there, the per-core numbers are a large-only
            // luxury.
            let n = sys.cores.count
            if large {
                let rows = (n + 1) / 2
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 8) {
                        core(sys, r)
                        if r + rows < n { core(sys, r + rows) } else { Spacer() }
                    }
                }
            } else if n > 0 {
                HStack(spacing: 3) {
                    ForEach(0..<n, id: \.self) { i in
                        Meter(fraction: sys.cores[i] / 100, cells: 3,
                              tint: heatTint(sys.cores[i]), height: 4)
                    }
                }
            }
        }
    }

    private func core(_ sys: SysStats, _ i: Int) -> some View {
        HStack(spacing: 4) {
            mono("C\(i)", WT.value).foregroundStyle(.secondary).fixedSize()
            Meter(fraction: sys.cores[i] / 100, cells: 6,
                  tint: heatTint(sys.cores[i]), height: 4)
            mono(String(format: "%2.0f", sys.cores[i]), WT.value)
                .monospacedDigit().fixedSize()
        }
    }

    private func memory(_ sys: SysStats) -> some View {
        let frac = sys.memTotal > 0 ? sys.memUsed / sys.memTotal : 0
        // Tinted by SWAP, not by the used share. macOS fills memory on purpose,
        // so 84% used is ordinary and coding it red trains the reader to ignore
        // the colour. Swap in use is the thing that actually means trouble.
        let tint: Color = sys.swapUsed < 1e9 ? .accentColor
            : sys.swapUsed < 4e9 ? Color(red: 0.93, green: 0.63, blue: 0.00)
            : Color(red: 0.89, green: 0.29, blue: 0.28)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Glyph(name: "memorychip")
                Meter(fraction: frac, tint: tint)
                mono(String(format: "%3.0f%%", frac * 100), WT.title, .semibold)
                    .monospacedDigit().fixedSize()
            }
            if true {
                HStack(spacing: 4) {
                    mono("\(gib(sys.memUsed)) / \(gib(sys.memTotal)) GB", WT.body)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    // An ABSOLUTE amount, with no denominator. macOS has no swap
                    // partition: the kernel creates swapfiles in
                    // /System/Volumes/VM on demand and deletes them again, so
                    // `vm.swapusage`'s total is merely how much it has allocated
                    // right now — measured drifting 8.6 → 6.4 → 7.0 → 8.0 → 12.0
                    // GB within one session, and sitting at 97% used because
                    // that is how the kernel keeps it. Printing "6.7 / 8.0 GB"
                    // implied a ceiling that does not exist; the real ceiling is
                    // free disk space.
                    if sys.swapUsed > 0 {
                        mono(String(format: String(localized: "交换 %@ GB"),
                                    gib(sys.swapUsed)), WT.body)
                            .foregroundStyle(sys.swapUsed >= 1e9 ? AnyShapeStyle(tint)
                                                                 : AnyShapeStyle(.secondary))
                    }
                }
                .lineLimit(1)
            }
        }
    }

    private func processes(_ sys: SysStats) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // "你的" is not modesty: proc_pid_rusage refuses other users'
            // processes, so WindowServer — usually the busiest thing on a Mac —
            // is structurally invisible here. Calling this a system-wide top
            // list would be a lie the layout tells for free.
            if sys.topProcs.isEmpty {
                HStack(spacing: 6) {
                    Glyph(name: "list.bullet", size: 10)
                    mono(String(localized: "无明显占用(仅当前用户)"), WT.body)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(Array(sys.topProcs.enumerated()), id: \.element.id) { i, p in
                    HStack(spacing: 6) {
                        // The glyph marks the section once; the rows under it
                        // align to the same column without repeating it.
                        if i == 0 { Glyph(name: "list.bullet", size: 10) }
                        else { Color.clear.frame(width: 14, height: 1) }
                        mono(p.name, WT.value).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        // Memory as well as CPU, because they answer different
                        // questions and this machine is swapping 7.9GB — the
                        // figure came free from the rusage call already made.
                        // Only when the name is ONE process. Summing
                        // ri_phys_footprint over 44 Chrome renderers printed
                        // "3.8G", a row Activity Monitor never shows — the
                        // largest single renderer is ~690MB. Summing CPU is
                        // defensible ("what is this program costing me");
                        // summing footprint is a number the reader cannot
                        // reconstruct anywhere.
                        if p.mem > 0, p.count <= 1 {
                            mono(memShort(p.mem), WT.value).monospacedDigit()
                                .foregroundStyle(.secondary).fixedSize()
                        } else if p.count > 1 {
                            mono("×\(p.count)", WT.value).monospacedDigit()
                                .foregroundStyle(.tertiary).fixedSize()
                        }
                        // >100% is not an error: it is percent of ONE core, the
                        // convention Activity Monitor uses too, so a process
                        // with several busy threads exceeds it.
                        mono(String(format: "%.0f%%", p.cpu), WT.value, .medium)
                            .monospacedDigit().fixedSize().frame(width: 40, alignment: .trailing)
                    }
                }
            }
        }
    }

    /// Power, storage and network — one icon-led row each, where they used to
    /// take two rows apiece under a title.
    private func footer(_ snap: Snapshot, _ sys: SysStats) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Glyph(name: "bolt.fill", size: 10)
                if let w = snap.systemW { mono(String(format: "%.1fW", w), WT.body, .medium) }
                if let w = snap.socW {
                    mono(String(format: "SoC %.1fW", w), WT.body).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                // The battery glyph shows the CHARGE, and the health figure is
                // spelled out. A bare percentage beside a power icon reads as
                // charge whatever it actually is — this panel showed 100% health
                // while the battery sat at 80%.
                Image(systemName: batteryGlyph(snap))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                if let c = snap.batteryCharge {
                    mono("\(c)%", WT.body, .medium)
                } else {
                    mono(snap.onBattery ? String(localized: "电池") : String(localized: "外接"),
                         WT.body).foregroundStyle(.secondary)
                }
                if let h = snap.batteryHealth {
                    mono(String(format: String(localized: "容量约%lld%%"), h), WT.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            HStack(spacing: 6) {
                Glyph(name: "internaldrive", size: 10)
                mono("R \(Fmt.rate(sys.diskRead))  W \(Fmt.rate(sys.diskWrite))", WT.body)
                Spacer(minLength: 4)
                if sys.diskTotal > 0 {
                    mono("\(gb(sys.diskFree)) / \(gb(sys.diskTotal)) GB", WT.body)
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 6) {
                Glyph(name: "wifi", size: 10)
                mono("↓\(Fmt.rate(sys.netDown))  ↑\(Fmt.rate(sys.netUp))", WT.body)
                Spacer(minLength: 4)
                mono(sys.netIP.isEmpty ? String(localized: "未连接") : sys.netIP, WT.body)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.secondary).lineLimit(1)
        }
    }
}


// Fmt, the WT type scale and Palette all come from FanWidgetView; the colour
// thresholds themselves live in Model.swift's `Heat`. Nothing is duplicated.
