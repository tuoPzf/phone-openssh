#!/system/bin/sh
# Roll the phone_openssh directory module back to the newest complete backup.
# Restores every file recorded in the backup's BACKUP.sha256, atomically, then
# re-verifies. Falls back to the legacy single-file convention
# (service.sh.bak-<stamp>) when no .backup-* directory exists.
# It never signals any process; --start only launches a new supervisor.
#
# Usage: rollback.sh [--module DIR] [--from BACKUP_DIR] [--start]
set -eu

MODULE=/data/adb/modules/phone_openssh
CONF=${PM_OSH_CONF_FILE:-/data/adb/phone_openssh.conf}
BACKUP=
PORT=${PM_OSH_PORT:-2222}
START=0
START_WAIT=${PM_OSH_START_WAIT:-10}
PKG_FILES='module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh'
BB=${PM_OSH_BB:-/data/adb/magisk/busybox}
SHASUM="sha256sum"
command -v sha256sum >/dev/null 2>&1 || { SHASUM="$BB sha256sum"; }

die() { echo "rollback: $*" >&2; exit 1; }

# 与 install.sh 相同的白名单：只允许 ./<8 个包文件之一>，拒绝绝对路径、..、子目录、其它文件。
whitelist_name() { # NAME（接受裸名或 ./裸名；拒绝绝对路径、..、子目录、其它文件）
    case "$1" in
        ./*) _r=${1#./} ;;
        /*) echo "rollback: backup entry is absolute: $1" >&2; return 1 ;;
        */*) echo "rollback: backup entry has a subdirectory: $1" >&2; return 1 ;;
        *) _r=$1 ;;
    esac
    case "$_r" in
        *..*) echo "rollback: backup entry contains ..: $1" >&2; return 1 ;;
        */*)  echo "rollback: backup entry has a subdirectory: $1" >&2; return 1 ;;
        ''|*[!A-Za-z0-9._-]*) echo "rollback: backup entry has unsafe characters: $1" >&2; return 1 ;;
    esac
    case " $PKG_FILES " in
        *" $_r "*) printf '%s' "$_r"; return 0 ;;
        *) echo "rollback: backup entry is not one of the 8 package files: $_r" >&2; return 1 ;;
    esac
}

while [ $# -gt 0 ]; do
    case "$1" in
        --module) [ $# -ge 2 ] || die "--module needs a value"; MODULE=$2; shift 2 ;;
        --from) [ $# -ge 2 ] || die "--from needs a value"; BACKUP=$2; shift 2 ;;
        --start) START=1; shift ;;
        -h|--help) sed -n '1,9p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -d "$MODULE" ] || die "module directory not found: $MODULE"

# 1) pick the backup: explicit, newest full backup directory, or legacy file.
if [ -n "$BACKUP" ]; then
    [ -d "$BACKUP" ] || die "--from is not a directory: $BACKUP"
elif [ -d "$MODULE" ] && ls -1d "$MODULE"/.backup-* >/dev/null 2>&1; then
    BACKUP=$(ls -1dt "$MODULE"/.backup-* | head -1)
fi

if [ -n "$BACKUP" ] && [ -f "$BACKUP/BACKUP.sha256" ]; then
    # full-file rollback
    # 先做白名单（拒绝越权/畸形条目），再做哈希校验：两者都过才允许恢复。
    files=
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; esac
        _n=$(printf '%s' "$line" | awk '{print $2}')
        _h=$(printf '%s' "$line" | awk '{print $1}')
        [ -n "$_n" ] && [ -n "$_h" ] || die "malformed backup manifest line"
        _ok=$(whitelist_name "$_n") || die "backup manifest rejected (whitelist): $_n"
        files="$files $_ok"
    done < "$BACKUP/BACKUP.sha256"
    [ -n "$files" ] || die "backup manifest is empty: $BACKUP/BACKUP.sha256"
    ( cd "$BACKUP" && $SHASUM -c BACKUP.sha256 ) >/dev/null 2>&1 ||
        die "backup verification failed: $BACKUP/BACKUP.sha256"
    for f in $files; do
        [ -f "$BACKUP/$f" ] || die "backup file missing: $f"
        tmp="$MODULE/.$f.restore.$$"
        cp -p "$BACKUP/$f" "$tmp"
        mv -f "$tmp" "$MODULE/$f"
    done
    for f in $files; do
        want=$(awk -v f="$f" '$2==f || $2=="./"f {print $1; exit}' "$BACKUP/BACKUP.sha256")
        got=$($SHASUM "$MODULE/$f" | cut -d' ' -f1)
        [ -n "$want" ] && [ "$want" = "$got" ] || die "restored file hash mismatch: $f"
    done
    # 事务完整性：删除本次安装"新增"的文件；恢复/删除被改写的 conf。
    if [ -f "$BACKUP/ADDED" ]; then
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            _ok=$(whitelist_name "$f") || die "ADDED entry rejected (whitelist): $f"
            rm -f "$MODULE/$_ok"
            echo "removed added file: $f"
        done < "$BACKUP/ADDED"
    fi
    if [ -f "$BACKUP/CONF.absent" ]; then
        rm -f "$CONF"; echo "removed config that the install created: $CONF"
    elif [ -f "$BACKUP/CONF.bak" ]; then
        cp -p "$BACKUP/CONF.bak" "$CONF.rb.$$"; mv -f "$CONF.rb.$$" "$CONF"; chmod 600 "$CONF"
        echo "restored config: $CONF"
    fi
    echo "restored: $(echo $files | tr ' ' '\n' | wc -l) files from $BACKUP"
    echo "restored_service_sha256: $($SHASUM "$MODULE/service.sh" | cut -d' ' -f1)"
else
    # legacy single-file backup (service.sh.bak-*)
    leg=$(ls -1t "$MODULE"/service.sh.bak-* 2>/dev/null | head -1 || true)
    [ -n "$leg" ] || die "no backup found in $MODULE (.backup-* or service.sh.bak-*)"
    want=$($SHASUM "$leg" | cut -d' ' -f1)
    [ -s "$leg" ] || die "legacy backup is empty: $leg"
    tmp="$MODULE/.service.sh.restore.$$"
    cp -p "$leg" "$tmp"
    chmod 755 "$tmp"
    mv -f "$tmp" "$MODULE/service.sh"
    got=$($SHASUM "$MODULE/service.sh" | cut -d' ' -f1)
    [ "$got" = "$want" ] || die "legacy restore hash mismatch"
    echo "restored: service.sh from $leg (legacy single-file backup)"
    echo "restored_service_sha256: $got"
fi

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
