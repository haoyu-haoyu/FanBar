// Per-fan control: what each fan is doing, and what it should do.
//
// One card per fan, because a fan is the thing being configured and the card is
// the thing being read. The live speed sits in the card header next to the
// controls that change it — a settings pane that cannot show the effect of its
// own switches is a form, not an instrument.
//
// Colour carries no meaning here beyond "this is the accent": the gauge is one
// series, the stock tick is a REFERENCE mark, and every label stays in ink
// tokens. The one thing the eye must be able to find — the current speed — is
// the only number in a rounded monospaced face.

import SwiftUI

struct FansView: View {
    @Binding var cfg: FanConfig
    /// Hands over to the 曲线 pane with this fan already selected. `-1` is the
    /// shared card. The index passed is `FanHardware.index`, which IS the
    /// daemon's compacted index and therefore the `fans[]` index the curve pane
    /// addresses — the two index spaces have been confused here before.
    var onEditCurve: (Int) -> Void = { _ in }
    /// Live measurements, for the stock tick on each gauge. nil in the offscreen
    /// renderer, and nil is drawn as "no tick" rather than as a default.
    var snap: Snapshot? = nil

    @State private var fans: [FanHardware] = []
    @State private var families: [SensorFamily] = []
    @State private var scanning = false
    @State private var renaming: Int?
    @State private var confirmCollapse = false
    @State private var calib: Calibration? = Calibration.load()

    /// Whether collapsing to one policy would leave every fan doing what it
    /// does now.
    private var fansAgree: Bool {
        let n = cfg.fans?.count ?? 1
        guard n > 1 else { return true }
        let first = cfg.resolved(0)
        return (1..<n).allSatisfy { cfg.resolved($0) == first }
    }

    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if fans.isEmpty {
                ContentUnavailableView("没有找到可控风扇", systemImage: "fan.slash",
                                       description: Text("SMC 未报告任何 F<i>Ac / F<i>Mn 键"))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(cards, id: \.self) { i in card(i) }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .confirmationDialog("合并为一套设置?", isPresented: $confirmCollapse) {
            Button("合并,全部沿用风扇 1", role: .destructive) { cfg.makeUniform() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("其余风扇当前的模式、转速与曲线会被风扇 1 的设置取代。")
        }
        .onAppear { refresh(); scan() }
        .onReceive(tick) { _ in refresh(); scan() }
    }

    /// Which cards to draw: one per fan when they are configured separately,
    /// otherwise a single card standing for all of them.
    private var cards: [Int] { cfg.isUniform ? [-1] : fans.map(\.index) }

    // MARK: - header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("风扇").font(.title3.weight(.semibold))
            Spacer()
            // Shown when there is EITHER hardware to split or a split already in
            // the file: gating on hardware alone made a 2-entry config on a
            // 1-fan Mac a state with no way out — no toggle, one card, and a
            // phantom 风扇 2 tab on the curve pane.
            if fans.count > 1 || !cfg.isUniform {
                Toggle("每把风扇单独设置", isOn: Binding(
                    get: { !cfg.isUniform },
                    set: { on in
                        // Splitting is shape-only. Collapsing keeps fan 0's
                        // settings for everyone, which genuinely changes what the
                        // other fans do unless they already agree — so say so
                        // instead of letting a stray click silently retune them.
                        if on { cfg.makePerFan(fanCount: Swift.max(fans.count, 2)) }
                        else if fansAgree { cfg.makeUniform() }
                        else { confirmCollapse = true }
                    }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
    }

    // MARK: - one fan

    /// `i < 0` means the shared card, which stands for every fan at once.
    private func card(_ i: Int) -> some View {
        let mine = i < 0 ? fans : fans.filter { $0.index == i }
        let hw = aggregate(mine)
        let r = cfg.resolved(max(i, 0))
        return VStack(alignment: .leading, spacing: 10) {
            cardHeader(i, mine, r)
            Divider().opacity(0.5)
            modePicker(i, r)
            switch r.mode {
            case .constant: constantRow(i, hw, mine, r)
            case .curve:
                sensorRow(i, r)
                floorRow(i, mine, r)
                Button {
                    onEditCurve(i < 0 ? -1 : Swift.min(i, Swift.max((cfg.fans?.count ?? 1) - 1, 0)))
                } label: {
                    Label(i < 0 ? "编辑曲线" : "编辑这把风扇的曲线", systemImage: "chart.xyaxis.line")
                        .font(.caption)
                }
                .buttonStyle(.link)
                .disabled(cfg.isAlwaysMax)
            case .off:      EmptyView()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.12)))
    }

    /// The range a setting on this card must satisfy for EVERY fan it covers:
    /// the highest minimum and the lowest maximum. On a machine whose two fans
    /// have different ranges, showing fan 0's alone let the shared card offer a
    /// speed the other fan cannot reach.
    private func aggregate(_ list: [FanHardware]) -> FanHardware? {
        guard let first = list.first else { return nil }
        guard list.count > 1 else { return first }
        var a = first
        a.min = list.map(\.min).max() ?? first.min
        a.max = list.map(\.max).min() ?? first.max
        return a
    }

    private func cardHeader(_ i: Int, _ list: [FanHardware], _ r: ResolvedFan) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: cfg.isAlwaysMax ? "bolt.fill" : r.mode.icon)
                .foregroundStyle(cfg.isAlwaysMax ? Color.orange
                               : r.mode == .off ? Color.secondary : Color.accentColor)
                .imageScale(.medium)
                .frame(width: 18)
            if renaming == i {
                TextField("名称", text: Binding(
                    get: { r.name },
                    set: { var n = r; n.name = $0; write(i, n) }))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                    .onSubmit { renaming = nil }
            } else {
                Text(title(i, r))
                    .font(.system(size: 13, weight: .semibold))
                if i >= 0 {
                    Button { renaming = i } label: { Image(systemName: "pencil") }
                        .buttonStyle(.plain).foregroundStyle(.tertiary)
                        .help("给这把风扇起个名字")
                }
            }
            Spacer()
            // Every fan the card covers, not just the first: a shared card on a
            // 2-fan machine showed one speed and implied it was both.
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(list) { speed($0, label: list.count > 1) }
            }
        }
    }

    private func title(_ i: Int, _ r: ResolvedFan) -> String {
        if !r.name.isEmpty { return r.name }
        return i < 0 ? (fans.count > 1 ? String(localized: "全部风扇") : String(localized: "风扇"))
                     : String(format: String(localized: "风扇 %lld"), i + 1)
    }

    private func speed(_ hw: FanHardware, label: Bool = false) -> some View {
        HStack(spacing: 8) {
            if label {
                Text("\(hw.index + 1)").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Text(hw.actual < 1 ? String(localized: "已停转") : String(format: "%.0f rpm", hw.actual))
                .font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit()
                .foregroundStyle(hw.actual < 1 ? .secondary : .primary)
            gauge(hw)
            Text(hw.manual ? "接管中" : "系统")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
        }
    }

    /// One capsule, one fill, one reference tick. The tick is what macOS holds on
    /// its own — without it a percentage of the fan's range means nothing.
    private func stockHelp(_ hw: FanHardware) -> String {
        let range = String(format: "%.0f–%.0f rpm", hw.min, hw.max)
        guard let s = snap, let rpm = Stock.rpm(s, fan: hw.index) else {
            return range + String(localized: ",原厂转速尚未实测")
        }
        return range + String(format: String(localized: ",竖线是原厂实测 ~%.0f rpm"), rpm)
    }

    private func gauge(_ hw: FanHardware) -> some View {
        GeometryReader { g in
            let w = g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule().fill(Color.accentColor)
                    .frame(width: max(2, w * hw.pct / 100))
                // The tick is this fan's OWN measured stock hold. It used to be
                // one constant from fan0 of one machine, drawn on every gauge of
                // every fan — including fan1, whose range is different even here.
                if let pct = snap.flatMap({ Stock.dutyPct($0, fan: hw.index) }) {
                    Rectangle().fill(Color.secondary.opacity(0.75))
                        .frame(width: 1.5)
                        .offset(x: w * pct / 100)
                }
            }
        }
        .frame(width: 92, height: 7)
        .help(stockHelp(hw))
    }

    private func modePicker(_ i: Int, _ r: ResolvedFan) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("", selection: Binding(
                get: { r.mode },
                set: { m in var n = r; n.mode = m
                       // Seed a sensible speed the first time constant is chosen.
                       // From the card's OWN aggregated range, not from fan 0 —
                       // which need not exist. Left at 0 it produced a config
                       // the daemon refuses outright ("constant needs a positive
                       // rpm") while the slider drew a plausible clamped number.
                       if m == .constant, n.rpm <= 0 {
                           let mine = i < 0 ? fans : fans.filter { $0.index == i }
                           if let hw = aggregate(mine) {
                               // Above the floor the daemon will impose anyway,
                               // or the pane shows one speed and stores another.
                               let f = floorRPM(mine, n)
                               n.rpm = Swift.max((hw.min + hw.max) / 2, f).rounded()
                           }
                       }
                       write(i, n) })) {
                ForEach(FanMode.allCases, id: \.self) { m in
                    Text(m.label).tag(m)      // a macOS segment renders text only
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            // DISABLED on the Picker, not on the enclosing VStack, so the
            // explanation below stays legible.
            //
            // This is data loss, not decoration. 全速模式 is stored as the
            // curve [[40,100],[120,100]] with the original stashed. Choosing
            // 定速 here makes `isAlwaysMax` false, which removes the menu's
            // checkmark AND the only exit button — while `cfg.curve` stays at
            // the sentinel with no way back. Turning 全速模式 on again then
            // stashes THAT, and the user's real curve is gone for good.
            // Measured: original foot [72,0] became [40,100] in the stash.
            .disabled(cfg.isAlwaysMax)

            if cfg.isAlwaysMax {
                Label("全速模式生效中,模式选择暂不可用 —— 可在上方状态条退出",
                      systemImage: "bolt.fill")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                Text(r.mode.blurb).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func constantRow(_ i: Int, _ hw: FanHardware?, _ list: [FanHardware],
                             _ r: ResolvedFan) -> some View {
        let hiRaw = hw?.max ?? 6000
        // The daemon applies min_duty_pct as a floor in EVERY mode, so a slider
        // that started at the fan's mechanical minimum would let you ask for
        // 2000 rpm and silently get 2574. The control offers what the machine
        // will actually do; the floor itself is edited on the 曲线 pane.
        // The floor is a percentage of each fan's OWN range and the ceiling is
        // the smallest fan's maximum, so on a machine whose fans differ they can
        // cross — min_duty_pct 100 is legal and put lo at 6241 against hi 5779.
        // A ClosedRange with lowerBound > upperBound traps, taking the pane down
        // with no way back in, since the slider that sets min_duty_pct lives on
        // another pane.
        let lo = Swift.min(floorRPM(list, r), hiRaw)
        // A DEGENERATE range traps too — Slider(step:) needs a positive stride,
        // and clamping lo to hi only converted the `lo > hi` abort into a
        // `lo == hi` one. When the floor swallows the whole range there is
        // nothing to choose, so say that instead of drawing a control.
        let usable = hiRaw - lo >= 10
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text("转速").font(.caption).foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .trailing)
                if usable {
                    Slider(value: Binding(
                        get: { Swift.min(Swift.max(r.rpm, lo), hiRaw) },
                        // Clamped on the way IN as well as on the way out: the
                        // getter alone made the pane show a speed the config did
                        // not hold, so lowering 最低占空比 later dropped the fan
                        // to a number the user never chose.
                        set: { var n = r
                               n.rpm = Swift.min(Swift.max($0.rounded(), lo), hiRaw)
                               write(i, n) }),
                           in: lo...hiRaw, step: 10)
                    Text(String(format: "%.0f rpm", Swift.min(Swift.max(r.rpm, lo), hiRaw)))
                        .font(.system(size: 12, design: .rounded)).monospacedDigit()
                        .frame(width: 74, alignment: .leading)
                    Text(String(format: "%.0f–%.0f", lo, hiRaw))
                        .font(.caption2).foregroundStyle(.tertiary)
                } else {
                    Text(String(format: String(localized: "最低占空比 %.0f%% 已经占满整个转速范围,没有可调的余地"),
                                r.min_duty_pct))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            if let hw, lo > hw.min + 1 {
                Text(String(format: String(localized: "下限 %.0f 来自「最低占空比 %.0f%%」,低于它就比不装还热"),
                            lo, r.min_duty_pct))
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.leading, 40)
            }
        }
    }

    /// `min_duty_pct` belongs here, not on the curve pane: it is a per-fan key,
    /// and the sentence that explains it is already a round trip to this card
    /// ("下限 2712 来自「最低占空比 30%」"). Shown as rpm as well as percent,
    /// because rpm is what the rest of this card speaks.
    private func floorRow(_ i: Int, _ list: [FanHardware], _ r: ResolvedFan) -> some View {
        HStack(spacing: 10) {
            Text("最低转速").font(.caption).foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
            Slider(value: Binding(get: { r.min_duty_pct },
                                  set: { var n = r; n.min_duty_pct = $0.rounded(); write(i, n) }),
                   in: 0...60, step: 1)
                .disabled(cfg.isAlwaysMax)
            Text(String(format: "%.0f rpm", floorRPM(list, r)))
                .font(.system(size: 12, design: .rounded)).monospacedDigit()
                .frame(width: 74, alignment: .leading)
            if let s = snap, let rpm = Stock.rpm(s, fan: i < 0 ? 0 : i) {
                Text(String(format: String(localized: "原厂约 %.0f"), rpm))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    /// What the daemon's `min_duty_pct` works out to in rpm. It is a percentage
    /// of each fan's OWN range, so a card covering several fans must take the
    /// highest of their floors — the aggregated range cannot express it.
    private func floorRPM(_ list: [FanHardware], _ r: ResolvedFan) -> Double {
        list.filter { $0.max > $0.min }
            .map { $0.min + r.min_duty_pct / 100 * ($0.max - $0.min) }
            .max() ?? 0
    }

    private func sensorRow(_ i: Int, _ r: ResolvedFan) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("传感器").font(.caption).foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
            Menu {
                if scanning {
                    Text("正在扫描…")
                } else {
                    // Sorted by MEASURED response when a calibration for this
                    // machine exists, because that is the order that answers
                    // "which of these is the die" — the labels cannot.
                    ForEach(ranked(families)) { f in
                        Toggle(isOn: Binding(
                            get: { r.sensors.contains(f.prefix + "*") },
                            set: { on in toggleSensor(i, r, f.prefix, on) })) {
                            Text(menuLabel(f))
                        }
                    }
                }
            } label: {
                Text(sensorSummary(r))
                    .font(.system(size: 12)).lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 260, alignment: .leading)

            Spacer()
            if let missing = missingFamilies(r) {
                // The daemon releases a fan whose families matched nothing
                // (hot_temp_of returns -1). The card said 曲线 / CPU 核心 while
                // that fan was not being controlled at all.
                Label("本机没有 \(missing)", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                // Printing a live temperature beside a fan the mode has taken out
            // of temperature control implied it was steering by it.
            Text(cfg.isAlwaysMax ? String(localized: "全速模式下不参与调速") : hottestLabel(r))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    /// Named families the scan never saw, or nil while the scan is still
    /// running — an unfinished scan is not evidence of absence.
    private func missingFamilies(_ r: ResolvedFan) -> String? {
        guard !families.isEmpty else { return nil }
        let have = Set(families.map(\.prefix))
        let gone = r.sensors.map { $0.replacingOccurrences(of: "*", with: "") }
                            .filter { !have.contains($0) }
        return gone.isEmpty ? nil : gone.joined(separator: String(localized: "、"))
    }

    /// Calibrated families first, by how much they actually moved; the rest
    /// keep the hottest-first order they arrive in.
    private func ranked(_ list: [SensorFamily]) -> [SensorFamily] {
        guard let c = calib, c.matchesThisMachine else { return list }
        func score(_ f: SensorFamily) -> Double {
            guard let m = c.family(f.prefix) else { return -1 }
            return Swift.max(m.cpu, m.gpu)
        }
        return list.sorted { score($0) > score($1) }
    }

    private func menuLabel(_ f: SensorFamily) -> String {
        let head = String(format: "%@  %@  %.1f°", f.prefix, f.label, f.median)
        guard let c = calib, c.matchesThisMachine, let m = c.family(f.prefix) else { return head }
        let resp = Swift.max(m.cpu, m.gpu)
        return head + String(format: String(localized: "   实测 %+.1f°%@"), resp,
                             m.chosen ? String(localized: " ✓标定推荐") : "")
    }

    private func sensorSummary(_ r: ResolvedFan) -> String {
        guard !r.sensors.isEmpty else { return String(localized: "未选择") }
        return r.sensors.map { p -> String in
            let key = p.replacingOccurrences(of: "*", with: "")
            // Via `label`, not the raw table: `known` holds Chinese.
            return SensorFamily.known[key] == nil ? key
                 : "\(SensorFamily.label(key)) (\(key))"
        }.joined(separator: " + ")
    }

    /// The temperature this fan is actually steering by, which is the hottest
    /// reading across every selected family — the same rule as `hot_temp_of`.
    private func hottestLabel(_ r: ResolvedFan) -> String {
        let picked = Set(r.sensors.map { $0.replacingOccurrences(of: "*", with: "") })
        let vals = families.filter { picked.contains($0.prefix) }.map(\.hottest)
        guard let hot = vals.max() else { return "" }
        return String(format: String(localized: "当前 %.1f°"), hot)
    }

    private func toggleSensor(_ i: Int, _ r: ResolvedFan, _ prefix: String, _ on: Bool) {
        var n = r
        let tag = prefix + "*"
        if on {
            // parse_fan stops at 8; a 9th would show as selected here and be
            // averaged into 当前 while the daemon never read it.
            guard n.sensors.count < 8 else { return }
            if !n.sensors.contains(tag) { n.sensors.append(tag) }
        } else {
            // The daemon releases the fans outright when nothing matches, so an
            // empty list is not a state the UI may produce by accident.
            guard n.sensors.count > 1 else { return }
            n.sensors.removeAll { $0 == tag }
        }
        write(i, n)
    }

    // MARK: - writes

    private func write(_ i: Int, _ r: ResolvedFan) {
        if i < 0 {
            cfg.mode              = r.mode == .curve ? nil : r.mode.rawValue
            cfg.rpm               = r.rpm > 0 ? r.rpm : nil   // same rule as setFan
            cfg.sensors           = r.sensors
            cfg.curve             = r.curve
            cfg.force_max_above_c = r.force_max_above_c
            cfg.min_duty_pct      = r.min_duty_pct
        } else {
            cfg.setFan(i, r, of: fans.count)
        }
    }

    // MARK: - sampling

    /// Fan speeds only: 6 SMC reads, 0.7 ms, ranges already cached. Cheap
    /// enough for the main thread, and it must be synchronous or the slider
    /// bounds would lag a tick behind the card that draws them.
    private func refresh() { fans = FanHardware.list() }

    /// Both sensor sweeps run off the main thread. Measured: a refresh of the
    /// 185 readable keys is ~35 ms — two dropped frames at 60 Hz, every 2 s,
    /// which was visible as a hitch while dragging the 转速 slider on this very
    /// pane. The first scan is ~500 ms.
    private func scan() {
        guard !scanning else { return }
        scanning = true
        let first = families.isEmpty      // @State, so read on the main thread
        DispatchQueue.global(qos: .userInitiated).async {
            let f = first ? SensorCatalog.scan() : SensorCatalog.refresh()
            DispatchQueue.main.async { families = f; scanning = false }
        }
    }
}
