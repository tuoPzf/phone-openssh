#!/system/bin/sh
# phone_openssh — keep exactly one sshd master, and make it own the listener.
# Version: 3.0.0
#
# Why: on tailnet address flapping, a master whose bound address disappeared
# does not exit; it keeps running with no listener. Each flap left one such
# master behind, and they spun in the kernel until cleared by hand. The old
# supervisor only asked "is the port answering", so it saw a healthy master and
# never noticed the socketless ones.
#
# Invariant enforced here: at most one master, and the survivor must hold the
# listening socket inode. Extra masters are reaped (TERM, then KILL).
# That assumes the daemon (not a session helper) owns the LISTEN fd; true for
# this OpenSSH build, where sessions are a separate sshd-session binary. If a
# future build changes that, this check would treat the real listener as
# foreign and should be revisited. The banner probe is observation only and
# never triggers a kill, because a DERP blip would otherwise look like a dead
# master.
#
# It never edits sshd configuration. Deploy/rollback: install.sh / rollback.sh.

PHONE_OPENSSH_VERSION=3.0.0
export PATH=/system/bin:/system/xbin:$PATH
BB=${PM_OSH_BB:-/data/adb/magisk/busybox}

CONF=${PM_OSH_CONF:-/data/adb/phone_openssh.conf}

if [ "${PM_OSH_SH:-}" != busybox ]; then
    [ -x "$BB" ] || exit 1
    # Re-exec explicitly: plain exec can drop the caller's environment on some
    # Android shells, which silently falls back to default paths.
    exec env PM_OSH_SH=busybox PM_OSH_CONF="$CONF" PM_OSH_BB="$BB" "$BB" sh "$0"
fi

# Every site value comes from the config file; nothing is baked into the code.
[ -f "$CONF" ] || { printf 'phone_openssh: missing config %s\n' "$CONF" >&2; exit 1; }
. "$CONF"

ROOT=${PM_OSH_ROOT:-}
ADDR=${PM_OSH_ADDR:-}
PORT=${PM_OSH_PORT:-}
LOG=${PM_OSH_LOG:-}
LOCK=${PM_OSH_LOCK:-}
START_GRACE=${PM_OSH_START_GRACE:-2}
OWNER_BAD_LIMIT=${PM_OSH_OWNER_BAD_LIMIT:-20}
MAX_LOG_BYTES=${PM_OSH_MAX_LOG_BYTES:-1048576}

missing=
[ -n "$ROOT" ] || missing="$missing PM_OSH_ROOT"
[ -n "$ADDR" ] || missing="$missing PM_OSH_ADDR"
[ -n "$PORT" ] || missing="$missing PM_OSH_PORT"
[ -n "$LOG" ] || missing="$missing PM_OSH_LOG"
[ -n "$LOCK" ] || missing="$missing PM_OSH_LOCK"
[ -z "$missing" ] || { printf 'phone_openssh: missing config keys in %s:%s\n' "$CONF" "$missing" >&2; exit 1; }

BIN=$ROOT/bin/sshd
CFG=$ROOT/sshd_config

# /proc/<pid>/exe reports the canonical path; compare against the same form.
BIN_REAL=$(readlink -f "$BIN" 2>/dev/null || printf '%s' "$BIN")

log() {
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt "$MAX_LOG_BYTES" ]; then
        tail -c $((MAX_LOG_BYTES / 2)) "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
    fi
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null
}

last=
note() { [ "$last" = "$1" ] || { last=$1; log "$1"; }; }

have_ip() { [ -n "$ADDR" ] && ip -4 addr 2>/dev/null | grep -q "inet $ADDR/"; }

# LISTEN inodes for PORT, any local address (a stale bound address still shows).
listeners() {
    ph=$(printf '%04X' "$PORT")
    files=
    [ -r /proc/net/tcp ] && files=/proc/net/tcp
    [ -r /proc/net/tcp6 ] && files="$files /proc/net/tcp6"
    [ -n "$files" ] || return 1
    awk -v h="$ph" '{ n=split($2,a,":"); if ($4=="0A" && a[n]==h) print $10 }' $files 2>/dev/null
}

exe_of() { readlink "/proc/$1/exe" 2>/dev/null | sed 's/ (deleted)$//'; }

# Only the daemon keeps argv[0] == $BIN with "-f". Session children are a
# separate binary (sshd-session), so the exe check excludes them too.
is_master() {
    [ "$(exe_of "$1")" = "$BIN_REAL" ] || return 1
    case "$(tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in
        *" -f "*) return 0 ;;
    esac
    return 1
}

live_masters() {
    for d in /proc/[0-9]*; do
        p=${d##*/}
        is_master "$p" && printf '%s\n' "$p"
    done
}

holds_inode() {
    for fd in "/proc/$1"/fd/*; do
        [ -L "$fd" ] || continue
        [ "$(readlink "$fd" 2>/dev/null)" = "socket:[$2]" ] && return 0
    done
    return 1
}

# Observation only: a healthy answer is not required to keep a master alive.
probe_ok() {
    [ -n "$ADDR" ] || return 1
    "$BB" timeout 3 "$BB" nc "$ADDR" "$PORT" 2>/dev/null | head -c 4 | grep -q '^SSH-'
}

# TERM then KILL; returns 0 if the process is gone.
stop_pid() {
    kill -TERM "$1" 2>/dev/null || return 0
    i=0
    while [ "$i" -lt 5 ]; do
        kill -0 "$1" 2>/dev/null || return 0
        "$BB" sleep 1
        i=$((i + 1))
    done
    log "kill-master pid=$1"
    kill -KILL "$1" 2>/dev/null
    "$BB" sleep 1
    kill -0 "$1" 2>/dev/null || return 0
    return 1
}

# --- preflight: fail loudly instead of spinning silently -------------------
[ -x "$BB" ] || { log missing-busybox; exit 1; }
[ -n "$ADDR" ] || { log missing-addr; exit 1; }
for t in awk ip date readlink getprop; do
    command -v "$t" >/dev/null 2>&1 || { log "missing-tool:$t"; exit 1; }
done
for a in flock nc timeout; do
    "$BB" --list 2>/dev/null | tr ' ' '\n' | grep -qx "$a" || { log "missing-applet:$a"; exit 1; }
done
[ -x "$BIN" ] && [ -f "$CFG" ] || { log missing-tree; exit 1; }

exec 9>"$LOCK"
tries=0
until "$BB" flock -x -n 9; do
    tries=$((tries + 1))
    [ "$tries" -ge 10 ] && { log lock-busy; exit 1; }
    "$BB" sleep 1
done

start_grace=0
owner_bad=0

while :; do
    if [ "$(getprop sys.boot_completed 2>/dev/null)" != 1 ]; then
        note boot-wait; "$BB" sleep 5; continue
    fi

    if ! have_ip; then
        start_grace=0
        note addr-wait; "$BB" sleep 10; continue
    fi

    inodes=$(listeners); irc=$?
    if [ "$irc" -ne 0 ]; then
        note probe-failed; "$BB" sleep 10; continue
    fi

    masters=$(live_masters)

    # Banner is observed, not enforced: a DERP blip must not kill a session.
    # The only exception is a long-running silent owner (OWNER_BAD_LIMIT).
    healthy=0
    if [ -n "$inodes" ] && probe_ok; then
        healthy=1
        note listening
    elif [ -z "$inodes" ]; then
        note no-listener
    else
        note listener-no-banner
    fi

    # Find the master that owns the listening socket.
    owned=
    if [ -n "$inodes" ]; then
        for p in $masters; do
            for ino in $inodes; do
                if holds_inode "$p" "$ino"; then owned=$p; break; fi
            done
            [ -n "$owned" ] && break
        done
    fi

    # Port is held by something that is not our master: do not kill our own
    # masters, or a foreign listener would turn into repeated self-harm.
    if [ -z "$owned" ] && [ -n "$inodes" ]; then
        note foreign-listener
        start_grace=0
        owner_bad=0
        "$BB" sleep 30
        continue
    fi

    if [ -n "$owned" ]; then
        if [ "$healthy" = 1 ]; then
            owner_bad=0
        else
            owner_bad=$((owner_bad + 1))
            case "$owner_bad" in
                1|5|10|"$OWNER_BAD_LIMIT") log "owner-no-banner=$owner_bad" ;;
            esac
            if [ "$owner_bad" -ge "$OWNER_BAD_LIMIT" ]; then
                log "replace-silent-owner pid=$owned"
                stop_pid "$owned" || log "replace-failed pid=$owned"
                owner_bad=0
                start_grace=0
                "$BB" sleep 5
                continue
            fi
        fi
        # Reap every other master: they hold no listener and can only spin.
        for p in $masters; do
            [ "$p" = "$owned" ] && continue
            log "reap-socketless-master pid=$p"
            stop_pid "$p" || log "reap-failed pid=$p"
        done
        start_grace=0
        "$BB" sleep 30
        continue
    fi

    # No master owns a listener. Give a just-started master a short grace
    # before treating the whole set as socketless.
    if [ -n "$masters" ]; then
        start_grace=$((start_grace + 1))
        if [ "$start_grace" -lt "$START_GRACE" ]; then
            note "socketless-grace=$start_grace"
            "$BB" sleep 30
            continue
        fi
        for p in $masters; do
            log "replace-socketless-master pid=$p"
            stop_pid "$p" || log "replace-failed pid=$p"
        done
        start_grace=0
        "$BB" sleep 2
    fi

    note starting
    if [ -f "$ROOT/sshd.log" ] && [ "$(wc -c < "$ROOT/sshd.log" 2>/dev/null || echo 0)" -gt "$MAX_LOG_BYTES" ]; then
        mv -f "$ROOT/sshd.log" "$ROOT/sshd.log.1" 2>/dev/null
    fi
    LD_LIBRARY_PATH=$ROOT/lib nohup "$BIN" -f "$CFG" >>"$ROOT/sshd.log" 2>&1 9>&- &
    "$BB" sleep 5
    if [ -n "$(live_masters)" ]; then
        log "started version=$PHONE_OPENSSH_VERSION"
        start_grace=0
    else
        note start-failed; "$BB" sleep 25
    fi
done
