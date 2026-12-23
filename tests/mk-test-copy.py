#!/usr/bin/env python3
"""把 service.sh 复制成沙箱测试副本：只替换"设备耦合"的观测/动作函数，并加迭代上限。
保留原代码：主循环、状态机、owner_bad 计数、节流/退避、clamp、日志轮转、flock、
is_master 调用点、have_ip 复核与 hold-inode 复核的顺序。
用法：mk-test-copy.py <src service.sh> <out>"""
import sys, pathlib

STUBS = {
 'have_ip': 'have_ip() { [ "$(cat "${STUB_HAVE_IP:-/dev/null}" 2>/dev/null || echo 1)" = 1 ]; }',
 'listeners': 'listeners() { cat "$STUB_INODES" 2>/dev/null; }',
 'live_masters': 'live_masters() { cat "$STUB_MASTERS" 2>/dev/null; }',
 'holds_inode': 'holds_inode() { grep -qx "$1" "$STUB_HELD"; }',
 'loopback_inodes': 'loopback_inodes() { [ "${STUB_LOOPBACK:-0}" = 1 ] && echo 111; }',
 'accept_queue': 'accept_queue() { cat "$STUB_ACCEPTQ" 2>/dev/null || echo 0; }',
 'est_to_addr': 'est_to_addr() { cat "$STUB_EST" 2>/dev/null; }',
 'is_master': 'is_master() { grep -qx "$1" "$STUB_SESSIONS" 2>/dev/null && return 1; '
              'grep -qx "$1" "$STUB_MASTERS"; }',
 'exe_of': 'exe_of() { printf %s ""; }',
 'probe_class': ('probe_class() { echo x >> "${STUB_PROBES:?}"; _n=$(wc -l < "$STUB_PROBES"); '
                 '_v=$(head -n "$_n" "$STUB_SCHED" | tail -1); return "${_v:-2}"; }'),
 'session_children': 'session_children() { cat "$STUB_SESS_N" 2>/dev/null || echo 0; }',
 'stop_pid': ('stop_pid() { if [ "${STUB_STOP_FAIL:-0}" = 1 ]; then echo "STOPFAIL $1" >> "${STUB_EVENTS:?}"; return 1; fi; '
              'echo "STOP $1" >> "${STUB_EVENTS:?}"; return 0; }'),
}

def replace_func(lines, name, stub):
    start = next((i for i, l in enumerate(lines) if l.startswith('%s() {' % name)), None)
    if start is None:
        raise SystemExit('missing function %s' % name)
    if lines[start].rstrip().endswith('}'):
        end = start
    else:
        end = next((j for j in range(start + 1, len(lines)) if lines[j].rstrip() == '}'), None)
        if end is None:
            raise SystemExit('unterminated function %s' % name)
    lines[start:end + 1] = [stub + '\n']
    return lines

src = pathlib.Path(sys.argv[1]).read_text()
lines = src.splitlines(keepends=True)
for name, stub in STUBS.items():
    lines = replace_func(lines, name, stub)
src = ''.join(lines)
# 迭代上限（测试用；生产脚本不含）+ 状态快照（每轮末写关键变量，便于断言）
src = src.replace('while :; do\n',
                  'while :; do\n'
                  '    _it=$(( ${_it:-0} + 1 ))\n'
                  '    [ "$_it" -le "${STUB_MAX_ITER:-10}" ] || exit 0\n', 1)
pathlib.Path(sys.argv[2]).write_text(src)
