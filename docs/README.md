# AX5 v17 可复现构建工程

把已实机验证「5G/2.4G WiFi 全可用」的 v17 固件，做成任何人、任何时间、任何机器都能  
**重建出字节相同、可刷固件**的工程。你只需要关心 **app** 和 **LuCI** 的增删改，内核与驱动全部冻结。

## 核心边界（务必先读）

| 组件                          | 能否改  | 说明                                                |
| --------------------------- | ---- | ------------------------------------------------- |
| 内核 `kernel.fit`             | ❌ 冻结 | NWRT 原厂 5.4.213 签名内核，任何改动都会 Secure Boot 拒启动       |
| NSS/无线驱动 `.ko`、`*.bin`      | ❌ 冻结 | 闭源预编译，已与内核配套；逐字节锁在 `baseline/v17/`                |
| rootfs 基线 `rootfs.squashfs` | 只读基底 | 真机运行态快照，含大量已验证修复；不解构、不逐条源码化                       |
| **app**                     | ✅ 你改 | 放进 `customize/app/`（目录结构 = rootfs 内路径）            |
| **LuCI**                    | ✅ 你改 | 放进 `customize/luci/`（controller/view/model/acl 等） |

**可复现 = 内核固定 + 定制层源码化 + 打包确定性 + 双构建字节比对。** 不从源码编译内核。

## 目录结构

```
baseline/v17/            # 不可变基线（建议 git-lfs 管理）
  kernel.fit             # 签名内核，sha1(kernel@1)=15639410…
  rootfs.squashfs        # 只读基底
  modules/*.ko           # 9 颗驱动
  firmware/*.bin         # caldata/regdb/bdwlan
  BASELINE.sha256        # 全部基线资产校验清单
  manifest.json          # 指纹 / image_seq / 工具参数的单一事实来源
customize/               # ← 你唯一需要动的地方
  app/                   # 应用：usr/bin/、etc/config/、usr/sbin/ …
  luci/                  # LuCI：usr/lib/lua/luci/、www/luci-static/、acl …
  README.md
tools/
  repack.sh              # 打包主脚本（verify / build）
  ubinize-v17.cfg        # kernel/rootfs/rootfs_data 三卷
  check-fit-sha1.py      # 校验签名内核未被改动
  Dockerfile             # 锁定工具版本
.github/workflows/reproducible-build.yml
docs/
  REPRODUCIBLE.md        # 原理与踩坑
  CUSTOMIZE-APP-LUCI.md  # app / LuCI 定制指南（含 v17 已知坑）
```

## 快速开始

```bash
# 0) 环境（本地或 Docker 二选一）
docker build -t ax5-repro -f tools/Dockerfile tools/

# 1) 先验证打包链：空定制层应字节复现官方 v17 ubi
./tools/repack.sh verify
# 期望看到: 复现 ubi SHA256 = 0885bc9d… = 官方 → ✅

# 2) 放入你的 app / LuCI 改动到 customize/（见 docs/CUSTOMIZE-APP-LUCI.md）

# 3) 重建定制固件
./tools/repack.sh build my-firmware
# 产出 out/my-firmware.ubi，并自检两次构建字节一致

# 4) 刷机（双分区安全流程见 docs）
```

## 复现的关键参数（勿动）

- `image_seq = 548654779`（`0x20b3cebb`）：ubinize `-Q` 固定值。不固定则每次随机、hash 每次变。
- `SOURCE_DATE_EPOCH`：固定文件系统时间戳（默认取 manifest 值，可环境变量覆盖）。
- `mksquashfs -comp xz -b 128K -all-root -noappend -no-progress`：xz 是硬要求（内核砍了 zlib）。
- `ubinize -m 2048 -p 128KiB -s 2048`：AX5 NAND 参数。
- `kernel.fit` 只读：签名内核 byte-identical。

## 实测验证记录

- ✅ 固定 image_seq 后，用系统 ubinize 2.2.0 字节复现官方 ubi（官方用的是 2.1.1）。
- ✅ `SOURCE_DATE_EPOCH` + `-all-root` 下，mksquashfs 两次输出一致。
- 结论：版本不是关键，**固定 image_seq + 固定时间戳**才是关键。
