#!/bin/bash
# Rebuild FanBar and replace the installed copy. The widget extension is only
# discovered under /Applications, so that is where it goes.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

DD=/tmp/fanbar-dd
xcodegen generate >/dev/null

BUILT="$DD/Build/Products/Release/FanBar.app"
# Remove the previous product first: without this the -d check below passes on a
# stale build after a failed compile, and the old binary gets deployed and
# reported as success.
rm -rf "$BUILT"

set +e
xcodebuild -project FanBar.xcodeproj -scheme FanBar -configuration Release \
           -derivedDataPath "$DD" build 2>&1 | grep -E "error:|warning: .*deprecat|BUILD"
status=${PIPESTATUS[0]}
set -e
[[ $status -eq 0 ]] || { echo "构建失败,未部署" >&2; exit 1; }
[[ -d "$BUILT" ]] || { echo "build produced nothing" >&2; exit 1; }

launchctl bootout "gui/$(id -u)/local.fanbar" 2>/dev/null || true
pkill -x FanBar 2>/dev/null || true
sleep 1
rm -rf /Applications/FanBar.app
cp -R "$BUILT" /Applications/
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/FanBar.app
killall chronod 2>/dev/null || true      # the widget gallery is chronod's cache
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/local.fanbar.plist 2>/dev/null || true
sleep 3
pgrep -x FanBar >/dev/null && echo "FanBar 已部署并运行" || { echo "未能启动" >&2; exit 1; }
