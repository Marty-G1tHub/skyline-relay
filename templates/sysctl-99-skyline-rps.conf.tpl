# skyline-relay: 网卡多核 RPS 软中断收包 + 提高 softirq 收包预算（RPS_TUNE=1）
# 配合 /usr/local/sbin/skyline-rps.sh 与 skyline-rps.service 使用。
# 由工具包渲染，勿手改。

# 全局 RFS 流表条目（与每队列 rps_flow_cnt 配合生效）
net.core.rps_sock_flow_entries=32768
# 每次 NAPI/softirq 轮询包数与时间预算（内核默认 300 / 2000）
net.core.netdev_budget=600
net.core.netdev_budget_usecs=4000
