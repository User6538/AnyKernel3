#!/usr/bin/env bash
# SUSFS 主补丁应用之后的本仓库自建修补。
#
# 目前只有一项：稳定 SELinux access 序列（seqno）。
# 本仓库早前从 LingLuo17/AnyKernel3 的 fix(susfs): stabilize SELinux access
# sequences 移植了该逻辑；参考项目在 2026-11-28 的重构中又删掉了它（上游不再需要），
# 因此这里做成完全幂等：仅当目标内核确实存在 SUSFS 的 AV 决策 helper 且尚未固定
# seqno 时才改；上游已自行处理时自动跳过，不产生任何源码改动。
#
# 目的：SUSFS 用自己的 AV 决策 helper 处理隐藏访问路径，不把实时的 policy
# generation 通过 /selinux/access 暴露出去。不改动内核自身的 avd_init()。
#
# 用法：bash scripts/user_fixes/post_susfs_fixes.sh <kernel_root>/common
# 环境：SKIP_INCOMPATIBLE / GITHUB_ENV / GITHUB_STEP_SUMMARY（由 step_guard.sh 使用）

set -o pipefail

TREE="${1:-${KERNEL_ROOT:+$KERNEL_ROOT/common}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=step_guard.sh
source "$SCRIPT_DIR/step_guard.sh"

if [ -z "$TREE" ] || [ ! -d "$TREE" ]; then
  user_step_fail "SUSFS 后处理" "未找到内核源码目录（$TREE）"
fi

cd "$TREE" || user_step_fail "SUSFS 后处理" "无法进入内核源码目录 $TREE"

changed=0
for f in security/selinux/ss/services.c security/selinux/hooks.c; do
  [ -f "$f" ] || continue
  if grep -q 'void susfs_security_compute_av_user' "$f" && ! grep -q 'avd->seqno = 1;' "$f"; then
    if python3 - "$f" <<'PYEOF'
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8", errors="surrogateescape") as fh:
    text = fh.read()

match = re.search(r"void susfs_security_compute_av_user\(", text)
if not match:
    raise SystemExit("SUSFS AV helper not found")
end = text.find("\n}\n", match.start())
if end < 0:
    raise SystemExit("SUSFS AV helper is incomplete")
body = text[match.start():end]
needle = "\tavd_init(policy, avd);"
if body.count(needle) != 1:
    raise SystemExit("unexpected SUSFS AV initialization")
body = body.replace(needle, needle + "\n\tavd->seqno = 1;", 1)
text = text[:match.start()] + body + text[end:]
with open(path, "w", encoding="utf-8", errors="surrogateescape") as fh:
    fh.write(text)
PYEOF
    then
      echo "$f: SUSFS access 结果固定为 SELinux sequence 1"
      changed=1
    else
      user_step_fail "SUSFS 后处理" "$f 的 SUSFS AV helper 形态与预期不符（上游写法已变化，请人工核对）"
    fi
  fi
done

if [ "$changed" -eq 0 ]; then
  echo "SUSFS access 序列无需调整（上游未提供该 helper 或已自行处理）"
fi
