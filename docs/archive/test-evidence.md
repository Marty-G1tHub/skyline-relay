> [!NOTE] 历史归档参考（对应早期 Xray/单功能拆分期，已被现行 sing-box 1.14.4 单进程架构替代，请优先阅读 docs/maintenance.md）

> 历史记录，不是本次发布验收，也不代表任何现行主机状态。新装默认与自动化政策以根 AGENTS.md / README.md 为准；代码更新不授权线上同步。

# 测试证据：测过什么、没测什么

日期：2026-10-27（Asia/Shanghai）。

## 已验证

| 内容 | 方法 | 结果 |
|---|---|---|
| 所有 shell 脚本静态检查 | `shellcheck -x -S warning`（含 templates 里的服务器端脚本） | 通过 |
| 模板渲染 | 7 种参数组合的 `deploy-skyline.sh --dry-run`（默认/自定义域名与 HY2 端口/备用端口/固定 SOCKS/订阅/关 22/全选项） | 全部通过 |
| Xray 配置有效 | 每种组合渲染后 `xray run -test` | 通过 |
| nftables 规则有效 | 每种组合 `nft -c -f`（root/sudo） | 通过 |
| 客户端 yaml 有效 | `mihomo -t`（本地 + 容器内生成的 yaml） | 通过 |
| 与线上一致 | `scripts/test-live-diff.sh`（只读 ssh） | PASS=45 FAIL=0 WARN=2（见 live-vs-kit.md） |
| 全新 Ubuntu 24.04 + systemd 容器完整部署 | `sudo scripts/test-container.sh --with-warp-trial`（debootstrap + systemd-nspawn，独立网络命名空间） | **PASS=15 FAIL=0** |
| ↳ 首次部署 | `--skip-cert --skip-warp --fallback-port --with-subscription`，内置 verify | 退出码 0，PASS=37 FAIL=0 |
| ↳ 重跑幂等 | 同参数再跑 | 退出码 0，“本次是否有改动: 否” |
| ↳ 关 22 | `--close-ssh22` | 22 不再监听，40022 监听，nftables/sshd drop-in 同步 |
| ↳ 订阅端点 | TCP 443 自签名证书 | 正确 token 三个文件 200；错 token / 非白名单文件(`secrets`) / 根路径 404 |
| ↳ WARP 安装试跑 | 不加 `--skip-warp` | 钉死版本 2026.8.2115.0 的 deb 通过仓库密钥指纹 + sha256 并安装；注册失败（预期，见下） |
| 订阅端点安全冒烟 | 本地 python HTTPS：路径穿越、POST、错误 token | 全部 404，无访问日志输出 |
| 脱敏 | `scripts/scan-secrets.sh`（工作区 + git 历史 + 真实值精确匹配） | 通过 |

### 容器测试发现并修复的真实 bug

1. `sshd -t` 在 `ssh.service` 尚未启动时因缺少 `/run/sshd` 失败 → 先 `mkdir -p /run/sshd`。
2. `xray run -test` 以 root 运行会创建 root 属主的日志文件，服务(User=xray)随后无法写日志而启动失败 → `-test` 后 `chown -R xray:xray /var/log/xray`。
3. `nftables.service` 只 enable 没 start，verify 报 inactive → `enable --now`。
4. 订阅端点 `systemctl restart` 后 443 监听有延迟，verify 偶发早于监听 → 部署里等待监听，verify 增加“订阅端点监听 TCP 443”检查。
5. `--skip-warp` 时 verify 把缺少 warp-watchdog 文件当 FAIL → 改为 WARN。

## 未覆盖 / 受限（诚实说明）

- **真实证书签发**（Let's Encrypt tls-alpn-01）：测试环境不能被公网回连；只测了 `--skip-cert` 的自签名路径和续期包装脚本的渲染/语法。acme.sh 的钉死 commit/sha256 已核对（`scripts/pin-acme.sh 3.1.6` 输出一致），但没在新机器上真跑签发。
- **WARP 注册与出口**：容器出站只有 HTTP CONNECT 代理，没有 UDP/MASQUE，注册必然失败；只验证到“钉死版本的 deb 能装上”。WARP 通后 `trace warp=on`、`verify --fail-closed-test` 的动态 fail-closed 检查**没有在线上跑**（会短暂停 WARP，线上保持只读）。
- **HY2 客户端端到端**：测试环境到服务器的 UDP 443 不通，无法从客户端拨入；服务端监听与配置有效性已测。
- **Debian 12**：脚本里有分支但**未实际测试**；WARP deb 的 sha256 只钉了 Ubuntu 24.04 (noble) amd64，其它发行版会拒绝安装（需先补校验值）。Ubuntu 22.04 未实机测试。
- **arm64**：不支持（只钉了 amd64 校验值）。
- `scripts/test-container.sh` 的清理逻辑在最后一次整体通过后做了小修（veth 清理变量），语法与 shellcheck 通过，修改后未再整体重跑。

## 2026-10-27 第二轮（P0/P1 加固）实测记录

| 项 | 环境 | 结果 |
|---|---|---|
| 本地渲染/语法 | `scripts/test-local.sh` | PASS=86 FAIL=0 |
| 全新容器完整部署 | `scripts/test-container.sh`（nspawn，全新 rootfs） | PASS=41 FAIL=0（sysctl 只验文件内容：容器内 /proc/sys/net.core 只读） |
| 线上部署 | `deploy-skyline.sh --hop-range 25000-29999 --with-reality`（内核补丁+重启已完成） | verify PASS=77 FAIL=0 WARN=1；加 `--fail-closed-test` PASS=82 FAIL=0 |
| 线上与工具包比对 | `scripts/test-live-diff.sh skyline` | PASS=77 FAIL=0（文件漂移全为“一致”） |
| REALITY 端到端 | 在服务器上用 xray 客户端连 127.0.0.1:443（vless+vision+reality，SNI addons.mozilla.org） | 直连出口 IP=服务器 IP；访问 AI 域名 trace `warp=on`（AI 仍走 WARP） |
| acme 与 REALITY 共存 | 停 xray@reality → acme.sh `--staging --alpn` 对同一 sslip.io 域名签发（独立 config-home，不动线上证书）→ 拉起 xray@reality | staging 签发成功；REALITY 恢复 active；线上证书未变（到期 2027-01-25） |
| 客户端文件 | `mihomo -t`、`sing-box check` | 通过（含 HOP 与 REALITY 节点） |
| AI IP 规则 | `tools/gen-ai-ips.sh --print`（在服务器上解析） | 解析结果为 Cloudflare 共享 anycast 段（104.18/172.64 等），非专用 → **不启用** `--ai-ip-rules`（会误伤大量普通站点），保持域名级 fail-closed |
| 陈旧凭据副本 | `tools/cleanup-stale.sh --apply` | 销毁 /root/config.debug.bak、/root/config.pre443.bak |

### 未能在线上实测（诚实说明）

- **HY2 客户端端到端 / masquerade 代理到真实 HTTP/3 站点 / 端口跳跃**：测试箱到服务器的 UDP 不通（H3 curl 返回 000）。服务端配置通过 `xray run -test`，masquerade 与 nft 重定向规则渲染及加载均通过，但没有从外部真实拨入验证。
- **从测试箱直连 REALITY**：测试箱的出口网络会按 SNI 重新发起 TLS（对 SNI=www.apple.com 返回了 Apple 的真实证书，而 REALITY 服务端不可能这样回），属于出口代理干扰，因此只能在服务器本机回环验证。
- **真实证书续期**：只做 staging，生产续期要等到期窗口（`skyline-cert-check` 14 天告警兜底）。
- REALITY 伪装目标：xray 对 `www.microsoft.com` 会警告“更可能被 GFW 封锁”，已改用 `addons.mozilla.org`（TLS1.3+h2，服务器侧 RTT 约 3ms，xray 无警告）。

## 2026-10-27 第三轮：REALITY 改由 sing-box 提供 + 一键部署默认全栈

| 项 | 环境 | 结果 |
|---|---|---|
| 本地渲染/语法 | `scripts/test-local.sh`（shellcheck、渲染矩阵、`xray -test`、`sing-box check`、`nft -c`、`mihomo -t`、脱敏扫描） | PASS=106 FAIL=0 SKIP=0（含“一键默认全栈”断言：HY2 443+24443、masquerade=proxy、跳跃 25000-29999→443、REALITY 自动生成 uuid/密钥/shortId@443、`--with-subscription` 单用时 REALITY 自动关、`--no-*` 开关、随机 SSH 端口避开跳跃段） |
| 线上与工具包比对（只读） | `scripts/test-live-diff.sh skyline` | PASS=97 FAIL=0 WARN=3：文件漂移全部“一致”（含 `sb-reality.service`、`/etc/sing-box-reality/config.json`、`renew-cert.sh`）；3 个 WARN = 线上遗留的旧 xray `reality.json`、旧 `xray@.service`、空的 `config.json.orig`（下次部署会清理，线上未被改动） |
| REALITY 端到端 | verify 里 sing-box 客户端 + xray 客户端各一次（回环到公网 IP:443） | 两种客户端都通过；非 AI 站点 `warp=off`，AI 域名 `warp=on` |
| HY2 端到端 | verify 里 sing-box hysteria2 客户端（主端口 UDP 443 与备用 UDP 24443） | 都通过；非 AI `warp=off`，AI `warp=on` |
| sing-box 二进制钉死 | 与线上二进制 `cmp` | 与官方 v1.14.4 发行版一致（tar.gz 与二进制 sha256 已写入 `config/versions.env`） |

### 本轮未能验证（诚实说明）

- **全新 VPS 上从零一键部署**：线上只读，不能重装。本机 `scripts/test-container.sh` 依赖 systemd-nspawn + systemd 作为 PID 1，本机不满足（nspawn 起 veth 失败 / 残留挂载点），**没有成功执行**；脚本已按 sing-box 架构更新（sb-reality、xray@reality masked、双客户端端到端、回滚），仅做了 `bash -n`。一键默认值通过 dry-run 渲染 + 配置校验 + 与线上只读比对来间接覆盖。
- 真实 LE 签发、从外网拨入 HY2/REALITY、端口跳跃 UDP 25000-29999 的外部可达性、云面板放行情况。
- 一键流程末尾自动 `gen-clients.sh` 的实机运行（生成逻辑本身已由 test-local 覆盖）。
