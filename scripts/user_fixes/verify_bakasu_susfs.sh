#!/usr/bin/env bash
# BakaSU 原生 SUSFS 集成校验（形态无关）。
#
# BakaSU 与 FinaSU 结构不同：无 extension/susfs.c，execve 入口由上游 Kbuild
# 的 inline_hook_check.mk 在编译期自检；selinux_hide 位于 feature/selinux_hide/
# 子目录且 my_write_access 是 static（patch_memory 热补丁，不要求全局导出）。
# 因此这里只校验 BakaSU 真正被 50_add 主补丁依赖、且缺失必然链接失败的符号：
#   - Kconfig 的 KSU_SUSFS 菜单
#   - 三参全局 ksu_handle_setresuid（kernel/sys.c 内联调用）
#   - core/init.c 调用 susfs_init()
#   - selinux_hide_susfs.c 存在（SUSFS 侧 SELinux 修复翻译单元）
#
# 符号判定用 scripts/user_fixes/check_native_symbol.py（只判断「是否有非 static
# 函数定义、参数个数是否匹配」），上游加链接宏 / __nocfi / 换行 / 改参数名都不会误报。
#
# 用法：bash scripts/user_fixes/verify_bakasu_susfs.sh <kernel_root>
# 环境：SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY（由 step_guard.sh 使用）

set -o pipefail

KERNEL_ROOT="${1:-${KERNEL_ROOT:-}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

if [ -z "$KERNEL_ROOT" ] || [ ! -d "$KERNEL_ROOT/KernelSU/kernel" ]; then
  user_step_fail "BakaSU SUSFS 校验" "未找到 $KERNEL_ROOT/KernelSU/kernel（KernelSU 未检出）"
fi

KSU="$KERNEL_ROOT/KernelSU/kernel"

if [ ! -f "$KSU/hook/setuid_hook.c" ]; then
  user_step_fail "BakaSU SUSFS 校验" "BakaSU 缺少 hook/setuid_hook.c，上游结构可能已变化"
fi

# Kconfig 自带完整 KSU_SUSFS 菜单（build.yml 写入的 CONFIG_KSU_SUSFS* 必须有定义）。
for OPT in KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT \
           KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
           KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP; do
  grep -qE "^[[:space:]]*config[[:space:]]+$OPT([[:space:]]|$)" "$KSU/Kconfig" \
    || user_step_fail "BakaSU SUSFS 校验" "BakaSU Kconfig 缺少 config $OPT（上游结构可能已变化）"
done

# 三参数 SUSFS 实现（内核侧 kernel/sys.c 的 3 参调用依赖该签名）。
python3 "$SCRIPT_DIR/check_native_symbol.py" "$KSU/hook/setuid_hook.c" \
  ksu_handle_setresuid --global --params 3 \
  || user_step_fail "BakaSU SUSFS 校验" \
       "BakaSU setuid_hook.c 缺少三参数全局 ksu_handle_setresuid（上游结构可能已变化）"

# SELinux 隐藏的 SUSFS 修复翻译单元。BakaSU 把它拆到 feature/selinux_hide/ 子目录；
# 上游若挪回单文件 selinux_hide.c 或改名，兼容两处位置。
if [ ! -f "$KSU/feature/selinux_hide/selinux_hide_susfs.c" ] \
  && [ ! -f "$KSU/feature/selinux_hide.c" ]; then
  user_step_fail "BakaSU SUSFS 校验" \
    "BakaSU 缺少 selinux_hide_susfs.c（SUSFS 侧 SELinux 修复），上游结构可能已变化"
fi

# susfs_init() 由驱动 init 原生调用；容忍空格 / 换行。
grep -qE 'susfs_init[[:space:]]*\([[:space:]]*\)[[:space:]]*;' "$KSU/core/init.c" \
  || user_step_fail "BakaSU SUSFS 校验" "BakaSU init.c 未调用 susfs_init()（上游结构可能已变化）"

echo "BakaSU 原生 SUSFS 集成校验通过（形态无关符号校验）"
