#!/bin/bash
# 第三轮 BLOCK 覆盖：
#  (1) rollback 对 BACKUP.sha256 / ADDED 的白名单反例（绝对路径、..、子目录、非 8 包文件、畸形行）
#  (2) listeners()/awk/读 /proc 失败必须非零且主循环 continue（不得误判 no-listener 后动 master）
#  (3) install/rollback 的 --start 共用验证：锁占用、未监听、错误 argv、正常用例（真实 LISTEN 归属）
# 全部在本机沙箱（/tmp），不触 /data/adb、不碰手机与宿主 sshd。日志 tests/logs/failpaths-*.log
set -u
T=$(cd "$(dirname "$0")" && pwd); MOD=$(dirname "$T"); LOGDIR="$T/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/failpaths-$(date -u +%Y%m%dT%H%M%SZ).log"; : > "$LOG"
pass=0; fail=0; skip=0
ok(){ pass=$((pass+1)); printf 'PASS  %s\n' "$*" | tee -a "$LOG"; }
no(){ fail=$((fail+1)); printf 'FAIL  %s\n' "$*" | tee -a "$LOG"; }
sk(){ skip=$((skip+1)); printf 'SKIP  %s\n' "$*" | tee -a "$LOG"; }
chk(){ if [ "$2" = "$3" ]; then ok "$1"; else no "$1（got [$3] want [$2]）"; fi; }

command -v busybox >/dev/null 2>&1 || { sk "无 busybox"; echo "RESULT: skip"; exit 0; }
command -v gcc >/dev/null 2>&1 || { sk "无 gcc（normal start 用例需要）"; }
W=$(mktemp -d "${TMPDIR:-/tmp}/osh-fp.XXXXXX")
case "$W" in /tmp/osh-fp.*) : ;; *) echo "refuse: W=$W not under /tmp/osh-fp.*" >&2; exit 1 ;; esac
SUPS=; MASTERS=
owned_by_w(){ # <pid> <w>：归属本沙箱 = cmdline 含 "<w>/" 或 cwd == <w>；pid 0/1/自身跳过
  case "${1:-}" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$1" = "$$" ] && return 1
  [ -d "/proc/$1" ] || return 1
  case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in *"$2/"*) return 0 ;; esac
  [ "$(readlink "/proc/$1/cwd" 2>/dev/null)" = "$2" ] && return 0
  return 1
}
kill_owned(){ # <w> <pid...>：只杀归属本沙箱的登记 pid（空列表安全）
  local w=$1; shift
  [ -n "$w" ] || return 0
  for p in "$@"; do owned_by_w "$p" "$w" && kill -9 "$p" 2>/dev/null; done
}
sweep_owned(){ # <w>：扫 /proc，仅杀归属本沙箱的进程（绝不用 pgrep 通用名，绝不空匹配）
  local w=$1 d p
  [ -n "$w" ] || return 0
  for d in /proc/[0-9]*; do
    p=${d##*/}
    owned_by_w "$p" "$w" && kill -9 "$p" 2>/dev/null
  done
}
cleanup(){ # 幂等：先取 w 再清空 W，为空立即返回
  local w=${W:-}
  W=
  [ -n "$w" ] || return 0
  kill_owned "$w" ${SUPS:-} ${MASTERS:-}
  sweep_owned "$w"
  case "$w" in /tmp/osh-fp.*) [ -d "$w" ] && rm -rf -- "$w" ;; esac
  SUPS=; MASTERS=
}
trap cleanup EXIT
BB=$(command -v busybox)

# 共享 busybox 包装：本机 busybox 缺 flock/nohup/setsid 时补齐（设备 busybox 自带这些 applet）
BBW="$W/bbwrap"
cat > "$BBW" <<EOF
#!/bin/sh
app=\${1:-}
case "\$app" in
  --list) $BB --list 2>/dev/null | tr ' ' '\n' | cat; echo flock; echo nohup; echo setsid; exit 0 ;;
  flock) shift; exec flock "\$@" ;;
  setsid) shift; exec setsid "\$@" ;;
  nohup) shift; exec nohup "\$@" ;;
  timeout) n=\$2; shift 2; exec "\$@" ;;
  *) exec $BB "\$@" ;;
esac
EOF
chmod 700 "$BBW"
# --list 需要按空格分隔；上面用换行输出会被 tr ' ' 影响，这里改成单行
cat > "$BBW" <<EOF
#!/bin/sh
app=\${1:-}
case "\$app" in
  --list) echo "flock nc timeout nohup setsid awk sed grep tr wc tail mv rm cat kill sleep date readlink sha256sum"; exit 0 ;;
  flock) shift; exec flock "\$@" ;;
  setsid) shift; exec setsid "\$@" ;;
  nohup) shift; exec nohup "\$@" ;;
  timeout) n=\$2; shift 2; exec "\$@" ;;
  *) exec $BB "\$@" ;;
esac
EOF
chmod 700 "$BBW"
mkdir -p "$W/stubs"
printf '#!/bin/sh\necho "    inet 127.0.0.1/32 scope global lo"\n' > "$W/stubs/ip"
printf '#!/bin/sh\necho 1\n' > "$W/stubs/getprop"
chmod 700 "$W/stubs/ip" "$W/stubs/getprop"

# ---------- (1) rollback 白名单反例 ----------
mkmod(){ M=$1; mkdir -p "$M"
  printf 'NEW-SERVICE\n' > "$M/service.sh"; chmod 755 "$M/service.sh"
  printf 'id=phone_openssh\nversion=3.1.0\n' > "$M/module.prop"
  printf 'NEW\n' > "$M/sshd_config"
  BK="$M/.backup-20261223T000000Z"; mkdir -p "$BK"
  printf 'OLD-SERVICE\n' > "$BK/service.sh"; ( cd "$BK" && sha256sum service.sh > BACKUP.sha256 )
  : > "$BK/ADDED"; }
# 供 N 系列使用：模块自带一个合法备份（裸名条目）
mkbak(){ M=$1; B=$M/.backup-test; mkdir -p "$B"; cp -p "$M/service.sh" "$B/service.sh"
  ( cd "$B" && sha256sum service.sh > BACKUP.sha256 ); : > "$B/ADDED"; }
try_rb(){ PM_OSH_BB="$BBW" sh "$MOD/rollback.sh" --module "$1" > "$W/rb.out" 2>&1; echo $?; }
M=$W/r1; mkmod "$M"
printf '0000000000000000000000000000000000000000000000000000000000000000  /etc/passwd\n' >> "$M"/.backup-*/BACKUP.sha256
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -q 'absolute' "$W/rb.out" && ok "R1 rollback 拒绝绝对路径条目" || no "R1 rc=$rc $(tail -1 "$W/rb.out")"
M=$W/r2; mkmod "$M"
printf '0000000000000000000000000000000000000000000000000000000000000000  ./../evil\n' >> "$M"/.backup-*/BACKUP.sha256
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -q 'contains \.\.' "$W/rb.out" && ok "R2 rollback 拒绝 .. 条目" || no "R2 rc=$rc"
M=$W/r3; mkmod "$M"
printf '0000000000000000000000000000000000000000000000000000000000000000  ./tests/x.sh\n' >> "$M"/.backup-*/BACKUP.sha256
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -qE 'subdirectory|not one of the 8' "$W/rb.out" && ok "R3 rollback 拒绝子目录条目" || no "R3 rc=$rc"
M=$W/r4; mkmod "$M"
printf '0000000000000000000000000000000000000000000000000000000000000000  ./extra.sh\n' >> "$M"/.backup-*/BACKUP.sha256
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -q 'not one of the 8 package files' "$W/rb.out" && ok "R4 rollback 拒绝非 8 包文件条目" || no "R4 rc=$rc"
M=$W/r5; mkmod "$M"
printf 'malformedline\n' >> "$M"/.backup-*/BACKUP.sha256
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -qE 'malformed|whitelist|rejected' "$W/rb.out" && ok "R5 rollback 拒绝畸形清单行" || no "R5 rc=$rc"
M=$W/r6; mkmod "$M"
echo "../evil" >> "$M"/.backup-*/ADDED
rc=$(try_rb "$M"); [ "$rc" -ne 0 ] && grep -q 'ADDED entry rejected' "$W/rb.out" && ok "R6 rollback 拒绝 ADDED 里的 .. 条目" || no "R6 rc=$rc"

# ---------- (2) listeners/awk/proc 失败 → 非零 + 主循环 continue（不杀 master） ----------
LIB="$W/lib.sh"
{
  echo 'BIN_REAL=/nonexistent/sshd'
  for f in addr_hex loopback_inodes accept_queue est_to_addr listeners exe_of is_master live_masters session_children holds_inode probe_class; do
    sed -n "/^$f() {/,/^}/p" "$MOD/service.sh"
  done
} > "$LIB"
# unit: 不可读 /proc
v=$(/bin/dash -c ". '$LIB'; PORT=2222; TCPS=$W/nope.net.tcp; TCP6S=$W/nope.net.tcp6; listeners >/dev/null; echo \$?")
[ "$v" != 0 ] && ok "R7 listeners：/proc 表不可读 → 非零（$v）" || no "R7 不可读仍返回 0"
# unit: 能读但为空（合法无监听）→ 0
: > "$W/empty.tcp"
v=$(/bin/dash -c ". '$LIB'; PORT=2222; TCPS=$W/empty.tcp; TCP6S=$W/empty2.tcp; listeners; echo rc=\$?")
printf '%s' "$v" | grep -q 'rc=0' && ok "R8 listeners：可读但无监听 → rc=0（合法 no-listener）" || no "R8 空表应 rc=0：$v"
# unit: awk 失败 → 非零
mkdir -p "$W/badawk"; printf '#!/bin/sh\nexit 2\n' > "$W/badawk/awk"; chmod 700 "$W/badawk/awk"
v=$(PATH="$W/badawk:$PATH" /bin/dash -c ". '$LIB'; PORT=2222; TCPS=/proc/net/tcp; TCP6S=/proc/net/tcp6; listeners >/dev/null; echo \$?")
[ "$v" != 0 ] && ok "R9 listeners：awk 失败 → 非零（$v）" || no "R9 awk 失败仍返回 0"
# 主循环：listeners 失败 → 记 listeners-unreadable 且不杀 master（用 mk-test-copy 后恢复真实 listeners）
python3 "$T/mk-test-copy.py" "$MOD/service.sh" "$W/svc.sh" || exit 1
python3 - "$MOD/service.sh" "$W/svc.sh" <<'PY'
import sys,pathlib
src=pathlib.Path(sys.argv[1]).read_text(); dst=pathlib.Path(sys.argv[2]); t=dst.read_text()
def fn(text,name):
    lines=text.splitlines(keepends=True); s=next(i for i,l in enumerate(lines) if l.startswith(name+'() {'))
    e=next(j for j in range(s+1,len(lines)) if lines[j].rstrip()=='}')
    return ''.join(lines[s:e+1])
real=fn(src,'listeners')
# 替换桩 listeners（原桩为单行）
out=[]
for l in t.splitlines(keepends=True):
    if l.startswith('listeners() {'): out.append(real)
    else: out.append(l)
dst.write_text(''.join(out))
PY
S="$W/loop"; mkdir -p "$S/ssh/bin"; printf '#!/bin/sh\nexit 0\n' > "$S/ssh/bin/sshd"; chmod 700 "$S/ssh/bin/sshd"; : > "$S/ssh/sshd_config"
: > "$S/sleeps"; : > "$S/probes"; : > "$S/events"; echo 111 > "$S/inodes"; echo 4242 > "$S/masters"; echo 4242 > "$S/held"
echo 0 > "$S/acceptq"; echo 0 > "$S/est"; echo 0 > "$S/sess_n"; echo 0 > "$S/mcalls"; echo 1000 > "$S/clock"; echo 1 > "$S/sched"
echo 1 > "$S/have_ip"; echo 1 > "$S/boot"
printf 'PM_OSH_ROOT=%s/ssh\nPM_OSH_ADDR=127.0.0.1\nPM_OSH_PORT=2222\nPM_OSH_LOG=%s/phone_openssh.log\nPM_OSH_LOCK=%s/lock\nPM_OSH_START_GRACE=2\nPM_OSH_OWNER_BAD_LIMIT=3\nPM_OSH_MAX_LOG_BYTES=1048576\n' "$S" "$S" "$S" > "$S/conf"; chmod 600 "$S/conf"
PATH="$W/stubs:$T:$PATH" STUB_SLEEPS="$S/sleeps" STUB_PROBES="$S/probes" STUB_EVENTS="$S/events" STUB_INODES="$S/inodes" \
  STUB_MASTERS="$S/masters" STUB_HELD="$S/held" STUB_SCHED="$S/sched" STUB_ACCEPTQ="$S/acceptq" STUB_EST="$S/est" \
  STUB_HAVE_IP="$S/have_ip" STUB_BOOT="$S/boot" \
  STUB_SESS_N="$S/sess_n" STUB_MCALLS="$S/mcalls" STUB_CLOCK="$S/clock" STUB_MAX_ITER=3 PM_OSH_BB="$T/stubbb" \
  PM_OSH_CONF="$S/conf" PM_OSH_SH=busybox PM_OSH_PROC_TCP="$W/nope.net.tcp" PM_OSH_PROC_TCP6="$W/nope.net.tcp6" \
  /bin/dash "$W/svc.sh" > "$S/out.txt" 2>&1
grep -q 'listeners-unreadable' "$S/phone_openssh.log" && ok "R10 主循环：listeners 失败 → 记 listeners-unreadable" || no "R10 日志缺 listeners-unreadable：$(cat "$S/phone_openssh.log" | head -3)"
chk "R10 listeners 失败时 0 次 STOP（不动 master）" 0 "$(grep -c '^STOP' "$S/events")"
grep -q ' no-listener$' "$S/phone_openssh.log" && no "R10 被误判成 no-listener" || ok "R10 未被误判为 no-listener（不会触发启动/替换）"
chk "R10 失败分支节拍 10" 10 "$(head -1 "$S/sleeps")"

# ---------- (3) --start 共用验证 ----------
# 迷你 sshd（真实 LISTEN，可被 is_master 识别：exe 即 $BIN，argv 含 " -f "）
if command -v gcc >/dev/null 2>&1; then
  cat > "$W/mini.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
int main(int argc,char**argv){
  char cfg[256]=""; int port=0; char addr[64]="127.0.0.1";
  for(int i=1;i<argc;i++) if(!strcmp(argv[i],"-f")&&i+1<argc){ strncpy(cfg,argv[i+1],255); }
  if(!cfg[0]) return 2;
  FILE*f=fopen(cfg,"r"); if(!f) return 3; char line[256];
  while(fgets(line,sizeof line,f)){
    if(!strncmp(line,"Port ",5)) port=atoi(line+5);
    else if(!strncmp(line,"ListenAddress ",14)) sscanf(line+14,"%63s",addr);
  }
  fclose(f); if(port<=0) return 4;
  int s=socket(AF_INET,SOCK_STREAM,0); int one=1; setsockopt(s,SOL_SOCKET,SO_REUSEADDR,&one,sizeof one);
  struct sockaddr_in a; memset(&a,0,sizeof a); a.sin_family=AF_INET; a.sin_port=htons(port);
  inet_pton(AF_INET,addr,&a.sin_addr);
  if(bind(s,(struct sockaddr*)&a,sizeof a)) return 5;
  listen(s,16);
  for(;;){ int c=accept(s,0,0); if(c<0) continue; write(c,"SSH-2.0-mini\r\n",14); close(c); }
}
EOF
  gcc -O0 -o "$W/mini_sshd" "$W/mini.c" 2>>"$LOG" && ok "已编译迷你 sshd（真实 LISTEN，用于 start 验证）" || no "mini_sshd 编译失败"
  MP=$((25000 + (RANDOM % 500)))
  smod(){ M=$1; mkdir -p "$M/ssh/bin"; cp "$W/mini_sshd" "$M/ssh/bin/sshd"; chmod 755 "$M/ssh/bin/sshd"
    printf 'Port %s\nListenAddress 127.0.0.1\n' "$MP" > "$M/ssh/sshd_config"
    printf 'id=phone_openssh\nversion=1.0\n' > "$M/module.prop"; printf 'OLD\n' > "$M/sshd_config"
    cp "$MOD/service.sh" "$M/service.sh"; chmod 755 "$M/service.sh"
    mkbak "$M"
    C=$M/conf; printf 'PM_OSH_ROOT=%s/ssh\nPM_OSH_ADDR=127.0.0.1\nPM_OSH_PORT=%s\nPM_OSH_LOG=%s/sup.log\nPM_OSH_LOCK=%s/lock\nPM_OSH_START_GRACE=2\nPM_OSH_OWNER_BAD_LIMIT=3\nPM_OSH_MAX_LOG_BYTES=1048576\n' "$M" "$MP" "$M" "$M" > "$C"; chmod 600 "$C"; }
  mkpkg(){ D=$1; mkdir -p "$D"; for f in module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh; do cp "$MOD/$f" "$D/$f"; done
    ( cd "$D" && sha256sum ./module.prop ./service.sh ./sshd_config ./README.md ./LICENSE ./conf.example ./install.sh ./rollback.sh > PKG-MANIFEST.sha256 ); }
  mkpkg "$W/pkg"

  # N1 正常：install --start 成功并核对 master 是 supervisor 子进程
  M1=$W/ok1; smod "$M1"; mp1=$MP; MP=$((MP+1))
  PATH="$W/stubs:$PATH" PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M1/conf" PM_OSH_LOG_FILE="$M1/sup.log" PM_OSH_START_WAIT=8 \
    sh "$MOD/install.sh" --module "$M1" --from "$W/pkg" --addr 127.0.0.1 --port "$mp1" --start > "$W/n1.out" 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -qE 'supervisor running \(pid [0-9]+\) and listening on' "$W/n1.out"; then ok "N1 install --start：成功且报告 LISTEN 归属（$(grep -oE 'master pid [0-9]+' "$W/n1.out" | head -1)）"; else no "N1 rc=$rc $(tail -2 "$W/n1.out" | tr '\n' ' ')"; fi
  sup=$(grep -oE 'supervisor running \(pid [0-9]+' "$W/n1.out" | grep -oE '[0-9]+' | head -1)
  mas=$(grep -oE 'master pid [0-9]+' "$W/n1.out" | grep -oE '[0-9]+' | head -1)
  if [ -n "$sup" ] && [ -n "$mas" ]; then
    pp=$(awk '{ sub(/^.*\) /, ""); print $2 }' "/proc/$mas/stat" 2>/dev/null)
    chk "N1 master($mas) 的父进程 == supervisor($sup)" "$sup" "$pp"
    SUPS="$SUPS $sup"; MASTERS="$MASTERS $mas"
  fi
  # 停掉 N1 的 supervisor 与 master
  kill_owned "$W" $sup $mas; sleep 1

  # N2 rollback --start 同样成功
  M2=$W/ok2; smod "$M2"; mp2=$MP
  mkpkg "$W/pkg2"
  PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M2/conf" sh "$MOD/install.sh" --module "$M2" --from "$W/pkg2" --addr 127.0.0.1 --port "$mp2" > "$W/n2i.out" 2>&1 || no "N2 预装失败"
  PATH="$W/stubs:$PATH" PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M2/conf" PM_OSH_LOG_FILE="$M2/sup.log" PM_OSH_START_WAIT=8 \
    sh "$MOD/rollback.sh" --module "$M2" --start > "$W/n2.out" 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -qE 'supervisor running \(pid [0-9]+\) and listening on' "$W/n2.out"; then ok "N2 rollback --start：成功且报告 LISTEN 归属"; else no "N2 rc=$rc $(tail -2 "$W/n2.out" | tr '\n' ' ')"; fi
  sup2=$(grep -oE 'supervisor running \(pid [0-9]+' "$W/n2.out" | grep -oE '[0-9]+' | head -1)
  mas2=$(grep -oE 'master pid [0-9]+' "$W/n2.out" | grep -oE '[0-9]+' | head -1)
  kill_owned "$W" $sup2 $mas2; sleep 1

  # N3 锁被占 → 拒绝
  M3=$W/ok3; smod "$M3"
  ( cd "$W" || exit 9; exec 9>"$M3/lock"; flock -x 9; sleep 4 ) & HOLD=$!; sleep 0.3
  PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M3/conf" PM_OSH_LOG_FILE="$M3/sup.log" PM_OSH_START_WAIT=3 \
    sh "$MOD/rollback.sh" --module "$M3" --start > "$W/n3.out" 2>&1; rc=$?
  wait $HOLD 2>/dev/null
  [ "$rc" -ne 0 ] && grep -q 'already running' "$W/n3.out" && ok "N3 锁被占：rollback --start 拒绝" || no "N3 rc=$rc"

  # N4 未监听：BIN 立即退出 → 不得报成功
  M4=$W/ok4; smod "$M4"; printf '#!/bin/sh\nexit 0\n' > "$M4/ssh/bin/sshd"; chmod 755 "$M4/ssh/bin/sshd"
  PATH="$W/stubs:$PATH" PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M4/conf" PM_OSH_LOG_FILE="$M4/sup.log" PM_OSH_START_WAIT=3 \
    sh "$MOD/rollback.sh" --module "$M4" --start > "$W/n4.out" 2>&1; rc=$?
  [ "$rc" -ne 0 ] && grep -qE 'no LISTEN inode|exited' "$W/n4.out" && ok "N4 未监听：不报成功（rc=$rc）" || no "N4 rc=$rc $(tail -1 "$W/n4.out")"
  sweep_owned "$W"   # 归属按 cmdline 含 $W/ （$M4 在 $W 内）；不用 pgrep 通用名

  # N5 错误 argv：service.sh 被换成 exec sleep → argv 校验失败
  M5=$W/ok5; smod "$M5"; printf '#!/bin/sh\ncd "%s" || exit 9\nexec sleep 30\n' "$W" > "$M5/service.sh"; chmod 755 "$M5/service.sh"
  PM_OSH_BB="$BBW" PM_OSH_CONF_FILE="$M5/conf" PM_OSH_LOG_FILE="$M5/sup.log" PM_OSH_START_WAIT=3 \
    sh "$MOD/rollback.sh" --module "$M5" --start > "$W/n5.out" 2>&1; rc=$?
  [ "$rc" -ne 0 ] && grep -qE 'argv no longer|exited' "$W/n5.out" && ok "N5 错误 argv：不报成功（rc=$rc）" || no "N5 rc=$rc $(tail -1 "$W/n5.out")"
  sweep_owned "$W"   # exec 掉 sleep 后 argv 无路径，靠 cwd==$W 认领；不用 pgrep -f "sleep 30"
else sk "无 gcc，跳过 --start 真实验证（N1..N5）"; fi

echo "RESULT: pass=$pass fail=$fail skip=$skip" | tee -a "$LOG"
[ $fail -eq 0 ]
