# skyline-relay — 个人边缘代理一键部署工具包

**一条命令**把一台全新的 Ubuntu VPS 部署成完整的个人边缘代理（默认值 = 作者线上状态）：

- **HY2 (Hysteria2, Xray)**：UDP 443 + 备用 UDP 24443，**masquerade** 被探测时反代真实 HTTP/3 站点；LE 证书 `<IP>.sslip.io`，自动续期 + 到期告警 timer
- **端口跳跃**：UDP 25000-29999 → 443（nft `inet edge_nat`）
- **VLESS + REALITY + Vision**：TCP 443，**由 sing-box 1.14.x 提供**（`sb-reality.service`），伪装 `addons.mozilla.org`，uuid/密钥/shortId 自动生成
- **AI 站点走 Cloudflare WARP（fail-closed）**：本地代理 `127.0.0.1:40000`，Xray 与 sing-box 两边规则一致，AI 域名 UDP 一律丢弃
- **nftables 默认拒绝 + Fail2ban + SSH 高位端口与加固 + sysctl(BBR/UDP 缓冲) + unattended-upgrades(仅安全更新)**
- 结束时**自动**跑 `verify-edge.sh`（含 REALITY 与 HY2 的回环客户端端到端）和 `gen-clients.sh`（客户端文件落到 `/root/edge/clients`，权限 600）

幂等、版本与校验值钉死、所有配置来自模板、自带验证与漂移检查。**仓库里没有任何真实密码/IP/token**，秘密都在部署时生成。

> AI / 自动化代理请先读 [`AGENTS.md`](AGENTS.md)。

## 架构一图

```
客户端(OpenClash / NetProxy / 任何 hy2 或 vless 客户端)
   │  HY2 UDP 443 / 24443 / 25000-29999(跳跃→443)          │  VLESS+REALITY TCP 443
   ▼                                                        ▼
Xray (hy2 入站, masquerade→真实 HTTP/3 站点)         sing-box (sb-reality.service, User=xray, CAP_NET_BIND_SERVICE)
   └────────────── 同一套路由 ──────────────┬──────────────┘
         ├─ 私网 IP ............ block / reject
         ├─ AI 域名 UDP ........ 丢弃（WARP 的 SOCKS 没有 UDP，让客户端回落 TCP）
         ├─ AI 域名 TCP ........ SOCKS5 127.0.0.1:40000 = Cloudflare WARP（fail-closed，无回落）
         ├─ Google 全家 ........ 仅 --google-via-warp 时：UDP/QUIC 丢弃，TCP → WARP（fail-closed）
         └─ 其它 ............... direct
nftables: input 默认 drop，只放行 SSH_PORT/tcp、443/tcp、443/udp、24443/udp、25000-29999/udp(重定向到 443)
```

> **为什么 REALITY 用 sing-box 而不是 Xray**：Xray 26.10.21 的 REALITY 服务端会拒绝 sing-box 1.14.4 客户端（服务端日志 `reality verification failed`，改 fingerprint 无效），而手机 NetProxy 用的就是 sing-box。同参数的 Xray 客户端能连。所以服务端换成 sing-box（二进制版本与 sha256 钉在 `config/versions.env`），`xray@reality` 被 mask 且不再安装。`verify-edge.sh` 同时用 sing-box 和 xray 两种客户端测 REALITY。

## 前置条件

1. 服务器：Ubuntu 22.04 / 24.04（或 Debian 12），**x86_64**，root，systemd。
2. **云厂商安全组 / 防火墙**放行：**TCP `SSH_PORT`**（新 SSH 端口，如 40022）、**TCP 443**、**UDP 443**；先保留 TCP 22 直到切换完成。（用备用端口再加 UDP 24443）
3. 服务器能出站访问 GitHub、Let's Encrypt、`pkg.cloudflareclient.com`、Cloudflare WARP。
4. 部署时 TCP 443 空闲（证书签发用 tls-alpn-01）。
5. 域名默认 `<IP>.sslip.io` 形式（无需自备）。

## 一行命令

```bash
git clone <你的私有仓库> /root/skyline-relay && cd /root/skyline-relay && ./deploy-edge.sh --ssh-port 40022
# 确认 ssh -p 40022 能登录后再关 22：  ./deploy-edge.sh --ssh-port 40022 --close-ssh22
```

不带其它参数 = 上面“全套”。想要子集：`--no-reality` / `--no-hop` / `--no-fallback` / `--with-subscription`（订阅端点占 TCP 443，与 REALITY 互斥，此时 REALITY 自动关闭）。这些默认值只在**全新部署**（还没有 `/root/edge/state.env`）时生效；已部署的机器沿用 state 里记录的选择。

建议先 `./deploy-edge.sh --dry-run --ssh-port 40022`（只渲染并做 `xray -test` / `nft -c`）。

### 完整流程（安全顺序）

1. **阶段 A**：`./deploy-edge.sh --ssh-port 40022` —— 装依赖 → BBR → Xray → nftables → sshd(22 与 40022 并存) → Fail2ban → WARP → 证书 → Xray 配置(`xray -test` 通过才重启) → 辅助脚本 → 内置验证。
2. **阶段 B**：确认 `ssh -p 40022 root@服务器` 能登录后：`./deploy-edge.sh --ssh-port 40022 --close-ssh22` 关闭 22。
3. **阶段 C**：部署结束时已自动生成到 `/root/edge/clients`（600）；之后改了选项可 `/root/edge/gen-clients.sh --out /root/edge/clients` 重新生成。

### 参数（也可用同名大写环境变量）

| 参数 | 说明 |
|---|---|
| `--ssh-port N\|random` | 新 SSH 端口（默认首次随机，之后沿用） |
| `--server-ip` / `--domain` | 默认自动探测 IP、`<IP-用-连接>.sslip.io` |
| `--hy2-port` | 默认 443/udp |
| `--hy2-password` | 默认已有则沿用，否则生成 40 位 hex，存 `/root/edge/secrets`（600） |
| `--static-socks H:P[:U:PASS]` | Claude/Anthropic 固定走此 SOCKS5（fail-closed） |
| `--fallback-port N` / `--no-fallback` | 备用 HY2 UDP 端口（全新部署默认 24443），确认 443 稳定后可 `tools/drop-fallback.sh` |
| `--hop-range A-B` / `--no-hop` | 端口跳跃（全新部署默认 25000-29999） |
| `--extra-tcp-ports L` / `--extra-udp-ports L` / `--no-extra-ports` | 额外放行入站端口（逗号分隔，如 `9527`），渲染进 nft `inet edge`，记入 state.env（`EXTRA_TCP_PORTS` / `EXTRA_UDP_PORTS`），重跑 deploy 不丢；不限来源 IP，如需限制请在服务自身做认证 |
| `--with-reality` / `--no-reality` / `--reality-dest HOST` | REALITY(sing-box, TCP 443)，默认开，伪装 `addons.mozilla.org` |
| `--reality-port N` | REALITY 监听的 TCP 端口（默认 443；如 443 被某运营商干扰时用 8443）。记入 state.env（`REALITY_PORT`），nft 自动放行新端口，TCP 443 仍放行（证书签发/续期），客户端文件同步改端口 |
| `--google-via-warp` / `--no-google-via-warp` | Google 全家（`config/google-domains.txt`）也走 WARP：UDP/QUIC 丢弃、TCP→WARP、fail-closed；用于 IP 被 Google 判成大陆（google.com 跳 google.com.hk、手机 Gemini 地区不可用）。默认关，记入 state.env（`GOOGLE_VIA_WARP`），客户端文件不变。见 AGENTS.md |
| `--stream-tune` / `--no-stream-tune` | 可选，默认关：通用长连接保活（Xray connIdle 1800s、Xray direct / sing-box direct keepalive 30s/15s、sing-box 入站 60s/15s），记入 state.env（`STREAM_TUNE`） |
| `--tcp-tune` / `--no-tcp-tune` | 可选，默认关：通用 TCP sysctl，单独文件 `/etc/sysctl.d/99-edge-tcp.conf`；关闭时删文件并恢复启用前的值（`TCP_TUNE`） |
| `--rithmic-pin` / `--no-rithmic-pin` | 可选，默认关，**只给 Rithmic/ATAS 用户**：`config/direct-pin-*.txt` 在服务端钉死 direct（排在 WARP 前），并另出电脑优化版订阅 `openclash-rithmic.yaml`（`RITHMIC_PIN`）。见 AGENTS.md「可选调优」 |
| `--provider NAME` | 服务商名：客户端节点名加前缀，额外产出 `NAME.yaml` / `NAME.json` / `NAME-hy2.txt` 交付副本（记入 state.env） |
| `--up-mbps N` / `--down-mbps N` | 客户端 HY2 声明带宽（**默认 0/0** = 不写 up/down、客户端用 BBR，推荐）；>0 = Brutal 定速（只在确知线路带宽且要抢带宽时用），记入 state.env |
| `--hop-interval S\|A-B` | 端口跳跃间隔（默认 `30` 固定秒）；`20-60` = 每次随机 20~60 秒（**客户端需 mihomo ≥ v1.19.24、sing-box ≥ 1.14.0**，旧客户端会报错），记入 state.env（`HOP_INTERVAL`） |
| `--fq-flow-limit N` / `--no-fq-flow-limit` | 可选，默认关（0）：开机后把网卡 fq qdisc 每流队列从 100 包调到 N（推荐 1000），消除 HY2 单流突发的本机丢包（`flows_plimit` / UDP `SndbufErrors`）。systemd oneshot `edge-fq-tune`，不重启代理（`FQ_FLOW_LIMIT`） |
| `--reality-dest-backup HOST` | 只记录 REALITY 备用伪装目标（`REALITY_DEST_BACKUP`），不切换；检查/切换用 `tools/switch-reality-dest.sh` |
| `--salamander-port N` / `--salamander-enable` / `--salamander-disable` / `--no-salamander` | 可选，默认无：HY2+Salamander 混淆**冷备**（独立服务 `xray-salamander`，独立 UDP 端口，推荐 20443）。只给端口 = 准备但不启用（服务 disabled、nft 不放行）；启用/停用用 `tools/salamander.sh --enable/--disable` |
| `--route-monitor` / `--no-route-monitor` / `--monitor-targets A[,B]` / `--monitor-calendar CAL` | 可选，默认关：每晚（默认 21:00 北京时间）nexttrace + ping 回程监测，日志 `/root/edge/monitor`，保留 30 天（`MONITOR_KEEP_DAYS`）。目标用稳定的运营商 DNS/骨干 IP，不要用家宽 IP |
| `--masq proxy\|string\|none` / `--masq-url` | HY2 伪装（默认 proxy→`https://www.wikipedia.org`） |
| `--with-subscription` | 在 TCP 443 开订阅端点（与 REALITY 互斥；用它时 REALITY 默认关） |
| `--no-auto-updates` / `--no-ssh-hardening` | 不启用 unattended-upgrades / 不写 sshd 加固 drop-in（转发关闭等；默认**不动密码登录**，要关用 `--key-only`） |
| `--key-only` / `--no-key-only` | 关闭 / 恢复 SSH 密码登录（`sshd_config.d/05-key-only.conf`：PasswordAuthentication no、KbdInteractiveAuthentication no、PermitRootLogin prohibit-password）。记入 state.env，重跑保持；带安全闸，见 AGENTS.md |
| `--close-ssh22` | 关闭 22 |
| `--skip-cert` / `--skip-warp` / `--skip-ssh` | 跳过证书（自签名，仅测试）/ WARP / 不改 sshd |
| `--dry-run` | 只渲染与测试，不改系统 |

状态与秘密：`/root/edge/state.env`（非秘密参数）、`/root/edge/secrets`（HY2 密码、订阅 token、固定 SOCKS 密码，600）。重跑自动读取，所以结果可重复。

## 客户端 / 订阅

`./gen-clients.sh --out DIR` 产出（含密码，600，已在 .gitignore）：

| 文件 | 用途 |
|---|---|
| `openclash.yaml` | OpenClash/Mihomo：组 `PROXY`，`MATCH,PROXY`，AI 域名 UDP `REJECT`，VPS IP/域名 `DIRECT`；生成时用 `mihomo -t` 校验（有 mihomo 时） |
| `openclash-rithmic.yaml` | 仅 `RITHMIC_PIN=1`：电脑行情优化版 = 普通版 + Rithmic/ATAS（`config/direct-pin-*.txt`）`DOMAIN-SUFFIX`/`IP-CIDR(no-resolve)` 规则，直接指向 `PROXY`，排在 GEOIP/MATCH 前，不另建分组；`--provider X` 时副本 `X-Rithmic.yaml` |
| `singbox.json` | 手机 NetProxy / sing-box 节点（不含 Rithmic 规则） `{"outbounds":[...]}`；订阅：`sub add <名称> <URL>` |
| `hy2.txt` / `hy2.b64` | `hysteria2://`（及 `vless://` REALITY）分享链接 / base64 |

节点：`HY2-WARP`（443；可用 `--node-name` 改成地区名如 `HY2-LA-WARP`）、`-HOP`（端口跳跃）、`VLESS-REALITY`（TCP **443**，或 `--reality-port`；地区名设 `CLASH_REALITY_NAME=VLESS-REALITY-LA`，yaml/json/链接共用）。

**订阅端点（可选）**：部署加 `--with-subscription` 后，`https://<域名>/<随机token>/openclash.yaml | singbox.json | hy2.b64`。
- 复用 TCP 443（HY2 在 UDP 443，不冲突），**不新增端口**；无 token/文件不在白名单一律 404；不打访问日志；以 `xray` 用户运行，仅 `CAP_NET_BIND_SERVICE`。
- 证书续期时由 `/root/edge/renew-cert.sh` 自动停/启该服务（acme tls-alpn-01 需要占 443）。
- URL 即密码：只发给本人。
- OpenClash：在“配置订阅”里填 `openclash.yaml` 的 URL。NetProxy：`sub add HY2-WARP <singbox.json 的 URL>`。
- 本工具包**不会**修改你的路由器（不使用 uci 等命令）；你自己在 OpenClash 界面里导入即可。

## 验证

| 命令 | 作用 |
|---|---|
| `./verify-edge.sh --local` | 服务器上：服务/端口/防火墙/证书/路由断言 + REALITY(sing-box+xray 客户端) 与 HY2(sing-box 客户端) 回环端到端(含 AI 域名 warp=on) + 逐文件漂移比对 |
| `scripts/test-live-diff.sh <ssh别名>` | 本机只读核对线上（仅 ssh，推断参数） |
| `./verify-edge.sh --local --fail-closed-test` | 动态验证 fail-closed（**会短暂停 WARP**） |
| `./scripts/test-local.sh` | 无需 VPS：shellcheck、渲染矩阵、`xray -test`、`nft -c`、`mihomo -t`、订阅端点冒烟、脱敏扫描 |
| `sudo ./scripts/test-container.sh` | 全新 Ubuntu 24.04 systemd 容器里完整部署+幂等+关 22 |
| `./scripts/scan-secrets.sh` | 提交/推送前的脱敏扫描（含 git 历史；`--tree-only` 只扫工作树，`--range A..B` 扫指定提交） |
| `scripts/install-hooks.sh` | 每个新 clone 运行一次：启用 `.githooks/`（pre-commit / pre-push 强制脱敏扫描） |

> **硬性规则：脱敏扫描不通过，不许 commit / push。** 真实服务器 IP / sslip 域名逐行写进仓库根目录的 `.scan-extra`（已 gitignore，不入库），扫描器会把它们当字面量拦截（输出中隐藏）。

## 故障排查

- **改过端口/选项后某个节点超时**：客户端必须**重新导入新生成的订阅/配置**。曾有手机还留着旧的 35443 REALITY 节点，服务端早已改回 443，于是一直超时。
- **REALITY 客户端连不上**：服务器上 `journalctl -u sb-reality -n 50`。出现 `processed invalid connection` = 有连接到了但认证没过（uuid/公钥/shortId/SNI 不一致，或被扫描器探测）；完全没日志 = 包没到——先查云厂商面板的网络检测(netCheck)、安全组是否放行 TCP 443，再 `tcpdump -ni any 'tcp dst port 443 and tcp[tcpflags] & tcp-syn != 0'` 看 SYN 是否到达。
- **`reality verification failed` 出现在 Xray 日志里**：说明 REALITY 被配回了 Xray。不要这样做，见上文“为什么 REALITY 用 sing-box”。
- **HY2 不通**：先试 24443 备用端口；`ss -ulnp | grep -E ':(443|24443)'`；UDP 25000-29999 要在云安全组放行。
- **验证全绿但某节点仍不通**：多半是客户端侧——用 `verify-edge.sh --local` 的端到端结果区分服务端与客户端问题。

## 回滚

- 每次 `deploy-edge.sh` 覆盖文件前都备份到 `/root/edge/backup/<时间>/rootfs/...`。
- `tools/rotate-secrets.sh`：轮换 HY2 密码、REALITY UUID/x25519/shortId（订阅 token），备份→部署→verify→失败自动回滚；`--prune` 只留本次备份，`--rollback DIR` 还原。
- `tools/rollback.sh --list`；`tools/rollback.sh <时间>` 把配置文件放回并重载服务（不卸载软件）。
- 可选调优（`--stream-tune` / `--tcp-tune` / `--rithmic-pin`）一键关闭：`tools/apply-stream-tune.sh --disable`（恢复默认 Xray/sing-box 配置、删 `99-edge-tcp.conf` 并恢复 sysctl）。
- 主机稳定性（swap / journald 上限 / 精简服务 / OOM 保护 / 续期时刻）：`tools/apply-host-tune.sh --check|--apply`；备份整理：`tools/tidy-backups.sh --check|--apply`。见 AGENTS.md「审计修复项」。
- fq / 冷备 / 监测 / REALITY 备用各自一键关：`tools/apply-fq-tune.sh --disable`（恢复 100）、`tools/salamander.sh --disable`、`tools/route-monitor.sh --disable`、`tools/switch-reality-dest.sh --apply <原目标> --yes`。详见 [docs/tuning.md](docs/tuning.md)。
- Xray 配置自动回滚：`xray -test` 不通过不会替换线上配置；启动失败自动还原上一个配置。
- SSH：22 默认并存直到你确认；如被锁在外面，用云厂商 VNC/控制台，改 `/etc/ssh/sshd_config.d/10-edge-port.conf`。

## 目录

```
deploy-edge.sh  gen-clients.sh  verify-edge.sh        # 三个入口（deploy 一键，自动调用后两者）
config/   versions.env(钉死版本+校验和)  ai-domains.txt  google-domains.txt  static-socks-domains.txt  direct-pin-{domains,cidrs}.txt（仅 --rithmic-pin）
templates/ 全部服务器文件与客户端文件模板（无秘密）
lib/common.sh   tools/{set-static-socks,drop-fallback,rollback,rotate-secrets,apply-stream-tune,apply-fq-tune,apply-host-tune,tidy-backups,salamander,route-monitor,switch-reality-dest}.sh
scripts/  test-local.sh test-container.sh test-live-diff.sh scan-secrets.sh install-hooks.sh pin-acme.sh
.githooks/  pre-commit pre-push（scan-secrets 强制；scripts/install-hooks.sh 启用）
docs/     live-vs-kit.md（与线上差异）  test-evidence.md（测过什么）  tuning.md（fq / BBR / 跳跃间隔 / REALITY 备用 / 冷备 / 回程监测）
```

## 已知限制

见 [`docs/test-evidence.md`](docs/test-evidence.md) 的“未覆盖”一节。要点：仅 x86_64；WARP deb 校验值只钉了 Ubuntu 24.04(noble)；acme.sh 钉在 3.1.6（线上是 3.1.7）；真实证书签发、WARP 注册、全新 VPS 上的完整一键部署只能在真实服务器上验证（本机无 systemd 容器时 `test-container.sh` 也跑不了，见 test-evidence）。
