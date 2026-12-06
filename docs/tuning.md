# 调优与冷备选项（fq / RPS / BBR / 跳跃间隔 / REALITY 备用 / Salamander 冷备 / 回程监测 / 测速端口 / 客户端自动切换）

日常操作与排障入口见 [docs/maintenance.md](maintenance.md)。早期拆分时期的记录在 [docs/archive/](archive/compatibility-maintenance.md)。


> **2026-11-26**：Salamander 冷备已改为 `skyline-box` 主进程中的 `hy2-salamander` 入站，不再使用独立 `xray-salamander` 服务。启用/关闭会短暂重启主进程。STREAM_TUNE 只影响 sing-box 的 `tcp_keep_alive`；不再有 Xray `connIdle`。详见 README 服务端出口参数。

所有选项都是独立开关，默认值不改变线上行为（`UP_MBPS/DOWN_MBPS` 默认值改为 0/0 除外，它只影响新生成的客户端文件）。
不开时服务器渲染与基线提交逐字节一致，由 `scripts/test-local.sh` 断言。每个已部署机器上的开关工具都会先备份到
`/root/skyline-backup-<项>-<时间>`，再改动、校验，失败时自动回滚；工具不改 sshd，也不动 nft 的 SSH 规则。

## 1. fq flow_limit（`--fq-flow-limit N` / `tools/apply-fq-tune.sh`）

- **问题**：网卡默认 qdisc 是 `mq` + 每队列 `fq`，fq 默认每流最多排 100 个包。HY2(QUIC/UDP) 单流突发超过时，fq 直接丢包：
  `tc -s qdisc` 的 `flows_plimit` 增长，同时 `/proc/net/snmp` 的 `Udp SndbufErrors` 等量增长（本机发包被丢，不是线路丢包）。
- **做法**：systemd oneshot `skyline-fq-tune.service`（After=network-online，`RemainAfterExit`，ExecStop 恢复 100）调用
  `/usr/local/sbin/skyline-fq-tune.sh apply`。对默认路由网卡上每个 fq 用 `tc qdisc replace` 设 `flow_limit N`，保留 limit/buckets/quantum 等原值；幂等（已是 N 则不动）。
- **内核坑**：mq 根是内核默认的 `0:` 句柄时，`tc` 无法按 `parent 0:N` 定位子队列（`change`/`replace` 都失败）。脚本会先执行
  `tc qdisc replace dev <dev> root handle 1: mq`，再逐个替换 `parent 1:N`。**这会把 fq 统计计数清零**（`flows_plimit` 从 0 重新累计；`SndbufErrors` 是内核全局计数，不清零）。
- 命令：`tools/apply-fq-tune.sh --check`（只读：当前 flow_limit、flows_plimit 累计、UDP SndbufErrors）/ `--apply [N]` / `--disable`。
- 判断效果：晚高峰后看 `flows_plimit` 是否仍为 0、`SndbufErrors` 是否不再增长（回程监测日志每晚记录一次这两项快照）。
- 默认路由网卡不是 fq（如 `noqueue`/虚拟网卡）时脚本什么都不做，只报告。
- 单队列网卡（根直接是 `fq 0: root`，没有 mq，常见于 1 个 tx 队列的 KVM）直接替换根 fq，不需要改句柄。iproute2 只在 `flows_plimit` 非 0 时才打印该字段，`--check` 缺失时按 0 显示。

## 1b. 网卡多核 RPS + netdev_budget（`--rps-tune` / `tools/apply-rps-tune.sh`）

- **问题与适用范围**：部分多 vCPU 云服务器虚拟网卡只有一个 RX 队列（`/sys/class/net/<dev>/queues/rx-0`），默认所有收包 softirq 只落在 CPU0；单核或硬件本身已是多队列 RSS（`rx_queues >= vCPU`）的机器不需要 RPS，强开反而增加跨核 IPI 开销。
- **动态防护与参数计算**：`/usr/local/sbin/skyline-rps.sh` 按在线 CPU 数动态计算内核位图掩码（支持任意核数，含超过 32 核的逗号分组掩码），仅在 `cpus > 1` 且 `0 < queues < cpus` 时启用。每队列 `rps_flow_cnt` 取「不超过 `32768 / 队列数` 的最大 2 的幂」（`pow2_floor`），对齐内核写入 `rps_flow_cnt` 时的 `roundup_pow_of_two`；1/2/4/8 队列结果与整除值相同，3 队列为 `8192`、5 队列为 `4096`、6 队列为 `4096`。单核或 `queues >= cpus` 时自动跳过（退出码 0）。
- **sysctl 持久化（`/etc/sysctl.d/99-skyline-rps.conf`）**：`net.core.rps_sock_flow_entries=32768`、`net.core.netdev_budget=600`、`net.core.netdev_budget_usecs=4000`。启用前若尚未调优且原 `rps_sock_flow_entries=0`，会把原值记录在 `/root/skyline/rps-tune.orig`（`600`），`--disable` / `--no-rps-tune` 时恢复原值或内核默认值（`0 / 300 / 2000`）。
- **服务与边界**：systemd oneshot `skyline-rps.service`（`After=network-online.target`、`RemainAfterExit=yes`、`ExecStop` 归零 `rps_cpus`/`rps_flow_cnt`）。不重启 `skyline-box`，不动 `sshd` 与 `nftables`。
- **实测边界记录（2 vCPU / 单 RX 队列 KVM）**：开启后 CPU0 软中断倾斜从约 99.25% 降至两核均衡（约 52.6% / 47.4%）；但单靠 RPS 并未消除套接字层的 `Udp RcvbufErrors` 与 `softnet_stat time_squeeze`，后者仍受套接字缓冲、公网突发与宿主机调度限制。
- 命令：`tools/apply-rps-tune.sh --check`（只读：队列掩码、sysctl、`softnet_stat`、UDP snmp）/ `--apply` / `--disable`。

## 2. HY2 带宽：默认 BBR（`--up-mbps/--down-mbps`，默认 0/0）

- 0/0 = 客户端文件不写 `up`/`down`（mihomo）/`up_mbps`/`down_mbps`（sing-box）/`upmbps`（链接），HY2 用 BBR 拥塞控制，自适应线路。
- >0 = Brutal 定速：只在确知线路可用带宽、且愿意在丢包时硬顶速率时使用；填大于实际带宽会造成自损。
- 服务端不强制 Brutal：Xray hysteria 入站不配置 up/down，由客户端声明决定。改动只需重新生成并下发客户端文件。

## 3. 端口跳跃间隔（`--hop-interval`，默认 30）

- 必须是纯整数（默认 `30` 秒）。**禁止**再写 `hop-interval: "20-60"` 字符串区间：Mihomo / NetProxy 等会导入失败。
- 旧 state.env 或旧参数里的合法区间（如 `20-60`）会在 `resolve_params` 中回落到 `30`，并给出警告。
- 只影响客户端文件（服务端跳跃段由 nft 转发，与间隔无关）。

## 4. REALITY 备用伪装目标（`--reality-dest-backup` / `tools/switch-reality-dest.sh`）

- 好目标的条件：TLS1.3 + X25519 + h2；**不在 Cloudflare 后面**；从 VPS 连接延迟低（同城 CDN 节点）；稳定的大站。
- `--check [HOST]` 只读检查；`--record HOST` 检查通过后写入 `REALITY_DEST_BACKUP`（不切换）；
  `--apply [HOST] --yes`：sing-box check → 备份 → 重启 sb-reality（REALITY 断开数秒，HY2 不受影响）→ 确认服务 active 且端口在监听 → 失败回滚；原目标自动变成备用。**切换后必须重新生成并下发客户端**（servername 变了）。
- 不要频繁切换；只在当前目标被针对或质量变差时用。

## 5a. HY2 + Salamander 冷备（`--salamander-port` / `tools/salamander.sh`）

- 真正冷备：以 `hy2-salamander` 入站形态并入主 `sing-box` 进程（`skyline-box`），仅在 `SALAMANDER_PORT` 非空**且** `SALAMANDER_ENABLE=1` 时写入 `/usr/local/etc/sing-box/config.json` 并由 nft 放行。
- 默认端口建议 20443/udp。`--prepare` 只在 `state.env` / `secrets` 中保存端口并生成 40 位 hex 混淆密码（`SALAMANDER_ENABLE=0`）：不写入主配置、不在端口监听、nft 不放行、也不重启 `skyline-box`。
- **启用**：`/root/skyline/kit/tools/salamander.sh --enable`（校验 nft 无漂移 → `nft -c` → 渲染主配置并 `sing-box check` → 备份 → 若配置变化或服务未运行则重启 `skyline-box` → 确认 `hy2-salamander` 在 UDP 端口监听 → 加载只多一条 UDP 放行的 nft → 确认 SSH 放行规则仍在 → 失败回滚；之后建议跑 `verify-skyline.sh`）。云面板防火墙另需放行该端口。
- **停用**：`tools/salamander.sh --disable`（从主配置移出 `hy2-salamander`、按需重启 `skyline-box`、撤销那一条 nft 规则，保留 `SALAMANDER_PORT` 与混淆密码，随时可再 `--enable`；若主配置原本已无该入站且服务在运行，跳过重启避免无谓断流）。
- 客户端：`gen-clients.sh` 在 `SALAMANDER_PORT` 非空时另出 `openclash-salamander.yaml` / `singbox-salamander.json` / `hy2-salamander.txt`（有 `--provider` 时还有 `<Provider>-hy2-salamander.*`），节点名带 `SALAMANDER-STANDBY`，文件头注明"冷备"；不会混进主配置，`--publish` 订阅也不发布。
- 何时用：主 HY2 被 QoS/封锁（UDP 443 与跳跃段都差）时临时启用；Salamander 不是"不会被封"的保证，只是换一种流量外观。

## 5b. 每晚回程监测（`--route-monitor` / `tools/route-monitor.sh`）

- nexttrace 官方 release，版本与 sha256 钉死在 `config/versions.env`；每晚 `MONITOR_CALENDAR`（默认 `*-*-* 21:00:00 Asia/Shanghai`，晚高峰）对 `MONITOR_TARGETS` 依次跑：路由表（每跳 3 次）、MTR 报告（每跳 20 次）、ping 60 次（0.5 秒间隔），末尾记录 fq `flows_plimit` 与 UDP 错误计数快照，以及 warp-svc 内存（RSS/PSS/Swap，读 `/proc/<pid>/smaps_rollup`）+ 系统 MemAvailable / 已用 swap。
- 低负载：`Nice=10`、`IOSchedulingClass=idle`、flock 防重入；一次约 1~2 分钟。
- 日志：`/root/skyline/monitor/<北京日期>.log`（600，目录 700）+ `summary.tsv`（时间、目标、发送、丢包、min/avg/max/mdev、跳数）；保留 `MONITOR_KEEP_DAYS`（默认 30）天；`warp-mem.tsv`（600）每次一行 warp-svc 内存趋势，用来判断 warp-svc 是否持续膨胀。**只记录，不自动重启 warp-svc**（重启会断 AI/Google 分流几秒；是否处理由人看趋势决定）。
- **目标选择**：用户所在城市运营商的稳定 DNS / 骨干 IP，且要回 ICMP（不回 ICMP 的节点 ping 会 100% 丢包，没有意义）；**不要用用户家宽 IP**（会变，也会暴露）。目标只写进 VPS 的 state.env，不进仓库。
- 命令：`--status`（下次运行、最近摘要）/ `--enable --targets A[,B]` / `--run-now` / `--disable`（删 timer 与脚本，日志保留）。

## 5c. 同机测速端口默认关闭（`SPEEDTEST_PORT` / `tools/speedtest-port.sh`）

- 适用：同机跑的测速服务（例如 tracewing，TCP/UDP 9527）不需要常开。常开 = 多一个公网暴露面；家宽 IP 是动态的，不适合做来源 IP 白名单。
- 一次性接管：`tools/speedtest-port.sh --setup --port 9527 --service tracewing`：
  - 先查 nft 漂移；
  - 把端口从 `EXTRA_TCP_PORTS` / `EXTRA_UDP_PORTS` 移出，写入 `SPEEDTEST_PORT` / `SPEEDTEST_SERVICE`；
  - 重渲染 nft，依次 `nft -c`、备份 `/root/skyline-backup-speedtest-<ts>`、加载；确认 SSH 放行规则仍在，失败自动回滚；
  - 最后 `systemctl disable --now` 该服务。
- 测速时：`tools/speedtest-port.sh --open [--minutes 120]`（1..720 分钟）。
  - 打开窗口 = `systemctl start`（不 enable）+ 两条带 `speedtest-window` 注释的**运行时** nft 规则（不写 `/etc/nftables.conf`），再用 `systemd-run` 定时到点 `--close`。
  - 用完可立即关：`--close`（按 handle 删规则 + `disable --now` + 取消定时）。
  - 重启 VPS、重跑 deploy、其它工具 `nft -f`，都会让窗口提前关闭，这是安全方向。重新 `--open` 即可。
- 状态：`--status`。`verify-skyline.sh` 断言：端口不在 `/etc/nftables.conf`，服务未自启。窗口开着时只给 WARN。
- 校验：`SPEEDTEST_PORT` 不能与 SSH / HY2 / 备用 / REALITY / `EXTRA_*_PORTS` 重复（重跑 deploy 带 `--extra-*-ports 9527` 会被拒绝，避免又被常开）。

## 5d. 客户端自动切换组（`CLIENT_AUTO_GROUP`，默认 1）与 REALITY 后量子测试节点（`REALITY_PQ_TEST`，默认 0）

- OpenClash/mihomo yaml 遵循定版模板，多出 `<Provider>-AUTO`（plain 布局组名为 `AUTO`），放在 `PROXY` 首位，所以默认选中它：
  - 设置：`type: url-test`，`url: http://www.gstatic.com/generate_204`，`interval: 300`，`tolerance: 50`。
  - 成员**只含 HY2 节点**（主节点在前，有端口跳跃时再加 HOP）。VLESS / REALITY / 临时 WS / PQ 都不进 AUTO，避免移动端不通的协议被自动选中。
- 健康检查 URL：`CLIENT_HEALTH_URL`，默认 `http://www.gstatic.com/generate_204`（定版模板）。可用该变量覆盖。
- `PROXY` 里原有节点名和 `DIRECT` 都保留，手选照旧。
- `CLIENT_AUTO_GROUP=0` 时不生成 AUTO 组，其余与默认逐行一致。
- 单节点（冷备 yaml）不生成 AUTO 组。
- 手机 NetProxy 的 `singbox.json` **不加** urltest/selector：它的订阅解析只接受节点。要自动选，用 NetProxy 自带的 `Auto/<分组>`（`netproxyctl node use auto <分组>`）。
- `RITHMIC_PIN=1` 时另出 `openclash-rithmic.yaml`：独立 `Rithmic` 策略组（`type: select`，严禁 `url-test` / `load-balance`），首位为主 HY2，其次 `DIRECT`，再是其它 HY2。规则在禁 QUIC 之后、`GEOSITE,google` 之前，域名与官方裸 IP 网段均带 `no-resolve` 并指向 `Rithmic` 组。普通版 yaml 与手机 json 不含这些规则或分组。
- `REALITY_PQ_TEST=1`（且 REALITY 开）：yaml 另加独立节点 `<REALITY 名>-PQ-TEST`。
  - 它在 `reality-opts` 里设 `support-x25519mlkem768: true`。mihomo 默认会为兼容老服务端去掉 MLKEM，这个开关让它保留 X25519MLKEM768 混合密钥交换。
  - 它只进 `PROXY` 手选，不进 AUTO、json 或分享链接。原 REALITY 节点不变。
  - 开之前要先在服务端实测握手：ClientHello 带 0x11ec，认证通过，并且服务端无 "invalid connection" 日志。
- `CLASH_LAYOUT`（默认 `classic`，即上面的行为）。设为 `plain` 时主要改 OpenClash/mihomo yaml 的展示名：
  - yaml 节点名去掉 `<Provider>-` 前缀；REALITY / PQ 基名取 `CLASH_REALITY_NAME`（空 = `VLESS-REALITY`）；PQ 节点名 = `<REALITY 名>-PQ`。
  - 组名为 `AUTO`，成员同样只含 HY2；PROXY 手选顺序不变。
  - `PROXY` = AUTO、HY2、HOP、REALITY、PQ、DIRECT。凭据、端口、规则与 classic 一致。
- `CLASH_REALITY_NAME`：**yaml / json / 分享链接共用**的 REALITY 基名（空 = `VLESS-REALITY`）。带 `--provider` 时 json 与链接为 `<Provider>-<此名>`，plain yaml 无前缀。**以后生成订阅文件必须规范命名，禁止无故出现 SKYLINE**（地区后缀如 `-LA` 用本变量显式指定；HY2 默认 `HY2-WARP`（HOP = `HY2-WARP-HOP`，冷备 = `HY2-WARP-SALAMANDER-STANDBY`），地区名用 `--node-name`，如 `HY2-LA-WARP`；state.env 里已有的 `NODE_NAME` 照旧生效）。
- 改 state 后：`gen-clients.sh --provider <名>` 重新生成，客户端重新导入 yaml / json / 链接。

## 校验

- `verify-skyline.sh` 的"fq / RPS / Salamander 冷备 / 回程监测 / REALITY 备用目标"一节按 state 断言：fq 单元与 flow_limit、RPS 单元与掩码/`rps_sock_flow_entries`/`netdev_budget`（支持 `--infer` 从线上文件推断）、冷备未运行/未自启/无监听/无 nft 规则（或启用时反之）、监测 timer 与下次运行、备用目标可用（TLS1.3 + h2）。渲染文件参与逐字节漂移对比。
- `scripts/test-local.sh`：默认渲染与基线一致；全选项 dry-run 的渲染内容；非法参数用例；冷备 nft 只多一条规则；客户端定版红线（DNS/TUN/sniffer/NCSI/规则 6 级顺位）、默认无 up/down、跳跃间隔为纯整数、独立 Rithmic select 组、AUTO 仅为 url-test 且只含 HY2、`CLIENT_AUTO_GROUP=0` 与去掉 AUTO 后逐行一致、PQ 测试节点隔离，测速端口不进 nft 与端口冲突校验，并用 mihomo -t / sing-box check 校验。

## 5e. 首次审计修复项（2026-10）
- `REALITY_CLIENT_PQ=1`：主 REALITY 节点带 `support-x25519mlkem768: true`，ClientHello 的密钥交换与真实 Chrome 一致（mihomo 默认剥掉 MLKEM）。开了以后原 `-PQ` / `-PQ-TEST` 节点与主节点功能相同，可考虑只留一个。
- `CLIENT_HEALTH_INTERVAL/TIMEOUT`：定版 AUTO 为 `url-test`，yaml 只写 `interval`（默认 300）与 `tolerance: 50`；`CLIENT_HEALTH_TIMEOUT` 仍做范围校验以兼容旧 state，但不写入 yaml。
- `CERT_RENEW_AT`（北京时间，默认 04:07）：续期 cron 每天一次，避开晚高峰。
- `MONITOR_GEOIP=0` / `MONITOR_RANDOM_DELAY`：监测不调用第三方 GeoIP、时刻随机化。
- `SWAP_MB` / `JOURNAL_MAX` / `LEAN_SERVICES` / `OOMScoreAdjust`：见 AGENTS.md「审计修复项」，`tools/apply-host-tune.sh` 应用。
- sing-box 入站 keepalive（`STREAM_TUNE=1` 时）30s → 60s；Xray `connIdle 1800` 不变。
- 评估后**不改**：`rmem_default`（warp-svc 与 xray 的 UDP socket 依赖它，且只是上限不是预分配）、fq `flow_limit`、Xray `IPOnDemand`、sniff 超时（改了可能让 AI 流量走直连而非 WARP）。
