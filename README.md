# phone_openssh 3.1.0

单实例 sshd supervisor，用于手机上**已有的** OpenSSH 树：保证"有且只有一个 master、它必须持有监听、坏掉能自愈"，
并且**绝不动已建立的会话、绝不动 sshd 配置**。

## 与 proxy-manager 的关系（安装 / 兼容 / 回滚）

- 仓库：https://github.com/tuoPzf/phone-openssh ；配套代理池项目：**proxy-manager**
  （https://github.com/tuoPzf/proxy-manager）。
- **关系**：本模块是手机上 sshd 单 master 监督的独立 Magisk 目录模块；与 proxy-manager 的 Android
  代理包相互独立，只负责 SSH 可用性，不改代理数据面，不改 `/data/adb/phone_openssh.conf`。
- **安装**：`install.sh --from <解包后的 phone_openssh 目录>`（目录模块，事务化；不重启手机/代理；
  备份在模块目录 `.backup-<stamp>/`，`PKG-MANIFEST.sha256` 先行校验）。
- **兼容**：3.1.0 与 proxy-manager 1.2.1 Android 端配套验收；仅当代理发布因 SSH 无响应不可达时，
  本模块的 proven 判定与 owner 替换才会介入。
- **回滚**：`rollback.sh --module /data/adb/modules/phone_openssh`（先停当前 supervisor）；恢复最近一次
  `.backup-<stamp>/` 或 `--from` 指定备份，按 `CONF.bak`/`CONF.absent` 恢复/移除 conf，兼容旧 `service.sh.bak-*`；
  不回滚代理包、不重启手机。
- 本仓库为**私有仓库**，需授权访问。

## 为什么需要

旧版只问"端口有没有人应答"。事故形态是：一个健康 master 占着端口，另外几个 master 因为绑定的 tailnet 地址消失
而失去监听却仍空转。另外 3.0.0 只在"连续 20 个 tick 无 banner（≈10 分钟）"才替换静默 owner，而实测静默窗口只有
~36 秒，于是每轮都被下一轮重置，永远不触发（日志只有 `owner-no-banner=1`）。

## 3.1.0 判定逻辑（每个 tick）

1. 读 `/proc/net/tcp{,6}` 找 PORT 的 LISTEN inode；找 argv 含 `-f` 且 exe == `readlink -f $ROOT/bin/sshd` 的 master；
   找到持有监听 inode 的 master，记为 **owner**。
2. **banner 分类（不猜；"已证明"只关联本次探针）**：
   - **loopback 优先**：若该端口存在 `127.0.0.1:PORT` 的 LISTEN inode，**且该 inode 正是 owner 的 fd**（`holds_inode(owner, inode)`），
     则 `nc 127.0.0.1` 的横幅结果是权威判据（路径无关）。**外进程的 loopback 监听不作为关于 owner 的证据**（自动退回下一分支）。
     注意随包 `sshd_config` 模板只监听 tailnet 地址，所以通常没有 loopback 监听，本分支是"探测并回退"，不是假设。
   - **配置地址 + 本次探针差集**：探测前先取两份本地快照（LISTEN `rx_queue`、`est_to_addr` 本地端口集合）；
     发 `nc $ADDR $PORT` 并在**探针进行中**再取一次快照；拿不到 `SSH-` 横幅时：
     - 新出现的本地端口条目（集合差；只算非 `0A` LISTEN、非 `02` SYN_SENT 的状态）**或** LISTEN 队列相对探针前增长
       ⇒ 证明"本次这条连接到达了内核而 owner/session 没应答" = **proven**，计入 `owner_bad`；
     - 没有任何新增条目、队列也没涨（或 `/proc` 读不到、地址算不出）⇒ **unproven**：只记 `listener-no-banner-unproven`，
       **不计阈值、不替换 master**（纯 tailnet 路径抖动不会误杀）。
   - **老连接不会误判**：`est_to_addr` 只用于前后差集，探针前就存在的连接本来就在基线集合里；测试里有专门的
     "旧 ESTABLISHED + 无新连接 ⇒ 差集 0（不 proven）" 反例。
3. 有 owner：
   - **每个 tick 都收尸**所有非 owner 的 master（包括"本轮正要替换 owner"的那个 tick，不再因为 `continue` 跳过）；
   - owner 已证明静默连续 `OWNER_BAD_LIMIT` 次（默认 3、硬上限 4，超限 clamp 并记 `owner-bad-limit-clamped`）→ 替换：
     - **节流**：同一 owner 两次替换间隔至少 `REPLACE_MIN_INTERVAL=45s`，否则记 `replace-throttled` 不动作；
     - **退避**：连续替换计数达到 `REPLACE_STREAK_LIMIT=3` 后按 2 的幂放大等待（上限 `BACKOFF_MAX=300s`），
       长时间故障不会每 tick 杀一次；连续 3 个健康 tick 后 `replace-backoff-reset` 清零；
     - **动作前三重复核**：`have_ip` 仍真（否则 `addr-wait-late` 放弃本轮）+ owner **仍在**持有 LISTEN inode
       （否则 `replace-aborted reason=no-longer-owner`）+ `stop_pid` 内部 `is_master` 复核（否则 `skip-not-master`）。
4. owner 无 banner 但属 unproven：不替换；节拍仍用不健康快节拍（5 s）继续采样。
5. 端口被非本树进程占用（有 inode 无 owner）→ 只记 `foreign-listener`，不杀自己的 master。
6. 一个 master 都没有 → 启动；有 master 但都不持有监听 → 给 `START_GRACE` 个 tick 宽限后整组替换。
7. **节拍**：健康 tick 30 s（负载不变）；不健康 tick 5 s（3 轮 ≈ 24 s、4 轮 ≈ 32 s，均小于实测 ~36 s 静默窗口）；
   退避生效时取 `max(5s, backoff)`。

## 活会话保护

会话进程是**独立二进制** `sshd-session`（`sshd-auth` 同理），`is_master()` 要求 `exe == readlink -f $ROOT/bin/sshd`
且 argv 含 ` -f `，所以：

- 只会对 **master pid** 发 `TERM`→`KILL`（不发进程组信号）；
- 停止前记录 `replace-silent-owner pid=… sessions=N`（owner 的子进程数）作为证据；
- 已建立的会话不是 master，永远不进 `live_masters()`，也永远不会被 `stop_pid` 命中（`skip-not-master` 是最后一道门）。

## 配置项

站点值全部来自 `/data/adb/phone_openssh.conf`（600），缺键即启动报错退出；`PM_OSH_CONF` / `PM_OSH_BB` 可用环境变量覆盖。

| 键 | 说明 |
|---|---|
| `PM_OSH_ROOT` | 现有 OpenSSH 树目录（含 `bin/sshd`、`bin/sshd-session`、`sshd_config`、`lib`） |
| `PM_OSH_ADDR` | sshd 监听的 tailnet 地址（**源码/文档不含真实地址**，示例用 `<TAILNET_ADDR>`） |
| `PM_OSH_PORT` | 监听端口 |
| `PM_OSH_LOG` / `PM_OSH_LOCK` | 日志、单实例锁路径 |
| `PM_OSH_START_GRACE` | 新 master 宽限 tick（默认 2） |
| `PM_OSH_OWNER_BAD_LIMIT` | 连续 proven 无 banner 多少次替换 owner（**3.1.0 默认 3，上限 4**） |
| `PM_OSH_MAX_LOG_BYTES` | 日志截断阈值（默认 1 MiB） |

固定策略常量（不可配置）：`OWNER_BAD_LIMIT_MAX=4`、`HEALTHY_SLEEP=30`、`BAD_SLEEP=5`、
`REPLACE_MIN_INTERVAL=45`、`REPLACE_STREAK_LIMIT=3`、`BACKOFF_MAX=300`、`HEALTHY_RESET_STREAK=3`。

## 安装 / 回滚（目录模块约定）

本模块是 **Magisk 目录模块**（`/data/adb/modules/phone_openssh/`），**没有 zip 安装器**，也不要伪造 zip：
仓库里没有 `META-INF/`，任何 zip 都需要真正的 Magisk 安装脚本才能工作。

```sh
# 升级（包目录 = 本目录；install.sh 会先校 package MANIFEST）
sh install.sh --module /data/adb/modules/phone_openssh --root <SSH树> \
              [--addr <TAILNET_ADDR>] [--port 2222] [--write-conf] [--start]

# 回滚（恢复最近一次 .backup-<stamp>/，或 --from 指定；兼容旧的 service.sh.bak-*）
sh rollback.sh --module /data/adb/modules/phone_openssh [--from <BACKUP_DIR>] [--start]
```

`install.sh` 的行为（3.1.0 起，事务化）：

1. 校验包清单（`PKG-MANIFEST.sha256` 优先，源 `MANIFEST.sha256` 兜底）+ **白名单**：每条必须是 `./<8 个包文件之一>`，
   拒绝 `..`、绝对路径、子目录、非包文件、缺件；再 `busybox sh -n service.sh`；
2. 要求模块目录已存在（目录模块）；
3. 把将要替换的全部 8 个文件备份到 `$MODULE/.backup-<UTC stamp>/` 并写 `BACKUP.sha256`；把**本次新增**的文件记进 `ADDED`；
   若要 `--write-conf` 还会备份旧 conf（`CONF.bak`）或标记 `CONF.absent`；
4. **不覆盖已有 `/data/adb/phone_openssh.conf`**（只打印 sha 并警告缺键）；仅 conf 缺失或显式 `--write-conf` 才生成；
5. 逐文件 `cp→tmp→chmod→mv -f` 原子替换，随后逐文件比对清单；**任一不符走 `rollback_txn`**：还原被替换文件、
   **删除新增文件**、恢复/删除 conf，并以非零退出；
6. 只读不杀进程：`--start` 先 `flock -n` 证明 **supervisor 锁空闲**（被占即拒绝，不误报），再起新 supervisor，
   然后**要求端口真的出现 LISTEN**（读 `/proc/net/tcp`）才报成功，超时/无监听一律非零退出。

`rollback.sh` 对 `BACKUP.sha256` 每一条先过**与 install 相同的白名单**（裸名或 `./裸名`，只允许 8 个包文件；拒绝绝对路径、
`..`、子目录、其它文件、畸形行），再校验哈希，然后原子恢复全部备份文件并逐文件复核；`ADDED` 条目也走同一白名单；
按 `CONF.bak`/`CONF.absent` 恢复或删除 conf；无 `.backup-*` 时兼容旧 `service.sh.bak-*`（只恢复 service.sh）。同样不杀进程。

**`--start`（install 与 rollback 完全相同的步骤）**：先 `flock -n` 证明 supervisor 锁空闲（被占即拒）；
启动时把 `PM_OSH_CONF`/`PM_OSH_BB` 显式传给子进程，有 `setsid` applet 就用 `"$BB" setsid`（不裸调）；
然后用**扫描新出现的 supervisor 进程**（不依赖 `$!`，因为 setsid 可能 fork）核对：进程存活且 argv 仍指向本模块 `service.sh`，
端口上出现**新**的 LISTEN inode 且该 inode 的持有者父进程正是该 supervisor；任一条不满足即非零退出，不报成功。

**读 `/proc` 失败一律失败关闭**：`listeners()` 在表不可读、`awk` 失败、端口非法时返回非零；主循环记
`listeners-unreadable` 后 `sleep 10; continue`，**绝不**把它当 `no-listener`（也就不会去启动/替换 master）。
`accept_queue`/`est_to_addr`/`loopback_inodes` 失败同样使 `probe_class` 返回 unproven(2)。

## 包格式与校验（源清单 ≠ 发布包清单；**不生成 zip**）

- **源清单** `MANIFEST.sha256`：覆盖仓库源目录**全部**文件（含 `tests/`，MANIFEST 自身除外），用于源码审计。
  **install.sh 只接受发布包清单 `PKG-MANIFEST.sha256`**（缺则该目录不是发布包，直接拒绝；不再回退源 MANIFEST）——
  源目录不能直接当发布包。
- **发布包**（手机端新包）由 `tests/make-package.sh <new-outdir>` 生成，规则硬性：
  - 输出目录必须**不存在**（独占；已存在即拒绝）；
  - `phone_openssh-3.1.0.tar.gz`，**顶层目录 `phone_openssh/`**，内含 8 个包文件 + `PKG-MANIFEST.sha256`（不含 tests/）；
  - 外层 `SHA256SUM`（只含该 tar.gz 的 sha256），可独立校验；输出目录最终只留 `tar.gz` + `SHA256SUM`；
  - **不做 Magisk zip**：仓库没有 `META-INF/` 安装器，zip 需要真实安装脚本才能用，这里只产出目录模块的 tar.gz。
- 校验流程：`(cd out && sha256sum -c SHA256SUM)` → 解包 → `(cd phone_openssh && sha256sum -c PKG-MANIFEST.sha256)`
  → `sh install.sh --module /data/adb/modules/phone_openssh --from <解包后的 phone_openssh 目录>`。

## 已知边界

- 清理对象是"不持监听 inode 的 master"；持监听但 accept 已废的 master 依赖上面的 proven 判定与阈值。
- 纯 tailnet 路径抖动（无 LISTEN 队列、无 ESTABLISHED）被判为 unproven，不触发替换——这是**有意**的取舍：
  宁可慢一轮，也不因路径抖动误杀 master。
- 无法从设备本地证明"master 活着但 accept 正常、banner 被中间盒丢掉"的极端情形；
  此时 loopback 若存在会给出权威判据，不存在时只能依赖队列/ESTABLISHED 证据。
- 持 pty 的空转孤儿不处理（非本事故形态）。

## 测试（全部隔离：假 busybox/探针桩、真实 /proc+socket、本机独立 sshd；不触手机）

| 脚本 | 覆盖 | 结果 |
|---|---|---|
| `tests/run-tests.sh` | 状态机与策略（健康 30 s、短暂 miss 恢复、proven/unproven、掉地址、多 master 同 tick 收尸、节流、退避、stop 失败、foreign、flock、clamp、日志轮转、busybox ash 真执行、真实 /proc 下 is_master、发布包清单派生、install/rollback 冒烟） | 71–72 PASS |
| `tests/probe-real-test.sh` | **不桩核心判定**：真实 `/proc/net/tcp` 解析、十六进制地址/端口、busybox awk、真实 socket 四元组；banner/silent/noaccept/closed；**旧连接反例**；loopback inode 归属（外进程 loopback 不作证据）；失败关闭 | 20 PASS |
| `tests/live-session-test.sh` | `/tmp` 独立端口 + 独立 hostkey 起自己的 sshd，建会话后只杀该实例 master → 会话存活、新连接失败 | 5 PASS |
| `tests/install-rollback-test.sh` | 清单白名单（`..`/绝对路径/非包文件/缺件）拒绝；完整事务（备份 3 件 + ADDED 5 件）；回滚（还原/删新增/恢复 conf）；`--write-conf` 事务；`--start` 锁被占拒绝、未监听不报成功；包生成（独占/tar.gz/双清单/无 zip） | 33 PASS |
| `tests/failpaths-test.sh` | **rollback 白名单**反例（绝对/`..`/子目录/非 8 包文件/畸形行/ADDED）；`listeners` 的 /proc 不可读与 awk 失败 → 非零，且主循环记 `listeners-unreadable`、0 次 STOP、不被误判 no-listener；**迷你 sshd（真实 LISTEN）**验证 install/rollback `--start`：正常成功（master 父进程 == supervisor）、锁被占拒绝、未监听不报成功、错误 argv 不报成功 | 20 PASS |

日志统一写到 `tests/logs/*.log`（`*.log` 已被 `.gitignore` 忽略，便于复核，不进源清单）。

**边界（明确不主张）**：
- `live-session-test.sh` 用的是宿主 Debian OpenSSH（会话进程是 master 的 fork，**无** `sshd-session` 独立二进制）。
  它证明的是"只杀 master pid 不影响已建立会话"这一语义；手机 9.x 的 `sshd-session` 布局另以设备实测进程树为据，
  本仓库的测试**不声称**在手机上必然不杀会话（需真机复审后验证）。
- 探针分类无法证明"中间盒丢 banner 但本地队列/元组都正常"的极端情形；此情形会被判 proven（按本地证据）——
  README 已写明，属于"以本地可观测证据为准"的取舍。
- 无 loopback 监听时，proven 依赖 `/proc/net/tcp` 可得；读不到即 unproven（失败关闭不替换）。
