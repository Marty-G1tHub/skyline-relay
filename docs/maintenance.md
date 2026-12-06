# 现行维护

sing-box 1.14.4 单进程（`skyline-box`）的日常操作。早期拆分时期的记录在 `docs/archive/`，不能当作现行步骤。

## 日常验证

在工具包目录：

```bash
./verify.sh --local
./gen-clients.sh --out ./out/clients --provider Example
```

`--local` 只看本机服务、证书剩余时间和渲染漂移。缺状态文件时加 `--infer`，从主配置、nftables 与 `/etc/skyline-ws/state.json` 补齐空字段（含 WS、QUIC 拒绝、IPv4 直出、分层出口；存在 `landing` 出站时一并反推干净落地地址）。反推结果只用于核对，不会改线上文件。

离线门禁（不登录任何主机）：

```bash
scripts/test-local.sh
scripts/test-ws.sh
python3 scripts/test-ws-auth.py
scripts/test-namespace.sh
scripts/test-rootless.sh
scripts/scan-secrets.sh
```

GitHub Actions 在 `ubuntu-24.04` 上按 `config/versions.env` 校验并安装 sing-box 与 mihomo 后跑同一组门禁。

## 增量工具

已有安装不要重跑全量安装器来改一个开关。对应工具会先备份再改，失败则回滚：

| 目的 | 命令 |
|---|---|
| 长连接保活 / TCP sysctl | `tools/apply-stream-tune.sh --check` 后 `--apply` 或 `--disable` |
| fq `flow_limit` | `tools/apply-fq-tune.sh --check` / `--apply N` / `--disable` |
| RPS 与 `netdev_budget` | `tools/apply-rps-tune.sh --check` / `--apply` / `--disable` |
| 去掉备用 HY2 端口 | `tools/drop-fallback.sh` |
| 固定 SOCKS 上游 | `tools/set-static-socks.sh` |
| Salamander 冷备 | `tools/salamander.sh` |
| REALITY 伪装目标 | `tools/switch-reality-dest.sh` |
| 回环 WS 备用 | `tools/ws-backup.sh`（默认 sidecar；`--backend main` 写入主进程） |
| 短时测速端口 | `tools/speedtest-port.sh`（运行时规则，到点关闭） |

细节与默认值见 [docs/tuning.md](tuning.md)。

## 备份与回滚

全量安装会在状态目录 `backup/<时间戳>/` 留下被覆盖文件的副本和 `created.list`。

```bash
tools/rollback.sh --list
tools/rollback.sh <时间戳>
```

回滚先停用 `created.list` 里新建的可选单元（fq、RPS、回程监测、订阅、证书检查、WARP watchdog、WS、quick），再还原文件并 `daemon-reload`。主配置和单元都还在时会重新拉起 `skyline-box`。回滚不卸载软件，也不改 SSH 端口策略；做完用 `./verify.sh --local --infer` 核对。

## 排障

**WARP。** 目前只钉死 Ubuntu 24.04（noble）的 deb sha256。其它代号没有 `WARP_DEB_SHA256_AMD64_<大写代号>` 时，安装器直接拒绝，可改用 `--skip-warp`（走 WARP 的流量会 fail-closed）。已安装时看 `warp-cli --accept-tos status` 与 `systemctl status warp-svc warp-watchdog.timer`。版本以 `config/versions.env` 为准，不要让自动升级换包。

**证书。** 续期日志是 `/var/log/acme-renew.log`，由 `/etc/logrotate.d/skyline-acme` 按周、4 份、5M 轮转。签发若在停掉订阅或主进程之后失败，安装器的退出清理会把已停下的 `skyline-sub` / `skyline-box` 拉起。告警看 `journalctl -t skyline-cert-check`。

**RPS。** `tools/apply-rps-tune.sh --check`。单核或网卡队列数已经不少于 vCPU 时脚本自己跳过。内容未变且服务健康时不会重启，避免把计数清零。

**FQ。** `tools/apply-fq-tune.sh --check` 看 `flows_plimit` 与 UDP 发送缓冲错误。内容未变且 `skyline-fq-tune` 健康时不重启，避免 `ExecStop` 把 qdisc 统计和 `flow_limit` 打回默认。虚拟网卡没有 fq 时脚本只报告、不改。

**订阅端点。** 监听套接字保持明文 TCP，TLS 握手在工作线程里并有超时。慢连接或畸形探测不应堵住后续的正常 HTTPS 拉取。
