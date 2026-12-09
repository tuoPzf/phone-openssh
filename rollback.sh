#!/system/bin/sh
# Restore the previous phone_openssh supervisor from the newest backup.
# Usage: rollback.sh [--module DIR] [--start]
set -eu

MODULE=/data/adb/modules/phone_openssh
START=0

while [ $# -gt 0 ]; do
    case "$1" in
        --module)
            [ $# -ge 2 ] || { echo "--module needs a value" >&2; exit 2; }
            MODULE=$2; shift 2 ;;
        --start) START=1; shift ;;
        -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

backup=$(ls -1t "$MODULE"/service.sh.bak-* 2>/dev/null | head -1)
[ -n "$backup" ] || { echo "no backup found in $MODULE" >&2; exit 1; }

tmp="$MODULE/.service.sh.rollback.$$"
cp "$backup" "$tmp"
chmod 755 "$tmp"
mv -f "$tmp" "$MODULE/service.sh"
echo "restored: $MODULE/service.sh from $backup"
echo "restored_sha256: $(sha256sum "$MODULE/service.sh" | cut -d' ' -f1)"

if [ "$START" = 1 ]; then
    BB=/data/adb/magisk/busybox
    nohup setsid "$BB" sh "$MODULE/service.sh" </dev/null >>/data/adb/phone_openssh.log 2>&1 &
    pid=$!
    sleep 2
    if kill -0 "$pid" 2>/dev/null; then
        echo "supervisor running (pid $pid)"
    else
        echo "supervisor exited immediately; check /data/adb/phone_openssh.log" >&2
        exit 1
    fi
fi
