// Behavioural checks for the config model, accumulated across the review rounds.
//
// These are not unit tests of implementation details. Each one is a defect that
// actually shipped, expressed as the observable behaviour that was wrong — so a
// failure here names a specific past bug rather than a broken abstraction.
//
// Kept in the repo rather than in /tmp, which is where they lived until a
// scratchpad rotation deleted the whole suite. Run with ./Tests/run.sh.

import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "   \(detail)")")
    if !ok { failures += 1 }
}
func decode(_ json: String) -> FanConfig? {
    try? JSONDecoder().decode(FanConfig.self, from: Data(json.utf8))
}

// ── decoding must be as lenient as the daemon's parser ──────────────────────
let minimal = decode(#"{"curve":[[70,0],[90,100]]}"#)
check("最小配置可解码", minimal != nil)
check("缺省值等于守护进程 config_defaults",
      minimal?.poll_ms == 2000 && minimal?.min_duty_pct == 30
      && minimal?.precool_pct == 70 && minimal?.force_max_above_c == 96)

let auto = decode(#"{"curve":[[70,0],[90,100]],"mode":"auto"}"#)
check("mode:auto 解析为「交给系统」", auto?.resolved(0).mode == .off)

let one = decode(#"{"curve":[[70,0],[90,100]],"fans":[{"mode":"off"}]}"#)
check("单条 fans 归一化", one?.fans == nil && one?.resolved(0).mode == .off
                        && one?.resolved(1).mode == .off)

let empty = decode(#"{"curve":[[70,0],[90,100]],"fans":[]}"#)
check("空 fans 被清掉(否则 apply 永久失败)", empty?.fans == nil)

let named = decode(#"{"curve":[[70,0],[90,100]],"fans":[{"name":"左风扇"}]}"#)
check("单条 fans 的名字不丢", named?.resolved(0).name == "左风扇")

let many = decode("{\"curve\":[[70,0],[90,100]],\"sensors\":"
                  + "[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\",\"i\"]}")
check("传感器上限 8,与 parse_fan 一致", many?.resolved(0).sensors.count == 8)

// ── per-fan split and collapse must not change behaviour ────────────────────
var split = decode(#"{"curve":[[70,0],[90,100]],"fans":[{"mode":"off"}]}"#)!
let before = (0..<2).map { split.resolved($0).mode }
split.makePerFan(fanCount: 2)
check("拆分不改变任何一把风扇的行为", (0..<2).map { split.resolved($0).mode } == before)

var renamed = Preset.cooling.config
renamed.makePerFan(fanCount: 2)
var r0 = renamed.resolved(0); r0.name = "进气"
renamed.setFan(0, r0, of: 2)
renamed.makeUniform()
renamed.makePerFan(fanCount: 2)
check("拆分不把名字复制给兄弟风扇", renamed.resolved(1).name.isEmpty)
check("原风扇的名字保留", renamed.resolved(0).name == "进气")

var bounds = Preset.cooling.config
bounds.fans = [FanOverride(), FanOverride()]
bounds.setFan(3, bounds.resolved(0), of: 2)
check("setFan 越界不崩溃", bounds.fans?.count == 4)

var keep = Preset.cooling.config
keep.makePerFan(fanCount: 2)
var f1 = keep.resolved(1); f1.mode = .constant; f1.rpm = 4000
keep.setFan(1, f1, of: 2)
var back = keep.resolved(1); back.mode = .curve
keep.setFan(1, back, of: 2)
var again = keep.resolved(1); again.mode = .constant
keep.setFan(1, again, of: 2)
check("转速不因来回切模式而丢失", keep.resolved(1).rpm == 4000)

// ── 全速模式 must reach every fan, and leaving it must undo only itself ─────
var constant = Preset.cooling.config
constant.mode = "constant"; constant.rpm = 2000
check("定速时 isAlwaysMax 为假", !constant.isAlwaysMax)
check("定速时 alwaysMax() 真的满转", constant.alwaysMax().isAlwaysMax)

var batt = Preset.cooling.config
batt.curve_battery = [[80, 0], [100, 60]]
check("有电池曲线时 isAlwaysMax 为假", !batt.isAlwaysMax)
check("电池曲线也被拉满", batt.alwaysMax().isAlwaysMax)

let stashed = batt
var liveMax = batt.alwaysMax()
liveMax.ramp_rpm_per_s = 900
liveMax.min_duty_pct = 45
let exited = liveMax.exitingAlwaysMax(restoring: stashed)
check("退出全速:曲线恢复", exited.curve == stashed.curve)
check("退出全速:电池曲线恢复", exited.curve_battery == stashed.curve_battery)
check("退出全速:期间改的升速限制保留", exited.ramp_rpm_per_s == 900)
check("退出全速:期间改的地板保留", exited.min_duty_pct == 45)
check("退出全速后不再是全速", !exited.isAlwaysMax)

// ── profile identity and selection follow one rule ──────────────────────────
var perFanNamed = Preset.balanced.config
perFanNamed.fans = [FanOverride(), FanOverride(name: "右")]
check("每风扇配置仍认得内置方案(否则规则引擎永久停摆)",
      perFanNamed.presetName == "平衡")

var onScreen = Preset.cooling.config
onScreen.makePerFan(fanCount: 2)
var b2 = onScreen.resolved(1); b2.mode = .constant; b2.rpm = 2400
onScreen.setFan(1, b2, of: 2)
check("无每风扇信息的方案保留当前拆分",
      Preset.balanced.config.carryingSettings(from: onScreen).resolved(1).rpm == 2400)

// ── the status ladder describes MEASUREMENTS, not the draft ────────────────
func snapshot(manual: Bool, alwaysMax: Bool = false,
              hottest: Double? = 70, forceMax: Double? = 96,
              curve: (Double, Double)? = (72, 94)) -> Snapshot {
    var s = Snapshot(cpu: hottest, gpu: 60, hottest: hottest, hottestKey: "Tp06",
                     fans: [FanState(actual: manual ? 3000 : 2310, target: 3000,
                                     min: 1200, max: 5779, manual: manual)])
    s.alwaysMax = alwaysMax
    s.forceMax = forceMax
    s.curveLow = curve?.0; s.curveHigh = curve?.1
    return s
}
check("未接管优先于一切(覆盖 standby / 过期预冷 / mode:off / 传感器失配)",
      ControlStatus.of(snapshot(manual: false)).kind == .released)
check("全速模式排在曲线之前",
      ControlStatus.of(snapshot(manual: true, alwaysMax: true)).kind == .alwaysMax)
check("强制满转在曲线测试之外(定速时也会触发)",
      ControlStatus.of(snapshot(manual: true, hottest: 99)).kind == .forcedMax)
check("没有曲线即定速",
      ControlStatus.of(snapshot(manual: true, curve: nil)).kind == .constant)
check("低于起点时说明风扇已交还",
      ControlStatus.of(snapshot(manual: true, hottest: 65)).kind == .belowCurve)
// hottest 80 sits between the curve's 72 and its 94; the default 70 in the
// helper is BELOW the foot, which is the branch above.
check("正常曲线态", ControlStatus.of(snapshot(manual: true, hottest: 80)).kind == .curve)

// ── holds are a second fact, not a replacement ─────────────────────────────
var precooling = snapshot(manual: true, hottest: 80)
precooling.precoolUntil = Date().addingTimeInterval(600)
precooling.precoolPct = 70
let ps = ControlStatus.of(precooling)
check("临时提速不取代曲线陈述(它是地板,两者同时为真)",
      ps.kind == .curve && ps.hold != nil, "hold = \(ps.hold ?? "nil")")

var standing = snapshot(manual: false)
standing.standbyUntil = Date().addingTimeInterval(1800)
let ss = ControlStatus.of(standing)
check("交还有终点时说明还剩多久,而不是只说「未接管」",
      ss.kind == .released && ss.headline.contains("已交还"), ss.headline)

var expired = snapshot(manual: true, hottest: 80)
expired.precoolUntil = Date().addingTimeInterval(-60)
check("过期的 hold 不再显示", ControlStatus.of(expired).hold == nil)

// The M4 case. The firmware holds the fans in system mode and refuses the mode
// write, so nothing is ever armed — and every other rung of the ladder would
// then be describing the config rather than the machine. This must outrank even
// the released test, which is otherwise first for exactly the same reason.
do {
    // manual: false because the fans never went to manual — that is the bug.
    // alwaysMax: true because the PROFILE says max, which is what the window
    // was showing over fans that had not moved.
    var refusedSnap = snapshot(manual: false, alwaysMax: true)
    refusedSnap.armRefused = 0x82
    refusedSnap.armMode = 3
    let st = ControlStatus.of(refusedSnap)
    check("固件拒绝接管排在一切之前(否则界面只显示你配了什么)",
          st.kind == ControlStatus.Kind.refused && st.headline.contains("接管失败"),
          st.headline)
    check("诊断要落在模式上,不是只报一个错误码",
          (st.detail ?? "").contains("系统模式") && (st.detail ?? "").contains("mode 3"),
          st.detail ?? "")

    var okSnap = refusedSnap
    okSnap.armRefused = 0
    check("没有拒绝时,阶梯回到原来的判定",
          ControlStatus.of(okSnap).kind != ControlStatus.Kind.refused)
}

print(failures == 0 ? "\n全部通过" : "\n\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
