// 体检 — the curve judged against how this machine is actually used.
//
// THE EMPTY STATE IS THE DEFAULT STATE. A fresh install has minutes of log, not
// days, and everyone who downloads this sees that first. Building the populated
// view and bolting on an "insufficient data" message afterwards is exactly how
// the stock reference line went wrong earlier: a plausible-looking answer drawn
// where there was no measurement. So the young-log case says what it is waiting
// for and how long, and shows nothing else.

import SwiftUI
import Charts

struct CheckupView: View {
    @Binding var cfg: FanConfig
    var snap: Snapshot?
    /// Hands the suggested curve to the curve pane, as a draft. Applying still
    /// goes through the window's single 应用 button.
    var onAdoptCurve: () -> Void = {}

    @State private var result: Checkup?
    @State private var loading = true
    @State private var adopted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("体检").font(.title3.weight(.semibold))

            if loading {
                ProgressView().controlSize(.small)
                Text("正在读取运行记录…").font(.caption).foregroundStyle(.secondary)
            } else if let r = result, r.hours >= Checkup.minimumHours {
                report(r)
            } else {
                waiting(result)
            }
            Spacer(minLength: 0)
        }
        .onAppear(perform: load)
    }

    // MARK: - the state everyone sees first

    @ViewBuilder private func waiting(_ r: Checkup?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("还在积累运行记录", systemImage: "clock")
                .font(.callout.weight(.medium))
            // No markdown. SwiftUI parses it only in a string LITERAL, and this
            // is built by concatenation — "**实际**" rendered with its asterisks
            // showing, in the first sentence of the first screen a new user sees.
            Text("这一页把你的曲线,和这台机器实际的温度分布,放在一起看 —— 别的风扇工具做不到这件事,因为它们不知道你怎么用这台机器。\n\n需要至少 \(Int(Checkup.minimumHours)) 小时的记录才有意义。记录是自动的,菜单栏图标在,它就在记。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let r {
                // A real number rather than a spinner: "已记录 0.4 小时" is a
                // state someone can wait out; "数据不足" is one they can only
                // wonder about.
                Text(String(format: String(localized: "已记录 %.1f 小时,%d 个样本"), r.hours, r.samples))
                    .font(.system(size: 12, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.secondary)
                ProgressView(value: min(1, r.hours / Checkup.minimumHours))
                    .frame(width: 260)
            } else {
                Text("还没有记录文件 —— 让 FanBar 先跑一会儿。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - the populated report

    @ViewBuilder private func report(_ r: Checkup) -> some View {
        Text(String(format: String(localized: "记录 %.1f 小时,%d 个样本"), r.hours, r.samples))
            .font(.caption).foregroundStyle(.secondary)

        distribution(r)

        HStack(spacing: 18) {
            stat("中位", String(format: "%.0f°C", r.median))
            stat("P90", String(format: "%.0f°C", r.p90))
            stat("P99", String(format: "%.0f°C", r.p99))
            stat("峰值", String(format: "%.0f°C", r.peak))
            Divider().frame(height: 26)
            stat("接管时间", String(format: "%.0f%%", r.armedShare * 100))
            if let a = r.aboveStock {
                stat("高于原厂", String(format: "%.0f%%", a * 100))
            }
        }

        // Only where the machine's own stock speed has been measured. Without
        // it there is no "better than doing nothing" to report, and inventing
        // one is the defect this whole session removed.
        if let rpm = r.stockRpmAtFoot, let mean = r.meanArmedDuty {
            Text(String(format: String(localized: "接管时平均占空比 %.0f%%,曲线起点处实测原厂 %.0f rpm"), mean, rpm)
                 + (r.unjudgedShare > 0.02
                    ? String(format: String(localized: "(%.0f%% 的样本落在已测温度段之外,未参与比较)"), r.unjudgedShare * 100)
                    : ""))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("原厂对比暂无 —— 本机还没测够 macOS 自己的转速(设置 → 传感器 → 标定这台机器)")
                .font(.caption).foregroundStyle(.secondary)
        }

        Divider()

        if r.findings.isEmpty {
            Label("没有发现明显问题 —— 曲线与你的实际使用分布是匹配的。",
                  systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(r.findings.enumerated()), id: \.element.id) { i, f in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(i + 1). \(f.what)").font(.callout)
                        Text("→ \(f.suggestion)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }

        Divider()

        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("按你的分布推导的曲线").font(.callout)
                Text(r.suggestedCurve.map { String(format: "%.0f°→%.0f%%", $0[0], $0[1]) }
                        .joined(separator: "  "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("起点 P35 = 空闲时交还;顶点 P99 = 峰值前到满转")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Button(adopted ? "已填入曲线" : "填入曲线") {
                // Only the curve. `presetName` is DERIVED (Config.swift:510) —
                // it stops matching any preset the moment the curve differs, so
                // there is nothing to clear.
                cfg.curve = r.suggestedCurve
                adopted = true
                onAdoptCurve()
            }
            .disabled(adopted)
        }
    }

    private func distribution(_ r: Checkup) -> some View {
        Chart(r.bins) { b in
            BarMark(x: .value("温度", b.lo + 2), y: .value("占比", b.share * 100), width: 14)
                .foregroundStyle(Color.accentColor.opacity(0.75))
        }
        // Domain from the DATA, not from zero. Charts includes the origin by
        // default, which put a 44-108C distribution in the right two thirds of
        // the frame and spent the left third on temperatures no Mac reaches.
        .chartXScale(domain: (r.bins.first?.lo ?? 40) - 2 ... (r.bins.last?.hi ?? 110) + 2)
        // The curve's foot, so the reader can see whether it sits where the
        // machine actually spends its time — the entire question this page
        // exists to answer.
        .chartXAxisLabel("°C", alignment: .trailing)
        .chartYAxisLabel("% 时间", alignment: .topLeading)
        .frame(height: 150)
    }

    /// The caption is a LocalizedStringKey, not a String: every call site passes
    /// a literal, and a String parameter routes them through Text's
    /// non-localising initialiser — which is how 中位/峰值/接管时间/高于原厂 sat
    /// here with live translations that never rendered.
    private func stat(_ k: LocalizedStringKey, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.system(size: 14, design: .rounded)).monospacedDigit()
        }
    }

    private func load() {
        loading = true
        let c = cfg, s = snap
        // 89 hours is ~32k rows; parsing that on the main thread stalls the
        // window for long enough to see.
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Checkup.run(cfg: c, snap: s)
            DispatchQueue.main.async { result = r; loading = false }
        }
    }
}
