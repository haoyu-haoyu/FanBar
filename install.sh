#!/bin/bash
# Install or remove the fanctl daemon. Run with sudo.
#
#   sudo ./install.sh              install and start
#   sudo ./install.sh uninstall    stop, restore auto fans, remove everything

set -euo pipefail

LABEL=com.local.fanctl
BIN=/usr/local/libexec/fanctl
CFG=/etc/fanctl.json
PLIST=/Library/LaunchDaemons/$LABEL.plist
LOG=/var/log/fanctl.log
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "must run as root: sudo $0 $*" >&2
    exit 1
fi

# launchctl bootout returns before the job is fully gone; bootstrapping into
# that window fails with "service already bootstrapped", and with set -e that
# would abort after the binary was already replaced.
stop_daemon() {
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    for _ in $(seq 1 50); do
        launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0
        sleep 0.2
    done
    echo "timed out waiting for $LABEL to stop" >&2
    return 1
}

if [[ "${1:-}" == "uninstall" ]]; then
    echo "==> stopping daemon"
    stop_daemon || true
    if [[ -x "$BIN" ]]; then
        echo "==> restoring fans to auto"
        "$BIN" auto || echo "   (fans may already be in auto)"
    fi
    rm -f "$PLIST" "$BIN" /etc/newsyslog.d/fanctl.conf
    rm -rf /var/run/fanctl
    # /usr/local/libexec is a shared prefix directory: leaving an empty one is
    # harmless, removing one another package owns is not.
    echo "==> removed binary and daemon"
    echo "    config kept at $CFG"
    echo "    log kept at $LOG"
    exit 0
fi

# Two directories, deliberately. BUILD_DIR must be reachable by the invoking
# user (root's mktemp lives under a 0700 root-owned /var/folders/.../T, which
# that user cannot traverse). STAGE_DIR is root-only, so that from the moment we
# stage the binary nothing non-root can substitute it before it reaches
# /usr/local/libexec — root must never execute or install a user-owned file.
BUILD_UID="${SUDO_UID:-0}"
BUILD_DIR="$(sudo -u "#$BUILD_UID" mktemp -d)"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR" "$STAGE_DIR"' EXIT

echo "==> building as uid $BUILD_UID"
build() { clang -O2 -mmacosx-version-min=14.0 -Wall -Wextra -fobjc-arc \
                -framework IOKit -framework Foundation -framework Metal \
                -o "$BUILD_DIR/fanctl" "$SRC_DIR/fanctl.m"; }
if [[ "$BUILD_UID" != 0 ]]; then
    sudo -u "#$BUILD_UID" -- bash -c \
        "$(declare -f build); BUILD_DIR=$(printf %q "$BUILD_DIR") SRC_DIR=$(printf %q "$SRC_DIR") build"
else
    build
fi
install -o root -g wheel -m 755 "$BUILD_DIR/fanctl" "$STAGE_DIR/fanctl"

echo "==> verifying it can talk to the SMC"
"$STAGE_DIR/fanctl" -c "$SRC_DIR/fanctl.json" status   # root-owned, in a root-only dir

echo "==> stopping any running instance"
stop_daemon

# /usr/local is root:wheel 0755, so a root-owned subdirectory here cannot be
# swapped by a non-root process. /usr/local/{bin,etc,sbin} are group-writable on
# Homebrew installs and must NOT hold anything launchd runs as root.
echo "==> installing binary to $BIN"
install -d -o root -g wheel -m 755 /usr/local/libexec
install -o root -g wheel -m 755 "$STAGE_DIR/fanctl" "$BIN"

if [[ -f "$CFG" ]]; then
    echo "==> keeping existing config $CFG"
else
    echo "==> installing default config to $CFG"
    install -o root -g wheel -m 644 "$SRC_DIR/fanctl.json" "$CFG"
fi

# Check the config that will actually be used. Three failure classes, all now
# observable: a non-zero exit (e.g. no sensors matched), a rejected curve, and
# an out-of-range scalar -- config_load names each rejected key on stderr.
echo "==> validating $CFG"
if ! out="$("$BIN" -c "$CFG" status 2>&1)"; then
    echo "$out" >&2
    echo "   $CFG is unusable — fix it before the daemon will start" >&2
    exit 1
fi
if grep -q '^config:' <<<"$out"; then
    echo "$out" | grep '^config:' >&2
    echo "   (defaults will be used for the rejected values)" >&2
fi

echo "==> installing LaunchDaemon"
install -o root -g wheel -m 644 "$SRC_DIR/$LABEL.plist" "$PLIST"

# Deliberately no newsyslog rule: launchd hands the daemon one fd for
# StandardOutPath, so a rename would leave it writing to an unlinked inode and
# the visible log permanently empty.
#
# The daemon bounds the log itself instead (log_trim_if_huge): it truncates the
# descriptor it already holds, which keeps the same inode and so has neither
# problem. Measured growth before that existed was 763 KB/day — 22 MB/month —
# rather than the ~700 lines/day this comment used to claim.
rm -f /etc/newsyslog.d/fanctl.conf

# The same narrow NOPASSWD rule install-daemon.sh writes, generated here rather
# than shipped as a file to install by hand.
#
# It used to live in fanctl.sudoers, whose own header told the reader to install
# it directly and to trust `visudo -c`. Both halves failed: the file hardcoded
# one developer's username, and visudo -c ACCEPTS a rule naming a user that does
# not exist — "parsed OK", exit 0 — so anyone following those instructions got a
# clean bill of health on a rule that could never match. The rule engine is the
# only caller that passes interactive:false, so it can never fall back to a
# prompt: automatic profile switching would simply fail forever.
#
# $SUDO_UID, not $SUDO_USER: numeric, survives a rename, needs no quoting for a
# non-ASCII name. 0 means this was run as root directly, with no user to grant.
if [[ "$BUILD_UID" != "0" ]]; then
    echo "==> installing sudoers rule for uid $BUILD_UID"
    sudoers_tmp=$(mktemp)
    # Four verbs, not five — the app never invokes `set`. Kept identical to
    # install-daemon.sh: two installers granting different authority is a
    # difference nobody would notice until it mattered.
    cat > "$sudoers_tmp" <<EOF
# Installed by fanctl. Lets FanBar change fan behaviour without a password.
# Every verb only changes fan behaviour; \`auto\` is always the escape hatch.
#$BUILD_UID ALL=(root) NOPASSWD: $BIN auto
#$BUILD_UID ALL=(root) NOPASSWD: $BIN precool *
#$BUILD_UID ALL=(root) NOPASSWD: $BIN standby *
#$BUILD_UID ALL=(root) NOPASSWD: $BIN apply
EOF
    # A malformed file in sudoers.d breaks sudo for everything on the machine.
    if visudo -c -f "$sudoers_tmp" >/dev/null 2>&1; then
        install -o root -g wheel -m 440 "$sudoers_tmp" /etc/sudoers.d/fanctl
    else
        echo "   sudoers rule failed validation; skipped" >&2
    fi
    rm -f "$sudoers_tmp"
fi

echo "==> starting"
launchctl bootstrap system "$PLIST"
sleep 3

if ! launchctl print "system/$LABEL" >/dev/null 2>&1; then
    echo "==> FAILED to start; see $LOG" >&2
    exit 1
fi
echo "==> running"

echo
echo "commands:"
echo "  $BIN status"
echo "  sudo $BIN precool 15m"
echo "  sudo $BIN auto"
echo "  tail -f $LOG"
echo
echo "after editing $CFG, reload with:"
echo "  sudo launchctl bootout system/$LABEL && sudo launchctl bootstrap system $PLIST"
echo "  (not 'kickstart -k' — that hard-kills the daemon, skipping the fan release)"
