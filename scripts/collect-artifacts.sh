#!/usr/bin/env bash
# collect-artifacts.sh —— 收集构建产物并生成校验和
#
# 用法：
#   ./scripts/collect-artifacts.sh --tree ../qsdk --out ./out
set -euo pipefail

TREE=""
OUT="$PWD/out"
REPO="$PWD"
RUN_ID="${GITHUB_RUN_ID:-local}"
REL_SUBDIR="bin/targets/ipq60xx/ipq60xx_32"

log() { printf '[collect] %s\n' "$*" >&2; }
die() { printf '[collect][ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
	cat >&2 <<'EOF'
用法: collect-artifacts.sh --tree <源码树> [选项]
  --tree DIR   基线源码树（必填）
  --out DIR    产物输出目录（默认 ./out）
  --repo DIR   本仓目录（默认当前目录），用于记录提交与配置哈希
  -h, --help   显示本帮助
EOF
	exit 0
}

while [ $# -gt 0 ]; do
	case "$1" in
		--tree)   TREE="$2"; shift 2 ;;
		--out)    OUT="$2"; shift 2 ;;
		--repo)   REPO="$2"; shift 2 ;;
		-h|--help) usage ;;
		*) die "未知参数：$1（-h 查看用法）" ;;
	esac
done

[ -n "$TREE" ] || die "必须用 --tree 指定源码树"
[ -d "$TREE" ] || die "源码树不存在：$TREE"

SRC="$TREE/$REL_SUBDIR"
[ -d "$SRC" ] || die "产物目录不存在：$SRC（编译是否完成？）"

mkdir -p "$OUT"

# 需要收集的产物类型
PATTERNS=("*.ubi" "*.bin" "*.itb" "*uImage*" "*.manifest")
found=0
for pat in "${PATTERNS[@]}"; do
	# shellcheck disable=SC2086
	for f in "$SRC"/$pat; do
		[ -e "$f" ] || continue
		cp -f "$f" "$OUT/"
		found=$((found + 1))
	done
done

[ "$found" -gt 0 ] || die "在 $SRC 下没找到任何预期产物"

UBI_OUT="$(compgen -G "$OUT/*-squashfs-factory.ubi" | head -1 || true)"
[ -n "$UBI_OUT" ] || die "缺少 *-squashfs-factory.ubi，拒绝把不完整产物当作成功固件发布"

# ---- 产物级内核指纹校验（防「rootfs 换了、kernel 没换」的混合固件）----
# 背景：2026-12-18 真机实证——新 ubi(hash 变了)、FDT hash 也是新的，但 kernel FIT sha1
# 仍是 8/20 那颗旧内核 5d766bca…（0K highmem），刷机照旧 NSS dma_map_page panic。
# ubi 整体 hash 会因 BUILD-INFO/时间戳变化而变，不能证明内核换过；必须直接校验 kernel。
# 详见 docs/troubleshooting.md 第 31/35 节。
KERNEL_INFO="$OUT/KERNEL-FIT-INFO.json"
FIT_OUT="$(compgen -G "$OUT/*-ipq6018-ax5-fit-uImage.itb" | grep -v initramfs | head -1 || true)"
VERIFY_ARGS=(--ubi "$UBI_OUT" --json-out "$KERNEL_INFO")
# 只有本次确实编出了同源的 fit-uImage.itb 才做同源比对；缺省也至少跑黑名单。
[ -n "$FIT_OUT" ] && VERIFY_ARGS+=(--fit "$FIT_OUT")
bash "$REPO/scripts/verify-firmware-kernel.sh" "${VERIFY_ARGS[@]}" \
	|| die "产物内核指纹校验失败：拒绝发布混合/旧内核固件（见上面 [FAIL] 原因）"

# 构建溯源信息：用于区分同名 stage 产物，避免下载错构建后仍无法判断。
command -v python3 >/dev/null 2>&1 || die "生成 BUILD-INFO.json 需要 python3"
python3 - "$TREE" "$REPO" "$OUT" "$RUN_ID" <<'PY'
import datetime, hashlib, json, pathlib, subprocess, sys
tree, repo, out = map(pathlib.Path, sys.argv[1:4])
def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()
def git(*args):
    p = subprocess.run(['git', '-C', str(repo), *args], capture_output=True, text=True)
    return p.stdout.strip() if p.returncode == 0 else None
configs = {str(p.relative_to(repo)): sha(p) for p in sorted((repo / 'configs').glob('*')) if p.is_file()}
kf_path = out / 'KERNEL-FIT-INFO.json'
kernel_fit = json.loads(kf_path.read_text(encoding='utf-8')) if kf_path.is_file() else None
info = {
    'schema': 2,
    'run_id': sys.argv[4],
    'repo_commit': git('rev-parse', 'HEAD'),
    'repo_dirty': bool(git('status', '--porcelain')),
    'base_commit': git('-C', str(tree), 'rev-parse', 'HEAD'),
    'collected_at_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'configs_sha256': configs,
    'kernel_config_sha256': sha(tree / '.config') if (tree / '.config').is_file() else None,
    # 产物内核指纹：U-Boot 引导时打印的那个 FIT kernel@1 sha1。
    # 换ubi不代表换内核——这是唯一能证明「这次真换了内核」的字段。
    'kernel_fit': {
        'ubi_kernel_sha1': kernel_fit.get('ubi_kernel_sha1') if kernel_fit else None,
        'fit_kernel_sha1': kernel_fit.get('fit_kernel_sha1') if kernel_fit else None,
        'same_source': kernel_fit.get('same_source') if kernel_fit else None,
        'note': 'U-Boot 串口 Hash value 应与 ubi_kernel_sha1 一致；与坏内核 5d766bca… 相同即为旧内核',
    },
    'validation': 'build+static+kernel-fingerprint; wifi-runtime-not-verified',
}
(out / 'BUILD-INFO.json').write_text(json.dumps(info, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
PY

# 生成校验和（优先 sha256sum）
(
	cd "$OUT"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum ./*.ubi ./*.bin ./*.itb ./BUILD-INFO.json ./KERNEL-FIT-INFO.json 2>/dev/null > SHA256SUMS || true
	else
		shasum -a 256 ./*.ubi ./*.bin ./*.itb ./BUILD-INFO.json ./KERNEL-FIT-INFO.json 2>/dev/null > SHA256SUMS || true
	fi
)

log "已收集 $found 个产物到 $OUT"
log "清单如下："
if command -v sha256sum >/dev/null 2>&1 && [ -f "$OUT/SHA256SUMS" ]; then
	sed 's/^/  /' "$OUT/SHA256SUMS" >&2
fi

log "刷写提示："
log "  - *-squashfs-factory.ubi  -> 不死 U-Boot 网页（192.168.1.1）首次刷入 / 救砖"
log "  - *-sysupgrade.bin        -> LuCI 系统升级页日常升级"
