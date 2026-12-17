#!/usr/bin/env bash
# verify-kernel-config.sh —— 校验 32 位内核配置与设备树登记是否按预期生效
#
# 在源码树完成一次编译后运行：定位 build_dir 下 ipq60xx_32 的内核源码目录，
# 逐项核对 ARM 平台族 / 浮点 / 设备树相关选项，并确认 AX5 设备树已进内核树、
# 已登记进 arch/arm/boot/dts/Makefile 的 dtb 列表、dtb 是否真的编出来。
# 另核对 SMEM 分区解析器的「源文件 / parsers/Kconfig / parsers/Makefile / DTS compatible」
# 四处一致：这棵树里没有 mainline 的 qcomsmempart.c，可用的是 QCA 的 qcom_smem_part.c。
#
# 背景：QSDK 空 defconfig 下 ARCH=arm 侧的平台族符号（ARCH_MULTIPLATFORM、
# ARCH_MULTI_V7、CPU_V7、VFP、NEON…）在通用配置里没有值，内核 syncconfig 会
# 逐条交互式提问（日志里表现为「… (NEW) aborted!」）。这些值由
# target/linux/ipq60xx/ipq60xx_32/config-default 提供，本脚本就是核对它生效。
#
# 用法：
#   ./scripts/verify-kernel-config.sh --tree ../qsdk
# 退出码：0 = 通过；1 = 与预期不符
set -euo pipefail

TREE=""

log() { printf '[verify-kernel-config] %s\n' "$*" >&2; }
die() { printf '[verify-kernel-config][ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
	cat >&2 <<'EOF'
用法: verify-kernel-config.sh --tree <源码树> [--subtarget NAME]
  --tree DIR       基线源码树（必填）
  --subtarget N    子目标名（默认 ipq60xx_32）
  -h, --help       显示本帮助
EOF
	exit 0
}

SUBTARGET="ipq60xx_32"
while [ $# -gt 0 ]; do
	case "$1" in
		--tree)      TREE="$2"; shift 2 ;;
		--subtarget) SUBTARGET="$2"; shift 2 ;;
		-h|--help)   usage ;;
		*) die "未知参数：$1（-h 查看用法）" ;;
	esac
done
[ -n "$TREE" ] || die "必须用 --tree 指定源码树"
[ -d "$TREE" ] || die "源码树不存在：$TREE"
# 归一成绝对路径：NEW 检查要切到内核目录里执行 conf，相对路径切目录后会失效。
TREE="$(cd "$TREE" && pwd)"

KD=""
for d in "$TREE"/build_dir/target-*/linux-ipq60xx_${SUBTARGET}/linux-*; do
	[ -d "$d" ] || continue
	KD="$d"
	break
done
if [ -z "$KD" ]; then
	log "尚未走到内核配置阶段（构建早期即失败），跳过校验"
	exit 0
fi

if [ ! -f "$KD/.config" ]; then
	die "内核 .config 未生成（$KD）——配置阶段未完成；多半是 kconfig 交互式提问被中止，请看构建日志尾部的「(NEW)」提问"
fi

FAIL=0

# --- 诊断：一次列全内核 Kconfig 里「未在 .config 中落定」的 NEW 符号 ---
# 内核 syncconfig 遇到 NEW 会立刻 "(NEW) aborted!"，且只暴露第一个，容易打地鼠。
# 这里不解析某个子命令的输出格式（格式随版本变、也易漏），改用「集合差」：
#   复制 .config 到临时文件 → 用 KCONFIG_CONFIG 指向它跑 conf --olddefconfig
#   → 它把本次运行时可见的符号按默认值写进临时文件 → 与原 .config 做符号集合差。
# 口径边界（第 37 节）：这个差集只有在「配置阶段没跑完」（.config 仍是未落定的合并产物）
# 时才代表真 NEW；配置阶段一旦跑完，差集只可能来自两次落定用的编译器不同（构建是
# CC="$(KERNEL_CC)" 交叉 gcc，本检查是 host gcc），按下面 PROBE_RE 的口径处理，不判 FAIL。
CONF_BIN=""
for c in "$KD/scripts/kconfig/conf" "$TREE"/qca/src/linux-*/scripts/kconfig/conf; do
	[ -x "$c" ] || continue
	CONF_BIN="$c"
	break
done

syms_of() {
	awk '
		/^# CONFIG_[A-Za-z0-9_]+ is not set/ { sub(/^# /,""); sub(/ is not set.*/,""); print; next }
		/^CONFIG_[A-Za-z0-9_]+=/            { sub(/=.*/,""); print }
	' "$1" | LC_ALL=C sort -u
}

echo "== 内核符号落定检查（NEW） =="
# 配置阶段是否真正完成：内核配置目标 stamp（.configured）与 include/config/auto.conf
# 齐备，才说明 syncconfig 已经越过。syncconfig 一遇到 NEW 符号就 "(NEW) aborted!"，
# 所以「这一步完成」本身就等价于「没有 NEW」，与校验时用哪个编译器无关。
CFG_STAGE_DONE=0
if [ -f "$KD/.configured" ] && [ -f "$KD/include/config/auto.conf" ]; then
	CFG_STAGE_DONE=1
fi
# 编译器探测型符号（Kconfig 里写成 def_bool $(success,...)）：永远有取值，既不会成为 NEW，
# 也不会让 syncconfig 中止。它们出现在下面这个「集合差」里只有一个原因——两次落定用的
# 编译器不同：构建阶段 include/kernel-defaults.mk 是 CC="$(KERNEL_CC)"（交叉 gcc），
# 本检查的 make 没给 CC、退化成 host gcc；于是「构建时不可见、不写行」的符号在 host 下
# 可见、被补了行。2026-12-18 CI 实证：差集里只有 CC_HAS_ASM_GOTO_OUTPUT 一项，
# 而同一跑的 .configured / autoconf.h / zImage / dtbs / fit 全部正常落地。
PROBE_RE='^CONFIG_(CC_HAS_|CC_CAN_LINK|TOOLS_SUPPORT_)'
if [ -n "$CONF_BIN" ]; then
	TMPCONF="$(mktemp)"
	TMPLOG="$(mktemp)"
	cp -f "$KD/.config" "$TMPCONF"
	# 必须经【内核自己的 make】跑——Kconfig 的 `source "arch/$SRCARCH/Kconfig"` 与
	# `$(srctree)/scripts/gcc-version.sh` 取的是环境变量，而 srctree/SRCARCH 只有内核顶层
	# Makefile 会计算并 export；直连 conf（旧写法）会立即 `arch//Kconfig` 自包含非 0，
	# 再被 `|| true` 吞掉 → 临时 .config 原封不动 → 差集为空 → **假报 "无 NEW"**（第 36 节）。
	if ! ( cd "$KD" && export MAKEFLAGS= ; make -s ARCH="${KERNEL_ARCH:-arm}" KCONFIG_CONFIG="$TMPCONF" olddefconfig ) >/dev/null 2>"$TMPLOG"; then
		printf '  [FAIL] 内核 olddefconfig 未能完成（无法用内核自己的 make 落定），本次 NEW 检查不可信：\n'
		sed 's/^/         /' "$TMPLOG"
		FAIL=1
	else
		NEW_LIST="$(comm -13 <(syms_of "$KD/.config") <(syms_of "$TMPCONF") || true)"
		REAL_LIST="$(printf '%s\n' "$NEW_LIST" | grep -vE "$PROBE_RE" || true)"
		N_NEW="$(printf '%s\n' "$NEW_LIST" | grep -c . || true)"
		N_REAL="$(printf '%s\n' "$REAL_LIST" | grep -c . || true)"
		if [ "$N_NEW" -eq 0 ]; then
			printf '  [OK]   内核符号已全部落定（无 NEW）\n'
		elif [ "$CFG_STAGE_DONE" = "1" ]; then
			# 配置阶段确已完成（syncconfig 没被 (NEW) 中止），差集只可能是跨编译器/环境漂移：
			# 全为探测型符号按 [OK] 收并附清单；混入非探测符号降为 [WARN] 供排查；都不判 FAIL。
			# 判 FAIL 会把「构建本身完全正常」的一跑误杀（第 37 节）。
			if [ "$N_REAL" -eq 0 ]; then
				printf '  [OK]   内核已越过配置阶段；差集只剩编译器探测型符号（不影响 NEW）：\n'
			else
				printf '  [WARN] 内核已越过配置阶段，差集里混有非编译器探测符号（环境漂移，仅供参考）：\n'
			fi
			printf '%s\n' "$NEW_LIST" | sed 's/^/         /'
		else
			printf '  [FAIL] 仍有 %s 个符号未落定，且内核配置阶段未完成（syncconfig 会以 (NEW) 中止）：\n' "$N_NEW"
			printf '%s\n' "$NEW_LIST" | sed 's/^/         /'
			printf '         处理：确认 scripts/patch-kernel-config-stage.sh 已注入，或把上面符号补进 config-default\n'
			FAIL=1
		fi
	fi
	rm -f "$TMPCONF" "$TMPLOG"
fi

echo "== 内核配置阶段注入（NEW 符号自动落定） =="
if grep -qF '[qsdk-ax5] 内核 NEW 符号自动落定' "$TREE/include/kernel-defaults.mk" 2>/dev/null; then
	printf '  [OK]   include/kernel-defaults.mk 已含 NEW 符号自动落定\n'
else
	printf '  [FAIL] include/kernel-defaults.mk 未含 NEW 符号自动落定（跑 scripts/patch-kernel-config-stage.sh）\n'
	FAIL=1
fi

check_on() {
	local sym="$1" why="$2"
	if grep -qx "CONFIG_${sym}=y" "$KD/.config"; then
		printf '  [OK]   %-34s %s\n' "CONFIG_${sym}=y" "$why"
	else
		printf '  [FAIL] %-34s %s\n' "CONFIG_${sym}=y 缺失" "$why"
		FAIL=1
	fi
}

check_off() {
	local sym="$1" why="$2"
	if grep -qx "# CONFIG_${sym} is not set" "$KD/.config"; then
		printf '  [OK]   %-34s %s\n' "# CONFIG_${sym} is not set" "$why"
	else
		printf '  [FAIL] 应关闭的 CONFIG_%s 未关闭（值：%s） %s\n' "$sym" "$(grep -E "^#? ?CONFIG_${sym}[= ]" "$KD/.config" | head -1)" "$why"
		FAIL=1
	fi
}

check_val() {
	local sym="$1" want="$2" why="$3"
	if grep -qx "CONFIG_${sym}=${want}" "$KD/.config"; then
		printf '  [OK]   %-34s %s\n' "CONFIG_${sym}=${want}" "$why"
	else
		printf '  [FAIL] %-34s %s\n' "CONFIG_${sym}=${want} 不符（现值：$(grep -E "^#? ?CONFIG_${sym}[= ]" "$KD/.config" | head -1)）" "$why"
		FAIL=1
	fi
}

log "内核配置：$KD/.config"
echo "== ARM 平台族（config-default 负责） =="
check_on ARCH_MULTIPLATFORM "32 位多平台前提，ARCH_QCOM 依赖它"
check_on ARCH_MULTI_V7       "按 ARMv7 平台族编译"
check_on CPU_V7              "Cortex-A7 内核"
check_on VFP                 "硬浮点用户态必须由内核管理 VFP"
check_on NEON                "neon-vfpv4 用户态需要内核 NEON 支持"
check_on HAVE_ARM_ARCH_TIMER "32 位不能丢架构定时器，丢了就在 console 之前静默卡死"
check_on ARM_ARCH_TIMER      "arm,armv8-timer 的驱动开关，由 HAVE_ARM_ARCH_TIMER select"
check_on GENERIC_CLOCKEVENTS "时钟事件框架，HAVE_ARM_ARCH_TIMER 亦 select 它"
check_on ARM_PSCI            "DT 用 enable-method=psci / arm,psci-1.0，缺它只剩单核"
echo "== 通用/目标配置应已带上的项 =="
check_on USE_OF              "设备树启动"
check_on SMP                 "4 核 SMP"
check_on AEABI               "EABI"
check_on MMU                 "MMU"

echo "== 32 位 256MB 内存档：高内存 / 弹跳缓冲 / DMA 一致性（NSS SDMA 环崩溃修复） =="
# 真机串口实证卡点（2026-12-17）：nss_drv probe 预填 SDMA 环时 dma_map_page 命中
# 0x8f009980（物理 0x4f000000，落在 256MB 的 43MB 尾区），pgd=0 -> 线性映射未建 ->
# dma_cache_maint_page 走非 PageHighMem 分支解引用空指针 panic。崩机内核启动行实证
# 0K highmem（总内存仅约 193MB 进低端线性映射）。无论修复此前因何缺失，这里对最终
# 内核 .config 做硬门禁：以下符号必须与「能跑无线」的同源参考件 friend_config.txt 对齐，
# 任一不符即判失败，杜绝再产出 0K highmem 固件。详见 docs/troubleshooting.md 第 31 节。
check_on  HIGHMEM              "256MB 尾区(0x4d500000+43MB)是高端内存，不开则伙伴系统把无映射页当低内存"
check_on  HIGHPTE              "页表本身也放高端内存，与 HIGHMEM 配套"
check_on  BOUNCE               "32 位 blk/DMA 弹跳缓冲，HIGHMEM 的硬依赖，不开 HIGHMEM 也会被连带关"
check_on  ARM_DMA_MEM_BUFFERABLE "ARM DMA 内存 bufferable 属性一致性，参考件开启"
check_on  VMSPLIT_2G           "用户/内核 2G/2G 划分，高内存布局前提"
check_on  ARCH_IPQ256M         "QCA IPQ 256MB 内存档选择（必须由主配置层 CONFIG_KERNEL_ARCH_IPQ256M 落定，见第 32 节）"
check_val IPQ_MEM_PROFILE 256  "QCA 内存档变量必须=256；必须由主配置层 CONFIG_KERNEL_IPQ_MEM_PROFILE 落定，子目标层会被覆盖（见第 32 节）"
check_off KEXEC                "必须由主配置层 CONFIG_KERNEL_KEXEC 关闭；CRASH_DUMP 默认 y 且 select 它，见第 32 节"
check_off CRASH_DUMP           "必须由主配置层 CONFIG_KERNEL_CRASH_DUMP 关闭（默认 y，会 select KEXEC），见第 32 节"

echo "== 32 位模块远跳转 PLT（模块 relocation 28 out of range 修复） =="
# 真机串口实证卡点（2026-12-17 20:19 固件）：内核已起到加载模块阶段，cnss2 / qca_ssdk /
# qca_nss_dp / qca_nss_drv / cfg80211 / x_tables / nf_* / scsi_mod / leds_gpio 等接连报
# `section 2 reloc N sym '...': relocation 28 out of range (0x7fxxxxxx -> 0x81xxxxxx)`，
# kmodloader 最终 "54 modules could not be probed"；连带 qca_nss_drv Unknown symbol、
# qdf Unknown symbol cfg80211_vendor_cmd_reply，wifi0/wifi1 被 disable、FW ini not found。
# 根因：模块落在 0x7f000000（VMALLOC 模块区），内核符号在 0x81xxxxxx，间距约 34–35MB，
# 超过 ARM R_ARM_CALL/JUMP24 的 ±32MB 直达范围；不开 ARM_MODULE_PLTS 时加载器不插 PLT
# 跳板。基线子目标 config-default(第114行)与 generic/config-5.4(第341行)都显式关它，
# 必须由本仓子目标 config-default 打开。详见 docs/troubleshooting.md 第 34 节。
check_on  ARM_MODULE_PLTS    "32 位模块远跳转 PLT 跳板；不开则大批 .ko relocation 28 out of range、54 个模块加载失败、NSS/无线全挂"

echo "== 编译态校验：autoconf.h（zImage/modules 真正消费的最终配置，2026-12-17 0K highmem 漏检修复） =="
# 背景：只看 $KD/.config 会漏一类致命偏差——.config 里 CONFIG_HIGHMEM=y 是对的，但内核
# kconfig 在 syncconfig/olddefconfig 落定时，因 HIGHMEM 无 default、且注入阶段一旦走到
# `yes "" | oldconfig`（每个无默认提问默认 n）就会把它打回 n；真正编译读的是
# include/generated/autoconf.h。2026-12-17 真机实证：.config 看似正确、PLTS(default y)
# 幸存、relocation 全消，但 HIGHMEM 被编译态关成 n -> 启动 0K highmem、无 HighMem zone、
# NSS 拷完固件 dma_map_page 访问尾区页 panic。force-kernel-memory-config.sh 在配置阶段
# 已强制钉死；这里再对编译产物 autoconf.h 复核，确保“门禁看的”和“编进去的”一致。
AH="$KD/include/generated/autoconf.h"
# 排查提示：本项读的是「编译真正消费的」文件，必须由内核配置/编译阶段的 syncconfig 重写过
# 才代表本次改动。若内核配置阶段夭折（缺 $KD/.configured 或 include/config/auto.conf），
# 这里可能仍是上一次留下的旧产物（如工具链内核头那一步写进同一棵内核树的），
# 此时下面的 [FAIL] 是「配置阶段没跑完」的症状，而不是取值为错。见第 36 节。
if [ ! -f "$KD/.configured" ] || [ ! -f "$KD/include/config/auto.conf" ]; then
	printf '  [note] 内核配置阶段未完成（缺 .configured 或 include/config/auto.conf）：autoconf.h 可能仍是旧产物，下面几条判据仅供参考\n'
fi
if [ -f "$AH" ]; then
	ah_on() {
		if grep -qxE "#define CONFIG_$1 1" "$AH"; then
			printf '  [OK]   autoconf.h: CONFIG_%s=1（编译态已开）\n' "$1"
		else
			printf '  [FAIL] autoconf.h 缺 #define CONFIG_%s 1：.config 可能写了 y，但编译态被 kconfig 关成 n（会编出 0K highmem 内核） %s\n' "$1" "$2"
			FAIL=1
		fi
	}
	ah_off() {
		if grep -qxE "#define CONFIG_$1 1" "$AH"; then
			printf '  [FAIL] autoconf.h 仍 #define CONFIG_%s 1：编译态没被关掉 %s\n' "$1" "$2"
			FAIL=1
		else
			printf '  [OK]   autoconf.h: CONFIG_%s 未定义（编译态已关）\n' "$1"
		fi
	}
	ah_on HIGHMEM        "NSS 尾区页需要高内存+弹跳；详见 docs/troubleshooting.md 第 32/34/35/36 节"
	ah_on BOUNCE         "HIGHMEM 的 DMA 回弹配套"
	ah_on ARM_MODULE_PLTS "模块远跳转 PLT"
	ah_off VMSPLIT_3G    "choice 必须唯一落在 VMSPLIT_2G"
else
	printf '  [skip] 未生成 include/generated/autoconf.h（内核还没编到 syncconfig；本项在完整编译后才有意义）\n'
fi

echo "== VMSPLIT choice 唯一性（generic 的 3G=y 在 m+ 合并下无法被子目标 not set 覆盖） =="
# kconfig.pl 'm+' 合并规则：旧值为 y、新值为 undef（# is not set）时跳过，于是 generic 的
# CONFIG_VMSPLIT_3G=y 会和子目标的 CONFIG_VMSPLIT_2G=y 同时留下，构成非法 choice。
# force-kernel-memory-config.sh 已在配置阶段删掉 VMSPLIT_3G；这里在最终 .config 上复核。
n2g="$(grep -cxE 'CONFIG_VMSPLIT_2G=y' "$KD/.config" || true)"
n3g="$(grep -cxE 'CONFIG_VMSPLIT_3G=y' "$KD/.config" || true)"
if [ "$n2g" -eq 1 ] && [ "$n3g" -eq 0 ]; then
	printf '  [OK]   choice 唯一：VMSPLIT_2G=y（1 行），VMSPLIT_3G 关闭\n'
else
	printf '  [FAIL] VMSPLIT choice 非唯一：VMSPLIT_2G=y 行数=%s，VMSPLIT_3G=y 行数=%s（应 1/0）\n' "$n2g" "$n3g"
	FAIL=1
fi

echo "== 32 位串口 console（ttyMSM0，BLSP1 UART3 / qcom,msm-uartdm） =="
# 这些符号由 target/linux/ipq60xx/config-5.4 与 generic/config-5.4 提供，本仓不重复写。
# 注意：不要校验 CONFIG_VT —— 通用配置是 # CONFIG_VT is not set，串口 console 并不需要
# VT，把它打开反而会展开 VT 子菜单、引出 CONSOLE_TRANSLATIONS 这个 (NEW) 符号。
check_on ARCH_QCOM           "SERIAL_MSM 的硬依赖（目标配置提供）"
check_on SERIAL_MSM          "UARTDM 驱动，匹配 qcom,msm-uartdm，注册 ttyMSM"
check_on SERIAL_MSM_CONSOLE  "console=ttyMSM0 生效，连带 earlycon"
check_on SERIAL_CORE         "串口核心层"
check_on SERIAL_CORE_CONSOLE "串口 console 支撑"
check_on SERIAL_EARLYCON     "earlycon 支撑"
check_on TTY                 "TTY 层（通用配置提供）"

echo "== 根挂载（SMEM 分区表 -> UBI attach rootfs -> ubiblock0_1 -> squashfs） =="
# 真机日志实证卡点（2026-12-14 11:54）：NAND 整片识别正常，但没有「Creating N MTD
# partitions」；ubi.mtd=1 -> cannot open mtd 1, error -19（mtd1 这个编号都不存在），
# ubi.mtd=rootfs -> error -2，最后 Waiting for root device。
# 根因不是分区名，而是「内核里没有任何能解析 SMEM 分区表的解析器」：设备树里 partitions
# 节点的 compatible 谁都匹配不上 -> 一个分区都不建 -> UBI 无从 attach。
# 特别注意别用错符号：本 5.4 内核树里没有 mainline 的 qcomsmempart.c，
# CONFIG_MTD_QCOMSMEM_PARTS 在本树 Kconfig 里根本没有定义，写进 config-default 会被
# kconfig 静默丢弃（上一轮云端校验正是因此报 [FAIL]）。可用的是 QCA 自家的
# qcom_smem_part.c，开关是 CONFIG_MTD_QCOM_SMEM_PARTS；源文件由 overlay 铺入，再由
# scripts/patch-vendor-tree.sh 给 parsers/Kconfig 与 parsers/Makefile 各加一段登记。
# QCOM_SMEM / QCOM_SCM 由 select 自动带上，这里一并硬校验，防被别处关掉。
check_on MTD_QCOM_SMEM_PARTS "QCA SMEM 分区解析器；缺它只认整片 NAND、一个分区都不建"
check_on QCOM_SMEM           "MTD_QCOM_SMEM_PARTS 的硬依赖（读共享内存里的分区表）"
check_on QCOM_SCM            "QCOM_SMEM 的硬依赖（安全调用通道）"
check_on MTD_UBI             "UBI 卷（kernel / ubi_rootfs / rootfs_data）"
check_on MTD_UBI_BLOCK       "把 ubi_rootfs 卷导出成只读块设备 /dev/ubiblock0_1（root= 挂根必需，同源 Nwrt 实证）"
check_on SQUASHFS            "rootfstype=squashfs 的解压器"

# 只校验「配置开关打开」不够：解析器要被真的编进去，且设备树 partitions 的 compatible
# 必须与解析器 of_match_table 里的字符串逐字一致。这四处（源文件 / Kconfig / Makefile /
# DTS compatible）缺任一处，结果都是「认得出整片 NAND、不建任何分区」。
# 与 scripts/patch-vendor-tree.sh 的登记内容一一对应。
echo "== SMEM 分区解析器四处一致（源文件 / Kconfig / Makefile / DTS compatible） =="
KTREE_P=""
for d in "$TREE"/qca/src/linux-*; do
	[ -d "$d/drivers/mtd/parsers" ] || continue
	KTREE_P="$d"
	break
done
if [ -z "$KTREE_P" ]; then
	printf '  [FAIL] 找不到内核树的 drivers/mtd/parsers\n'
	FAIL=1
else
	PDIR="$KTREE_P/drivers/mtd/parsers"
	DTSI_P="$KTREE_P/arch/arm64/boot/dts/qcom/ipq6000-xiaomi.dtsi"
	if [ -f "$PDIR/qcom_smem_part.c" ]; then
		printf '  [OK]   %s\n' "${PDIR#"$TREE"/}/qcom_smem_part.c"
	else
		printf '  [FAIL] 缺 drivers/mtd/parsers/qcom_smem_part.c（overlay 未铺进去？）\n'
		FAIL=1
	fi
	if grep -qE "^config[[:space:]]+MTD_QCOM_SMEM_PARTS([[:space:]]|$)" "$PDIR/Kconfig" 2>/dev/null; then
		printf '  [OK]   parsers/Kconfig 已定义 CONFIG_MTD_QCOM_SMEM_PARTS\n'
	else
		printf '  [FAIL] parsers/Kconfig 未定义 CONFIG_MTD_QCOM_SMEM_PARTS（跑 scripts/patch-vendor-tree.sh）\n'
		FAIL=1
	fi
	if grep -q "MTD_QCOM_SMEM_PARTS" "$PDIR/Makefile" 2>/dev/null; then
		printf '  [OK]   parsers/Makefile 已登记 qcom_smem_part.o\n'
	else
		printf '  [FAIL] parsers/Makefile 未登记 qcom_smem_part.o（跑 scripts/patch-vendor-tree.sh）\n'
		FAIL=1
	fi
	# compatible 逐字比对：解析器 of_match_table 里那个字符串 vs DTS partitions 节点里那个
	COMPAT_DRV="$(grep -oE 'compatible[[:space:]]*=[[:space:]]*"[^"]+"' "$PDIR/qcom_smem_part.c" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
	COMPAT_DTS="$(awk '
		/partitions[[:space:]]*\{/ { inpart = 1; next }
		inpart && /compatible[[:space:]]*=/ {
			if (match($0, /"[^"]+"/)) { print substr($0, RSTART + 1, RLENGTH - 2); exit }
		}
		inpart && /^[[:space:]]*\};/ { inpart = 0 }
	' "$DTSI_P" 2>/dev/null)"
	if [ -n "$COMPAT_DRV" ] && [ "$COMPAT_DRV" = "$COMPAT_DTS" ]; then
		printf '  [OK]   DTS partitions compatible = "%s" 与解析器 of_match_table 一致\n' "$COMPAT_DTS"
	elif [ -n "$COMPAT_DRV" ]; then
		printf '  [FAIL] DTS partitions compatible = "%s"，解析器只认 "%s" —— 匹配不上就是 0 分区\n' "$COMPAT_DTS" "$COMPAT_DRV"
		FAIL=1
	else
		printf '  [FAIL] 取不到解析器 of_match_table（%s）或 DTS partitions compatible（%s）\n' "$COMPAT_DRV" "$COMPAT_DTS"
		FAIL=1
	fi
fi

echo "== 设备树登记 =="
MK=""
for d in "$TREE"/qca/src/linux-*; do
	[ -f "$d/arch/arm/boot/dts/Makefile" ] || continue
	MK="$d/arch/arm/boot/dts/Makefile"
	KTREE="$d"
	break
done
if [ -z "$MK" ]; then
	printf '  [FAIL] 找不到内核树的 arch/arm/boot/dts/Makefile\n'
	FAIL=1
else
	# AX5 条目：带续行符（在列表中间）或不带（收窄后它是列表末项）都算已登记。
	if grep -qE "^[[:space:]]*ipq6018-ax5\.dtb[[:space:]]*(\\\\[[:space:]]*)?$" "$MK"; then
		printf '  [OK]   %s 已登记 ipq6018-ax5.dtb\n' "${MK#"$TREE"/}"
	else
		printf '  [FAIL] %s 未登记 ipq6018-ax5.dtb（跑 scripts/patch-vendor-tree.sh）\n' "${MK#"$TREE"/}"
		FAIL=1
	fi
	# QCOM 列表必须已收窄：32 位 KERNELNAME 含 dtbs，内核会把该列表**全量**编译；
	# ipq8074-hk10.c2.dtb 等把 qcn9000 预留区 label 包在 `#if !defined(__IPQ_MEM_PROFILE_256_MB__)`
	# 里，内存档落定 256 后 label 不落地 -> dtc fatal -> target/linux/install Error 2。
	# 详见 docs/troubleshooting.md 第 33 节。
	if grep -q "ipq8074" "$MK"; then
		printf '  [FAIL] %s 的 QCOM 列表未收窄（仍含 ipq8074 条目）：256 内存档下全量 dtbs 必 fatal（跑 scripts/patch-vendor-tree.sh）\n' "${MK#"$TREE"/}"
		FAIL=1
	else
		printf '  [OK]   %s 的 QCOM 列表已收窄（无 ipq8074 条目）\n' "${MK#"$TREE"/}"
	fi
	for f in \
		"arch/arm/boot/dts/ipq6018-ax5.dts" \
		"arch/arm64/boot/dts/qcom/ipq6018-ax5.dts" \
		"arch/arm64/boot/dts/qcom/ipq6000-xiaomi.dtsi" ; do
		if [ -f "$KTREE/$f" ]; then
			printf '  [OK]   %s\n' "$f"
		else
			printf '  [FAIL] 缺 %s（overlay 未铺进去？）\n' "$f"
			FAIL=1
		fi
	done
	# 有线 DP 拓扑断言（2026-12-15 真机日志实证）：
	# 对外是 dp2..dp5（dp1 是 ess-switch 的 CPU 口，不实例化），PHY 由 qca-ssdk 统一
	# 管理，dp 节点只写 qcom,phy-mdio-addr + qcom,link-poll，**禁止 phy-handle**——
	# 写了 nss-dp 就走 phylib 去 mdio 找 phy 设备，而内置 PHY 不注册成 mdio 设备，
	# 启动必报 "libphy: PHY 90000.mdio:0N not found" + "probe ... failed -14"。
	BOARD_DTS="$KTREE/arch/arm64/boot/dts/qcom/ipq6018-ax5.dts"
	if [ -f "$BOARD_DTS" ]; then
		# 1) 必须有 dp2..dp5 四个对外口，且不实例化 dp1
		for dpn in dp2 dp3 dp4 dp5; do
			if grep -qE "^[[:space:]]*${dpn}[[:space:]]*\{" "$BOARD_DTS"; then
				printf '  [OK]   对外口节点 %s 存在
' "$dpn"
			else
				printf '  [FAIL] 缺对外口节点 %s（基线只有交换 CPU 口 dp1，对外应是 dp2..dp5）
' "$dpn"
				FAIL=1
			fi
		done
		if grep -qE "^[[:space:]]*dp1[[:space:]]*\{" "$BOARD_DTS"; then
			printf '  [FAIL] 不应实例化 dp1（它是 ess-switch 的 CPU 口）
'
			FAIL=1
		fi
		# 2) 禁止 phy-handle（只在真正的属性行上判，注释里的不算）
		if grep -qE "^[[:space:]]*phy-handle[[:space:]]*=" "$BOARD_DTS"; then
			printf '  [FAIL] dp 节点含 phy-handle：内置 PHY 不走 phylib，会报 PHY not found / -14
'
			FAIL=1
		else
			printf '  [OK]   无 phy-handle（PHY 由 qca-ssdk 管理）
'
		fi
		# 3) mdio 下 PHY 必须平铺 ethernet-phy@0..@4，不能嵌套 package
		if grep -qE "ethernet-phy-package" "$BOARD_DTS"; then
			printf '  [FAIL] mdio 下用了 ethernet-phy-package 嵌套，应为平铺 ethernet-phy@0..@4
'
			FAIL=1
		else
			printf '  [OK]   mdio PHY 平铺（无 ethernet-phy-package）
'
		fi
	fi
	# bootargs 断言（真机日志：解析器没编进去时无任何分区，ubi.mtd=1 报 -19、
	# ubi.mtd=rootfs 报 -2）。解析器打开后 UBI 分区名是标准 rootfs，attach 用 ubi.mtd=rootfs；
	# 挂根走 ubiblock：root=/dev/ubiblock0_1（vol_id=1，卷名 ubi_rootfs），以同源 Nwrt
	# 实机可启动的内核配置为准，且需 CONFIG_MTD_UBI_BLOCK=y（上面已硬校验）。
	# 只匹配真正的主 bootargs 属性赋值，注释里出现 ubiblock0_1 不算数，避免误报。
	BOOTARGS_DTS="$KTREE/arch/arm64/boot/dts/qcom/ipq6018-ax5.dts"
	if [ -f "$BOOTARGS_DTS" ]; then
		# 挂根（2026-12-15 第九次真机实证，推翻前一日 ubiblock 结论）：本机内核自带
		# root=mtd:ubi_rootfs 挂根支持，UBI attach 名为 rootfs 的 MTD 分区后直接按卷名
		# ubi_rootfs 挂 squashfs，日志 "VFS: Mounted root ... on device 31:22"。
		# 必须有 ubi.mtd=rootfs（attach）+ root=mtd:ubi_rootfs（按卷名挂根）。
		# 只匹配真正的属性赋值，不匹配注释。
		if ! grep -qE 'bootargs[[:space:]]*=[[:space:]]*"[^"]*root=mtd:ubi_rootfs([[:space:]"]|$)' "$BOOTARGS_DTS"; then
			printf '  [FAIL] bootargs 缺 root=mtd:ubi_rootfs（真机实证的按卷名挂根）\n'
			FAIL=1
		elif ! grep -qE 'bootargs[[:space:]]*=[[:space:]]*"[^"]*ubi\.mtd=rootfs' "$BOOTARGS_DTS"; then
			printf '  [FAIL] bootargs 缺 ubi.mtd=rootfs，内核将无法 attach UBI 分区\n'
			FAIL=1
		else
			printf '  [OK]   bootargs：ubi.mtd=rootfs + root=mtd:ubi_rootfs（真机实证挂根）\n'
		fi
	fi
	if [ -f "$KTREE/arch/arm/boot/Image" ] || [ -f "$KTREE/arch/arm/boot/zImage" ]; then
		if [ -f "$KTREE/arch/arm/boot/dts/ipq6018-ax5.dtb" ]; then
			printf '  [OK]   arch/arm/boot/dts/ipq6018-ax5.dtb 已编出\n'
		else
			printf '  [FAIL] 内核已编到 arch/arm/boot/，但没有 ipq6018-ax5.dtb\n'
			FAIL=1
		fi
	fi
fi

echo "== FIT 配置节点名（U-Boot 挑 configuration 用） =="
FITSRC=""
for f in "$TREE"/build_dir/target-*/linux-ipq60xx_${SUBTARGET}/fit-*-nand.itb; do
	[ -f "$f" ] || continue
	FITSRC="$f"
	break
done
if [ -z "$FITSRC" ]; then
	for f in "$TREE"/build_dir/target-*/linux-ipq60xx_${SUBTARGET}/fit-*-nand.its; do
		[ -f "$f" ] || continue
		FITSRC="$f"
		break
	done
fi
if [ -z "$FITSRC" ]; then
	printf '  [skip] 未找到 fit-*-nand.itb/.its（镜像配方可能还没跑到）\n'
elif grep -qa 'config@cp03-c1' "$FITSRC"; then
	printf '  [OK]   %s 含 config@cp03-c1\n' "${FITSRC#"$TREE"/}"
else
	printf '  [FAIL] %s 不含 config@cp03-c1（overlay/scripts/mkits.sh 的 -c 没生效？）\n' "${FITSRC#"$TREE"/}"
	FAIL=1
fi

if [ "$FAIL" -ne 0 ]; then
	die "校验未通过（见上面的 [FAIL]）"
fi
log "校验通过"
