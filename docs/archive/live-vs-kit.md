> [!NOTE] 历史归档参考（对应早期 Xray/单功能拆分期，已被现行 sing-box 1.14.4 单进程架构替代，请优先阅读 docs/maintenance.md）

> 历史记录，不是本次发布验收，也不代表任何现行主机状态。新装默认与自动化政策以根 AGENTS.md / README.md 为准；代码更新不授权线上同步。

# 线上部署 vs 工具包：差异清单

比对方式：`scripts/test-live-diff.sh <ssh别名>`（只读，`verify-skyline.sh --host <别名> --infer`）。最近一次结果：**PASS=45 FAIL=0 WARN=2**。
工具包渲染出的 `/usr/local/etc/xray/config.json`、nftables、fail2ban、sysctl、logrotate、xray.service、warp-watchdog 等**与线上逐字节一致**。

## 有意保留的差异（共 5 项）

| # | 项目 | 线上（2026-10-27 手工部署） | 工具包 | 影响 |
|---|---|---|---|---|
| 1 | `/etc/ssh/sshd_config.d/10-skyline-port.conf` | 手工写的 drop-in | 多一行 `PubkeyAuthentication yes`（保证公钥登录始终可用；是否关密码登录由 `--key-only` / `05-key-only.conf` 单独决定） | 无功能影响；verify 以 WARN 标注 |
| 2 | `/root/skyline/renew-cert.sh` | 已手工把重启循环改成 `sb-reality xray@reality skyline-sub`（与工具包现在的模板一致） | 同左 | 已一致（`--infer` 仍把此文件列为“已知旧部署差异”容忍项，实际比对为一致） |
| 3 | cert reload 脚本位置 | `/root/skyline-cert-reload.sh` | `/root/skyline/cert-reload.sh`（统一放 `/root/skyline/`） | verify 在 `--infer` 模式下两个位置都认 |
| 4 | acme.sh 版本 | 3.1.7（master 的某个提交，没有 3.1.7 tag） | **钉到 3.1.6**（git commit + 脚本 sha256） | 签发行为相同；之后想跟进用 `scripts/pin-acme.sh <版本>` |
| 5 | 订阅端点 / 固定 SOCKS / 备用端口 | 线上**未启用**订阅端点 | 默认关闭，`--with-subscription` 才启用 | 线上没有改动 |

## 工具包修正了的“交付物漂移”（之前手工交付文件里的问题）

此前根据文字说明手工整理的交付物与线上有偏差，现已由“单一数据源”消除：

1. OpenClash yaml 的 AI 域名清单缺 2 个域名 → 现在服务端与客户端都从 `config/ai-domains.txt` 生成。
2. `server-config.json` 缺少临时入站 `hy2-xr-tmp` → 现在 `--fallback-port` 时所有路由规则都包含全部入站 tag。
3. `set-static-socks` 只处理了一个入站 tag → 现在覆盖所有入站 tag。

## 线上存在但工具包不能“还原”的东西

- 线上历史（Xray 日志、已签发的证书私钥、WARP 注册身份）——这些在新机器上由部署时重新生成/申请。
- 线上的 HY2 密码、SSH 端口：由 `/root/skyline/secrets` / `state.env` 保存，不在仓库。新机器上会生成新的。

## 2026-10-27 第二轮加固后的线上状态

- 最近一次比对：`scripts/test-live-diff.sh skyline` → **PASS=77 FAIL=0 WARN=1**（WARN 为 `/usr/local/etc/xray/config.json.orig` 空文件，非凭据，无害）。
- 线上现已由工具包托管：sysctl/conntrack 调优、unattended-upgrades（仅 security、不自动重启、排除 cloudflare-warp）、sshd 加固 drop-in、access log 关闭、HY2 masquerade 代理真实站点、`skyline-cert-check` 定时器、nft 端口跳跃（25000-29999/udp → 443）、`xray@reality`（TCP 443，伪装目标 addons.mozilla.org）。
- 已销毁的凭据副本：`/root/config.debug.bak`、`/root/config.pre443.bak`（改前整体备份 `/root/skyline-backup-20261027-083251/`，权限 700，内含这两份拷贝，作为回滚用，确认无误后可 `shred -u` 整个目录）。
- 未启用：`--ai-ip-rules`（AI 域名解析到 Cloudflare 共享 IP，不适合做 IP 级封锁）。
- 客户端订阅需在服务器上 `gen-clients.sh --out /root/skyline/clients` 重新生成（`deploy-skyline.sh` 不会自动重写该目录）。

## 2026-10-27 17:25(Asia/Shanghai) 之后：REALITY 改由 sing-box 提供

- 根因：Xray 26.10.21 的 REALITY 服务端拒绝 sing-box 1.14.4 客户端（客户端 `reality verification failed` / 服务端 `authentication failed or validation criteria not met`），Xray 客户端同参数可连；改 fingerprint 无效。手机 NetProxy 是 sing-box，所以 REALITY 入站改由 sing-box 提供。
- 工具包现在渲染/安装的东西与线上逐字节一致：`/usr/local/bin/sing-box`（官方 release 1.14.4，tar.gz 与二进制 sha256 钉在 `config/versions.env`；线上二进制与官方发布包 `cmp` 完全相同）、`/etc/systemd/system/sb-reality.service`、`/etc/sing-box-reality/config.json`（640 root:xray，目录 750 root:xray，AI 域名取自 `config/ai-domains.txt`）、`renew-cert.sh` 里的 `for u in sb-reality xray@reality skyline-sub`；`xray@reality` 被 mask；nftables 只放行 443/tcp。
- 最近一次比对：`scripts/test-live-diff.sh skyline` → **PASS=91 FAIL=0 WARN=3**，含 REALITY 端到端（sing-box 客户端 + xray 客户端：非 AI 站点 `warp=off`，AI 域名 `warp=on`）。
- 线上仍残留、**工具包会在下次 `deploy-skyline.sh --with-reality` 时清理**的旧物（本次按要求未动线上）：
  1. `/usr/local/etc/xray/reality.json`（旧 Xray REALITY 配置，**含 REALITY 私钥**，640 root:xray）—— 重跑 deploy 会 `shred`；
  2. `/etc/systemd/system/xray@.service`（旧实例模板）—— 重跑 deploy 会删除；
  3. `/var/log/xray/error-reality.log`（旧日志）。
  verify 会把 1、2 作为 WARN 报出；另有一个无害的 WARN：`/usr/local/etc/xray/config.json.orig`（空文件）。
- `/etc/sing-box-reality/config.json` 无结尾换行（线上手工写入如此），工具包渲染时保持一致；`short_id` 是数组。
