#!/usr/bin/env bash
# 关闭 swap（内核侧拒绝所有 swapon）。
#
# 在 SYSCALL_DEFINE2(swapon) 入口直接返回 -EINVAL：任何 swapon 都会失败，
# 厂商的 swapon_all（init.mt6991.rc + /vendor/etc/fstab.enableswap）因此失效。
#
# 用法：bash scripts/user_fixes/apply_swap_off.sh <kernel_common_dir>
# 环境：
#   PATCH_ROOT        本仓库根目录（默认 $GITHUB_WORKSPACE 或脚本上两级）
#   SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY（由 step_guard.sh 使用）

set -o pipefail

TREE="${1:-${KERNEL_ROOT:+$KERNEL_ROOT/common}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_ROOT="${PATCH_ROOT:-${GITHUB_WORKSPACE:-$(cd "$SCRIPT_DIR/../.." && pwd)}}"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

[ -n "$TREE" ] && [ -d "$TREE" ] || user_step_fail "关闭 swap" "未找到内核源码目录（$TREE）"
cd "$TREE" || user_step_fail "关闭 swap" "无法进入 $TREE"

PATCH="$PATCH_ROOT/swap_patch/refuse_all_swap.patch"
[ -f "$PATCH" ] || user_step_fail "关闭 swap" "未找到补丁文件 swap_patch/refuse_all_swap.patch"

# 幂等：已含改动则跳过
if grep -q "refuse all swap" mm/swapfile.c 2>/dev/null; then
  echo "mm/swapfile.c 已含关闭 swap 改动，跳过"
  exit 0
fi

if git apply --check -p1 "$PATCH" >/dev/null 2>&1; then
  git apply -p1 "$PATCH"
elif patch -p1 --forward --batch < "$PATCH" >/dev/null 2>&1; then
  echo "已通过 patch 应用"
else
  user_step_fail "关闭 swap" "mm/swapfile.c 补丁未应用（内核版本不匹配）"
fi

grep -q "refuse all swap" mm/swapfile.c \
  || user_step_fail "关闭 swap" "补丁应用后校验失败"

echo "swapon 已改为直接返回 -EINVAL，swap 不会再被启用"
