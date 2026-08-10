// What is installed, and how to remove it.
//
// A tool that puts a root daemon, a LaunchDaemon and a sudoers rule on someone
// else's machine owes them a way to see that list and undo it. Until this pane
// existed the DMG's own instructions had to send people to the command line.

import SwiftUI
import ServiceManagement

struct AboutView: View {
    @State private var daemon = DaemonInstall.state()
    @State private var confirming = false
    @State private var keepConfig = true
    @State private var busy = false
    /// The message AND whether it is a failure. Kept as two fields because the
    /// success/failure fact is already known at the call site — `run()` returns
    /// nil on success — and it was being thrown away and then guessed back out
    /// of the display text with `hasPrefix("已")`. That works only in Chinese:
    /// once localised, "Installed" does not begin with 已 and every success
    /// message renders red.
    @State private var message: String?
    @State private var messageIsError = false

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("关于").font(.title3.weight(.semibold))

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("版本", version)
                row("后台组件", daemonLabel)
                row("开机启动", loginLabel)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("安装了什么").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                // Named explicitly rather than described. Someone deciding
                // whether to trust this should be able to go and look.
                //
                // Localised here rather than in the Text below: the row is
                // "• " + line, and a concatenation is a String expression that
                // Text will not look up. The path itself is not translated —
                // only the description after the dash — but the key is the
                // whole line, so the whole line goes through String(localized:).
                ForEach([String(localized: "/usr/local/libexec/fanctl — 后台程序,以 root 运行"),
                         String(localized: "/Library/LaunchDaemons/com.local.fanctl.plist — 开机启动它"),
                         String(localized: "/etc/fanctl.json — 风扇配置"),
                         String(localized: "/etc/sudoers.d/fanctl — 让菜单里的四个操作不必每次输密码"),
                         String(localized: "/etc/fanctl.calib.json — 传感器标定结果(跑过 calibrate 才有)"),
                         String(localized: "/var/log/fanctl.log — 运行日志")], id: \.self) { line in
                    Text("• " + line).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            if let message {
                Text(message).font(.caption)
                    .foregroundStyle(messageIsError ? Color.red : .secondary)
            }

            HStack {
                Button(daemon == .installed ? "重新安装后台组件" : "安装后台组件") {
                    busy = true
                    let problem = DaemonInstall.run()
                    messageIsError = problem != nil
                    message = problem ?? String(localized: "已安装")
                    daemon = DaemonInstall.state()
                    busy = false
                }
                Spacer()
                // Enabled even when nothing is installed. The uninstall path is
                // also the only route to 卸载并删除配置, and a config the daemon
                // refuses is exactly the state that leaves 未安装 on screen —
                // greying it out there meant the one button that could fix it
                // was unreachable precisely when it was needed.
                Button("卸载后台组件…", role: .destructive) { confirming = true }
                    .disabled(daemon == .noPayload)
            }
            .disabled(busy)
        }
        .confirmationDialog("卸载后台组件?", isPresented: $confirming) {
            Button("卸载,保留我的配置", role: .destructive) { uninstall(keepConfig: true) }
            Button("卸载并删除配置", role: .destructive) { uninstall(keepConfig: false) }
            Button("取消", role: .cancel) {}
        } message: {
            // One literal, not two joined with +: a concatenation is a String
            // expression, so Text picks the non-localising initialiser and the
            // sentence never reaches Localizable.strings.
            Text("风扇会交还给 macOS。FanBar 本身不会被删除 —— 卸载后台组件后,把它拖进废纸篓即可。")
        }
        .onAppear { daemon = DaemonInstall.state() }
    }

    private func uninstall(keepConfig: Bool) {
        busy = true
        let problem = DaemonInstall.run(uninstall: true, keepConfig: keepConfig)
        messageIsError = problem != nil
        message = problem ?? String(localized: "已卸载,风扇已交还 macOS")
        daemon = DaemonInstall.state()
        busy = false
    }

    // The label is a LocalizedStringKey, not a String: taking String here meant
    // Text(k) got a String expression and the three row labels were never
    // looked up. The value stays a String — it carries the version number and
    // the two computed labels, which localise themselves at their source.
    private func row(_ k: LocalizedStringKey, _ v: String) -> some View {
        GridRow {
            Text(k).font(.caption).foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(v).font(.system(size: 12))
        }
    }

    private var daemonLabel: String {
        switch daemon {
        case .installed: return String(localized: "已安装,与这个版本一致")
        case .outdated:  return String(localized: "已安装,但版本不一致 —— 建议重新安装")
        case .missing:   return String(localized: "未安装(只能看温度,不能控制风扇)")
        case .noPayload: return String(localized: "这个构建里没有内置后台组件")
        }
    }

    private var loginLabel: String {
        switch SMAppService.mainApp.status {
        case .enabled:        return String(localized: "已开启")
        case .requiresApproval: return String(localized: "等待在「系统设置 → 登录项与扩展」中批准")
        default:              return String(localized: "未开启 —— 重启后菜单栏图标不会自动出现")
        }
    }
}
