#!/bin/bash
# 真实 /proc + 真实 socket 的探针分类测试（不桩核心判定）：
#  - 真实解析 /proc/net/tcp、真实十六进制端口/地址转换、busybox awk
#  - 真实监听/连接（本机 127.0.0.x 临时端口；不碰宿主 sshd/手机）
#  - 反例：端口上存在"旧连接"时不得据此判 proven（只认本次探针集合差）
#  - loopback 监听必须与 owner 的 fd inode 相符，否则不得当证据
# 日志：tests/logs/probe-real-<ts>.log
set -u
T=$(cd "$(dirname "$0")" && pwd); MOD=$(dirname "$T"); LOGDIR="$T/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/probe-real-$(date -u +%Y%m%dT%H%M%SZ).log"; : > "$LOG"
pass=0; fail=0; skip=0
ok(){ pass=$((pass+1)); printf 'PASS  %s\n' "$*" | tee -a "$LOG"; }
no(){ fail=$((fail+1)); printf 'FAIL  %s\n' "$*" | tee -a "$LOG"; }
sk(){ skip=$((skip+1)); printf 'SKIP  %s\n' "$*" | tee -a "$LOG"; }
chk(){ if [ "$2" = "$3" ]; then ok "$1"; else no "$1（got [$3] want [$2]）"; fi; }

command -v python3 >/dev/null 2>&1 || { sk "无 python3，跳过真实 socket 测试"; echo "RESULT: skip"; exit 0; }
command -v busybox >/dev/null 2>&1 || { sk "无 busybox"; echo "RESULT: skip"; exit 0; }

W=$(mktemp -d "${TMPDIR:-/tmp}/osh-probe.XXXXXX")
case "$W" in /tmp/osh-probe.*) : ;; *) echo "refuse: W=$W not under /tmp/osh-probe.*" >&2; exit 1 ;; esac
PIDS=""
owned_by_w(){ # <pid> <w>：归属本沙箱 = cmdline 含 "<w>/" 或 cwd == <w>；pid 0/1/自身跳过
  case "${1:-}" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$1" = "$$" ] && return 1
  [ -d "/proc/$1" ] || return 1
  case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in *"$2/"*) return 0 ;; esac
  [ "$(readlink "/proc/$1/cwd" 2>/dev/null)" = "$2" ] && return 0
  return 1
}
cleanup(){ # 幂等 + 归属确证（登记 pid + /proc 扫 cwd/cmdline；空 W 立即返回）
  local w=${W:-}
  W=
  [ -n "$w" ] || return 0
  for p in ${PIDS:-}; do owned_by_w "$p" "$w" && kill "$p" 2>/dev/null; done
  for d in /proc/[0-9]*; do
    p=${d##*/}
    owned_by_w "$p" "$w" && kill "$p" 2>/dev/null
  done
  case "$w" in /tmp/osh-probe.*) [ -d "$w" ] && rm -rf -- "$w" ;; esac
  PIDS=""
}
trap cleanup EXIT

# 真实函数库（从生产 service.sh 抽取，不桩）
LIB="$W/lib.sh"
{
  echo 'BIN_REAL=/nonexistent/sshd'
  echo 'TCPS=${PM_OSH_PROC_TCP:-/proc/net/tcp}'
  echo 'TCP6S=${PM_OSH_PROC_TCP6:-/proc/net/tcp6}'
  for f in addr_hex loopback_inodes accept_queue est_to_addr listeners exe_of is_master live_masters session_children holds_inode probe_class; do
    sed -n "/^$f() {/,/^}/p" "$MOD/service.sh"
  done
} > "$LIB"
grep -q '^probe_class() {' "$LIB" && ok "已抽取真实函数（含 probe_class/holds_inode/est_to_addr）" || no "函数抽取失败"

# 小服务端：mode=banner|silent|noaccept，监听 addr:port，把 pid 打到 stdout
cat > "$W/srv.py" <<'PY'
import socket, sys, time, os
mode, addr, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((addr, port)); s.listen(16)
print(os.getpid(), flush=True)
held = []
if mode == 'noaccept':
    time.sleep(60); sys.exit(0)
while True:
    c, _ = s.accept()
    if mode == 'banner':
        try: c.sendall(b'SSH-2.0-OpenSSH_9.9\r\n')
        except Exception: pass
    held.append(c)   # keep the connection open (silent) / keep banner conn
    if len(held) > 64:          # 有界：最多 64 条，超出关闭最旧的，避免 fd/内存无限增长
        held.pop(0).close()
PY

BASE_PORT=$((23000 + (RANDOM % 2000)))
start_srv(){ # mode addr port -> echoes pid
  python3 "$W/srv.py" "$1" "$2" "$3" > "$W/srv.$3.pid" 2>"$W/srv.$3.err" &
  local p=$!; echo $p >> "$W/all.pids"; PIDS="$PIDS $p"
  sleep 0.6; head -1 "$W/srv.$3.pid"
}
# 简单连接（持有 N 秒，保持 ESTABLISHED）
cat > "$W/hold.py" <<'PY'
import socket, sys, time
s = socket.socket(); s.connect((sys.argv[1], int(sys.argv[2]))); time.sleep(15)
PY
# 归属：cmdline 含 $W/hold.py 且 cwd==$W（旧版 python3 - 无路径、cwd 在仓内 → cleanup 认领不了）
hold_conn(){ # <addr> <port>
  ( cd "$W" || exit 9; exec python3 "$W/hold.py" "$1" "$2" </dev/null >/dev/null 2>&1 ) &
  p=$!; echo "$p" >> "$W/all.pids"; PIDS="$PIDS $p"
}

rpc(){ # PORT ADDR OWNER -> 运行 probe_class 并打印返回码
  PORT=$1 ADDR=$2 BB=$(command -v busybox) LOG="$W/log" /bin/dash -c "
    . '$LIB'
    probe_class $3; echo \$?" 2>/dev/null | tail -1
}

# ---- T1 十六进制地址/端口转换（真实 awk）----
h=$(/bin/dash -c ". '$LIB'; ADDR=127.0.0.1; addr_hex \"\$ADDR\"")
chk "T1 addr_hex 127.0.0.1" 0100007F "$h"
chk "T1 addr_hex 192.0.2.9" 090200C0 "$(/bin/dash -c ". '$LIB'; addr_hex 192.0.2.9")"
chk "T1 addr_hex 203.0.113.5" 057100CB "$(/bin/dash -c ". '$LIB'; addr_hex 203.0.113.5")"
/bin/dash -c ". '$LIB'; addr_hex not-an-ip" >/dev/null 2>&1; [ $? -ne 0 ] && ok "T1 addr_hex 非法输入失败非零" || no "T1 非法输入未失败"

# ---- T2 真实 LISTEN inode + owner fd 归属 ----
PA=$((BASE_PORT+1)); PID_BAN=$(start_srv banner 127.0.0.2 "$PA")
ino=$(/bin/dash -c ". '$LIB'; PORT=$PA; listeners" | head -1)
[ -n "$ino" ] && ok "T2 listeners 解析真实 LISTEN inode（port $PA ino $ino）" || no "T2 listeners 未找到 inode"
own=$(/bin/dash -c ". '$LIB'; PORT=$PA; holds_inode $PID_BAN $ino && echo yes || echo no")
chk "T2 holds_inode(owner, inode)" yes "$own"
own2=$(/bin/dash -c ". '$LIB'; PORT=$PA; holds_inode 1 $ino && echo yes || echo no")
chk "T2 holds_inode(非 owner) 必须 no" no "$own2"

# ---- T3 banner 模式 → 0 ----
chk "T3 banner 可达（ADDR=127.0.0.2）" 0 "$(rpc "$PA" 127.0.0.2 "$PID_BAN")"

# ---- T4 silent（accept 但不发 banner）→ 1（本次探针新 ESTABLISHED 证据）----
PS=$((BASE_PORT+2)); PID_SIL=$(start_srv silent 127.0.0.2 "$PS")
chk "T4 silent（已 accept 无 banner）→ proven=1" 1 "$(rpc "$PS" 127.0.0.2 "$PID_SIL")"

# ---- T5 noaccept（进 backlog 不 accept）→ 1（队列/元组证据）----
PN=$((BASE_PORT+3)); PID_NA=$(start_srv noaccept 127.0.0.2 "$PN")
chk "T5 noaccept（只排队）→ proven=1" 1 "$(rpc "$PN" 127.0.0.2 "$PID_NA")"

# ---- T6 端口无监听（连接被拒/无新元组）→ 2（unproven，不得替换）----
PC=$((BASE_PORT+4))
chk "T6 无监听 → unproven=2" 2 "$(rpc "$PC" 127.0.0.2 1)"

# ---- T7 反例：端口上已有"旧连接"不得被判 proven ----
PS2=$((BASE_PORT+5)); PID_SIL2=$(start_srv silent 127.0.0.2 "$PS2")
hold_conn 127.0.0.2 "$PS2"; sleep 0.6   # 制造一条旧 ESTABLISHED
t0=$(/bin/dash -c ". '$LIB'; PORT=$PS2; ADDR=127.0.0.2; est_to_addr")
n0=$(printf '%s\n' "$t0" | grep -c . || true)
[ "$n0" -ge 1 ] && ok "T7 旧连接已在 est_to_addr 集合里（$n0 个本地端口）" || no "T7 未观察到旧连接"
t0b=$(/bin/dash -c ". '$LIB'; PORT=$PS2; ADDR=127.0.0.2; est_to_addr")
new_same=$(comm -13 <(printf '%s\n' "$t0" | sort) <(printf '%s\n' "$t0b" | sort) | grep -c . || true)
chk "T7 仅旧连接、无新连接 → 集合差=0（naive '有 ESTABLISHED 即 proven' 会误判）" 0 "$new_same"
hold_conn 127.0.0.2 "$PS2"; sleep 0.5
t1=$(/bin/dash -c ". '$LIB'; PORT=$PS2; ADDR=127.0.0.2; est_to_addr")
new_one=$(comm -13 <(printf '%s\n' "$t0b" | sort) <(printf '%s\n' "$t1" | sort) | grep -c . || true)
chk "T7 新开一条连接 → 集合差=1（只认本次新连接）" 1 "$new_one"

# ---- T8 loopback 监听必须与 owner fd inode 相符 ----
PL=$((BASE_PORT+6)); PID_LO=$(start_srv banner 127.0.0.1 "$PL")
chk "T8 loopback banner 且 owner 持 inode → 0" 0 "$(rpc "$PL" 127.0.0.3 "$PID_LO")"
# owner 换成不持 inode 的进程（pid 1）：loopback 监听不得作为证据；ADDR=127.0.0.3 无监听 → 2
chk "T8 loopback 监听不属于 owner → 不用该判据（unproven=2）" 2 "$(rpc "$PL" 127.0.0.3 1)"

# ---- T9 busybox awk 兼容（用 busybox awk 顶替 awk 复跑 T2/T4）----
mkdir -p "$W/bbbin"; printf '#!/bin/sh\nexec %s awk "$@"\n' "$(command -v busybox)" > "$W/bbbin/awk"; chmod 700 "$W/bbbin/awk"
ino2=$(PATH="$W/bbbin:$PATH" /bin/dash -c ". '$LIB'; PORT=$PA; listeners" | head -1)
chk "T9 busybox awk：listeners 结果一致" "$ino" "$ino2"
c4=$(PATH="$W/bbbin:$PATH" PORT="$PS" ADDR=127.0.0.2 BB="$(command -v busybox)" LOG="$W/log" /bin/dash -c ". '$LIB'; probe_class $PID_SIL; echo \$?" 2>/dev/null | tail -1)
chk "T9 busybox awk：silent 仍判 proven=1" 1 "$c4"

# ---- T10 /proc 解析失败 → 失败关闭（返回 2）----
bad=$(/bin/dash -c ". '$LIB'; PORT=notaport; ADDR=127.0.0.2; probe_class 1; echo \$?" 2>/dev/null | tail -1)
[ "$bad" = 2 ] && ok "T10 端口非法/解析失败 → unproven=2（失败关闭）" || no "T10 失败关闭失效（$bad）"

echo "RESULT: pass=$pass fail=$fail skip=$skip" | tee -a "$LOG"
[ $fail -eq 0 ]
