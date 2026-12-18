#!/usr/bin/env bash
# verify-wifi-stack.sh —— 在昂贵构建前/最终 package install 后校验预编译无线栈。
# 不只校验 tar 哈希：还检查 ELF 架构、vermagic、依赖闭包、固件非空和模块路径冲突。
set -euo pipefail

PKG=""
MODULES_DIR=""
EXPECTED_VERMAGIC="5.4.213 SMP preempt mod_unload ARMv7 p2v8"
WANT_SHA256="9d53806733e1b8cf7f8abd86cf8deb8330c136b5a549bc29b391985d3032e894"
log() { printf '[verify-wifi-stack] %s\n' "$*" >&2; }
die() { printf '[verify-wifi-stack][ERROR] %s\n' "$*" >&2; exit 1; }
usage() {
	cat >&2 <<'EOF'
用法: verify-wifi-stack.sh --package FILE [--modules-dir DIR] [--vermagic STRING]
  --package FILE      nwrt-wifi/files/rootfs.tgz
  --modules-dir DIR   构建完成后的 lib/modules/<version> 目录（可选）
  --vermagic STRING   期望 vermagic（默认 AX5 当前值）
  -h, --help          显示本帮助
EOF
	exit 0
}
while [ $# -gt 0 ]; do
	case "$1" in
		--package) PKG="$2"; shift 2 ;;
		--modules-dir) MODULES_DIR="$2"; shift 2 ;;
		--vermagic) EXPECTED_VERMAGIC="$2"; shift 2 ;;
		-h|--help) usage ;;
		*) die "未知参数：$1" ;;
	esac
done
[ -n "$PKG" ] || die "必须指定 --package"
[ -f "$PKG" ] || die "包不存在：$PKG"
command -v readelf >/dev/null 2>&1 || die "缺少 readelf（binutils）"
command -v tar >/dev/null 2>&1 || die "缺少 tar"
got="$(sha256sum "$PKG" | awk '{print $1}')"
[ "$got" = "$WANT_SHA256" ] || die "rootfs.tgz 哈希不匹配：期望 $WANT_SHA256，实际 $got"
log "[OK] rootfs.tgz SHA256"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tar -xzf "$PKG" -C "$TMP"
MODDIR="$TMP/lib/modules/5.4.213"
[ -d "$MODDIR" ] || die "包内缺少 lib/modules/5.4.213"

# tar 中重复路径会让安装结果取决于解包顺序，必须在构建前拦下。
dups="$(tar -tzf "$PKG" | sort | uniq -d)"
[ -z "$dups" ] || die "rootfs.tgz 含重复路径：$(echo "$dups" | tr '\n' ' ')"
log "[OK] tar 无重复路径"

required=(qca_ol.ko qdf.ko umac.ko wifi_3_0.ko qca-nss-drv.ko)
for name in "${required[@]}"; do
	f="$MODDIR/$name"
	[ -s "$f" ] || die "缺少或为空：$name"
	machine="$(readelf -h "$f" | awk -F: '/Machine:/ {gsub(/^[ \t]+/, "", $2); print $2}')"
	[ "$machine" = "ARM" ] || die "$name 不是 ARM ELF（实际：$machine）"
	info="$(readelf -p .modinfo "$f" 2>/dev/null || true)"
	vermagic="$(awk -F= '/^[[:space:]]*\[[[:space:]]*[0-9a-f]+\][[:space:]]*vermagic=/ {sub(/^[^=]*=/, ""); gsub(/[[:space:]]+$/, ""); print; exit}' <<<"$info")"
	[ "$vermagic" = "$EXPECTED_VERMAGIC" ] || die "$name vermagic 不匹配：期望 '$EXPECTED_VERMAGIC'，实际 '$vermagic'"
	log "[OK] $name: ARM / $vermagic"
done

# 依赖闭包：包内模块和最终目录中的模块合起来必须能满足 depends=。
declare -A available=()
shopt -s nullglob
for f in "$MODDIR"/*.ko ${MODULES_DIR:+"$MODULES_DIR"/*.ko}; do
	[ -f "$f" ] || continue
	available["$(basename "$f" .ko)"]=1
done
for f in "$MODDIR"/*.ko; do
	deps="$(readelf -p .modinfo "$f" 2>/dev/null | sed -n 's/.*depends=\([^]]*\)].*/\1/p' | head -1)"
	IFS=',' read -r -a dep_array <<<"${deps:-}"
	for dep in "${dep_array[@]}"; do
		[ -n "$dep" ] || continue
		[ -n "${available[$dep]:-}" ] || die "$(basename "$f") 依赖 $dep，但包内/最终模块目录均不存在"
	done
done
log "[OK] 模块依赖闭包"

for rel in \
	lib/firmware/IPQ6018/q6_fw.mdt \
	lib/firmware/IPQ6018/caldata.bin \
	lib/firmware/qca-nss0.bin \
	lib/firmware/qca-nss0-retail.bin; do
	[ -s "$TMP/$rel" ] || die "缺少或为空：$rel"
done
log "[OK] 无线/NSS 固件非空"

if [ -n "$MODULES_DIR" ]; then
	[ -d "$MODULES_DIR" ] || die "最终模块目录不存在：$MODULES_DIR"

	# 核心模块必须真的进了最终 rootfs，且仍是可被当前内核 insmod 的 ARM/同 vermagic 件。
	# 这里绝不能用 cmp 逐字节比较承载包与最终件：构建期 rstrip/sstrip 会改写 .ko
	# （符号表/段头），合法的最终件与原始 tgz 字节本就不同；ath_pktlog.ko 这类模块
	# 会被误判为“被覆盖”。真正要防的是核心模块被换成不兼容版本，用 ARM + vermagic 判断。
	for name in "${required[@]}"; do
		f="$MODULES_DIR/$name"
		[ -s "$f" ] || die "最终镜像缺少核心模块：$name"
		machine="$(readelf -h "$f" | awk -F: '/Machine:/ {gsub(/^[ \t]+/, "", $2); print $2}')"
		[ "$machine" = "ARM" ] || die "最终镜像 $name 不是 ARM ELF（实际：$machine）"
		info="$(readelf -p .modinfo "$f" 2>/dev/null || true)"
		vermagic="$(awk -F= '/^[[:space:]]*\[[[:space:]]*[0-9a-f]+\][[:space:]]*vermagic=/ {sub(/^[^=]*=/, ""); gsub(/[[:space:]]+$/, ""); print; exit}' <<<"$info")"
		[ "$vermagic" = "$EXPECTED_VERMAGIC" ] \
			|| die "最终镜像 $name vermagic 不匹配：期望 '$EXPECTED_VERMAGIC'，实际 '$vermagic'（可能被不兼容模块覆盖）"
		log "[OK] 最终模块可加载：$name (ARM / $vermagic)"
	done
fi
log "无线栈校验通过"
