# 可复现原理与踩坑记录

## 目标

给定相同的 `baseline/v17/` + 相同的 `customize/`，任何人在任何机器上跑 `repack.sh build`，
产出的 `.ubi` 字节完全相同。这是"可复现"的验收标准。

## 为什么内核不能重编

v17 的内核是 NWRT 原厂 5.4.213 签名内核，从小米原厂 UBI 里高精度剥离 4KB 头、绕过 Secure Boot 得到。
它要求 FIT byte-identical——改一个字节 U-Boot 就拒启动。所以内核是不可变基线，不是构建产物。

这也解释了这个仓库最初的崩溃：自编译内核（`kernel@1` = `61d23673`）虽然同为 5.4.213，
但与预编译驱动 ABI 不配套，`qca_nss_drv` 在 probe 阶段 DMA 崩溃。换成 v17 那颗（`15639410`）就好了。

## 三个确定性变量（实测）

### 1. ubinize image_seq —— 最关键

ubi 镜像的 EC header 偏移 24-27 是 32 位 image sequence number，ubinize **默认每次随机生成**。
这导致"同样的输入、不同的 ubi hash"——这正是之前"hash 变了但内容没变"的元凶之一。

- 官方 v17 的 `image_seq = 0x20b3cebb = 548654779`（存在 manifest.json）。
- 用 `-Q 548654779` 固定后，**用系统 ubinize 2.2.0 也能字节复现官方 2.1.1 打出的 ubi**（已实测，hash = 0885bc9d…）。
- 结论：版本不是关键，固定 seq 是关键。

### 2. mksquashfs 时间戳 / uid / gid

mksquashfs 默认写入当前 `mkfs_time`，文件保留原始 uid/gid/mtime，导致每次不同。

- 设 `SOURCE_DATE_EPOCH` 固定 mkfs_time；
- `-all-root` 把所有文件 uid/gid 归零；
- 脚本里对解包树统一 `touch -d @$SOURCE_DATE_EPOCH`；
- 实测两次输出一致。

### 3. squashfs 压缩格式

NWRT 内核砍掉了 squashfs-zlib 支持。必须 `-comp xz -b 128K`；用 gzip/zstd 会挂载 panic。
卷名必须是 `kernel` / `rootfs`（内核补丁只认这两个名字建 ubiblock）。

## ubinize 参数

```
ubinize -o image.ubi -m 2048 -p 128KiB -s 2048 -Q 548654779 ubinize-v17.cfg
```
- `-m 2048 -s 2048 -p 128KiB`：AX5 NAND 真实参数（page=4096, subpage=2048, PEB=128KiB）。
  用 `-m 4096 -s 4096` 是错的（旧文档笔误），会变砖。
- 卷布局见 `tools/ubinize-v17.cfg`：kernel 4MiB static、rootfs ~15.5MiB dynamic、rootfs_data autoresize。

## 验证清单

```bash
./tools/repack.sh verify     # 空定制 → 复现官方 ubi 0885bc9d…
./tools/repack.sh build x    # 有定制 → 两次构建自检一致
python3 tools/check-fit-sha1.py baseline/v17/kernel.fit 1563941010eac87ee9cc10e2f026209ee66564ae
```

## 基线来源

`xmb505/ax5-32bit-wrt` @ `AX5-NwrtKernel` 分支，v17.0（2026-08-21 实机验证：5G/2.4G 全可用）。
