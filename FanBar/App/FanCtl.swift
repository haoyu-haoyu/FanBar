// Every privileged call the UI makes goes through here.
//
// Preferred path is the narrow sudoers rule in /etc/sudoers.d/fanctl, which needs
// no password. When that is absent, fall back to the native authorization dialog
// so the feature still works — the password goes to macOS either way, never
// through this process.

import Foundation

enum FanCtl {
    static let path = "/usr/local/libexec/fanctl"

    @discardableResult
    /// `interactive` gates the password-dialog fallback. Anything triggered by a
    /// timer — the rule engine — must pass false: popping a modal root prompt the
    /// user never initiated is not an acceptable failure mode for an automatic
    /// action.
    static func run(_ args: [String], stdin: Data? = nil,
                    interactive: Bool = true) -> (ok: Bool, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", path] + args

        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = out
        if stdin != nil { p.standardInput = inp }

        // Localised here, not at the call site: this string is put straight on
        // screen by Settings' status Label, which takes a String and so never
        // reaches the lookup table on its own.
        do { try p.run() } catch { return (false, String(localized: "无法执行 sudo")) }
        if let stdin {
            inp.fileHandleForWriting.write(stdin)
            try? inp.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if p.terminationStatus == 0 { return (true, text) }
        // A sudo refusal is distinguishable from fanctl's own rejection: sudo
        // prints its own diagnostic and never reaches the binary. Only that is
        // worth retrying through the dialog — an empty output means the binary
        // ran and failed, which a dialog cannot fix.
        if interactive && text.contains("sudo:") {
            return authFallback(args, stdin: stdin)
        }
        return (false, text)
    }

    private static func authFallback(_ args: [String], stdin: Data?) -> (Bool, String) {
        // Single-quote every argument. Callers pass literals today, so there is
        // no injection now — but that safety is accidental, and the first
        // user-derived argument would otherwise become root command execution.
        func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var cmd = ([path] + args).map(shq).joined(separator: " ")
        if let stdin, let s = String(data: stdin, encoding: .utf8) {
            // printf, not echo: the payload is JSON with braces and quotes.
            let b64 = Data(s.utf8).base64EncodedString()
            cmd = "echo \(b64) | base64 -d | " + cmd
        }
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\")
                         .replacingOccurrences(of: "\"", with: "\\\"")
        var err: NSDictionary?
        let r = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?
            .executeAndReturnError(&err)
        if err != nil { return (false, String(localized: "已取消或失败")) }
        return (true, r?.stringValue ?? String(localized: "已应用"))
    }

    static func apply(_ json: Data, interactive: Bool = true) -> (Bool, String) {
        let (ok, out) = run(["apply"], stdin: json, interactive: interactive)
        if ok { return (true, String(localized: "已应用并热重载")) }
        // The daemon's last line is "refusing to apply: N value(s) rejected
        // (see above)" — and "above" was exactly what this used to throw away,
        // leaving no way to learn WHICH key was refused. The named-key lines
        // come first, so they are what the user needs.
        let lines = out.split(separator: "\n").map(String.init)
                       .filter { !$0.isEmpty }
        let reasons = lines.filter { $0.hasPrefix("config:") }
        if !reasons.isEmpty { return (false, reasons.joined(separator: "\n")) }
        return (false, lines.last ?? String(localized: "应用失败"))
    }
}
