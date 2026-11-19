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

新装默认 HY2 UDP 443、备用 UDP 24443、端口跳跃，以及独立回环 WS 备用；不默认部署 REALITY。原有 WARP AI fail-closed、可选 Google 路由、安全加固与证书能力保留。旧机沿用已有选择，不自动补装新备用。安装器是全栈工具，不能用于未经批准的旧机“顺手升级”。

| 选项 | 行为 |
|---|---|
| `--ws-backup quick` | 新装默认；无账号/自有域名的临时测试隧道 |
| `--ws-backup domain --ws-hostname proxy.example.com` | 已配置获授权 HTTPS/CDN 入口时使用；本工具只建回环后端，不购买域名、不配置云账号 |
| `--ws-backup off` | 明确不增加 WS；不卸载既有服务 |
| `--with-reality` | 仅明确要求时新增 REALITY |
| `--no-reality` | 新装不启用；不是旧机卸载命令 |
| `--up-mbps 0 --down-mbps 0` | 默认不声明带宽，客户端采用 BBR |

## 现有主力的独立备用

只对已验收的v2主力使用以下工具。旧安装先读[迁移边界](docs/migration-v2.md)，不能把新版覆盖进去。先只读盘点，取得新增独立服务授权，确认已安装固定版本的 Xray/sing-box、python3 及主栈状态：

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

本地测试不等于用户国内网络可用。AI/WARP出口、旧主力回归及实际手机网络验收需部署授权后单独执行。现行内部命名已经统一；深层维护选项详见[维护参考](docs/compatibility-maintenance.md)。旧安装必须按[迁移边界](docs/migration-v2.md)单独审查，不得批量修改线上路径。该参考中的旧默认与历史验收不能覆盖本页政策。没有删除任何许可或归属声明；仓库未提供顶层 LICENSE，不代表依赖没有许可义务。
