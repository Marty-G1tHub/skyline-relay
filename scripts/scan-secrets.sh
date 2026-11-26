#!/usr/bin/env bash
# 提交/推送前的脱敏扫描：工作树（含未跟踪但未被忽略的文件）+ 全部 git 历史。发现任何疑似敏感内容 → 退出码 1。
#   scripts/scan-secrets.sh                # 扫描
#   scripts/scan-secrets.sh --tree-only    # 不扫 git 历史
#   scripts/scan-secrets.sh --range A..B   # 工作树 + 只扫指定提交范围（pre-push 用；含提交信息）
# 额外的“精确字面量”（你的真实 IP/域名/密码…）可写在 .scan-extra（每行一个，已在 .gitignore，不会入库）。
set -uo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."  || exit 1
TREE_ONLY=0; HIST=(--all)
case "${1:-}" in
  --tree-only) TREE_ONLY=1 ;;
  --range) [ -n "${2:-}" ] || { echo "用法: $0 --range <rev-range>" >&2; exit 2; }; read -ra HIST <<<"$2" ;;
  "") ;;
  *) echo "未知参数: $1" >&2; exit 2 ;;
esac
FAIL=0
hit() { FAIL=1; printf '\033[31m[LEAK?]\033[0m %s\n' "$*"; }

# 允许的“看起来像秘密但其实是公开校验值”的行：versions.env 里的 sha256 / commit / 指纹
ALLOW_RE='^(history:)?config/versions\.env:'
# config/direct-pin-cidrs.txt：第三方（Rithmic 等）公开网段，只放行“纯 CIDR 行（/24–/32，可带注释）”；其它形式的行照常扫描。
#   注意：不要把自己服务器的 IP 写进这个文件——它会被放行。
ALLOW_RE+='|^(history:)?config/direct-pin-cidrs\.txt:([0-9]+:)?([0-9]{1,3}\.){3}[0-9]{1,3}/(2[4-9]|3[0-2])([[:space:]]*#.*)?$'
# 文档保留 / 公共 / 私网地址白名单
IP_OK='^(0\.0\.0\.0|131\.107\.255\.255$|127\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|203\.0\.113\.|192\.0\.2\.|198\.51\.100\.|198\.18\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|1\.2\.3\.4$|1\.1\.1\.1$|1\.0\.0\.1$|8\.8\.8\.8$|8\.8\.4\.4$|223\.5\.5\.5$|223\.6\.6\.6$|119\.29\.29\.29$|114\.114\.114\.114$|255\.|[0-9]+\.[0-9]+\.[0-9]+\.0$|1\.0\.0\.0$|2\.0\.0\.0$)'

# 提取 stdin 流（格式 "名:内容"）做规则检测
scan_stream() { # label ; stdin lines "path:line"
  local label="$1" l ip
  while IFS= read -r l; do
    [[ "$l" =~ $ALLOW_RE ]] && continue
    # IPv4
    while read -r ip; do
      [ -z "$ip" ] && continue
      [[ "$ip" =~ $IP_OK ]] && continue
      hit "$label 疑似真实 IP $ip : ${l:0:140}"
    done < <(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' <<<"$l" | awk -F. '$1<=255&&$2<=255&&$3<=255&&$4<=255' | sort -u)
    # sslip 域名：只允许文档示例 203-0-113-x / 占位
    if grep -oE '\b[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}\.sslip\.io\b' <<<"$l" | grep -vE '^(203-0-113-[0-9]+|192-0-2-[0-9]+|198-51-100-[0-9]+)\.sslip\.io$' | grep . >/dev/null; then hit "$label 疑似真实 sslip 域名: ${l:0:140}"; fi
    # 私钥块 / 常见 token
    grep -qE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' <<<"$l" && hit "$label 私钥块: ${l:0:80}"
    grep -qE '(ghp_|gho_|ghs_|github_pat_)[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9]{32,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}' <<<"$l" && hit "$label 疑似 token: ${l:0:80}"
    # 订阅 URL 带 token：https://host/<22+字符>/openclash.yaml
    grep -qE 'https?://[^ /"]+/[A-Za-z0-9_-]{22,}/(openclash\.yaml|singbox\.json|hy2\.(txt|b64))' <<<"$l" && hit "$label 疑似真实订阅 URL: ${l:0:100}"
    # hysteria2 链接里的真实密码
    if grep -oE 'hysteria2://[^@ ]+@' <<<"$l" | grep -vE 'hysteria2://(@@|<|\$|\{|PASSWORD|TESTPASSWORD|YOUR|example|HY2_)' | grep . >/dev/null; then hit "$label 疑似真实 hy2 链接: ${l:0:100}"; fi
    # password/pass/auth/token 赋值为长字面量
    grep -qiE '(password|passwd|pass|auth|token|secret)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9+/_=-]{24,}["'"'"']?' <<<"$l" \
      && ! grep -qE '@@|\$\{|\$\(|<[A-Za-z_ ]+>|\$[A-Z_]+' <<<"$l" && hit "$label 疑似硬编码口令/令牌: ${l:0:100}"
    # 长十六进制（>=32）且不在白名单行
    grep -qE '\b[0-9a-fA-F]{32,}\b' <<<"$l" && hit "$label 长十六进制串(疑似密码/哈希): ${l:0:100}"
  done
  return 0
}
echo "== 扫描工作树"
files=$(git ls-files -co --exclude-standard)
[ -n "$files" ] || { echo "无文件"; exit 0; }
# 1) 文件名
while IFS= read -r f; do
  case "$f" in *.pem|*.key|*.secret|*/secrets|secrets|state.env|*.env) [ "$f" = config/versions.env ] || hit "敏感文件名被跟踪/未忽略: $f";; esac
done <<<"$files"
# 2) 内容规则
while IFS= read -r f; do
  [ -f "$f" ] || continue
  [ "$f" = scripts/scan-secrets.sh ] && continue      # 扫描器自身含正则
  grep -Iq . "$f" 2>/dev/null || continue
  scan_stream "[$f]" < <(grep -nI '' "$f" | sed "s#^#$f:#")   # 进程替换：保证 hit 设置的 FAIL 不丢在管道子 shell 里
done <<<"$files"
# 3) .scan-extra 字面量
if [ -r .scan-extra ]; then
  while IFS= read -r lit; do
    [ -z "$lit" ] && continue; case "$lit" in \#*) continue;; esac
    while IFS= read -r f; do [ -f "$f" ] && grep -qF -- "$lit" "$f" 2>/dev/null && hit "[$f] 含 .scan-extra 字面量（已隐藏）"; done <<<"$files"
  done < .scan-extra
else
  echo "  (提示: 没有 .scan-extra；建议把你的真实 IP/域名/密码逐行写进去再扫一遍，该文件不会入库)"
fi

if [ $TREE_ONLY = 0 ] && git rev-parse --git-dir >/dev/null 2>&1 && git rev-parse HEAD >/dev/null 2>&1; then
  echo "== 扫描 git 历史 ($(git rev-list "${HIST[@]}" --count) 个提交: ${HIST[*]})"
  # 给每个 +/- 行加上“文件路径:”前缀（与工作树扫描同一套规则/白名单；扫描器自身文件跳过）。用进程替换，保证 hit 能改到 FAIL。
  scan_stream "[history]" < <(git log "${HIST[@]}" -p --no-color --format='commit %H%n%an <%ae>%n%cn <%ce>%n%B%nENDMSG' 2>/dev/null | awk '
    /^commit [0-9a-f]+$/ && length($0)==47 { inmsg=1; next }
    inmsg && /^ENDMSG$/ { inmsg=0; next }
    inmsg { print "history:COMMIT_MSG:" $0; next }
    /^\+\+\+ b\// { f=substr($0,7); next }
    /^\+\+\+ |^--- / { next }
    /^[+-]/ { if (f != "scripts/scan-secrets.sh") print "history:" f ":" substr($0,2) }')
  if [ -r .scan-extra ]; then
    # 先落到临时文件再 grep：避免 `git log | grep -q` 在 pipefail 下因上游 SIGPIPE 被判为“未命中”
    HTMP=$(mktemp); git log "${HIST[@]}" -p --no-color --format='commit %H%n%an <%ae>%n%cn <%ce>%n%B' >"$HTMP" 2>/dev/null
    while IFS= read -r lit; do
      [ -z "$lit" ] && continue; case "$lit" in \#*) continue;; esac
      grep -qF -- "$lit" "$HTMP" && hit "[history] 含 .scan-extra 字面量（已隐藏）"
    done < .scan-extra
    rm -f "$HTMP"
  fi
  # 历史里出现过的敏感文件名
  while IFS= read -r n; do hit "[history] 历史中出现敏感文件名: $n"; done < <(git log "${HIST[@]}" --name-only --format= 2>/dev/null | sort -u | grep -E '\.(pem|key|secret)$|(^|/)(secrets|state\.env)$')   # 进程替换，避免管道子 shell 吞掉 FAIL
fi

if [ $FAIL -eq 0 ]; then echo "OK: 未发现敏感信息"; else echo "发现疑似敏感内容，修复后重扫（若是误报，把对应行改成占位符形式）" >&2; fi
exit $FAIL
