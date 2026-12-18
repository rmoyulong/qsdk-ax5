#!/usr/bin/env bash
# AX5 v17 可复现重打包
#
# 以不可变基线（baseline/v17）+ 源码化定制层（customize/）为输入，
# 用确定性的 squashfs/ubi 打包流程，产出字节可复现的可刷 .ubi。
#
# 用法:
#   ./repack.sh verify              # 空定制层验证：应字节复现官方 v17 ubi (0885bc9d…)
#   ./repack.sh build [输出名]       # 正式构建：注入 customize/ 层，产出定制固件
#
# 确定性要点（实测踩坑得来，勿删）:
#   1. kernel.fit = NWRT 原厂签名内核，绝对不可修改（Secure Boot byte-identical）。
#   2. ubinize 的 image_seq 必须固定 -Q 548654779，否则每次随机、ubi hash 每次都变。
#      实测固定 seq 后，系统 ubinize 2.2.0 也能字节复现官方 2.1.1 的 ubi。
#   3. mksquashfs 必须设 SOURCE_DATE_EPOCH + -all-root，否则 mkfs_time/uid/gid 导致每次不同。
#   4. squashfs 必须 -comp xz -b 128K：NWRT 内核砍掉 zlib，gzip/zstd 会挂载 panic。
#   5. UBI 参数 -m 2048 -p 128KiB -s 2048（AX5 NAND 真实参数，写错变砖）。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="$ROOT/baseline/v17"
CUSTOM="$ROOT/customize"
OUT_DIR="$ROOT/out"
CFG="$ROOT/tools/ubinize-v17.cfg"
CFG_OFFICIAL="$ROOT/tools/ubinize-v17-official.cfg"
MANIFEST="$BASE/manifest.json"
CHECKFIT="$ROOT/tools/check-fit-sha1.py"

# 从 manifest 读参数（单一事实来源）
mget() { python3 -c "import json;print(json.load(open('$MANIFEST'))$1)"; }
IMAGE_SEQ="$(mget "['ubi']['image_seq']")"
IMAGE_SEQ_HEX="$(mget "['ubi']['image_seq_hex']")"
KERNEL_EXPECT="$(mget "['kernel']['kernel_at_1_sha1']")"
OFFICIAL_SHA="$(mget "['ubi']['official_sha256']")"
SDE_DEFAULT="$(mget ".get('source_date_epoch',1787353728)")"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$SDE_DEFAULT}"

die() { echo "[repack][FAIL] $*" >&2; exit 1; }
log() { echo "[repack] $*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "缺少工具: $1（用 Dockerfile 里的环境）"; }
need ubinize; need unsquashfs; need mksquashfs; need sha256sum; need python3
# 两套卷布局必须分开，切勿合并成一份 cfg：
#   CFG_OFFICIAL = 官方 v17 布局（rootfs 16252928，与 manifest.json 一致），
#                  仅用于 verify / 空定制层原样构建，只有它能字节复现 0885bc9d…；
#   CFG          = 定制布局（rootfs 33554432），仅在注入 app/luci 后使用，
#                  给 passwall2 等大体积内容留足空间。
# 卷大小一变，卷表与 rootfs_data 的起始 PEB 随之变化，ubinize 输出必然不同。
# 实测：verify 误用 32MiB cfg 会复现出 07a64fad… 而非 0885bc9d…。
for c in "$CFG" "$CFG_OFFICIAL"; do [ -f "$c" ] || die "缺少 ubinize 配置: $c"; done

mode="${1:-}"
[ -n "$mode" ] || die "用法: $0 {verify|build} [输出名]"

# 构建变体（环境变量 VARIANT，默认 full）：
#   full = 完整版：注入 customize/app + customize/luci，含 passwall2 与 Lua 运行时，rootfs 32MiB 卷
#   ap   = 纯净 AP 版：共享配置（固定 SSID + root 密码）取 customize/app，AP 专用默认网络取
#          customize/ap（4 口全桥进 br-lan、固定 192.168.1.2、关 LAN DHCP/RA，无 wan 接口）；
#          不注入 customize/luci；删除清单叠加 tools/remove-ap.list（再去掉 ddns/lldpd/udpxy/upnp/quagga 等）；
#          用官方 16MiB 卷布局（内容已瘦身，放得下）
VARIANT="${VARIANT:-full}"
case "$VARIANT" in
    full) REMOVE_LIST="$ROOT/tools/remove.list"
          BUILD_CFG="$CFG"
          DEFAULT_NAME="ax5-v17-custom" ;;
    ap)   REMOVE_LIST="$ROOT/tools/remove-ap.list"
          BUILD_CFG="$CFG_OFFICIAL"
          DEFAULT_NAME="ax5-ap-clean" ;;
    *)    die "未知 VARIANT: $VARIANT（应为 full|ap）" ;;
esac

# ---- 前置 1：基线完整性 ----
( cd "$BASE" && sha256sum -c BASELINE.sha256 >/dev/null ) || die "基线资产校验失败"
log "基线资产校验通过（$(wc -l < "$BASE/BASELINE.sha256") 项）"

# ---- 前置 2：签名内核未被改动 ----
python3 "$CHECKFIT" "$BASE/kernel.fit" "$KERNEL_EXPECT" >/dev/null || die "kernel@1 sha1 不匹配：签名内核被改动"
log "kernel@1 sha1 = $KERNEL_EXPECT（签名内核完好）"

# pack_ubi <rootfs.squashfs> <workdir> [ubinize.cfg] -> 输出 <workdir>/image.ubi
# 在 workdir 内按 cfg 的相对文件名布局后执行 ubinize；省略 cfg 时用定制布局。
pack_ubi() {
    local rootfs="$1" work="$2" cfg="${3:-$CFG}"
    mkdir -p "$work"
    cp "$BASE/kernel.fit" "$work/kernel.fit"
    cp "$rootfs" "$work/rootfs.squashfs"
    ( cd "$work" && ubinize -o image.ubi -m 2048 -p 128KiB -s 2048 -Q "$IMAGE_SEQ" "$cfg" >/dev/null )
}

case "$mode" in
verify)
    log "=== 验证模式：空定制层，复现官方ubi（官方卷布局）==="
    WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
    pack_ubi "$BASE/rootfs.squashfs" "$WORK" "$CFG_OFFICIAL"
    got="$(sha256sum "$WORK/image.ubi" | cut -d' ' -f1)"
    log "复现 ubi SHA256 : $got"
    log "官方 ubi SHA256 : $OFFICIAL_SHA"
    if [ "$got" = "$OFFICIAL_SHA" ]; then
        log "✅ 字节级复现成功（image_seq=$IMAGE_SEQ_HEX, SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH）"
    else
        die "复现失败：hash 不一致。检查 image_seq / ubinize 参数 / 基线资产。"
    fi
    ;;

build)
    name="${2:-$DEFAULT_NAME}"
    log "=== 构建模式（VARIANT=$VARIANT）：注入 customize/ 层 → $name.ubi ==="
    WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

    # 判定定制层是否有真实内容（.gitkeep 只是占位，不算改动）。
    # 关键：若 app/luci 都为空，则保持 v17 原样——直接复用基线 rootfs.squashfs，
    # 不做「解包→重打包」。重打包即便内容相同，squashfs 元数据/压缩顺序也会变，
    # 导致 ubi hash 与官方不一致（实测 39e8bb1e… ≠ 0885bc9d…）。原样构建必须字节相同。
    if [ "$VARIANT" = ap ]; then
        # AP 版只认共享配置 + AP 专用默认网络，customize/luci 整个跳过（passwall2 / Lua 运行时都不进固件）
        custom_files="$(for p in "$CUSTOM/app/etc/config/wireless" "$CUSTOM/app/etc/shadow" \
                            "$CUSTOM/ap/etc/config/network" "$CUSTOM/ap/etc/config/dhcp"; do
                           [ -f "$p" ] && printf '%s\n' "$p"
                       done)"
    else
        custom_files="$(find "$CUSTOM/app" "$CUSTOM/luci" -type f ! -name '.gitkeep' -print -quit 2>/dev/null)"
    fi
    # 删除清单有有效条目时也必须走重打包（否则「复用基线」会让删除不生效）
    has_removals="$(grep -vE '^\s*(#|@|$)' "$REMOVE_LIST" 2>/dev/null | sed -n '1p')"
    if [ -z "$custom_files" ] && [ -z "$has_removals" ]; then
        log "定制层为空：app/luci 保持 v17 原样，直接复用基线 rootfs.squashfs"
        pack_ubi "$BASE/rootfs.squashfs" "$WORK/p1" "$CFG_OFFICIAL"
        s1="$(sha256sum "$WORK/p1/image.ubi" | cut -d' ' -f1)"
        [ "$s1" = "$OFFICIAL_SHA" ] \
            || die "原样构建未复现官方 ubi：$s1 != $OFFICIAL_SHA"
        mkdir -p "$OUT_DIR"
        cp "$WORK/p1/image.ubi" "$OUT_DIR/$name.ubi"
        log "✅ 与官方 v17 字节一致（app/luci 未改动）"
        log "产出: $OUT_DIR/$name.ubi ($(stat -c%s "$OUT_DIR/$name.ubi") bytes)"
        log "SHA256: $s1"
        log "kernel@1 sha1 仍为 $KERNEL_EXPECT（签名内核未动）"
        exit 0
    fi
    # 以下仅在实际有定制文件时执行

    # 1) 解包基线 rootfs
    unsquashfs -d "$WORK/sq" "$BASE/rootfs.squashfs" >/dev/null 2>&1
    # 2) 注入定制层：app/ 与 luci/ 是分类目录，其内容平铺到 rootfs 根。
    #    例 customize/app/usr/bin/x -> /usr/bin/x；customize/luci/usr/lib/... -> /usr/lib/...
    #    用 cp -a 保留权限；两个子目录可能有同名路径，luci 后覆盖（与文档一致）。
    if [ "$VARIANT" = ap ]; then
        # 纯净 AP 版：共享配置（无线 SSID/密码 + root 密码）取 customize/app，
        # AP 专用默认网络/服务配置取 customize/ap（4 口全桥 + 关 LAN DHCP；不碰 customize/luci）。
        # AP 网络文件绝不能放进 customize/app，否则完整版也会被改成纯 AP（没有 wan/NAT）。
        for rel in etc/config/wireless etc/shadow; do
            if [ -f "$CUSTOM/app/$rel" ]; then
                mkdir -p "$WORK/sq/$(dirname "$rel")"
                cp -a "$CUSTOM/app/$rel" "$WORK/sq/$rel"
            fi
        done
        for rel in etc/config/network etc/config/dhcp; do
            if [ -f "$CUSTOM/ap/$rel" ]; then
                mkdir -p "$WORK/sq/$(dirname "$rel")"
                cp -a "$CUSTOM/ap/$rel" "$WORK/sq/$rel"
                chmod 644 "$WORK/sq/$rel"
            fi
        done
    else
        for sub in app luci; do
            if [ -d "$CUSTOM/$sub" ]; then
                cp -a "$CUSTOM/$sub"/. "$WORK/sq"/
            fi
        done
    fi
    # 2b) 敏感文件权限兜底：Windows apply 补丁会丢 Unix 权限位，
    #     shadow 必须 600，否则普通用户可读 root 密码哈希。
    [ -f "$WORK/sq/etc/shadow" ] && chmod 600 "$WORK/sq/etc/shadow"
    [ -f "$WORK/sq/etc/config/wireless" ] && chmod 644 "$WORK/sq/etc/config/wireless"
    # 2c) 按 tools/remove.list 彻底删除不用的服务及其专属依赖（非 disable）。
    #     squashfs 只读不能原地删，所以在解包后、重打包前从目录树里移除。
    #     同时清理 opkg status 记录，避免 opkg 误判包仍已安装。
    PRUNE="$ROOT/tools/prune-rootfs.py"
    if [ -f "$REMOVE_LIST" ]; then
        [ -f "$PRUNE" ] || die "缺少 tools/prune-rootfs.py"
        python3 "$PRUNE" "$WORK/sq" "$REMOVE_LIST"
    fi
    # 2d) 可执行位兜底：Windows 上 git apply 会丢 Unix 可执行位（100755→100644），
    #     passwall2 的 xray / geoview / init.d / *.sh 不 chmod 就跑不起来。
    #     清单 tools/exec.list 由官方 ipk 原始权限位实测得出。
    EXEC_LIST="$ROOT/tools/exec.list"
    if [ "$VARIANT" = full ] && [ -f "$EXEC_LIST" ]; then
        while IFS= read -r rel || [ -n "$rel" ]; do
            case "$rel" in ''|\#*) continue ;; esac
            [ -f "$WORK/sq/$rel" ] && chmod 755 "$WORK/sq/$rel"
        done < "$EXEC_LIST"
    fi
    # 3) 固定文件 mtime（mkfs_time 由 SOURCE_DATE_EPOCH 控制）
    find "$WORK/sq" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + 2>/dev/null || true
    # 4) 确定性重打包 squashfs
    mksquashfs "$WORK/sq" "$WORK/rootfs.squashfs" \
        -comp xz -b 128K -noappend -no-progress -all-root >/dev/null 2>&1
    log "rootfs 重打包完成（$(stat -c%s "$WORK/rootfs.squashfs") bytes）"
    # 5) 打包 ubi（两次，验证确定性）
    pack_ubi "$WORK/rootfs.squashfs" "$WORK/p1" "$BUILD_CFG"
    pack_ubi "$WORK/rootfs.squashfs" "$WORK/p2" "$BUILD_CFG"
    s1="$(sha256sum "$WORK/p1/image.ubi" | cut -d' ' -f1)"
    s2="$(sha256sum "$WORK/p2/image.ubi" | cut -d' ' -f1)"
    [ "$s1" = "$s2" ] && log "✅ 两次构建字节一致（可复现）" || die "两次构建 hash 不同：$s1 vs $s2"
    mkdir -p "$OUT_DIR"
    cp "$WORK/p1/image.ubi" "$OUT_DIR/$name.ubi"
    log "产出: $OUT_DIR/$name.ubi ($(stat -c%s "$OUT_DIR/$name.ubi") bytes)"
    log "SHA256: $s1"
    log "kernel@1 sha1 仍为 $KERNEL_EXPECT（签名内核未动）"
    ;;

*)
    die "未知模式: $mode（应为 verify|build）"
    ;;
esac
