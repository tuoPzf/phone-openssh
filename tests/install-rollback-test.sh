#!/bin/bash
# install.sh / rollback.sh 事务测试 + 包生成测试（沙箱目录；不触 /data/adb、不碰手机）。
# 覆盖：清单白名单（.. / 绝对路径 / 非包文件 / 缺件）拒绝；完整事务（替换+备份+ADDED+conf）；
#       回滚（还原替换文件、删除新增文件、恢复/删除 conf）；--start（锁被占则拒绝；未监听不得报成功）；
#       包生成（独占目录、tar.gz 顶目录、PKG-MANIFEST、外层 SHA256SUM、无 zip）。
set -u
T=$(cd "$(dirname "$0")" && pwd); MOD=$(dirname "$T"); LOGDIR="$T/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/install-rollback-$(date -u +%Y%m%dT%H%M%SZ).log"; : > "$LOG"
pass=0; fail=0; skip=0
ok(){ pass=$((pass+1)); printf 'PASS  %s\n' "$*" | tee -a "$LOG"; }
no(){ fail=$((fail+1)); printf 'FAIL  %s\n' "$*" | tee -a "$LOG"; }
sk(){ skip=$((skip+1)); printf 'SKIP  %s\n' "$*" | tee -a "$LOG"; }
chk(){ if [ "$2" = "$3" ]; then ok "$1"; else no "$1（got [$3] want [$2]）"; fi; }

command -v busybox >/dev/null 2>&1 || { sk "无 busybox，跳过"; echo "RESULT: skip"; exit 0; }
BB=$(command -v busybox)
W=$(mktemp -d "${TMPDIR:-/tmp}/osh-ir.XXXXXX")
case "$W" in /tmp/osh-ir.*) : ;; *) echo "refuse: W=$W not under /tmp/osh-ir.*" >&2; exit 1 ;; esac
SUPS=
owned_by_w(){ # <pid> <w>：归属本沙箱 = cmdline 含 "<w>/" 或 cwd == <w>；pid 0/1/自身跳过
  case "${1:-}" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$1" = "$$" ] && return 1
  [ -d "/proc/$1" ] || return 1
  case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in *"$2/"*) return 0 ;; esac
  [ "$(readlink "/proc/$1/cwd" 2>/dev/null)" = "$2" ] && return 0
  return 1
}
cleanup(){ # 幂等 + 归属确证
  local w=${W:-} p d
  W=
  [ -n "$w" ] || return 0
  for p in ${SUPS:-}; do owned_by_w "$p" "$w" && kill "$p" 2>/dev/null; done
  for d in /proc/[0-9]*; do
    p=${d##*/}
    owned_by_w "$p" "$w" && kill "$p" 2>/dev/null
  done
  case "$w" in /tmp/osh-ir.*) [ -d "$w" ] && rm -rf -- "$w" ;; esac
  SUPS=
}
trap cleanup EXIT

# --- 造一个"已安装"的旧模块目录 ---
mk_mod(){ M=$1; mkdir -p "$M"
  printf 'OLD-SERVICE\n' > "$M/service.sh"; chmod 755 "$M/service.sh"
  printf 'id=phone_openssh\nversion=1.0\nversionCode=1\n' > "$M/module.prop"
  printf 'OLD-CONF\n' > "$M/sshd_config"; chmod 644 "$M/sshd_config"; }
mk_conf(){ printf 'PM_OSH_ROOT=%s\nPM_OSH_ADDR=127.0.0.1\nPM_OSH_PORT=%s\nPM_OSH_LOG=%s/log\nPM_OSH_LOCK=%s/lock\nPM_OSH_OWNER_BAD_LIMIT=7\n' "$1" "${2:-2222}" "$1" "$1" > "$3"; chmod 600 "$3"; }
mk_pkg(){ D=$1; mkdir -p "$D"
  for f in module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh; do cp "$MOD/$f" "$D/$f"; done
  ( cd "$D" && sha256sum ./* | sed 's|  \./|  ./|' > PKG-MANIFEST.sha256 ); }
run_inst(){ PM_OSH_BB="$BB" PM_OSH_CONF_FILE="$1" PM_OSH_LOG_FILE="$W/sup.log" PM_OSH_START_WAIT="${SWAIT:-2}" \
  sh "$MOD/install.sh" --module "$2" --from "$3" --root "$2/ssh" --addr 127.0.0.1 --port "${4:-2222}" "${@:5}"; }

# ---------- T1 白名单拒绝 ----------
M=$W/m1; mk_mod "$M"; C=$W/c1.conf; mk_conf "$M" 2222 "$C"
mk_pkg "$W/p1"
sed -i '$ a 0000000000000000000000000000000000000000000000000000000000000000  ./../evil' "$W/p1/PKG-MANIFEST.sha256"
( cd "$W/p1" && sha256sum -c PKG-MANIFEST.sha256 >/dev/null 2>&1 ) && ok "T1 构造的 manifest 仍自洽（.. 条目哈希无法校验）" || true
run_inst "$C" "$M" "$W/p1" > "$W/t1.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -qE 'contains \.\.|manifest rejected|verification failed' "$W/t1.out" && ok "T1 含 .. 的清单被拒（rc=$rc）" || no "T1 .. 未被拒（rc=$rc）"

mk_pkg "$W/p2"; printf '0000000000000000000000000000000000000000000000000000000000000000  /etc/passwd\n' >> "$W/p2/PKG-MANIFEST.sha256"
run_inst "$C" "$M" "$W/p2" > "$W/t2.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -qE 'absolute|manifest rejected|verification failed' "$W/t2.out" && ok "T1b 绝对路径条目被拒" || no "T1b 绝对路径未被拒 rc=$rc"

mk_pkg "$W/p3"; cp "$MOD/tests/run-tests.sh" "$W/p3/extra.sh"
printf '%s  ./extra.sh\n' "$(sha256sum "$W/p3/extra.sh" | cut -d' ' -f1)" >> "$W/p3/PKG-MANIFEST.sha256"
run_inst "$C" "$M" "$W/p3" > "$W/t3.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -qE 'not a package file|manifest rejected' "$W/t3.out" && ok "T1c 非包文件条目被拒" || no "T1c 非包文件未被拒 rc=$rc"

mk_pkg "$W/p4"; grep -v 'rollback.sh' "$W/p4/PKG-MANIFEST.sha256" > "$W/p4/x" && mv "$W/p4/x" "$W/p4/PKG-MANIFEST.sha256"; rm -f "$W/p4/rollback.sh"
run_inst "$C" "$M" "$W/p4" > "$W/t4.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -qE 'missing|verification failed' "$W/t4.out" && ok "T1d 缺件包被拒" || no "T1d 缺件未被拒 rc=$rc"
chk "T1 被拒后旧 service.sh 未被改动" "OLD-SERVICE" "$(tr -d '\n' < "$M/service.sh")"

# ---------- T2 成功事务：8 文件安装、conf 不动、备份/ADDED 正确 ----------
M2=$W/m2; mk_mod "$M2"; C2=$W/c2.conf; mk_conf "$M2" 2222 "$C2"; c2sha=$(sha256sum "$C2" | cut -d' ' -f1)
mk_pkg "$W/p5"
run_inst "$C2" "$M2" "$W/p5" > "$W/t5.out" 2>&1; rc=$?
chk "T2 install rc" 0 "$rc"
chk "T2 service.sh 换新" "$(sha256sum "$MOD/service.sh" | cut -d' ' -f1)" "$(sha256sum "$M2/service.sh" | cut -d' ' -f1)"
chk "T2 已有 conf 未变" "$c2sha" "$(sha256sum "$C2" | cut -d' ' -f1)"
BK=$(ls -1d "$M2"/.backup-* | head -1)
chk "T2 备份仅 3 个旧文件" 3 "$(wc -l < "$BK/BACKUP.sha256")"
chk "T2 ADDED 记录 5 个新增文件" 5 "$(grep -c . "$BK/ADDED")"

# ---------- T3 回滚：还原 3 个、删除 5 个新增、conf 保持 ----------
PM_OSH_BB="$BB" PM_OSH_CONF_FILE="$C2" sh "$MOD/rollback.sh" --module "$M2" > "$W/t6.out" 2>&1; rc=$?
chk "T3 rollback rc" 0 "$rc"
chk "T3 service.sh 还原" "OLD-SERVICE" "$(tr -d '\n' < "$M2/service.sh")"
chk "T3 module.prop 还原" 1 "$(grep -c '^version=1.0$' "$M2/module.prop")"
[ -e "$M2/README.md" ] && no "T3 新增的 README.md 未删除" || ok "T3 新增文件已删除（README.md 不存在）"
chk "T3 conf 未被改动" "$c2sha" "$(sha256sum "$C2" | cut -d' ' -f1)"

# ---------- T4 --write-conf 事务：写 conf → 回滚恢复/删除 ----------
M3=$W/m3; mk_mod "$M3"; C3=$W/c3.conf; mk_conf "$M3" 2222 "$C3"; c3sha=$(sha256sum "$C3" | cut -d' ' -f1)
mk_pkg "$W/p6"
run_inst "$C3" "$M3" "$W/p6" 2222 --write-conf > "$W/t7.out" 2>&1; rc=$?
chk "T4 --write-conf install rc" 0 "$rc"
[ "$(sha256sum "$C3" | cut -d' ' -f1)" != "$c3sha" ] && ok "T4 conf 已被重写" || no "T4 conf 未重写"
BK3=$(ls -1d "$M3"/.backup-* | head -1)
[ -f "$BK3/CONF.bak" ] && ok "T4 备份了旧 conf" || no "T4 未备份 conf"
PM_OSH_BB="$BB" PM_OSH_CONF_FILE="$C3" sh "$MOD/rollback.sh" --module "$M3" > "$W/t8.out" 2>&1; rc=$?
chk "T4 rollback rc" 0 "$rc"
chk "T4 回滚恢复旧 conf" "$c3sha" "$(sha256sum "$C3" | cut -d' ' -f1)"

# ---------- T5 --start：锁被占则拒绝 ----------
M4=$W/m4; mk_mod "$M4"; C4=$W/c4.conf; mk_conf "$M4" 22991 "$C4"
mk_pkg "$W/p7"
( cd "$W" || exit 9; exec 9>"$M4/lock"; flock -x 9; sleep 5 ) & HOLD=$!
sleep 0.4
run_inst "$C4" "$M4" "$W/p7" 22991 --start > "$W/t9.out" 2>&1; rc=$?
wait $HOLD 2>/dev/null
[ "$rc" -ne 0 ] && grep -q 'already running' "$W/t9.out" && ok "T5 锁被占：--start 拒绝（rc=$rc）" || no "T5 锁被占未拒绝 rc=$rc"

# ---------- T6 --start：未监听不得报成功（fake sshd 不监听）----------
M5=$W/m5; mkdir -p "$M5/ssh/bin"
printf '#!/bin/sh\nsleep 20\n' > "$M5/ssh/bin/sshd"; chmod 700 "$M5/ssh/bin/sshd"; : > "$M5/ssh/sshd_config"
printf 'OLD\n' > "$M5/service.sh"; chmod 755 "$M5/service.sh"
printf 'id=phone_openssh\nversion=1.0\n' > "$M5/module.prop"; printf 'OLD\n' > "$M5/sshd_config"
C5=$W/c5.conf; mk_conf "$M5" 22992 "$C5"
mkdir -p "$W/stubbin"
printf '#!/bin/sh\necho "    inet 127.0.0.1/32 scope global lo"\n' > "$W/stubbin/ip"
printf '#!/bin/sh\necho 1\n' > "$W/stubbin/getprop"
chmod 700 "$W/stubbin/ip" "$W/stubbin/getprop"
mk_pkg "$W/p8"
PATH="$W/stubbin:$PATH" SWAIT=3 run_inst "$C5" "$M5" "$W/p8" 22992 --start > "$W/t10.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -qE 'no LISTEN inode|exited|NOT listening' "$W/t10.out" && ok "T6 未监听：--start 不报成功（rc=$rc）" || no "T6 误报成功 rc=$rc"
SUPS=$(pgrep -f "$M5/service.sh" 2>/dev/null | tr '\n' ' ')
for p in $SUPS; do
  case "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in *"$M5/"*) kill "$p" 2>/dev/null ;; esac
done

# ---------- T7 包生成（make-package.sh）：独占目录、tar.gz、双清单、无 zip ----------
if [ -f "$T/make-package.sh" ]; then
  OUT=$W/pkgout
  sh "$T/make-package.sh" "$OUT" > "$W/mkp.out" 2>&1; rc=$?
  chk "T7 包生成 rc" 0 "$rc"
  TGZ=$(ls -1 "$OUT"/phone_openssh-3.1.0.tar.gz 2>/dev/null | head -1)
  [ -n "$TGZ" ] && ok "T7 生成 tar.gz（$(basename "$TGZ")）" || no "T7 无 tar.gz"
  ( cd "$OUT" && sha256sum -c SHA256SUM >/dev/null 2>&1 ) && ok "T7 外层 SHA256SUM 可校验" || no "T7 外层 SHA256SUM 失败"
  [ -e "$OUT/SHA256SUM" ] && [ -e "$OUT/phone_openssh-3.1.0.tar.gz" ] && [ "$(ls -1 "$OUT" | wc -l)" = 2 ] && ok "T7 输出目录只含 tar.gz + SHA256SUM" || no "T7 输出目录多余文件：$(ls -1 "$OUT" | tr '\n' ' ')"
  list=$(tar tzf "$TGZ")
  printf '%s\n' "$list" | grep -qx 'phone_openssh/' && ok "T7 顶目录 phone_openssh/" || no "T7 顶目录不符"
  cnt=$(printf '%s\n' "$list" | grep -v '/$' | wc -l)
  chk "T7 包内文件数（8 文件 + PKG-MANIFEST = 9）" 9 "$cnt"
  printf '%s\n' "$list" | grep -q 'phone_openssh/PKG-MANIFEST.sha256' && ok "T7 含 PKG-MANIFEST.sha256" || no "T7 缺 PKG-MANIFEST"
  printf '%s\n' "$list" | grep -q 'tests/' && no "T7 包含 tests/（不应有）" || ok "T7 不含 tests/"
  printf '%s\n' "$list" | grep -qiE '\.zip$|META-INF' && no "T7 出现 zip/META-INF" || ok "T7 无 zip/META-INF（未伪造 Magisk zip）"
  mkdir -p "$W/unp" && tar xzf "$TGZ" -C "$W/unp"
  ( cd "$W/unp/phone_openssh" && sha256sum -c PKG-MANIFEST.sha256 >/dev/null 2>&1 ) && ok "T7 解包后 PKG-MANIFEST 自校验通过" || no "T7 PKG-MANIFEST 校验失败"
  sh "$T/make-package.sh" "$OUT" > "$W/mkp2.out" 2>&1; rc2=$?
  [ "$rc2" -ne 0 ] && ok "T7 已存在输出目录被拒绝（独占）" || no "T7 未拒绝已存在目录"
else sk "T7 无 make-package.sh"; fi

echo "RESULT: pass=$pass fail=$fail skip=$skip" | tee -a "$LOG"
[ $fail -eq 0 ]
