#!/usr/bin/env bash
# 去掉 KernelSU 内核「完整版本」里的 @ 品牌 / 分支后缀。
#
# 上游 scripts/ksu_post_setup.sh 会把版本串改写成：
#   v<tag>-<sha>@LingLuo      SukiSU-Nova（builtin 与 main 都是）
#   v<tag>-<sha>@LingLuo      FinaSU（把分支表达式换成分支名，CI 下本是 @HEAD）
#   v<tag>-<sha>@BakaSU       BakaSU（由 CONFIG_KSU_FULL_NAME_FORMAT 拼接）
# 本脚本在其之后运行，把 @ 及后缀整段删掉，只留 v<tag>-<sha>。
#
# 这是构建期文本处理，不涉及内核源码，也不影响 KSU 版本号（30000+n）与
# 管理器 versionCode 的对齐关系。
#
# 用法：bash scripts/user_fixes/version_no_brand.sh <KSU_DIR> <sukisu|finasu|bakasu|auto>
#
# 设计原则：删不掉只告警，不中断构建——版本串带个后缀不影响功能。

set -o pipefail

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"

if [ ! -d "$KSU_DIR/kernel" ]; then
  echo "::warning::未找到 $KSU_DIR/kernel，跳过内核版本后缀清理"
  exit 0
fi

targets=()
for f in "$KSU_DIR/kernel/kbuild-config/version.mk" "$KSU_DIR/kernel/Kbuild"; do
  [ -f "$f" ] && targets+=("$f")
done

if [ ${#targets[@]} -eq 0 ]; then
  echo "::warning::$KSU_DIR 下没有 version.mk / Kbuild，跳过内核版本后缀清理"
  exit 0
fi

changed=0
for f in "${targets[@]}"; do
  # 只处理 KSU_VERSION_FULL 赋值行，避免误伤其它变量。
  # 匹配行尾的 @<后缀>：@LingLuo、@HEAD、@main、@$(call git_branch)、@$(KSU_VERSION_BRANCH)
  if grep -qE '^[[:space:]]*KSU_VERSION_FULL[[:space:]]*:=' "$f"; then
    if grep -qE '@(\$\([A-Za-z_]+\)|LingLuo|[A-Za-z0-9._/-]+)[[:space:]]*$' "$f"; then
      sed -i -E '/^[[:space:]]*KSU_VERSION_FULL[[:space:]]*:=/ s/@(\$\([A-Za-z_]+\)|LingLuo|[A-Za-z0-9._/-]+)[[:space:]]*$//' "$f"
      changed=1
      echo "已移除 $(basename "$f") 的 KSU_VERSION_FULL @ 后缀"
    fi
  fi
done

# BakaSU：上游 ksu_post_setup.sh 会把 REPO_NAME 改成 LingLuo，这里改回原名，
# 避免管理器侧品牌显示错误（版本串里的 @%REPO_NAME% 已由 build.yml 去掉）。
if [ "$MODE" = "bakasu" ] || [ "$MODE" = "auto" ]; then
  kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ] && grep -qE '^REPO_NAME[[:space:]]*:=[[:space:]]*LingLuo$' "$kbuild"; then
    sed -i -E 's/^REPO_NAME[[:space:]]*:=[[:space:]]*LingLuo$/REPO_NAME := BakaSU/' "$kbuild"
    changed=1
    echo "已把 REPO_NAME 恢复为 BakaSU"
  fi
fi

if [ "$changed" -eq 0 ]; then
  echo "内核版本串没有需要清理的 @ 后缀"
fi

exit 0
