#!/usr/bin/env python3
"""仅在临时历史测试副本中归一化命名，绝不用于生产迁移。"""
from pathlib import Path
import re
import sys

root = Path(sys.argv[1]).resolve()
if root == Path.cwd().resolve() or not (root / ".git").is_file():
    raise SystemExit("只接受由测试创建的临时Git工作树，不处理当前源码或实际安装")
common = root / "lib/common.sh"
match = re.search(r'DIR="\$\{[^\n]*:-/root/([a-z]+)\}', common.read_text())
if not match:
    raise SystemExit("无法识别历史测试命名空间")
old = match.group(1)
for path in sorted(root.rglob("*"), key=lambda p: len(p.parts), reverse=True):
    if path.name == ".git" or path.is_symlink():
        continue
    if path.is_file():
        try:
            text = path.read_text()
        except UnicodeDecodeError:
            continue
        for before, after in ((old.upper(), "SKYLINE"), (old.title(), "Skyline"), (old, "skyline")):
            text = text.replace(before, after)
        path.write_text(text)
    name = path.name.replace(old.upper(), "SKYLINE").replace(old.title(), "Skyline").replace(old, "skyline")
    if name != path.name:
        target = path.with_name(name)
        if target.exists():
            raise SystemExit("测试副本存在重名目标，拒绝覆盖")
        path.rename(target)
