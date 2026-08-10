// Finds the sustained-load stretches in the history log.
//
// A raw CSV of every 10 seconds answers "what happened at 03:14" but not the
// question people actually have, which is "how did last night's run go". A
// session is a contiguous stretch where the machine was working — detected from
// the record rather than declared by the user, since nobody remembers to mark
// the start and end of a training run.

import Foundation

struct Session {
    var start: Date
    var end: Date
    var rows: [[String]]

    var duration: TimeInterval { end.timeIntervalSince(start) }
    var peak: Double { rows.compactMap { Double($0[HistoryColumn.hottest.idx]) }.max() ?? 0 }
    var meanFan: Double {
        // The faster of the two, matching HistoryLog's `manual`/`duty0` and
        // every other reader. Fan 0 alone made 均转 quote macOS's own fan for a
        // session fanctl drove from end to end — stock RPM, which is precisely
        // the number this record exists to be compared against.
        let f = rows.compactMap { r -> Double? in
            let a = Double(r[HistoryColumn.fan0.idx]) ?? 0
            let b = HistoryColumn.fan1.idx < r.count ? (Double(r[HistoryColumn.fan1.idx]) ?? 0) : 0
            let m = Swift.max(a, b)
            return m > 0 ? m : nil
        }
        return f.isEmpty ? 0 : f.reduce(0, +) / Double(f.count)
    }
    var throttledShare: Double {
        guard !rows.isEmpty else { return 0 }
        let p = HistoryColumn.pressure.idx
        let n = rows.filter { $0.count > p && Pressure.isPressured($0[p]) }.count
        return Double(n) / Double(rows.count)
    }
}

enum Sessions {
    /// Working = hot spot above `threshold`. Gaps shorter than `bridge` are
    /// absorbed rather than splitting one run into fragments, because a
    /// momentary dip between epochs is not the end of a session.
    /// Only the tail is read. The result is `.suffix(20)` and the menu shows
    /// eight of those, so parsing the whole file was work whose output was
    /// discarded — and the waste grew with the log rather than staying put.
    ///
    /// Measured against a synthetic log at the 20 MB rotation cap, in the worst
    /// case where nearly every row is hot: 1013 ms whole-file, 93 ms tail-bound.
    /// On the real log both are ~12 ms.
    ///
    /// Deliberately NOT also made lazy: materialising `[String]` only for rows
    /// that pass the threshold measured 1.1× — the cost is `split`, not the
    /// String conversions — which is not worth the extra shape.
    private static let firstWindow = 2 * 1024 * 1024
    private static let keep = 20

    /// The window is sized by SESSIONS FOUND, not by bytes. A fixed byte window
    /// looks equivalent and is not: it bounds wall-clock, while the caller wants
    /// a count. 2 MB is ~3.5 days on this machine, so a machine that runs one
    /// long job every few days would have had older sessions silently vanish —
    /// the menu would say 暂无 with several sitting in the file — and the oldest
    /// surviving one would be CLIPPED at the window edge, reporting a wrong
    /// peak/duration rather than merely being absent.
    ///
    /// So: try the window; if it did not yield strictly more than `keep`
    /// sessions — strictly, so the one straddling the window start is the one
    /// `suffix` drops — fall back to the whole file. Two passes at worst. On a
    /// busy machine the window is enough; a sparse log pays the old whole-file
    /// cost, which is the right trade, because that case is slow, not wrong.
    static func find(threshold: Double = 85, bridge: TimeInterval = 120,
                     minDuration: TimeInterval = 180) -> [Session] {
        guard let h = try? FileHandle(forReadingFrom: HistoryLog.url) else { return [] }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)

        if size > firstWindow {
            let windowed = scan(h, from: size - firstWindow, headerPresent: false,
                                threshold: threshold, bridge: bridge, minDuration: minDuration)
            if windowed.count > keep { return windowed.suffix(keep).reversed() }
        }
        return scan(h, from: 0, headerPresent: true,
                    threshold: threshold, bridge: bridge, minDuration: minDuration)
            .suffix(keep).reversed()
    }

    /// Parses one tail window into sessions, oldest first.
    private static func scan(_ h: FileHandle, from: Int, headerPresent: Bool,
                             threshold: Double, bridge: TimeInterval,
                             minDuration: TimeInterval) -> [Session] {
        try? h.seek(toOffset: UInt64(from))
        guard var data = try? h.readToEnd() else { return [] }

        // Align to a line boundary in BYTES before decoding. A seek lands
        // mid-row, and decoding a fragment that starts inside a multi-byte
        // sequence yields nil for the whole tail — which would look like an
        // empty log rather than an error.
        if !headerPresent, let nl = data.firstIndex(of: UInt8(ascii: "\n")) {
            data = data[data.index(after: nl)...]
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        // dropFirst only when the header is actually present; a tail has already
        // been trimmed to a whole row above.
        let rows = text.split(separator: "\n").dropFirst(headerPresent ? 1 : 0)
            .map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
            // Arity guard, expressed against the last column any reader touches
            // so it moves with HistoryColumn. Not allCases.count: rows written
            // before a column was added are still readable.
            .filter { $0.count > HistoryColumn.pressure.idx }

        var out: [Session] = []
        var current: [[String]] = []
        var lastHot: Date?

        for r in rows {
            guard let ts = Double(r[HistoryColumn.time.idx]),
                  let hot = Double(r[HistoryColumn.hottest.idx]) else { continue }
            let t = Date(timeIntervalSince1970: ts)
            if hot >= threshold {
                if let lh = lastHot, t.timeIntervalSince(lh) > bridge, !current.isEmpty {
                    out.append(make(current)); current = []
                }
                current.append(r)
                lastHot = t
            }
        }
        if !current.isEmpty { out.append(make(current)) }
        return out.filter { $0.duration >= minDuration }
    }

    private static func make(_ rows: [[String]]) -> Session {
        let t = HistoryColumn.time.idx
        let start = Date(timeIntervalSince1970: Double(rows.first![t]) ?? 0)
        let end = Date(timeIntervalSince1970: Double(rows.last![t]) ?? 0)
        return Session(start: start, end: end, rows: rows)
    }

    /// Writes one session out on its own, with the header, so it can be opened
    /// directly in anything that reads CSV.
    static func export(_ s: Session, to url: URL) -> Bool {
        let body = s.rows.map { $0.joined(separator: ",") }.joined(separator: "\n")
        return (try? (HistoryLog.header + body).write(to: url, atomically: true, encoding: .utf8)) != nil
    }
}
