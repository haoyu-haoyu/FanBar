// Settings pane for the per-application rules.
import SwiftUI

struct RulesView: View {
    /// Owned by the settings shell, not by this view. Panes live in a `switch`,
    /// so leaving 自动规则 destroys the view — and with it every unsaved edit,
    /// silently, with no prompt and no dirty marker. `cfg` survived that only
    /// because it was already on the shell.
    @Binding var set: RuleSet
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Toggle("按运行的程序自动切换", isOn: $set.enabled)
                    .toggleStyle(.switch)
                Spacer()
                Text("改动会随窗口底部的「应用」一起保存")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Text("检测到匹配的进程时切换到对应预设,进程退出后回到默认。匹配是对可执行文件路径做包含判断,连续 15 秒成立才切换。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("默认预设").font(.callout)
                Picker("", selection: $set.fallback) {
                    ForEach(FanConfig.presetNames, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width: 130)
                Spacer()
            }

            Divider()

            if set.rules.isEmpty {
                Text("还没有规则。加一条,例如进程包含 “python” → 训练模式。")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            ForEach($set.rules) { $rule in
                HStack(spacing: 8) {
                    Toggle("", isOn: $rule.enabled).labelsHidden()
                    TextField("进程名包含", text: $rule.process)
                        .textFieldStyle(.roundedBorder).frame(width: 170)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Picker("", selection: $rule.preset) {
                        ForEach(FanConfig.presetNames, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(width: 130)
                    Button {
                        set.rules.removeAll { $0.id == rule.id }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }

            HStack {
                Button {
                    set.rules.append(Rule(process: "", preset: Preset.training.rawValue))
                } label: { Label("添加规则", systemImage: "plus") }
                Spacer()
                // No 保存 button here. One window, one obligation: the shared
                // 应用 writes the rules too, and the footer names them in its
                // pending list. Two save buttons on one screen — one always
                // enabled, one greyed, writing different files — was the
                // confusion, not the fix.
            }

            // Rules rewrite the live configuration, so say plainly what will and
            // will not be touched.
            Text("规则只在命名预设之间切换。若当前配置是你手动调过的曲线(显示为「自定义」),规则引擎会让开,不会覆盖它 —— 每风扇设置不算手动改曲线,规则照常生效。")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 600, alignment: .leading)
    }
}

extension Notification.Name {
    static let fanbarUserChosePreset = Notification.Name("fanbar.preset.chosen")
    /// Posted when the cached settings window is shown again, so the panes can
    /// re-read what may have changed while it was closed.
    static let fanbarSettingsWillShow = Notification.Name("fanbar.settings.willShow")
}
