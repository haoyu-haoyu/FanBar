// The three things worth interrupting for.
//
// Each needs a sustained condition, not a single sample: the die reading swings
// several degrees between adjacent reads, and a notification that fires on noise
// is one you learn to dismiss without reading. Each is also rate-limited — the
// second notification about a fan that is still seized tells you nothing new.

import Foundation
import UserNotifications

final class Alerts {
    /// Re-checked rather than latched: authorisation can be granted after launch,
    /// and a single early denial should not disable alerts for the process
    /// lifetime.
    private var authorised = false
    private var lastAuthCheck = Date.distantPast
    private var counters: [String: Int] = [:]
    private var lastSent: [String: Date] = [:]
    /// Highest media-error count already reported — see the edge comment below.
    private var notifiedMediaErrors = 0

    /// Samples arrive every 2s.
    private let sustain = 60          // 2 minutes
    private let stallSustain = 15     // 30 seconds
    private let cooloff: TimeInterval = 1800

    func requestAuthorisation() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { ok, _ in
                self.authorised = ok
            }
    }

    /// Returns whether a notification was actually posted — false when
    /// unauthorised or still inside the cool-off. Callers that latch on having
    /// reported something need to know the difference.
    @discardableResult
    private func post(_ key: String, title: String, body: String) -> Bool {
        if !authorised, Date().timeIntervalSince(lastAuthCheck) > 60 {
            lastAuthCheck = Date()
            UNUserNotificationCenter.current().getNotificationSettings { s in
                self.authorised = (s.authorizationStatus == .authorized
                                   || s.authorizationStatus == .provisional)
            }
        }
        guard authorised else { return false }
        if let last = lastSent[key], Date().timeIntervalSince(last) < cooloff { return false }
        lastSent[key] = Date()

        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "\(key)-\(Int(Date().timeIntervalSince1970))",
                                  content: c, trigger: nil))
        return true
    }

    /// Advances a counter while the condition holds and resets it when it does
    /// not, so only a sustained condition fires.
    /// The label the rest of the app uses for this fan.
    static func fanName(_ i: Int) -> String {
        // NOT `resolved(i).name`. `resolved` implements the DAEMON's
        // inheritance rule — one entry applies to every fan — which is right
        // for the settings the daemon parses and wrong for `name`, which it
        // does not parse at all. `makeUniform` deliberately leaves a lone
        // `[{"name":"进气"}]` behind, so resolved() handed that label to every
        // fan and the notification named the healthy one.
        // ONE read. Bounds-checking load A and then subscripting load B is not
        // a bounds check: `apply` installs by rename(), so a second read can
        // legitimately return a valid config with fewer entries — and
        // `fans?[i]` is a plain array subscript, so optional chaining does not
        // make it safe. A rule firing between the two reads would have trapped.
        let names = FanConfig.load()?.fans
        let n = (names?.indices.contains(i) == true ? names?[i].name : nil) ?? ""
        return n.isEmpty ? String(format: String(localized: "风扇 %lld"), i + 1) : n
    }

    private func hold(_ key: String, _ condition: Bool, _ needed: Int) -> Bool {
        if !condition { counters[key] = 0; return false }
        let n = (counters[key] ?? 0) + 1
        counters[key] = n
        // >= not ==: with ==, the single qualifying sample can be swallowed by
        // the cool-off and the episode is then never reported. lastSent is the
        // rate limiter; this is only the sustain test.
        return n >= needed
    }

    func evaluate(_ s: Snapshot) {
        // 1. Commanded but not achieved. The daemon logs this; nobody reads logs.
        //    Only meaningful while armed, and only once the target is not a
        //    moving ramp target.
        for (i, f) in s.fans.enumerated() {
            let stalled = f.manual && f.target > 0 && (f.target - f.actual) > 800
            if hold("stall\(i)", stalled, stallSustain) {
                // 1-based, and the user's own name when they set one. Every
                // other surface — the settings cards, the curve tabs, the
                // widget, advisor — counts from 1; a notification saying
                // "风扇 1" about index 1 sends you to inspect the wrong fan,
                // and on a single-fan Mac it named a "风扇 0" that does not
                // exist anywhere in the UI.
                post("stall\(i)", title: String(format: String(localized: "%@ 未达到目标转速"), Alerts.fanName(i)),
                     body: String(format: String(localized: "命令 %.0f rpm,实际 %.0f rpm,持续 30 秒。检查是否有异物或风扇故障。"),
                                  f.target, f.actual))
            }
        }

        // 2. Sustained high temperature. 95C is where the curve is already at or
        //    near maximum, so this means the fans are not keeping up.
        if let hot = s.hottest {
            if hold("hot", hot >= 95, sustain) {
                post("hot", title: String(localized: "持续高温"),
                     body: String(format: String(localized: "最热 %.1f°C,已持续 2 分钟。风扇 %.0f rpm。"),
                                  hot, (s.fans.filter(\.manual).map(\.actual).max() ?? s.fans.first?.actual ?? 0)))
            }
        }

        // 3. Drive faults. These do not resolve on their own and are the one
        //    category here worth a notification the first time they appear.
        // Keyed on the VALUE, not on presence: a warning that changes 0x01 -> 0x08
        // is new information and must notify again.
        if let cw = s.driveCriticalWarning, cw != 0, hold("drivecw-\(cw)", true, 1) {
            post("drivecw-\(cw)", title: String(localized: "硬盘报告严重警告"),
                 body: String(format: String(localized: "NVMe critical warning = 0x%02x。建议立即备份并检查。"), cw))
        }
        // Media errors are a CUMULATIVE count, so neither of the shapes above
        // fits. Keyed on the value (driveerr-\(me)) every new error mints a new
        // key that never matches the cool-off, so it notifies every time and
        // both dictionaries grow without bound. Keyed on a FIXED string with
        // hold(_, true, 1) the condition can never go false, so it re-fires
        // every cool-off forever — which is the "train the user to dismiss it"
        // failure these alerts exist to avoid.
        //
        // What is actually wanted is an edge: notify when the count goes up.
        // The latch advances only when post() really sent, so an increment that
        // lands inside the cool-off is reported by the next one rather than lost.
        if let me = s.driveMediaErrors, me > notifiedMediaErrors {
            if post("driveerr", title: String(localized: "硬盘出现介质错误"),
                    body: String(format: String(localized: "累计 %lld 次介质/数据完整性错误。建议备份并关注。"), me)) {
                notifiedMediaErrors = me
            }
        }
        if let dt = s.driveTemp, hold("drivehot", dt >= 70, sustain) {
            post("drivehot", title: String(localized: "硬盘温度偏高"),
                 body: String(format: String(localized: "%.0f°C,已持续 2 分钟。"), dt))
        }

        // 4. macOS itself says it is throttling. This is the one that actually
        //    costs performance, as opposed to merely looking alarming.
        //    isSevere, not isPressured: "fair" is routine under load.
        if hold("pressure", Pressure.isSevere(s.thermalState), sustain) {
            post("pressure", title: String(localized: "系统正在热限制"),
                 body: String(format: String(localized: "macOS 报告热压力为「%@」,已持续 2 分钟。性能正在被限制。"),
                              Pressure.short(s.thermalState)))
        }
    }
}
