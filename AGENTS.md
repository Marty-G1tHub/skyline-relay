# AGENTS.md — skyline-relay 自动化操作规范

任何 AI 读取本项目时，必须先遵守这里；维护参考文档中的历史默认不能覆盖本文件。

## 部署政策（代码与文档必须一致）

1. **新装 HY2 为主力首选，VLESS＋WebSocket＋普通 TLS 为备用。REALITY 只有用户明确要求才新增。** VLESS 备用不是 REALITY 的别名。
2. 新装默认 `--ws-backup quick`：无域名临时测试入口。不自动注册账号、购买域名或创建收费资源。正式入口用 `--ws-backup domain --ws-hostname proxy.example.com`，但必须事先配置获授权的 HTTPS/CDN/命名隧道，将请求转发至本机 WS 后端；本工具不会替用户完成域名所有权或提供商账号配置。
3. Quick Tunnel 仅测试/开发用途、无可用性保证，最多 200 个在途请求；重建隧道域名会改变。服务默认不开机启动、不自动重启、不新增例行监控。**不能把临时入口交付成长期稳定订阅。** 不允许循环申请域名规避限制。
4. CDN 终止外层 TLS，是额外信任方；客户端必须验证证书。WS 不设置 Vision flow。本机后端只监听回环地址，不新增公网防火墙端口。
5. **旧机 state 优先：不因新默认自动新增、删除、停止或轮换既有 REALITY/WS/HY2。** 更新源码不等于获准部署。不要对健康旧机运行全量安装器来添加备用；使用独立工具并先核对授权范围。
6. v2源码与新安装统一skyline命名，状态必须带`SKYLINE_SCHEMA=2`。旧安装不能直接覆盖：新版全量部署与维护写入入口会拒绝未迁移的状态；不自动删除、迁移或停用旧服务。先读[迁移安全边界](docs/migration-v2.md)。已有旧栈继续用原已验收版本，禁止伪造标记绕过安全闸。

## 当前真实命令

- `./deploy.sh --dry-run --ssh-port 40022`：只渲染、校验主栈；WS阶段另用独立工具的 `--render-dir` 检查，不创建隧道。
- `./deploy.sh --ssh-port 40022`：仅用于获准的全新主机；新装 HY2 主力、临时 WS 备用，不开启 REALITY。
- `./deploy.sh --ssh-port 40022 --ws-backup off`：明确只装主力；不能宣称已有 VLESS 备用。
- `./deploy.sh --ssh-port 40022 --with-reality`：只有用户明确要求 REALITY 时使用。
- `tools/ws-backup.sh --mode quick`：为已有 v2 主力新增独立临时备用；需要已安装的 sing-box 1.14.4、python3、systemd 和主栈状态；`--backend sidecar`（默认）不重启主力，`--backend main` 把 WS 写入主进程。
- `tools/ws-backup.sh --mode domain --hostname proxy.example.com`：已配置外部 HTTPS 入口时增加后端；不负责创建该入口。
- `tools/ws-backup.sh --mode quick --render-dir ./out/ws`：仅渲染，不下载、不启动服务。
- `tools/ws-backup.sh --verify`：仅验证现有备用与当前隧道，不启动/重启服务；实际公网 TLS/WS/VLESS/HTTPS 正确凭据成功、错误凭据失败后才写就绪状态。
- `./gen-clients.sh --out ./out/clients --provider MyVPS`：HY2 主力＋确实就绪的 WS 备用；只有旧 state 或显式要求存在时包含 REALITY。输出 YAML 完整配置和仅 outbounds 的 JSON，不可把节点 JSON 当完整运行配置覆盖。临时节点名带 `QUICK-TEMP`。
- `./verify.sh --local`：原主栈验收；不等于公网 WS 或用户真实网络验收。

## 稳定、安全与验收

- 修改前核对工作树和 AGENTS；不得覆盖他人未提交内容。项目只使用占位符、文档保留地址；真实 IP、域名、凭据、订阅不得进入仓库、提交信息或报告。日常维护见 [docs/maintenance.md](docs/maintenance.md)。早期文档在 [docs/archive/](docs/archive/compatibility-maintenance.md)，只作历史参考。
- 新 clone 安装 `scripts/install-hooks.sh`。提交前跑 `scripts/test-local.sh`、`scripts/test-ws.sh`、`python3 scripts/test-ws-auth.py` 、`scripts/test-namespace.sh`、`scripts/test-rootless.sh` 和 `scripts/scan-secrets.sh`；扫描含工作树、全历史和待推送提交，禁止跳钩子、强推或改写已推送历史。
- `scripts/test-container.sh` 会构建隔离 systemd 容器，环境不具备时明确 SKIP，不能把渲染通过说成全新主机部署通过。`scripts/test-live-diff.sh` 需要 SSH，本地代码任务不能擅自执行。
- 新装由 sing-box 1.14.4 单进程承载 HY2 + 可选 WS + 按需 REALITY。Claude 默认 WARP fail-closed；ChatGPT / Grok 默认直出；Google 用 `--gemini-exit` / `--google-exit` / `--translate-exit` 分层（默认 direct，送中机常用 `warp-v6`）。服务端默认全局拒 UDP 443，并无公网 IPv6 时自动兜底。需要 Chrome 内置翻译时用 `--clean-landing`，不得假定单台送中机一定能过。不复制另一主机整份配置。WARP 故障注入会影响主力，必须另获授权。
- HY2 客户端默认 0/0 或省略带宽，采用 BBR；不凭标称带宽强设 Brutal。生成 OpenClash/Mihomo yaml 必须遵循定版模板与红线（不得擅自改 DNS/TUN/sniffer/规则顺位）。RITHMIC_PIN=1 时电脑优化版使用独立 Rithmic select 组（规则指向该组，不写死 PROXY 或客户端 DIRECT）；普通版与手机 json 不含行情规则。
- 变更前备份实际对象，私密目录700/文件600。独立备用拒绝接管同名旧服务或已有配置；失败停止本次新服务，保留受限恢复状态，不删除旧栈。恢复、清理和自启需另行明确授权。
- 每次启动/重启备用或隧道后先验证再重新生成订阅。生成器核对服务 InvocationID，拒绝输出过期缓存地址。JSON 临时性依赖节点标签说明，不假设客户端支持自定义元数据。
- 配置校验、回环认证、真实公网 TLS/WS 认证、AI 出口、旧 HY2 回归及用户国内 Wi-Fi/流量实测分开报告；未测试不得写 PASS。
- 许可/NOTICE/作者归属不能因命名整理被删除；依赖按官方许可使用。现仓库无顶层许可声明，不代表可移除上游义务。
