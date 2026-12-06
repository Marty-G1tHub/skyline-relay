#!/usr/bin/env bash
# 提交/推送前的脱敏扫描：工作树（含未跟踪但未被忽略的文件）+ 全部 git 历史。发现任何疑似敏感内容 → 退出码 1。
#   scripts/scan-secrets.sh                # 扫描
#   scripts/scan-secrets.sh --tree-only    # 不扫 git 历史
#   scripts/scan-secrets.sh --range A..B   # 工作树 + 只扫指定提交范围（pre-push 用；含提交信息）
# 额外的“精确字面量”（你的真实 IP/域名/密码…）可写在 .scan-extra（每行一个，已在 .gitignore，不会入库）。
set -uo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." || exit 1
TREE_ONLY=0; HIST=(--all)
case "${1:-}" in
  --tree-only) TREE_ONLY=1 ;;
  --range) [ -n "${2:-}" ] || { echo "用法: $0 --range <rev-range>" >&2; exit 2; }; read -ra HIST <<<"$2" ;;
  "") ;;
  *) echo "未知参数: $1" >&2; exit 2 ;;
esac

echo "== 扫描工作树"
files=$(git ls-files -co --exclude-standard)
[ -n "$files" ] || { echo "无文件"; exit 0; }
if [ ! -r .scan-extra ]; then
  echo "  (提示: 没有 .scan-extra；建议把你的真实 IP/域名/密码逐行写进去再扫一遍，该文件不会入库)"
fi

PY=$(command -v python3 || command -v python || true)
[ -n "$PY" ] || { echo "缺少 python3/python" >&2; exit 2; }

SCAN_HIST=0
HIST_COUNT=0
if [ "$TREE_ONLY" = 0 ] && git rev-parse --git-dir >/dev/null 2>&1 && git rev-parse HEAD >/dev/null 2>&1; then
  SCAN_HIST=1
  HIST_COUNT=$(git rev-list "${HIST[@]}" --count 2>/dev/null || echo 0)
fi

SCAN_FILES="$files" SCAN_TREE_ONLY="$TREE_ONLY" SCAN_HIST="$SCAN_HIST" SCAN_HIST_COUNT="$HIST_COUNT" SCAN_HIST_SPEC="${HIST[*]}" "$PY" - "${HIST[@]}" <<'PY'
import os
import re
import subprocess
import sys
from pathlib import Path

allow_re = re.compile(
    r'^(?:history:)?config/versions\.env:'
    r'|^(?:history:)?config/direct-pin-cidrs\.txt:(?:[0-9]+:)?(?:[0-9]{1,3}\.){3}[0-9]{1,3}/(?:2[4-9]|3[0-2])(?:[ \t]*#.*)?$'
)
ip_ok_re = re.compile(
    r'^(?:0\.0\.0\.0|131\.107\.255\.255$|127\.|10\.|192\.168\.|169\.254\.|'
    r'172\.(?:1[6-9]|2[0-9]|3[01])\.|203\.0\.113\.|192\.0\.2\.|198\.51\.100\.|'
    r'198\.18\.|100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|'
    r'1\.2\.3\.4$|1\.1\.1\.1$|1\.0\.0\.1$|8\.8\.8\.8$|8\.8\.4\.4$|'
    r'223\.5\.5\.5$|223\.6\.6\.6$|119\.29\.29\.29$|114\.114\.114\.114$|'
    r'255\.|[0-9]+\.[0-9]+\.[0-9]+\.0$|1\.0\.0\.0$|2\.0\.0\.0$)'
)
ipv4_cand_re = re.compile(r'\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b', re.ASCII)
sslip_re = re.compile(r'\b[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}\.sslip\.io\b', re.ASCII)
sslip_ok_re = re.compile(r'^(?:203-0-113-[0-9]+|192-0-2-[0-9]+|198-51-100-[0-9]+)\.sslip\.io$')
priv_key_re = re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----')
token_re = re.compile(
    r'(?:ghp_|gho_|ghs_|github_pat_)[A-Za-z0-9_]{20,}|'
    r'sk-[A-Za-z0-9]{32,}|'
    r'AKIA[0-9A-Z]{16}|'
    r'xox[baprs]-[A-Za-z0-9-]{10,}|'
    r'eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}'
)
sub_url_re = re.compile(r'https?://[^ /"]+/[A-Za-z0-9_-]{22,}/(?:openclash\.yaml|singbox\.json|hy2\.(?:txt|b64))')
hy2_re = re.compile(r'hysteria2://[^@ ]+@')
hy2_ok_re = re.compile(r'^hysteria2://(?:@@|<|\$|\{|PASSWORD|TESTPASSWORD|YOUR|example|HY2_)')
pw_assign_re = re.compile(
    r'(?:password|passwd|pass|auth|token|secret)["\']?[ \t]*[:=][ \t]*["\']?[A-Za-z0-9+/_=-]{24,}["\']?',
    re.IGNORECASE,
)
placeholder_re = re.compile(r'@@|\$\{|\$\(|<[A-Za-z_ ]+>|\$[A-Z_]+')
hex_re = re.compile(r'\b[0-9a-fA-F]{32,}\b', re.ASCII)
sens_name_re = re.compile(r'(?:\.(?:pem|key|secret)$|(?:/|^)(?:secrets|state\.env)$|\.env$)')
hist_sens_re = re.compile(r'\.(?:pem|key|secret)$|(^|/)(?:secrets|state\.env)$')
commit_line_re = re.compile(r'^commit [0-9a-f]+$')

fail = 0


def hit(msg: str) -> None:
    global fail
    fail = 1
    print(f'\033[31m[LEAK?]\033[0m {msg}')


def check_line(label: str, line: str) -> None:
    if allow_re.search(line):
        return
    ips = sorted({
        m.group(0)
        for m in ipv4_cand_re.finditer(line)
        if all(int(p) <= 255 for p in m.group(0).split('.'))
    })
    for ip in ips:
        if not ip_ok_re.search(ip):
            hit(f'{label} 疑似真实 IP {ip} : {line[:140]}')
    for m in sslip_re.finditer(line):
        if not sslip_ok_re.match(m.group(0)):
            hit(f'{label} 疑似真实 sslip 域名: {line[:140]}')
            break
    if priv_key_re.search(line):
        hit(f'{label} 私钥块: {line[:80]}')
    if token_re.search(line):
        hit(f'{label} 疑似 token: {line[:80]}')
    if sub_url_re.search(line):
        hit(f'{label} 疑似真实订阅 URL: {line[:100]}')
    for m in hy2_re.finditer(line):
        if not hy2_ok_re.match(m.group(0)):
            hit(f'{label} 疑似真实 hy2 链接: {line[:100]}')
            break
    if pw_assign_re.search(line) and not placeholder_re.search(line):
        hit(f'{label} 疑似硬编码口令/令牌: {line[:100]}')
    if hex_re.search(line):
        hit(f'{label} 长十六进制串(疑似密码/哈希): {line[:100]}')


files = [f for f in os.environ.get('SCAN_FILES', '').splitlines() if f]

for f in files:
    if sens_name_re.search(f) and f != 'config/versions.env':
        hit(f'敏感文件名被跟踪/未忽略: {f}')

text_cache = {}
for f in files:
    p = Path(f)
    if not p.is_file() or f == 'scripts/scan-secrets.sh':
        continue
    raw = p.read_bytes()
    if not raw or b'\x00' in raw:
        continue
    txt = raw.decode('utf-8', errors='replace')
    text_cache[f] = txt
    label = f'[{f}]'
    for idx, text_line in enumerate(txt.splitlines(), 1):
        check_line(label, f'{f}:{idx}:{text_line}')

extra_literals = []
extra_path = Path('.scan-extra')
if extra_path.is_file() and os.access(extra_path, os.R_OK):
    for lit in extra_path.read_text(encoding='utf-8', errors='replace').splitlines():
        if not lit or lit.startswith('#'):
            continue
        extra_literals.append(lit)
        for f in files:
            p = Path(f)
            if not p.is_file():
                continue
            txt = text_cache.get(f)
            if txt is None:
                txt = p.read_bytes().decode('utf-8', errors='replace')
            if lit in txt:
                hit(f'[{f}] 含 .scan-extra 字面量（已隐藏）')

if os.environ.get('SCAN_HIST') == '1':
    hist_args = sys.argv[1:]
    hist_count = os.environ.get('SCAN_HIST_COUNT', '0')
    hist_spec = os.environ.get('SCAN_HIST_SPEC', '')
    print(f'== 扫描 git 历史 ({hist_count} 个提交: {hist_spec})')
    proc = subprocess.Popen(
        ['git', 'log', *hist_args, '-p', '--no-color',
         '--format=commit %H%n%an <%ae>%n%cn <%ce>%n%B%nENDMSG'],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    inmsg = False
    cur_file = ''
    found_extra = [False] * len(extra_literals)
    assert proc.stdout is not None
    for raw_line in proc.stdout:
        line = raw_line.rstrip(b'\r\n').decode('utf-8', errors='replace')
        if commit_line_re.match(line) and len(line) == 47:
            inmsg = True
            for idx, lit in enumerate(extra_literals):
                if not found_extra[idx] and lit in line:
                    found_extra[idx] = True
            continue
        if inmsg and line == 'ENDMSG':
            inmsg = False
            continue
        for idx, lit in enumerate(extra_literals):
            if not found_extra[idx] and lit in line:
                found_extra[idx] = True
        if inmsg:
            check_line('[history]', 'history:COMMIT_MSG:' + line)
            continue
        if line.startswith('diff --git '):
            cur_file = ''
            continue
        if line.startswith('--- a/'):
            cur_file = line[6:]
            continue
        if line.startswith('+++ b/'):
            cur_file = line[6:]
            continue
        if line.startswith('+++ ') or line.startswith('--- '):
            continue
        if line.startswith('+') or line.startswith('-'):
            if cur_file != 'scripts/scan-secrets.sh':
                check_line('[history]', f'history:{cur_file}:{line[1:]}')
    proc.wait()
    for matched in found_extra:
        if matched:
            hit('[history] 含 .scan-extra 字面量（已隐藏）')

    names_out = subprocess.check_output(
        ['git', 'log', *hist_args, '--name-only', '--format='],
        stderr=subprocess.DEVNULL,
    ).decode('utf-8', errors='replace')
    for n in sorted({ln for ln in names_out.splitlines() if ln and hist_sens_re.search(ln)}):
        hit(f'[history] 历史中出现敏感文件名: {n}')

if fail == 0:
    print('OK: 未发现敏感信息')
else:
    print('发现疑似敏感内容，修复后重扫（若是误报，把对应行改成占位符形式）', file=sys.stderr)
raise SystemExit(fail)
PY
