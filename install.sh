#!/system/bin/sh
# Install or update the phone_openssh supervisor. Idempotent.
# Usage: install.sh [--addr ADDR] [--port PORT] [--module DIR] [--start]
set -eu

ADDR=
PORT=2222
ROOT=/data/adb/phone-services/ssh
MODULE=/data/adb/modules/phone_openssh
CONF=/data/adb/phone_openssh.conf
START=0
SRC_DIR=$(cd "$(dirname "$0")" && pwd)
BB=/data/adb/magisk/busybox

while [ $# -gt 0 ]; do
    case "$1" in
        --addr)
            [ $# -ge 2 ] || { echo "--addr needs a value" >&2; exit 2; }
            ADDR=$2; shift 2 ;;
        --port)
            [ $# -ge 2 ] || { echo "--port needs a value" >&2; exit 2; }
            PORT=$2; shift 2 ;;
        --root)
            [ $# -ge 2 ] || { echo "--root needs a value" >&2; exit 2; }
            ROOT=$2; shift 2 ;;
        --module)
            [ $# -ge 2 ] || { echo "--module needs a value" >&2; exit 2; }
            MODULE=$2; shift 2 ;;
        --start) START=1; shift ;;
        -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

[ -x "$BB" ] || { echo "busybox not found: $BB" >&2; exit 1; }
"$BB" sh -n "$SRC_DIR/service.sh" || { echo "syntax check failed" >&2; exit 1; }
[ -x "$SRC_DIR/rollback.sh" ] || chmod 755 "$SRC_DIR/rollback.sh" 2>/dev/null || true

if [ -z "$ADDR" ]; then
    echo "missing --addr (tailnet address the sshd should listen on)" >&2
    exit 2
fi

if [ ! -f "$MODULE/service.sh" ]; then
    echo "module not found: $MODULE/service.sh" >&2
    exit 1
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
backup="$MODULE/service.sh.bak-$stamp"
cp -p "$MODULE/service.sh" "$backup"
chmod 600 "$backup"
echo "backup: $backup"
echo "backup_sha256: $(sha256sum "$backup" | cut -d' ' -f1)"

# Config is generated, never shipped with real values.
umask 077
cat > "$CONF" <<EOF
PM_OSH_ROOT=$ROOT
PM_OSH_ADDR=$ADDR
PM_OSH_PORT=$PORT
PM_OSH_LOG=/data/adb/phone_openssh.log
PM_OSH_LOCK=/data/adb/phone_openssh.lock
PM_OSH_START_GRACE=2
PM_OSH_OWNER_BAD_LIMIT=20
PM_OSH_MAX_LOG_BYTES=1048576
EOF
chmod 600 "$CONF"
echo "config: $CONF"

tmp="$MODULE/.service.sh.new.$$"
cp "$SRC_DIR/service.sh" "$tmp"
chmod 755 "$tmp"
mv -f "$tmp" "$MODULE/service.sh"
echo "installed: $MODULE/service.sh"
echo "installed_sha256: $(sha256sum "$MODULE/service.sh" | cut -d' ' -f1)"

if [ "$START" = 1 ]; then
    # Magisk only runs module service.sh at boot; start now without touching
    # the running sshd master.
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
