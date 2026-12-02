#!/usr/bin/env bash
# 校验 slab 分配 node，规避厂商模块越界导致的整机重启。
#
# 厂商树外 zcache 模块在启动早期会把未初始化 / 越界的 node 值沿
# prio_store → alloc_io_context 传进 slab 慢路径，越界索引 s->node[node]
# 触发 UBSAN array index out of bounds；CONFIG_UBSAN_TRAP=y 时直接整机 panic 重启。
# 这里在 slab 慢路径入口把非法 node 收敛为 NUMA_NO_NODE，覆盖 sysfs / ioctl 等所有入口。
#
# 这是本问题的根治层（内核侧不再信任任何调用方传入的 node 值）；原先配套的
# 「sysfs 入口静默吞掉 /sys/zcache/prio 写入」补丁已移除 —— 它只堵一条入口、
# 让厂商调优参数静默失效、并掩盖后续真实故障信号。
# CONFIG_UBSAN_TRAP 保持开启：若厂商模块还有别的越界，继续当场上报，而不是静默写坏内存。
#
# 用法：bash scripts/user_fixes/apply_node_guard.sh <kernel_common_dir>
# 环境：PATCH_ROOT / SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY

set -o pipefail

TREE="${1:-${KERNEL_ROOT:+$KERNEL_ROOT/common}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_ROOT="${PATCH_ROOT:-${GITHUB_WORKSPACE:-$(cd "$SCRIPT_DIR/../.." && pwd)}}"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

[ -n "$TREE" ] && [ -d "$TREE" ] || user_step_fail "slab node 校验" "未找到内核源码目录（$TREE）"
cd "$TREE" || user_step_fail "slab node 校验" "无法进入 $TREE"

PATCH="$PATCH_ROOT/prio_patch/slab_node_guard.patch"
[ -f "$PATCH" ] || user_step_fail "slab node 校验" "未找到补丁文件 prio_patch/slab_node_guard.patch"

# 幂等：已含改动则跳过
if grep -q "ZCACHE_NODE_GUARD" mm/slub.c 2>/dev/null; then
  echo "mm/slub.c 已含 node 校验改动，跳过"
  exit 0
fi

if git apply --check -p1 "$PATCH" >/dev/null 2>&1; then
  git apply -p1 "$PATCH"
elif patch -p1 --forward --batch < "$PATCH" >/dev/null 2>&1; then
  echo "已通过 patch 应用"
else
  # 固定补丁未匹配当前内核版本（函数签名 / 行号差异），回退到版本无关注入器：
  # 用 ___slab_alloc（三下划线慢路径核心函数，5.10-6.12 所有版本共用此名）
  # 作为锚点，在函数体开头注入 node 校验。
  echo "固定补丁未匹配当前内核版本，回退到版本无关注入（___slab_alloc 锚点）..."
  INJECT="$PATCH_ROOT/prio_patch/inject_node_guard.py"
  [ -f "$INJECT" ] \
    || user_step_fail "slab node 校验" "未找到版本无关注入器 prio_patch/inject_node_guard.py"
  python3 "$INJECT" \
    || user_step_fail "slab node 校验" "版本无关注入也失败：未找到 ___slab_alloc 或注入异常"
fi

grep -q "ZCACHE_NODE_GUARD" mm/slub.c \
  || user_step_fail "slab node 校验" "补丁应用后校验失败"

echo "已在 slab 慢路径入口校验 node（非法值收敛为 NUMA_NO_NODE）"
