> [!NOTE] 历史归档参考（对应早期 Xray/单功能拆分期，已被现行 sing-box 1.14.4 单进程架构替代，请优先阅读 docs/maintenance.md）

# 维护参考（当前架构：sing-box 1.14.4 单进程）

> **2026-11-26 起**：新装与重装的服务端内核仅为 **sing-box 1.14.4**（`skyline-box.service`，配置 `/usr/local/etc/sing-box/config.json`），全面下线 Xray。HY2 主力、可选 VLESS+WS、按需 REALITY、Salamander 冷备入站均在同一进程。Google 出口已拆成 `--gemini-exit` / `--google-exit` / `--translate-exit`（默认 `direct`，送中机常用 `warp-v6`；`--translate-exit` 默认 `inherit`）。旧的 `--google-via-warp` 仅在未显式指定新参数时映射为送中机方案 B。服务端默认 `--quic-reject global`、`--ipv4-only-direct auto`。需要 Chrome 内置翻译时用 `--clean-landing`，单台送中机不能保证该接口可用。Rithmic/ATAS 服务端永直出。下文若仍出现 Xray 主栈、`sb-reality.service` 或一刀切 `--google-via-warp` 的叙述，视为历史验收记录，不能覆盖 [README](../../README.md) 与 [AGENTS.md](../../AGENTS.md)。


根AGENTS.md与README.md覆盖下列历史默认及状态说明。旧字段兼容只表示可以离线解析，不表示允许接管旧主机。v2已经统一源码命名，但不允许直接覆盖旧安装；必须先阅读migration-v2.md。

# AGENTS.md — 给 AI / 自动化代理的部署手册

本仓库是 **skyline-relay**（个人代理工具包）的可复现部署工具包。你（AI）按下面步骤做，在一台全新的 VPS 上能得到和作者线上一致的结果。
人类说明见 `README.md`（中文）。**不要凭记忆重写脚本**——所有命令都在仓库里，直接运行。

## 0. 这个工具包部署什么

**`./deploy-skyline.sh --ssh-port <端口>` 一条命令装下面全部（默认值 = 作者线上状态）**，结束时自动跑 `verify-skyline.sh` 和 `gen-clients.sh`（输出 `/root/skyline/clients`，600）。

- Xray (钉死 26.10.21) 的 **Hysteria2 入站，UDP 443 + 备用 UDP 24443**，masquerade 反代真实 HTTP/3 站点（默认 `https://www.wikipedia.org`）；端口跳跃 **UDP 25000-29999 → 443**（nft `inet skyline_nat`）；证书用 acme.sh + Let's Encrypt (tls-alpn-01，占用 TCP 443 一瞬间)。
- **AI 站点**（`config/ai-domains.txt`）：TCP 走本机 **Cloudflare WARP 代理 127.0.0.1:40000**；UDP 直接丢弃（WARP SOCKS 不支持 UDP，逼客户端回落 TCP）。**fail-closed**：WARP 挂了 AI 站点就不通，绝不回落 direct。
- **可选 `--google-via-warp`（默认关）**：Google 全家（`config/google-domains.txt`，含 googleapis/gstatic/gvt1/youtube/android/gmail 等，Gemini/Play 用）同样 TCP→WARP、UDP/QUIC 丢弃、fail-closed。用于服务器 IP 被 Google 判成大陆（www.google.com 跳 google.com.hk、手机 Gemini 提示地区不可用）的机器，见第 4 节。
- 其余流量 direct；私网 IP 一律 block。
- nftables **默认拒绝**入站（只放行 SSH 高位端口、TCP 443、UDP 443；可选备用 UDP 端口）、Fail2ban（sshd + recidive）、BBR、logrotate。
- SSH 改到随机高位端口（先并存 22，确认后再关）。
- 可选：固定 SOCKS5 上游给 Claude/Anthropic；可选：TCP 443 上的订阅端点（随机 token 路径）。
- **显式选择才新增** REALITY（`--with-reality`）：TCP 443 上的 VLESS+REALITY(Vision) 节点，伪装 `addons.mozilla.org`，uuid/密钥/shortId 自动生成，**由 sing-box（钉死 1.14.4，`sb-reality.service`，配置 `/etc/sing-box-reality/config.json`）提供，不是 Xray**。
  路由与 HY2 相同（AI 域名 UDP reject / TCP→WARP / 其余 direct）。与 `--with-subscription` 互斥（都要占 TCP 443；只给 `--with-subscription` 时 REALITY 自动关闭）——除非用 `--reality-port` 把 REALITY 挪走。
- 另外一键包含：sysctl 调优（BBR + UDP 缓冲 `99-skyline-*`）、unattended-upgrades（仅安全更新、不自动重启、不动 cloudflare-warp）、SSH 加固（转发关闭、MaxAuthTries 等；**密码登录不动**）、证书到期告警 timer、`renew-cert.sh`（续期时停/启 `sb-reality`/`skyline-sub`）、WARP 看门狗。
- 默认值（备用端口 24443 / 跳跃 25000-29999；REALITY 默认关闭）只在**全新部署**（无 `/root/skyline/state.env`）时生效；对应的关闭开关：`--no-fallback` `--no-hop` `--no-reality`。

## 1. 硬性规则（不要违反）

1. **不要把任何真实 IP / 密码 / token / 密钥 / 真实域名写进仓库、commit、issue、日志回复。** 密码由 `deploy-skyline.sh` 在服务器上生成并存 `/root/skyline/secrets`（600）。仓库里只有占位符与文档保留地址（203.0.113.0/24、example.com）。
2. **脱敏扫描必须通过才能 commit / push，没有例外。** 每个新 clone 先运行一次 `scripts/install-hooks.sh`（设置 `core.hooksPath=.githooks`）：`pre-commit` 跑 `scripts/scan-secrets.sh --tree-only`，`pre-push` 跑工作树扫描 + 对即将推送的提交跑 `scan-secrets.sh --range`（diff、提交信息、`.scan-extra` 字面量、敏感文件名）。推送前再手动跑一次完整的 `scripts/scan-secrets.sh`（含全部 git 历史）。不得用 `--no-verify` 绕过。
   在仓库根目录维护 `.scan-extra`（已 gitignore，**永远不要提交**）：逐行写入所有真实服务器 IP、对应 sslip 域名（点分与短横线两种写法）以及其它真实域名/字面量。提交信息同样不得含真实 IP/域名。
3. **不要运行会改动用户本地路由器 / OpenClash / 手机的命令**（不要用 uci、不要 ssh 路由器）。客户端只需要你把生成的文件/订阅 URL 交给用户。
4. **默认不动 SSH 密码登录**；只有用户明确要求“仅密钥登录”时才加 `--key-only`（见下方“仅密钥登录”）。不要对 SSH 高位端口做裸 TCP 探测（会触发 Fail2ban/日志噪音）；需要确认就用 `ssh`。
5. 改 SSH 端口时**永远先保 22 并存**，确认新端口能登录后再 `--close-ssh22`。
6. 先 `--dry-run`，再真跑。线上只读核对用 `scripts/test-live-diff.sh`。

7. **REALITY 服务端必须用 sing-box，不要改回 `xray@reality`。** Xray 26.10.21 的 REALITY 服务端会拒绝 sing-box 1.14.4 客户端（手机 NetProxy 用的就是 sing-box）：
   客户端报 `reality verification failed`，服务端报 `authentication failed or validation criteria not met`；参数完全相同的 Xray 客户端却能连上，换 fingerprint 也没用。
   所以 `deploy-skyline.sh` 只对已验收v2状态或空白新机安装sing-box；不会接管、停用或删除旧REALITY。旧安装必须先独立迁移评审；`verify-skyline.sh` 用 **sing-box 客户端和 xray 客户端各连一次** REALITY 入站（回环到公网 IP:443）并要求 AI 域名 `warp=on`——不要删掉其中任何一个客户端的检查。
   HY2 仍由 Xray 提供，不受影响。

## 2. 前置条件（缺一不可，先向用户确认）

| 项 | 要求 |
|---|---|
| 系统 | Ubuntu 22.04 / 24.04 或 Debian 12，**x86_64**，root，systemd 运行中（不是无 systemd 的容器） |
| 云厂商安全组 / 面板防火墙 | 放行 **TCP SSH_PORT**（你选的新端口）、**TCP 443**、**UDP 443**；仍保留 TCP 22 直到切换完成。可选备用端口再加 UDP 24443 |
| 出站网络 | 能访问 GitHub、acme-v02.api.letsencrypt.org、pkg.cloudflareclient.com、Cloudflare WARP（UDP 443 MASQUE） |
| 域名 | 默认使用 `<IP用-连接>.sslip.io`，无需自备；想用自己的域名需 A 记录已指向服务器（`--domain`） |
| 服务器上 443 | 部署时 TCP 443 必须空闲（acme tls-alpn-01 要用）。已有 nginx 等先停 |

SSH_PORT 选一个 1024–65535 的随机端口（不要 22/443），或不传让脚本随机选。

## 2.5 Bootstrap：只有「IP + root 密码」时的完整流程（从你的工作机/box 出发）

前提：用户已在云面板放行 TCP 22、TCP 443（以及你选的 SSH 高位端口）、UDP 443、UDP 24443、UDP 25000-29999。密码只通过环境变量传，**不要**写进命令行、仓库、日志或回复。

```bash
# 0) 取仓库（私有仓库，gh 已登录）。clients/ 与密码都不要放进仓库目录里提交
gh repo clone <OWNER>/skyline-relay /workspace/skyline-relay && cd /workspace/skyline-relay
IP=<服务器IP>; P=40022                       # P: 新 SSH 端口，1024-65535，不要 22/443，也不要在 25000-29999(跳跃段)
export SSHPASS='<root 密码>'                 # 只放环境变量；用完 unset SSHPASS
SSHO="-o StrictHostKeyChecking=accept-new"

# 1) 装公钥（之后可不再用密码；是否关闭密码登录见下方 --key-only，默认不关）。需要 sshpass（apt-get install -y sshpass）
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
sshpass -e ssh-copy-id $SSHO -i ~/.ssh/id_ed25519.pub root@$IP

# 2) 拷仓库到服务器（不含 .git / out / clients / 任何本地秘密）
tar czf - --exclude=./.git --exclude=./out --exclude=./clients . | ssh $SSHO root@$IP 'mkdir -p /root/skyline-relay && tar xzf - --no-same-owner -C /root/skyline-relay'

# 3) 阶段 A：部署（几分钟；放到后台并落日志，防止断线）。此时 22 与 $P 并存
ssh root@$IP "cd /root/skyline-relay && nohup ./deploy-skyline.sh --ssh-port $P > /root/skyline-deploy.log 2>&1 &"
ssh root@$IP 'tail -f /root/skyline-deploy.log'      # 看到「部署完成，全部检查通过」/[FATAL]；Ctrl-C 退出 tail 不影响部署
#    重跑安全（幂等）。dry-run 预览：./deploy-skyline.sh --dry-run --ssh-port $P

# 4) 阶段 B：用真实 ssh 确认新端口可登录，再关 22
ssh $SSHO -p $P root@$IP true && ssh -p $P root@$IP 'cd /root/skyline-relay && ./deploy-skyline.sh --ssh-port '$P' --close-ssh22'

# 5) 验证（deploy 已自动跑过；这里再显式跑一遍并看结尾 PASS/FAIL 汇总，必须 0 FAIL）
ssh -p $P root@$IP '/root/skyline/verify-skyline.sh --local'

# 6) 取客户端文件（600，含密码；目录放仓库之外或 .gitignore 内；除非用户要求，不要把内容贴进聊天）
umask 077; mkdir -p ~/skyline-clients && scp -P $P -r root@$IP:/root/skyline/clients/. ~/skyline-clients/ && chmod 600 ~/skyline-clients/*
unset SSHPASS
```

- 产物：`openclash.yaml`（电脑普通版）、`RITHMIC_PIN=1` 时另有 `openclash-rithmic.yaml`（电脑行情优化版：独立 `Rithmic` select 组，规则指向该组）、`singbox.json`（手机 NetProxy，不含 Rithmic 规则）、`hy2.txt`/`hy2.b64`（hy2 链接 + REALITY `vless://` 链接）。把文件交给用户，**不要自己动用户的路由器/手机**。
- 之后任何端口/选项变化，都要让用户**重新导入**新的配置/订阅。
- 汇报时说明：哪些是 verify 实测通过的（REALITY：sing-box 与 xray 客户端各一次、AI 域名 warp=on；HY2：sing-box 客户端 443/24443），哪些没测（例如用户本地网络到服务器的链路、云面板是否放行跳跃段 UDP）。

## 3. 端到端步骤（分步细节）

```bash
# 在服务器上（root）
apt-get update && apt-get install -y git   # 或用 scp/rsync 把本仓库传上去
git clone <本仓库地址> /root/skyline-relay && cd /root/skyline-relay      # 私有仓库用 deploy key / token，别把 token 写进命令历史
./scripts/test-local.sh                    # 可选：服务器上能跑的本地检查
./deploy-skyline.sh --dry-run --ssh-port 40022                      # 只渲染 + xray -test + nft -c，不改系统
./deploy-skyline.sh --ssh-port 40022                                # 真部署（阶段 A：SSH 22 与 40022 并存）
```

脚本结束时会打印：SERVER_IP、域名、SSH 端口、需要放行的安全组端口、内置 `verify-skyline.sh` 的结果（全 PASS 才算成功，退出码 0）。

**阶段 B（用户确认新端口可登录后）**：

```bash
ssh -p 40022 root@<服务器IP> true          # 用户/你确认能登录（这是一次真实 ssh，不是裸 TCP 探测）
./deploy-skyline.sh --ssh-port 40022 --close-ssh22   # 关闭 22（sshd + nftables 同步）
```

如果你是通过新端口 40022 连进来跑 deploy，脚本检测到 `SSH_CONNECTION` 的服务端口等于新端口，会自动进入关闭 22 的流程。

**阶段 C：客户端配置**

```bash
./gen-clients.sh --out /root/skyline/clients       # 在服务器上，自动读取 state.env/secrets
# 产物: openclash.yaml [/ openclash-rithmic.yaml（RITHMIC_PIN=1）] / singbox.json / hy2.txt / hy2.b64   （含密码，600，勿提交；deploy 结束时已自动生成一份在 /root/skyline/clients）
```

- OpenClash：把 `openclash.yaml` 交给用户上传（或用订阅 URL）；已用 `mihomo -t` 校验。组名 `PROXY`，`MATCH,PROXY`，AI 域名 UDP `REJECT`，VPS IP/域名 `DIRECT`（防环路）。
- NetProxy (sing-box)：`singbox.json` 是 `{"outbounds":[...]}` 节点；订阅用 `sub add <名称> <URL>`。
- 其它：`hy2.txt` 是 `hysteria2://` 链接，`hy2.b64` 是 base64（v2rayN 类）。
- **订阅端点（可选，默认关闭）**：部署时加 `--with-subscription`，在 TCP 443 上提供
  `https://<域名>/<随机token>/{openclash.yaml,openclash-rithmic.yaml,singbox.json,hy2.b64}`（优化版仅 RITHMIC_PIN=1 时存在）（只这几个文件，其它一律 404，不打访问日志，不开新端口；HY2 用 UDP 443 不冲突）。URL 在部署输出里打印，**把它当密码对待**，只交给用户本人。
- **带宽（HY2 客户端）**：`--up-mbps N --down-mbps N`（`deploy-skyline.sh` 或 `gen-clients.sh`；记入 state.env 的 `UP_MBPS`/`DOWN_MBPS`，默认 100/300）会写进 yaml 的 `up:`/`down:` 和 json 的 `up_mbps`/`down_mbps`，客户端据此用 Brutal 定速。**任一为 0 = 都不写**，客户端用 BBR——线路不限速、或不知道真实带宽时用 0（声明得比真实带宽大会在丢包线路上自我拥塞，声明小则白白限速）。只改客户端文件，不动服务端，改后在服务器上重跑 `gen-clients.sh --out /root/skyline/clients` 即可。
- **服务商名 / 交付文件名（`--provider NAME`，记入 state.env 的 `PROVIDER_NAME`；只允许字母数字 . _ -）**：节点名加前缀 `NAME-`（如 `NAME-HY2-WARP`、`NAME-VLESS-REALITY`；地区交付请配合 `--node-name HY2-LA-WARP` + `CLASH_REALITY_NAME=VLESS-REALITY-LA`），并在输出目录额外生成 `NAME.yaml` / `NAME.json` / `NAME-hy2.txt`（与 `openclash.yaml` / `singbox.json` / `hy2.txt` 内容相同，600），发给用户时用这些带服务商名的文件，用户一眼分得清是哪台。规范文件名不变；`--publish` 订阅端点目录不加副本。多台服务器的订阅不合并，各发各的。
- 把产物交给用户即可，**不要**自己去改用户路由器。

## 4. 可选操作

| 需求 | 命令 |
|---|---|
| Claude/Anthropic 固定走一个 SOCKS5 上游（fail-closed） | `./deploy-skyline.sh ... --static-socks HOST:PORT[:USER:PASS]` 或 `tools/set-static-socks.sh HOST PORT [USER PASS]`；撤销 `--remove` |
| 备用 HY2 端口（默认 24443，确认 443 稳定后可删） | `--no-fallback` 不开；删除用 `tools/drop-fallback.sh` |
| 测试/无公网环境，不申请证书 | `--skip-cert`（自签名；客户端需 insecure，仅测试） |
| 不装 WARP | `--skip-warp`（AI 站点会不可达=fail-closed） |
| 不动 SSH | `--skip-ssh` |
| 仅密钥登录（关闭 SSH 密码登录；**用户明确要求才做**） | `./deploy-skyline.sh --key-only`（恢复：`--no-key-only`） |
| 轮换全部客户端凭据（旧订阅/旧配置立刻失效；端口/SNI/证书/SSH/WARP 不变） | 在服务器上 `tools/rotate-secrets.sh`（可加 `--prune` 只留本次备份）；失败自动回滚，手动还原 `tools/rotate-secrets.sh --rollback /root/skyline-backup-<时间>`。之后把 `/root/skyline/clients/` 新文件交给用户，旧凭据在服务端被拒 |
| 回滚配置文件 | `tools/rollback.sh --list` / `tools/rollback.sh <备份目录名>` |

### 额外放行端口（同机其它服务，如测速端）
- 防火墙是默认拒绝的 `inet skyline`，**不要手工 `nft add rule`**（重跑 `deploy-skyline.sh` 会整表重建并丢掉）。用 `./deploy-skyline.sh --extra-tcp-ports 9527 --extra-udp-ports 9527`（逗号分隔，可多个）；记入 state.env 的 `EXTRA_TCP_PORTS` / `EXTRA_UDP_PORTS`，之后不带参数重跑会保持；`--no-extra-ports` 清空。
- 校验：端口合法；TCP 不能是 SSH 端口；UDP 不能落在端口跳跃段内。`verify-skyline.sh` 会逐项断言规则在 nft 里；头部也会显示。云厂商面板防火墙另需自己放行。
- 规则不限来源 IP（用户家宽 IP 会变）；服务自身必须有认证。
- **不需要常开的测速端**（如 tracewing 9527）不要放进 EXTRA，改用 `tools/speedtest-port.sh`：
  - `--setup --port N --service S` 一次性接管：移出 EXTRA，服务 disabled，nft 不放行。
  - `--open [--minutes 120]` 临时窗口：运行时规则加到点自动 `--close`。
  - `--close` / `--status` 关闭或查看。
  - 见 docs/tuning.md §5c。traceroute 回包依赖 `established,related` + 已放行的 ICMP `time-exceeded`（限速 20/s，见 nftables 模板）。

### REALITY 换端口（`--reality-port N`，默认 443）
- 何时用：某运营商对本机 TCP 443 的 SYN-ACK 被丢（例：某 VPS 上某运营商访问 443/tcp 不通，HY2 的 UDP 443 不受影响）。`./deploy-skyline.sh --ssh-port <端口> --close-ssh22 [--key-only] --reality-port 8443`；记入 state.env 的 `REALITY_PORT`，之后不带参数重跑保持；改回 `--reality-port 443`。
- 渲染进：sing-box 入站 `listen_port`（REALITY 回源目标仍是 `<dest>:443`）、nft `inet skyline` 额外一条 `tcp dport N ... comment "reality (REALITY_PORT)"`、`verify-skyline.sh`（监听/nft/探测/sing-box+xray 端到端都用新端口）、`gen-clients.sh`（yaml/json/vless 链接端口）。
- **TCP 443 在 nft 里保持放行**（按设计：acme tls-alpn-01 签发/续期要用；挪走后 443 平时没有监听，只在续期时短暂由 acme 占用）。
- 校验：不能是 22/SSH 端口/WARP 本地 40000/`EXTRA_TCP_PORTS` 里的端口。REALITY 不在 443 时可与 `--with-subscription`(443) 共存。
- 改完端口：云厂商面板防火墙放行新端口；客户端必须重新导入新生成的文件（旧 443 节点会超时）。凭据不变。

### Google 全家走 WARP（`--google-via-warp`，默认关）
- 何时用：服务器 IP 被 Google 地理库判成中国大陆（直连 `https://www.google.com/` 302 到 `google.com.hk/...hkredirect`，手机 Gemini App 提示所在地区不可用，Play 区域检查失败）。用户不想/不能去 Google 提交 IP 更正时，让 Google 出口改为 WARP。
- 命令：`./deploy-skyline.sh <原参数> --google-via-warp`；记入 state.env 的 `GOOGLE_VIA_WARP=1`，之后不带参数重跑保持；`--no-google-via-warp` 关闭（关闭时渲染与从前逐字节一致）。不轮换凭据、不改端口，客户端文件不变（路由完全在服务端）。
- 渲染：Xray 与 sing-box 都在 AI 规则**之后**追加两条：Google 域名 UDP → `block`/`reject`，TCP → `warp-official`。没有 balancer/回落：WARP 挂了 Google 就不通（fail-closed，不会悄悄回到会被判成大陆的直连 IP）。
- UDP/QUIC：WARP SOCKS 不支持 UDP，所以 Google 的 QUIC(UDP 443) 在服务端被丢弃，Chrome/Gemini/Play 会回落到 TCP(HTTP/2)，再走 WARP。客户端不需要改（OpenClash 的 UDP REJECT 只列 AI 域名；Google QUIC 到服务端后被丢，客户端自动回落）。
- 域名清单是显式文件而不是 geosite：sing-box 1.12+ 已删除 geosite，两核共用一份清单才能逐字节比对。新增 Google 域名时改 `config/google-domains.txt` 后重跑 deploy。
- 校验：`verify-skyline.sh` 按 `GOOGLE_VIA_WARP`（state 缺失时从线上 Xray 配置推断）断言两核规则存在/不存在、WARP 域名清单 = AI + Google；端到端在每条 REALITY / HY2 客户端路径上要求 `www.google.com` **不**跳 google.com.hk/hkredirect、`connectivitycheck.gstatic.com/generate_204` 返回 204、`gemini.google.com` 2xx/3xx；另给一行“本机直连 Google 是否跳 hk”的参考基线。
- 注意：WARP 出口 IP 也可能被 Google 风控（验证码/限流）；这只解决“地区”判定，不保证账号不被限制。

### 可选调优：长连接保活 / TCP sysctl / Rithmic 钉死（默认全关）
- 三个开关互相独立，默认全部关闭；不开时渲染与没有这些功能时逐字节一致（`scripts/test-local.sh` 对比基线提交断言）。不用 Rithmic 的部署什么都不用做。
  | 开关（state.env） | 作用 | 生效方式 |
  |---|---|---|
  | `--stream-tune`（`STREAM_TUNE`） | 通用：Xray `policy.connIdle` 300→1800s、direct 出站 keepalive 30s/15s；sing-box 入站 keepalive 60s/15s（降低空闲长连接心跳频率，减少可被统计的周期性特征）、direct 出站 30s/15s | 重启 xray + sb-reality（各断几秒） |
  | `--tcp-tune`（`TCP_TUNE`） | 通用：`/etc/sysctl.d/99-skyline-tcp.conf`（slow_start_after_idle=0、mtu_probing=1、keepalive 300/30/5、notsent_lowat、16MB rmem/wmem 上限） | 只 `sysctl`；启用前的值存 `/root/skyline/tcp-tune.orig`，关闭时恢复 |
  | `--rithmic-pin`（`RITHMIC_PIN`） | Rithmic/ATAS 专用：`config/direct-pin-domains.txt` + `direct-pin-cidrs.txt` 两核钉死 direct，排在 AI/Google→WARP 之前；`gen-clients.sh` 另出电脑优化版 `openclash-rithmic.yaml`（独立 `Rithmic` select 组，规则指向该组；普通版与手机 json 不变） | 重启 xray + sb-reality |
- 新部署：`./deploy-skyline.sh <原参数> --stream-tune --tcp-tune --rithmic-pin`（按需选）；之后不带参数重跑保持；`--no-*` 关闭。
- 已部署机器单独开关（不动 sshd/fail2ban/nft/证书/WARP；先看再改，失败自动回滚，改前备份到 `/root/skyline-backup-streamtune-*` / `/root/skyline-backup-tcptune-*`）：
  - 查看将变化的项：`tools/apply-stream-tune.sh --check [--rithmic-pin ...]`
  - 开启：`tools/apply-stream-tune.sh --apply --stream-tune --tcp-tune --rithmic-pin`（或 `--all`）
  - **一键关闭并恢复默认**：`tools/apply-stream-tune.sh --disable`（三项全关：去掉 connIdle/keepalive 与钉死规则、删 `99-skyline-tcp.conf` 并恢复 sysctl；之后重新生成客户端文件，优化版会被删除）
  - 单项：`--no-rithmic-pin` / `--no-tcp-tune` / `--no-stream-tune`，不写的项保持 state.env 当前值。不带任何选项的 `--apply` 兼容旧用法 = `--stream-tune`。
- 兼容：旧版 state.env 只有 `STREAM_TUNE=1`（当时一并包含钉死与 sysctl）时，自动视为三项全开，已部署机器行为不变；旧版写在 `99-skyline-net.conf` 里的 TCP 行在下次 deploy / apply 时移到 `99-skyline-tcp.conf`（或随 `--disable` 删除）。
- 校验：`verify-skyline.sh` 分别断言三项（state 缺失时从线上配置推断）。清单按公开登记资料交叉核对，原始来源变更记录保留于Git历史。

### 可选调优 2：fq flow_limit / HY2 带宽(BBR) / 跳跃间隔 / REALITY 备用目标 / Salamander 冷备 / 回程监测
- 全部独立开关，默认值都是"安全、不改变线上行为"；不开时服务器渲染与基线逐字节一致（`scripts/test-local.sh` 断言）。细节、取舍与实测见 [docs/tuning.md](../tuning.md)。
  | 开关（state.env） | 默认 | 作用 | 已部署机器单独开关（VPS 上 root；先备份到 `/root/skyline-backup-<项>-<时间>`，失败自动回滚） |
  |---|---|---|---|
  | `--fq-flow-limit N`（`FQ_FLOW_LIMIT`） | 0 = 不动（内核 100） | systemd oneshot `skyline-fq-tune` 把默认路由网卡上的 fq 每流队列调到 N（推荐 1000）；mq 根若是内核默认 `0:` 句柄会先改成 `1:`（计数器随之清零）。不重启代理 | `tools/apply-fq-tune.sh --check` / `--apply 1000` / `--disable`（恢复 100） |
  | `--rps-tune`（`RPS_TUNE`） | `0` = 不动 | 多 vCPU 且网卡 RX 队列少于核数时开启 RPS 多核收包（`rps_flow_cnt` 取不超过 `32768 / 队列数` 的最大 2 的幂，对齐内核 `roundup_pow_of_two`）+ `netdev_budget=600`/`netdev_budget_usecs=4000`；单核或硬件多队列 RSS 自动跳过。不重启代理 | `tools/apply-rps-tune.sh --check` / `--apply` / `--disable`（归零并恢复原 sysctl） |
  | `--up-mbps/--down-mbps`（`UP_MBPS/DOWN_MBPS`） | **0/0** = 客户端不写 up/down → BBR | >0 = 客户端 Brutal 定速。服务端不强制 Brutal（Xray hysteria 入站不设 up/down），所以由客户端决定 | 改 state.env 后 `gen-clients.sh` 重新生成客户端 |
  | `--hop-interval`（`HOP_INTERVAL`） | `30` | 必须是纯整数。旧的 `20-60` 字符串区间已废弃（会回落到 `30`），禁止再写入 yaml。只影响客户端文件 | 改 state.env 后重新生成客户端 |
  | `--reality-dest-backup HOST`（`REALITY_DEST_BACKUP`） | 空 | 只记录备用伪装目标，不切换 | `tools/switch-reality-dest.sh --check [HOST]` / `--record HOST` / `--apply [HOST] --yes`（重启 sb-reality，REALITY 断几秒；原目标变备用；之后必须重新生成客户端） |
  | `--salamander-port N`（`SALAMANDER_PORT`）+ `SALAMANDER_ENABLE` | 空 / 0 | HY2+Salamander 混淆冷备：独立服务 `xray-salamander`、独立配置 `salamander.json`（路由/出站与主 xray 相同）。只给端口 = 准备：服务 disabled、端口无监听、nft 不放行。主 xray 完全不动 | `tools/salamander.sh --status` / `--prepare [--port 20443]` / **`--enable`** / `--disable` |
  | `SPEEDTEST_PORT` / `SPEEDTEST_SERVICE` | 空 / `tracewing` | 同机测速端默认关闭；只开运行时窗口，到点自动关 | `tools/speedtest-port.sh --status` / `--setup --port N --service S` / `--open [--minutes N]` / `--close` |
  | `CLIENT_AUTO_GROUP` / `CLIENT_HEALTH_URL` | `1` / `http://www.gstatic.com/generate_204` | yaml 多出 `<Provider>-AUTO` url-test 组（仅 HY2 节点，`tolerance: 50`，`interval` 默认 300s），放在 PROXY 首位；原节点与手选保留。json 不加分组（NetProxy 用自带 Auto） | 改 state 后重新生成客户端 |
  | `REALITY_PQ_TEST` | `0` | `1` = yaml 另加 `<REALITY 名>-PQ-TEST`（`support-x25519mlkem768: true`），只进手选 | 先实测服务端 MLKEM 握手，再开 |
  | `REALITY_CLIENT_PQ`（`--reality-client-pq`） | `0` | `1` = 主 REALITY yaml 节点也带 `support-x25519mlkem768: true`（mihomo 默认会剥掉 MLKEM，ClientHello 与真实 Chrome 不一致；sing-box json 不支持，不变）。节点名不变 | 改 state 后重新生成客户端；OpenClash 需重导 yaml |
  | `CLASH_LAYOUT` | `classic` | `plain` = yaml：节点名去前缀、组名 `AUTO` 仅含 HY2、PQ 名 `-PQ`；REALITY 基名仍与 json/链接共用 `CLASH_REALITY_NAME` | 想要简洁 yaml 命名时 |
  | `CLASH_REALITY_NAME` | 空 | **yaml / json / 分享链接共用**的 REALITY 基名（空 = `VLESS-REALITY`；带 `--provider` 时 json/链接为 `<Provider>-<此名>`，plain yaml 无前缀）。PQ = `<此名>-PQ`（plain）或 `<此名>-PQ-TEST`（classic） | 按地区命名，如 `VLESS-REALITY-LA`。**以后生成订阅必须规范命名，禁止无故出现 SKYLINE**（除非用户把 SKYLINE 显式写进本变量或 `--node-name`） |
  | `--route-monitor --monitor-targets A[,B]`（`ROUTE_MONITOR`、`MONITOR_TARGETS`、`MONITOR_CALENDAR`、`MONITOR_KEEP_DAYS`） | 关 | 每晚（默认 `*-*-* 21:00:00 Asia/Shanghai`）nexttrace（sha256 钉死）路由 + MTR 报告 + ping 60 次 + fq/UDP 计数快照 + warp-svc RSS/PSS/Swap（`warp-mem.tsv`，只记录不重启）；Nice 10 + idle IO；日志 `/root/skyline/monitor/<北京日期>.log`（600）+ `summary.tsv`，保留 30 天 | `tools/route-monitor.sh --status` / `--enable --targets A[,B]` / `--run-now` / `--disable` |
- 规则：
  - 监测目标用用户所在城市运营商的**稳定** DNS/骨干 IP（ICMP 要能回）；**不要用用户家宽 IP**；目标只写进 VPS 的 state.env，不进仓库、不进报告。
  - 冷备默认保持关闭，只有主节点被 QoS/封锁时由用户决定启用；启用后云面板防火墙也要放行该 UDP 端口。客户端冷备文件 `*-hy2-salamander.yaml/.json/.txt` 节点名带 `STANDBY`，`--publish`（订阅端点）不会发布它。
  - 不要未经用户同意切换线上 REALITY 目标；切换必须重新下发客户端。
  - `verify-skyline.sh` 有一节"fq / Salamander 冷备 / 回程监测 / REALITY 备用目标"按 state 断言以上各项（冷备关闭时断言无监听、无 nft 规则、未自启）。

### 仅密钥登录（`--key-only`）

- 写 `/etc/ssh/sshd_config.d/05-key-only.conf`（`05-` 排在其它 drop-in 前面，sshd 先到先得）：`PasswordAuthentication no`、`KbdInteractiveAuthentication no`、`PermitRootLogin prohibit-password`。
- 选择记入 `/root/skyline/state.env` 的 `KEY_ONLY=1`：之后不带参数重跑 `deploy-skyline.sh` 会保持；`--no-key-only` 才恢复密码登录。默认（不加参数）完全不动密码登录。
- 安全闸（任一步不满足就回滚/拒绝，不会把自己锁在门外）：
  1. `/root/.ssh/authorized_keys` 必须存在且含至少一条有效公钥，否则**拒绝**启用，不改 sshd；
  2. 重载 sshd 前用 `systemd-run` 挂 180 秒自动回滚定时器（恢复原 drop-in、清理测试公钥、重载 sshd）；
  3. 重载后 `sshd -T` 必须显示密码/键盘交互登录已关；再用临时密钥对本机开一条**全新** SSH 会话必须成功，并确认密码登录被拒；
  4. 全部通过才取消定时器；任何一步失败立即回滚并报错退出。临时测试公钥无论成败都会删除。
- 启用前，先从你自己的机器用密钥登录一次确认（`ssh -o PreferredAuthentications=publickey ...`）。
- `verify-skyline.sh` 按 `KEY_ONLY` 断言 `sshd -T`（key-only：密码/键盘交互 no、root 仅密钥；否则密码登录保持 yes），`05-key-only.conf` 参与逐字节漂移对比；`scripts/test-live-diff.sh` 同理（只读）。老机器 state 里没有 `KEY_ONLY` 时，verify 按该文件是否存在推断。

## 5. 验证与排错

- 全量校验（服务器上）：`./verify-skyline.sh --local`（对期望渲染结果做逐文件漂移比对 + 服务/端口/路由断言）。
- 从你的机器只读核对：`scripts/test-live-diff.sh <ssh别名>`。
- 动态 fail-closed 测试（**会短暂停止 warp-svc**，别在有人在用的线上跑）：`./verify-skyline.sh --local --fail-closed-test`。
- 失败时：看脚本输出的 `[FATAL]` 行；所有被覆盖的配置备份在 `/root/skyline/backup/<时间>/`；同一已验收v2安装在授权范围内重跑才有幂等保证；旧安装会被安全闸拒绝。
- **排障清单**：
  1. **改过端口后某节点超时 → 客户端必须重新导入新订阅/配置**（曾有手机留着旧的 35443 REALITY 节点，服务端早已是 443）。
  2. REALITY 不通：`journalctl -u sb-reality -n 50`。`processed invalid connection` = 连接到了但认证没过（uuid/公钥/shortId/SNI 不符或扫描器）；没有任何日志 = 包没到。
  3. 包没到：看云厂商面板的网络检测(netCheck)/安全组；服务器上 `tcpdump -ni any 'tcp dst port 443 and tcp[tcpflags] & tcp-syn != 0'` 看有没有 SYN。
  4. HY2 不通：先试 24443；确认 UDP 443/24443/25000-29999 在云安全组放行。
  5. 不要把 REALITY 配回 Xray（硬性规则 7）。
- 常见坑：安全组没放行 UDP 443（HY2 不通）；TCP 443 被占用（证书失败）；provider 防火墙拦了新 SSH 端口（所以才保留 22 并存）；Ubuntu 24.04 的 `ssh.socket` 会让 Port 配置失效（脚本已处理）。

## 6. 版本钉死

`config/versions.env`：Xray 版本 + zip/二进制 sha256；sing-box 版本 + tar.gz/二进制 sha256（REALITY 或 WS 需要时安装，REALITY 默认关闭）；WARP deb 版本 + sha256（仅 noble amd64）+ 仓库密钥指纹；acme.sh 钉到 git commit + 脚本 sha256（用 `scripts/pin-acme.sh <版本>` 重新生成）。升级版本 = 改这个文件 + 跑 `scripts/test-local.sh`。

## 7. 开发者/修改本仓库时

- 所有服务器上的文件都来自 `templates/*.tpl`（`@@VAR@@` 占位符；空值整行删除；有未替换占位符直接失败）。**不要在 deploy-skyline.sh 里内嵌文件内容**。
- 改完跑：`./scripts/test-local.sh`（shellcheck、渲染矩阵 + 一键默认全栈断言 + xray -test + nft -c、mihomo -t、订阅端点冒烟、脱敏扫描）。
- 有 root + debootstrap + systemd-nspawn 时再跑 `sudo scripts/test-container.sh`（全新 Ubuntu 24.04 容器完整部署 + 重跑幂等 + 关 22）。
- 新 clone 先 `scripts/install-hooks.sh`；提交/推送前 `./scripts/scan-secrets.sh` 必须通过（钩子会强制，见硬性规则 2）。

## 审计修复项（2026-10 首次审计；全部默认「行为不变」，按需开启）
| 变量（deploy 选项） | 默认 | 作用 | 线上应用 |
|---|---|---|---|
| `CERT_RENEW_AT`（`--cert-renew-at HH:MM`） | `04:07` | 证书续期 cron 每天一次、按**北京时间**换算到服务器本地时区（旧版每天 4 次，其中一次落在北京晚高峰；acme.sh 只在到期前 30 天才真正续期并重启服务） | `tools/apply-host-tune.sh --apply`（只改 crontab） |
| `CLIENT_HEALTH_INTERVAL` / `CLIENT_HEALTH_TIMEOUT`（`--client-health S,MS`） | `300` / `3000` | 定版 AUTO(url-test) 只写 `interval` + `tolerance: 50`；timeout 仅保留兼容校验 | 重新生成客户端 |
| `MONITOR_GEOIP`（`--monitor-geoip 0`） | `1` | `0` = nexttrace `-d disable-geoip`，不把每跳 IP 发给第三方 GeoIP API | `tools/route-monitor.sh --enable --geoip 0` |
| `MONITOR_RANDOM_DELAY`（`--monitor-random-delay S`） | `0` | 监测定时器 `RandomizedDelaySec`，避免每天固定时刻的流量指纹 | `tools/route-monitor.sh --enable --random-delay 1800` |
| `SWAP_MB`（`--swap-mb N`） | `0` | `/swapfile-skyline` + `vm.swappiness=10`（小内存机防 OOM）；改回 0 只删自己的 swap | `tools/apply-host-tune.sh --apply --swap-mb 512` |
| `JOURNAL_MAX`（`--journal-max 50M`） | 空 | journald drop-in `SystemMaxUse/RuntimeMaxUse` | `tools/apply-host-tune.sh --apply --journal-max 50M` |
| `LEAN_SERVICES`（`--lean-services`） | `0` | 停用 multipathd（有多路径设备时自动跳过）与 apport；记录在 `lean-services.disabled`，关回 0 时恢复 | `tools/apply-host-tune.sh --apply --lean` |
| （无开关） | — | xray / sb-reality / xray-salamander unit 带 `OOMScoreAdjust=-500`；apply-host-tune 同时写入运行中进程，不重启 | 同上 |
- `tools/apply-host-tune.sh` 永不重启 xray / sb-reality；journald 会重启一次（之后检查 `fail2ban-client status sshd`）。
- `tools/tidy-backups.sh --check|--apply [--keep 3]`：各类备份只留最新 N 份、`*-audit-*` 永远保留，其余收紧为 600/700。删除不可恢复，先看 `--check`。
