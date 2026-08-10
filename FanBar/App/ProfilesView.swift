// The window's front door.
//
// The settings window used to open on the curve editor: an abstract
// duty×temperature chart and four sliders, with nothing on screen naming what
// the machine was doing or offering a way to just pick something. Most people
// never need a curve — they need to say "quieter" or "cooler" once. That is
// what this pane is for, and it is why it is first.
//
// Cards rather than a menu, because the choice is between STRATEGIES and each
// one needs its sentence. `Preset.blurb` already says what each profile is FOR
// rather than restating its numbers; those strings are reused verbatim.

import SwiftUI
import Charts

struct ProfilesView: View {
    @Binding var cfg: FanConfig
    /// What is actually installed. Distinct from `cfg`, which is the draft: a
    /// card must not start calling itself 当前 the instant it is clicked.
    let installed: FanConfig
    @Binding var profiles: [NamedProfile]
    var onStatus: (String, Bool) -> Void

    @State private var saving = false
    @State private var saveName = ""

    private let everyday: [Preset] = [.quiet, .nearStock, .balanced, .cooling]
    private let situational: [Preset] = [.steady, .training]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("方案").font(.title3.weight(.semibold))
                Spacer()
                Button("存为新方案…") { saveName = ""; saving = true }
                    .controlSize(.small)
            }
            Text("先选一个方案,大多数人到这一步就够了。要细调再去「风扇」和「曲线」。")
                .font(.caption).foregroundStyle(.secondary)

            if cfg.isAlwaysMax {
                Label("全速模式开启中,方案暂不生效 —— 选中任一方案会同时退出全速模式。",
                      systemImage: "bolt.fill")
                    .font(.caption).foregroundStyle(.orange)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    group("日常(从安静到凉)", everyday.map(\.rawValue))
                    group("特定场景", situational.map(\.rawValue))
                    if !profiles.isEmpty {
                        group("我保存的", profiles.map(\.name), custom: true)
                    }
                }
                .padding(.bottom, 4)
            }
        }
        .alert("存为新方案", isPresented: $saving) {
            TextField("名称", text: $saveName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if ProfileStore.save(saveName, cfg) {
                    profiles = ProfileStore.load()
                    onStatus(String(localized: "已保存方案「\(saveName.trimmingCharacters(in: .whitespaces))」"), false)
                } else {
                    onStatus(String(localized: "名称为空、与内置方案重名,或方案文件无法读写"), true)
                }
            }
        } message: {
            Text("保存当前的曲线、参数与每风扇设置。内置方案的名字不能重复使用。")
        }
    }

    // The heading is a LocalizedStringKey, not a String: taking String here meant
    // Text(title) got a String expression and the three headings were never
    // looked up. `names` stays a String — it carries user-saved profile names,
    // which are data and must not be run through the table.
    private func group(_ title: LocalizedStringKey, _ names: [String], custom: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            ForEach(names, id: \.self) { card($0, custom: custom) }
        }
    }

    /// `installed` decides the 当前 badge, `cfg` decides the checkmark. Reading
    /// both from one source would make a card announce itself as installed the
    /// moment it is selected — the same class of lie this redesign exists to
    /// remove.
    private func card(_ name: String, custom: Bool) -> some View {
        let target = FanConfig.preset(name) ?? ProfileStore.config(name)
        let selected = selectedName == name
        let isInstalled = installedName == name
        return Button {
            if let p = target { cfg = p.carryingSettings(from: cfg) }
        } label: {
            HStack(spacing: 12) {
                thumbnail(target)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        // `name` is the IDENTITY (it selects the config and is
                        // what rules.json stores); the label is what a person
                        // reads. A saved profile has no preset behind it, so it
                        // shows its own name — those are user-typed and are not
                        // translated.
                        Text(Preset(rawValue: name)?.label ?? name)
                            .font(.system(size: 13, weight: .semibold))
                        if isInstalled {
                            Text("当前").font(.system(size: 9))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                                .foregroundStyle(.secondary)
                        }
                        if name == Preset.default.rawValue {
                            Text("推荐").font(.system(size: 9))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(blurb(name, custom: custom))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                if custom {
                    Menu {
                        Button("用当前设置更新「\(name)」") {
                            if ProfileStore.save(name, cfg) { profiles = ProfileStore.load() }
                            else { onStatus(String(localized: "方案文件无法读写"), true) }
                        }
                        Button("删除「\(name)」", role: .destructive) {
                            if ProfileStore.remove(name) { profiles = ProfileStore.load() }
                            else { onStatus(String(localized: "删除失败,方案文件无法读写"), true) }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .frame(width: 20)
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.3))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(selected ? Color.accentColor.opacity(0.35) : Color.secondary.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func blurb(_ name: String, custom: Bool) -> String {
        if custom { return String(localized: "你保存的设置") }
        return Preset(rawValue: name)?.blurb ?? ""
    }

    private var selectedName: String? {
        cfg.presetName ?? profiles.first { $0.config.carryingSettings(from: cfg) == cfg }?.name
    }
    private var installedName: String? {
        installed.presetName
            ?? profiles.first { $0.config.carryingSettings(from: installed) == installed }?.name
    }

    /// A FIXED 60–110 × 0–100 frame, deliberately not normalised per profile.
    /// Each profile's own range would draw all six identically — what actually
    /// distinguishes them is the horizontal position of the knee (86° for 静音
    /// against 72° for 降温优先), which only survives a shared frame.
    private func thumbnail(_ c: FanConfig?) -> some View {
        let pts = c.map { FanConfig.effectiveCurve($0.curve, floor: $0.min_duty_pct) } ?? []
        return Chart {
            ForEach(Array(pts.enumerated()), id: \.offset) { _, pt in
                LineMark(x: .value("t", pt.t), y: .value("p", pt.p))
                    .interpolationMethod(.linear)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .chartXScale(domain: 60...110)
        .chartYScale(domain: 0...100)
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .frame(width: 64, height: 26)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.07)))
    }
}
