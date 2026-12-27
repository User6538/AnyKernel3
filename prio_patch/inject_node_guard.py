#!/usr/bin/env python3
"""版本无关的 slab node guard 注入器。

以 ___slab_alloc（slab 慢路径核心函数，5.10-6.18 均为此名）为锚点，在其
第一条语句 stat(s, ALLOC_SLOWPATH) 之前注入 node 范围校验：

    if (unlikely(node < NUMA_NO_NODE || node >= (int)nr_node_ids))
        node = NUMA_NO_NODE;

为什么锚在 stat() 而不是函数左花括号：
  1. ___slab_alloc 的函数体以局部变量声明开头（void *freelist; struct slab *slab; ...）。
     在内核里把语句插到声明之前会触发 -Wdeclaration-after-statement，5.10/5.15
     还是 gnu89，属于「ISO C90 forbids mixed declarations and code」；开了
     CONFIG_WERROR 时直接编译失败。
  2. stat(s, ALLOC_SLOWPATH) 是函数体第一条语句，5.10/5.15/6.1/6.6/6.12/6.18
     全部存在且全文件只出现一次，正好在声明之后、所有 node 使用之前。

为什么不放在 __slab_alloc（两下划线包装函数）：
  __slab_alloc 只是「关抢占上下文」的包装，kmem_cache_alloc_bulk 等路径会直接
  调用 ___slab_alloc。放在 ___slab_alloc 才能覆盖全部慢路径入口。

合法 node（0..nr_node_ids-1 与 NUMA_NO_NODE=-1）行为不变；非法值收敛为
NUMA_NO_NODE，由 slab 走本地节点，s->node[node] 越界与 node_state() 越界
都不会再发生。
"""
import os
import re
import sys

P = "mm/slub.c"
MARK = "ZCACHE_NODE_GUARD"
ANCHOR = "\n\tstat(s, ALLOC_SLOWPATH);"

try:
    src = open(P, encoding="utf-8", errors="surrogateescape").read()
except OSError as e:
    print("::error::无法读取 mm/slub.c: %s" % e)
    raise SystemExit(1)

# 幂等：已含守卫则跳过
if MARK in src:
    print("mm/slub.c 已含 %s，跳过" % MARK)
    raise SystemExit(0)

# 锚点：___slab_alloc 是 slab 慢路径核心函数（5.10-6.18 共用此名）。
# 函数签名可能跨多行，用 [\s\S]*? 非贪婪匹配到 )，再匹配到函数体 {。
# ^static 确保匹配的是函数定义而非注释/字符串中的引用。
pat = re.compile(
    r'^(static\s+(?:__always_inline\s+|noinline\s+)?void\s*\*\s*'
    r'___slab_alloc\s*\([\s\S]*?\)\s*)\{',
    re.MULTILINE,
)
m = pat.search(src)
if not m:
    print("::error::未找到 ___slab_alloc 函数定义，无法注入 node 校验")
    print("::error::请检查 mm/slub.c 是否使用了不同的慢路径函数名")
    raise SystemExit(1)

body_start = m.end()  # 函数体 { 之后
body_end = src.find("\n}", body_start)
if body_end < 0:
    print("::error::无法定位 ___slab_alloc 函数体结尾")
    raise SystemExit(1)

# 在函数体内找第一条语句 stat(s, ALLOC_SLOWPATH)，插在它之前（声明之后）
pos = src.find(ANCHOR, body_start, body_end)
if pos < 0:
    print("::error::___slab_alloc 内未找到锚点 stat(s, ALLOC_SLOWPATH);")
    print("::error::该锚点在 5.10-6.18 均存在；若目标内核已改写，请人工确认插入点")
    raise SystemExit(1)

GUARD = (
    '\n'
    '\t/* ZCACHE_NODE_GUARD: 厂商树外 zcache 模块在启动早期会把未初始化/越界\n'
    '\t * 的 node 值沿 prio_store -> alloc_io_context 传进 slab 慢路径；该值\n'
    '\t * 随后被 get_partial() -> get_node() 用来索引定长数组 s->node[node]\n'
    '\t * （node[MAX_NUMNODES]），触发 UBSAN array index out of bounds；\n'
    '\t * CONFIG_UBSAN_TRAP=y 时直接整机 panic 重启。这里把非法 node 收敛为\n'
    '\t * NUMA_NO_NODE（由 slab 走本地节点），合法调用方行为不变，该越界\n'
    '\t * 也就无法再从任何入口（sysfs / ioctl / 其它）发生。\n'
    '\t *\n'
    '\t * 放在第一条语句 stat() 之前、局部变量声明之后：避免 mixed\n'
    '\t * declarations（-Wdeclaration-after-statement / gnu89 报错）。\n'
    '\t * 比较用 (int)nr_node_ids 显式转换：nr_node_ids 是 unsigned int，\n'
    '\t * 直接比较会把 NUMA_NO_NODE(-1) 提升成 UINT_MAX 而误判。 */\n'
    '\tif (unlikely(node < NUMA_NO_NODE || node >= (int)nr_node_ids))\n'
    '\t\tnode = NUMA_NO_NODE;\n'
)

src = src[:pos] + GUARD + src[pos:]

open(P, "w", encoding="utf-8", errors="surrogateescape", newline="\n").write(src)

# 验证写入成功，且守卫确实落在 ___slab_alloc 内、锚点之前
verify = open(P, encoding="utf-8", errors="surrogateescape").read()
if verify.count(MARK) != 1:
    print("::error::注入后校验失败：%s 出现次数 != 1" % MARK)
    raise SystemExit(1)

m2 = pat.search(verify)
pos2 = verify.find(ANCHOR, m2.end()) if m2 else -1
guard_pos = verify.find(MARK)
if not m2 or pos2 < 0 or not (m2.end() < guard_pos < pos2):
    print("::error::注入位置校验失败：守卫不在 ___slab_alloc 的 stat() 之前")
    raise SystemExit(1)

print("已在 ___slab_alloc 入口校验 node（非法值收敛为 NUMA_NO_NODE）")
