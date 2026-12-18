#!/usr/bin/env bash
# patch-kernel-config-stage.sh —— 在内核配置阶段注入 NEW 符号落定与 256MB 内存档校验。
#
# 关键修复：旧版只检查标记是否存在。源码树如果已经注入过旧块，更新本仓后脚本会
# 直接退出，新加入的 force-kernel-memory-config.sh 调用永远不会补进去。本版用带版本
# 的标记管理整段内容；发现旧块时先移除旧块，再插入当前块，因此支持原地升级且保持幂等。
set -euo pipefail

TREE=""
DRY_RUN="0"
log() { printf '[patch-kernel-config-stage] %s\n' "$*" >&2; }
die() { printf '[patch-kernel-config-stage][ERROR] %s\n' "$*" >&2; exit 1; }
usage() {
	cat >&2 <<'EOF'
用法: patch-kernel-config-stage.sh --tree <源码树> [--dry-run]
  定点升级/插入 Kernel/Configure/Default 配置块；旧块会被替换，不会重复插入。
  --tree DIR    基线源码树（必填）
  --dry-run     只显示将发生的变化，不改文件
  -h, --help    显示本帮助
EOF
	exit 0
}
while [ $# -gt 0 ]; do
	case "$1" in
		--tree) TREE="$2"; shift 2 ;;
		--dry-run) DRY_RUN="1"; shift ;;
		-h|--help) usage ;;
		*) die "未知参数：$1（-h 查看用法）" ;;
	esac
done
[ -n "$TREE" ] || die "必须用 --tree 指定源码树"
[ -d "$TREE" ] || die "源码树不存在：$TREE"
TREE="$(cd "$TREE" && pwd)"
TARGET="$TREE/include/kernel-defaults.mk"
[ -f "$TARGET" ] || die "缺少 $TARGET —— 这不像 OpenWrt/QSDK 树"

ANCHOR='mkhash md5 > $(LINUX_DIR)/.vermagic'
MARK='[qsdk-ax5] 内核 NEW 符号自动落定'
VERSIONED_MARK="$MARK v2"
ANCHOR_COUNT="$(grep -cF "$ANCHOR" "$TARGET" || true)"
if [ "$ANCHOR_COUNT" -ne 1 ]; then
	die "锚点必须恰好出现 1 次，实际 $ANCHOR_COUNT 次：$ANCHOR"
fi

# 当前块已经存在时仍执行一次结构校验，防止人工改坏后被静默放行。
if grep -qF "$VERSIONED_MARK" "$TARGET"; then
	for expected in \
		'@$(KERNEL_MAKE) olddefconfig' \
		'@bash $(SCRIPT_DIR)/force-kernel-memory-config.sh --kernel-dir "$(LINUX_DIR)" --subtarget "$(SUBTARGET)" --arch arm'; do
		[ "$(grep -cF "$expected" "$TARGET" || true)" -eq 1 ] \
			|| die "v2 标记存在，但关键命令缺失或重复：$expected"
	done
	log "v2 配置块已存在且完整，无需修改"
	exit 0
fi

INS="$(mktemp)"
OUT="$(mktemp)"
trap 'rm -f "$INS" "$OUT"' EXIT
{
	printf '\t# %s（由 scripts/patch-kernel-config-stage.sh 管理，请勿手改）\n' "$VERSIONED_MARK"
	printf '\t@echo "[qsdk-ax5] 内核配置：自动落定未定义（NEW）符号"\n'
	printf '\t@$(KERNEL_MAKE) olddefconfig\n'
	printf '\t@bash $(SCRIPT_DIR)/force-kernel-memory-config.sh --kernel-dir "$(LINUX_DIR)" --subtarget "$(SUBTARGET)" --arch arm\n'
} > "$INS"

# 移除所有旧版本管理块。旧块从旧标记开始，到 vermagic 锚点前结束；锚点本身保留。
# 同时拒绝同一文件出现多个块起点，避免误删其它规则。
OLD_MARKS="$(grep -cF "$MARK" "$TARGET" || true)"
if [ "$OLD_MARKS" -gt 1 ]; then
	die "发现 $OLD_MARKS 个旧配置块起点，无法安全自动升级，请清理 include/kernel-defaults.mk"
fi
awk -v insfile="$INS" -v mark="$MARK" -v anchor="$ANCHOR" '
	BEGIN {
		while ((getline line < insfile) > 0) ins = ins line "\n"
		close(insfile)
		skip = 0
		inserted = 0
	}
	index($0, mark) > 0 && $0 ~ /^[[:space:]]*#/ { skip = 1; next }
	skip && index($0, anchor) == 0 { next }
	skip && index($0, anchor) > 0 { skip = 0 }
	!inserted && index($0, anchor) > 0 { printf "%s", ins; inserted = 1 }
	{ print }
	END { if (!inserted) exit 3 }
' "$TARGET" > "$OUT" || die "升级插入失败"

if [ "$DRY_RUN" = "1" ]; then
	log "dry-run：将用 v2 块替换旧块（如有），并插入到 vermagic 锚点前"
	sed 's/^/    | /' "$INS" >&2
	exit 0
fi
# 保留原文件权限；用 cat 写回而不是 mv，避免覆盖外部内核树中的文件元数据。
cat "$OUT" > "$TARGET"
for expected in \
	"$VERSIONED_MARK" \
	'@$(KERNEL_MAKE) olddefconfig' \
	'@bash $(SCRIPT_DIR)/force-kernel-memory-config.sh --kernel-dir "$(LINUX_DIR)" --subtarget "$(SUBTARGET)" --arch arm'; do
	[ "$(grep -cF "$expected" "$TARGET" || true)" -eq 1 ] \
		|| die "写入后自检失败：$expected"
done
log "已升级/插入 v2 配置块：${TARGET#"$TREE"/}"
