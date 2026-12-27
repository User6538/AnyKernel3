#!/usr/bin/env python3
"""SUSFS 私有标志位在目标内核中的占用校验。

SUSFS 把自己的私有标志塞进内核既有字段的空闲位/值，这些位都不是给第三方用的：

    AS_FLAGS_SUS_PATH / SUS_MOUNT / SUS_KSTAT / OPEN_REDIRECT / SUS_MAP -> inode->i_mapping->flags
    TIF_PROC_UMOUNTED / TIF_PROC_NO_SU / TIF_PROC_UMOUNTED_FOR_ZYGOTE_NEXT -> thread_info.flags
    ND_STATE_LOOKUP_LAST / ND_STATE_OPEN_LAST -> nd->state；ND_FLAGS_LOOKUP_LAST -> nd->flags
    STATX_SUS_KSTAT -> statx 的 request_mark

上游会继续占用这些空间（如 6.12/6.18 的 mapping->flags 0~25 位被 AS_* 标志与
folio order 位段用掉），厂商内核也可能占用同一位。注意两个字段的语义不同：
mapping / thread_info 存的是**位号**（33 表示第 33 位，交给 set_bit），
nd->state / nd->flags / statx 存的是**位掩码**。
应用补丁前对「本次真正要构建的内核树」做一次实际扫描：解析目标内核头文件里这些
字段已定义的位/值，并全树收集写在字段上的字面量位，再与 SUSFS 选取的位逐一比对。

冲突 -> ::error:: 退出 1（中断构建）；无法判定 -> ::warning:: 但继续。
只做校验，不修改任何 SUSFS 特性开关。

用法：
  verify_susfs_bits.py [--kernel-root common]

环境：
  SUSFS4KSU  可选，SUSFS 补丁仓库路径（用于读取 susfs_def.h 的原始定义）
"""

import argparse
import os
import re
import sys

SUSFS_DEF_CANDIDATES = [
    "include/linux/susfs_def.h",
]

WANTED_PREFIXES = ("AS_FLAGS_", "TIF_PROC_", "ND_STATE_", "ND_FLAGS_", "STATX_")

NUM_RE = r"(?:0[xX][0-9a-fA-F]+|[0-9]+)"
DEF_RE = re.compile(
    r"^#define\s+([A-Z][A-Z0-9_]*)\s+([0-9A-Za-z_()\s+\-*<>x]+?)\s*(?:/\*.*)?$", re.M
)
ENUM_RE = re.compile(r"^\s*([A-Z][A-Z0-9_]*)\s*=\s*([^,\n]+?)\s*,", re.M)
BITOP_RE = re.compile(
    r"\b(?:__)?(?:set|clear|test|test_and_set|change|assign)_bit\s*\(\s*(0[xX][0-9a-fA-F]+|[0-9]+)\s*,"
)

FIELDS = {
    "mapping": (
        "AS_",
        ["include/linux/pagemap.h", "include/linux/fs.h"],
        "bits",
    ),
    "thread_info": (
        "TIF_",
        ["arch/arm64/include/asm/thread_info.h", "include/linux/thread_info.h"],
        "bits",
    ),
    # nd->state 在内核里用的是 ND_ROOT_PRESET/ND_ROOT_GRABBED/ND_JUMPED（fs/namei.c），
    # nd->flags 用的是 LOOKUP_*（include/linux/namei.h），二者都按位掩码比对。
    "nd_state": ("ND_", ["fs/namei.c", "include/linux/namei.h"], "value_mask"),
    "nd_flags": ("LOOKUP_", ["include/linux/namei.h"], "value_mask"),
    "statx": ("STATX_", ["include/uapi/linux/stat.h"], "value_mask"),
}

CHECK = [
    ("AS_FLAGS_SUS_PATH", "mapping"),
    ("AS_FLAGS_SUS_MOUNT", "mapping"),
    ("AS_FLAGS_SUS_KSTAT", "mapping"),
    ("AS_FLAGS_OPEN_REDIRECT", "mapping"),
    ("AS_FLAGS_SUS_MAP", "mapping"),
    ("TIF_PROC_UMOUNTED", "thread_info"),
    ("TIF_PROC_NO_SU", "thread_info"),
    ("TIF_PROC_UMOUNTED_FOR_ZYGOTE_NEXT", "thread_info"),
    ("ND_STATE_LOOKUP_LAST", "nd_state"),
    ("ND_STATE_OPEN_LAST", "nd_state"),
    ("ND_FLAGS_LOOKUP_LAST", "nd_flags"),
    ("STATX_SUS_KSTAT", "statx"),
]

HINTS = {
    "mapping": ["i_mapping->flags", "mapping->flags", "i_data.flags"],
    "thread_info": ["thread_info"],
    "nd_state": ["nd->state", "nameidata"],
    "nd_flags": ["nd->flags"],
    "statx": ["request_mask"],
}
SKIP_FILES = ("fs/susfs.c", "include/linux/susfs_def.h", "include/linux/susfs.h")


def read_text(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def resolve(expr, table):
    expr = expr.strip()
    expr = re.sub(r"[uUlL]+$", "", expr)
    if re.fullmatch(NUM_RE, expr):
        return int(expr, 0)
    if not re.fullmatch(r"[0-9A-Za-z_()\s+\-*<>]+", expr):
        return None
    tokens = re.findall(
        r"[A-Za-z_][A-Za-z0-9_]*|0[xX][0-9a-fA-F]+|[0-9]+|[()+\-*<>]|\s+", expr
    )
    if "".join(tokens) != expr:
        return None
    parts = []
    for tok in tokens:
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
            if tok not in table:
                return None
            parts.append(str(table[tok]))
        elif re.fullmatch(r"0[xX][0-9a-fA-F]+|[0-9]+", tok):
            parts.append(str(int(tok, 0)))
        else:
            parts.append(tok)
    try:
        return int(eval("".join(parts), {"__builtins__": {}}, {}))
    except Exception:
        return None


def bits_of_mask(mask):
    """把位掩码拆成位号集合。"""
    return {i for i in range(64) if (mask >> i) & 1}


def norm_bits(val):
    """把字段里的一个取值统一成「位号集合」。

    mapping / thread_info 这两个字段存的是位号（enum / #define 33 后交给
    set_bit()），33 表示第 33 位而不是 1<<33；只有 >=64 的值才可能是掩码
    （例如 AS_FOLIO_ORDER_*_MASK），此时按掩码展开。
    """
    if 0 <= val < 64:
        return {val}
    return bits_of_mask(val)


def collect(kroot, rel_path, prefix, table):
    path = os.path.join(kroot, rel_path)
    if not os.path.isfile(path):
        return False
    text = read_text(path)
    for _ in range(3):
        for rx in (DEF_RE, ENUM_RE):
            for m in rx.finditer(text):
                name = m.group(1)
                if not name.startswith(prefix) or name in table:
                    continue
                val = resolve(m.group(2), table)
                if val is not None:
                    table[name] = val
    return True


def scan_literals(kroot):
    found = {k: {} for k in HINTS}
    for root, dirs, files in os.walk(kroot):
        dirs[:] = [d for d in dirs if d not in (".git", ".tmp_versions")]
        for fn in files:
            if not fn.endswith((".c", ".h")):
                continue
            rel = os.path.relpath(os.path.join(root, fn), kroot).replace(os.sep, "/")
            if rel in SKIP_FILES:
                continue
            path = os.path.join(root, fn)
            try:
                if os.path.getsize(path) > 6 * 1024 * 1024:
                    continue
            except OSError:
                continue
            text = read_text(path)
            for m in BITOP_RE.finditer(text):
                ln_start = text.rfind("\n", 0, m.start()) + 1
                ln_end = text.find("\n", m.end())
                line = text[ln_start : (ln_end if ln_end != -1 else len(text))]
                if "SUSFS" in line:
                    continue
                where = "%s:%d" % (rel, text.count("\n", 0, m.start()) + 1)
                for key, hints in HINTS.items():
                    if not any(h in line for h in hints):
                        continue
                    if key == "thread_info" and "->flags" not in line:
                        continue
                    if key == "nd_state" and "state" not in line:
                        continue
                    found[key].setdefault(int(m.group(1), 0), where)
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel-root", default="common")
    args = ap.parse_args()
    kroot = args.kernel_root

    if not os.path.isdir(kroot):
        print("::warning::未找到 %s 内核源码目录，跳过 SUSFS 私有位占用校验" % kroot)
        return 0

    candidates = [os.path.join(kroot, p) for p in SUSFS_DEF_CANDIDATES]
    env_root = os.environ.get("SUSFS4KSU", "")
    if env_root:
        candidates.append(os.path.join(env_root, "kernel_patches/include/linux/susfs_def.h"))

    susfs_src = next((p for p in candidates if os.path.isfile(p)), None)
    if susfs_src is None:
        print("::warning::未找到 susfs_def.h，跳过 SUSFS 私有位占用校验")
        return 0

    susfs_defs = {}
    sdef_text = read_text(susfs_src)
    for m in DEF_RE.finditer(sdef_text):
        if not m.group(1).startswith(WANTED_PREFIXES):
            continue
        val = resolve(m.group(2), susfs_defs)
        if val is None:
            try:
                val = int(m.group(2), 0)
            except ValueError:
                continue
        susfs_defs[m.group(1)] = val

    occ = {}
    for key, (prefix, files, kind) in FIELDS.items():
        table = {}
        present = False
        for _ in range(3):
            for rel in files:
                if collect(kroot, rel, prefix, table):
                    present = True
        # SUSFS 补丁会把自己的 TIF_PROC_* / AS_FLAGS_* 一并写进目标头文件，
        # 那些是「待校验对象」本身，不能算作内核已有占用，否则永远自比自冲突。
        for _name in list(table):
            if _name in susfs_defs:
                table.pop(_name)
        values = dict(table)
        # mapping 字段里的 folio order 不是单个标志位，而是一段连续位（位段），
        # 必须按「起始位号 + 宽度」展开，否则会出现漏报（只比 MIN/MAX 两个数）。
        # 6.12/6.18：AS_FOLIO_ORDER_BITS=5, MIN=16, MAX=21，实际占用 16..25。
        # 老版本若用 OFFSET/MAX 描述单段，则走下面的兜底分支。
        extra_bits = set()
        if key == "mapping":
            # 6.12 起 folio order 是两个位段：MIN 起 BITS 位、MAX 起 BITS 位
            # （MIN=16, MAX=21, BITS=5 -> 实际占用 16..25）。老版本用
            # OFFSET/MAX 描述单段，保留作兜底。MIN/MAX 是位号，不能当 order 值。
            mn = table.get("AS_FOLIO_ORDER_MIN")
            mx = table.get("AS_FOLIO_ORDER_MAX")
            nb = table.get("AS_FOLIO_ORDER_BITS")
            off = table.get("AS_FOLIO_ORDER_OFFSET")
            if mn is not None and mx is not None and 0 <= mn < 64 and 0 <= mx < 64:
                width = int(nb) if nb else 5
                extra_bits = set(range(int(mn), min(63, int(mx) + width - 1) + 1))
            elif off is not None and mx is not None and 0 <= off < 48 and 0 <= mx < 64:
                nbits = max(1, int(mx).bit_length())
                extra_bits = set(range(int(off), int(off) + nbits))
        occ[key] = {"kind": kind, "values": values, "present": present,
                    "extra_bits": extra_bits}

    for key, lit in scan_literals(kroot).items():
        for val, where in lit.items():
            occ[key]["values"].setdefault("literal@%s" % where, val)
        if lit:
            occ[key]["present"] = True

    errors, warns, rows = [], [], []
    for macro, field in CHECK:
        if macro not in susfs_defs:
            rows.append((macro, "-", "-", "该分支未定义，跳过"))
            warns.append(
                "%s 未在 susfs_def.h 中定义（该内核分支可能未启用该宏），跳过校验" % macro
            )
            continue
        val = susfs_defs[macro]
        info = occ[field]
        values = info["values"]
        if not info["present"] or (not values and not info["extra_bits"]):
            rows.append((macro, str(val), "未知", "无法判定"))
            warns.append(
                "未能从目标内核解析 %s 字段（%s），%s=%s 未被校验"
                % (field, "/".join(FIELDS[field][1]), macro, val)
            )
            continue
        hit = None
        if info["kind"] == "bits":
            # 位语义统一成「位号集合」再求交：SUSFS 的 AS_FLAGS_* 与内核侧
            # AS_*/TIF_* 都是位号（enum / #define 33 交给 set_bit），不是位掩码，
            # 直接按数值比较或按掩码展开都会判错。只有 *_MASK 宏和 >=64 的值
            # 才按掩码展开；folio order 是位段，由 extra_bits 补齐。
            if field == "mapping":
                sus_bits = norm_bits(val)
                occ_bits = set()
                for oname, oval in values.items():
                    if oname.endswith("_MASK"):
                        continue
                    occ_bits |= norm_bits(oval)
            else:
                sus_bits = {val}
                occ_bits = set(values.values())
            occ_bits |= info["extra_bits"]
            inter = sus_bits & occ_bits
            if inter:
                b = min(inter)
                hit = ("bit%d" % b, b)
        else:
            for oname, oval in sorted(values.items()):
                if val == oval or (val and (val & oval) == val):
                    hit = (oname, oval)
                    break
        if hit:
            rows.append((macro, str(val), "%s=%s" % (hit[0], hit[1]), "冲突"))
            errors.append(
                "%s=%s 已被目标内核占用：%s=%s（%s 字段）"
                % (macro, val, hit[0], hit[1], field)
            )
        else:
            n_occ = len(values) + len(info["extra_bits"])
            rows.append((macro, str(val), "已占用 %d 项，均不相交" % n_occ, "空闲"))

    print("--- SUSFS 私有位占用校验（目标内核目录：%s）---" % kroot)
    for macro, val, used, verdict in rows:
        print("  %-36s %-6s %-30s %s" % (macro, val, used, verdict))
    for w in warns:
        print("::warning::" + w)
    if errors:
        for e in errors:
            print("::error::" + e)
        print(
            "::error::SUSFS 私有位与目标内核冲突，请调整 "
            "kernel_patches/include/linux/susfs_def.h 的位选择，"
            "或改用不会与内核自有位重叠的存储方案；不要通过关闭 SUSFS/SUS_PATH 等特性来规避"
        )
        return 1
    print(
        "SUSFS 私有位占用校验通过：%d 项位/值均未被目标内核占用"
        % len([r for r in rows if r[3] == "空闲"])
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
