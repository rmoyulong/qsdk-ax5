#!/usr/bin/env bash
# build.sh —— 驱动 QSDK 构建流程
#
# 流程：feeds update/install -> 合并配置 -> make download -> make
#
# 用法：
#   ./scripts/build.sh --tree ../qsdk --stage 1
#   ./scripts/build.sh --tree ../qsdk --config ./configs/diffconfig-stage2
#   ./scripts/build.sh --tree ../qsdk --stage 1 --jobs 8
set -euo pipefail

TREE=""
STAGE=""
CONFIG_FILE=""
JOBS="$(nproc 2>/dev/null || echo 4)"
DO_DOWNLOAD="1"

log() { printf '[build] %s\n' "$*" >&2; }
die() { printf '[build][ERROR] %s\n' "$*" >&2; exit 1; }

# merge_config_fragment <base.config> <fragment.config>（原地更新 base.config）
#
# 语义等价于 OpenWrt merge_config.sh 的 `-m` 模式：
#   逐项用 fragment 覆盖同名符号、保留 base 的其余符号、追加 fragment 中 base 没有的新符号；
#   `CONFIG_X=y` 与 `# CONFIG_X is not set` 视为同一符号，互相覆盖；
#   符号名允许连字符（如 CONFIG_PACKAGE_luci-app-firewall），字符类必须含 -。
#
# 为什么自带实现、而不调用树内脚本：
#   QSDK 12（及部分 OpenWrt 19.07 派生树）里根本没有 merge_config.sh：
#   实测 everything411/qsdk 的 ipq60xx 分支，scripts/merge_config.sh 返回 404，
#   scripts/ 下只有 config、config/、diffconfig.sh、kconfig.pl 等。
#   而且不同派生树里该脚本的位置与输出语义并不统一（有的原地写回 .config，
#   有的写 stdout），写死路径、或假定输出位置，都会在配置阶段出错
#   （exit 127，或把 .config 覆盖成空文件）。故统一用下面的 awk 实现，
#   结果可预期、跨基线一致。
merge_config_fragment() {
	local base="$1" frag="$2"
	awk '
		function keyof(s,   t) {
			if (s ~ /^CONFIG_[A-Za-z0-9_-]+=/) { sub(/=.*$/, "", s); return s }
			if (s ~ /^#[[:space:]]*CONFIG_[A-Za-z0-9_-]+[[:space:]]+is not set[[:space:]]*$/) {
				t = s
				sub(/^#[[:space:]]*/, "", t)
				sub(/[[:space:]]+is not set[[:space:]]*$/, "", t)
				return t
			}
			return ""
		}
		FNR == NR {
			k = keyof($0)
			if (k != "") {
				frag[k] = $0
				if (!(k in seen)) { order[++n] = k; seen[k] = 1 }
			}
			next
		}
		{
			k = keyof($0)
			if (k != "" && (k in frag)) {
				if (!(k in done)) { print frag[k]; done[k] = 1 }
			} else {
				print $0
			}
		}
		END {
			for (i = 1; i <= n; i++) { k = order[i]; if (!(k in done)) { print frag[k]; done[k] = 1 } }
		}
	' "$frag" "$base" > "${base}.merged"
	mv -f "${base}.merged" "$base"
}

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SELF_DIR/.." && pwd)"

usage() {
	cat >&2 <<'EOF'
用法: build.sh --tree <源码树> [选项]
  --tree DIR      基线源码树（必填）
  --stage N       阶段编号（1..4），自动选用 configs/diffconfig-stageN（若存在）
  --config FILE   指定配置文件（优先于 --stage）
  --jobs N        并行任务数（默认 nproc）
  --no-download   跳过 make download
  -h, --help      显示本帮助
EOF
	exit 0
}

while [ $# -gt 0 ]; do
	case "$1" in
		--tree)        TREE="$2"; shift 2 ;;
		--stage)       STAGE="$2"; shift 2 ;;
		--config)      CONFIG_FILE="$2"; shift 2 ;;
		--jobs)        JOBS="$2"; shift 2 ;;
		--no-download) DO_DOWNLOAD="0"; shift ;;
		-h|--help)     usage ;;
		*) die "未知参数：$1（-h 查看用法）" ;;
	esac
done

[ -n "$TREE" ] || die "必须用 --tree 指定源码树"
[ -d "$TREE" ] || die "源码树不存在：$TREE"
[ -x "$TREE/scripts/feeds" ] || die "$TREE 不像 OpenWrt/QSDK 树（缺 scripts/feeds）"

# 在耗时构建前验证预编译无线栈；CI 与本地使用同一个门禁，避免行为分叉。
WIFI_PKG="$TREE/package/network/services/nwrt-wifi/files/rootfs.tgz"
if [ -f "$WIFI_PKG" ]; then
	bash "$REPO_ROOT/scripts/verify-wifi-stack.sh" --package "$WIFI_PKG"
elif [ "${STAGE:-}" = "2" ]; then
	die "阶段二缺少 $WIFI_PKG；请先运行 scripts/apply-overlays.sh"
fi

# 若给了 --stage 且没显式给 --config，尝试自动挑配置
if [ -z "$CONFIG_FILE" ] && [ -n "$STAGE" ]; then
	for cand in "diffconfig-stage${STAGE}" "defconfig-stage${STAGE}"; do
		if [ -f "$REPO_ROOT/configs/$cand" ]; then
			CONFIG_FILE="$REPO_ROOT/configs/$cand"
			break
		fi
	done
	if [ -z "$CONFIG_FILE" ]; then
		log "警告：未找到 configs/*-stage${STAGE}，将走 make defconfig 默认配置"
		log "（阶段一/二建议先导出 diffconfig 再构建，见 configs/README.md）"
	fi
fi

cd "$TREE"

# 兜底：overlay 里的 scripts/mkits.sh 会被 include/image.mk 以路径直接执行（不走解释器
# 回退），若因权限位丢失而没补上，会在镜像阶段最后一步报 Permission denied / Error 126。
# 正常路径由 apply-overlays.sh 铺入时补位，这里对「手工跳步只跑 build.sh」再兜一次。
if [ -f scripts/mkits.sh ] && [ ! -x scripts/mkits.sh ]; then
	chmod +x scripts/mkits.sh
	log "兜底补执行位：scripts/mkits.sh"
fi

log "step 1/4: feeds update"
./scripts/feeds update -a

log "step 2/4: feeds install"
./scripts/feeds install -a

log "step 3/4: 配置 .config"

# 说明：差量合并由 build.sh 自带的 merge_config_fragment 完成（见函数注释），
# 不调用树的 scripts/merge_config.sh —— QSDK 12 并没有该脚本，且不同派生树里
# 它的位置与输出语义不统一，统一用内置实现可保证行为一致。

# 1) 目标种子：QSDK 的 ipq60xx 目标下有 generic 与 ipq60xx_32 两个子目标，
#    generic/config-default 是 64 位（CONFIG_64BIT=y / CONFIG_ARM64=y）。
#    基线树 everything411/qsdk@ipq60xx 仓库里就提交了一份 283 KB 的 .config，
#    其子目标即 generic；本仓各次构建都不该沿用它（架构不符），
#    红米 AX5（IPQ6000，cortex-a7）必须走 32 位 ipq60xx_32。
#
#    故这里不再区分 .config 是否为空、是否给了 --stage/--config：
#    一律先写入本仓种子再 make defconfig，避免「没传 --stage 时沿用基线 .config
#    而落到 generic」这一类难查的错。
SEED="$REPO_ROOT/configs/seed-targets.config"
if [ -f "$SEED" ]; then
	cp -f "$SEED" .config
	log "已写入目标种子：$(basename "$SEED")（ipq60xx_32）"
else
	log "警告：未见 configs/seed-targets.config，目标可能被默认成 64 位 generic"
fi

# 2) 先以种子/已有 .config 为底跑一次 defconfig，把目标与符号表展开。
#    用 if 包裹是因为 QSDK 存在三处 Kconfig 递归依赖（见下方校验前的说明），
#    defconfig 可能返回非 0 但仍照常写出 .config。
if ! make defconfig; then
	log "警告：首次 make defconfig 返回非 0（QSDK 已知 Kconfig 递归依赖告警），继续"
fi

# 3) 合并差量（仅 diffconfig 形态）。全量 defconfig 形态直接拷为 .config。
if [ -n "$CONFIG_FILE" ]; then
	[ -f "$CONFIG_FILE" ] || die "配置文件不存在：$CONFIG_FILE"
	case "$(basename "$CONFIG_FILE")" in
		diffconfig-*)
			log "以 defconfig 为底，合并差量：$CONFIG_FILE"
			FRAG_LINES="$(grep -cE '^CONFIG_[A-Za-z0-9_-]+=|^# CONFIG_[A-Za-z0-9_-]+ is not set' "$CONFIG_FILE" 2>/dev/null || echo 0)"
			cp -f "$CONFIG_FILE" "$TREE/tmp.diffconfig"
			if ! merge_config_fragment ".config" "$TREE/tmp.diffconfig"; then
				rm -f "$TREE/tmp.diffconfig" ".config.merged"
				die "合并差量失败：$CONFIG_FILE"
			fi
			rm -f "$TREE/tmp.diffconfig"
			log "差量已合并（$FRAG_LINES 项声明）"
			;;
		*)
			log "直接采用配置：$CONFIG_FILE"
			cp -f "$CONFIG_FILE" .config
			;;
	esac
else
	log "未指定差量配置，沿用 defconfig 默认（目标仍由种子锁定为 ipq60xx_32）"
fi

# 4) 收敛：再跑一次 make defconfig（= conf --defconfig=.config，保留已有取值并补足默认）。
#    不要用 `make olddefconfig`：QSDK 存在三处 Kconfig 递归依赖
#    （iptables/strongswan、qca-nss-ecm、qca-nss-drv-lite），会让它返回非 0
#    （日志里 "make -r olddefconfig: build failed"）而中止；
#    而 defconfig 会照常写出 .config（那句 "# configuration written to .config"）。
if ! make defconfig; then
	log "警告：make defconfig 返回非 0（QSDK 已知 Kconfig 递归依赖告警），继续校验 .config 完整性"
fi

# 5) 硬校验：子目标必须为 32 位 ipq60xx_32（符号与 OpenWrt 的 check_config 同源）。
#    校验不过就直接失败，避免把架构不符的固件刷进机器。
SUBTARGET="$(grep -oP 'CONFIG_TARGET_SUBTARGET="\K[^"]+' .config 2>/dev/null | head -1 || true)"
if [ "$SUBTARGET" = "ipq60xx_32" ]; then
	log "目标确认：ipq60xx_32（32 位，arm/cortex-a7）"
else
	die "目标错误：CONFIG_TARGET_SUBTARGET=\"${SUBTARGET:-<空>}\"，应为 ipq60xx_32；QSDK 空 defconfig 默认会选 64 位 generic，请确认 configs/seed-targets.config 已生效"
fi

# 6) 硬校验：阶段二的 NSS 提供者唯一性（ssdk/dp 内编，drv 用承载包 v17 配套预编译件）。
#    2026-12-17 真机确认：现编 ssdk / qca-nss-dp / NSS core 0 正常，但现编 qca-nss-drv 与
#    预编译 qca-wifi 的 wifili 消息 ABI 有版本代差（nss register id -1 -> HTC 长度不符 ->
#    DMA 崩溃）。故 drv 改由 nwrt-wifi 承载包随 rootfs.tgz 下发 v17 配套预编译件，
#    ssdk / dp 仍走内编。内编 drv 若被 select 回来，会与包内 qca-nss-drv.ko 写同一路径，
#    在 package/install 阶段触发 opkg check_data_file_clashes。defconfig 收敛后再核一遍。
case "$(basename "${CONFIG_FILE:-}")" in
	diffconfig-stage2)
		if ! grep -q '^CONFIG_PACKAGE_nwrt-wifi=y' .config; then
			die "阶段二必须选 CONFIG_PACKAGE_nwrt-wifi=y（无线栈承载包），请检查 configs/diffconfig-stage2"
		fi
		# ssdk / dp 必须由默认基线（ax5 = xmb505/ax5-32bit-wrt @ Redmi-AX5）内编提供。
		# 这两颗不参与 wifili 消息通道，真机已验证现编正常（EDMA ring / NSS core 0 OK）。
		for _sym in PACKAGE_kmod-qca-nss-dp PACKAGE_kmod-qca-ssdk-nohnat; do
			if ! grep -q "^CONFIG_${_sym}=y" .config; then
				die "阶段二必须选 ${_sym}=y：ssdk / qca-nss-dp 由默认基线树内自编提供（真机验证正常）。请检查 configs/diffconfig-stage2"
			fi
		done
		# drv 必须**关闭内编**：它改由 nwrt-wifi 承载包内的 v17 配套预编译 qca-nss-drv.ko
		# 提供，与 qca-wifi(g7682368) 的 wifili ABI 严格配套。内编 drv 与之 wifili ABI 不匹配。
		if ! grep -q '^# CONFIG_PACKAGE_kmod-qca-nss-drv is not set$' .config; then
			die "阶段二必须关闭 CONFIG_PACKAGE_kmod-qca-nss-drv（# ... is not set）：现编 drv 与预编译 qca-wifi 的 wifili ABI 不匹配（真机 nss register id -1）。drv 由 nwrt-wifi 承载包的 v17 配套预编译件提供。请检查 configs/diffconfig-stage2"
		fi
		# 存在性证据：承载包 rootfs.tgz 内必须确实带 v17 配套 qca-nss-drv.ko，
		# 否则关内编后 drv 缺位，umac/qca_ol/wifi_3_0 无法满足依赖。
		_drv_pkg="$REPO_ROOT/overlay/package/network/services/nwrt-wifi/files/rootfs.tgz"
		if [ ! -f "$_drv_pkg" ]; then
			die "承载包 ${_drv_pkg#"$REPO_ROOT/"} 不存在（承载包缺失）；已关闭内编 drv，包内必须带 v17 配套预编译 qca-nss-drv.ko。"
		fi
		# 注意：本脚本 set -o pipefail；不可用 `tar tzf ... | grep -q` —— grep -q 命中即退出
		# 会把 tar 打成 SIGPIPE（`tar: stdout: write error`, exit 2），pipefail 遂将整条判为失败、
		# 误报「包内缺件」。故整份收进变量后再匹配（与 apply-overlays.sh 同一写法，只用 here-string）。
		_drv_list="$(tar tzf "$_drv_pkg" 2>/dev/null || true)"
		if ! grep -q '^\./lib/modules/[^/]*/qca-nss-drv\.ko$' <<<"$_drv_list"; then
			die "承载包 ${_drv_pkg#"$REPO_ROOT/"} 内缺少 lib/modules/<ver>/qca-nss-drv.ko（v17 配套预编译件）；已关闭内编 drv，包内必须带这颗。"
		fi
		# 内核内存档与 kdump 四件套必须落在「主配置层」。原因：内核配置阶段
		# （include/kernel-defaults.mk 的 Kernel/Configure/Default）会把本 .config 里
		# 所有 CONFIG_KERNEL_* 去前缀追加到内核配置末尾，后行覆盖前行 —— 所以这四项
		# 只有写成 CONFIG_KERNEL_* 才真正生效；写在子目标 config-default 里会被无声压掉
		# （实测：IPQ_MEM_PROFILE 归 0、ARCH_IPQ256M 变 not set、KEXEC/CRASH_DUMP 变 y）。
		# 详见 docs/troubleshooting.md 第 32 节。
		if ! grep -q '^CONFIG_KERNEL_IPQ_MEM_PROFILE=256$' .config; then
			die "阶段二必须在主配置层落定 CONFIG_KERNEL_IPQ_MEM_PROFILE=256（内核配置阶段会用它覆盖子目标 config-default）。请检查 configs/diffconfig-stage2"
		fi
		if ! grep -q '^CONFIG_KERNEL_ARCH_IPQ256M=y$' .config; then
			die "阶段二必须在主配置层落定 CONFIG_KERNEL_ARCH_IPQ256M=y（同上，子目标层的取值会被覆盖）。请检查 configs/diffconfig-stage2"
		fi
		for _off in KEXEC CRASH_DUMP; do
			if ! grep -q "^# CONFIG_KERNEL_${_off} is not set$" .config; then
				die "阶段二必须在主配置层关闭 CONFIG_KERNEL_${_off}（# ... is not set）：CONFIG_KERNEL_CRASH_DUMP 默认 y 且 select KERNEL_KEXEC，被带开后会改 crashkernel 预留、挤占 2G/2G 恒等映射窗口。请检查 configs/diffconfig-stage2"
			fi
			done
		# 设备树列表必须已收窄：32 位构建的 KERNELNAME 含 dtbs（基线
		# target/linux/ipq60xx/Makefile：`KERNELNAME:=zImage Image dtbs`），内核会对
		# dts/Makefile 里 CONFIG_ARCH_QCOM 的列表**全量**编 dtb。基线 else 支列了
		# ipq5018/5332/6018/8074/9574 全部板卡，其中 ipq8074-hk10.c2.dtb 把 qcn9000
		# 预留区 label 包在 `#if !defined(__IPQ_MEM_PROFILE_256_MB__)` 里；内存档落定
		# 256 后这些 label 不落地 -> dtc "Reference to non-existent node or label
		# qcn9000_pcie0" -> dtbs FATAL -> target/linux/install Error 2 -> world 失败。
		# 详见 docs/troubleshooting.md 第 33 节。
		_dts_mk="$(find "$TREE/qca/src" -maxdepth 6 -path '*arch/arm/boot/dts/Makefile' -print -quit 2>/dev/null || true)"
		if [ -z "$_dts_mk" ] || [ ! -f "$_dts_mk" ]; then
			die "找不到内核树的 arch/arm/boot/dts/Makefile（基线结构变了？）"
		fi
		if grep -q "ipq8074" "$_dts_mk"; then
			die "内核设备树列表未收窄（仍含 ipq8074 条目）：32 位会全量编 dtbs，256 内存档下 ipq8074-hk10.c2.dtb 必然 dtc fatal。请先跑 scripts/patch-vendor-tree.sh。"
		fi
		log "阶段二设备树列表校验通过：QCOM 列表已收窄，全量 dtbs 不会编到 ipq8074 板"
		log "阶段二内存档校验通过：主配置层已落定 IPQ_MEM_PROFILE=256 / ARCH_IPQ256M=y，且已关闭 KEXEC/CRASH_DUMP"
		log "阶段二 NSS 提供者校验通过：ssdk / dp 内编，drv 使用承载包预编译件；运行时 WiFi 仍需真机验证"
		;;
esac

log "step 4/4: 编译（jobs=$JOBS）"
if [ "$DO_DOWNLOAD" = "1" ]; then
	log "先下载源码包：make download"
	make -j"$JOBS" download
fi
make -j"$JOBS" V=s

log "完成：构建结束"
log "下一步：./scripts/collect-artifacts.sh --tree $TREE"
