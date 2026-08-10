#!/bin/bash
# Installs (or updates) the fanctl daemon from a payload directory.
#
# Shipped INSIDE FanBar.app and run once, as root, through the app's existing
# authorization prompt. It is the same work install.sh does, minus the build:
# a distributed copy has no toolchain and no source, only the binary the DMG
# was built with.
#
# Usage:  install-daemon.sh <payload-dir> [uninstall]
# The payload dir holds: fanctl, com.local.fanctl.plist, fanctl.json
set -euo pipefail

PAYLOAD="${1:?payload directory required}"
# The uid to write the sudoers rule for, passed EXPLICITLY by the caller.
#
# It used to come from $SUDO_USER, which is empty here: the app installs through
# `do shell script ... with administrator privileges`, i.e. Security.framework
# authorization, not sudo. Measured: SUDO_USER=[] USER=[wanghaoyu] uid=0. The
# gate was `[[ -n "${SUDO_USER:-}" ]]` with no else, so the rule was silently
# skipped on every install through the app — and the consequence is not "falls
# back to a password prompt": the rule engine is the only caller that passes
# interactive:false, so it can never get one, and automatic profile switching
# would fail forever behind a flash message.
#
# A numeric uid rather than a name: sudoers accepts `#501`, and it survives a
# rename and needs no quoting for non-ASCII names.
TARGET_UID="${3:-}"
LABEL=com.local.fanctl
BIN=/usr/local/libexec/fanctl
CFG=/etc/fanctl.json
PLIST="/Library/LaunchDaemons/$LABEL.plist"

[[ $EUID -eq 0 ]] || { echo "must run as root" >&2; exit 1; }

# launchctl bootout returns before the job is fully gone; bootstrapping into
# that window fails with "service already bootstrapped", and under set -e that
# aborts after the binary has already been replaced.
stop_daemon() {
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    for _ in $(seq 1 50); do
        launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0
        sleep 0.2
    done
    echo "timed out waiting for $LABEL to stop" >&2
    return 1
}

if [[ "${2:-}" == "uninstall" ]]; then
    # Hand the fans back BEFORE removing the binary that can do it. A daemon
    # killed while holding them in manual leaves them at whatever it last
    # commanded until something else takes over.
    [[ -x "$BIN" ]] && "$BIN" auto >/dev/null 2>&1 || true
    stop_daemon || true
    rm -f "$PLIST" "$PLIST.prev" "$BIN" "$BIN.new" "$BIN.prev" \
          /etc/sudoers.d/fanctl /var/run/fanctl.status \
          /usr/local/libexec/.fanctl-payload /usr/local/libexec/.fanctl-payload.prev \
          /etc/newsyslog.d/fanctl.conf
    rm -rf /var/run/fanctl
    # The config and the calibration are the user's own work — a calibration
    # costs two minutes of a hot machine to reproduce. Kept unless asked.
    if [[ "${4:-}" == "purge" ]]; then
        rm -f "$CFG" /etc/fanctl.calib.json /etc/fanctl.stock.json /var/log/fanctl.log
        echo "removed, including config"
    else
        echo "removed; config kept at $CFG"
    fi
    exit 0
fi

for f in fanctl "$LABEL.plist" fanctl.json; do
    [[ -f "$PAYLOAD/$f" ]] || { echo "payload missing $f" >&2; exit 1; }
done

# Anything extracted from a downloaded app carries the quarantine flag, and a
# quarantined binary launched by launchd is killed rather than run.
xattr -dr com.apple.quarantine "$PAYLOAD" 2>/dev/null || true

# An older install.sh could leave this behind, and launchd hands the daemon a
# single fd — so rotating the file underneath it leaves the visible log
# permanently empty. install.sh removes it on every run; this path did not.
rm -f /etc/newsyslog.d/fanctl.conf

# NOT `|| true`. This function returns non-zero only when the old daemon refused
# to stop, and continuing then replaces the binary underneath a running process —
# which the comment on stop_daemon itself predicts. Aborting here is a true
# no-op: nothing has been touched yet. (The uninstall branch keeps `|| true`;
# there, failing to stop must not prevent removal.)
stop_daemon
# Nothing else ever unlinks this: the daemon only rename()s onto it, and its
# SIGTERM path leaves it. So on an UPDATE the liveness wait below would find the
# outgoing daemon's file, ~20s old, well inside its 60s bar, and report success
# for a new binary that never started — defeating the rollback entirely, which is
# the one thing that wait exists to provide.
rm -f /var/run/fanctl.status

# /usr/local is root:wheel 0755, so a root-owned subdirectory here cannot be
# swapped by a non-root process. `install` sets the ownership as it copies, so
# root never executes a file the invoking user could have rewritten in between.
install -d -o root -g wheel -m 755 /usr/local/libexec
# Staged beside the target, not onto it. Validation below can reject the config,
# and it used to do so AFTER this line had already replaced a working daemon —
# leaving the machine with no binary and a RunAtLoad plist pointing at it.
#
# Staged in /usr/local/libexec rather than validated in $PAYLOAD: that directory
# is a user-writable temp dir the app staged, and running its contents as root is
# exactly what the ownership note above guards against.
install -o root -g wheel -m 755 "$PAYLOAD/fanctl" "$BIN.new"

# Keep the outgoing install so a failed UPDATE can be undone. Without this the
# rollback below is an UNINSTALL: the new binary has already replaced the old
# one with no copy kept, so "restore" can only mean "delete". A user with a
# working daemon who updates into a build that cannot start ends up with no fan
# control at all, and the next launch offers them the same broken payload.
HAD_INSTALL=0
if [[ -f "$BIN" ]]; then
    HAD_INSTALL=1
    cp -p "$BIN" "$BIN.prev"
    [[ -f "$PLIST" ]] && cp -p "$PLIST" "$PLIST.prev"
    [[ -f /usr/local/libexec/.fanctl-payload ]] &&
        cp -p /usr/local/libexec/.fanctl-payload /usr/local/libexec/.fanctl-payload.prev
fi
# An existing config is the user's. Only a first install gets the default.
if [[ ! -f "$CFG" ]]; then
    install -o root -g wheel -m 644 "$PAYLOAD/fanctl.json" "$CFG"
fi

# Validate what will actually be used, before anything is started with it — and
# before the live binary is touched.
if ! out="$("$BIN.new" -c "$CFG" status 2>&1)"; then
    echo "$out" >&2
    echo "$CFG is unusable — not starting" >&2
    rm -f "$BIN.new"
    # stop_daemon already booted the WORKING daemon out several lines ago, so
    # simply exiting here leaves the machine with no fan control and no message
    # saying so. Nothing has been replaced yet, so putting it back is enough.
    if [[ "$HAD_INSTALL" == "1" && -f "$PLIST" ]]; then
        echo "restarting the existing daemon" >&2
        launchctl bootstrap system "$PLIST" 2>/dev/null || true
    fi
    rm -f "$BIN.prev" "$PLIST.prev" /usr/local/libexec/.fanctl-payload.prev
    exit 1
fi
mv "$BIN.new" "$BIN"        # same filesystem, atomic

# Record WHICH payload this is. clang is not byte-deterministic — two identical
# invocations differ in the Mach-O UUID, and the output path is embedded too —
# so the app cannot decide "is an update needed" by comparing binaries: it would
# say yes after every rebuild, changed or not. Comparing the payload's hash to
# the one recorded at install time answers the question that was actually asked.
#
# AFTER validation, not before. The marker is what DaemonInstall.state() reads
# to decide "installed and current"; writing it up front meant a config that
# failed validation exited here leaving binary + marker behind, and the 关于 pane
# then reported 已安装,与这个版本一致 for a daemon that had never started and
# never would. A failed install must look like no install.
shasum -a 256 "$PAYLOAD/fanctl" | awk '{print $1}' > /usr/local/libexec/.fanctl-payload
chmod 644 /usr/local/libexec/.fanctl-payload

install -o root -g wheel -m 644 "$PAYLOAD/$LABEL.plist" "$PLIST"

# The narrow NOPASSWD rule, written for the INVOKING user rather than shipped
# with a hardcoded name. Without it every menu action pops a password dialog.
# visudo -c before installing: a malformed file in sudoers.d breaks sudo
# entirely, for everything, and that is not a failure to discover later.
if [[ -n "$TARGET_UID" ]]; then
    tmp=$(mktemp)
    # Four verbs, not five: the app never invokes `set` (its only callers are
    # auto / precool / standby / apply). An authority nothing uses is one that
    # only ever costs.
    cat > "$tmp" <<EOF
# Installed by FanBar. Lets it change fan behaviour without a password prompt.
# Every verb only changes fan behaviour; \`auto\` is always the escape hatch.
#$TARGET_UID ALL=(root) NOPASSWD: $BIN auto
#$TARGET_UID ALL=(root) NOPASSWD: $BIN precool *
#$TARGET_UID ALL=(root) NOPASSWD: $BIN standby *
#$TARGET_UID ALL=(root) NOPASSWD: $BIN apply
EOF
    if visudo -c -f "$tmp" >/dev/null 2>&1; then
        install -o root -g wheel -m 440 "$tmp" /etc/sudoers.d/fanctl
    else
        echo "sudoers rule failed validation; skipped (the app will ask for a password each time)" >&2
    fi
    rm -f "$tmp"
else
    echo "no uid given; skipping the sudoers rule (menu actions will prompt each time)" >&2
fi

rollback() {
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    if [[ "$HAD_INSTALL" == "1" && -f "$BIN.prev" ]]; then
        echo "restoring the previous daemon" >&2
        mv "$BIN.prev" "$BIN"
        [[ -f "$PLIST.prev" ]] && mv "$PLIST.prev" "$PLIST"
        [[ -f /usr/local/libexec/.fanctl-payload.prev ]] &&
            mv /usr/local/libexec/.fanctl-payload.prev /usr/local/libexec/.fanctl-payload
        # || true: bootout deregisters lazily, and a bare call here would abort
        # the rollback half-done under set -e.
        launchctl bootstrap system "$PLIST" 2>/dev/null || true
    else
        rm -f "$PLIST" "$BIN" "$BIN.new" /usr/local/libexec/.fanctl-payload \
              /etc/sudoers.d/fanctl /var/run/fanctl.status
        rm -rf /var/run/fanctl
    fi
    rm -f "$BIN.prev" "$PLIST.prev" /usr/local/libexec/.fanctl-payload.prev
    tail -20 /var/log/fanctl.log >&2 2>/dev/null || true
    exit 1
}

# NOT a bare call. Under `set -e` a bootstrap failure terminated the script here,
# with the binary, the marker, the plist and the sudoers rule all already in
# place — so the rollback never ran and DaemonInstall.state() went on reporting
# 已安装,与这个版本一致 for a daemon that had never started. Reproduced two ways:
# a label previously `launchctl disable`d (Bootstrap failed: 5) and a stop_daemon
# timeout.
launchctl bootstrap system "$PLIST" || rollback

# `launchctl print` only says LOADED. The plist sets KeepAlive with a 30s
# ThrottleInterval, so a daemon that dies on startup is still "loaded" three
# seconds later — the installer would report success and leave a crash loop on
# a stranger's machine. Wait for the daemon's own liveness mirror instead: only
# cmd_run writes it, and only once it is past discovery and into its loop.
ok=0
for _ in $(seq 1 45); do
    if [[ -f /var/run/fanctl.status ]]; then
        age=$(( $(date +%s) - $(stat -f %m /var/run/fanctl.status) ))
        [[ $age -lt 60 ]] && { ok=1; break; }
    fi
    sleep 2
done
if [[ $ok -ne 1 ]]; then
    echo "daemon did not come up; rolling back" >&2
    rollback
fi
rm -f "$BIN.prev" "$PLIST.prev" /usr/local/libexec/.fanctl-payload.prev
echo "ok"
