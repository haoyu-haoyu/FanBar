// The daemon's world-readable hold mirror, and everything the UI reads from it.
//
// Split out of main.swift, which is the app entry point: this is a model type,
// the settings renderer needs it, and a file that must contain @main cannot be
// compiled into a second target alongside one.

import Foundation

/// The daemon's world-readable hold mirror.
///
/// /var/run/fanctl is 0700 root-only because it is a CONTROL surface — anything
/// that can write there can stand the daemon down. Reading is harmless, so the
/// daemon publishes these two deadlines separately at 0644.
enum DaemonHold {
    struct State {
        var precoolUntil: Date?; var precoolPct: Double?; var standbyUntil: Date?
        /// Per fan, as a share of that fan's own range; -1 where unmeasured.
        var stockPct: [Double] = []
        /// The same figure in rpm, as measured. Not derived from stockPct: 0% of
        /// a 1200-5779 fan is 1200 rpm by arithmetic and 0 rpm in fact.
        var stockRpm: [Double] = []
        /// The SMC result byte from a refused arm, 0 when nothing was refused.
        /// 0x82 is the firmware holding the fans in system mode; 0x86 is the key
        /// not being writable at all.
        var armRefused: Int = 0
        /// What F<i>Md reads instead: 0 auto, 1 manual, 3 the firmware holding
        /// them. The refusal code says the write failed; this says why.
        var armMode: Int = 0
    }
    private static let path = "/var/run/fanctl.status"

    static func read() -> State? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let updated = o["updated"] as? Double else { return nil }
        // The daemon rewrites this at least every 30s, so a stale file means it
        // is not running — in which case its holds are not in force either.
        guard Date().timeIntervalSince1970 - updated < 90 else { return nil }
        func date(_ k: String) -> Date? {
            guard let t = o[k] as? Double, t > 0 else { return nil }
            return Date(timeIntervalSince1970: t)
        }
        return State(precoolUntil: date("precool_until"),
                     precoolPct: o["precool_pct"] as? Double,
                     standbyUntil: date("standby_until"),
                     stockPct: o["stock_pct"] as? [Double] ?? [],
                     stockRpm: o["stock_rpm"] as? [Double] ?? [],
                     armRefused: o["arm_refused"] as? Int ?? 0,
                     armMode: o["arm_mode"] as? Int ?? 0)
    }
}
