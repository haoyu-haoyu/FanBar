// Renders the settings window to PNG, so the layout can be inspected without
// clicking through the menu bar. Same reasoning as the widget preview: every
// layout bug in this project was found by LOOKING at the result, never by
// reading the code.
//
// Unlike the widget renderer this one hosts a real NSWindow, because the panes
// read live SMC values and run timers — an ImageRenderer snapshot of a view
// that has not been in a window yet catches it before .onAppear has produced
// anything, which is a picture of the empty state and nothing else.
import SwiftUI
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

final class Shot: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "FanBar 设置"
        // Panes are hosted directly rather than by driving SettingsView's own
        // selection: the alternative is an init parameter that exists only for
        // this renderer, and production API added for a test is how the two
        // drift apart.
        switch ProcessInfo.processInfo.environment["TAB"] ?? "curve" {
        case "fans":    w.contentView = NSHostingView(rootView: PaneBox { FansHost() })
        case "curvepane":
            w.contentView = NSHostingView(rootView: PaneBox {
                CurveHost() })
        case "battery":
            w.contentView = NSHostingView(rootView: PaneBox {
                CurveHost(battery: true) })
        case "sensors": w.contentView = NSHostingView(rootView: PaneBox { SensorsView(cfg: .constant(FansHost.seed())) })
        case "about":   w.contentView = NSHostingView(rootView: PaneBox { AboutView() })
        // The sheet, hosted as a pane. A .sheet cannot be captured by
        // ImageRenderer, and an explanation of what a 4-minute full-load burn is
        // about to do to someone's machine is exactly the text that has to be
        // looked at rather than assumed to fit.
        case "checkup":
            w.contentView = NSHostingView(rootView: PaneBox {
                CheckupView(cfg: .constant(FansHost.seed()), snap: Shared.read()) })
        case "calibrate":
            w.contentView = NSHostingView(rootView:
                CalibrateSheet(cfg: .constant(FansHost.seed())))
        default:        w.contentView = NSHostingView(rootView: SettingsView())
        }
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w

        // The sensor scan is a background sweep of every SMC key (~0.5s) and the
        // fan cards poll on a 2s timer, so a shot taken immediately shows
        // spinners. Wait for both.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.shoot() }
    }

    private func shoot() {
        guard let v = window?.contentView else { exit(1) }
        // cacheDisplay renders the SwiftUI layer only. That is enough BECAUSE the
        // pane switcher is SwiftUI: an NSTabView's strip is drawn in AppKit's own
        // layer and came back missing entirely, which is exactly the kind of
        // "verified here, wrong on the machine" gap this renderer exists to close.
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
        let dir = "/tmp/settings-preview"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tab = ProcessInfo.processInfo.environment["TAB"] ?? "curve"
        let out = "\(dir)/\(tab).png"
        try? png.write(to: URL(fileURLWithPath: out))
        print("wrote \(out)")
        exit(0)
    }
}

/// The same chrome a pane gets inside the settings window, so a pane rendered
/// on its own is measured against the width it will really have.
struct PaneBox<C: View>: View {
    @ViewBuilder var content: C
    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 150)
            Divider()
            VStack(spacing: 0) {
                content.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                Divider()
                Color.clear.frame(height: 41)
            }
        }
        .frame(width: 760, height: 620)
    }
}

/// SPLIT=1 renders the per-fan layout and CONST=1 the fixed-speed row. The pane
/// reaches those states only by clicking, which an offscreen render cannot do,
/// and they are exactly the layouts most likely to overflow.
struct CurveHost: View {
    @State private var fan = -1
    /// BATT=1 seeds a battery curve so the populated editor can be rendered;
    /// without it the pane shows the "沿用外接电源" seed screen, which is the
    /// other state worth looking at.
    var battery = false
    @State private var cfg = FansHost.seed()
    var body: some View {
        // The LIVE snapshot, so the stock reference line is rendered from this
        // machine's real measurement. Passing nil here would have hidden the one
        // state most worth looking at — and STOCK=none renders the other one,
        // a machine the daemon has not measured yet, where the line is absent.
        CurveView(cfg: $cfg, profilePicker: { AnyView(Text("方案 ▾").foregroundStyle(.secondary)) },
                  startOnBattery: battery, editingFan: $fan,
                  snap: ProcessInfo.processInfo.environment["STOCK"] == "none"
                        ? nil : Shared.read())
            .onAppear {
                if ProcessInfo.processInfo.environment["BATT"] != nil {
                    cfg.curve_battery = [[80, 0], [88, 40], [96, 100]]
                }
            }
    }
}

struct FansHost: View {
    static func seed() -> FanConfig {
        var c = FanConfig.load() ?? Preset.default.config
        let env = ProcessInfo.processInfo.environment
        if env["PRESET"] != nil { c = Preset.cooling.config }
        // LIVE: whatever /etc/fanctl.json actually holds right now.
        if env["LIVE"] != nil { c = FanConfig.load() ?? c }
        if env["QUIET"] != nil { c = Preset.quiet.config }
        if env["NEARSTOCK"] != nil { c = Preset.nearStock.config }
        if env["SPLIT"] != nil {
            c.makePerFan(fanCount: 2)
            var a = c.resolved(0); a.name = "左侧"
            c.setFan(0, a, of: 2)
            var b = c.resolved(1); b.name = "右侧"; b.mode = .constant; b.rpm = 2800
            c.setFan(1, b, of: 2)
        }
        if env["CONST"] != nil { c.mode = "constant"; c.rpm = 3200 }
        return c
    }

    @State private var cfg = FansHost.seed()
    var body: some View { FansView(cfg: $cfg) }
}

let d = Shot()
app.delegate = d
app.run()
