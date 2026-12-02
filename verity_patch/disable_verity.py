#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""
disable_verity.py — disable dm-verity enforcement in the kernel source

在 drivers/md/dm-verity*.c 中找到两个核心函数，用 #if 0 把整个函数体包掉，
只保留一句 return 0:

  verity_verify_io  → 主校验入口，return 0 = 校验恒过、跳过全部哈希比对
  verity_handle_err → 错误处理兜底，return 0 = 非致命（等同 LOGGING 模式）

为什么用 #if 0，而不是在 { 后面直接插 return 0:
  1. verity_verify_io / verity_handle_err 的函数体都以局部变量声明开头。
     把 return 0 插在声明之前，5.10/5.15 还是 -std=gnu89，会触发
     -Wdeclaration-after-statement：
         ISO C90 forbids mixed declarations and code
  2. return 0 之后原函数体的变量全部不可达，触发 -Wunused-variable /
     -Wunused-but-set-variable（例如 struct dm_verity *v = io->v）。
     GKI/kleaf 默认 CONFIG_WERROR=y，上面两类告警都会让 dm-verity-target.c
     编译失败。

  #if 0 把整个函数体交给预处理器丢掉，编译器只看得到 return 0：
  没有混声明、没有未使用变量、也不生成任何校验代码。

语义（为什么短路 verify_io 是安全的）:
  数据 bio 在 verity_map 阶段就已经提交给下层设备，下层 IO 完成后
  verity_end_io 才调用 verity_verify_io 做哈希比对；verity_finish_io
  只恢复 bi_end_io / bi_status 再 bio_endio，不依赖 io->iter 的推进。
  所以 return 0 是"数据照常返回、只是不做比对"，不是伪造数据。

不影响:
  - dm-verity 模块正常加载，first-stage init 正常创建 dm 设备
  - fs-verity（文件级校验，独立链路）
  - 其他 device-mapper target（dm-crypt、dm-linear 等）
  - dm 设备仍然是只读 target（关闭校验 != 分区可写）

Usage:
    python3 disable_verity.py <dm-verity.c path>

幂等: 对已注入的文件重复运行是 no-op。
"""
import os
import sys

MARKER = "User6538/AnyKernel3 — dm-verity enforcement disabled"

# 要处理的函数名。每个函数在文件中应该只出现一次定义。
TARGETS = [
    "verity_verify_io",
    "verity_handle_err",
]


def read(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        return f.read()


def match_brace(src, open_idx):
    """从 open_idx 处的 '{' 出发，返回与之配对的 '}' 下标。

    跳过字符串、字符字面量和注释里的花括号，避免把 DMERR("...{...}")
    之类的内容算进括号深度。
    """
    depth = 0
    i = open_idx
    n = len(src)
    while i < n:
        c = src[i]
        if c == '"' or c == "'":
            quote = c
            i += 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                    continue
                if src[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if c == "/" and i + 1 < n:
            if src[i + 1] == "*":
                end = src.find("*/", i + 2)
                i = n if end < 0 else end + 2
                continue
            if src[i + 1] == "/":
                end = src.find("\n", i + 2)
                i = n if end < 0 else end + 1
                continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def find_function_body(src, func_name):
    """找到 func_name 的函数定义，返回 (open_brace, close_brace)。

    匹配策略:
    - 找到 func_name 出现的位置，后面（跳过空白）必须紧跟 '('
    - 从 '(' 找配对的 ')'（考虑嵌套）
    - 从 ')' 向后找 '{'，遇到 ';' 说明是原型声明，放弃
    找到 '{' 后用 match_brace 求配对的 '}'。

    返回 (-1, -1) 表示未找到。
    """
    pos = 0
    while True:
        idx = src.find(func_name, pos)
        if idx < 0:
            return -1, -1

        after = idx + len(func_name)
        paren_pos = after
        while paren_pos < len(src) and src[paren_pos] in " \t":
            paren_pos += 1
        if paren_pos >= len(src) or src[paren_pos] != "(":
            pos = idx + 1
            continue

        depth = 1
        i = paren_pos + 1
        while i < len(src) and depth > 0:
            if src[i] == "(":
                depth += 1
            elif src[i] == ")":
                depth -= 1
            i += 1
        if depth != 0:
            pos = idx + 1
            continue
        close_paren = i - 1

        brace_pos = close_paren + 1
        open_brace = -1
        while brace_pos < len(src):
            ch = src[brace_pos]
            if ch == "{":
                open_brace = brace_pos
                break
            if ch == ";":
                break
            if ch in " \t\n\r":
                brace_pos += 1
                continue
            # 可能是 __init / __read_mostly 之类的属性，跳过这个词再找
            while brace_pos < len(src) and src[brace_pos] not in "{;":
                brace_pos += 1
            if brace_pos < len(src) and src[brace_pos] == "{":
                open_brace = brace_pos
            break

        if open_brace < 0:
            pos = idx + 1
            continue

        close_brace = match_brace(src, open_brace)
        if close_brace < 0:
            pos = idx + 1
            continue
        return open_brace, close_brace


def inject(src, func_name):
    """用 #if 0 包裹 func_name 的函数体，只留 return 0。

    返回 (src, status)，status ∈ {"patched", "already", "notfound"}。
    """
    open_brace, close_brace = find_function_body(src, func_name)
    if open_brace < 0:
        return src, "notfound"

    body = src[open_brace + 1:close_brace]
    if MARKER in body:
        return src, "already"

    head = (
        "\n\t/* " + MARKER + " */\n"
        "\treturn 0;\n"
        "#if 0\n"
    )
    tail = "#endif\n"

    # 先插头（{ 之后），再插尾。尾部位置要加上头部的偏移。
    src = src[:open_brace + 1] + head + src[open_brace + 1:]
    close_brace += len(head)
    src = src[:close_brace] + tail + src[close_brace:]
    return src, "patched"


def strip_if0(text):
    """极简预处理：丢弃 #if 0 分支（含嵌套的 #if/#else/#endif）。

    仅用于自校验：确认被包裹的函数体在预处理后确实消失。
    """
    out = []
    dead = 0
    for line in text.splitlines(keepends=True):
        s = line.lstrip()
        if s.startswith("#if"):
            if dead:
                dead += 1
            elif s[3:].strip().startswith("0"):
                dead = 1
            continue
        if s.startswith("#endif"):
            if dead:
                dead -= 1
            continue
        if s.startswith("#else") or s.startswith("#elif"):
            continue
        if dead:
            continue
        out.append(line)
    return "".join(out)


def strip_comments(text):
    text = text.replace("\r\n", "\n")
    out = []
    i = 0
    n = len(text)
    while i < n:
        if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
            continue
        if text[i] == "/" and i + 1 < n and text[i + 1] == "/":
            end = text.find("\n", i + 2)
            i = n if end < 0 else end + 1
            continue
        out.append(text[i])
        i += 1
    return "".join(out)


def verify(src, func_name):
    """校验单个函数：marker 在体内、#if 0 紧跟、预处理后只剩 return 0。"""
    open_brace, close_brace = find_function_body(src, func_name)
    if open_brace < 0 or close_brace < 0:
        return "not found"

    body = src[open_brace + 1:close_brace]
    if MARKER not in body:
        return "marker missing"
    if "#if 0" not in body or "#endif" not in body:
        return "#if 0 / #endif missing"

    left = strip_comments(strip_if0(body)).strip()
    if left != "return 0;":
        return "residual code after preprocessing: %r" % left[:80]
    return None


def main():
    if len(sys.argv) != 2:
        print("usage: disable_verity.py <dm-verity.c>", file=sys.stderr)
        return 2

    verity_path = sys.argv[1]
    if not os.path.isfile(verity_path):
        print("file not found: %s" % verity_path, file=sys.stderr)
        return 1

    src = read(verity_path)

    # 幂等: 已含标记则跳过
    if MARKER in src:
        print("already patched (%s), skipping" % MARKER)
        return 0

    patched = 0
    for func_name in TARGETS:
        src, status = inject(src, func_name)
        if status == "patched":
            patched += 1
            print("  patched: %s -> #if 0 (return 0)" % func_name)
        elif status == "already":
            print("  already patched: %s" % func_name)
        else:
            print("  WARNING: %s not found or could not patch" % func_name,
                  file=sys.stderr)

    if patched == 0:
        print("ERROR: no functions were patched", file=sys.stderr)
        print("the dm-verity source may have been refactored or renamed",
              file=sys.stderr)
        return 1

    for func_name in TARGETS:
        err = verify(src, func_name)
        if err:
            print("ERROR: verify %s failed: %s" % (func_name, err),
                  file=sys.stderr)
            return 1

    with open(verity_path, "w", encoding="utf-8",
              errors="surrogateescape", newline="\n") as f:
        f.write(src)

    print("patched %s: %d function(s) wrapped in #if 0 (%s)"
          % (verity_path, patched, MARKER))
    return 0


if __name__ == "__main__":
    sys.exit(main())
