#!/system/bin/sh
# phone_openssh — keep exactly one sshd master, and make it own the listener.
# Version: 3.1.0
#
# Why: on tailnet address flapping, a master whose bound address disappeared
# does not exit; it keeps running with no listener. Each flap left one such
# master behind, and they spun in the kernel until cleared by hand. The old
# supervisor only asked "is the port answering", so it saw a healthy master and
# never noticed the socketless ones.
#
# 3.1.0 changes (kept minimal on purpose):
#   a) The banner probe is classified, and "proven silent" is tied to THIS probe:
#      - If the port also has a loopback LISTEN inode AND that inode is held by
#        the owner's fd, the loopback probe is authoritative (path independent).
#        A foreign loopback listener is never used as evidence about the owner.
#      - Otherwise the configured address is probed and the local kernel socket
#        table is snapshotted immediately before and during this one probe:
#        a new local socket tuple to ADDR:PORT (set difference; states other
#        than LISTEN/SYN_SENT) or a rise of the LISTEN accept queue means this
#        connection reached the kernel and the
#        owner/session did not answer -> proven. Anything else (no new tuple,
#        no queue rise, unreadable /proc) -> unproven: logged only, never
#        replaced, because the tailnet path may simply be down.
#   b) A proven silent owner is replaced after OWNER_BAD_LIMIT consecutive
#      misses (default 3, hard ceiling 4) with a 5 s unhealthy cadence; healthy
#      ticks keep 30 s.
#   c) Replacements are throttled (REPLACE_MIN_INTERVAL) and back off
#      exponentially after REPLACE_STREAK_LIMIT consecutive replacements.
#   d) Non-owner masters are reaped on every tick, including the tick in which
#      the owner is replaced.
#   e) Only the master pid is ever signalled and only after is_master(); before
#      signalling, have_ip and the hold-inode invariant are re-checked.
#      Established sshd-session children are separate processes and are never
#      targeted.
#
# Invariant enforced here: at most one master, and the survivor must hold the
# listening socket inode. Extra masters are reaped (TERM, then KILL).
# It never edits sshd configuration. Deploy/rollback: install.sh / rollback.sh.

PHONE_OPENSSH_VERSION=3.1.0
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
OWNER_BAD_LIMIT=${PM_OSH_OWNER_BAD_LIMIT:-3}
MAX_LOG_BYTES=${PM_OSH_MAX_LOG_BYTES:-1048576}
# /proc 表路径（默认即真实 /proc；可用环境覆盖，便于只读复核与故障注入测试）
TCPS=${PM_OSH_PROC_TCP:-/proc/net/tcp}
TCP6S=${PM_OSH_PROC_TCP6:-/proc/net/tcp6}

# Fixed policy constants (not configurable: the config must not be able to turn
# the recovery back into "kill every 30 s" or "never recover").
OWNER_BAD_LIMIT_MAX=4
HEALTHY_SLEEP=30
BAD_SLEEP=5
REPLACE_MIN_INTERVAL=45
REPLACE_STREAK_LIMIT=3
BACKOFF_MAX=300
HEALTHY_RESET_STREAK=3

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

# OWNER_BAD_LIMIT must be a positive integer; ceiling OWNER_BAD_LIMIT_MAX (4):
# at BAD_SLEEP 5 s + 3 s probe, 4 ticks = 32 s, still inside the ~36 s stall.
case "$OWNER_BAD_LIMIT" in ''|*[!0-9]*) log "owner-bad-limit-invalid=$OWNER_BAD_LIMIT->3"; OWNER_BAD_LIMIT=3 ;; esac
[ "$OWNER_BAD_LIMIT" -ge 1 ] || { log "owner-bad-limit-invalid=$OWNER_BAD_LIMIT->3"; OWNER_BAD_LIMIT=3; }
if [ "$OWNER_BAD_LIMIT" -gt "$OWNER_BAD_LIMIT_MAX" ]; then
    log "owner-bad-limit-clamped=$OWNER_BAD_LIMIT->$OWNER_BAD_LIMIT_MAX"
    OWNER_BAD_LIMIT=$OWNER_BAD_LIMIT_MAX
fi

have_ip() { [ -n "$ADDR" ] && ip -4 addr 2>/dev/null | grep -q "inet $ADDR/"; }

# ---- /proc/net/tcp{,6} helpers ---------------------------------------------
# Fields: 1 sl, 2 local, 3 rem, 4 st, 5 tx:rx, 10 inode.  st 0A = LISTEN, 01 = ESTABLISHED.
_tcp_files() {
    f=
    [ -r /proc/net/tcp ] && f=/proc/net/tcp
    [ -r /proc/net/tcp6 ] && f="$f /proc/net/tcp6"
    printf '%s' "$f"
}

# LISTEN inodes for PORT, any local address (a stale bound address still shows).
listeners() {
    # 读不到表 / awk 失败 / 端口无法换算 -> 非零返回（调用方必须 continue，绝不当成 no-listener）
    _ph=$(printf '%04X' "$PORT" 2>/dev/null) || return 1
    [ -n "$_ph" ] || return 1
    _seen=0; _out=
    for _f in "$TCPS" "$TCP6S"; do
        [ -e "$_f" ] || continue
        [ -r "$_f" ] || return 1
        _o=$(awk -v h="$_ph" '{ n=split($2,a,":"); if ($4=="0A" && a[n]==h) print $10 }' "$_f") || return 1
        if [ -n "$_o" ]; then _out="$_out$_o
"; fi
        _seen=$((_seen + 1))
    done
    [ "$_seen" -gt 0 ] || return 1
    printf '%s' "$_out"
    return 0
}

# 0.0.0.0 形式的 IPv4 -> /proc/net/tcp 的小端十六进制（127.0.0.1 -> 0100007F）。
addr_hex() {
    case "$1" in
        [0-9]*.[0-9]*.[0-9]*.[0-9]*) printf '%s' "$1" | awk -F. 'NF==4 { printf "%02X%02X%02X%02X", $4, $3, $2, $1 }' ;;
        *) return 1 ;;
    esac
}

# LISTEN inodes on 127.0.0.1:PORT (loopback). Ownership by the owner pid's fd is
# checked by the caller with holds_inode(); a foreign loopback listener never
# proves anything about our master.
loopback_inodes() {
    _ph=$(printf '%04X' "$PORT" 2>/dev/null) || return 1
    [ -r "$TCPS" ] || return 1
    awk -v h="$_ph" '{ n=split($2,a,":"); if ($4=="0A" && a[1]=="0100007F" && a[n]==h) print $10 }' "$TCPS"
}

# Completed connections queued on the LISTEN socket (rx_queue of LISTEN entries).
accept_queue() {
    _ph=$(printf '%04X' "$PORT" 2>/dev/null) || return 1
    [ -r "$TCPS" ] || return 1
    awk -v h="$_ph" \
        '{ n=split($2,a,":"); if ($4=="0A" && a[n]==h) { split($5,q,":"); s=sprintf("%d", "0x" q[2]); t+=s } }
        END { print t+0 }' "$TCPS"
}

# ESTABLISHED 连接中，远端恰为 ADDR:PORT 的本地端口（hex）集合。
# 只用来做"本次探针前后"的差集：老连接本来就在集合里，不会造成误判。
est_to_addr() {
    _ph=$(printf '%04X' "$PORT" 2>/dev/null) || return 1
    ah=$(addr_hex "$ADDR") || return 1
    [ -r "$TCPS" ] || return 1
    awk -v h="$_ph" -v a="$ah" '{ split($2,l,":"); split($3,r,":");
        if ($4!="0A" && $4!="02" && r[1]==a && r[2]==h) print l[2] }' "$TCPS" | sort -u
}

exe_of() { readlink "/proc/$1/exe" 2>/dev/null | sed 's/ (deleted)$//'; }

# Only the daemon keeps argv[0] == $BIN with "-f". Session children are a
# separate binary (sshd-session), so the exe check excludes them too.
is_master() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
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

# 已建立会话的子进程数（仅日志；这些进程从不被信号）。
session_children() { # master pid
    c=0
    for d in /proc/[0-9]*; do
        [ -r "$d/stat" ] || continue
        [ "$(awk '{ sub(/^.*\) /, ""); print $2 }' "$d/stat" 2>/dev/null)" = "$1" ] && c=$((c + 1))
    done
    printf '%s' "$c"
}

holds_inode() {
    for fd in "/proc/$1"/fd/*; do
        [ -L "$fd" ] || continue
        [ "$(readlink "$fd" 2>/dev/null)" = "socket:[$2]" ] && return 0
    done
    return 1
}

# 分类 owner 的静默：0 有横幅，1 已证明（证据只来自本次探针），2 未证明。
# 失败关闭：任何读不到/算不出的情形都返回 2（不替换）。
probe_class() { # owner pid
    _own=$1
    case "$_own" in ''|*[!0-9]*) return 2 ;; esac

    # A) 端口有 loopback 监听，且该 inode 就是这个 owner 持有的 fd -> 权威判据。
    _li=$(loopback_inodes) || _li=
    if [ -n "$_li" ]; then
        _have=0
        for _i in $_li; do holds_inode "$_own" "$_i" && { _have=1; break; }; done
        if [ "$_have" = 1 ]; then
            _o=$("$BB" timeout 3 "$BB" nc 127.0.0.1 "$PORT" 2>/dev/null | head -c 4)
            case "$_o" in SSH-*) return 0 ;; *) return 1 ;; esac
        fi
        # loopback 监听不属于这个 owner（外进程）-> 不使用该判据，继续按配置地址分类。
    fi

    [ -n "$ADDR" ] || return 2
    command -v awk >/dev/null 2>&1 || return 2
    _bf="${LOG}.banner.$$"
    _q0=$(accept_queue) || return 2
    _t0=$(est_to_addr) || return 2
    ( "$BB" timeout 3 "$BB" nc "$ADDR" "$PORT" 2>/dev/null | head -c 4 > "$_bf" ) &
    _np=$!
    "$BB" sleep 1
    _q1=$(accept_queue) || { wait "$_np" 2>/dev/null; rm -f "$_bf" 2>/dev/null; return 2; }
    _t1=$(est_to_addr) || { wait "$_np" 2>/dev/null; rm -f "$_bf" 2>/dev/null; return 2; }
    wait "$_np" 2>/dev/null
    _o=$(cat "$_bf" 2>/dev/null); rm -f "$_bf" 2>/dev/null
    case "$_o" in SSH-*) return 0 ;; esac
    [ -n "$_q1" ] && [ -n "$_t1" ] || return 2
    # 只认"本次探针"造成的差异：新出现的 ESTABLISHED 本地端口，或 LISTEN 队列增长。
    _new=0
    for _p in $_t1; do
        printf '%s\n' "$_t0" | grep -qx "$_p" || _new=$((_new + 1))
    done
    if [ "$_new" -gt 0 ]; then return 1; fi
    if [ "$_q1" -gt "$_q0" ]; then return 1; fi
    return 2
}

# TERM then KILL; returns 0 if the process is gone.  Only a proven master is
# ever signalled (会话子进程 sshd-session 走另一条 exe，is_master 不会命中)。
stop_pid() {
    is_master "$1" || { log "skip-not-master pid=$1"; return 1; }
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
repl_streak=0
backoff=0
last_replace=0
healthy_streak=0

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
        # 读 /proc 失败（不可读 / awk 失败 / 端口非法）：既不判 no-listener，也不碰任何 master
        note listeners-unreadable; "$BB" sleep 10; continue
    fi

    masters=$(live_masters)

    owned=
    if [ -n "$inodes" ]; then
        for p in $masters; do
            for ino in $inodes; do
                if holds_inode "$p" "$ino"; then owned=$p; break; fi
            done
            [ -n "$owned" ] && break
        done
    fi

    # ---- 1) classify the listener's health（分类需要 owner：loopback 归属、
    #         "本次探针"证据都按 owner 判；无 owner 时走 foreign 分支，不猜） ----
    healthy=0; proven=0
    if [ -z "$inodes" ]; then
        note no-listener
    elif [ -z "$owned" ]; then
        :
    else
        probe_class "$owned"; prc=$?
        case "$prc" in
            0) healthy=1; note listening ;;
            1) proven=1; note listener-no-banner ;;
            *) note listener-no-banner-unproven ;;
        esac
    fi

    # Port held by something that is not our master: observe only.
    if [ -z "$owned" ] && [ -n "$inodes" ]; then
        note foreign-listener
        start_grace=0; owner_bad=0
        "$BB" sleep "$HEALTHY_SLEEP"
        continue
    fi

    if [ -n "$owned" ]; then
        owned_sleep=$HEALTHY_SLEEP

        # ---- 3) reap every non-owner master, on every tick (also the tick in
        #         which the owner is replaced below) ----
        for p in $masters; do
            [ "$p" = "$owned" ] && continue
            log "reap-socketless-master pid=$p"
            stop_pid "$p" || log "reap-failed pid=$p"
        done

        # ---- 4) owner accounting ----
        if [ "$healthy" = 1 ]; then
            owner_bad=0
            healthy_streak=$((healthy_streak + 1))
            if [ "$repl_streak" -gt 0 ] && [ "$healthy_streak" -ge "$HEALTHY_RESET_STREAK" ]; then
                log "replace-backoff-reset streak=$repl_streak backoff=$backoff"
                repl_streak=0; backoff=0
            fi
        else
            healthy_streak=0
            owned_sleep=$BAD_SLEEP
            if [ "$proven" = 1 ]; then
                owner_bad=$((owner_bad + 1))
                case "$owner_bad" in 1|"$OWNER_BAD_LIMIT") log "owner-no-banner=$owner_bad" ;; esac
            fi
            if [ "$owner_bad" -ge "$OWNER_BAD_LIMIT" ]; then
                now=$(date +%s)
                wait_s=$(( REPLACE_MIN_INTERVAL - (now - last_replace) ))
                if [ "$last_replace" -gt 0 ] && [ "$wait_s" -gt 0 ]; then
                    log "replace-throttled wait=${wait_s}s streak=$repl_streak"
                elif ! have_ip; then
                    note addr-wait-late
                    owner_bad=0
                else
                    # re-check the invariant immediately before signalling:
                    # the owner must still hold a LISTEN inode right now.
                    inodes2=$(listeners); irc2=$?
                    still=0
                    if [ "$irc2" -eq 0 ] && [ -n "$inodes2" ]; then
                        for ino in $inodes2; do holds_inode "$owned" "$ino" && { still=1; break; }; done
                    fi
                    if [ "$still" != 1 ]; then
                        log "replace-aborted pid=$owned reason=no-longer-owner"
                    else
                        sess=$(session_children "$owned")
                        log "replace-silent-owner pid=$owned sessions=$sess streak=$repl_streak backoff=${backoff}s"
                        if stop_pid "$owned"; then
                            last_replace=$now
                            owner_bad=0
                            start_grace=0
                            repl_streak=$((repl_streak + 1))
                            backoff=$BAD_SLEEP
                            i=1
                            while [ "$i" -lt "$repl_streak" ]; do
                                backoff=$((backoff * 2))
                                [ "$backoff" -ge "$BACKOFF_MAX" ] && { backoff=$BACKOFF_MAX; break; }
                                i=$((i + 1))
                            done
                            [ "$repl_streak" -ge "$REPLACE_STREAK_LIMIT" ] &&
                                log "replace-backoff streak=$repl_streak backoff=${backoff}s"
                        else
                            log "replace-failed pid=$owned"
                            last_replace=$now
                            owner_bad=0
                        fi
                    fi
                fi
            fi
        fi

        # ---- 5) cadence: healthy 30 s, unhealthy 5 s, plus backoff under a
        #         sustained fault (never shorter than the probe cadence) ----
        sleep_s=$owned_sleep
        if [ "$healthy" = 0 ] && [ "$backoff" -gt "$sleep_s" ]; then
            sleep_s=$backoff
            [ "$sleep_s" -gt "$BACKOFF_MAX" ] && sleep_s=$BACKOFF_MAX
        fi
        start_grace=0
        "$BB" sleep "$sleep_s"
        continue
    fi

    # No master owns a listener. Give a just-started master a short grace
    # before treating the whole set as socketless.
    if [ -n "$masters" ]; then
        start_grace=$((start_grace + 1))
        if [ "$start_grace" -lt "$START_GRACE" ]; then
            note "socketless-grace=$start_grace"
            "$BB" sleep "$HEALTHY_SLEEP"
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
