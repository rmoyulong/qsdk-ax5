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
compgen -G "$OUT/*-squashfs-factory.ubi" >/dev/null \
	|| die "缺少 *-squashfs-factory.ubi，拒绝把不完整产物当作成功固件发布"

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
info = {
    'schema': 1,
    'run_id': sys.argv[4],
    'repo_commit': git('rev-parse', 'HEAD'),
    'repo_dirty': bool(git('status', '--porcelain')),
    'base_commit': git('-C', str(tree), 'rev-parse', 'HEAD'),
    'collected_at_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'configs_sha256': configs,
    'kernel_config_sha256': sha(tree / '.config') if (tree / '.config').is_file() else None,
    'validation': 'build-and-static-checks-only; wifi-runtime-not-verified',
}
(out / 'BUILD-INFO.json').write_text(json.dumps(info, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
PY

# 生成校验和（优先 sha256sum）
(
	cd "$OUT"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum ./*.ubi ./*.bin ./*.itb ./BUILD-INFO.json 2>/dev/null > SHA256SUMS || true
	else
		shasum -a 256 ./*.ubi ./*.bin ./*.itb ./BUILD-INFO.json 2>/dev/null > SHA256SUMS || true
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
