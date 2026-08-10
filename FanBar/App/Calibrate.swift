// Running `fanctl calibrate` from the window instead of from a terminal.
//
// Calibration is this project's answer to a problem no name table can solve: the
// SMC FourCCs differ per model and are undocumented, so on a Mac the author has
// never seen, the only honest way to find the die sensors is to heat the machine
// and watch which keys move. It also — since the fans are handed to macOS for
// the whole burn — is the ONLY time this software can observe what macOS itself
// runs the fans at under load, which is the reference every "better than not
// installing this" claim is made against.
//
// All of that was reachable only by typing `sudo fanctl calibrate`. A tool whose
// most valuable measurement requires a terminal has that measurement in name
// only, and the sensors pane said as much: "跑一次 sudo fanctl calibrate".

import Foundation
import AppKit

enum Calibrate {
    /// Per burn phase. The daemon accepts 20s..10m and defaults to this.
    static let defaultSeconds = 60

    /// How long the whole run takes: baseline 8s + CPU burn + cooldown 25s +
    /// GPU burn, plus a scan of every SMC key between phases. The daemon sizes
    /// its own standby window at 2*secs + 120 and this must not claim to be
    /// quicker than that, or the countdown finishes while the machine is still
    /// at 100%.
    static func expectedSeconds(_ secs: Int) -> Int { 2 * secs + 120 }

    /// Runs it as root and returns the daemon's own output.
    ///
    /// NOT FanCtl.authFallback: that builds a bare `do shell script`, and
    /// AppleScript's default reply timeout is 120 seconds — a calibration takes
    /// four minutes and would have failed with "AppleEvent timed out" partway
    /// through, leaving the machine stood down until the standby expired on its
    /// own. Hence the explicit `with timeout`, and osascript as a subprocess
    /// rather than NSAppleScript so nothing has to hold the main thread for
    /// four minutes.
    static func run(seconds: Int = defaultSeconds,
                    completion: @escaping (Bool, String) -> Void) {
        let secs = min(max(seconds, 20), 600)
        func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let cmd = "\(shq(FanCtl.path)) calibrate \(secs)s 2>&1"
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\")
                         .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
            with timeout of \(expectedSeconds(secs) + 300) seconds
              do shell script "\(escaped)" with administrator privileges
            end timeout
            """

        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do { try p.run() } catch {
                // Reaches the sheet as Text(message), a String — localise here.
                // Note the "已取消" below is NOT localised: it is a sentinel the
                // sheet compares against, not copy.
                DispatchQueue.main.async { completion(false, String(localized: "无法启动标定")) }
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ok = p.terminationStatus == 0
            DispatchQueue.main.async {
                // -128 is the user dismissing the authorization dialog, which is
                // a decision rather than a failure to report as one.
                completion(ok, ok ? text
                           : (text.contains("-128") ? "已取消" : text))
            }
        }
    }

    /// Seconds until the daemon takes the fans back, i.e. a REAL countdown
    /// rather than an animated guess. calibrate writes a standby deadline before
    /// it starts and the daemon publishes it; while that is in the future the
    /// machine is genuinely stood down and burning.
    static func remaining() -> Int? {
        guard let until = DaemonHold.read()?.standbyUntil else { return nil }
        let s = Int(until.timeIntervalSinceNow.rounded())
        return s > 0 ? s : nil
    }
}
