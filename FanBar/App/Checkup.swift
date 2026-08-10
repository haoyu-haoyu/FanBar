// "Is the curve I am running actually a good fit for this machine?"
//
// Every fan-control app ships a curve editor and none of them can answer that,
// because none of them know how the machine is used. This does: history.csv has
// been recording every 10 seconds since the app was installed, so the curve can
// be judged against the temperature distribution it actually produced.
//
// This is a port of advisor.py's analysis. It was Terminal-only — and advisor.py
// is not even in the DMG — which meant the single most valuable thing this
// project does was unreachable for anyone who downloaded it.
//
// The rules below are advisor.py's, deliberately unchanged. Two implementations
// of one judgement is exactly the drift this project keeps getting bitten by
// (advisor.py carried its own copy of the daemon's sample threshold and the two
// silently disagreed), so anything edited here must be edited there.

import Foundation

/// This machine's measured stock table, read straight from the daemon's file.
///
/// NOT `Stock.dutyPct(snap:)`. That is the value for the temperature the machine
/// happens to be at RIGHT NOW, published every tick — measuring 30,000 rows of
/// history against it made the verdict depend on when the pane was opened:
/// idle at 60C gave "高于原厂 99.8%, no findings", and the same log thirty
/// seconds later mid-compile at 95C gave "低于原厂 50.3%, raise your floor to
/// 86%". A distribution has to be judged row by row, each against the stock
/// reading for ITS OWN temperature.
///
/// App-only, and deliberately not in Model.swift: the widget compiles that file
/// and is sandboxed, so it cannot open /etc at all.
struct StockTable {
    /// Bucket index -> mean rpm, only for buckets with enough samples.
    private let byBucket: [Int: Double]
    private let lo, hi: Double

    static func load(_ path: String = "/etc/fanctl.stock.json") -> StockTable? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return nil }
        var sys = [CChar](repeating: 0, count: 64)
        var n = sys.count
        sysctlbyname("hw.model", &sys, &n, nil, 0)
        let model = String(cString: sys)
        // A report from another Mac describes different silicon; the daemon
        // discards it outright and so must this.
        guard let m = j["hw_model"] as? String, m == model else { return nil }
        // The threshold comes from the FILE, never a literal here — the daemon
        // owns it, and a second copy is how advisor.py and the daemon came to
        // disagree about the same file earlier in this session.
        let minN = j["min_n"] as? Int ?? 12
        guard let fans = j["fans"] as? [[String: Any]],
              let f = fans.first(where: { ($0["index"] as? Int) == 0 }),
              let lo = f["min"] as? Double, let hi = f["max"] as? Double, hi > lo,
              let buckets = f["buckets"] as? [[String: Any]]
        else { return nil }
        var t: [Int: Double] = [:]
        for b in buckets {
            guard let c = b["c"] as? Int, let rpm = b["rpm"] as? Double,
                  let n = b["n"] as? Int, n >= minN else { continue }
            t[StockTable.bucket(Double(c))] = rpm
        }
        return t.isEmpty ? nil : StockTable(byBucket: t, lo: lo, hi: hi)
    }

    private static func bucket(_ t: Double) -> Int {
        Swift.max(0, Swift.min(13, Int((t - 40) / 5)))
    }

    /// Share of fan 0's range macOS was measured holding it at, at `t`. nil
    /// where nothing was measured at or below that temperature — the same rule
    /// as stock_lookup in fanctl.m, including its refusal to answer from a
    /// HOTTER measurement.
    func pct(at t: Double) -> Double? {
        guard let rpm = rpm(at: t) else { return nil }
        return Swift.min(100, Swift.max(0, (rpm - lo) / (hi - lo) * 100))
    }

    func rpm(at t: Double) -> Double? {
        let k = StockTable.bucket(t)
        guard let best = byBucket.keys.filter({ $0 <= k }).max() else { return nil }
        return byBucket[best]
    }
}

struct Checkup {
    /// One 4°C slice of the temperature distribution.
    struct Bin: Identifiable {
        let lo: Double, hi: Double, share: Double
        var id: Double { lo }
    }
    struct Finding: Identifiable {
        let what: String, suggestion: String
        var id: String { what }
    }

    var hours: Double
    var samples: Int
    var bins: [Bin]
    var median: Double, p90: Double, p99: Double, peak: Double
    var armedShare: Double
    var throttledShare: Double
    /// nil when the daemon has not measured this machine's stock speed yet —
    /// then there is no "better than doing nothing" line to judge against, and
    /// the honest output is to say nothing rather than to guess.
    /// Stock at the CURVE'S FOOT — the only band where min_duty_pct has any
    /// effect, and therefore the only one a floor recommendation should be
    /// about.
    var stockRpmAtFoot: Double?
    var aboveStock: Double?
    var belowStock: Double?
    /// Share of rows the stock table could not speak to. Reported rather than
    /// folded away: excluding them silently would deflate every percentage.
    var unjudgedShare: Double = 0
    var meanArmedDuty: Double?
    var findings: [Finding]
    var suggestedCurve: [[Double]]

    /// Below this there is not enough of a distribution to judge a curve
    /// against, and a confident verdict from twenty minutes of data would be
    /// worse than none. A fresh install sits here, which is the state that has
    /// to be designed for FIRST — the whole point of this pane is a machine
    /// nobody has measured before.
    static let minimumHours: Double = 2
}

extension Checkup {
    /// Reads the log and judges the curve. nil when the log cannot be read at
    /// all; `hours < minimumHours` when it is simply too young.
    static func run(cfg: FanConfig, snap: Snapshot?) -> Checkup? {
        guard let rows = readRows() else { return nil }
        guard let first = rows.first, let last = rows.last else { return nil }

        let temps = rows.map(\.hot)
        let hours = (last.t - first.t) / 3600
        let armed = rows.filter(\.manual)
        let armedShare = Double(armed.count) / Double(rows.count)

        // Same predicate as Pressure.isPressured: "" and "unknown" are absences
        // of a reading, not verdicts. Counting them as throttled would make an
        // older log look like a machine in trouble.
        let throttled = rows.filter { $0.pressure != "nominal" && $0.pressure != "unknown"
                                      && !$0.pressure.isEmpty }
        // Fan 0's resolved curve — the same one advisor.py reads out of
        // /etc/fanctl.json, and the one the stock comparison below is in the
        // duty units of. `resolved` collapses the uniform and per-fan cases.
        let r0 = cfg.resolved(0)
        let foot = r0.curve.first?.first ?? 0
        let top = r0.curve.last?.first ?? 0

        // The stock comparison, only where there IS a measurement of this
        // machine. duty, not fan 0's rpm: duty0 is logged for the fan actually
        // being driven, so it still means "less air than macOS would" when the
        // driven fan is not fan 0.
        let table = StockTable.load()
        var above: Double?, below: Double?, meanDuty: Double?
        var unjudged = 0.0
        if let table {
            // Row by row, each against the stock reading for ITS OWN
            // temperature. Rows outside the measured range are excluded from
            // BOTH the numerator and the denominator, and counted separately.
            let judged = rows.compactMap { r -> (Row, Double)? in
                table.pct(at: r.hot).map { (r, $0) }
            }
            let n = Double(judged.count)
            if n > 0 {
                above = Double(judged.filter { $0.0.duty > $0.1 + 2 }.count) / n
                below = Double(judged.filter { $0.0.manual && $0.0.duty > 0
                                               && $0.0.duty < $0.1 - 2 }.count) / n
                unjudged = 1 - n / Double(rows.count)
            }
        }
        if !armed.isEmpty {
            meanDuty = armed.map(\.duty).reduce(0, +) / Double(armed.count)
        }

        var findings: [Finding] = []
        let idleP = quantile(temps, 0.10)
        if foot < idleP {
            findings.append(Finding(
                what: String(format: String(localized: "起点 %.0f°C 低于你机器 10%% 分位的 %.0f°C —— 风扇几乎从不停转"),
                             foot, idleP),
                suggestion: String(format: String(localized: "把起点移到 %.0f°C 附近,空闲时可交还给系统"),
                                   quantile(temps, 0.35))))
        } else if armedShare < 0.05 {
            findings.append(Finding(
                what: String(format: String(localized: "起点 %.0f°C 高于 P90 的 %.0f°C —— 曲线几乎从未生效"),
                             foot, quantile(temps, 0.90)),
                suggestion: String(format: String(localized: "把起点降到 %.0f°C 才会开始起作用"),
                                   quantile(temps, 0.60))))
        }
        if let peak = temps.max(), peak < top {
            findings.append(Finding(
                what: String(format: String(localized: "曲线顶点 %.0f°C 高于你的实测峰值 %.0f°C —— 最高那一段永远用不到"),
                             top, peak),
                suggestion: String(format: String(localized: "把顶点降到 %.0f°C 附近,让整条曲线都在有效区间内"),
                                   quantile(temps, 0.99))))
        }
        // The floor only ever acts just above the curve's foot, so that is the
        // temperature its recommendation must be about. Recommending the hottest
        // measurement buys no safety — the daemon already applies
        // max(min_duty_pct, stock at this temperature) every tick — and only
        // makes the cold end louder.
        if let b = below, b > 0 {
            let footPct = table?.pct(at: foot)
            findings.append(Finding(
                what: String(localized: "有一段时间命令的转速低于原厂 —— 风扇已被抢到手动,系统无法补救"),
                suggestion: footPct.map { $0 + 3 > r0.min_duty_pct
                    ? String(format: String(localized: "把地板从 %.0f%% 提到 %.0f%% 以上"),
                             r0.min_duty_pct, $0 + 3)
                    : String(localized: "守护进程已按实测原厂逐温度兜底,这里无需再调") }
                    ?? String(localized: "守护进程已按实测原厂逐温度兜底")))
        }
        if throttled.isEmpty && armedShare > 0.5 {
            findings.append(Finding(
                what: String(localized: "全程没有触发系统热限制,而风扇接管了大部分时间"),
                suggestion: String(localized: "温度不是当前的瓶颈 —— 可以考虑更安静的曲线,散热余量是够的")))
        }
        let hiShare = Double(temps.filter { $0 >= 90 }.count) / Double(temps.count)
        if hiShare > 0.15 {
            findings.append(Finding(
                what: String(format: String(localized: "%.0f%% 的时间在 90°C 以上"), hiShare * 100),
                suggestion: String(localized: "这一段值得更陡:曲线在这里的斜率决定持续负载下的稳态温度")))
        }

        return Checkup(
            hours: hours, samples: rows.count,
            bins: distribution(temps),
            median: quantile(temps, 0.50), p90: quantile(temps, 0.90),
            p99: quantile(temps, 0.99), peak: temps.max() ?? 0,
            armedShare: armedShare,
            throttledShare: Double(throttled.count) / Double(rows.count),
            stockRpmAtFoot: table?.rpm(at: foot),
            aboveStock: above, belowStock: below, unjudgedShare: unjudged,
            meanArmedDuty: meanDuty,
            findings: findings, suggestedCurve: suggest(temps))
    }

    /// P35 = idle, hand back below it. P99 = full speed just under the peak.
    private static func suggest(_ temps: [Double]) -> [[Double]] {
        let q = [0.35, 0.70, 0.90, 0.99].map { quantile(temps, $0) }
        var out: [[Double]] = [[q[0].rounded(), 0], [q[1].rounded(), 40],
                               [q[2].rounded(), 75], [q[3].rounded(), 100]]
        // curve_pct_of requires strictly increasing temperatures; on a machine
        // with a narrow distribution two quantiles can land on the same degree.
        for i in 1..<out.count where out[i][0] <= out[i - 1][0] {
            out[i][0] = out[i - 1][0] + 2
        }
        return out
    }

    private static func distribution(_ temps: [Double]) -> [Bin] {
        guard let lo = temps.min(), let hi = temps.max(), hi > lo else { return [] }
        let step = 4.0
        let start = (lo / step).rounded(.down) * step
        let end = (hi / step).rounded(.up) * step
        var out: [Bin] = []
        var x = start
        while x < end {
            let n = temps.filter { $0 >= x && $0 < x + step }.count
            out.append(Bin(lo: x, hi: x + step, share: Double(n) / Double(temps.count)))
            x += step
        }
        return out
    }

    /// advisor.py's `pct`, index-based rather than interpolated, so the two
    /// agree to the degree on the same log.
    private static func quantile(_ v: [Double], _ q: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[Swift.min(s.count - 1, Int(Double(s.count) * q))]
    }

    private struct Row { let t, hot, duty: Double; let manual: Bool; let pressure: String }

    /// Columns are located BY NAME through HistoryColumn, never by a literal
    /// index — the writer is keyed the same way, so adding a column cannot
    /// silently shift what this reads.
    private static func readRows() -> [Row]? {
        guard let data = try? Data(contentsOf: HistoryLog.url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").dropFirst()      // header
        let need = Swift.max(HistoryColumn.pressure.idx, HistoryColumn.duty0.idx)
        var out: [Row] = []
        out.reserveCapacity(lines.count)
        for l in lines {
            let f = l.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count > need,
                  let t = Double(f[HistoryColumn.time.idx]),
                  let hot = Double(f[HistoryColumn.hottest.idx]) else { continue }
            out.append(Row(t: t, hot: hot,
                           duty: Double(f[HistoryColumn.duty0.idx]) ?? 0,
                           manual: f[HistoryColumn.manual.idx] == "1",
                           pressure: f[HistoryColumn.pressure.idx]))
        }
        return out.isEmpty ? nil : out
    }
}
