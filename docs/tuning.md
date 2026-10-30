# 调优与冷备选项（fq / BBR / 跳跃间隔 / REALITY 备用 / Salamander 冷备 / 回程监测）

所有选项都是独立开关，默认值不改变线上行为（`UP_MBPS/DOWN_MBPS` 默认值改为 0/0 除外，它只影响新生成的客户端文件）。
不开时服务器渲染与基线提交逐字节一致，由 `scripts/test-local.sh` 断言。每个已部署机器上的开关工具都会先备份到
`/root/edge-backup-<项>-<时间>`，再改动、校验，失败时自动回滚；工具不改 sshd，也不动 nft 的 SSH 规则。

## 1. fq flow_limit（`--fq-flow-limit N` / `tools/apply-fq-tune.sh`）

- **问题**：网卡默认 qdisc 是 `mq` + 每队列 `fq`，fq 默认每流最多排 100 个包。HY2(QUIC/UDP) 单流突发超过时，fq 直接丢包：
  `tc -s qdisc` 的 `flows_plimit` 增长，同时 `/proc/net/snmp` 的 `Udp SndbufErrors` 等量增长（本机发包被丢，不是线路丢包）。
- **做法**：systemd oneshot `edge-fq-tune.service`（After=network-online，`RemainAfterExit`，ExecStop 恢复 100）调用
  `/usr/local/sbin/edge-fq-tune.sh apply`。对默认路由网卡上每个 fq 用 `tc qdisc replace` 设 `flow_limit N`，保留 limit/buckets/quantum 等原值；幂等（已是 N 则不动）。
- **内核坑**：mq 根是内核默认的 `0:` 句柄时，`tc` 无法按 `parent 0:N` 定位子队列（`change`/`replace` 都失败）。脚本会先执行
  `tc qdisc replace dev <dev> root handle 1: mq`，再逐个替换 `parent 1:N`。**这会把 fq 统计计数清零**（`flows_plimit` 从 0 重新累计；`SndbufErrors` 是内核全局计数，不清零）。
- 命令：`tools/apply-fq-tune.sh --check`（只读：当前 flow_limit、flows_plimit 累计、UDP SndbufErrors）/ `--apply [N]` / `--disable`。
- 判断效果：晚高峰后看 `flows_plimit` 是否仍为 0、`SndbufErrors` 是否不再增长（回程监测日志每晚记录一次这两项快照）。
- 默认路由网卡不是 fq（如 `noqueue`/虚拟网卡）时脚本什么都不做，只报告。
- 单队列网卡（根直接是 `fq 0: root`，没有 mq，常见于 1 个 tx 队列的 KVM）直接替换根 fq，不需要改句柄。iproute2 只在 `flows_plimit` 非 0 时才打印该字段，`--check` 缺失时按 0 显示。

## 2. HY2 带宽：默认 BBR（`--up-mbps/--down-mbps`，默认 0/0）

- 0/0 = 客户端文件不写 `up`/`down`（mihomo）/`up_mbps`/`down_mbps`（sing-box）/`upmbps`（链接），HY2 用 BBR 拥塞控制，自适应线路。
- >0 = Brutal 定速：只在确知线路可用带宽、且愿意在丢包时硬顶速率时使用；填大于实际带宽会造成自损。
- 服务端不强制 Brutal：Xray hysteria 入站不配置 up/down，由客户端声明决定。改动只需重新生成并下发客户端文件。

## 3. 端口跳跃间隔（`--hop-interval`，默认 30）

- `30` = 固定 30 秒；`20-60` = 每次跳跃随机 20~60 秒，降低固定周期特征。
- **最低客户端版本：mihomo ≥ v1.19.24、sing-box ≥ 1.14.0**；更旧的客户端会因解析失败拒绝整个配置。确认路由器 OpenClash 内核与手机 sing-box 都达到版本后再改。
- 只影响客户端文件（服务端跳跃段由 nft 转发，与间隔无关）。

## 4. REALITY 备用伪装目标（`--reality-dest-backup` / `tools/switch-reality-dest.sh`）

- 好目标的条件：TLS1.3 + X25519 + h2；**不在 Cloudflare 后面**；从 VPS 连接延迟低（同城 CDN 节点）；稳定的大站。
- `--check [HOST]` 只读检查；`--record HOST` 检查通过后写入 `REALITY_DEST_BACKUP`（不切换）；
  `--apply [HOST] --yes`：sing-box check → 备份 → 重启 sb-reality（REALITY 断开数秒，HY2 不受影响）→ 确认服务 active 且端口在监听 → 失败回滚；原目标自动变成备用。**切换后必须重新生成并下发客户端**（servername 变了）。
- 不要频繁切换；只在当前目标被针对或质量变差时用。

## 5a. HY2 + Salamander 冷备（`--salamander-port` / `tools/salamander.sh`）

- 独立服务 `xray-salamander`，独立配置 `/usr/local/etc/xray/salamander.json`：单个 hysteria 入站 + `finalmask` salamander 混淆，路由与出站（WARP 分流、fail-closed）与主 xray 完全一致；主 xray（HY2 443 / 备用端口 / 跳跃段）不受影响。
- 默认端口建议 20443/udp。`--prepare` 只装配置与单元并生成混淆密码（存 secrets）：服务 disabled、端口无监听、nft 不放行。
- **启用**：`/root/edge/kit/tools/salamander.sh --enable`（校验 nft 无漂移 → `nft -c` → 备份 → 启动服务 → 确认 active 且 UDP 端口在监听 → 加载只多一条 UDP 放行的 nft → 确认 SSH 放行规则仍在 → 失败回滚；之后建议跑 verify-edge.sh）。云面板防火墙另需放行该端口。
- **停用**：`tools/salamander.sh --disable`（停服务、撤销那一条 nft 规则，配置保留）。
- 客户端：`gen-clients.sh` 在 `SALAMANDER_PORT` 非空时另出 `openclash-salamander.yaml` / `singbox-salamander.json` / `hy2-salamander.txt`（有 `--provider` 时还有 `<Provider>-hy2-salamander.*`），节点名带 `SALAMANDER-STANDBY`，文件头注明"冷备"；不会混进主配置，`--publish` 订阅也不发布。
- 何时用：主 HY2 被 QoS/封锁（UDP 443 与跳跃段都差）时临时启用；Salamander 不是"不会被封"的保证，只是换一种流量外观。

## 5b. 每晚回程监测（`--route-monitor` / `tools/route-monitor.sh`）

- nexttrace 官方 release，版本与 sha256 钉死在 `config/versions.env`；每晚 `MONITOR_CALENDAR`（默认 `*-*-* 21:00:00 Asia/Shanghai`，晚高峰）对 `MONITOR_TARGETS` 依次跑：路由表（每跳 3 次）、MTR 报告（每跳 20 次）、ping 60 次（0.5 秒间隔），末尾记录 fq `flows_plimit` 与 UDP 错误计数快照。
- 低负载：`Nice=10`、`IOSchedulingClass=idle`、flock 防重入；一次约 1~2 分钟。
- 日志：`/root/edge/monitor/<北京日期>.log`（600，目录 700）+ `summary.tsv`（时间、目标、发送、丢包、min/avg/max/mdev、跳数）；保留 `MONITOR_KEEP_DAYS`（默认 30）天。
- **目标选择**：用户所在城市运营商的稳定 DNS / 骨干 IP，且要回 ICMP（不回 ICMP 的节点 ping 会 100% 丢包，没有意义）；**不要用用户家宽 IP**（会变，也会暴露）。目标只写进 VPS 的 state.env，不进仓库。
- 命令：`--status`（下次运行、最近摘要）/ `--enable --targets A[,B]` / `--run-now` / `--disable`（删 timer 与脚本，日志保留）。

## 校验

- `verify-edge.sh` 的"fq / Salamander 冷备 / 回程监测 / REALITY 备用目标"一节按 state 断言：fq 单元与 flow_limit、冷备未运行/未自启/无监听/无 nft 规则（或启用时反之）、监测 timer 与下次运行、备用目标可用（TLS1.3 + h2）。渲染文件参与逐字节漂移对比。
- `scripts/test-local.sh`：默认渲染与基线逐字节一致；全选项 dry-run 的渲染内容；11 个非法参数用例；冷备 nft 只多一条规则；客户端默认无 up/down、跳跃间隔与冷备文件，并用 mihomo -t / sing-box check 校验。
