#!/usr/bin/env bash
# force-kernel-memory-config.sh —— 在「内核 .config 已合并、已跑过一次 olddefconfig」
# 之后，把 32 位 256MB 内存档的关键内存符号强制钉死，再让内核自行落定并对最终配置断言。
#
# 为什么必须有这一步（2026-12-17 真机实证）：
#   generic/config-5.4 显式写了 `# CONFIG_HIGHMEM is not set`，子目标 config-default
#   把它翻成 =y；三份配置经 kconfig.pl 合并后，CONFIG_HIGHMEM=y 在刚合并出来的
#   .config 里是正确的。但 HIGHMEM 在 arch/arm/Kconfig 里【没有 default（默认即 n）】，
#   而 ARM_MODULE_PLTS 是 default y。QSDK 树存在多处 Kconfig 递归依赖，配置收敛阶段
#   一旦走到 `yes "" | oldconfig`（对每个交互提问默认回车=n），无默认值的 HIGHMEM 会
#   掉回 n，PLTS 靠 default y 幸存：
#     真机表现 —— 模块 relocation 全部消失（PLTS 在）、模块全部加载成功，
#                 但启动行打印 0K highmem、根本没有 HighMem zone，NSS 拷完固件后
#                 dma_map_page 访问尾区页 panic（*pgd=00000000）。
#   另外，m+ 合并规则下 generic 的 CONFIG_VMSPLIT_3G=y 无法被子目标的
#   `# CONFIG_VMSPLIT_3G is not set` 覆盖（旧值为 y、新值为 undef 时合并跳过），
#   合并结果里 VMSPLIT_2G 与 VMSPLIT_3G 同时为 y，构成非法 choice，会触发 kconfig
#   对整个内存 split 菜单重算。这里一并清掉 VMSPLIT_3G，保证 choice 唯一。
#
# 做法：
#   1) 删除这些符号的所有现有行（=y/=m/=n/not set 全删），避免同符号多行导致取最后一行；
#   2) 追加我们要的权威取值；
#   3) 让【内核自己的 make】跑一次 olddefconfig 落定（原因见下）；
#   4) 直接断言最终 .config（编译 zImage/modules 真正读取的那份）。
#
# ★ 第 3 步为什么必须走内核自己的 make，而不能直接调 scripts/kconfig/conf（2026-12-17 CI 实证）：
#   Kconfig 里 `source "arch/$SRCARCH/Kconfig"`、`$(srctree)/scripts/gcc-version.sh` 这类
#   $VAR 取的是【环境变量】；这两个变量由内核顶层 Makefile 计算并 `export`
#   （in-source 时 srctree := .，SRCARCH := $(ARCH)），只有 make 才会导出它们。
#   直接 exec `scripts/kconfig/conf --olddefconfig Kconfig` 而只给 ARCH 不给 srctree/SRCARCH，
#   会得到（本次 CI 唯一失败点，内核配置目标 `.configured` 直接 Error 1）：
#     sh: 1: /scripts/gcc-version.sh: not found
#     init/Kconfig:18: syntax error
#     Recursive inclusion detected.  current file : arch//Kconfig
#
# 幂等：重复执行结果一致；只动内存相关符号，不碰其它任何配置。
set -euo pipefail

KDIR=""
SUBTARGET="${SUBTARGET:-ipq60xx_32}"
ARCH_NAME=""

log()  { printf '[force-kernel-memory-config] %s\n' "$*" >&2; }
die()  { printf '[force-kernel-memory-config][ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
	cat >&2 <<'EOF'
用法: force-kernel-memory-config.sh --kernel-dir <内核构建目录> [--subtarget N] [--arch A]
  在 <dir>/.config 上强制落定 32 位 256MB 内存档关键符号（HIGHMEM 等），
  随后用内核自己的 make 跑一次 olddefconfig 落定，再断言最终值。
  --kernel-dir DIR  内核构建目录（含 Makefile、.config、scripts/kconfig/conf），即 $(LINUX_DIR)
  --subtarget N     子目标名（默认 ipq60xx_32；非该值则直接跳过）
  --arch A          内核 CONFIG 架构（默认 arm），作为 ARCH= 传给内核的 make
  -h, --help        显示本帮助

也可用环境变量 KDIR / SUBTARGET / ARCH_NAME 传同名值（便于 Makefile recipe 调用）。
EOF
	exit 0
}

while [ $# -gt 0 ]; do
	case "$1" in
		--kernel-dir) KDIR="$2"; shift 2 ;;
		--subtarget)  SUBTARGET="$2"; shift 2 ;;
		--arch)       ARCH_NAME="$2"; shift 2 ;;
		-h|--help) usage ;;
		*) die "未知参数：$1（-h 查看用法）" ;;
	esac
done
KDIR="${KDIR:-${KDIR_ENV:-}}"
ARCH_NAME="${ARCH_NAME:-arm}"

# 只服务 32 位 256MB 子目标；其它子目标（如未来 64 位）不套用。
if [ "$SUBTARGET" != "ipq60xx_32" ]; then
	log "子目标为 $SUBTARGET，非 ipq60xx_32，跳过内存符号强制落定"
	exit 0
fi

[ -n "$KDIR" ] || die "必须用 --kernel-dir 指定内核构建目录"
[ -d "$KDIR" ] || die "内核构建目录不存在：$KDIR"
CFG="$KDIR/.config"
[ -f "$CFG" ] || die "$CFG 不存在：配置合并阶段还没产出 .config（应在 olddefconfig 之后调用）"
[ -f "$KDIR/Makefile" ] || die "$KDIR 下没有内核 Makefile：无法用内核自己的 make 落定配置"
command -v make >/dev/null 2>&1 || die "PATH 里找不到 make：无法用内核自己的 make 落定配置"

# 需要钉成「开」的 bool 符号（与能出无线的同型参考件 friend_config.txt 对齐）。
ON_SYMS="HIGHMEM HIGHPTE BOUNCE ARM_DMA_MEM_BUFFERABLE VMSPLIT_2G"
# 需要钉成「关」的 bool 符号（choice 冲突项 + 不要的 split）。
OFF_SYMS="VMSPLIT_3G VMSPLIT_3G_OPT VMSPLIT_1G"

TMP="$(mktemp)"
SETTLE_LOG="$(mktemp)"
trap 'rm -f "$TMP" "$SETTLE_LOG"' EXIT

# 1) 单轮扫描，删掉这些符号的一切现有行（含 =y/=m/=n 与 "# ... is not set"），消除重复行。
awk -v ons="$ON_SYMS" -v offs="$OFF_SYMS" '
	BEGIN {
		n = split(ons " " offs, a, /[[:space:]]+/);
		for (i = 1; i <= n; i++) if (a[i] != "") drop["CONFIG_" a[i]] = 1;
	}
	function sym_of(line,   s) {
		if (line !~ /^[#[:space:]]*CONFIG_[A-Za-z0-9_]+/) return "";
		s = line;
		sub(/^[#[:space:]]*/, "", s);
		sub(/[[:space:]]*=.*$/, "", s);
		sub(/[[:space:]]+is not set.*$/, "", s);
		return s;
	}
	{
		sym = sym_of($0);
		if (sym != "" && (sym in drop)) next;
		print $0;
	}
' "$CFG" > "$TMP"

# 2) 追加权威取值（追加在末尾，确保是最后出现的取值）。
{
	for s in $ON_SYMS;  do printf 'CONFIG_%s=y\n' "$s"; done
	for s in $OFF_SYMS; do printf '# CONFIG_%s is not set\n' "$s"; done
} >> "$TMP"

cp -f "$TMP" "$CFG"

# 3) 落定：走【内核自己的 make】。make 会导出 srctree/SRCARCH，conf 才能正确解析 Kconfig
#    （直接调 conf 会因缺这两个环境变量把 arch/$SRCARCH/Kconfig 解析成 arch//Kconfig、把
#    $(srctree) 解析成空 → `/scripts/gcc-version.sh: not found` → .configured Error 1）。
#    改用 `cd $KDIR && make olddefconfig`，等价于 OpenWrt 的 $(KERNEL_MAKE) 语义。
#    绝不回退 `yes "" | oldconfig` —— 那会对每个无默认值的可见提问默认回车=n，正是
#    HIGHMEM 被打掉的来源；olddefconfig 保留已显式赋值的符号。
#    MAKEFLAGS 清空：避免把外层目标树的 jobserver 参数带进这次嵌套 make。
if ! ( cd "$KDIR" && export MAKEFLAGS= ; make -s ARCH="$ARCH_NAME" KCONFIG_CONFIG="$CFG" olddefconfig ) >/dev/null 2>"$SETTLE_LOG"; then
	{
		printf '[force-kernel-memory-config][ERROR] 内核 olddefconfig 落定失败，原始输出如下：\n'
		sed 's/^/    | /' "$SETTLE_LOG"
	} >&2
	die "内核 olddefconfig 落定失败（必须走内核自己的 make 以导出 srctree/SRCARCH）；这种 .config 不能继续编译"
fi
rm -f "$SETTLE_LOG"

# 4) 断言最终 .config（这是编译 zImage/modules 真正读取的那份）。
FAIL=0
for s in $ON_SYMS; do
	if grep -qx "CONFIG_${s}=y" "$CFG"; then
		log "[OK] CONFIG_${s}=y"
	else
		log "[FAIL] CONFIG_${s} 未钉成 y，现值：$(grep -E "^#? ?CONFIG_${s}([[:space:]]*=| is)" "$CFG" | head -1)"
		FAIL=1
	fi
done
for s in $OFF_SYMS; do
	if grep -qx "# CONFIG_${s} is not set" "$CFG"; then
		log "[OK] # CONFIG_${s} is not set"
	else
		log "[FAIL] CONFIG_${s} 未关闭，现值：$(grep -E "^#? ?CONFIG_${s}([[:space:]]*=| is)" "$CFG" | head -1)"
		FAIL=1
	fi
done

if [ "$FAIL" -ne 0 ]; then
	die "32 位内存关键符号落定失败（见上面 [FAIL]）；配置与预期不一致，已中止。注意：256MB 设备在 VMSPLIT_2G 下出现 0K highmem 本身可以正常，不能据此判断 WiFi 故障根因。"
fi

# 5) 编译态提示（本轮 olddefconfig 应当（重新）生成 include/generated/autoconf.h）。
#    这里只提示、不判决：硬门禁在 scripts/verify-kernel-config.sh，它在完整编译之后跑，
#    那时内核 syncconfig 已消费最终 .config。
ACK="$KDIR/include/generated/autoconf.h"
if [ -f "$ACK" ]; then
	for s in HIGHMEM BOUNCE ARM_MODULE_PLTS; do
		if grep -qxE "#define CONFIG_${s} 1" "$ACK"; then
			log "[OK] autoconf.h: CONFIG_${s}=1"
		else
			log "[WARN] autoconf.h 尚未反映 CONFIG_${s}=1（本次 olddefconfig 可能没重写该文件；硬门禁见 verify-kernel-config.sh）"
		fi
	done
	if grep -qxE "#define CONFIG_VMSPLIT_3G 1" "$ACK"; then
		log "[WARN] autoconf.h 仍有 CONFIG_VMSPLIT_3G=1（编译阶段 syncconfig 会重算）"
	fi
else
	log "[WARN] 尚未生成 include/generated/autoconf.h（内核还没走到 syncconfig）"
fi

log "32 位 256MB 内存档关键符号已强制落定并断言通过"
