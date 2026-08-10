// Renders the widget views to PNG at each family size, so the layout can be
// inspected without adding the widget to Notification Center and squinting.
import SwiftUI
import AppKit
import WidgetKit

/// Default widget content margins on macOS. WidgetKit insets the view inside
/// the widget's frame, so a view laid out against the RAW family size has ~16pt
/// less on every side than it thinks. Rendering without this is how the detail
/// widget passed review here and then clipped its title line and its last row
/// on the real panel.
let MARGIN: CGFloat = 16

@MainActor
func render(_ view: some View, size: CGSize, name: String, dark: Bool) {
    let host = view
        .environment(\.colorScheme, dark ? .dark : .light)
        .frame(width: size.width - 2 * MARGIN, height: size.height - 2 * MARGIN)
        .padding(MARGIN)
        // .frame does NOT clip. A view that wants 141pt in a 123pt box is
        // centred and drawn straight through the padding, so the renderer
        // showed a tight-but-complete panel where the real widget clips at its
        // rounded rect — which is how a medium layout 18pt over its box passed
        // review here and clipped on the machine.
        .frame(width: size.width, height: size.height)
        .clipped()
        .background(dark ? Color(white: 0.13) : Color(white: 0.95))

    let r = ImageRenderer(content: AnyView(host))
    r.scale = 2
    guard let img = r.nsImage,
          let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("render failed: \(name)"); return
    }
    let out = "/tmp/widget-preview/\(name).png"
    try? FileManager.default.createDirectory(atPath: "/tmp/widget-preview",
                                             withIntermediateDirectories: true)
    try? png.write(to: URL(fileURLWithPath: out))
    print("wrote \(out)  \(Int(size.width))x\(Int(size.height))")
}

var snap = Shared.read() ?? Snapshot(cpu: 84.2, gpu: 71.3, hottest: 84.2,
                                     hottestKey: "Tp06", fans: [], date: Date())
// AGE=<seconds> backdates the reading. The age label is the widest thing in the
// footer and is widest exactly when FanBar is NOT running, so the layout has to
// be checked at hours, not at the two seconds a live snapshot gives you:
//   AGE=7320 ./preview.sh    ->  "2小时 2分钟前"
if let s = ProcessInfo.processInfo.environment["AGE"], let secs = Double(s) {
    snap.date = Date().addingTimeInterval(-secs)
}
let entry = FanEntry(date: Date(), snap: snap)

// Notification Center widget sizes on macOS.
// The detail widget, same sizes it declares support for.
// Apple's documented macOS widget display sizes. The previous table used
// 340x372 and 312x360, both TALLER than the real large (329x345), so the
// renderer had slack the machine does not.
for (fam, size, tag) in [(WidgetFamily.systemMedium, CGSize(width: 329, height: 155), "detail-medium"),
                         (.systemLarge,  CGSize(width: 329, height: 345), "detail-large")] {
    for dark in [false, true] {
        MainActor.assumeIsolated {
            render(DetailWidgetView(entry: entry, familyOverride: fam),
                   size: size, name: "\(tag)-\(dark ? "dark" : "light")", dark: dark)
        }
    }
}

for (fam, size, tag) in [(WidgetFamily.systemSmall,  CGSize(width: 155, height: 155), "small"),
                         (.systemMedium, CGSize(width: 329, height: 155), "medium"),
                         (.systemLarge,  CGSize(width: 329, height: 345), "large")] {
    for dark in [false, true] {
        MainActor.assumeIsolated {
            render(FanWidgetView(entry: entry, familyOverride: fam),
                   size: size, name: "\(tag)-\(dark ? "dark" : "light")", dark: dark)
        }
    }
}
