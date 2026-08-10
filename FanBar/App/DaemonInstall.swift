// Getting the daemon onto a machine that has never seen it.
//
// FanBar can be dragged to /Applications, but a root LaunchDaemon cannot — so
// the daemon binary, its plist and a default config ride inside the app bundle
// and are installed on first run through one authorization prompt. Before this
// existed the app simply assumed /usr/local/libexec/fanctl was already there:
// on a fresh machine every menu action failed with "sudo: a password is
// required" and then an authorization dialog that also failed, with nothing
// anywhere saying the daemon was missing.

import Foundation
import AppKit
import CryptoKit

enum DaemonInstall {
    /// Where the payload lives inside the bundle. Staged into a temp directory
    /// before installing, because the script must chown what it copies and the
    /// app bundle is read-only (and, on a downloaded copy, quarantined).
    private static var payload: URL? {
        Bundle.main.resourceURL.map { $0.appendingPathComponent("daemon") }
    }

    enum State: Equatable {
        case installed          // present and identical to what we ship
        case outdated           // present but a different build
        case missing
        case noPayload          // a dev build with nothing embedded
    }

    /// Where the installer records which payload it installed.
    private static let marker = "/usr/local/libexec/.fanctl-payload"

    static func state() -> State {
        guard let p = payload,
              let shipped = try? Data(contentsOf: p.appendingPathComponent("fanctl"))
        else { return .noPayload }
        guard FileManager.default.fileExists(atPath: FanCtl.path) else { return .missing }

        // NOT a byte comparison of the two binaries. clang is not
        // byte-deterministic — two identical invocations differ in the Mach-O
        // UUID, and the output path is embedded as well (measured: the same
        // source compiled twice gave two different hashes) — so comparing them
        // would announce an update after every rebuild, changed or not. The
        // installer records the hash of the payload it installed; comparing
        // against that answers "is what is installed the thing I ship".
        let mine = SHA256.hash(data: shipped).map { String(format: "%02x", $0) }.joined()
        guard let recorded = try? String(contentsOfFile: marker, encoding: .utf8)
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
        else { return .outdated }        // installed by an older build, or by hand
        return recorded == mine ? .installed : .outdated
    }

    /// Runs the embedded installer as root. One prompt, the system's own.
    /// Returns nil on success or a message to show.
    @discardableResult
    static func run(uninstall: Bool = false, keepConfig: Bool = true) -> String? {
        guard let p = payload else { return String(localized: "这个构建里没有内置守护进程") }
        // Copy out of the bundle first: `install` inside the script changes
        // ownership, and the bundle is read-only.
        let stage = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fanbar-daemon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stage) }
        do { try FileManager.default.copyItem(at: p, to: stage) }
        catch { return String(format: String(localized: "无法准备安装文件:%@"), error.localizedDescription) }

        let script = stage.appendingPathComponent("install-daemon.sh").path
        // Single-quoted, and the only interpolated value is a path we just
        // created ourselves — but quoting it is what keeps that true if this
        // ever takes a caller-supplied path.
        func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // The uid is passed EXPLICITLY. Inside `do shell script ... with
        // administrator privileges` the script runs as root with SUDO_USER
        // unset (measured: SUDO_USER=[] uid=0), so the installer cannot work
        // out who to write the sudoers rule for — it used to silently skip it.
        var cmd = "/bin/bash \(shq(script)) \(shq(stage.path))"
        cmd += uninstall ? " uninstall '' \(keepConfig ? "keep" : "purge")"
                         : " '' \(getuid())"
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\")
                         .replacingOccurrences(of: "\"", with: "\\\"")

        var err: NSDictionary?
        _ = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?
            .executeAndReturnError(&err)
        if let err {
            // -128 is the user cancelling, which is not a failure to report as one.
            if (err[NSAppleScript.errorNumber] as? Int) == -128 { return String(localized: "已取消") }
            return err[NSAppleScript.errorMessage] as? String ?? String(localized: "安装失败")
        }
        return nil
    }

    /// Asks, once, at launch. A modal alert rather than a silent install: this
    /// puts a root daemon on the machine and starts it at boot, which is not
    /// something to do behind someone's back.
    static func offerIfNeeded() {
        let s = state()
        guard s == .missing || s == .outdated else { return }

        let a = NSAlert()
        a.messageText = s == .missing ? String(localized: "需要安装后台组件")
                                      : String(localized: "后台组件需要更新")
        a.informativeText = s == .missing
            ? String(localized: """
              FanBar 要控制风扇,需要一个以 root 运行的后台程序 —— 读写风扇转速的\
              接口只对 root 开放。

              将会安装:
              • /usr/local/libexec/fanctl(后台程序)
              • /Library/LaunchDaemons/com.local.fanctl.plist(开机启动)
              • /etc/fanctl.json(默认配置,已有的不会被覆盖)
              • /etc/sudoers.d/fanctl(让菜单里的操作不必每次输密码)

              接下来会弹出系统的授权框。不装也可以继续用,但只能看温度,不能控制风扇。
              """)
            : String(localized: "内置的后台程序与已安装的版本不一致。更新会重启后台程序,期间风扇会短暂交还给 macOS。")
        a.addButton(withTitle: s == .missing ? String(localized: "安装") : String(localized: "更新"))
        a.addButton(withTitle: String(localized: "以后再说"))
        a.alertStyle = .informational
        guard a.runModal() == .alertFirstButtonReturn else { return }

        if let problem = run() {
            let f = NSAlert()
            f.messageText = String(localized: "安装失败")
            f.informativeText = problem
            f.alertStyle = .warning
            f.runModal()
        }
    }
}
