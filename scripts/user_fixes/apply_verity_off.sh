#!/usr/bin/env bash
# 关闭 dm-verity 校验（用 #if 0 包掉 verity_verify_io + verity_handle_err 的函数体）。
#
# dm-verity 校验链路：
#   fstab verify flag → init SetUpDmVerity → AvbHandle::SetUpAvbHashtree
#   → kernel dm-verity → verity_verify_io → verity_handle_err
#
# 在内核源码层面把两个核心函数的函数体整体 #if 0 掉，只留一句 return 0：
#   1. verity_verify_io  → return 0（跳过全部哈希计算，校验恒过）
#   2. verity_handle_err → return 0（兜底，错误处理返回非致命）
#
# 为什么是 #if 0 而不是在 { 后插 return 0：函数体以变量声明开头，插在声明前
# 会触发 -Wdeclaration-after-statement（5.10/5.15 为 gnu89），且 return 之后
# 变量全部未使用触发 -Wunused-*；GKI/kleaf 默认 WERROR，两者都会让
# dm-verity-target.c 编译失败。#if 0 在预处理阶段就把函数体丢掉。
#
# 另外，#if 0 会让「只被校验路径调用的静态辅助函数」变成未使用。GKI 6.6 实测：
#   dm-verity-target.c:543:12: error: unused function
#       'verity_verify_pending_blocks' [-Werror,-Wunused-function]
# 该函数上游 5.10-6.18 都没有，是 Android GKI 专有代码，所以只按上游源码验证
# 发现不了。注入器会在文件头部加一段 pragma，仅在本编译单元放行
# -Wunused-function / -Wunused-variable / -Wunused-const-variable。
#
# dm-verity 模块正常加载，first-stage init 正常创建 dm 设备，但校验永远返回成功，
# 修改过的分区照常挂载。不影响 fs-verity（文件级校验，独立链路）。
#
# 用法：bash scripts/user_fixes/apply_verity_off.sh <kernel_common_dir>
# 环境：PATCH_ROOT / SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY

set -o pipefail

TREE="${1:-${KERNEL_ROOT:+$KERNEL_ROOT/common}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_ROOT="${PATCH_ROOT:-${GITHUB_WORKSPACE:-$(cd "$SCRIPT_DIR/../.." && pwd)}}"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

[ -n "$TREE" ] && [ -d "$TREE" ] || user_step_fail "关闭 dm-verity" "未找到内核源码目录（$TREE）"
cd "$TREE" || user_step_fail "关闭 dm-verity" "无法进入 $TREE"

# 定位 dm-verity.c（6.x 在 drivers/md/dm-verity.c）
VERITY_C=""
for cand in drivers/md/dm-verity.c drivers/md/dm-verity-target.c; do
  if [ -f "$cand" ]; then VERITY_C="$cand"; break; fi
done
if [ -z "$VERITY_C" ]; then
  # 兜底按文件名找：必须排除 dm-verity-fec.c / dm-verity-verify-sig.c，
  # 否则 head -1 可能拿到不带 verity_verify_io 的文件，注入器直接失败。
  VERITY_C=$(find drivers/md -maxdepth 1 -name 'dm-verity*.c' 2>/dev/null \
    ! -name 'dm-verity-fec.c' ! -name 'dm-verity-verify-sig.c' | head -1)
fi
[ -n "$VERITY_C" ] && [ -f "$VERITY_C" ] \
  || user_step_fail "关闭 dm-verity" "未找到 drivers/md/dm-verity.c（dm-verity 源码路径异常）"
echo "目标文件: $VERITY_C"

INJECTOR="$PATCH_ROOT/verity_patch/disable_verity.py"
[ -f "$INJECTOR" ] || user_step_fail "关闭 dm-verity" "未找到 verity_patch/disable_verity.py"

# 幂等：只有「#if 0」和「unused 放行 pragma」都在才算完成。
# 早期版本只打 #if 0，遇到这种树仍跑一遍注入器补 pragma（注入器内部幂等）。
if grep -q "dm-verity enforcement disabled" "$VERITY_C" \
   && grep -q "allow unused symbols here" "$VERITY_C"; then
  echo "$VERITY_C 已含 dm-verity 关闭改动（含 unused 放行 pragma），跳过"
  exit 0
fi

python3 "$INJECTOR" "$VERITY_C" \
  || user_step_fail "关闭 dm-verity" \
       "dm-verity.c 注入失败（verity_verify_io / verity_handle_err 未找到，源码可能已重构）"

grep -q "dm-verity enforcement disabled" "$VERITY_C" \
  || user_step_fail "关闭 dm-verity" "注入后校验失败：标记未写入"
grep -q "allow unused symbols here" "$VERITY_C" \
  || user_step_fail "关闭 dm-verity" "注入后校验失败：unused 放行 pragma 未写入（GKI 会因 -Wunused-function 编译失败）"

PATCHED=$(grep -c "dm-verity enforcement disabled" "$VERITY_C" || true)
echo "dm-verity 校验已短路（${PATCHED} 个函数体 #if 0 + unused 放行 pragma，dm 设备仍创建但校验恒过）"
