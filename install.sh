#!/system/bin/sh
# Install or upgrade the phone_openssh directory module from a package directory.
# Idempotent, transactional. Verifies the package manifest (whitelist: only the
# 8 package files, ./relative, no ".." and no absolute names), backs up every
# file it replaces into $MODULE/.backup-<stamp>/ with BACKUP.sha256, records
# files it newly adds (ADDED) and backs up the config if it is about to be
# rewritten, replaces files atomically (tmp + mv), re-verifies, and on ANY
# failure restores the whole transaction: replaced files restored, newly added
# files removed, config restored/removed.
# It never rewrites an existing /data/adb/phone_openssh.conf unless --write-conf
# is given. It never signals any process; --start first proves the supervisor
# lock is free, then starts a new supervisor and requires a real LISTEN socket
# before reporting success.
#
# Usage: install.sh --addr ADDR [--port N] [--root DIR] [--module DIR]
#                   [--from DIR] [--write-conf] [--start]
set -eu

ADDR=
PORT=2222
ROOT=/data/adb/phone-services/ssh
MODULE=/data/adb/modules/phone_openssh
CONF=${PM_OSH_CONF_FILE:-/data/adb/phone_openssh.conf}
START=0
WRITE_CONF=0
SRC_DIR=$(cd "$(dirname "$0")" && pwd)
BB=${PM_OSH_BB:-/data/adb/magisk/busybox}
START_WAIT=${PM_OSH_START_WAIT:-10}
PKG_FILES='module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh'

die() { echo "install: $*" >&2; exit 1; }
SHASUM="sha256sum"
command -v sha256sum >/dev/null 2>&1 || SHASUM="$BB sha256sum"

while [ $# -gt 0 ]; do
    case "$1" in
        --addr) [ $# -ge 2 ] || die "--addr needs a value"; ADDR=$2; shift 2 ;;
        --port) [ $# -ge 2 ] || die "--port needs a value"; PORT=$2; shift 2 ;;
        --root) [ $# -ge 2 ] || die "--root needs a value"; ROOT=$2; shift 2 ;;
        --module) [ $# -ge 2 ] || die "--module needs a value"; MODULE=$2; shift 2 ;;
        --from) [ $# -ge 2 ] || die "--from needs a value"; SRC_DIR=$2; shift 2 ;;
        --start) START=1; shift ;;
        --write-conf) WRITE_CONF=1; shift ;;
        -h|--help) sed -n '1,20p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -x "$BB" ] || die "busybox not found: $BB"

# 1) package verification + manifest whitelist.
# 只接受发布包清单 PKG-MANIFEST.sha256；源目录的 MANIFEST.sha256 覆盖 tests 等源文件，
# 不能直接当发布包（“源目录≠发布包”）。
MF="$SRC_DIR/PKG-MANIFEST.sha256"
[ -f "$MF" ] || die "PKG-MANIFEST.sha256 missing in $SRC_DIR — the source tree is not a release package; build one with tests/make-package.sh"
( cd "$SRC_DIR" && $SHASUM -c "$(basename "$MF")" ) >/dev/null 2>&1 ||
    die "package manifest verification failed ($(basename "$MF") in $SRC_DIR)"
bad=0; seen=' '
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    s1=$(printf '%s' "$line" | awk '{print $1}')
    s2=$(printf '%s' "$line" | awk '{print $2}')
    if [ -z "$s1" ] || [ -z "$s2" ]; then echo "install: malformed manifest line" >&2; bad=1; continue; fi
    case "$s2" in
        ./*) rel=${s2#./} ;;
        /*) echo "install: manifest entry is absolute: $s2" >&2; bad=1; continue ;;
        *) echo "install: manifest entry must be ./-relative: $s2" >&2; bad=1; continue ;;
    esac
    case "$rel" in
        *..*) echo "install: manifest entry contains ..: $s2" >&2; bad=1; continue ;;
        */*) echo "install: manifest entry has a subdirectory (not a package file): $s2" >&2; bad=1; continue ;;
        ''|*[!A-Za-z0-9._-]*) echo "install: manifest entry has unsafe characters: $s2" >&2; bad=1; continue ;;
    esac
    case " $PKG_FILES " in
        *" $rel "*) ;;
        *) echo "install: manifest entry is not a package file: $rel" >&2; bad=1; continue ;;
    esac
    seen="$seen$rel "
done < "$MF"
[ "$bad" -eq 0 ] || die "manifest rejected (whitelist)"
for f in $PKG_FILES; do
    case "$seen" in *" $f "*) ;; *) die "package file missing from manifest: $f" ;; esac
    [ -f "$SRC_DIR/$f" ] || die "package file missing: $f"
done
"$BB" sh -n "$SRC_DIR/service.sh" || die "service.sh syntax check failed"
echo "package: verified $(basename "$MF") in $SRC_DIR"

# 2) directory-module convention (no zip / no installer).
[ -d "$MODULE" ] || die "module directory not found: $MODULE (directory module only)"
[ -f "$MODULE/service.sh" ] || die "module not installed there: $MODULE/service.sh"

# 3) backup transaction: files to replace, files that are new, and the config
#    if this run is going to rewrite it.
stamp=$(date -u +%Y%m%dT%H%M%SZ)
BK="$MODULE/.backup-$stamp"
umask 077
mkdir -p "$BK"
: > "$BK/ADDED"
: > "$BK/BACKUP.sha256"
for f in $PKG_FILES; do
    if [ -f "$MODULE/$f" ]; then
        cp -p "$MODULE/$f" "$BK/$f"
        ( cd "$BK" && $SHASUM "$f" >> BACKUP.sha256 )
    else
        echo "$f" >> "$BK/ADDED"
    fi
done
CONF_BAK=""
if [ "$WRITE_CONF" = 1 ]; then
    if [ -f "$CONF" ]; then
        cp -p "$CONF" "$BK/CONF.bak"; CONF_BAK="$BK/CONF.bak"
    else
        : > "$BK/CONF.absent"
    fi
fi
chmod 700 "$BK"
echo "backup: $BK"
echo "backup_sha256: $($SHASUM "$BK/BACKUP.sha256" | cut -d' ' -f1)"

# 4) configuration: never touch an existing one unless explicitly asked.
write_conf() {
    umask 077
    sed -e "s|<TAILNET_ADDR>|$ADDR|" -e "s|^PM_OSH_PORT=.*|PM_OSH_PORT=$PORT|" \
        -e "s|^PM_OSH_ROOT=.*|PM_OSH_ROOT=$ROOT|" "$SRC_DIR/conf.example" > "$CONF.tmp.$$"
    chmod 600 "$CONF.tmp.$$"
    mv -f "$CONF.tmp.$$" "$CONF"
    echo "config: written $CONF"
}

# 5) rollback of the whole transaction (used on any post-write failure).
rollback_txn() {
    echo "install: $1 — rolling back from $BK" >&2
    for f in $PKG_FILES; do
        if [ -f "$BK/$f" ]; then
            cp -p "$BK/$f" "$MODULE/.$f.restore.$$"
            mv -f "$MODULE/.$f.restore.$$" "$MODULE/$f"
        fi
    done
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        rm -f "$MODULE/$f"
        echo "install: removed newly added file: $f" >&2
    done < "$BK/ADDED"
    if [ -f "$BK/CONF.absent" ]; then
        rm -f "$CONF"; echo "install: removed newly written config: $CONF" >&2
    elif [ -n "$CONF_BAK" ] && [ -f "$CONF_BAK" ]; then
        cp -p "$CONF_BAK" "$CONF.tmp.$$"; mv -f "$CONF.tmp.$$" "$CONF"
        chmod 600 "$CONF"; echo "install: restored previous config: $CONF" >&2
    fi
    exit 1
}

if [ "$WRITE_CONF" = 1 ]; then
    [ -n "$ADDR" ] || die "--write-conf needs --addr"
    write_conf
elif [ -f "$CONF" ]; then
    echo "config: kept $CONF (unchanged, sha256 $($SHASUM "$CONF" | cut -d' ' -f1))"
    for k in PM_OSH_ROOT PM_OSH_ADDR PM_OSH_PORT PM_OSH_LOG PM_OSH_LOCK; do
        grep -q "^$k=" "$CONF" || echo "config: WARNING missing key $k (not modified)" >&2
    done
else
    [ -n "$ADDR" ] || die "no $CONF and no --addr given"
    write_conf
fi

# 6) atomic replacement + post-install verification.
for f in $PKG_FILES; do
    tmp="$MODULE/.$f.new.$$"
    cp "$SRC_DIR/$f" "$tmp"
    case "$f" in service.sh|install.sh|rollback.sh) chmod 755 "$tmp" ;; *) chmod 644 "$tmp" ;; esac
    mv -f "$tmp" "$MODULE/$f"
done
for f in $PKG_FILES; do
    want=$(awk -v f="./$f" '$2==f {print $1; exit}' "$MF")
    got=$($SHASUM "$MODULE/$f" | cut -d' ' -f1)
    [ -n "$want" ] && [ "$want" = "$got" ] || rollback_txn "post-install hash mismatch for $f"
done
echo "installed: $($SHASUM "$MODULE/service.sh" | cut -d' ' -f1)  $MODULE/service.sh"

# 7) --start: prove the lock is free, start, then require a real listener.
if [ "$START" = 1 ]; then
    # 启动并验证（install/rollback 完全相同的步骤）：锁必须空闲 -> 用 $BB 启动
    # （有 setsid applet 就用 "$BB" setsid，不裸调 setsid/nohup）-> 等待并核对
    # 新 supervisor 进程（pid 存活且 argv 仍指向本模块 service.sh）+ 端口上出现
    # 属它的 LISTEN inode（inode 持有者的父进程 == 刚起的 supervisor）；否则非零退出。
    LOCKF=${PM_OSH_LOCK_FILE:-}
    PORTN=$PORT
    if [ -f "$CONF" ]; then
        [ -n "$LOCKF" ] || LOCKF=$(sed -n 's/^PM_OSH_LOCK=//p' "$CONF" | head -1)
        _pc=$(sed -n 's/^PM_OSH_PORT=//p' "$CONF" | head -1)
        [ -n "$_pc" ] && PORTN=$_pc
    fi
    [ -n "$LOCKF" ] || LOCKF=/data/adb/phone_openssh.lock
    case "$PORTN" in ''|*[!0-9]*) die "bad port in config: $PORTN" ;; esac
    if [ -f "$LOCKF" ]; then
        exec 8>"$LOCKF"
        if ! "$BB" flock -x -n 8; then exec 8>&-; die "supervisor already running (lock $LOCKF held); stop it first"; fi
        "$BB" flock -u 8 || true
        exec 8>&-
    fi
    LOGSTREAM=${PM_OSH_LOG_FILE:-/data/adb/phone_openssh.log}
    _ph=$(printf '%04X' "$PORTN")
    _pre=$(awk -v h="$_ph" '{ n=split($2,a,":"); if ($4=="0A" && a[n]==h) print $10 }' /proc/net/tcp 2>/dev/null)
    # 启动前记录已有的 supervisor pid，启动后只认新出现的那个（setsid 可能 fork，$! 不可靠）
    _pre_sups=
    for _d in /proc/[0-9]*; do
        case "$(tr '\000' ' ' < "$_d/cmdline" 2>/dev/null)" in
            *"$MODULE/service.sh"*) _pre_sups="$_pre_sups ${_d##*/}" ;;
        esac
    done
    # 把配置路径与 busybox 路径显式交给子进程（设备默认相同，沙箱/自定义路径时必需）
    if "$BB" --list 2>/dev/null | tr ' ' '\n' | grep -qx setsid; then
        env PM_OSH_CONF="$CONF" PM_OSH_BB="$BB" "$BB" setsid "$BB" sh "$MODULE/service.sh" >>"$LOGSTREAM" 2>&1 &
    else
        env PM_OSH_CONF="$CONF" PM_OSH_BB="$BB" "$BB" sh "$MODULE/service.sh" >>"$LOGSTREAM" 2>&1 &
    fi
    _i=0; _sup=; _master=; _ino=
    while [ "$_i" -lt "$START_WAIT" ]; do
        "$BB" sleep 1; _i=$((_i + 1))
        if [ -z "$_sup" ]; then
            for _d in /proc/[0-9]*; do
                _p=${_d##*/}
                case " $_pre_sups " in *" $_p "*) continue ;; esac
                case "$(tr '\000' ' ' < "$_d/cmdline" 2>/dev/null)" in
                    *"$MODULE/service.sh"*) _sup=$_p; break ;;
                esac
            done
        fi
        [ -n "$_sup" ] || continue
        kill -0 "$_sup" 2>/dev/null || break
        case "$(tr '\000' ' ' < "/proc/$_sup/cmdline" 2>/dev/null)" in
            *"$MODULE/service.sh"*) ;;
            *) break ;;
        esac
        _now=$(awk -v h="$_ph" '{ n=split($2,a,":"); if ($4=="0A" && a[n]==h) print $10 }' /proc/net/tcp 2>/dev/null)
        for _ino in $_now; do
            case " $_pre " in *" $_ino "*) continue ;; esac
            for _d in /proc/[0-9]*; do
                _p=${_d##*/}
                for _fd in "$_d"/fd/*; do
                    [ -L "$_fd" ] || continue
                    if [ "$(readlink "$_fd" 2>/dev/null)" = "socket:[$_ino]" ]; then
                        _pp=$(awk '{ sub(/^.*\) /, ""); print $2 }' "$_d/stat" 2>/dev/null)
                        if [ "$_pp" = "$_sup" ]; then _master=$_p; break; fi
                    fi
                done
                [ -n "$_master" ] && break
            done
            [ -n "$_master" ] && break
        done
        [ -n "$_master" ] && break
    done
    [ -n "$_sup" ] && kill -0 "$_sup" 2>/dev/null || die "supervisor exited or its argv no longer points at $MODULE/service.sh; check $LOGSTREAM"
    [ -n "$_master" ] || die "supervisor started (pid $_sup) but no LISTEN inode on port $PORTN is owned by its child master — not reporting success"
    echo "supervisor running (pid $_sup) and listening on $PORTN (master pid $_master inode $_ino)"
fi
