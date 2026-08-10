// Switches profile based on what is actually running.
//
// The motivation: precool exists because cooling before a load beats reacting to
// it, but it only helps if someone remembers to click it. TG Pro's auto-boost
// triggers on temperature, which by definition is late — the heat is already in
// the heatsink. Triggering on the workload's arrival is a different thing, and
// nothing on the market appears to do it.
//
// Two safeguards, because this rewrites the live fan configuration:
//   - Debounced in BOTH directions. A process that appears for two seconds must
//     not rewrite the config, and neither must a momentary gap between epochs.
//   - It only ever moves between named presets. If the live configuration is
//     something hand-edited that no rule produced, the engine stands down rather
//     than overwriting work it did not create.

import Foundation
import Darwin

struct Rule: Codable, Equatable, Identifiable {
    var id = UUID()
    var process: String       // substring match against the executable path
    var preset: String
    var enabled: Bool = true
}

struct RuleSet: Codable, Equatable {
    var enabled: Bool = false
    var fallback: String = Preset.balanced.rawValue
    var rules: [Rule] = []

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FanBar/rules.json")

    static func load() -> RuleSet {
        guard let d = try? Data(contentsOf: url),
              let r = try? JSONDecoder().decode(RuleSet.self, from: d) else { return RuleSet() }
        return r
    }

    /// Returns whether it actually landed. Swallowing both `try?`s let the pane
    /// show 已保存 for a write that failed, and the shell then marked the
    /// in-memory copy as matching the file — so the next time the window was
    /// shown the unchanged file was reloaded over the edits.
    @discardableResult
    func save() -> Bool {
        try? FileManager.default.createDirectory(at: RuleSet.url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(self) else { return false }
        return (try? d.write(to: RuleSet.url, options: .atomic)) != nil
    }
}

/// Executable paths of every running process. Uses libproc rather than forking
/// `ps` every few seconds.
func runningProcessPaths() -> [String] {
    // SysSampler.allPids, not proc_listallpids: the latter reported 144 of 576
    // processes on this machine, so a rule could fail to match an application
    // that is plainly running — silently, since a rule that never fires looks
    // exactly like a rule that was never meant to fire.
    let pids = SysSampler.allPids()
    var out: [String] = []
    out.reserveCapacity(pids.count)
    // PROC_PIDPATHINFO_MAXSIZE is a C macro (MAXPATHLEN * 4) and is not
    // visible to Swift; proc_pidpath rejects anything smaller.
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    for pid in pids {
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            out.append(String(cString: buf))
        }
    }
    return out
}

final class RuleEngine {
    /// The verdict waiting out the debounce, and when it started. One value, so
    /// a stale timestamp against a cleared preset is unrepresentable — they were
    /// two fields set together and cleared in four places, only one of which
    /// cleared both.
    private var pending: (preset: String, since: Date)?
    /// The rules' previous verdict. The engine acts on CHANGES in it, so a
    /// restart adopts the current state instead of asserting the fallback over a
    /// preset the user picked by hand.
    private var lastWant: String?
    /// True between enacting a verdict and confirming it landed. Separating this
    /// from the verdict comparison is what lets a manual preset choice suppress
    /// the engine WITHOUT also suppressing the retry of a failed apply — the two
    /// used to share one condition, so fixing either broke the other.
    ///
    /// It is also what keeps a failed apply from being mistaken for a live one:
    /// nothing records the preset as enacted until `confirmApplied`, because
    /// committing it before the privileged call returned meant a failure — no
    /// sudoers rule, a rejected config, a cancelled dialog — left the engine
    /// believing the preset was live and suppressing every later attempt, with
    /// no error anywhere.
    private var applyPending = false
    /// Both directions need the same patience: 15s at a 5s poll.
    private let debounce: TimeInterval = 15
    private var lastPoll = Date.distantPast

    /// A human just picked a preset by hand, and the apply succeeded. Which one
    /// does not matter — the live config is the record — only that the engine
    /// should now act on the NEXT change in the rules' verdict rather than
    /// immediately reasserting the current one.
    ///
    /// This has to be told to us rather than inferred: at launch the engine sees
    /// only that the live preset differs from the verdict, which is equally
    /// consistent with "the user chose this" and with "a rule matched at
    /// shutdown and that process is gone" — and converging on the verdict is
    /// right in the second case.
    func userChose() {
        // lastWant is deliberately NOT touched: the rules' verdict has not
        // changed, so the engine should simply stay quiet until it does.
        // Setting it here made lastWant disagree with want, and disagreement is
        // the TRIGGER condition, not the suppressor — which overwrote the very
        // choice this is meant to protect.
        pending = nil
        applyPending = false
    }

    /// No parameter: nothing records WHICH preset is enacted any more, because
    /// nothing needed to — `FanConfig.load()?.presetName` is the truth and it is
    /// one line away. The field that used to hold it was write-only.
    func confirmApplied() {
        applyPending = false
        failures = 0
    }

    /// Back off after repeated failures and surface it once, rather than
    /// spawning sudo every 20s forever with the reason only in Console.
    private(set) var failures = 0
    private var backoffUntil = Date.distantPast
    func recordFailure() -> Bool {
        failures += 1
        if failures >= 3 { backoffUntil = Date().addingTimeInterval(300) }
        return failures == 3          // true exactly once per failing episode
    }

    /// Returns a preset to apply, or nil when nothing should change.
    func evaluate() -> FanConfig? {
        guard Date() >= backoffUntil else { return nil }
        guard Date().timeIntervalSince(lastPoll) >= 5 else { return nil }
        lastPoll = Date()
        // Loaded unconditionally. This used to stat the file and reload only on
        // a changed mtime, backed up by a notification the Settings pane posted
        // on save — four moving parts to avoid one read of a 200-byte file at
        // 0.2 Hz. The notification-only version silently ignored edits made any
        // other way, which is how the first end-to-end test found the engine
        // doing nothing at all; an unconditional load cannot have that failure.
        let config = RuleSet.load()
        guard config.enabled, !config.rules.isEmpty else { return nil }

        let paths = runningProcessPaths()
        let match = config.rules.first { r in
            r.enabled && !r.process.isEmpty
                && paths.contains { $0.localizedCaseInsensitiveContains(r.process) }
        }
        let want = match?.preset ?? config.fallback

        // Stand down whenever the live configuration is not a named preset: that
        // means a human edited it, and overwriting it would lose their work.
        //
        // The guard is unconditional on purpose. It once also required that the
        // engine had never applied anything, which made the promise worthless:
        // after a single switch it would happily overwrite a hand-tuned curve,
        // which is exactly what the Settings pane says it will not do.
        guard let live = FanConfig.load() else { return nil }
        if live.presetName == nil {
            pending = nil
            return nil
        }
        // First poll of this launch: seed from what is actually in force, not
        // from the verdict. Seeding from `want` would mark stale state as
        // already enacted and it would never converge.
        if lastWant == nil {
            lastWant = live.presetName
            return nil
        }
        // Act on a CHANGE in the verdict, or on an apply that has not landed yet.
        if want == lastWant && !applyPending { pending = nil; return nil }

        if pending?.preset != want {
            pending = (want, Date())
            return nil
        }
        guard let p = pending, Date().timeIntervalSince(p.since) >= debounce else { return nil }

        // Resolve BEFORE latching. An unresolvable name — rules.json from an
        // older build, or hand-edited — used to set applyPending with nothing to
        // apply, and the engine then went permanently inert with nothing said.
        guard let cfg = FanConfig.presetToApply(want) else {
            NSLog("FanBar: 规则里的预设「%@」不存在,已忽略", want)
            pending = nil
            return nil
        }
        // The 应用 button checks this; the engine did not, so a hand-edited bad
        // per-fan curve carried across by `presetToApply` made every rule
        // transition fail against a daemon that refuses the whole config.
        guard cfg.allCurvesValid else {
            NSLog("FanBar: 当前配置里有不合法的曲线,规则引擎让开")
            pending = nil
            return nil
        }
        pending = nil
        lastWant = want
        applyPending = true
        return cfg
    }
}
