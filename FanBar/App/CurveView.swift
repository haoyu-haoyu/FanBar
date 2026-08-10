// The curve editor pane.
//
// Chart conventions: one series, so no legend — the heading names it. Thin line,
// markers large enough to grab, recessive grid. The dashed rule is a REFERENCE,
// not a second series: it marks what macOS does on its own, which is the only
// number that makes a curve point meaningful. Text stays in ink tokens; the
// accent colour is carried by the marks alone.
//
// A pane rather than a section of SettingsView, matching FansView and
// SensorsView: it was the one pane the offscreen renderer could not host on its
// own, so it was also the one whose per-fan layout could not be looked at.

import SwiftUI
import Charts

// 110, not 105. Two shipped presets end past 105 — 静音 at 106C and 接近原厂
// at 108C — so their last point was drawn off the right edge, `addPoint`'s
// `last[0] < TEMP_MAX - 1` guard made an ENABLED + button do nothing, and
// grabbing near the corner silently rewrote 106 to 105. 110 matches the
// 强制满转 slider's own ceiling; the daemon accepts up to 150.
private let TEMP_MIN = 60.0, TEMP_MAX = 110.0

struct CurveView: View {
    @Binding var cfg: FanConfig
    /// The profile picker and its menu live in the pane's own header, because
    /// what a profile names IS a curve plus its parameters.
    @ViewBuilder var profilePicker: () -> AnyView
    /// Which tab opens first. Exists so the offscreen renderer can look at the
    /// battery editor at all — it is otherwise reachable only by clicking, and
    /// every layout defect in this project was found by looking, never by
    /// reading. Defaulted, so no production caller has to know about it.
    var startOnBattery = false

    @State private var dragging: Int?
    /// Which of the two curves is on screen. The daemon keeps a second curve per
    /// fan and switches to it whenever the machine is unplugged and it has at
    /// least two points (`control_step`); until now it could only be written by
    /// hand-editing /etc/fanctl.json, which is where two of this project's bugs
    /// came from.
    @State private var editingBattery = false
    @State private var dropBatteryCurve = false


    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("风扇曲线").font(.title3.weight(.semibold))
                Spacer()
                profilePicker()
            }
            curveSection
            Divider()
            parameters
        }
        .onAppear { if startOnBattery { editingBattery = true } }
        .confirmationDialog("删除电池曲线?", isPresented: $dropBatteryCurve) {
            Button("删除", role: .destructive) { removeBatteryCurve() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(cfg.isUniform
                 ? "删除后,电池供电时将沿用外接电源的曲线。"
                 : "配置格式无法表达「单独一把风扇没有电池曲线」,所以这会删掉所有风扇的电池曲线。")
        }
    }


    /// -1 means the shared curve. Owned by the shell, not by this view: panes
    /// live in a `switch`, so CurveView is rebuilt on every sidebar click and a
    /// `@State` here reset to -1 — one round trip and the pane silently forgot
    /// which fan you were looking at. It is also how the fans pane hands over.
    @Binding var editingFan: Int
    /// Live measurements, for the stock reference line. Optional because the
    /// offscreen renderer has none — and because the line must simply be absent
    /// when nothing has been measured, rather than fall back to a number.
    var snap: Snapshot? = nil

    /// Clamped to the array that exists right now: `editingFan` outlives a
    /// profile switch that shortens `fans`, and the segmented control has no
    /// tag for -1 — so it rendered with nothing selected while every drag went
    /// to fan 1.
    private var targetFan: Int {
        guard !cfg.isUniform else { return -1 }
        return min(max(editingFan, 0), (cfg.fans?.count ?? 1) - 1)
    }

    /// What macOS itself holds this fan at, or nil where nothing is measured.
    ///
    /// `targetFan` is -1 in uniform mode, meaning "every fan the same"; fan 0 is
    /// the right representative there, because that is the fan the curve is
    /// drawn in the duty units of.
    private var stockPct: Double? {
        guard let s = snap else { return nil }
        return Stock.dutyPct(s, fan: targetFan < 0 ? 0 : targetFan)
    }

    private var stockLabel: String {
        guard let s = snap,
              let rpm = Stock.rpm(s, fan: targetFan < 0 ? 0 : targetFan)
        else { return String(localized: "macOS 原厂") }
        // Short enough to sit left of the curve's riser. The longer form
        // ("macOS 原厂 ~N rpm(本机实测)") ran under the vertical segment at the
        // foot and was read through a blue line. 实测 is the word that must
        // survive: it is the difference between this line and the constant it
        // replaced.
        return String(format: String(localized: "原厂实测 %.0f rpm"), rpm)
    }

    /// The curve on screen. Reads and writes route to the same place, so the
    /// chart, the point editor and the drag handler cannot disagree about which
    /// fan they are editing — which they would if each reached for `cfg.curve`.
    private var curve: [[Double]] {
        get {
            let r = targetFan < 0 ? nil : cfg.resolved(targetFan)
            if editingBattery {
                return (r?.curve_battery ?? cfg.curve_battery) ?? []
            }
            return r?.curve ?? cfg.curve
        }
        nonmutating set {
            if targetFan < 0 {
                if editingBattery { cfg.curve_battery = newValue.isEmpty ? nil : newValue }
                else { cfg.curve = newValue }
            } else {
                var r = cfg.resolved(targetFan)
                if editingBattery { r.curve_battery = newValue.isEmpty ? nil : newValue }
                else { r.curve = newValue }
                cfg.setFan(targetFan, r, of: cfg.fans?.count ?? 1)
            }
        }
    }

    /// Removes the battery curve from wherever it actually lives.
    ///
    /// `FanOverride.curve_battery == nil` means INHERIT, not "none" — and the
    /// daemon's `parse_fan` has the same gap: a key that is absent is a key
    /// that does not override. So there is no way to say "this fan has no
    /// battery curve while the machine does", and writing nil into an override
    /// silently re-inherited the curve the user had just deleted. Deleting
    /// therefore removes it everywhere, which is the only state the config
    /// format can actually represent.
    private func removeBatteryCurve() {
        cfg.curve_battery = nil
        cfg.fans = cfg.fans?.map { var o = $0; o.curve_battery = nil; return o }
        editingBattery = false
    }

    /// Whether the fan on screen has a battery curve at all. Absent is the
    /// normal state and means "use the same curve on battery".
    private var hasBatteryCurve: Bool {
        let c = targetFan < 0 ? cfg.curve_battery : cfg.resolved(targetFan).curve_battery
        return (c?.count ?? 0) >= 2
    }

    private var powerTabs: some View {
        HStack(spacing: 10) {
            Picker("", selection: $editingBattery) {
                Text("外接电源").tag(false)
                Text("电池").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 180)

            if editingBattery {
                if hasBatteryCurve {
                    Button("删除电池曲线", role: .destructive) { dropBatteryCurve = true }
                        .buttonStyle(.link).font(.caption)
                } else {
                    Text("电池上沿用外接电源的曲线").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    /// Shown instead of the chart when the battery tab is selected and no
    /// battery curve exists. Seeding from the mains curve rather than from a
    /// default means the first edit is a small change to something the user
    /// already chose.
    private var seedBatteryCurve: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("这把风扇在电池供电时沿用外接电源的曲线。")
                .font(.callout).foregroundStyle(.secondary)
            Text("单独设一条,通常是为了在电池上更安静 —— 代价是温度更高。守护进程只在电池曲线至少有两个点时才会切换。")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Button("从当前曲线复制一条电池曲线") {
                let base = targetFan < 0 ? cfg.curve : cfg.resolved(targetFan).curve
                guard base.count >= 2 else { return }
                curve = base
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fanTabs: some View {
        HStack(spacing: 10) {
            Picker("", selection: Binding(get: { targetFan },
                                          set: { editingFan = $0 })) {
                ForEach(0..<(cfg.fans?.count ?? 1), id: \.self) { i in
                    Text(cfg.resolved(i).name.isEmpty
                         ? String(format: String(localized: "风扇 %lld"), i + 1)
                         : cfg.resolved(i).name).tag(i)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)

            Spacer()
        }
    }

    /// A curve drawn for a fan that is not following one is a picture of
    /// nothing. This was gated on the per-fan case and so was absent in the
    /// commonest one: a single card switched to 定速, whose chart still looked
    /// live and still responded to dragging.
    @ViewBuilder private var notACurveNotice: some View {
        let m = cfg.resolved(max(targetFan, 0)).mode
        if m != .curve {
            Label(targetFan < 0 ? "风扇当前是「\(m.label)」,下面的曲线不生效"
                                : "这把风扇当前是「\(m.label)」,下面的曲线不生效",
                  systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    // MARK: - chart

    /// The chart's x range. Widened to contain the curve rather than fixed at
    /// 60–110: a point outside the domain is drawn nowhere, which makes it
    /// impossible to grab and silently un-editable — and `addPoint`'s
    /// `last[0] < xHi - 1` guard then leaves an ENABLED + button doing nothing.
    /// Reachable from any hand-edited config, and from 全速模式's own
    /// [[40,100],[120,100]].
    private var xLo: Double {
        Swift.min(TEMP_MIN, (points.map(\.t).min() ?? TEMP_MIN) - 2)
    }
    private var xHi: Double {
        Swift.max(TEMP_MAX, (points.map(\.t).max() ?? TEMP_MAX) + 2)
    }

    private var curveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !cfg.isUniform { fanTabs }
            powerTabs
            notACurveNotice
            if editingBattery && !hasBatteryCurve {
                seedBatteryCurve
            } else {
            Chart {
                // Only when it has actually been measured on THIS machine. The
                // line used to be drawn unconditionally from a constant taken
                // off one MacBookPro18,3 — on anyone else's Mac it was a
                // labelled, authoritative-looking answer to "is this worth
                // installing" that happened to be about different hardware.
                if let pct = stockPct {
                    RuleMark(y: .value("原厂", pct))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary.opacity(0.55))
                        .annotation(position: .top, alignment: .leading) {
                            Text(stockLabel).font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                }

                // Left of the foot the fan is HANDED BACK, not run slowly:
                // curve_pct_of returns the first point's value, 0 means duty 0
                // means step aside. On 静音 that is 52% of the chart width, and
                // it was drawn as blank space.
                if let foot = points.first?.t, foot > xLo, (points.first?.p ?? 1) == 0 {
                    RectangleMark(xStart: .value("t", xLo), xEnd: .value("t", foot),
                                  yStart: .value("p", 0), yEnd: .value("p", 100))
                        .foregroundStyle(Color.secondary.opacity(0.07))
                        // INSIDE the band, top-left. It was at the top, which
                        // collided with the 外接电源/电池 tabs immediately above
                        // the chart; moving it to the bottom traded that for a
                        // collision with the x-axis labels, and "低于 72°:交还给
                        // macOS" was rendered directly on top of the 60° tick —
                        // two strings of live text superimposed, in the pane
                        // people spend the most time in. Overlaying it on the
                        // band itself is the only anchor that touches neither.
                        .annotation(position: .overlay, alignment: .topLeading) {
                            Text("低于 \(Int(foot))°:交还给 macOS")
                                .font(.system(size: 9)).foregroundStyle(.secondary)
                                .padding(.leading, 4).padding(.top, 3)
                        }
                }

                // Above this the curve is ignored entirely. It latches, so the
                // exit temperature is hysteresis_c lower — the number that
                // actually decides when the fans come back down.
                if forceMaxT > xLo, forceMaxT < xHi {
                    RuleMark(x: .value("强制满转", forceMaxT))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                        .foregroundStyle(Color.orange.opacity(0.7))
                        .annotation(position: .top, alignment: .trailing) {
                            Text("\(Int(forceMaxT))° 强制满转,降到 \(Int(forceMaxT - cfg.hysteresis_c))° 以下才退出")
                                .font(.system(size: 9)).foregroundStyle(.orange)
                        }
                }

                // The band the duty can never enter once a fan is armed.
                if floorPct > 0 {
                    RectangleMark(xStart: .value("t", xLo), xEnd: .value("t", xHi),
                                  yStart: .value("p", 0), yEnd: .value("p", floorPct))
                        .foregroundStyle(Color.accentColor.opacity(0.07))
                        .annotation(position: .bottom, alignment: .trailing) {
                            Text("下限 \(Int(floorPct))%")
                                .font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                }

                // What the daemon actually commands. Solid, because it is the
                // truth; the editable curve is the dashed one under it.
                ForEach(Array(effectivePoints.enumerated()), id: \.offset) { _, pt in
                    LineMark(x: .value("温度", pt.t), y: .value("占空比", pt.p),
                             series: .value("s", "生效"))
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .foregroundStyle(Color.accentColor)
                }

                ForEach(Array(points.enumerated()), id: \.offset) { i, pt in
                    LineMark(x: .value("温度", pt.t), y: .value("占空比", pt.p),
                             series: .value("s", "曲线"))
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .foregroundStyle(Color.accentColor.opacity(0.45))
                    PointMark(x: .value("温度", pt.t), y: .value("占空比", pt.p))
                        .symbolSize(dragging == i ? 130 : 80)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .chartXScale(domain: xLo...xHi)
            .chartYScale(domain: 0...100)
            .chartXAxis {
                AxisMarks(values: .stride(by: 10)) { v in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d))°") } }
                }
            }
            .chartYAxis {
                // Three, not five. The stock reference sits at 24.2% and the
                // floor at 30%; a 25% gridline lands between them and the three
                // near-horizontal lines smear into one.
                AxisMarks(values: [0, 50, 100]) { v in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d))%") } }
                }
            }
            .frame(minHeight: 190, maxHeight: .infinity)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { drag(at: $0.location, proxy: proxy, geo: geo) }
                            .onEnded { _ in dragging = nil; normalise() })
                }
            }

            // Same guard as the write path. `dragging` indexes `points`, which
            // is compactMapped and so SHORTER than `curve` when a row is
            // malformed — an `i < curve.count` test therefore lets `curve[i]`
            // be a one-element row, and reading `[1]` took the app down.
            Text(dragging.flatMap { i -> String? in
                    guard i < curve.count, curve[i].count == 2 else { return nil }
                    return String(format: String(localized: "点 %lld:  %lld°C → %lld%%"),
                                  i + 1, Int(curve[i][0]), Int(curve[i][1])) }
                 ?? (editingBattery
                     // The preset blurb describes the MAINS curve — it was
                     // being shown under the battery chart, where it claims a
                     // measurement that was made on the other curve.
                     ? String(localized: "仅在电池供电时生效;首点必须为 0%(交还系统),占空比不得随温度下降")
                     : (cfg.presetName.flatMap { Preset(rawValue: $0)?.blurb } ??
                        String(localized: "拖动圆点调整;首点必须为 0%(交还系统),占空比不得随温度下降"))))
                .font(.caption).foregroundStyle(.secondary)
                .frame(height: 14)

            pointEditor
            }
        }
    }

    private func drag(at loc: CGPoint, proxy: ChartProxy, geo: GeometryProxy) {
        guard let frame = proxy.plotFrame else { return }
        let plot = geo[frame]
        guard let t: Double = proxy.value(atX: loc.x - plot.origin.x),
              let p: Double = proxy.value(atY: loc.y - plot.origin.y) else { return }

        // Refused up front rather than after the grab: `dragging` was being set
        // first and rejected later, so the caption then rendered against an
        // index the write path had already declined to use.
        guard curve.count == points.count, curve.allSatisfy({ $0.count == 2 }) else { return }
        if dragging == nil {
            // Grab the nearest point, measured in plot space so the x and y axes
            // weigh equally regardless of their different units.
            let pts = points
            guard !pts.isEmpty else { return }
            let nx = { (v: Double) in (v - xLo) / (xHi - xLo) }
            let best = pts.indices.min { a, b in
                let da = pow(nx(pts[a].t) - nx(t), 2) + pow((pts[a].p - p) / 100, 2)
                let db = pow(nx(pts[b].t) - nx(t), 2) + pow((pts[b].p - p) / 100, 2)
                return da < db
            }
            guard let best, pow(nx(pts[best].t) - nx(t), 2)
                           + pow((pts[best].p - p) / 100, 2) < 0.02 else { return }
            dragging = best
        }
        guard let i = dragging else { return }

        // Temperatures must stay strictly ordered and duty non-decreasing, or the
        // daemon would reject the whole curve on apply.
        var c = curve
        // `dragging` indexes `points`, which is compactMapped — a malformed row
        // makes it SHORTER than `curve`, so the two indices are not the same
        // and every row here could be the wrong one, or a one-element row that
        // traps on `c[i][1]`. A curve the daemon would reject is drawn but not
        // editable; 应用 is already greyed out for it.
        guard i < c.count else { return }
        let lowT = i == 0 ? xLo : c[i-1][0] + 1
        let highT = i == c.count - 1 ? xHi : c[i+1][0] - 1
        let lowP = i == 0 ? 0 : c[i-1][1]
        let highP = i == c.count - 1 ? 100 : c[i+1][1]

        c[i][0] = (t.clamped(lowT, highT)).rounded()
        c[i][1] = i == 0 ? 0 : (p.clamped(lowP, highP)).rounded()
        curve = c
    }

    private func normalise() {
        var c = curve
        if let first = c.first, first.count == 2 { c[0][1] = 0; curve = c }   // foot must release, not idle at minimum
    }

    /// The floor this fan's duty is actually held to. `min_duty_pct` as rpm is
    /// shown on the fan card; here it is a percentage, which is what the y axis
    /// speaks.
    /// This fan's force-max threshold, resolved the same way the floor is.
    private var forceMaxT: Double {
        targetFan < 0 ? cfg.force_max_above_c : cfg.resolved(targetFan).force_max_above_c
    }

    private var floorPct: Double {
        targetFan < 0 ? cfg.min_duty_pct : cfg.resolved(targetFan).min_duty_pct
    }

    /// The shared geometry, for whichever curve is on screen.
    private var effectivePoints: [(t: Double, p: Double)] {
        FanConfig.effectiveCurve(curve, floor: floorPct)
    }

    /// The on-screen curve as points, mirroring `FanConfig.points` for whichever
    /// fan is selected.
    private var points: [(t: Double, p: Double)] {
        curve.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    }

    private var pointEditor: some View {
        HStack(spacing: 6) {
            ForEach(Array(curve.enumerated()), id: \.offset) { i, _ in
                VStack(spacing: 2) {
                    Text(curve[i].count == 2 ? "\(Int(curve[i][0]))°" : "?")
                        .font(.system(size: 11, design: .rounded))
                    Text(curve[i].count == 2 ? "\(Int(curve[i][1]))%" : "?")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(i == 0 ? .secondary : .primary)
                }
                .frame(width: 44).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(dragging == i ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08)))
            }
            Spacer()
            Button { if curve.count < 16 { addPoint() } } label: { Image(systemName: "plus") }
                .disabled(curve.count >= 16)
            Button { if curve.count > 2 { curve.removeLast() } } label: { Image(systemName: "minus") }
                .disabled(curve.count <= 2)
        }
    }

    private func addPoint() {
        guard let last = curve.last, last.count == 2, last[0] < xHi - 1 else { return }
        curve.append([min(last[0] + 4, xHi), min(last[1] + 10, 100)])
    }

    // MARK: - parameters

    private var parameters: some View {
        // One Grid with heading rows, not two Grids: separate Grids stop sharing
        // column widths and the sliders stop lining up. The split is by SCOPE,
        // because two of these are per-fan keys and two are global — and the
        // headings have to follow `isUniform`, or a uniform config would be
        // told "这把风扇" about a key that is machine-wide.
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text(cfg.isUniform ? "所有风扇" : "这把风扇")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .gridCellColumns(4)
            }
            row("强制满转", value: fanBinding(\.force_max_above_c, \.force_max_above_c),
                range: 85...110, unit: "°C",
                note: "超过这个温度就不再看曲线,直接满转")
            GridRow {
                Text("整机").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .gridCellColumns(4).padding(.top, 4)
            }
            row("临时提速强度", value: $cfg.precool_pct, range: 0...100, unit: "%",
                note: "菜单里「临时提速」按这个强度吹风")
            row("升速限制", value: $cfg.ramp_rpm_per_s, range: 100...2000, unit: "rpm/s",
                note: "每秒最多改变多少转速,越小越不易被听出变化")
        }
    }

    /// A per-fan scalar, routed the same way the curve is.
    private func fanBinding(_ kp: WritableKeyPath<ResolvedFan, Double>,
                            _ shared: WritableKeyPath<FanConfig, Double>) -> Binding<Double> {
        Binding(get: { targetFan < 0 ? cfg[keyPath: shared] : cfg.resolved(targetFan)[keyPath: kp] },
                set: { v in
                    if targetFan < 0 { cfg[keyPath: shared] = v }
                    else {
                        var r = cfg.resolved(targetFan)
                        r[keyPath: kp] = v
                        cfg.setFan(targetFan, r, of: cfg.fans?.count ?? 1)
                    }
                })
    }

    /// `label` and `note` are LocalizedStringKey, not String: both are literals
    /// at every call site, and a String parameter routes them through Text's
    /// non-localising initialiser. `unit` stays a String — it is concatenated
    /// into the value, and every unit here is an untranslated symbol.
    private func row(_ label: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>,
                     unit: String, note: LocalizedStringKey) -> some View {
        GridRow {
            Text(label).gridColumnAlignment(.trailing)
            Slider(value: value, in: range).frame(width: 200)
            Text("\(Int(value.wrappedValue))\(unit)")
                .font(.system(.body, design: .rounded)).monospacedDigit()
                .frame(width: 62, alignment: .leading)
            Text(note).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

}

private extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}
