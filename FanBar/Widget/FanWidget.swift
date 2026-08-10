// WidgetKit entry point. The views live in FanWidgetView.swift so the preview
// renderer can compile them without this file's @main.

import WidgetKit
import SwiftUI

struct FanWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Shared.widgetKind, provider: Provider()) { entry in
            FanWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("风扇")
        .description("温度走势、风扇转速与控制状态")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

/// The second widget: machine detail rather than fan control. A separate `kind`
/// so it is its own entry in the gallery and can be added alongside the fan one.
struct DetailWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Shared.detailWidgetKind, provider: DetailProvider()) { entry in
            DetailWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("系统详情")
        .description("逐核占用、内存明细、进程与网络")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

@main
struct FanWidgetBundle: WidgetBundle {
    var body: some Widget {
        FanWidget()
        DetailWidget()
    }
}
