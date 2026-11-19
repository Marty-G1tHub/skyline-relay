#!/usr/bin/env bash
# 当前源码去词与旧安装拒绝测试；全部使用临时目录，不操作实际主机。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 - <<'PY'
import re
import subprocess
from pathlib import Path
# 禁用词由保留的历史推导，避免把待移除字符串重新写进当前源码。
historical = subprocess.check_output(['git','show','ed9a068:lib/common.sh'], text=True)
old = re.search(r'DIR="\$\{[^\n]*:-/root/([a-z]+)\}', historical).group(1)
source = subprocess.check_output(['git','show','ed9a068:config/direct-pin-domains.txt'],text=True)
reference = re.search(r'独立项目 ([^ ]+) 的',source).group(1)
errors=[]
paths=subprocess.check_output(['git','ls-files','-co','--exclude-standard'],text=True).splitlines()
for name in set(paths):
    path=Path(name)
    if not path.is_file():
        continue
    text=path.read_text()
    if any(term.lower() in (name+'\n'+text).lower() for term in (old,reference)):
        errors.append(name)
if errors:
    raise SystemExit('发现未清理的历史命名：'+', '.join(sorted(errors)))
print('通过：现行文件名与源码去词；历史及许可归属未改写')
PY
# shellcheck source=lib/common.sh
. lib/common.sh
SKYLINE_DIR="$T/new"; STATE_FILE="$SKYLINE_DIR/state.env"; SECRETS_FILE="$SKYLINE_DIR/secrets"
SKYLINE_GUARD_ROOT="$T/host"; mkdir -p "$SKYLINE_DIR" "$SKYLINE_GUARD_ROOT/root/legacy"
install_target_guard "$SKYLINE_GUARD_ROOT"
printf 'REALITY_ENABLE=1\n' > "$SKYLINE_GUARD_ROOT/root/legacy/state.env"
cp "$SKYLINE_GUARD_ROOT/root/legacy/state.env" "$T/unchanged"
if (install_target_guard "$SKYLINE_GUARD_ROOT") >"$T/refused.log" 2>&1; then echo '失败：未拒绝既有安装'; exit 1; fi
cmp "$T/unchanged" "$SKYLINE_GUARD_ROOT/root/legacy/state.env"
printf 'REALITY_ENABLE=1\n' > "$STATE_FILE"
if (require_managed_install) >"$T/schema.log" 2>&1; then echo '失败：未拒绝无v2标记的状态'; exit 1; fi
printf 'SKYLINE_SCHEMA=2\nREALITY_ENABLE=1\n' > "$STATE_FILE"
cp "$STATE_FILE" "$T/v2-before"
require_managed_install; install_target_guard "$SKYLINE_GUARD_ROOT"; cmp "$T/v2-before" "$STATE_FILE"
# 从旧字段读入只允许只读分析，不能通过这一步隐式改写状态或秘密。
load_state
[ "$REALITY_ENABLE" = 1 ]; cmp "$T/v2-before" "$STATE_FILE"
[ ! -e "$SECRETS_FILE" ]
[ "$(stat -c %a "$SKYLINE_DIR")" != 777 ]
echo '通过：空白目标、安全拒绝旧安装、v2标记及既有REALITY状态保持'
