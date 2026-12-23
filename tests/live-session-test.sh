#!/bin/bash
# 隔离的真实 sshd 实验（只在本机 /tmp 用独立端口起一台自己的 sshd；不碰宿主生产 sshd/手机）：
# 建立一条 SSH 会话后，只杀这台临时 sshd 的 **master**，验证会话进程仍存活（活会话保护）。
# 用法：bash tests/live-session-test.sh
set -u
T=$(cd "$(dirname "$0")" && pwd); LOGDIR="$T/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/live-session-$(date -u +%Y%m%dT%H%M%SZ).log"; : > "$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }
pass=0; fail=0; skip=0
ok(){ pass=$((pass+1)); say "PASS  $*"; }
no(){ fail=$((fail+1)); say "FAIL  $*"; }
sk(){ skip=$((skip+1)); say "SKIP  $*"; }

SSHD=/usr/sbin/sshd; SSH=/usr/bin/ssh; KEYGEN=/usr/bin/ssh-keygen
[ -x "$SSHD" ] && [ -x "$SSH" ] && [ -x "$KEYGEN" ] || { sk "本机缺 sshd/ssh/ssh-keygen"; say "RESULT: skip"; exit 0; }
[ -r /root/.ssh/id_ed25519 ] || { sk "本机无 /root/.ssh/id_ed25519（凭据不复制/不下载）"; say "RESULT: skip"; exit 0; }
[ -d /run/sshd ] || mkdir -p /run/sshd 2>/dev/null || true

W=$(mktemp -d /tmp/osh-live.XXXXXX)
case "$W" in /tmp/osh-live.*) : ;; *) echo "refuse: W=$W not under /tmp/osh-live.*" >&2; exit 1 ;; esac
trap 'cleanup' EXIT
owned_by_w(){ # <pid> <w>：归属本沙箱 = cmdline 含 "<w>/" 或 cwd == <w>；pid 0/1/自身跳过
  case "${1:-}" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$1" = "$$" ] && return 1
  [ -d "/proc/$1" ] || return 1
  case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in *"$2/"*) return 0 ;; esac
  [ "$(readlink "/proc/$1/cwd" 2>/dev/null)" = "$2" ] && return 0
  return 1
}
cleanup(){ # 幂等 + 归属确证（按 cmdline 含 "$w/sshd.conf" 或 cwd == $w；不按 pidfile 盲杀）
  local w=${W:-} p d
  W=
  [ -n "$w" ] || return 0
  for p in "${CLIENT:-}" "${MASTER:-}"; do owned_by_w "$p" "$w" && kill -9 "$p" 2>/dev/null; done
  if [ -f "$w/sshd.pid" ]; then
    p=$(cat "$w/sshd.pid" 2>/dev/null || true)
    owned_by_w "$p" "$w" && kill -9 "$p" 2>/dev/null
  fi
  # 登记的会话子进程：starttime 未变 + cmdline 是 sshd 才杀（本测试临时 sshd 的产物）
  for ent in ${KIDS_REG:-}; do
    p=${ent%%:*}; st=${ent##*:}
    [ -d "/proc/$p" ] || continue
    [ "$(awk '{print $22}' "/proc/$p/stat" 2>/dev/null)" = "$st" ] || continue
    case "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in *sshd*) kill -9 "$p" 2>/dev/null ;; esac
  done
  KIDS_REG=
  for d in /proc/[0-9]*; do
    p=${d##*/}
    owned_by_w "$p" "$w" && kill -9 "$p" 2>/dev/null
  done
  case "$w" in /tmp/osh-live.*) [ -d "$w" ] && rm -rf -- "$w" ;; esac
  CLIENT=; MASTER=
}
PORT=$((22000 + (RANDOM % 1000)))
$KEYGEN -q -t ed25519 -N '' -f "$W/hostkey" >/dev/null 2>&1 || { sk "hostkey 生成失败"; say "RESULT: skip"; exit 0; }
cp /root/.ssh/id_ed25519.pub "$W/authorized_keys" 2>/dev/null; chmod 600 "$W/authorized_keys"
cat > "$W/sshd.conf" <<EOF
Port $PORT
ListenAddress 127.0.0.1
AddressFamily inet
HostKey $W/hostkey
PidFile $W/sshd.pid
AuthorizedKeysFile $W/authorized_keys
PermitRootLogin yes
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowUsers $(id -un)
UseDNS no
LoginGraceTime 10
MaxStartups 3:30:10
Subsystem sftp internal-sftp
EOF
"$SSHD" -f "$W/sshd.conf" -E "$W/sshd.log" 2>>"$LOG" || { sk "sshd 起不来（见日志）"; say "RESULT: skip"; exit 0; }
sleep 1
[ -f "$W/sshd.pid" ] || { sk "sshd 未写 pidfile"; say "RESULT: skip"; exit 0; }
MASTER=$(cat "$W/sshd.pid")
say "temp sshd master=$MASTER port=$PORT (独立实例，与宿主 sshd 无关)"
# 确认 master 的 cmdline 指向我们的临时配置，避免误杀
case "$(tr '\0' ' ' < "/proc/$MASTER/cmdline" 2>/dev/null)" in
  *"$W/sshd.conf"*) ok "master 身份核对（cmdline 含临时配置）" ;;
  *) no "master cmdline 不含临时配置，放弃"; say "RESULT: fail"; exit 1 ;;
esac

# 建立一条会话
"$SSH" -p "$PORT" -i /root/.ssh/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile="$W/known_hosts" -o ConnectTimeout=8 "127.0.0.1@$(id -un)" true >/dev/null 2>&1 || true
if [ -n "${SUDO_USER:-}" ]; then :; fi
"$SSH" -p "$PORT" -i /root/.ssh/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile="$W/known_hosts" -o ConnectTimeout=8 "$(id -un)@127.0.0.1" "sleep 30" >/dev/null 2>&1 &
CLIENT=$!
KIDS_REG=""
sleep 3

# 会话进程（master 的子进程）
kids=$(ps -eo pid,ppid | awk -v m="$MASTER" '$2==m {print $1}')
for k in $kids; do
  st=$(awk '{print $22}' "/proc/$k/stat" 2>/dev/null)
  case "$st" in ''|*[!0-9]*) continue ;; esac
  KIDS_REG="$KIDS_REG $k:$st"
done
say "session children of master: ${kids:-none}"
[ -n "$kids" ] && ok "已建立会话子进程（$(echo $kids | tr '\n' ' ')）" || no "未看到会话子进程"

# 只杀 master（与 service.sh 的 stop_pid 语义一致：TERM 单 pid）；发信号前再确证归属（cmdline 含 $W/sshd.conf）
if owned_by_w "${MASTER:-}" "$W"; then kill -TERM "$MASTER" 2>/dev/null; else no "master 归属校验失败（cmdline 不含 $W/sshd.conf），拒绝发信号"; fi
sleep 2
alive=0
for k in $kids; do kill -0 "$k" 2>/dev/null && alive=$((alive+1)); done
[ "$alive" -ge 1 ] && ok "master 被杀后，会话子进程存活（$alive 个）" || no "会话子进程随 master 一起消失"
kill -0 "$CLIENT" 2>/dev/null && ok "ssh 客户端仍存活（连接未断）" || no "ssh 客户端已退出（会话被中断）"

# 新连接（master 已死）应失败：证明被杀的确实是 listeners 而非会话
if "$SSH" -p "$PORT" -i /root/.ssh/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=no \
     -o UserKnownHostsFile="$W/known_hosts" -o ConnectTimeout=4 "$(id -un)@127.0.0.1" true >/dev/null 2>&1; then
  no "master 已杀但仍能新建连接（异常）"
else ok "master 已杀：新连接失败（说明监听确实关闭，会话由独立进程承载）"; fi

say "限制说明：宿主 OpenSSH 的会话进程是 master 的 fork（Debian 无 sshd-session 独立二进制），"
say "与手机 OpenSSH 9.x（sshd-session 独立二进制）在进程命名上不同；本实验证明的是"
say "「只杀 master pid 不影响已建立的会话进程/连接」这一语义。"
say "RESULT: pass=$pass fail=$fail skip=$skip"
exit $((fail > 0))
