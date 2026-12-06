# skyline-relay

**HY2 主力首选，VLESS＋WebSocket＋普通 TLS/CDN 备用。REALITY 仅在明确要求时部署。**

面向获授权全新 Ubuntu/Debian VPS 的部署与维护工具包。现行源码与新装统一skyline命名；旧主机保留原状态、凭据与安装路径，新版拒绝未迁移的旧栈，不为命名统一重装健康服务。自动化代理先读 [AGENTS.md](AGENTS.md)。

## 新装

```bash
scripts/install-hooks.sh
./deploy.sh --dry-run --ssh-port 40022
# 仅在全新 VPS 且已明确批准安装时：
./deploy.sh --ssh-port 40022
```

新装默认由 **sing-box 1.14.4 单进程**承载 HY2 UDP 443、备用 UDP 24443、端口跳跃，以及独立回环 VLESS+WS 备用；不默认部署 REALITY。Claude 默认走 WARP（fail-closed），ChatGPT / Grok 默认直出；Google 分层出口默认直出，送中机可分别指定 Gemini / 通用 Google / 翻译走 `warp-v6`、`warp` 或干净落地。电脑和手机由服务端统一兜底：全局拒 UDP 443（可关）、无公网 IPv6 时自动拒绝裸 IPv6。旧机沿用已有选择，不自动补装新备用。安装器是全栈工具，不能用于未经批准的旧机“顺手升级”。WARP 客户端 deb 的 sha256 目前只钉死 Ubuntu 24.04（noble）。Ubuntu 22.04 与 Debian 12 仍可安装主栈，但未在 `config/versions.env` 补齐对应校验值时必须传 `--skip-warp`，否则安装器拒绝安装 WARP。

| 选项 | 行为 |
|---|---|
| `--ws-backup quick` | 新装默认；无账号/自有域名的临时测试隧道 |
| `--ws-backup domain --ws-hostname proxy.example.com` | 已配置获授权 HTTPS/CDN 入口时使用；本工具只建回环后端，不购买域名、不配置云账号 |
| `--ws-backup off` | 明确不增加 WS；不卸载既有服务 |
| `--with-reality` | 仅明确要求时新增 REALITY |
| `--no-reality` | 新装不启用；不是旧机卸载命令 |
| `--up-mbps 0 --down-mbps 0` | 默认不声明带宽，客户端采用 BBR |

## 现有主力的独立备用

只对已验收的 v2 主力使用以下工具。旧安装先读[迁移边界](docs/migration-v2.md)，不能把新版覆盖进去。先只读盘点，取得新增独立服务授权，确认已安装固定版本的 sing-box 1.14.4、python3 及主栈状态：

```bash
tools/ws-backup.sh --mode quick --render-dir ./out/ws
# 明确批准实际新增后：
tools/ws-backup.sh --mode quick
./gen-clients.sh --provider MyVPS --out ./out/clients
# 隧道/后端重启后，重新验证并交付：
tools/ws-backup.sh --verify
./gen-clients.sh --provider MyVPS --out ./out/clients
```

新增 `skyline-ws.service`、quick 模式另有 `skyline-quick.service`；监听127.0.0.1，独立配置与凭据，不改旧 HY2/REALITY/SSH/WARP/防火墙。默认不开机启动、不自动重启、不安装监控。重跑拒绝接管已有对象；安装失败只停止本次新增服务，保留600权限状态供人工恢复，不自动删除。

### 两种 TLS 入口

- **临时 quick**：[Cloudflare Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) 不需要账号或自有域名，仅适用于测试/开发，没有可用性保证，最多200个在途请求。隧道停止 URL 失效，重建时地址变化；不支持 SSE，WS 不能推定其它传输也支持。不得当作长期方案或反复申请规避限制。
- **正式 domain**：用户已有并获授权的域名、可信证书和兼容 WS 的 CDN/隧道，将 HTTPS 443 的 WS 请求转发至服务器 `http://127.0.0.1:18080`，保留路径。先取得工具生成的受限状态中的路径，再完成入口配置并运行 `--verify`。这个外部入口需自行按提供商文档配置；本项目不创建账号或长期隧道。共享CDN终止 TLS，是额外信任方。

正确凭据需经过真实 HTTPS 入口完成 VLESS/WS 认证与数据面访问，错误凭据必须失败。未验证就绪或运行实例已变化，生成器省略该备用并告警，不能交付虚假可用节点。正式模式也不会假装外部入口已配置。

## 服务端出口参数（新装 / 重装）

| 选项 | 默认 | 说明 |
|---|---|---|
| `--gemini-exit direct\|warp-v6\|warp\|landing` | `direct` | Gemini / DeepMind（完整 v2fly `google-deepmind` 名单，排在通用 Google 之前）。送中机建议 `warp-v6` |
| `--google-exit direct\|warp-v6\|warp\|landing` | `direct` | 其余 Google 全家桶（Play / 搜索 / Maps / YouTube 等）。送中机建议 `warp-v6` |
| `--translate-exit inherit\|direct\|warp-v6\|warp\|landing` | `inherit` | 默认跟随 `--google-exit`（送中机方案 B：网页翻译与 Gemini / Play / 搜索一并走 `warp-v6`） |
| `--quic-reject global\|google\|off` | `global` | 服务端拒绝 UDP 443（`no_drop: true`），避免手机未禁 QUIC 时报协议错误 |
| `--ipv4-only-direct auto\|on\|off` | `auto` | 无公网 IPv6 或 `on` 时，在代理出站之后拒绝裸 IPv6，并给 DNS / direct 加 `ipv4_only` |
| `--clean-landing socks5://host:port` | 关闭 | 可选干净落地（fail-closed）。任一 `*-exit=landing` 却未提供本项时，脚本拒绝生成，绝不静默回落 |

旧的 `--google-via-warp` 仅在未显式指定上述新参数时，映射为送中机方案 B（`--gemini-exit warp-v6 --google-exit warp-v6 --translate-exit inherit`）；若与新参数冲突则报错退出。

**边界：** 单台送中机无法保证 Chrome 内置翻译（`translate.googleapis.com` / `translate-pa.googleapis.com`）一定可用——原生出口可能 403，WARP 可能 429。需要该能力时，把 `--translate-exit landing` 指向另一台干净 IP 的 SOCKS5（例如已验收的干净机），或由客户端把翻译域名指到干净节点。网页版 Google 翻译在方案 B 下已实测可用。Rithmic / ATAS 在服务端永远钉死原生直出，不受 WARP 或 `--clean-landing` 影响。

## 订阅与验证

`gen-clients.sh` 输出 `openclash.yaml`（完整 YAML）、`singbox.json`（仅 outbounds 节点集合）、分享链接/base64，以及 `--provider` 标注的副本；文件600。只把每台服务器各自文件交给用户，不覆盖手机完整配置、不合并不同服务器。HY2优先；普通TLS WS备用名为 `VLESS-WS`，临时模式为 `VLESS-WS-QUICK-TEMP`；旧机已有 REALITY 可保留。客户端验证证书，WS不使用Vision。

```bash
scripts/test-local.sh
scripts/test-ws.sh
python3 scripts/test-ws-auth.py
scripts/test-namespace.sh
scripts/test-rootless.sh
scripts/scan-secrets.sh
```

本轮测试与未覆盖范围见 [变更验收说明](docs/policy-ws-tests.md)。主安装器 dry-run 渲染主栈，WS阶段用独立工具的 `--render-dir` 检查。

本地测试不等于用户国内网络可用。AI/WARP出口、旧主力回归及实际手机网络验收需部署授权后单独执行。现行内部命名已经统一。日常验证、增量工具、备份回滚与 WARP/证书/RPS/FQ 排查见[现行维护](docs/maintenance.md)。早期单功能拆分时期的记录已归档到 [docs/archive/](docs/archive/compatibility-maintenance.md)，不能覆盖本页政策。旧安装必须按[迁移边界](docs/migration-v2.md)单独审查，不得批量修改线上路径。没有删除任何许可或归属声明；仓库未提供顶层 LICENSE，不代表依赖没有许可义务。
