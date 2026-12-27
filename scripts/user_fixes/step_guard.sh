#!/usr/bin/env bash
# 本仓库自建功能步骤的「不兼容处理」公共实现。
#
# 被 scripts/user_fixes/ 下的各步骤 source：
#   source "$GITHUB_WORKSPACE/scripts/user_fixes/step_guard.sh"
#   user_step_fail "关闭 swap" "未找到 swap_patch/refuse_all_swap.patch"
#
# 语义：
#   SKIP_INCOMPATIBLE=true  -> 打 warning、写 step summary、置 <NAME>_SKIPPED=true 后 exit 0
#   否则                    -> 打 error 后 exit 1
#
# 之所以抽成公共文件：skip_incompatible 的行为只在这里定义一次，
# 上游 build.yml 改动时不必逐步骤重写这段样板。

set -o pipefail

user_step_fail() {
  local title="${1:-未知步骤}"
  local reason="${2:-未提供原因}"
  local flag="${3:-}"

  if [ "${SKIP_INCOMPATIBLE:-false}" = "true" ]; then
    echo "::warning title=${title} 已跳过::${reason}"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      printf '\n> ⏭️ **%s** 已自动跳过：%s（构建未中断）\n' "$title" "$reason" >> "$GITHUB_STEP_SUMMARY"
    fi
    if [ -n "$flag" ] && [ -n "${GITHUB_ENV:-}" ]; then
      echo "${flag}=true" >> "$GITHUB_ENV"
    fi
    exit 0
  fi

  echo "::error::${reason}"
  exit 1
}
