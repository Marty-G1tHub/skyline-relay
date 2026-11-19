#!/usr/bin/env bash
# 在独立用户、挂载、PID和网络命名空间中执行真实回环认证；不是整机部署测试。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
command -v unshare >/dev/null || { echo '跳过：缺少unshare'; exit 77; }
unshare --user --map-root-user --mount --net --pid --fork bash -euo pipefail -c '
  mount --make-rprivate /
  mount --bind "$PWD" "$PWD"
  mount -o remount,bind,ro "$PWD"
  mount -t tmpfs -o mode=1777 tmpfs /tmp
  mount -t proc proc /proc
  ip link set lo up
  python3 scripts/test-ws-auth.py
  printf "通过：源码只读，网络及临时目录隔离；未进行systemd整机部署\n"
'
