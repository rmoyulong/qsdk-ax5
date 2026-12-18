#!/usr/bin/env bash
# verify-firmware-kernel.sh —— 产物级内核指纹校验（防「rootfs 换了、kernel 没换」的混合固件）
#
# 背景（docs/troubleshooting.md 第 31/35 节）：
#   红米 AX5 的 factory.ubi 里 kernel volume 装的是 FIT，U-Boot 引导时打印
#     ## Loading kernel from FIT Image ...
#     Trying 'kernel@1' kernel subimage
#     Hash algo: sha1
#     Hash value: 5d766bca...        <-- 就是 kernel@1/hash@1 的值
#   这个 sha1 直接反映 kernel volume 里那颗内核的二进制。若某次构建只重打了
#   rootfs（ BUILD-INFO.json / v17 drv.ko 变了、ubi hash 变了），却沿用了旧的
#   kernel volume，ubi 整体 hash 会变但 kernel sha1 仍是旧值，刷机后照旧 panic。
#   本脚本把「kernel 指纹」提升为一等公民，在出件前强校验。
#
# 用法：
#   verify-firmware-kernel.sh --ubi <factory.ubi> [选项]
#
# 选项：
#   --ubi FILE          必填，*-squashfs-factory.ubi
#   --fit FILE          可选，本次编译产出的 *-fit-uImage.itb（非 initramfs）；
#                       给了就要求 ubi 的 kernel sha1 与它一致（同源校验）
#   --forbid-sha1 HEX   可重复，额外黑名单（已知坏内核）。默认已内置 5d766bca...
#   --no-default-blacklist  不启用内置的坏内核黑名单（一般不要用）
#   --json-out FILE     可选，把结果写成 JSON（供 collect-artifacts 记录溯源）
#   -h, --help
#
# 退出码：0 通过；1 校验失败（命中黑名单 / 与 --fit 不同源 / 解析失败）。
set -uo pipefail

UBI=""
FIT=""
JSON_OUT=""
NO_DEFAULT_BL=0
EXTRA_FORBID=()

log()  { printf '[verify-kernel] %s\n' "$*" >&2; }
die()  { printf '[verify-kernel][FAIL] %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --ubi)   UBI="$2"; shift 2 ;;
    --fit)   FIT="$2"; shift 2 ;;
    --json-out) JSON_OUT="$2"; shift 2 ;;
    --forbid-sha1) EXTRA_FORBID+=("$2"); shift 2 ;;
    --no-default-blacklist) NO_DEFAULT_BL=1; shift ;;
    -h|--help) usage ;;
    *) die "未知参数：$1（-h 查看用法）" ;;
  esac
done

[ -n "$UBI" ] || die "必须用 --ubi 指定 factory.ubi"
[ -f "$UBI" ] || die "ubi 文件不存在：$UBI"
[ -n "$FIT" ] && [ ! -f "$FIT" ] && die "fit 文件不存在：$FIT"
command -v python3 >/dev/null 2>&1 || die "需要 python3（仅标准库）"

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# ---- 解析函数：UBI 取 kernel 卷 + FIT 取 kernel@1/hash@1 ----
cat > "$TMPD/probe.py" <<'PY'
import hashlib, json, os, struct, sys

ubi_path, fit_path, json_out = sys.argv[1], sys.argv[2], sys.argv[3]

EC_MAGIC = b'UBI#'; VID_MAGIC = b'UBI!'
FDT_MAGIC = 0xd00dfeed
FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_NOP, FDT_END = 1, 2, 3, 4, 9

def fail(msg):
    print(f'[verify-kernel][FAIL] {msg}', file=sys.stderr)
    sys.exit(1)

def align4(n): return (n + 3) & ~3

def parse_fdt(blob):
    if blob[:4] != struct.pack('>I', FDT_MAGIC):
        fail('FIT 头不是 FDT 魔数')
    try:
        magic, total, off_struct, off_strings, off_rsvmap, version, last_comp, boot_cpuid, size_strings, size_struct = \
            struct.unpack('>10I', blob[:40])
    except struct.error:
        fail('FDT 头解析失败')
    strings = blob[off_strings:off_strings + size_strings]
    root = {'name': '/', 'props': {}, 'children': []}
    stack = [root]; p = off_struct; first = False
    while p + 4 <= len(blob):
        tok = struct.unpack('>I', blob[p:p+4])[0]; p += 4
        if tok == FDT_BEGIN_NODE:
            end = blob.index(b'\0', p)
            name = blob[p:end].decode('utf-8', 'replace')
            p = align4(end + 1)
            if not first:
                root['name'] = name or '/'; first = True; continue
            node = {'name': name, 'props': {}, 'children': []}
            stack[-1]['children'].append(node); stack.append(node)
        elif tok == FDT_END_NODE:
            if len(stack) > 1: stack.pop()
        elif tok == FDT_PROP:
            ln, nameoff = struct.unpack('>II', blob[p:p+8]); p += 8
            val = blob[p:p+ln]; p = align4(p + ln)
            nul = strings.index(b'\0', nameoff)
            name = strings[nameoff:nul].decode('utf-8', 'replace')
            stack[-1]['props'][name] = val
        elif tok == FDT_NOP:
            continue
        elif tok == FDT_END:
            break
        else:
            fail(f'未知 FDT token {tok}')
    return root

def find_child(node, name):
    for ch in node['children']:
        if ch['name'] == name: return ch
    return None

def cstr(v): return v.split(b'\0')[0].decode('utf-8', 'replace') if v else ''

def kernel_hash_from_fit(fit_blob, label):
    root = parse_fdt(fit_blob)
    images = find_child(root, 'images')
    if images is None: fail(f'{label}: FIT 无 /images 节点')
    kern = find_child(images, 'kernel@1')
    if kern is None: fail(f'{label}: FIT 无 /images/kernel@1')
    data = kern['props'].get('data')
    if not data: fail(f'{label}: kernel@1 无 data 属性')
    calc = hashlib.sha1(data).hexdigest()
    # 真实 FIT 里 kernel@1 下有多个 hash 子节点（hash@1=crc32、hash@2=sha1，
    # 见 mkits.sh 及 U-Boot 串口的 "Hash algo/value" 两行），必须遍历找 algo=sha1 的那个，
    # 不能假定 hash@1 就是 sha1。
    declared = ''
    for hh in kern['children']:
        if not hh['name'].startswith('hash@'):
            continue
        algo = cstr(hh['props'].get('algo', b''))
        if algo.lower() == 'sha1':
            declared = hh['props'].get('value', b'').hex()
            break
    if not declared:
        fail(f'{label}: kernel@1 下找不到 algo=sha1 的 hash 节点（无法取 U-Boot 打印的那个 hash）')
    # 交叉校验：FIT 里声明的 sha1 value 必须等于对 data 现算的 sha1
    if declared != calc:
        fail(f'{label}: FIT 声明 sha1={declared} 与实算 {calc} 不符（FIT 被篡改/损坏）')
    return {
        'sha1': calc,
        'declared': declared,
        'data_len': len(data),
        'description': cstr(kern['props'].get('description', b'')),
    }

# ---- 1) 从 factory.ubi 的 kernel volume 取 FIT ----
data = open(ubi_path, 'rb').read()
if data[:4] != EC_MAGIC: fail(f'{ubi_path} 不是 UBI 镜像（无 UBI# 魔数）')
vid_off = struct.unpack('>I', data[16:20])[0]
data_off = struct.unpack('>I', data[20:24])[0]
peb_size = None; cands = []
for cand in (65536, 131072, 262144, 524288):
    if cand <= data_off or len(data) % cand: continue
    n = len(data)//cand
    hits = sum(1 for i in range(n) if data[i*cand:i*cand+4] == EC_MAGIC)
    cands.append((hits == n, hits/n, cand))
full = [c for c in cands if c[0]]
peb_size = min(c[2] for c in full) if full else (min(c[2] for c in cands if c[1]==max(x[1] for x in cands)) if cands else None)
if peb_size is None: fail('无法推断 PEB 大小')

vols = {}
for i in range(len(data)//peb_size):
    off = i*peb_size
    if data[off:off+4] != EC_MAGIC: continue
    vh = data[off+vid_off:off+vid_off+64]
    if vh[:4] != VID_MAGIC: continue
    vol_id = vh[11]; lnum = struct.unpack('>I', vh[12:16])[0]
    vols.setdefault(vol_id, []).append((lnum, data[off+data_off:off+peb_size]))
if not vols: fail('UBI 内没解析出任何卷')

# vol_id=0 即 kernel 卷（见 ubinize-ipq60xx_32.cfg）
if 0 not in vols: fail('UBI 内没有 kernel 卷（vol_id=0）')
raw = b''.join(x[1] for x in sorted(vols[0]))
if struct.unpack('>I', raw[:4])[0] == FDT_MAGIC:
    raw = raw[:struct.unpack('>I', raw[4:8])[0]]
kernel_info = kernel_hash_from_fit(raw, 'ubi:kernel')

# ---- 2) 可选：本次编译的 fit-uImage.itb 同源校验 ----
fit_info = None
if fit_path:
    fb = open(fit_path, 'rb').read()
    fit_info = kernel_hash_from_fit(fb, 'build:fit-uImage.itb')

result = {
    'ubi_kernel_sha1': kernel_info['sha1'],
    'ubi_kernel_declared_sha1': kernel_info['declared'],
    'ubi_kernel_data_len': kernel_info['data_len'],
    'ubi_kernel_description': kernel_info['description'],
    'peb_size': peb_size,
    'fit_kernel_sha1': fit_info['sha1'] if fit_info else None,
    'same_source': (fit_info['sha1'] == kernel_info['sha1']) if fit_info else None,
}
if json_out:
    with open(json_out, 'w', encoding='utf-8') as f:
        json.dump(result, f, ensure_ascii=False, indent=2)
        f.write('\n')
print(json.dumps(result, ensure_ascii=False))
PY

# 探针结果统一写临时 json；--json-out 只是额外复制一份给用户/collect 用
RESULT_JSON="$TMPD/result.json"
python3 "$TMPD/probe.py" "$UBI" "$FIT" "$RESULT_JSON" >/dev/null || die "内核指纹解析失败"
[ -n "$JSON_OUT" ] && cp -f "$RESULT_JSON" "$JSON_OUT"

read_json() { python3 -c "import json;v=json.load(open('$RESULT_JSON')).get('$1');print('' if v is None else v)"; }
SHA1="$(read_json ubi_kernel_sha1)"
log "UBI kernel@1 sha1 = $SHA1"

# ---- 3) 黑名单校验 ----
if [ "$NO_DEFAULT_BL" -ne 1 ]; then
  EXTRA_FORBID=("5d766bca5d1ce07d0eb0c93ff3165fb05541fc9c" "${EXTRA_FORBID[@]}")
fi
for bad in "${EXTRA_FORBID[@]}"; do
  bad_lc="$(printf '%s' "$bad" | tr 'A-Z' 'a-z')"
  if [ "$SHA1" = "$bad_lc" ]; then
    die "命中坏内核黑名单 $bad_lc：这就是 0K highmem / NSS dma_map_page panic 的那颗旧内核（docs 第31/35节）。说明本次 ubi 沿用了未重编的 kernel volume。"
  fi
done

# ---- 4) 同源校验 ----
if [ -n "$FIT" ]; then
  FIT_SHA1="$(read_json fit_kernel_sha1)"
  log "build fit-uImage.itb kernel@1 sha1 = $FIT_SHA1"
  [ "$SHA1" = "$FIT_SHA1" ] \
    || die "不同源：ubi 的 kernel($SHA1) 与本次编译 fit-uImage.itb($FIT_SHA1) 不一致，疑似旧 kernel volume 混入新 ubi。"
fi

log "通过：UBI kernel 指纹新鲜且与本次构建同源"
exit 0
