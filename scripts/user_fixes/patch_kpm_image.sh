#!/usr/bin/env bash
# KPM 构建期修补：用 kptools(patch_linux) 把 kpimg 打进已编译的 Image。
#
# 这是 use_kpm=patched 的第二步。第一步（CONFIG_KPM=y）在 build.yml 的
# 「配置内核选项」里完成；本脚本只做产物侧修补。
#
# patch_linux 是内置 kpimg 的 kptools：无参数运行时默认读取 ./Image 并输出 ./oImage。
#
# 用法：bash scripts/user_fixes/patch_kpm_image.sh <image_dir>
# 环境：SUKISU_PATCHES / SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY

set -o pipefail

TARGET_PATH="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

[ -n "$TARGET_PATH" ] || user_step_fail "KPM 构建期修补" "未传入 Image 所在目录"
[ -d "$TARGET_PATH" ] || user_step_fail "KPM 构建期修补" "目录不存在：$TARGET_PATH"
[ -f "$TARGET_PATH/Image" ] \
  || user_step_fail "KPM 构建期修补" "未找到 $TARGET_PATH/Image，无法应用 KPM 补丁"

TOOL="${SUKISU_PATCHES:-}/kpm/patch_linux"
cd "$TARGET_PATH" || user_step_fail "KPM 构建期修补" "无法进入 $TARGET_PATH"

if ! cp -f "$TOOL" ./patch; then
  user_step_fail "KPM（构建期修补）" \
    "未找到 KPM 修补工具 $TOOL，已跳过 KPM 构建期修补，使用未修补 Image" KPM_SKIPPED
fi
chmod 755 ./patch

if ! ./patch; then
  user_step_fail "KPM（构建期修补）" \
    "patch_linux 执行失败（可能不适配当前内核版本），已跳过 KPM 构建期修补，使用未修补 Image" KPM_SKIPPED
fi

if [ ! -f ./oImage ]; then
  user_step_fail "KPM（构建期修补）" \
    "KPM 补丁未生成 oImage（patch_linux 可能不适配当前内核版本），已跳过 KPM 构建期修补，使用未修补 Image" KPM_SKIPPED
fi

mv -f ./oImage ./Image
echo "已用 kptools 在构建期完成 KPM 修补"

# boot-lz4 变体直接打包 Image.lz4，修补后必须同步重建，否则该变体不含 KPM。
if [ -f ./Image.lz4 ]; then
  if command -v lz4 >/dev/null 2>&1; then
    lz4 -f -9 --content-size ./Image ./Image.lz4
    echo "已同步重建 Image.lz4"
  else
    user_step_fail "KPM（构建期修补）" \
      "缺少 lz4 命令，无法重建已修补的 Image.lz4（该变体将不含 KPM）" KPM_SKIPPED
  fi
fi
