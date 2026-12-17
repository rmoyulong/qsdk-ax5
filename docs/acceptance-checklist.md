# 阶段验收清单

> 打勾前请贴出对应证据（串口日志片段 / 命令输出），避免"看起来对了"。

## 阶段 0：基线与环境

- [ ] `fetch-base.sh --variant ax5`（默认）拉取成功，`git rev-parse HEAD` 与固定 commit 一致
- [ ] `apply-overlays.sh` 铺入后关键文件到位：32 位 `ipq60xx_32/config-default`、`image/Makefile`、`ubinize-ipq60xx_32.cfg`，以及内核树内的 DTS ×3（`arch/arm/boot/dts/ipq6018-ax5.dts`、`arch/arm64/boot/dts/qcom/ipq6018-ax5.dts`、同目录 `ipq6000-xiaomi.dtsi`）
- [ ] 内核树 `arch/arm/boot/dts/Makefile` 的 `dtb-$(CONFIG_ARCH_QCOM)` 列表里已登记 `ipq6018-ax5.dtb`（由 `patch-vendor-tree.sh` 完成）
- [ ] `scripts/verify-kernel-config.sh --tree <源码树>` 通过：内核 `.config` 含 `CONFIG_ARCH_MULTIPLATFORM=y`/`ARCH_MULTI_V7`/`CPU_V7`/`VFP`/`NEON`
- [ ] 同一次校验里「内核符号落定检查（NEW）」为 `[OK]`；打印 `[OK] … 差集只剩编译器探测型符号` 属正常（构建用交叉 gcc、校验用 host gcc 所致，见第 37 节）；只有报 `[FAIL]`（配置阶段确未跑完）时才按列出的符号补进 `ipq60xx_32/config-default` 后重跑
- [ ] `scripts/check-host-gcc-cflags.sh --tree <源码树>` 退出码 0（无「当前宿主 gcc 不认识」的 `-Wno-error=` 选项）；有列出时先 `--fix` 清理再构建
- [ ] `feeds update -a && feeds install -a` 无报错
- [ ] 先成功编出一次**参考机型**（未改动的基线目标）的镜像，确认工具链正常
- [ ] 构建机资源：磁盘 ≥ 60GB、内存 ≥ 8GB、`nproc` ≥ 4
      （若走 GitHub Actions：标准 runner 仅 14GB SSD，见 `docs/ci-build.md`，必要时用自托管 runner）

## 阶段 1：设备适配 + 无无线过渡件

- [ ] `.config` 中 `CONFIG_TARGET_ipq60xx_ipq60xx_32=y`（32 位目标）
- [ ] 产出 `*-squashfs-factory.ubi`（`file` 判为 `UBI image, version 1`）
- [ ] `verify-kernel-config.sh` 的「FIT 配置节点名」为 `[OK]`（`fit-*-nand.itb` 含 `config@cp03-c1`）
- [ ] 不死 U-Boot 网页刷入后可启动，串口可进控制台；串口日志里**不出现** `Config not available`
- [ ] LuCI 可访问；WAN 口 DHCP 拿到地址；1WAN + 3LAN 口序正确
- [ ] LuCI 内刷 `*-sysupgrade.bin` 成功，配置保留
- [ ] 开机剩余内存 ≥ 100MB（无无线过渡件应显著高于带无线）

## 阶段 2：无线打通

- [ ] `nwrt-wifi` 整包校验通过（`apply-overlays.sh` 的 sha256 + 内容抽样断言不报错）
- [ ] 无线模块能加载：`dmesg | grep -iE 'qca_ol|umac|wifi_3_0'` 里没有 `invalid module format`、没有 `Unknown symbol`
      （这几颗的 vermagic 与依赖已在编译前核过，见 `troubleshooting.md` 第二十一节；这里验的是运行期）
- [ ] NSS 提供者形态：`.config` 里 `kmod-qca-nss-dp` / `kmod-qca-ssdk-nohnat` 均 `=y`（树内自编），`# CONFIG_PACKAGE_kmod-qca-nss-drv is not set`（关闭内编）；`nwrt-wifi` 承载包内必须含 `lib/modules/<ver>/qca-nss-drv.ko`（v17.0 配套预编译件），且不含 dp/ssdk
- [ ] `osif_nss_wifi_soc_setup` 不再报 `nss register id -1`，无 `HTC Rx: insufficient length ... expected=8712`（换同源树后 EDMA 崩溃已消，wifili ABI 靠 drv 回退 v17 配套件解决，见 `troubleshooting.md` 第 27、29 节）
- [ ] `/lib/firmware/IPQ6018/` 下 `q6_fw.mdt` / `m3_fw.mdt` / `bdwlan.bin` 在位（包内自带，不依赖 UBI 上的 wifi_fw 卷）
- [ ] `wlan0`（2.4G）与 `wlan1`（5G）都出现（`iw dev`）
- [ ] 能扫描到周边 AP（`iw dev wlan0 scan | grep SSID`）
- [ ] 能关联并拿到 DHCP，能 ping 通外网
- [ ] 5G 频段可用（很多失败案例只起来 2.4G）
- [ ] 重启后无线自动起来，无需手工 `wifi up`
- [ ] 开机剩余内存仍 ≥ 40MB

## 阶段 3：性能与稳定性

- [ ] 有线 iperf3 双向吞吐达标（千兆口）
- [ ] 5G 近距离 iperf3 达标
- [ ] 24 小时常驻无 OOM、无驱动崩溃（`dmesg` 干净）
- [ ] CPU 调频生效（`cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor`）

## 阶段 4：内核 6.x（换基）

- [ ] 换基到 `qualcommax/ipq60xx`（6.6 / 6.12）后可编出镜像
- [ ] AX5 的 DTS 与分区定义已复用到新基
- [ ] 启动成功、无线可用（ath11k）
- [ ] 与 5.4 版做吞吐与稳定性对比

---

## 当前进度

| 阶段 | 状态 | 备注 |
| --- | --- | --- |
| 0 | 已完成 | 基线与环境已固定（`fetch-base.sh`，默认 `ax5` 同源树），云端全量构建可复现 |
| 1 | 已完成 | 32 位 UBI 形态真机打通，出 `factory.ubi` + `sysupgrade.bin`（见 `troubleshooting.md` 第二十节） |
| 2 | 进行中 | 路线为 QSDK 原生 qca-wifi + **NSS 树内自编**（已换基线到 xmb505 同源树，见第二十七节）；本轮补宿主 gcc 适配、修掉 CI 构建中断（第二十八节），待 stage2 全量构建出件 + 真机验证 |
| 3 | 未开始 | — |
| 4 | 未开始 | 参考 `openwrt-ipq60xx/openwrt-legacy`（已含 `redmi,ax5`） |
