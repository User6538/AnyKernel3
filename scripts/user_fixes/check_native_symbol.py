#!/usr/bin/env python3
"""Shape-independent C symbol check for FinaSU's native SUSFS integration.

The FinaSU verify step used to grep exact function signatures, which broke
whenever upstream added a linkage macro, __nocfi, a line break, or renamed
parameters. This checker instead parses the C source well enough to answer:

  "Is SYM defined here as a function with N parameters, and is it global?"

It deliberately stays lenient about *how* the definition is spelled so that
upstream refactors do not produce false build failures. It only rejects when
it positively sees `static` on the definition, or when a prefix macro is
defined as `static` inside the `CONFIG_KSU_SUSFS` branch.

Usage:
  check_finasu_symbol.py FILE SYM [--params N] [--global]

Exit status:
  0  a matching definition was found
  1  no matching definition (caller should report the drift)
  2  bad arguments / unreadable file
"""

import argparse
import re
import sys

# Return types, qualifiers and attributes that are safe to ignore when
# deciding whether a definition is global. Anything else is treated as a
# potential linkage macro and only rejected if it expands to `static` under
# CONFIG_KSU_SUSFS.
KNOWN_TOKENS = {
    "int", "void", "char", "short", "long", "unsigned", "signed",
    "ssize_t", "size_t", "bool", "_Bool",
    "u8", "u16", "u32", "u64", "s8", "s16", "s32", "s64",
    "int8_t", "int16_t", "int32_t", "int64_t",
    "uint8_t", "uint16_t", "uint32_t", "uint64_t",
    "const", "volatile", "extern", "inline", "__inline", "__inline__",
    "__nocfi", "noinline", "__maybe_unused", "__cold", "__hot",
    "__attribute__", "struct", "union", "enum",
}

# Anything after ')' that still means "this is a definition".
DEFINITION_TAIL = re.compile(
    r"^[\s]*(?:"
    r"__attribute__\s*\(\(.*?\)\)\s*|"
    r"__nocfi\s*|noinline\s*|__maybe_unused\s*|__cold\s*|__hot\s*"
    r")*\{",
    re.S,
)

SUSFS_BRANCH = re.compile(
    r"(?m)^#if(n)?def[ \t]+CONFIG_KSU_SUSFS[ \t]*\r?\n(.*?)^#(?:else|endif)",
    re.S,
)


def strip_comments(src: str) -> str:
    """Remove C comments while preserving line structure."""
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    return src


def matching_paren(src: str, open_pos: int):
    """Return index of the ')' matching src[open_pos] == '(', or None."""
    depth = 0
    for i in range(open_pos, len(src)):
        c = src[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i
    return None


def count_params(params: str) -> int:
    """Count top-level parameters; empty / (void) counts as zero."""
    p = params.strip()
    if not p or p == "void":
        return 0
    depth = 0
    n = 1
    for c in p:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            n += 1
    return n


def macro_is_static(src: str, macro: str) -> bool:
    """True only if CONFIG_KSU_SUSFS branch defines MACRO as static."""
    m = SUSFS_BRANCH.search(src)
    if not m:
        return False
    branch = m.group(2)
    dm = re.search(
        r"(?m)^[ \t]*#[ \t]*define[ \t]+" + re.escape(macro) + r"[ \t]+(.*?)\s*$",
        branch,
    )
    return bool(dm and re.search(r"\bstatic\b", dm.group(1)))


def is_global(prefix: str, src: str, sym: str) -> bool:
    """Reject only positively-static definitions; stay lenient otherwise."""
    if re.search(r"\bstatic\b", prefix):
        return False
    for tok in re.findall(r"\b[A-Za-z_][A-Za-z0-9_]*\b", prefix):
        if tok in KNOWN_TOKENS or tok == sym:
            continue
        if macro_is_static(src, tok):
            return False
    return True


def find_definitions(src: str, sym: str):
    """Yield (prefix, params) for each function definition of SYM."""
    for m in re.finditer(r"\b" + re.escape(sym) + r"[ \t]*\(", src):
        open_pos = m.end() - 1
        close_pos = matching_paren(src, open_pos)
        if close_pos is None:
            continue
        tail = src[close_pos + 1:close_pos + 257]
        if not DEFINITION_TAIL.match(tail):
            continue  # forward declaration or call site, not a definition
        line_start = src.rfind("\n", 0, m.start()) + 1
        yield src[line_start:m.start()].strip(), src[open_pos + 1:close_pos]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("file")
    ap.add_argument("symbol")
    ap.add_argument("--params", type=int, default=None)
    ap.add_argument("--global", action="store_true", dest="require_global")
    args = ap.parse_args()

    try:
        with open(args.file, encoding="utf-8", errors="replace") as fh:
            raw = fh.read()
    except OSError as exc:
        print("check_finasu_symbol: cannot read %s: %s" % (args.file, exc), file=sys.stderr)
        return 2

    src = strip_comments(raw)
    for prefix, params in find_definitions(src, args.symbol):
        if args.require_global and not is_global(prefix, src, args.symbol):
            continue
        if args.params is not None and count_params(params) != args.params:
            continue
        return 0

    return 1


if __name__ == "__main__":
    sys.exit(main())
