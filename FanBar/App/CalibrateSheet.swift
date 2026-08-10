// The calibration sheet: say what it costs, run it, then propose a result.
//
// It PROPOSES. Applying the sensors it selects goes through the same 应用 button
// as every other edit in this window — a pane that quietly performed its own
// privileged write would be the second save button this window deliberately does
// not have, and a sensor change is exactly the kind of edit someone should be
// able to look at before it takes effect.

import SwiftUI

struct CalibrateSheet: View {
    @Binding var cfg: FanConfig
    var onFinished: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    private enum Phase { case explain, running, done, failed }
    @State private var phase = Phase.explain
    @State private var message = ""
    @State private var remaining: Int?
    @State private var result: Calibration?
    @State private var applied = false

    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.weight(.semibold))

            switch phase {
            case .explain: explain
            case .running: running
            case .done:    done
            case .failed:  Text(message).font(.callout).foregroundStyle(.red)
                               .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
            HStack {
                Spacer()
                if phase == .explain {
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("开始标定") { start() }.keyboardShortcut(.defaultAction)
                } else if phase == .running {
                    // No cancel button. The run is already a root process holding
                    // a standby deadline; a button here could only abandon it,
                    // not stop it, and would say "已取消" over a machine still at
                    // 100% on every core.
                    Text("请等它跑完 —— 中途关掉窗口不会停下它")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    if phase == .done, let s = suggested, s != currentSensors {
                        Button(applied ? "已填入" : "用这些传感器") {
                            cfg.sensors = s
                            applied = true
                        }
                        .disabled(applied)
                    }
                    Button("完成") { onFinished(); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460, height: 340)
        .onReceive(tick) { _ in if phase == .running { remaining = Calibrate.remaining() } }
    }

    private var title: String {
        switch phase {
        case .explain: return String(localized: "标定这台机器")
        case .running: return String(localized: "标定中")
        case .done:    return String(localized: "标定完成")
        case .failed:  return String(localized: "标定失败")
        }
    }

    private var explain: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("这台 Mac 的传感器编号是没有公开文档的,不同机型也不通用 —— 唯一诚实的办法是把机器加热,看哪些传感器真的跟着动。")
                .fixedSize(horizontal: false, vertical: true)
            Label("约 \(Calibrate.expectedSeconds(Calibrate.defaultSeconds) / 60) 分钟,期间 CPU 和 GPU 会被拉满,机器会烫、风扇会响",
                  systemImage: "flame")
            Label("期间风扇交还给 macOS —— 这也是唯一能量出「macOS 自己会开多快」的时机,设置里那条原厂参考线就是这么来的",
                  systemImage: "fan")
            Label("不会自动改任何设置:跑完给建议,你决定要不要用",
                  systemImage: "hand.raised")
            Text("建议插着电、先关掉别的重活。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .font(.callout)
        .labelStyle(.titleAndIcon)
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProgressView().controlSize(.small)
            if let r = remaining {
                Text("还有约 \(r / 60) 分 \(r % 60) 秒")
                    .font(.system(size: 22, design: .rounded)).monospacedDigit()
                Text("这个倒计时是守护进程真实的交还时刻,不是估算。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("正在启动…").foregroundStyle(.secondary)
            }
            Text("机器现在满载,风扇由 macOS 控制。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var done: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let c = result, c.matchesThisMachine {
                let chosen = c.families.filter(\.chosen)
                if chosen.isEmpty {
                    Text("没有哪一族的升温响应足够明显。可能是标定时机器本来就在忙,或者这台 Mac 的传感器不在预期范围内 —— 可以过会儿再跑一次。")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("测到 \(chosen.count) 族传感器真的跟着负载升温:")
                    ForEach(chosen, id: \.prefix) { f in
                        Text("• \(f.prefix)*  \(f.members) 个成员  \(String(format: String(localized: "CPU +%.1f°C  GPU +%.1f°C"), f.cpu, f.gpu))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if suggested == currentSensors {
                        Text("和当前配置一致,不用改。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(message.isEmpty ? String(localized: "跑完了,但没读到标定结果。") : message)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let s = stockLine {
                Divider()
                Text(s).font(.callout)
                Text("设置里的「原厂实测」参考线现在用的是这个数。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    /// The families the calibration selected, in the `sensors` form the daemon
    /// wants. nil when there is no usable report.
    private var suggested: [String]? {
        guard let c = result, c.matchesThisMachine else { return nil }
        let s = c.families.filter(\.chosen).map { $0.prefix + "*" }
        return s.isEmpty ? nil : s
    }

    private var currentSensors: [String]? { cfg.sensors }

    /// Read from the daemon's mirror rather than parsed out of the run's stdout:
    /// one source, and it stays right if the output wording ever changes.
    private var stockLine: String? {
        guard let snap = Shared.read() else { return nil }
        let parts = snap.fans.indices.compactMap { i -> String? in
            guard let rpm = Stock.rpm(snap, fan: i) else { return nil }
            return String(format: String(localized: "风扇%lld %.0f rpm"), i + 1, rpm)
        }
        return parts.isEmpty ? nil : String(localized: "macOS 自己的转速(负载下实测):") + parts.joined(separator: " · ")
    }

    private func start() {
        phase = .running
        remaining = nil
        Calibrate.run { ok, out in
            message = out
            if ok {
                result = Calibration.load()
                phase = .done
            } else {
                phase = out == "已取消" ? .explain : .failed
            }
        }
    }
}
