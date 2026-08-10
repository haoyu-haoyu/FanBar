// Every temperature sensor this machine exposes, live.
//
// This pane exists because the FourCCs are not portable: the Linux `macsmc`
// driver states that the keys "are almost random" across models, so the only
// way to know which family is the compute die on an unfamiliar Mac is to watch
// them move. `fanctl calibrate` automates that under a synthetic load; this is
// the same information without the load, for reading rather than deciding.
//
// A table, not a chart: the question is "which of these is hot right now",
// which is a lookup, and 34 rows of one number each is not a shape worth
// plotting. The one visual encoding is a magnitude bar per row — sequential,
// single hue, so length is the only thing carrying meaning.

import SwiftUI

struct SensorsView: View {
    /// The draft config, so a calibration can PROPOSE its sensor selection into
    /// it and the window's single 应用 button writes it — rather than this pane
    /// performing a privileged write of its own.
    @Binding var cfg: FanConfig
    @State private var calibrating = false

    @State private var families: [SensorFamily] = []
    /// False, not true: `scan()` guards on `!scanning`, so starting it set
    /// made the very first call return immediately and every 2s tick after
    /// it — the pane showed a spinner and nothing else, forever.
    @State private var scanning = false
    @State private var expanded: Set<String> = []
    /// Read once per pane appearance; a calibration changes only when someone
    /// runs one.
    @State private var calib: Calibration? = Calibration.load()

    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("传感器").font(.title3.weight(.semibold))
                Spacer()
                if scanning && families.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    Text("\(families.count) 组 · \(families.reduce(0) { $0 + $1.keys.count }) 个")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Text("按温度排序。族名后的数字是该族的中位数 —— 单个偏高的核心不是芯片温度,曲线也是按中位数所在的族来选的。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // These FourCCs are per-model and undocumented, so most of them
            // cannot be labelled honestly. A calibration measures them instead.
            if let c = calib, c.matchesThisMachine {
                Label("已用本机 \(c.date.formatted(date: .abbreviated, time: .shortened)) 的标定结果标注\(c.gpu_phase ? "" : String(localized: "(那次没跑成 GPU 阶段)"))",
                      systemImage: "checkmark.seal")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if let c = calib {
                Label("标定结果来自另一台机器(\(c.model)),已忽略 —— 这些键在不同机型上并不通用",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange)
            } else {
                Label("大多数族只有裸 FourCC —— 这些编号没有公开文档,也不跨机型通用。",
                      systemImage: "info.circle")
                    .font(.caption2).foregroundStyle(.tertiary)
            }

            // The button that used to be a sentence telling people to open a
            // terminal. Calibration is the only way to name these sensors on an
            // unknown Mac AND the only way to measure what macOS runs the fans
            // at under load; leaving it CLI-only meant a downloaded copy could
            // reach neither.
            HStack(spacing: 8) {
                Button(calib?.matchesThisMachine == true ? "重新标定…" : "标定这台机器…") {
                    calibrating = true
                }
                Text("加热约 \(Calibrate.expectedSeconds(Calibrate.defaultSeconds) / 60) 分钟,测出哪些传感器真的跟着负载动")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }

            if families.isEmpty && !scanning {
                ContentUnavailableView("没有读到任何温度键", systemImage: "thermometer.slash")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(families) { f in
                            familyRow(f)
                            if expanded.contains(f.prefix) {
                                ForEach(f.keys, id: \.self) { keyRow($0, f.values[$0]) }
                            }
                            Divider().opacity(0.35)
                        }
                    }
                }
            }
        }
        .onAppear(perform: scan)
        .onReceive(tick) { _ in scan() }
        .sheet(isPresented: $calibrating) {
            // The report is read once per appearance (it changes only when
            // someone runs a calibration), so the one moment it MUST be re-read
            // is exactly here.
            CalibrateSheet(cfg: $cfg) {
                calib = Calibration.load()
                families = []          // force a full scan, not a refresh
                scan()
            }
        }
    }

    private func familyRow(_ f: SensorFamily) -> some View {
        Button {
            if expanded.contains(f.prefix) { expanded.remove(f.prefix) }
            else { expanded.insert(f.prefix) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: expanded.contains(f.prefix) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary).frame(width: 10)
                Text(f.prefix)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .frame(width: 40, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    // `label` and not `known[...]`: the table holds Chinese, and
                    // Text(String) does not localise. Blank for an unknown
                    // prefix, where `label` falls through to the FourCC that is
                    // already shown in the column to the left.
                    Text(SensorFamily.known[f.prefix] == nil ? "" : f.label)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    if let c = calib, c.matchesThisMachine, let n = c.note(f.prefix) {
                        Text(n).font(.system(size: 9))
                            .foregroundStyle(c.family(f.prefix)?.chosen == true
                                             ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(width: 132, alignment: .leading)
                Text("\(f.keys.count)").font(.caption2).foregroundStyle(.tertiary)
                    .frame(width: 22, alignment: .trailing)
                bar(f.median)
                Text(String(format: "%.1f°", f.median))
                    .font(.system(size: 12, design: .rounded)).monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func keyRow(_ key: String, _ v: Double?) -> some View {
        HStack(spacing: 8) {
            Spacer().frame(width: 50)
            Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            Spacer().frame(width: 22)
            bar(v ?? 0)
            Text(v.map { String(format: "%.1f°", $0) } ?? "—")
                .font(.system(size: 11, design: .rounded)).monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    /// 30°C to 100°C, which is the band these sensors actually live in. Scaling
    /// from zero would compress every real difference into the top third.
    private func bar(_ v: Double) -> some View {
        let f = Swift.min(1, Swift.max(0, (v - 30) / 70))
        return GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                Capsule().fill(Color.accentColor.opacity(0.25 + 0.75 * f))
                    .frame(width: Swift.max(2, g.size.width * f))
            }
        }
        .frame(height: 6)
    }

    /// Never on the main thread. Measured on this machine: the first scan is
    /// ~500 ms and each refresh ~35 ms for 185 keys — the timer used to run the
    /// refresh inline, and `keyRow` then re-read every visible key AGAIN inside
    /// `body` (29 ms per evaluation with everything expanded, plus fresh reads
    /// per row while scrolling). The values now ride along with the sweep.
    private func scan() {
        guard !scanning else { return }
        scanning = true
        // Read on the main thread, not inside the closure: @State storage is
        // not safe to touch from a background queue.
        let first = families.isEmpty
        DispatchQueue.global(qos: .userInitiated).async {
            let f = first ? SensorCatalog.scan() : SensorCatalog.refresh()
            DispatchQueue.main.async { families = f; scanning = false }
        }
    }
}
