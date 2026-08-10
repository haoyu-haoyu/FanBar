#!/bin/bash
# Builds a DMG someone else can download and install.
#
# WITHOUT a paid Apple Developer Program membership there is no Developer ID
# certificate and no notarization, so Gatekeeper WILL refuse the first launch.
# That is a fact about the account, not something this script can code around:
# the recipient right-clicks the app and chooses 打开 once. Everything else —
# the daemon, the LaunchDaemon, the config — the app installs itself on first
# run, through one authorization prompt (see App/DaemonInstall.swift).
#
# What this script does that a plain xcodebuild does not:
#   1. strips com.apple.security.get-task-allow, which automatic signing adds to
#      every Development-signed build. It lets any process attach a debugger to
#      the app, and it has no business in something handed to another person.
#   2. embeds the daemon payload so the app can install it with no toolchain and
#      no source on the far side.
#   3. produces a DMG with an /Applications symlink, so "drag it in" is the
#      whole instruction.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

SRC=$PWD
APPDIR=$SRC/FanBar
OUT=$SRC/dist
DD=/tmp/fanbar-release-dd

rm -rf "$OUT" "$DD"
mkdir -p "$OUT"

# -mmacosx-version-min matters ONLY because this binary is now shipped
# prebuilt. install.sh compiled on the target machine, so the deployment target
# never mattered there; without it clang stamps the BUILD machine's OS as the
# minimum and launchd refuses to load it anywhere older. Measured: minos 26.5
# against an app targeting 14.0.
echo "==> 编译守护进程(arm64,最低 macOS 14.0)"
clang -O2 -mmacosx-version-min=14.0 -Wall -Wextra -fobjc-arc \
      -framework IOKit -framework Foundation -framework Metal \
      -o "$OUT/fanctl" "$SRC/fanctl.m"

echo "==> 编译 App"
cd "$APPDIR"
xcodegen generate >/dev/null
set +e
xcodebuild -project FanBar.xcodeproj -scheme FanBar -configuration Release \
           -derivedDataPath "$DD" build 2>&1 | grep -E "error:|BUILD"
status=${PIPESTATUS[0]}
set -e
[[ $status -eq 0 ]] || { echo "构建失败" >&2; exit 1; }

APP="$DD/Build/Products/Release/FanBar.app"
[[ -d "$APP" ]] || { echo "没有产出 app" >&2; exit 1; }
# Read from the BUILT bundle, not from App/Info.plist. That file is xcodegen
# OUTPUT (project.yml owns the version), and this used to read it before
# `xcodegen generate` ran 17 lines below — so the first release after a version
# bump produced FanBar-<old>.dmg containing the new app, and only a second run
# got the name right.
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" \
          "$APP/Contents/Info.plist" 2>/dev/null || echo 0)
cp -R "$APP" "$OUT/FanBar.app"
APP="$OUT/FanBar.app"

echo "==> 内置守护进程负载"
PAY="$APP/Contents/Resources/daemon"
mkdir -p "$PAY"
cp "$OUT/fanctl"                          "$PAY/fanctl"
cp "$SRC/com.local.fanctl.plist"          "$PAY/"
cp "$SRC/fanctl.json"                     "$PAY/"
cp "$APPDIR/Resources/install-daemon.sh"  "$PAY/"
chmod 755 "$PAY/fanctl" "$PAY/install-daemon.sh"
rm -f "$OUT/fanctl"

# Re-sign, innermost first: adding files to Resources invalidates the seal, and
# a nested extension must be signed before the bundle that contains it.
#
# The entitlements are re-applied explicitly so get-task-allow is dropped. The
# widget's sandbox entitlement must be preserved — WidgetKit refuses to load an
# unsandboxed extension — which is why each target gets its own file rather than
# a blanket --entitlements.
echo "==> 重新签名(去掉调试权限)"
ID=$(security find-identity -v -p codesigning | awk '/Developer ID Application/{print $2; exit}')
if [[ -z "$ID" ]]; then
    ID=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
    SIGNED_WITH="Apple Development(无法通过 Gatekeeper,接收方需在系统设置里放行)"
fi
[[ -n "$ID" ]] || { echo "没有可用的签名身份" >&2; exit 1; }
: "${SIGNED_WITH:=Developer ID}"

for ext in "$APP"/Contents/PlugIns/*.appex; do
    [[ -e "$ext" ]] || continue
    codesign --force --sign "$ID" --options runtime --timestamp=none \
             --entitlements "$APPDIR/Widget/Widget.entitlements" "$ext"
done
codesign --force --sign "$ID" --options runtime --timestamp=none \
         --entitlements "$APPDIR/App/App.entitlements" "$APP"
codesign --verify --deep --strict "$APP" || { echo "签名校验失败" >&2; exit 1; }

if codesign -d --entitlements - "$APP"/Contents/PlugIns/*.appex 2>/dev/null | grep -q get-task-allow; then
    echo "   ⚠ 小组件仍带 get-task-allow —— 重新签名没生效" >&2
    exit 1
fi

MINOS=$(otool -l "$PAY/fanctl" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')
[[ "$MINOS" == "14.0" ]] || { echo "守护进程的 minos 是 $MINOS,不是 14.0" >&2; exit 1; }

echo "==> 打包 DMG"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/先读我.txt" <<'TXT'
安装
  1. 把 FanBar 拖进旁边的 Applications

  2. 打开「应用程序」，双击 FanBar。
     会弹出「未打开"FanBar"」——点「完成」。
     （千万别点「移到废纸篓」。）

  3. 打开「系统设置 → 隐私与安全性」，往下滚到底，
     会看到一行说 FanBar 被阻止，点它右边的「仍要打开」，
     再确认一次。App 就会启动。

     只有第一次需要这样。这个 App 没有花钱买 Apple 的开发者签名
     （每年 99 美元），所以系统默认不认识它。

     注：网上很多教程说「右键 → 打开」可以绕过——那个办法在
     新版 macOS 上已经失效了，实测弹框里只有「完成」和
     「移到废纸篓」，没有放行按钮。只能走系统设置这条路。

  4. 首次启动会问要不要安装后台组件，同意后输一次系统密码

卸载
  菜单栏 FanBar → 设置 → 关于 → 卸载后台组件
  （风扇会交还给 macOS，可以选择保留还是删除配置）
  然后把 FanBar 拖进废纸篓。
TXT
hdiutil create -volname "FanBar $VERSION" -srcfolder "$STAGE" -ov -format UDZO \
        "$OUT/FanBar-$VERSION.dmg" >/dev/null
rm -rf "$STAGE"

echo
echo "产出:  $OUT/FanBar-$VERSION.dmg  ($(du -h "$OUT/FanBar-$VERSION.dmg" | cut -f1))"
echo "签名:  $SIGNED_WITH"
spctl -a -vvv "$APP" 2>&1 | sed 's/^/       /' || true
