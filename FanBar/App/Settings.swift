// The settings window: a sidebar, one pane at a time, and one 应用 button for
// all of them. The panes themselves are CurveView / FansView / SensorsView /
// RulesView; this file owns only the shell, the profile picker and the write.

import SwiftUI

struct SettingsView: View {
    @State private var cfg: FanConfig
    @State private var original: FanConfig
    @State private var status: String?
    @State private var statusIsError = false
    @State private var profiles: [NamedProfile] = ProfileStore.load()
    /// Held here, not inside RulesView: panes live in a `switch`, so the pane
    /// that owns its own state loses every unsaved edit on a tab click.
    @State private var rules = RuleSet.load()
    /// What the rules pane last read or wrote, so an unsaved rule edit is as
    /// protected as an unapplied curve edit. `dirty` covers only `cfg`, and
    /// reloading on that alone destroyed exactly the state this was hoisted to
    /// keep.
    @State private var rulesOnDisk = RuleSet.load()
    /// The MEASURED state, refreshed on a timer. Every pane below edits a draft;
    /// this is the only thing in the window that describes the machine.
    @State private var snap: Snapshot? = Shared.read()

    private let liveTick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @State private var savingProfile = false
    @State private var saveName = ""

    init() {
        let loaded = FanConfig.load() ?? Preset.default.config
        _cfg = State(initialValue: loaded)
        _original = State(initialValue: loaded)
    }

    private var dirty: Bool { cfg != original }
    private var rulesDirty: Bool { rules != rulesOnDisk }

    /// What 应用 will actually write. A shared footer that just says 应用 gives
    /// no clue what is pending, and the rules pane had its own second 保存
    /// button writing a different file — one screen, two save buttons, one
    /// always enabled and one greyed.
    private var pendingLabel: String? {
        var parts: [String] = []
        if dirty {
            // A profile switch changes seven fields at once; naming them all is
            // accurate and useless.
            if let p = cfg.presetName, p != original.presetName {
                parts.append(String(localized: "切换到方案「\(p)」"))
            } else {
                if cfg.curve != original.curve { parts.append(String(localized: "曲线")) }
                if cfg.curve_battery != original.curve_battery {
                    parts.append(String(localized: "电池曲线"))
                }
                if cfg.fans != original.fans || cfg.mode != original.mode
                    || cfg.rpm != original.rpm { parts.append(String(localized: "每风扇设置")) }
                if cfg.sensors != original.sensors { parts.append(String(localized: "传感器")) }
                if cfg.min_duty_pct != original.min_duty_pct
                    || cfg.force_max_above_c != original.force_max_above_c
                    || cfg.precool_pct != original.precool_pct
                    || cfg.ramp_rpm_per_s != original.ramp_rpm_per_s {
                    parts.append(String(localized: "参数"))
                }
                if parts.isEmpty { parts.append(String(localized: "配置")) }
            }
        }
        if rulesDirty { parts.append(String(localized: "自动规则")) }
        // The separator is translated too: 、 is the CJK list comma and reads as
        // a stray glyph between English words.
        return parts.isEmpty ? nil
             : String(localized: "待应用:") + parts.joined(separator: String(localized: "、"))
    }

    /// A sidebar rather than a TabView. Two reasons, both practical: four
    /// sections is where a macOS tab strip starts to look cramped, and NSTabView
    /// chrome is invisible to the offscreen renderer in Preview/Settings — a
    /// pane whose real geometry cannot be looked at is a pane whose layout bugs
    /// ship. Everything here is SwiftUI, so what the renderer shows is what runs.
    /// Declaration order IS the sidebar order, and the order is by how often a
    /// person needs the pane. 方案 first because most people only ever want to
    /// pick one; 传感器 last because it is a diagnostic instrument, not a
    /// setting. The window used to open on the curve editor.
    enum Pane: String, CaseIterable, Identifiable {
        case profiles = "方案", fans = "风扇", curve = "曲线",
             checkup = "体检", rules = "自动规则", sensors = "传感器", about = "关于"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .profiles: return "square.grid.2x2"
            case .fans:     return "fan"
            case .curve:    return "chart.xyaxis.line"
            case .checkup:  return "stethoscope"
            case .rules:    return "wand.and.stars"
            case .sensors:  return "thermometer.medium"
            case .about:    return "info.circle"
            }
        }
    }

    @State private var pane = Pane.profiles
    /// Which fan's curve the 曲线 pane is showing. Here rather than in CurveView
    /// so it survives a pane switch, and so 风扇 can hand over to it.
    @State private var editingFan = -1

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                liveBar
                Divider()
                Group {
                    switch pane {
                    case .profiles:
                        ProfilesView(cfg: $cfg, installed: original, profiles: $profiles) {
                            status = $0; statusIsError = $1
                        }
                    case .curve:
                        CurveView(cfg: $cfg,
                                  profilePicker: { AnyView(profileControls) },
                                  editingFan: $editingFan,
                                  snap: snap)
                    case .fans:
                        FansView(cfg: $cfg, snap: snap) { fan in
                            editingFan = fan
                            pane = .curve
                        }
                    case .checkup:
                        // Hands the derived curve to the curve pane rather than
                        // writing it: 应用 stays the one place anything is saved.
                        CheckupView(cfg: $cfg, snap: snap) {
                            editingFan = -1
                            pane = .curve
                        }
                    case .sensors: SensorsView(cfg: $cfg)
                    case .about:   AboutView()
                    case .rules:   RulesView(set: $rules)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                // One footer for the whole window, not one per pane: 应用 writes
                // the single config every pane edits, and a per-pane button made
                // the fan pane look like it saved separately when it did not.
                Divider()
                footer.padding(.horizontal, 20).padding(.vertical, 10)
            }
        }
        // 690, not 620. English body text runs 1.4-1.8x the width of the same
        // Chinese, so four of the six profile blurbs wrap to two lines and the
        // last profile fell below the fold — on the one screen whose whole job
        // is "pick one of these". It scrolls, so nothing was unreachable, but a
        // chooser you have to scroll to see the options of is a worse chooser.
        // 690 still fits a 13" display (800pt tall, less the menu bar).
        .frame(width: 760, height: 690)
        .onAppear { reloadFromDisk(); snap = Shared.read() }
        .onReceive(liveTick) { _ in snap = Shared.read() }
        // The window is cached and reused (main.swift), so onAppear fires once
        // per app run. Without this the pane showed a pre-全速模式 curve after
        // that menu item rewrote the file, and the next 应用 silently undid it.
        .onReceive(NotificationCenter.default.publisher(for: .fanbarSettingsWillShow)) { _ in
            // Only when there is nothing to lose. The notification also fires
            // when the window is merely re-focused, and reloading then threw
            // away an unapplied curve edit and every unsaved rule — including,
            // absurdly, the rule state this pane hoisted in order to protect.
            guard !dirty, rules == rulesOnDisk else { return }
            reloadFromDisk()
            rules = RuleSet.load()
            rulesOnDisk = rules
        }
    }

    /// One line, at the top of every pane, saying what the machine is doing —
    /// and an escape hatch when an override is masking the configuration below.
    @ViewBuilder private var liveBar: some View {
        if let snap {
            let st = ControlStatus.of(snap)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: st.overriding ? "bolt.fill"
                                : st.released ? "circle" : "circle.fill")
                    .font(.system(size: st.released ? 8 : 7))
                    .foregroundStyle(st.overriding ? Color.orange
                                   : st.released ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(st.headline).font(.system(size: 12, weight: .medium))
                        // A hold is a SECOND fact, not a replacement: a precool
                        // is a floor, so the curve is still in effect too.
                        if let h = st.hold {
                            Text(h).font(.system(size: 10))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.18)))
                                .foregroundStyle(.orange)
                        }
                    }
                    if let d = st.detail {
                        Text(d).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if st.kind == .alwaysMax {
                    // The way out lives beside the statement, not buried in the
                    // pane whose content the mode has made meaningless.
                    Button("退出全速模式") {
                        cfg = cfg.exitingAlwaysMax(
                            restoring: FanConfig.unstash() ?? Preset.default.config)
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            .background(st.overriding ? Color.orange.opacity(0.08)
                                      : Color.secondary.opacity(0.05))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Pane.allCases) { p in
                Button { pane = p } label: {
                    HStack(spacing: 8) {
                        Image(systemName: p.icon)
                            .frame(width: 17)
                            .foregroundStyle(pane == p ? Color.white : Color.accentColor)
                        // The rawValue is a String, so Text(p.rawValue) picks the
                        // non-localising initialiser and the sidebar stays Chinese.
                        // The rawValue is also the identity used by `id` and the
                        // selection, so it is the display side that becomes a key.
                        Text(LocalizedStringKey(p.rawValue))
                            .foregroundStyle(pane == p ? Color.white : Color.primary)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(pane == p ? Color.accentColor : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(8)
        .frame(width: 150)
        .background(.quaternary.opacity(0.35))
    }

    // MARK: - profile picker

    private var profileControls: some View {
        HStack(spacing: 6) {
            Picker("", selection: Binding(
                get: { selectedProfile },
                set: { select($0) })) {
                    ForEach(FanConfig.presetNames, id: \.self) { Text($0).tag($0) }
                    if !profiles.isEmpty {
                        Divider()
                        ForEach(profiles) { Text($0.name).tag($0.name) }
                    }
                    if selectedProfile == customTag {
                        Divider()
                        Text("自定义").tag(customTag)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)

            Menu {
                Button("存为新方案…") { saveName = ""; savingProfile = true }
                if let n = customProfileName {
                    Button("更新「\(n)」") { saveProfile(n) }
                    Button("删除「\(n)」", role: .destructive) {
                        // Reported, not discarded: a failed write refreshed the
                        // list from the unchanged file and read as success.
                        if ProfileStore.remove(n) { profiles = ProfileStore.load() }
                        else {
                            status = String(localized: "删除失败,方案文件无法读写")
                            statusIsError = true
                        }
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 22)
                .help("保存或删除自定义方案")
        }
        .alert("存为新方案", isPresented: $savingProfile) {
            TextField("名称", text: $saveName)
            Button("取消", role: .cancel) {}
            Button("保存") { saveProfile(saveName) }
        } message: {
            Text("保存当前的曲线、参数与每风扇设置。内置方案的名字不能重复使用。")
        }
    }

    private let customTag = ProfileStore.customTag

    /// Built-ins win: `presetName` resolves them first, so a saved profile with
    /// the same content shows under its built-in name. `ProfileStore.save`
    /// refuses to create that collision by name, and this handles it by content.
    private func saveProfile(_ name: String) {
        if ProfileStore.save(name, cfg) {
            profiles = ProfileStore.load()
            status = String(localized: "已保存方案「\(name.trimmingCharacters(in: .whitespacesAndNewlines))」")
            statusIsError = false
        } else {
            status = String(localized: "名称为空、与内置方案重名,或方案文件无法读写")
            statusIsError = true
        }
    }

    private var selectedProfile: String {
        if let p = cfg.presetName { return p }
        // Same rule as `select`, or picking a profile immediately read back as
        // 自定义 and its 更新/删除 items vanished from the ⋯ menu.
        return profiles.first { $0.config.carryingSettings(from: cfg) == cfg }?.name ?? customTag
    }

    /// The saved profile currently selected, or nil for a built-in or an edit.
    private var customProfileName: String? {
        let s = selectedProfile
        return s == customTag || ProfileStore.isBuiltIn(s) ? nil : s
    }

    private func select(_ name: String) {
        // Spliced against `cfg`, which is what is on screen. `presetToApply`
        // reads the file, and in this pane the file is one 应用 behind.
        // Both halves of this picker behave the same way: whatever the chosen
        // configuration does NOT define is carried over from what is on screen.
        // A built-in preset never defines `fans`, so the split survives; a saved
        // profile that was captured with one replaces it, which is what saving
        // it meant.
        if let p = FanConfig.preset(name) ?? ProfileStore.config(name) {
            cfg = p.carryingSettings(from: cfg)
        }
        status = nil        // "已应用并热重载" under a re-enabled 应用 button
    }

    // MARK: - footer

    private var footer: some View {
        HStack {
            if let s = status {
                Label(s, systemImage: statusIsError ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(statusIsError ? Color.red : Color.secondary)
            }
            if status == nil, let p = pendingLabel {
                Label(p, systemImage: "circle.dotted")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("还原") { cfg = original; rules = rulesOnDisk; status = nil }
                .disabled(!dirty && !rulesDirty)
            Button("应用") { apply() }
                // The rules pane has its own 保存; two default buttons in one
                // window made Return ambiguous, and removing the other one made
                // Return do nothing at all there.
                // One default action for the whole window now that 保存 is
                // gone from the rules pane. `allCurvesValid` gates only the
                // config half — a bad curve must not make the rules unsavable.
                .keyboardShortcut(.defaultAction)
                .disabled((!dirty || !cfg.allCurvesValid) && !rulesDirty)
        }
    }

    private func apply() {
        // Rules first: they are a plain file write, so a failure there should
        // not be masked by the privileged config write that follows.
        if rulesDirty {
            if rules.save() { rulesOnDisk = rules }
            else {
                status = String(localized: "规则文件无法写入"); statusIsError = true; return
            }
        }
        guard dirty else {
            status = String(localized: "已保存自动规则"); statusIsError = false; return
        }
        guard cfg.allCurvesValid, let data = cfg.json() else {
            status = String(localized: "曲线不合法"); statusIsError = true; return
        }
        // Capture what is actually being sent: adopting `cfg` after the
        // round-trip would mark edits made meanwhile as already applied, greying
        // out 应用 while the daemon still has the older curve.
        let sent = cfg
        DispatchQueue.global().async {
            let (ok, msg) = FanCtl.apply(data)
            DispatchQueue.main.async {
                statusIsError = !ok
                status = msg
                if ok {
                    original = sent
                    // Tell the rule engine a human chose this, so it does not
                    // reassert its own verdict over it.
                    if let name = sent.presetName {
                        NotificationCenter.default.post(name: .fanbarUserChosePreset,
                                                        object: nil, userInfo: ["preset": name])
                    }
                }
            }
        }
    }

    /// Re-read from disk when the window is shown again: a rule switch or the
    ///全速模式 toggle can change the live config while this pane is closed.
    func reloadFromDisk() {
        if let live = FanConfig.load() { cfg = live; original = live; status = nil }
    }
}

