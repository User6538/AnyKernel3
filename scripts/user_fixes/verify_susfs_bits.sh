#!/usr/bin/env bash
# 应用 SUSFS 补丁之前的私有位占用校验（包装 verify_susfs_bits.py）。
#
# 只做校验：冲突 -> 中断构建；无法判定 -> 告警但继续。
# 不修改任何 SUSFS 特性开关，也不改动内核源码。
#
# 用法：bash scripts/user_fixes/verify_susfs_bits.sh [kernel_root]
# 环境：SUSFS4KSU（可选）/ SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY

set -o pipefail

KERNEL_ROOT="${1:-${KERNEL_ROOT:-}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

KROOT="${KERNEL_ROOT:+$KERNEL_ROOT/common}"
if [ -z "$KROOT" ] || [ ! -d "$KROOT" ]; then
  KROOT="common"
fi
if [ ! -d "$KROOT" ]; then
  user_step_fail "SUSFS 私有位校验" "未找到内核源码目录（$KROOT）"
fi

echo "校验 SUSFS 私有位在目标内核中的占用情况..."
python3 "$SCRIPT_DIR/verify_susfs_bits.py" --kernel-root "$KROOT"
