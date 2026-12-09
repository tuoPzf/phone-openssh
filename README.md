# phone_openssh 3.0.0

单实例 sshd supervisor，用于手机上已有的 OpenSSH 树。只负责“有且只有一个 master、它必须持有监听、坏掉能替换”，不改 sshd 配置、不碰代理数据面。

## 为什么需要

旧版只问“端口有没有人应答”。事故形态是：一个健康 master 占着 2222，另外几个 master 因为绑定的 tailnet 地址消失而失去监听，却继续在核心里空转。旧版看到端口正常就记 `listening`，永远不处理那几个。

## 判定逻辑

每个 tick（30 秒）：

1. 读 `/proc/net/tcp{,6}` 找 PORT 的 LISTEN inode；
2. 找 argv 为 `sshd -f`、exe 等于 `readlink -f $ROOT/bin/sshd` 的 master；
3. 找到持有某个监听 inode 的 master，记为 owner；
4. owner 存在 → 其余 master 一律 `TERM`，5 秒不退 `KILL`；
5. 端口被非本树进程占用（有 inode 但无 owner）→ 只记 `foreign-listener`，不杀自己的 master；
6. 一个 master 都没有 → 启动；
7. 有 master 但都不持有监听 → 给 `START_GRACE` 个 tick 宽限，之后整组替换。

banner 探测只写日志。唯一例外：owner 连续 `OWNER_BAD_LIMIT` 个 tick 不应答（默认 20 ≈ 10 分钟）才替换它，避免 DERP 抖动导致断连。

## 文件

| 文件 | 用途 |
|---|---|
| `service.sh` | supervisor 本体（装到 `/data/adb/modules/phone_openssh/service.sh`） |
| `install.sh` | 备份、写配置、原子安装、可选启动并自检 |
| `rollback.sh` | 从最近备份恢复 |
| `conf.example` | 配置模板（安装时由 install.sh 生成真实配置） |

## 依赖

- Magisk + BusyBox（`/data/adb/magisk/busybox`），需要 `flock`、`nc`、`timeout`
- 系统工具：`awk`、`ip`、`date`、`readlink`、`getprop`
- 现有 ssh 树：`ROOT/bin/sshd`、`ROOT/bin/sshd-session`、`ROOT/sshd_config`、`ROOT/lib`
- 管理通道：Ansible 经 `ADDR:2222`；ADB 兜底

## 安装

```sh
sh install.sh --addr <TAILNET_ADDR> --port 2222 --start
```

安装会先备份原 `service.sh` 并打印 sha256，再写 `/data/adb/phone_openssh.conf`（600），最后原子替换。`--start` 会新起一个 supervisor 并在 2 秒后自检进程是否存活；跑着的 sshd master 不受影响。

如果旧 supervisor 还在跑，先 `kill` 它再 `--start`。锁用 `flock -x -n` 重试 10 次（该 BusyBox 没有 `-w`），旧实例没退干净时会先记 `lock-busy`。

## 验证

```sh
# 只有一个 master 在听
netstat -ltnp | grep ':2222'
ps -A -o PID,PPID,ARGS | grep '[s]shd -f'

# 日志应出现 listening；有多余 master 时应出现 reap-socketless-master
tail -20 /data/adb/phone_openssh.log

# 端到端
ssh -p 2222 root@<TAILNET_ADDR> true
```

## 回滚

```sh
sh rollback.sh --start
```

先 `kill` 当前 supervisor，否则它持有 flock 会让旧版 `lock-busy` 退出（表面回滚、实际仍跑新逻辑）。回滚不碰 sshd master，不会中断现有 SSH。

## 配置项

站点相关值全部来自 `/data/adb/phone_openssh.conf`，代码里不写死路径、地址或端口；缺键时启动即报错并退出。见 `conf.example`：

| 键 | 说明 |
|---|---|
| `PM_OSH_ROOT` | 现有 OpenSSH 树目录（含 `bin/sshd`、`bin/sshd-session`、`sshd_config`、`lib`） |
| `PM_OSH_ADDR` | sshd 监听的 tailnet 地址 |
| `PM_OSH_PORT` | 监听端口 |
| `PM_OSH_LOG` | supervisor 日志路径 |
| `PM_OSH_LOCK` | 单实例锁路径 |
| `PM_OSH_START_GRACE` | 新 master 的宽限 tick（默认 2） |
| `PM_OSH_OWNER_BAD_LIMIT` | owner 无 banner 多少 tick 后替换（默认 20） |
| `PM_OSH_MAX_LOG_BYTES` | 日志截断阈值（默认 1 MiB） |

`PM_OSH_CONF`（配置文件位置）和 `PM_OSH_BB`（BusyBox 路径）可用环境变量覆盖，默认分别是 `/data/adb/phone_openssh.conf` 与 `/data/adb/magisk/busybox`。

## 已知边界

- 清理对象是“不持监听 inode 的 master”；持有监听但 accept 已废的 master 只在连续 `OWNER_BAD_LIMIT` 无 banner 后才替换。
- 端口被外进程占用时只记录 `foreign-listener` 并跳过本 tick：不会杀本树 master，也不会强行抢端口；此时若有本树的 socketless master，要等 foreign 消失后才会被清理。
- 会话子进程（`sshd-session`）exe 不同、argv 也不匹配，不在检查与清理范围，脚本不会对其做任何处理。
- 每 30 秒全量扫一次 `/proc` 并做一次 banner 连接，属常态开销。
- 监听 inode 由 master 持有的前提适用于当前 OpenSSH 构建；换构建后需复核。
