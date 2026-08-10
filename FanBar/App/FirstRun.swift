// The one question worth asking, once.
//
// After the daemon is installed the machine is already being controlled — by
// 降温优先, because that is what install.sh has always dropped into /etc. That
// is a defensible default and a bad first impression: the app never says a
// policy was chosen, never says which, and never offers the one axis anybody
// actually cares about. Everything else in the settings window is refinement.
//
// Three buttons, then done. Not a wizard: there is exactly one decision here
// that a new user can make meaningfully, and pages of anything else would be
// asking them to have opinions they do not have yet.

import Foundation
import AppKit
import ServiceManagement

enum FirstRun {
    private static let seenKey = "fanbar.firstRun.done"
    private static let loginKey = "fanbar.loginItem.offered"

    static var done: Bool {
        get { UserDefaults.standard.bool(forKey: seenKey) }
        set { UserDefaults.standard.set(newValue, forKey: seenKey) }
    }

    /// Runs after the daemon is known to be installed. Silent on every launch
    /// after the first.
    static func offerIfNeeded() {
        guard !done else { return }
        done = true                       // once, even if they close it

        let a = NSAlert()
        a.messageText = String(localized: "想让这台机器偏安静,还是偏凉快?")
        a.informativeText = String(localized: """
            风扇转得越快越凉,也越吵 —— 这条取舍没有正确答案,取决于你在意什么。

            随时可以在「设置 → 方案」里改,那里还有另外三个更具体的方案。
            """)
        // Order is the trade-off, left to right, so the row itself reads as a
        // scale. The default sits on the right because it is what the config
        // already contains — pressing it changes nothing, which is the honest
        // meaning of "推荐".
        a.addButton(withTitle: String(localized: "凉快优先(推荐)"))
        a.addButton(withTitle: String(localized: "折中"))
        a.addButton(withTitle: String(localized: "安静优先"))
        a.alertStyle = .informational

        let choice: Preset
        switch a.runModal() {
        case .alertSecondButtonReturn: choice = .balanced
        case .alertThirdButtonReturn:  choice = .quiet
        default:                       choice = .cooling
        }

        // Carry across whatever the installed config already says about things
        // a preset does not define — the same rule the profile picker uses.
        let target = FanConfig.load().map { choice.config.carryingSettings(from: $0) }
                  ?? choice.config
        guard let data = target.json() else { return }
        DispatchQueue.global().async {
            let (ok, msg) = FanCtl.apply(data)
            if !ok { NSLog("FanBar: 首次配置应用失败: %@", msg) }
        }
    }

    /// Asked separately and later, because it is a different kind of question —
    /// the profile is about fans, this is about the app.
    ///
    /// `SMAppService.mainApp` registers a LOGIN ITEM, not a LaunchDaemon. The
    /// notarization requirement in ServiceManagement applies to bundles that
    /// contain daemons; a login item only has to be properly signed, so this
    /// works on an un-notarised build. The user can also see and revoke it in
    /// 系统设置 → 通用 → 登录项与扩展, which a hand-written LaunchAgent does not
    /// make nearly as visible.
    static func offerLoginItem() {
        guard !UserDefaults.standard.bool(forKey: loginKey) else { return }
        UserDefaults.standard.set(true, forKey: loginKey)
        guard SMAppService.mainApp.status != .enabled else { return }

        let a = NSAlert()
        a.messageText = String(localized: "开机时自动启动 FanBar?")
        a.informativeText = String(localized: """
            后台的风扇控制本来就是开机自启的,和这个开关无关 —— 关掉它只是让菜单栏图标\
            不自动出现,你就看不到温度,也用不了菜单里的操作。

            以后可以在「系统设置 → 通用 → 登录项与扩展」里改。
            """)
        a.addButton(withTitle: String(localized: "开机启动"))
        a.addButton(withTitle: String(localized: "不用"))
        a.alertStyle = .informational
        guard a.runModal() == .alertFirstButtonReturn else { return }

        do { try SMAppService.mainApp.register() }
        catch { NSLog("FanBar: 无法注册登录项: %@", error.localizedDescription) }
    }
}
