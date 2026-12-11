#!/usr/bin/env bash
# 发布标签与源码版本一致性检查（只读、无网络、不涉及签名材料）。
#
# 用法：
#   ./scripts/check-release-consistency.sh
#       信息性输出：当前 HEAD 的 versionName/versionCode、最近标签及标签提交版本。
#       历史标签与 main 构建号不一致时只提示，不失败。
#   ./scripts/check-release-consistency.sh --tag v0.2.0
#       校验标签存在、标签名 = v<versionName>、标签提交内 AppScope 版本、
#       标签提交内 release notes 文档。
#   ./scripts/check-release-consistency.sh --tag v0.2.0 --require-worktree-match
#       额外要求当前检出提交就是标签提交，且工作树版本与标签提交一致（CI 用）。
# 退出码：0 通过；1 不一致；2 环境/参数错误。

set -euo pipefail

usage() {
  printf '%s\n' "用法: $0 [--tag <tag>] [--require-worktree-match] [--help]"
  printf '%s\n' "只读检查 AppScope 版本、标签名与标签提交是否一致；不打印任何凭据。"
}

TAG=""
REQUIRE_MATCH=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      [[ $# -ge 2 ]] || { printf '错误：--tag 需要参数\n' >&2; exit 2; }
      TAG="$2"
      shift 2
      ;;
    --require-worktree-match)
      REQUIRE_MATCH=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      printf '未知参数: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! ROOT=$(git rev-parse --show-toplevel 2>/dev/null); then
  printf '错误：当前目录不在 Git 仓库内\n' >&2
  exit 2
fi
cd "$ROOT"

fail=0
check() {
  # $1 = 说明，$2 = 实际值，$3 = 期望值
  if [[ "$2" == "$3" ]]; then
    printf '  [OK] %s: %s\n' "$1" "$2"
  else
    printf '  [FAIL] %s: 实际=%s 期望=%s\n' "$1" "$2" "$3"
    fail=$((fail + 1))
  fi
}

extract_field() {
  # $1 = app.json5 文本，$2 = 字段名
  sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",]*\)\"\{0,1\}.*/\1/p" <<< "$1" | head -n 1
}

read_app_yaml() {
  # $1 = 修订（HEAD 或 tag^{commit}）
  git show "$1:AppScope/app.json5" 2>/dev/null
}

printf '== check-release-consistency ==\n'
printf '仓库根: %s\n' "$ROOT"

HEAD_SRC=$(read_app_yaml HEAD) || { printf '错误：无法读取 HEAD:AppScope/app.json5\n' >&2; exit 2; }
HEAD_NAME=$(extract_field "$HEAD_SRC" versionName)
HEAD_CODE=$(extract_field "$HEAD_SRC" versionCode)
HEAD_COMMIT=$(git rev-parse HEAD)
HEAD_SHORT=$(git rev-parse --short HEAD)

if [[ -z "$HEAD_NAME" || -z "$HEAD_CODE" ]]; then
  printf '错误：HEAD:AppScope/app.json5 缺少 versionName/versionCode\n' >&2
  exit 2
fi

printf '\n当前工作树（HEAD %s）\n' "$HEAD_SHORT"
printf '  versionName=%s versionCode=%s\n' "$HEAD_NAME" "$HEAD_CODE"

NEAREST_TAG=$(git describe --tags --abbrev=0 HEAD 2>/dev/null || true)
if [[ -n "$NEAREST_TAG" ]]; then
  NEAREST_COMMIT=$(git rev-parse "$NEAREST_TAG^{commit}")
  NEAREST_SRC=$(read_app_yaml "$NEAREST_TAG^{commit}" || true)
  NEAREST_NAME=$(extract_field "$NEAREST_SRC" versionName)
  NEAREST_CODE=$(extract_field "$NEAREST_SRC" versionCode)
  printf '\n最近标签 %s\n' "$NEAREST_TAG"
  printf '  指向提交=%s\n' "$NEAREST_COMMIT"
  printf '  versionName=%s versionCode=%s\n' "$NEAREST_NAME" "$NEAREST_CODE"
  if [[ "$NEAREST_NAME" == "$HEAD_NAME" && "$NEAREST_CODE" != "$HEAD_CODE" ]]; then
    printf '  [INFO] 标签提交与当前工作树构建号不同（历史快照，预期不一致；不自动修复）\n'
  fi
else
  printf '\n[INFO] 当前 HEAD 没有可达标签\n'
fi

if [[ -z "$TAG" ]]; then
  printf '\n== 结果 ==\n'
  printf '信息性检查完成；未指定 --tag，不判定失败。\n'
  exit 0
fi

printf '\n校验标签 %s\n' "$TAG"
if ! git rev-parse --verify --quiet "refs/tags/$TAG" >/dev/null; then
  printf '  [FAIL] 标签不存在: %s\n' "$TAG"
  exit 1
fi

TAG_TYPE=$(git cat-file -t "refs/tags/$TAG")
TAG_COMMIT=$(git rev-parse "$TAG^{commit}")
TAG_SRC=$(read_app_yaml "$TAG^{commit}") || { printf '  [FAIL] 标签提交内缺少 AppScope/app.json5\n'; exit 1; }
TAG_NAME=$(extract_field "$TAG_SRC" versionName)
TAG_CODE=$(extract_field "$TAG_SRC" versionCode)
printf '  标签类型=%s\n' "$TAG_TYPE"
printf '  指向提交=%s\n' "$TAG_COMMIT"
printf '  versionName=%s versionCode=%s\n' "$TAG_NAME" "$TAG_CODE"

check "标签内 versionName 非空" "$([[ -n "$TAG_NAME" ]] && echo yes || echo no)" "yes"
check "标签内 versionCode 非空" "$([[ -n "$TAG_CODE" ]] && echo yes || echo no)" "yes"
check "标签名与标签内 versionName 对应" "$TAG" "v$TAG_NAME"
check "标签提交内 release notes 存在" "$(git cat-file -e "$TAG_COMMIT:docs/release-notes/$TAG.md" 2>/dev/null && echo yes || echo no)" "yes"

if [[ $REQUIRE_MATCH -eq 1 ]]; then
  check "当前 HEAD 等于标签提交" "$HEAD_COMMIT" "$TAG_COMMIT"
  check "工作树 versionName 等于标签提交" "$HEAD_NAME" "$TAG_NAME"
  check "工作树 versionCode 等于标签提交" "$HEAD_CODE" "$TAG_CODE"
fi

printf '\n== 结果 ==\n'
if [[ $fail -eq 0 ]]; then
  printf '通过：标签与源码版本一致\n'
  exit 0
fi
printf '发现 %d 项不一致，请修正后重新打新标签（不要移动已有标签）\n' "$fail"
exit 1
