#!/usr/bin/env bash
# SUSFS 共享位污染根治（本仓库自有修复，上游 apply.sh 不含）。
#
# 背景：SUSFS 把 sus_path / sus_kstat / open_redirect / sus_map 的判定结果写进
# inode->i_mapping->flags 的私有位（bit 33/35/36/39）。这些位并非 SUSFS 独占：
# 厂商内核可能占用同一位，inode 与 address_space 复用也会残留该位。一旦与 SUSFS
# 无关的文件带上该位，就会被判成「应隐藏路径」——/data/app 下的 APK 属主为
# system，任何非 system 进程打开都得到 ENOENT/EIO，应用在 ActivityThread 阶段
# 拿不到 Resources 直接 NPE 崩溃。命中集合随 inode 分配变化，表现为「每次重启
# 崩的应用不同、本次开机中招的应用持续崩溃」。
#
# 处理：与该位彻底解耦，改为 SUSFS 自己的哈希表登记对象身份
# （s_dev + ident + i_generation；FUSE 取 fi->nodeid，其余取 i_ino）。
# 所有 set_bit 原地替换为登记调用，所有 test_bit 原地替换为查表调用，改写后全树
# 扫描确认该位不再有任何读写，防止漏改导致语义分叉。
#
# 三段必须按顺序执行：
#   1. sus_path 身份表（其他两段的前置）
#   2. sus_path_loop 条目身份校验（依赖 1）
#   3. sus_kstat / open_redirect / sus_map 身份表（依赖 1）
# 每段自带幂等判断与形态断言：上游结构不符时告警跳过，不误改源码。
#
# 注意：这是「修复」，与 verify_susfs_bits.sh 的「校验」不同。校验只能发现内核
# 静态占用了某一位，查不出运行时杂散置位与 inode 复用残留，两者互补而非替代。
#
# 用法：bash scripts/user_fixes/susfs_id_guard.sh <kernel_root>/common
set -eo pipefail

TREE="${1:-${KERNEL_ROOT:+$KERNEL_ROOT/common}}"
[ -n "$TREE" ] && [ -d "$TREE" ] || { echo "::error::未找到内核源码目录（$TREE）" >&2; exit 1; }
cd "$TREE"

if [ ! -f fs/susfs.c ]; then
  echo "跳过 SUSFS 共享位修复：fs/susfs.c 不存在（SUSFS 未应用）"
  exit 0
fi

# ==================== SUSFS sus_path 误伤根治（弃用共用位域 -> 私有身份表） ====================
# 背景：本版 SUSFS 用 inode->i_mapping->flags 的第 33 位（AS_FLAGS_SUS_PATH）承载 sus_path 判定
# 结果，并在各 VFS 入口用 susfs_is_inode_sus_path() 检查。该位并非 SUSFS 独占：厂商内核可能
# 使用同一位，或因 inode/address_space 复用而残留该位。一旦与 SUSFS 无关的文件带上该位，就会被
# 判为“应隐藏路径”：/data/app 下的 APK 属主为 system，任何非 system 的应用进程打开都会得到
# ENOENT/EIO，应用在 ActivityThread 阶段拿不到 Resources 直接 NPE 崩溃；命中集合随 inode
# 分配/复用变化，表现为“每次重启崩的应用不同、本次开机中招的应用持续崩溃”。
# 实测（vivo V2507A / android15 6.6.57）：内核整段启动日志（t=0 起）中不存在任何
# flagged/re-flag AS_FLAGS_SUS_PATH 或 CMD_SUSFS_ADD_SUS_PATH 记录（sus_path 列表为空），
# 却仍对应用自身的 6 个 APK 输出 hiding 判定 —— 属杂散置位误判，而非配置出来的隐藏规则。
# 根治（双向隔离）：该位的污染是双向的 —— 别人置位会误伤 SUSFS 的判定，SUSFS 置位也可能
# 改写厂商赋予同一位的含义（数据错乱比崩溃更难查）。因此这里不再读写该位：
#   1. 被标记对象的身份 (s_dev, ident, i_generation) 存进 SUSFS 自己的哈希表，判定改为查表；
#      FUSE 用 fi->nodeid（i_ino 可能恒为 0），非 FUSE 用 i_ino 并辅以 i_generation 防 inode
#      号复用冒名；
#   2. 所有 set_bit(AS_FLAGS_SUS_PATH) 置位点原地替换为登记调用，所有 test_bit 判定点原地
#      替换为查表调用 —— fs/susfs.c 内不再存在对该位的任何读写；
#   3. 未登记任何 sus_path 时（用户没配置路径隐藏的常态），判定只读一个原子计数即返回，
#      VFS 热路径开销可忽略；
#   4. 改写后全树扫描确认 AS_FLAGS_SUS_PATH 的位操作只存在于 fs/susfs.c（若有残留即报错
#      中断，防止漏改导致语义分叉）。
# SUSFS 与 SUS_PATH 的功能、行为均保持不变（置位点与登记点一一对应）。
if [ -f fs/susfs.c ] && grep -qF 'test_bit(AS_FLAGS_SUS_PATH,' fs/susfs.c \
  && grep -qF 'set_bit(AS_FLAGS_SUS_PATH,' fs/susfs.c \
  && ! grep -qF 'FINASU_SUS_PATH_ID_GUARD' fs/susfs.c; then
  echo "为 sus_path 判定加入私有身份表（与共用位域彻底解耦）"
  python3 - <<'PYEOF'
import os, re, sys

P = "fs/susfs.c"
src = open(P, encoding="utf-8", errors="surrogateescape").read()

if "FINASU_SUS_PATH_ID_GUARD" in src:
    print("fs/susfs.c 已含 sus_path 身份校验，跳过")
    raise SystemExit(0)

if "test_bit(AS_FLAGS_SUS_PATH," not in src or "set_bit(AS_FLAGS_SUS_PATH," not in src:
    print("::error::fs/susfs.c: 未找到 sus_path 置位/判定代码，形态与预期不符")
    raise SystemExit(1)

GUARD = '''
/* FINASU_SUS_PATH_ID_GUARD: sus_path 的判定原本只读写 i_mapping->flags 的第 33 位
 * (AS_FLAGS_SUS_PATH)。该位不是 SUSFS 独占的：厂商内核可能使用同一位，或因
 * inode/address_space 复用而残留，从而把与 SUSFS 无关的文件误判成隐藏路径
 * （实测应用自身在 /data/app 下的 APK 被误伤，应用启动即 NPE 崩溃）；反过来，
 * SUSFS 置位也会改写厂商赋予同一位的含义。这里与该位彻底解耦：被 SUSFS 标记过的
 * 对象身份全部登记进本表，判定改为查表，不再对该位做任何读写。 */
static atomic_t susfs_sus_path_key_count = ATOMIC_INIT(0);
static DEFINE_SPINLOCK(susfs_spin_lock_sus_path_key);
static DEFINE_HASHTABLE(SUS_PATH_KEY_HLIST, 10);

struct st_susfs_sus_path_key {
	struct hlist_node node;
	dev_t s_dev;
	u64 ident;			// FUSE 取 nodeid，其余取 i_ino
	u32 i_generation;		// 非 FUSE：inode 号复用后 generation 会变，防冒名
	bool is_fuse;
};

// 身份键：FUSE 用 fi->nodeid（该类 inode 的 i_ino 可能恒为 0）；其余用 i_ino
// 并辅以 i_generation。取不到非零身份的（ino 与 nodeid 均为 0）不登记也不判定，
// 宁可漏隐藏也不误伤。
static u64 susfs_sus_path_key_ident(struct inode *inode, u32 *i_generation, bool *is_fuse)
{
	struct fuse_inode *fi;

	*i_generation = 0;
	*is_fuse = false;
	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (fi && fi->nodeid) {
			*is_fuse = true;
			return (u64)fi->nodeid;
		}
	}
	*i_generation = (u32)inode->i_generation;
	return (u64)inode->i_ino;
}

static void susfs_sus_path_id_add(struct inode *inode)
{
	struct st_susfs_sus_path_key *key, *tmp_key;
	struct hlist_node *tmp_node;
	unsigned long irq_flags;
	u32 i_generation;
	bool is_fuse;
	u64 ident;

	if (!inode || !inode->i_sb)
		return;

	ident = susfs_sus_path_key_ident(inode, &i_generation, &is_fuse);
	if (!ident) {
		SUSFS_LOGE("no stable identity for sus_path object, skip registering\\n");
		return;
	}

	// 自旋锁 + GFP_ATOMIC：不假设置位点一定可睡眠，任何上下文都可安全调用；
	// 登记是幂等的，重复调用只做查重后返回。
	spin_lock_irqsave(&susfs_spin_lock_sus_path_key, irq_flags);
	hash_for_each_possible_safe(SUS_PATH_KEY_HLIST, tmp_key, tmp_node, node, ident) {
		if (tmp_key->ident == ident && tmp_key->s_dev == inode->i_sb->s_dev
		    && tmp_key->is_fuse == is_fuse
		    && (is_fuse || tmp_key->i_generation == i_generation)) {
			spin_unlock_irqrestore(&susfs_spin_lock_sus_path_key, irq_flags);
			return;
		}
	}
	key = kzalloc(sizeof(*key), GFP_ATOMIC);
	if (!key) {
		spin_unlock_irqrestore(&susfs_spin_lock_sus_path_key, irq_flags);
		SUSFS_LOGE("sus_path key entry alloc failed\\n");
		return;
	}
	key->s_dev = inode->i_sb->s_dev;
	key->ident = ident;
	key->i_generation = i_generation;
	key->is_fuse = is_fuse;
	hash_add_rcu(SUS_PATH_KEY_HLIST, &key->node, ident);
	atomic_inc(&susfs_sus_path_key_count);
	spin_unlock_irqrestore(&susfs_spin_lock_sus_path_key, irq_flags);
}

static bool susfs_sus_path_id_match(struct inode *inode)
{
	struct st_susfs_sus_path_key *key;
	u32 i_generation;
	bool is_fuse;
	u64 ident;
	bool found = false;

	if (!inode || !inode->i_sb)
		return false;

	// 常态短路：用户没配置任何路径隐藏时（绝大多数设备的常态），一次原子读即
	// 返回 false，VFS 热路径开销可忽略；这正是杂散置位误伤最常发生的场景。
	if (!atomic_read(&susfs_sus_path_key_count))
		return false;

	ident = susfs_sus_path_key_ident(inode, &i_generation, &is_fuse);
	if (!ident)
		return false;

	rcu_read_lock();
	hash_for_each_possible_rcu(SUS_PATH_KEY_HLIST, key, node, ident) {
		if (key->ident == ident && key->s_dev == inode->i_sb->s_dev
		    && key->is_fuse == is_fuse
		    && (is_fuse || key->i_generation == i_generation)) {
			found = true;
			break;
		}
	}
	rcu_read_unlock();
	return found;
}
'''
# 自检：注释块里出现嵌套的 /* 或 */ 会被内核的 -Werror,-Wcomment 直接判为编译错误
# （历史上就踩过：注释里写 "/data/app/*.apk" 时其中的 "/" + "*" 被当成嵌套注释）。
if GUARD.count("/*") != 1 or GUARD.count("*/") != 1:
    print("::error::身份表注释块内含嵌套的 /* 或 */（内核以 -Werror,-Wcomment 构建会直接报错），请修正脚本内注释文字")
    raise SystemExit(1)

if "#include <linux/hashtable.h>" not in src:
    src = src.replace("#include <linux/list.h>\n",
                      "#include <linux/list.h>\n#include <linux/hashtable.h>\n", 1)
if "#include <linux/atomic.h>" not in src:
    src = src.replace("#include <linux/hashtable.h>\n",
                      "#include <linux/atomic.h>\n#include <linux/hashtable.h>\n", 1)
if "#include <linux/spinlock.h>" not in src:
    src = src.replace("#include <linux/atomic.h>\n",
                      "#include <linux/spinlock.h>\n#include <linux/atomic.h>\n", 1)

# 先断言：该位在 fs/susfs.c 里只以 set_bit / test_bit 两种形态出现；其它形态
# （clear_bit / test_and_set_bit 等）无法机械改写，直接报错而不是静默跳过。
for m in re.finditer(r"[a-zA-Z_]+_bit\(\s*AS_FLAGS_SUS_PATH\b", src):
    if m.group(0).split("(")[0] not in ("set_bit", "test_bit"):
        print("::error::fs/susfs.c: AS_FLAGS_SUS_PATH 存在无法机械改写的位操作形态: %s" % m.group(0))
        raise SystemExit(1)

# 置位点原地替换为登记调用，判定点原地替换为查表调用 —— 改写后 fs/susfs.c 内
# 不再存在对该位的任何读写（双向隔离）。
new, n_set_fi = re.subn(r"\bset_bit\(AS_FLAGS_SUS_PATH,\s*&fi->inode\.i_mapping->flags\);",
                        "susfs_sus_path_id_add(&fi->inode);", src)
new, n_set_self = re.subn(r"\bset_bit\(AS_FLAGS_SUS_PATH,\s*&inode->i_mapping->flags\);",
                          "susfs_sus_path_id_add(inode);", new)
new, n_tst_fi = re.subn(r"\btest_bit\(AS_FLAGS_SUS_PATH,\s*&fi->inode\.i_mapping->flags\)",
                        "susfs_sus_path_id_match(&fi->inode)", new)
new, n_tst_self = re.subn(r"\btest_bit\(AS_FLAGS_SUS_PATH,\s*&inode->i_mapping->flags\)",
                          "susfs_sus_path_id_match(inode)", new)

added = n_set_fi + n_set_self
guarded = n_tst_fi + n_tst_self
if added < 2 or guarded < 2:
    print("::error::fs/susfs.c: 置位/判定点数量不足 (add=%d, guard=%d)，形态与预期不符" % (added, guarded))
    raise SystemExit(1)

# 不允许残留任何对该位的位操作：置位已改登记、判定却还看位的话，语义直接分叉
leftover = re.search(r"\b[a-zA-Z_]+_bit\(\s*AS_FLAGS_SUS_PATH\b", new)
if leftover:
    print("::error::fs/susfs.c: 仍存在未改写的位操作: %s" % leftover.group(0))
    raise SystemExit(1)

# 插入身份表机械代码（锚点与上游一致）
anchor_idx = new.find("susfs_fake_qstr_name")
if anchor_idx < 0:
    print("::error::fs/susfs.c: 未找到 sus_path 代码段锚点，跳过修复")
    raise SystemExit(1)
anchor_end = new.find("\n", anchor_idx)
new = new[:anchor_end + 1] + GUARD + new[anchor_end + 1:]

# 写出前再校验注释标记：新增的 /* 与 */ 数量必须与 GUARD 内的成对一致
if new.count("/*") - src.count("/*") != GUARD.count("/*") or new.count("*/") - src.count("*/") != GUARD.count("*/"):
    print("::error::fs/susfs.c: 写出内容引入的注释标记数量异常，可能触发 -Wcomment，已中止")
    raise SystemExit(1)

open(P, "w", encoding="utf-8", errors="surrogateescape").write(new)
print("fs/susfs.c: sus_path 判定已改为私有身份表，不再读写 AS_FLAGS_SUS_PATH (add=%d, guard=%d)" % (added, guarded))

# 全树扫描：确认 AS_FLAGS_SUS_PATH 的位操作只存在于 fs/susfs.c。判定改为查表后，
# 其它文件（例如 include/linux/susfs.h 的内联宏）里对该位的读写会造成语义分叉，
# 必须当错误暴露出来人工移植，而不是静默漏改。
leak = []
for root, dirs, files in os.walk("."):
    dirs[:] = [d for d in dirs if d not in (".git", ".tmp_versions")]
    for fn in files:
        if not fn.endswith((".c", ".h")):
            continue
        path = os.path.join(root, fn)
        rel = os.path.relpath(path, ".").replace(os.sep, "/")
        if rel == "fs/susfs.c":
            continue
        try:
            if os.path.getsize(path) > 6 * 1024 * 1024:
                continue
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if re.search(r"\b[a-zA-Z_]+_bit\(\s*AS_FLAGS_SUS_PATH\b", text):
            leak.append(rel)
if leak:
    print("::error::AS_FLAGS_SUS_PATH 的位操作出现在 fs/susfs.c 之外: %s —— 判定改表后这些点会失配，请把同样的改写移植过去" % ", ".join(leak[:10]))
    raise SystemExit(1)
PYEOF
  grep -n 'FINASU_SUS_PATH_ID_GUARD' fs/susfs.c | head || true
else
  echo "::warning::fs/susfs.c 未匹配 sus_path 身份校验修复条件（sus_path 代码形态不符），跳过"
fi


# ==================== SUSFS sus_path_loop 条目身份校验 ====================
# 背景：susfs_run_sus_path_loop() 每轮只用 kern_path() 取当前 dentry 就无条件
# set_bit(AS_FLAGS_SUS_PATH)，既不校验对象是不是当初登记的那个，也不看位是否已置。
# 上游原版只是“多打一次标志”；本仓库的 SUS_PATH_ID_GUARD（现行为私有身份表版本）会把
# 循环里标记的对象一并登记成合法隐藏对象，于是打错一次就变成“一直误伤到重启”；同时
# 上游的重复置位会每轮刷日志（实测 /sdcard/Android/data/github.tornaco.android.thanos
# 一个 boot 刷出 46 条）。
# 修复：为每个 LOOP 条目登记 (s_dev, ident)；FUSE 用 fi->nodeid（该类 inode 的 i_ino
# 可能恒为 0），其余用 i_ino。身份一致才把对象登记进身份表（登记幂等，替代原来的
# set_bit）；连续 SUSFS_SUS_PATH_ID_MAX_MISMATCH 轮身份不一致即停止登记并摘链
# （不释放，结构体无 rcu_head）。循环本身不再触碰 AS_FLAGS_SUS_PATH 位。
# 位置要求：必须排在本文件的「SUSFS sus_path 误伤根治」块之后 —— 该块把 set_bit 行
# 原地替换成 susfs_sus_path_id_add()，本块整体重写循环函数，会把替换后的那几行一并
# 换掉，改由新代码在“确认身份后”显式登记。
if [ -f fs/susfs.c ] && grep -qF 'FINASU_SUS_PATH_ID_GUARD' fs/susfs.c \
  && grep -qF 'susfs_run_sus_path_loop(void) {' fs/susfs.c \
  && ! grep -qF 'SUSFS_SUS_PATH_LOOP_ID_GUARD' fs/susfs.c; then
  echo "为 sus_path_loop 加入条目身份校验"
  python3 - <<'PYEOF'
import io

MARK = "SUSFS_SUS_PATH_LOOP_ID_GUARD"
P = "fs/susfs.c"

MACHINERY = r"""/* SUSFS_SUS_PATH_LOOP_ID_GUARD: sus_path_loop 的条目身份登记表。
 * 每个 LH_SUS_PATH_LOOP 条目一份记录，只保存 (s_dev, ident) 与失配计数，
 * 不持有 inode 引用（避免 use-after-free）；登记/判定都走 SUS_PATH_ID_GUARD 的
 * 身份表，不触碰 AS_FLAGS_SUS_PATH 位。 */
#define SUSFS_SUS_PATH_ID_MAX_MISMATCH	3

struct st_susfs_sus_path_loop_id {
	struct list_head list;
	const struct st_susfs_sus_path_list *entry;	/* 弱引用：只比地址，不解引用 */
	dev_t s_dev;
	u64 ident;			/* FUSE 取 fi->nodeid，其余取 i_ino */
	unsigned int mismatch;
	bool tracked;			/* 已建立身份 */
	bool no_ident;			/* ident 恒为 0，已提示过 */
	bool stale;			/* 连续失配达上限，待摘链 */
};

static LIST_HEAD(LH_SUS_PATH_LOOP_ID);

/* 调用方需持有 susfs_mutex_lock_sus_path */
static struct st_susfs_sus_path_loop_id *
susfs_sus_path_loop_id_of(const struct st_susfs_sus_path_list *entry)
{
	struct st_susfs_sus_path_loop_id *id = NULL;

	list_for_each_entry(id, &LH_SUS_PATH_LOOP_ID, list) {
		if (id->entry == entry)
			return id;
	}
	return NULL;
}

/* 调用方需持有 susfs_mutex_lock_sus_path */
static struct st_susfs_sus_path_loop_id *
susfs_sus_path_loop_id_alloc(const struct st_susfs_sus_path_list *entry)
{
	struct st_susfs_sus_path_loop_id *id = NULL;

	id = kzalloc(sizeof(*id), GFP_KERNEL);
	if (!id)
		return NULL;
	id->entry = entry;
	list_add_tail(&id->list, &LH_SUS_PATH_LOOP_ID);
	return id;
}"""

LOOP_FN = r"""/* SUSFS_SUS_PATH_LOOP_ID_GUARD: 原实现每轮只用 kern_path() 取当前 dentry 就无条件
 * set_bit(AS_FLAGS_SUS_PATH)，既不校验对象是不是当初登记的那个，也不看标志位是否已置。
 * 后果：
 *   1. 路径被替换、或解析落到另一个对象上时，标志会打到无关 inode 上，而本仓库的
 *      SUS_PATH_ID_GUARD 会把这个 inode 一并登记成“合法隐藏对象”，于是误伤从一次
 *      变成一直持续到重启；
 *   2. 位已置时仍然每轮重复 set_bit 并打印，实测一个 boot 刷出几十条 re-flag 日志。
 * 这里为每个 LOOP 条目登记身份 (s_dev, ident)：FUSE 取 fi->nodeid（i_ino 可能恒为 0），
 * 其余取 i_ino；身份一致才把对象登记进身份表（幂等，含分配失败自愈重试）；
 * 身份连续 SUSFS_SUS_PATH_ID_MAX_MISMATCH 轮不一致即判定该路径已指向别的对象，
 * 停止登记并把条目从活动链表摘除（不释放）。循环不再读写 AS_FLAGS_SUS_PATH 位。
 */
static void susfs_run_sus_path_loop(void) {
	struct st_susfs_sus_path_list *cursor = NULL;
	struct st_susfs_sus_path_list *tmp = NULL;
	struct st_susfs_sus_path_loop_id *id = NULL;
	struct path path;
	struct inode *inode;
	struct fuse_inode *fi = NULL;
	dev_t s_dev;
	u64 ident;
	bool do_add;
	const struct cred *saved = override_creds(ksu_cred);
	int srcu_idx = srcu_read_lock(&susfs_srcu_sus_path_loop);

	list_for_each_entry_rcu(cursor, &LH_SUS_PATH_LOOP, list) {
		if (kern_path(cursor->target_pathname, 0, &path))
			continue;

		inode = d_backing_inode(path.dentry);
		if (!inode || !inode->i_mapping) {
			SUSFS_LOGE("inode || inode->i_mapping is NULL\n");
			path_put(&path);
			continue;
		}
		fi = NULL;
		if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
			fi = get_fuse_inode(inode);
			if (!fi || !fi->inode.i_mapping) {
				SUSFS_LOGE("fi || fi->inode.i_mapping is NULL\n");
				path_put(&path);
				continue;
			}
		}

		s_dev = inode->i_sb->s_dev;
		ident = fi ? (u64)fi->nodeid : (u64)inode->i_ino;
		do_add = false;

		mutex_lock(&susfs_mutex_lock_sus_path);
		id = susfs_sus_path_loop_id_of(cursor);
		if (!id)
			id = susfs_sus_path_loop_id_alloc(cursor);
		if (!id) {
			mutex_unlock(&susfs_mutex_lock_sus_path);
			SUSFS_LOGE("no identity record for '%s', skip this round\n",
				cursor->target_pathname);
			path_put(&path);
			continue;
		}
		if (id->stale) {
			mutex_unlock(&susfs_mutex_lock_sus_path);
			path_put(&path);
			continue;
		}
		if (!id->tracked) {
			if (ident) {
				id->s_dev = s_dev;
				id->ident = ident;
				id->tracked = true;
				id->mismatch = 0;
				do_add = true;
				SUSFS_LOGI("track identity of '%s': s_dev: %u, %s: %llu\n",
					cursor->target_pathname, (unsigned int)s_dev,
					fi ? "nodeid" : "ino", ident);
			} else if (!id->no_ident) {
				id->no_ident = true;
				SUSFS_LOGE("no stable identity for '%s', skip this rule\n",
					cursor->target_pathname);
			}
		}
		if (id->tracked) {
			if (id->s_dev == s_dev && id->ident == ident) {
				id->mismatch = 0;
				/* 登记幂等（表内查重即返回），每轮重登一次以便分配失败自愈 */
				do_add = true;
			} else {
				id->mismatch++;
				if (id->mismatch == 1)
					SUSFS_LOGE("'%s' resolves to another object (s_dev: %u -> %u, ident: %llu -> %llu), skip registering\n",
						cursor->target_pathname, (unsigned int)id->s_dev,
						(unsigned int)s_dev, id->ident, ident);
				if (id->mismatch >= SUSFS_SUS_PATH_ID_MAX_MISMATCH) {
					id->stale = true;
					SUSFS_LOGE("'%s' keeps resolving to another object, drop this sus_path entry\n",
						cursor->target_pathname);
				}
			}
		}
		mutex_unlock(&susfs_mutex_lock_sus_path);

		if (do_add)
			susfs_sus_path_id_add(inode);
		path_put(&path);
	}
	srcu_read_unlock(&susfs_srcu_sus_path_loop, srcu_idx);
	revert_creds(saved);

	/* 摘链放在遍历之后：本函数由单一 work（susfs_extra_works）串行驱动，
	 * 遍历期间不会有人新增/删除；条目没有 rcu_head，故只摘不释放。 */
	mutex_lock(&susfs_mutex_lock_sus_path);
	list_for_each_entry_safe(cursor, tmp, &LH_SUS_PATH_LOOP, list) {
		id = susfs_sus_path_loop_id_of(cursor);
		if (id && id->stale)
			list_del_rcu(&cursor->list);
	}
	mutex_unlock(&susfs_mutex_lock_sus_path);
}"""


def skip(msg):
    print("::warning title=sus_path_loop 未修复::" + msg)
    raise SystemExit(0)


src = io.open(P, encoding="utf-8", errors="surrogateescape").read()
if MARK in src:
    print("fs/susfs.c 已含 sus_path_loop 身份校验，跳过")
    raise SystemExit(0)

# 上游 SUSFS 会改动循环函数之后的“下一个函数”（新版已把
# is_i_uid_not_allowed 换成 susfs_is_uid_allowed_for_sus_path），
# 因此不再依赖固定后向锚点，改为花括号配对定位函数边界。
SIG = "susfs_run_sus_path_loop(void) {"

def func_bounds(text, sig):
    """返回 (函数起始偏移, 函数结束偏移]，用花括号配对定位，不依赖后一个函数名。"""
    i = text.find(sig)
    if i < 0:
        return (-1, -1)
    start = text.rfind("\n", 0, i) + 1
    depth = 0
    in_block = False
    in_line = False
    quote = ""
    j = start
    while j < len(text):
        c = text[j]
        nxt = text[j + 1] if j + 1 < len(text) else ""
        if in_line:
            if c == "\n":
                in_line = False
        elif in_block:
            if c == "*" and nxt == "/":
                in_block = False
                j += 1
        elif quote:
            if c == "\\":
                j += 1
            elif c == quote:
                quote = ""
        else:
            if c == "/" and nxt == "/":
                in_line = True
                j += 1
            elif c == "/" and nxt == "*":
                in_block = True
                j += 1
            elif c in ("'", '"'):
                quote = c
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return (start, j + 1)
        j += 1
    return (start, -1)

start, end = func_bounds(src, SIG)
if start < 0 or end <= start:
    skip("fs/susfs.c: 未定位到 susfs_run_sus_path_loop 函数边界，跳过")

# 显式识别循环函数之后的布局：旧版紧跟 is_i_uid_not_allowed，
# 新版（SUSFS v2.3.1+）改为 susfs_is_uid_allowed_for_sus_path +
# susfs_is_inode_sus_path。边界本身由花括号配对决定，这里只做版本识别与日志。
NEW_ANCHORS = ("bool susfs_is_uid_allowed_for_sus_path(uid_t uid);",)
OLD_ANCHORS = ("static inline bool is_i_uid_not_allowed",)
tail = src[end:end + 512]
if any(a in tail for a in NEW_ANCHORS):
    print("fs/susfs.c: 识别到新版 SUSFS 循环函数布局（susfs_is_uid_allowed_for_sus_path / susfs_is_inode_sus_path）")
elif any(a in tail for a in OLD_ANCHORS):
    print("fs/susfs.c: 识别到旧版 SUSFS 循环函数布局（is_i_uid_not_allowed）")
else:
    print("fs/susfs.c: 循环函数后继布局未知，已由花括号配对定位边界，继续处理")

add_anchor = "void susfs_add_sus_path_loop(void __user **user_info) {"
if src.count(add_anchor) != 1:
    skip("fs/susfs.c: susfs_add_sus_path_loop 形态与预期不符，跳过")

reg_anchor = ("\tlist_add_tail_rcu(&new_list->list, &LH_SUS_PATH_LOOP);\n"
              "\tmutex_unlock(&susfs_mutex_lock_sus_path);")
if src.count(reg_anchor) != 1:
    skip("fs/susfs.c: LH_SUS_PATH_LOOP 入链处形态与预期不符，跳过")

if "susfs_sus_path_id_add(" not in src:
    skip("fs/susfs.c: 缺少 susfs_sus_path_id_add()，身份校验块未生效，跳过")

for frag, name in ((MACHINERY, "MACHINERY"), (LOOP_FN, "LOOP_FN")):
    if frag.count("/*") != frag.count("*/"):
        print("::error::%s 注释标记不平衡，可能触发 -Wcomment" % name)
        raise SystemExit(1)

out = src[:start] + LOOP_FN.strip("\n") + "\n\n" + src[end:]
out = out.replace(add_anchor, MACHINERY.strip("\n") + "\n\n" + add_anchor, 1)
out = out.replace(
    reg_anchor,
    "\tlist_add_tail_rcu(&new_list->list, &LH_SUS_PATH_LOOP);\n"
    "\t/* SUSFS_SUS_PATH_LOOP_ID_GUARD: 登记身份，供后续循环校验对象是否仍是同一个 */\n"
    "\tif (!susfs_sus_path_loop_id_alloc(new_list))\n"
    "\t\tSUSFS_LOGE(\"failed to alloc identity record for '%s'\\n\", new_list->target_pathname);\n"
    "\tmutex_unlock(&susfs_mutex_lock_sus_path);", 1)

fn_start, fn_end = func_bounds(out, SIG)
fn = out[fn_start:fn_end] if fn_start >= 0 and fn_end > fn_start else ""
# 循环改走身份表后，函数体内不允许再出现对 AS_FLAGS_SUS_PATH 的任何位操作
if fn.count("set_bit(AS_FLAGS_SUS_PATH") != 0 or fn.count("test_bit(AS_FLAGS_SUS_PATH") != 0:
    print("::error::susfs_run_sus_path_loop 仍含 AS_FLAGS_SUS_PATH 位操作，已中止")
    raise SystemExit(1)
if fn.count("susfs_sus_path_id_add(") < 1:
    print("::error::susfs_run_sus_path_loop 缺少身份表登记调用，已中止")
    raise SystemExit(1)
if fn.count("{") != fn.count("}") or fn.count("(") != fn.count(")"):
    print("::error::susfs_run_sus_path_loop 括号不配平，已中止")
    raise SystemExit(1)
if out.count(MARK) < 1:
    print("::error::标记缺失，已中止")
    raise SystemExit(1)

io.open(P, "w", encoding="utf-8", errors="surrogateescape", newline="\n").write(out)
print("fs/susfs.c: sus_path_loop 身份校验已写入")
PYEOF
  grep -n 'SUSFS_SUS_PATH_LOOP_ID_GUARD' fs/susfs.c | head || true
else
  if [ -f fs/susfs.c ] \
    && ! grep -qF 'SUSFS_SUS_PATH_LOOP_ID_GUARD' fs/susfs.c \
    && grep -qF 'susfs_run_sus_path_loop(void) {' fs/susfs.c; then
    echo "::warning title=sus_path_loop 未修复::未找到 sus_path 身份校验块（FINASU_SUS_PATH_ID_GUARD），sus_path_loop 的盲置位仍然存在"
  else
    echo "跳过 sus_path_loop 身份校验（文件缺失或已应用）"
  fi
fi


# ==================== SUSFS sus_kstat / open_redirect / sus_map 共享位根治 ====================
# 背景：AS_FLAGS_SUS_KSTAT (bit 35)、AS_FLAGS_OPEN_REDIRECT (bit 36)、
# AS_FLAGS_SUS_MAP (bit 39) 在 inode->i_mapping->flags 中，与 AS_FLAGS_SUS_PATH
# 存在完全相同的共享位污染问题：厂商内核可能占用同一位，inode 复用残留导致误判。
# AS_FLAGS_SUS_MOUNT (bit 34) 虽有定义但在 susfs.c 中无任何 set_bit/test_bit 调用
# （该特性走链表查找），不需要修。
# 修复：与 sus_path 相同的模式——私有哈希表，每个特性一张。共享一套 key 提取基础设施
# （FUSE 用 fi->nodeid，其余用 i_ino + i_generation）。所有 set_bit 原地替换为登记调用，
# test_bit 原地替换为查表调用。susfs_def.h 中的 SUSFS_IS_INODE_SUS_MAP 和
# SUSFS_IS_INODE_OPEN_REDIRECT 宏也改为调用查表函数（这些宏被 fs/proc/task_mmu.c
# 等内核文件引用，改后头文件需声明函数原型）。
if [ -f fs/susfs.c ] && grep -qF 'FINASU_SUS_PATH_ID_GUARD' fs/susfs.c \
  && ! grep -qF 'FINASU_MULTI_ID_GUARD' fs/susfs.c; then
  echo "为 sus_kstat / open_redirect / sus_map 加入私有身份表（与共享位彻底解耦）"
  python3 - <<'PYEOF'
import os, re, sys

P = "fs/susfs.c"
src = open(P, encoding="utf-8", errors="surrogateescape").read()

if "FINASU_MULTI_ID_GUARD" in src:
    print("fs/susfs.c already has multi-id guard, skipping")
    raise SystemExit(0)

GUARD = '''
/* FINASU_MULTI_ID_GUARD: sus_kstat, open_redirect, sus_map identity tables.
 * These features used AS_FLAGS_SUS_KSTAT (bit 35), AS_FLAGS_OPEN_REDIRECT
 * (bit 36), AS_FLAGS_SUS_MAP (bit 39) in inode i_mapping flags. Same
 * shared-bit pollution as AS_FLAGS_SUS_PATH: vendor kernels may occupy the
 * same bits, inode reuse leaves stale bits, causing false positives. Here
 * we decouple all three from shared bits into private hash tables. Key
 * extraction is identical to sus_path: FUSE uses fi nodeid, others use
 * i_ino plus i_generation. */
#define SUSFS_ID_HASH_BITS 10

struct st_susfs_id_key {
	struct hlist_node node;
	dev_t s_dev;
	u64 ident;
	u32 i_generation;
	bool is_fuse;
};

static u64 susfs_id_key_ident(struct inode *inode, u32 *i_generation, bool *is_fuse)
{
	struct fuse_inode *fi;

	*i_generation = 0;
	*is_fuse = false;
	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (fi && fi->nodeid) {
			*is_fuse = true;
			return (u64)fi->nodeid;
		}
	}
	*i_generation = (u32)inode->i_generation;
	return (u64)inode->i_ino;
}

static void susfs_id_add_generic(struct inode *inode,
				 struct hlist_head *table,
				 atomic_t *count, spinlock_t *lock)
{
	struct st_susfs_id_key *key, *tmp_key;
	struct hlist_node *tmp_node;
	unsigned long irq_flags;
	u32 i_generation;
	bool is_fuse;
	u64 ident;

	if (!inode || !inode->i_sb)
		return;

	ident = susfs_id_key_ident(inode, &i_generation, &is_fuse);
	if (!ident) {
		SUSFS_LOGE("no stable identity, skip registering\\n");
		return;
	}

	spin_lock_irqsave(lock, irq_flags);
	hlist_for_each_entry_safe(tmp_key, tmp_node,
				  &table[hash_64(ident, SUSFS_ID_HASH_BITS)], node) {
		if (tmp_key->ident == ident && tmp_key->s_dev == inode->i_sb->s_dev
		    && tmp_key->is_fuse == is_fuse
		    && (is_fuse || tmp_key->i_generation == i_generation)) {
			spin_unlock_irqrestore(lock, irq_flags);
			return;
		}
	}
	key = kzalloc(sizeof(*key), GFP_ATOMIC);
	if (!key) {
		spin_unlock_irqrestore(lock, irq_flags);
		SUSFS_LOGE("id key alloc failed\\n");
		return;
	}
	key->s_dev = inode->i_sb->s_dev;
	key->ident = ident;
	key->i_generation = i_generation;
	key->is_fuse = is_fuse;
	hlist_add_head_rcu(&key->node, &table[hash_64(ident, SUSFS_ID_HASH_BITS)]);
	atomic_inc(count);
	spin_unlock_irqrestore(lock, irq_flags);
}

static bool susfs_id_match_generic(struct inode *inode,
				   struct hlist_head *table,
				   atomic_t *count)
{
	struct st_susfs_id_key *key;
	u32 i_generation;
	bool is_fuse;
	u64 ident;
	bool found = false;

	if (!inode || !inode->i_sb)
		return false;

	if (!atomic_read(count))
		return false;

	ident = susfs_id_key_ident(inode, &i_generation, &is_fuse);
	if (!ident)
		return false;

	rcu_read_lock();
	hlist_for_each_entry_rcu(key,
				 &table[hash_64(ident, SUSFS_ID_HASH_BITS)], node) {
		if (key->ident == ident && key->s_dev == inode->i_sb->s_dev
		    && key->is_fuse == is_fuse
		    && (is_fuse || key->i_generation == i_generation)) {
			found = true;
			break;
		}
	}
	rcu_read_unlock();
	return found;
}

static atomic_t susfs_sus_kstat_key_count = ATOMIC_INIT(0);
static DEFINE_SPINLOCK(susfs_spin_lock_sus_kstat_key);
static DEFINE_HASHTABLE(SUS_KSTAT_KEY_HLIST, SUSFS_ID_HASH_BITS);

static void susfs_sus_kstat_id_add(struct inode *inode)
{
	susfs_id_add_generic(inode, SUS_KSTAT_KEY_HLIST,
			     &susfs_sus_kstat_key_count,
			     &susfs_spin_lock_sus_kstat_key);
}

static bool susfs_sus_kstat_id_match(struct inode *inode)
{
	return susfs_id_match_generic(inode, SUS_KSTAT_KEY_HLIST,
				      &susfs_sus_kstat_key_count);
}

static atomic_t susfs_open_redirect_key_count = ATOMIC_INIT(0);
static DEFINE_SPINLOCK(susfs_spin_lock_open_redirect_key);
static DEFINE_HASHTABLE(OPEN_REDIRECT_KEY_HLIST, SUSFS_ID_HASH_BITS);

static void susfs_open_redirect_id_add(struct inode *inode)
{
	susfs_id_add_generic(inode, OPEN_REDIRECT_KEY_HLIST,
			     &susfs_open_redirect_key_count,
			     &susfs_spin_lock_open_redirect_key);
}

bool susfs_open_redirect_id_match(struct inode *inode)
{
	return susfs_id_match_generic(inode, OPEN_REDIRECT_KEY_HLIST,
				     &susfs_open_redirect_key_count);
}

static atomic_t susfs_sus_map_key_count = ATOMIC_INIT(0);
static DEFINE_SPINLOCK(susfs_spin_lock_sus_map_key);
static DEFINE_HASHTABLE(SUS_MAP_KEY_HLIST, SUSFS_ID_HASH_BITS);

static void susfs_sus_map_id_add(struct inode *inode)
{
	susfs_id_add_generic(inode, SUS_MAP_KEY_HLIST,
			     &susfs_sus_map_key_count,
			     &susfs_spin_lock_sus_map_key);
}

bool susfs_sus_map_id_match(struct inode *inode)
{
	return susfs_id_match_generic(inode, SUS_MAP_KEY_HLIST,
				     &susfs_sus_map_key_count);
}
'''

# 自检：注释块内不允许嵌套 /* 或 */（内核 -Werror,-Wcomment 会直接报错）
if GUARD.count("/*") != 1 or GUARD.count("*/") != 1:
    print("::error::GUARD 注释块内含嵌套的 /* 或 */，请修正脚本内注释文字")
    raise SystemExit(1)

# 括号配平校验（防止机械生成引入语法错误）
if GUARD.count("{") != GUARD.count("}") or GUARD.count("(") != GUARD.count(")"):
    print("::error::GUARD 括号不配平")
    raise SystemExit(1)

# 插入身份表代码（锚点与 sus_path 相同：susfs_fake_qstr_name）
anchor_idx = src.find("susfs_fake_qstr_name")
if anchor_idx < 0:
    print("::error::fs/susfs.c: 未找到锚点 susfs_fake_qstr_name")
    raise SystemExit(1)
anchor_end = src.find("\n", anchor_idx)
new = src[:anchor_end + 1] + GUARD + src[anchor_end + 1:]

# ---- 替换 SUS_KSTAT 位操作 ----
new, n1 = re.subn(r"\bset_bit\(AS_FLAGS_SUS_KSTAT,\s*&fi->inode\.i_mapping->flags\);",
                  "susfs_sus_kstat_id_add(&fi->inode);", new)
new, n2 = re.subn(r"\bset_bit\(AS_FLAGS_SUS_KSTAT,\s*&inode->i_mapping->flags\);",
                  "susfs_sus_kstat_id_add(inode);", new)
new, n3 = re.subn(r"\btest_bit\(AS_FLAGS_SUS_KSTAT,\s*&fi->inode\.i_mapping->flags\)",
                  "susfs_sus_kstat_id_match(&fi->inode)", new)
new, n4 = re.subn(r"\btest_bit\(AS_FLAGS_SUS_KSTAT,\s*&inode->i_mapping->flags\)",
                  "susfs_sus_kstat_id_match(inode)", new)

# ---- 替换 OPEN_REDIRECT 位操作 ----
new, n5 = re.subn(r"\bset_bit\(AS_FLAGS_OPEN_REDIRECT,\s*&redirected_inode->i_mapping->flags\);",
                  "susfs_open_redirect_id_add(redirected_inode);", new)
new, n6 = re.subn(r"\bset_bit\(AS_FLAGS_OPEN_REDIRECT,\s*&target_inode->i_mapping->flags\);",
                  "susfs_open_redirect_id_add(target_inode);", new)

# ---- 替换 SUS_MAP 位操作 ----
new, n7 = re.subn(r"\bset_bit\(AS_FLAGS_SUS_MAP,\s*&inode->i_mapping->flags\);",
                  "susfs_sus_map_id_add(inode);", new)

total = n1 + n2 + n3 + n4 + n5 + n6 + n7
if total < 7:
    print("::error::fs/susfs.c: 位操作替换数量不足 (expected>=7, got=%d)" % total)
    print("  sus_kstat: set_fi=%d set_self=%d tst_fi=%d tst_self=%d" % (n1, n2, n3, n4))
    print("  open_redirect: redirected=%d target=%d" % (n5, n6))
    print("  sus_map: set=%d" % n7)
    raise SystemExit(1)

# 不允许残留任何对这三个位的位操作
for flag in ("AS_FLAGS_SUS_KSTAT", "AS_FLAGS_OPEN_REDIRECT", "AS_FLAGS_SUS_MAP"):
    leftover = re.search(r"\b[a-zA-Z_]+_bit\(\s*" + flag + r"\b", new)
    if leftover:
        print("::error::fs/susfs.c: 仍存在未改写的位操作: %s (%s)" % (leftover.group(0), flag))
        raise SystemExit(1)

open(P, "w", encoding="utf-8", errors="surrogateescape").write(new)
print("fs/susfs.c: sus_kstat/open_redirect/sus_map 位操作已替换 (total=%d)" % total)

# ---------- 修改 include/linux/susfs_def.h：宏改为调用查表函数 ----------
DP = "include/linux/susfs_def.h"
if not os.path.isfile(DP):
    print("::warning::%s not found, skipping macro changes" % DP)
else:
    dsrc = open(DP, encoding="utf-8", errors="surrogateescape").read()

    if "susfs_sus_map_id_match" in dsrc:
        print("susfs_def.h already modified, skipping")
    else:
        # 在宏定义之前插入函数原型声明
        DECL = ("bool susfs_sus_map_id_match(struct inode *inode);\n"
                "bool susfs_open_redirect_id_match(struct inode *inode);\n\n")
        macro_idx = dsrc.find("#define SUSFS_IS_INODE_SUS_MAP")
        if macro_idx < 0:
            print("::warning::susfs_def.h: SUSFS_IS_INODE_SUS_MAP 宏未找到，跳过头文件修改")
        else:
            dsrc = dsrc[:macro_idx] + DECL + dsrc[macro_idx:]

        # 把宏中的 test_bit 替换为查表函数调用
        dsrc = dsrc.replace(
            "unlikely(test_bit(AS_FLAGS_SUS_MAP, &inode->i_mapping->flags))",
            "unlikely(susfs_sus_map_id_match(inode))")
        dsrc = dsrc.replace(
            "unlikely(test_bit(AS_FLAGS_OPEN_REDIRECT, &inode->i_mapping->flags))",
            "unlikely(susfs_open_redirect_id_match(inode))")
        # 兜底：不带 unlikely() 的形态
        dsrc = dsrc.replace(
            "test_bit(AS_FLAGS_SUS_MAP, &inode->i_mapping->flags)",
            "susfs_sus_map_id_match(inode)")
        dsrc = dsrc.replace(
            "test_bit(AS_FLAGS_OPEN_REDIRECT, &inode->i_mapping->flags)",
            "susfs_open_redirect_id_match(inode)")

        # 同时去掉宏中多余的 inode && i_mapping && 检查（查表函数内部已做 NULL 安全）
        dsrc = dsrc.replace(
            "inode && inode->i_mapping &&\n\t\tunlikely(susfs_sus_map_id_match(inode))",
            "unlikely(susfs_sus_map_id_match(inode))")
        dsrc = dsrc.replace(
            "inode && inode->i_mapping &&\n\t\tunlikely(susfs_open_redirect_id_match(inode))",
            "unlikely(susfs_open_redirect_id_match(inode))")

        # 断言头文件中不再残留这三个位的 test_bit
        for flag in ("AS_FLAGS_SUS_MAP", "AS_FLAGS_OPEN_REDIRECT", "AS_FLAGS_SUS_KSTAT"):
            if re.search(r"\b[a-zA-Z_]+_bit\(\s*" + flag + r"\b", dsrc):
                print("::error::susfs_def.h: 仍残留 %s 的位操作" % flag)
                raise SystemExit(1)

        open(DP, "w", encoding="utf-8", errors="surrogateescape").write(dsrc)
        print("include/linux/susfs_def.h: 宏已改为调用查表函数")

# ---------- 全树扫描：确认这三个位的位操作只存在于已处理文件中 ----------
leak = []
for root, dirs, files in os.walk("."):
    dirs[:] = [d for d in dirs if d not in (".git", ".tmp_versions")]
    for fn in files:
        if not fn.endswith((".c", ".h")):
            continue
        path = os.path.join(root, fn)
        rel = os.path.relpath(path, ".").replace(os.sep, "/")
        if rel in ("fs/susfs.c", "include/linux/susfs_def.h"):
            continue
        try:
            if os.path.getsize(path) > 6 * 1024 * 1024:
                continue
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for flag in ("AS_FLAGS_SUS_KSTAT", "AS_FLAGS_OPEN_REDIRECT", "AS_FLAGS_SUS_MAP"):
            if re.search(r"\b[a-zA-Z_]+_bit\(\s*" + flag + r"\b", text):
                leak.append("%s (%s)" % (rel, flag))
if leak:
    print("::error::这三个位的位操作出现在已处理文件之外: %s" % ", ".join(leak[:10]))
    raise SystemExit(1)
print("全树扫描通过：sus_kstat/open_redirect/sus_map 的位操作已全部替换")
PYEOF
  grep -n 'FINASU_MULTI_ID_GUARD' fs/susfs.c | head || true
else
  if [ -f fs/susfs.c ] && ! grep -qF 'FINASU_MULTI_ID_GUARD' fs/susfs.c; then
    if ! grep -qF 'FINASU_SUS_PATH_ID_GUARD' fs/susfs.c; then
      echo "::warning title=multi-id 未修复::未找到 sus_path 身份校验块（FINASU_SUS_PATH_ID_GUARD），multi-id 修复依赖 sus_path 块先行应用"
    else
      echo "跳过 multi-id 修复（已应用或条件不匹配）"
    fi
  else
    echo "跳过 multi-id 修复（已应用）"
  fi
fi
