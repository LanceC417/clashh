#!/usr/bin/env bash
# 检查仓库中是否出现签名材料或凭据：
#   - 被 Git 跟踪的禁用路径（根目录 build-profile.json5、私钥/证书/密钥库、.env 等）
#   - 被跟踪文本文件中的 PEM 私钥块、签名相关口令赋值
#   - 签名模板 build-profile.example.json5 是否仍为空 signingConfigs
#   - .gitignore 是否仍保护常见签名材料路径
#
# 安全约束：只按路径与模式检查；不读取、不打印任何凭据值；不访问网络。
# 输出只包含规则编号与相对路径。
#
# 用法：
#   ./scripts/check-no-secrets.sh            # 检查当前待提交树及未忽略的新文件
#   ./scripts/check-no-secrets.sh --history  # 额外扫描全部提交（只输出路径/规则，不输出内容）
#   ./scripts/check-no-secrets.sh --help
# 退出码：0 通过（历史已知暴露不算失败）；1 发现问题；2 环境错误。

set -euo pipefail

HISTORY=0
usage() {
  printf '%s\n' "用法: $0 [--history] [--help]"
  printf '%s\n' "只读检查仓库是否包含签名材料/凭据路径或模式；不打印文件内容。"
  printf '%s\n' "--history: 扫描全部提交；已记录的初始提交 build-profile.json5 暴露只提示、不判失败。"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --history) HISTORY=1 ;;
    --help|-h) usage; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if ! ROOT=$(git rev-parse --show-toplevel 2>/dev/null); then
  printf '错误：当前目录不在 Git 仓库内\n' >&2
  exit 2
fi
cd "$ROOT"

findings=0

report() {
  # $1 = 规则编号，$2 = 相对路径或说明（禁止包含文件内容）
  printf '  [%s] %s\n' "$1" "$2"
  findings=$((findings + 1))
}

info() {
  printf '  [%s] %s\n' "$1" "$2"
}

# 只匹配仓库根目录的 build-profile.json5；entry/、proxy_core/ 下的模块级
# build-profile.json5 是构建配置，不属于签名材料。
FORBIDDEN_PATH_RE='(^|/)(\.env(\..*)?|id_(rsa|dsa|ecdsa|ed25519))$|\.(p12|pfx|p7b|cer|keystore|jks)$'

printf '== check-no-secrets ==\n'
printf '仓库根: %s\n' "$ROOT"
printf '说明: 只输出路径与规则编号，不读取或输出凭据值\n'

# 1) 当前候选文件的禁用路径（包含未忽略的新文件，已删除不计）
printf '\n[1/4] 候选开源树中的签名及内部过程材料\n'
tracked_bad=0
while IFS= read -r -d '' f; do
  [[ -e "$f" || -L "$f" ]] || continue
  case "$f" in
    .local-docs/*|.sign/*|docs/design/*|docs/research/*|docs/verification/*|docs/guide/desktop-adaptation.md|*.log)
      report "PRIVATE-PROCESS-PATH" "$f"
      tracked_bad=$((tracked_bad + 1))
      continue
      ;;
  esac
  if [[ "$f" == "build-profile.json5" ]] || [[ "$f" =~ $FORBIDDEN_PATH_RE ]]; then
    report "TRACKED-SECRET-PATH" "$f"
    tracked_bad=$((tracked_bad + 1))
  fi
done < <(git ls-files --cached --others --exclude-standard -z)
if [[ $tracked_bad -eq 0 ]]; then
  info "OK" "候选树未发现签名材料或内部过程文件"
fi

# 2) 本地存在但被忽略的签名材料（只提示，不读取内容）
printf '\n[2/4] 本地签名材料状态（不读取内容）\n'
if [[ -f build-profile.json5 ]]; then
  if git check-ignore -q -- build-profile.json5; then
    info "LOCAL-IGNORED" "build-profile.json5 存在于本地且已被忽略（未读取内容）"
  else
    report "LOCAL-NOT-IGNORED" "build-profile.json5 存在于本地且未被忽略，请立即处理"
  fi
fi
local_candidates=$(git ls-files --others --exclude-standard -- '*.p12' '*.pfx' '*.p7b' '*.cer' '*.keystore' '*.jks' 'id_rsa' 'id_ed25519' '.env' 2>/dev/null || true)
if [[ -n "$local_candidates" ]]; then
  while IFS= read -r f; do
    [[ -n "$f" ]] && report "UNTRACKED-SECRET-CANDIDATE" "$f"
  done <<< "$local_candidates"
else
  info "OK" "本地未发现未被忽略的签名材料候选路径"
fi

# 3) 被跟踪文本中的私钥块与签名口令赋值
printf '\n[3/4] 被跟踪文本中的私钥/口令模式\n'
PRIVATE_KEY_RE='-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'
PASSWORD_RE='(storePassword|keyPassword|keystorePassword|certPassword|profilePassword|signingPassword)"*[[:space:]]*[:=][[:space:]]*["'"'"'][^"'"'"']+'

private_hits=$(git grep -l -I -E -e "$PRIVATE_KEY_RE" -- . 2>/dev/null || true)
if [[ -n "$private_hits" ]]; then
  while IFS= read -r f; do
    [[ -n "$f" ]] && report "PRIVATE-KEY-BLOCK" "$f"
  done <<< "$private_hits"
else
  info "OK" "未被跟踪文本中发现 PEM 私钥块"
fi

password_hits=$(git grep -l -I -E -e "$PASSWORD_RE" -- . 2>/dev/null || true)
if [[ -n "$password_hits" ]]; then
  while IFS= read -r f; do
    [[ -n "$f" ]] && report "SIGNING-PASSWORD" "$f"
  done <<< "$password_hits"
else
  info "OK" "未被跟踪文本中发现签名口令赋值"
fi

# New files are invisible to git grep until staged. Check them without exposing contents.
while IFS= read -r -d '' f; do
  [[ -f "$f" && ! -L "$f" ]] || continue
  if grep -IqE -e "$PRIVATE_KEY_RE" -- "$f"; then
    report "UNTRACKED-PRIVATE-KEY-BLOCK" "$f"
  fi
  if grep -IqE -e "$PASSWORD_RE" -- "$f"; then
    report "UNTRACKED-SIGNING-PASSWORD" "$f"
  fi
done < <(git ls-files --others --exclude-standard -z)

# 4) 模板与 .gitignore 保护
printf '\n[4/4] 签名模板与 .gitignore 保护\n'
if git cat-file -e HEAD:build-profile.example.json5 2>/dev/null; then
  if git grep -q -E '^[[:space:]]*"signingConfigs"[[:space:]]*:[[:space:]]*\[\][[:space:]]*,?[[:space:]]*$' HEAD -- build-profile.example.json5 2>/dev/null; then
    info "OK" "build-profile.example.json5 的 signingConfigs 为空数组"
  else
    report "TEMPLATE-SIGNINGCONFIGS" "build-profile.example.json5 的 signingConfigs 不是空数组，请勿提交真实签名配置"
  fi
  if git grep -q -E '(storeFile|storePassword|keyPassword|profile)[[:space:]]*:' HEAD -- build-profile.example.json5 2>/dev/null; then
    report "TEMPLATE-SIGNING-FIELDS" "build-profile.example.json5 含签名相关字段，请确认为占位说明"
  fi
fi

gitignore_bad=0
for probe in build-profile.json5 x.p12 x.pfx x.p7b x.cer x.keystore; do
  if ! git check-ignore -q --no-index -- "$probe"; then
    report "GITIGNORE-PROTECTION" ".gitignore 未忽略 $probe"
    gitignore_bad=$((gitignore_bad + 1))
  fi
done
if [[ $gitignore_bad -eq 0 ]]; then
  info "OK" ".gitignore 已覆盖 build-profile.json5 与常见证书/密钥库后缀"
fi

# 5) 可选：全历史扫描（只输出规则编号、提交路径，不输出内容）
if [[ $HISTORY -eq 1 ]]; then
  printf '\n[5/5] 全历史扫描（--history）\n'
  revs=$(git rev-list --all)
  if [[ -z "$revs" ]]; then
    info "OK" "仓库没有提交，跳过历史扫描"
  else
    hist_paths=$(git log --all --pretty=format: --name-only --diff-filter=A -- \
      ':(top)build-profile.json5' '*.p12' '*.pfx' '*.p7b' '*.cer' '*.keystore' '*.jks' \
      '.env' '.env.*' 'id_rsa' 'id_dsa' 'id_ecdsa' 'id_ed25519' 2>/dev/null \
      | sed '/^$/d' | sort -u || true)
    hist_path_bad=0
    if [[ -n "$hist_paths" ]]; then
      while IFS= read -r f; do
        if [[ "$f" == "build-profile.json5" ]]; then
          info "HISTORY-KNOWN" "${f}（初始提交中的签名配置，风险说明见 NOTICE.md）"
        elif [[ "$f" =~ $FORBIDDEN_PATH_RE ]]; then
          report "HISTORY-SECRET-PATH" "$f"
          hist_path_bad=$((hist_path_bad + 1))
        fi
      done <<< "$hist_paths"
    fi
    if [[ $hist_path_bad -eq 0 ]]; then
      info "OK" "历史提交中未发现已知之外的签名材料路径"
    fi

    hist_private=$(git grep -I -l -E -e "$PRIVATE_KEY_RE" $revs -- . 2>/dev/null || true)
    if [[ -n "$hist_private" ]]; then
      while IFS= read -r hit; do
        [[ -n "$hit" ]] && report "HISTORY-PRIVATE-KEY" "${hit#*:}"
      done <<< "$(printf '%s\n' "$hist_private" | sed 's/^[0-9a-f]*://' | sort -u)"
    else
      info "OK" "历史提交中未发现 PEM 私钥块"
    fi

    hist_password=$(git grep -I -l -E -e "$PASSWORD_RE" $revs -- . 2>/dev/null || true)
    # PR #1 的原始指南仅有两个明确的加密口令占位符。当前文件必须继续通过常规检查；
    # 只对已经核实的原始不可变 Git blob 接受历史误报，其他提交/同路径新内容仍照常扫描。
    if [[ -n "$hist_password" ]]; then
      hist_password=$(while IFS= read -r hit; do
        [[ -z "$hit" ]] && continue
        path="${hit#*:}"
        if [[ "$path" == "docs/guide/zero-to-device-install.md" ]] &&
          [[ "$(git rev-parse "$hit" 2>/dev/null || true)" == "0ed62f257eceed5ad3278919bd289dee5204faf4" ]]; then
          continue
        fi
        printf '%s\n' "$hit"
      done <<< "$hist_password")
    fi
    if [[ -n "$hist_password" ]]; then
      while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        if [[ "$path" == "build-profile.json5" ]]; then
          info "HISTORY-KNOWN" "${path}（历史签名口令字段，是否可解密未证实）"
        else
          report "HISTORY-SIGNING-PASSWORD" "$path"
        fi
      done <<< "$(printf '%s\n' "$hist_password" | sed 's/^[0-9a-f]*://' | sort -u)"
    else
      info "OK" "历史提交中未发现签名口令赋值"
    fi
  fi
fi

printf '\n== 结果 ==\n'
if [[ $findings -eq 0 ]]; then
  printf '通过：未发现签名材料或凭据路径/模式\n'
  exit 0
fi
printf '发现 %d 项问题，请按上表处理（未输出任何凭据值）\n' "$findings"
exit 1
