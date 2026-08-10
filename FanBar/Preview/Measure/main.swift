// Measures what each widget layout ASKS for.
//
// preview.sh renders into the box and clips, which is faithful to the panel but
// cannot tell you HOW MUCH was cut, or that a layout is sitting on its margins
// with nothing to spare. Both of those shipped: a footer that wanted 327pt in a
// 312.5pt card drew outside it under thermal pressure, and three config rows
// added to the large card pushed it past 345pt — neither was visible in a PNG
// that had already been clipped to the same size.
//
// The numbers below are the widget's CONTENT box (family size minus WidgetKit's
// 16pt margins). Exceeding it is not automatically a clip — content is only cut
// at the family bounds — but it does mean the layout has eaten its margin and
// is running into the widget's rounded corners. Under it is the safe state.
import SwiftUI
import AppKit
import WidgetKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// Apple's documented macOS widget sizes, and the content margin WidgetKit
// applies inside them.
let MARGIN: CGFloat = 16
let sizes: [(String, WidgetFamily, CGSize)] = [
    ("small",  .systemSmall,  CGSize(width: 155, height: 155)),
    ("medium", .systemMedium, CGSize(width: 329, height: 155)),
    ("large",  .systemLarge,  CGSize(width: 329, height: 345)),
]

/// Two thresholds, because they mean different things.
///
///  - vs the FAMILY box: exceeding it is a real clip — WidgetKit cuts at the
///    widget's own rounded rect and content is lost.
///  - vs the CONTENT box (family − 2×16pt margins): exceeding it is not a clip.
///    `fittingSize` is the layout's IDEAL size and SwiftUI compresses flexible
///    content to fit, so this only says the layout has spent its margin and
///    will run close to the widget's corners.
///
/// The distinction matters: an earlier version of this tool reported all three
/// FanWidget families as "超出" against the content box alone, which read as
/// "clipped" for layouts that render correctly on the real panel.
func measure(_ name: String, _ v: some View, _ box: CGSize) {
    let content = CGSize(width: box.width - 2 * MARGIN, height: box.height - 2 * MARGIN)
    let host = NSHostingView(rootView: AnyView(v.frame(width: content.width)))
    let fit = host.fittingSize

    // Ideal width with nothing pinning it: a row that wants more width than the
    // card has is a row that will truncate. This is the check whose absence let
    // a footer ship that elided its own age into "2…".
    let free = NSHostingView(rootView: AnyView(v))
    let wantW = free.fittingSize.width

    let vsFamily  = fit.height - box.height
    let vsContent = fit.height - content.height
    let hard = vsFamily > 0.5 ? "✗ 裁切 \(String(format: "%.0f", vsFamily))pt" : "✓"
    let soft = vsContent > 0.5 ? "边距吃满 \(String(format: "%.0f", vsContent))pt" : "边距充裕"
    let wide = wantW > content.width + 0.5
             ? "  ⚠ 想要 \(String(format: "%.0f", wantW))pt 宽 > \(String(format: "%.0f", content.width))" : ""
    print("  \(name.padding(toLength: 20, withPad: " ", startingAt: 0))"
          + "高 \(String(format: "%6.1f", fit.height))pt  框 \(String(format: "%.0f", box.height))"
          + "  \(hard)  \(soft)\(wide)")
}

let snap = Shared.read() ?? Snapshot(cpu: 84, gpu: 70, hottest: 84,
                                     hottestKey: "Tp06", fans: [], date: Date())
print("实测(内容区 = 尺寸 - 2×16pt 边距):")
print("风扇数 \(snap.fans.count),热压力 \(snap.thermalState)")
for (n, fam, box) in sizes {
    measure("FanWidget \(n)", FanWidgetView(entry: FanEntry(date: Date(), snap: snap),
                                            familyOverride: fam), box)
}
for (n, fam, box) in sizes.dropFirst() {
    measure("DetailWidget \(n)", DetailWidgetView(entry: FanEntry(date: Date(), snap: snap),
                                                  familyOverride: fam), box)
}
// The pressure states the footer must survive.
for state in ["nominal", "fair", "serious", "critical"] {
    var s = snap; s.thermalState = state
    measure("medium @ \(state)", FanWidgetView(entry: FanEntry(date: Date(), snap: s),
                                               familyOverride: .systemMedium),
            CGSize(width: 329, height: 155))
}
exit(0)
