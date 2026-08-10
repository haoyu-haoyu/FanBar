#!/bin/bash
# Renders the widget at every Notification Center size, light and dark, to
# /tmp/widget-preview. Layout bugs in this widget were found by looking at it —
# clipped card titles, an overflowing footer — and never by reading the code.
#
# Preview/main.swift is not in project.yml (xcodegen would need a whole extra
# target for a one-shot renderer, and `xcodegen generate` runs on every deploy),
# so it is compiled here by hand. Without this file it is dead by inaccessibility.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

OUT=/tmp/widget-preview
rm -rf "$OUT"

# AgeText renders Text(_:style:.relative), which ImageRenderer captures as a
# single static frame — fine for layout, useless for checking that it ticks.
swiftc -O \
    -framework WidgetKit -framework SwiftUI -framework AppKit \
    App/Model.swift Widget/FanWidgetView.swift Widget/DetailWidgetView.swift \
    Preview/main.swift \
    -o /tmp/fanbar-preview

/tmp/fanbar-preview

# Renders show what fits; they cannot show what was cut. Measure too.
swiftc -O \
    -framework WidgetKit -framework SwiftUI -framework AppKit \
    App/Model.swift Widget/FanWidgetView.swift Widget/DetailWidgetView.swift \
    Preview/Measure/main.swift \
    -o /tmp/fanbar-measure
echo
/tmp/fanbar-measure

echo
echo "打开: open $OUT"
