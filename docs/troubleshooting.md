# 排障记录

## 一、"编出来没有无线"的四步定位

按顺序查，别跳步——每步都能独立排除一类原因：

1. **驱动是否编入**：`ls /lib/modules/$(uname -r)/ | grep ath11k` 或 `dmesg | grep -i ath11k`。
   若模块在但报 `failed to load firmware`，是第 2 步。
2. **固件与校准**：确认 `/lib/firmware/IPQ6018/hw1.0/` 下有 `firmware-2.bin` 等，且 `board-2.bin` 里的板级条目匹配本机（`ath11k` 的 `qmi-board-id` / `bus` 与 DTS 的 `qcom,ath11k-calibration-variant` 对应）。
3. **DTS 无线节点**：**已不是缺口**（2026-12-15 订正，见 `ipq6018-ax5.dts` 文件头 NOTE）。无线节点由基线树自带的 `ipq6018.dtsi` 提供——`q6v5_wcss`(remoteproc@cd00000)、`wifi0: wifi@c000000`（默认 `status="ok"`）、`wcss-smp2p`、`rpm-glink`，以及 `reserved-memory` 里的 `q6_region`/`q6_etr_region`；板级 DTS 通过 `#include` 继承即可，本身不另写这些节点。真正要开的开关是内核符号 **`CONFIG_CNSS2=y`**：它经 `scripts/Makefile.lib` 注入 `-D __CNSS2__`，令 `wifi0` 带上 cnss2 私有栈需要的 `mem-region` + `qcom,bdf-addr`/`qcom,caldb-addr`/`qcom,caldb-size`；不开则只给 ath11k 用的 `memory-region`。该符号已在 `ipq60xx_32/config-default` 落定。
4. **内存档位**：256MB 机上若不限制 Q6/NSS 预留，可能起不来或起来就 OOM。

## 二、DTS 落地前的核对清单

`overlay/` 里的 DTS 是**候选草稿**，套用前逐项与所选基线核对：

- [ ] `#include` 的 `ipq6018.dtsi`、`ipq6018-cpr-regulator.dtsi` 在基线树内存在且路径一致
- [ ] `qcom,msm-id` 的值与本机 bootloader 期望一致
- [ ] `chosen/bootargs` 是否与基线的镜像配方耦合（本仓草稿把 bootargs 写在 DTS 内）
- [ ] NAND 分区：设备树 `partitions` 节点的 `compatible` 必须是 `qcom,smem`（与内核树里 QCA SMEM
  解析器的 `of_match_table` 逐字一致），分区粗粒度与大分区 MIBIB 一致 —— **不一致会刷成砖**
- [ ] dp1..dp4 的 `reg`、`qcom,phy-mdio-addr`、`label` 与实物口序一致
- [ ] LED / 按键 GPIO 号与实物一致（`gpio29/30/31/32`、`gpio19`）

## 三、常见坑

| 现象 | 可能原因 | 处理 |
| --- | --- | --- |
| 刷完不启动 | DTS 与分区不匹配 / 镜像超尺寸 | 不死 U-Boot 回刷；查 `sizecheck` 警告 |
| 起 LuCI 但无 WAN | switch/dp 端口映射与实物不符 | 核对 `switch_*_bmp` 与 `port@N` |
| 只有 2.4G 没 5G | 5G 那路射频（QCN5052）校准缺失 | 补 `board-2.bin`，核 `calibration-variant` |
| `ath11k` 报 firmware 加载失败 | 固件版本/路径不符 | 换 ath11k-firmware 源到 codelinaro 版本 |
| 编出来内核特别大 | 误开了调试选项 | 查 `.config` 里 KASAN / DEBUG |

## 四、证据留存

每次刷写与启动，保留：

- 串口完整启动日志（从 U-Boot 到登录提示符）
- `cat /proc/mtd`、`cat /proc/cmdline`
- 刷入的镜像名与 `sha256`

---

## 五、内核侧两个硬约束（2026-12-13 复盘）

这两条都是「看着无关、实际会直接卡死编译」的坑，已在仓里修掉，记录现象与判据备查。

**1. 内核 `syncconfig` 交互式提问 → aborted**

- 现象：`scripts/kconfig/conf --syncconfig Kconfig` 打出
  `ARMv4 based platforms (FA526) (ARCH_MULTI_V4) [N/y/?] (NEW) aborted!`，随后
  `make[7]: *** [scripts/kconfig/Makefile:73: syncconfig] Error 1`，一路冒到 `world` 失败；
  `<NEW>` 之后没有第二次提问，说明 stdin 不可交互。
- 根因：目标切到 `ARCH=arm` 后，`ARCH_MULTIPLATFORM`、`ARCH_MULTI_V7`、`CPU_V7`、`VFP`、`NEON`
  这些符号才可见，而通用配置（`target/linux/generic/config-5.4`）与 `target/linux/ipq60xx/config-5.4`
  里都没有它们的值 ⇒ kconfig 只好问。
- 判据：`grep -E "ARCH_MULTI|ARCH_MULTIPLATFORM|CPU_V7|VFP|NEON" target/linux/generic/config-5.4`
  应当**空**（用 `configs/` 里的顶层差量去补是无效的，那是另一层）。
- 修法：写进子目标 `target/linux/ipq60xx/ipq60xx_32/config-default`（本仓 263 行，随 overlay 铺入）。
  合并顺序是 `generic/config-5.4` → `ipq60xx/config-5.4` → `ipq60xx_32/config-default`（后者最后生效）。
- 顺带一条：这份配置把 `CONFIG_VFP` 设为 `y`。本机用户态是**硬浮点**
  （CI 日志里 `--with-float=hard`、`-mfloat-abi=hard`、交叉工具链
  `arm-openwrt-linux-muslgnueabi`），内核必须管理 VFP/NEON 状态；写 `# not set` 会让用户态
  一执行浮点指令就 SIGILL。同时固定 `NEON=y`（`KERNEL_MODE_NEON` 通用配置里已是 `y`）。

**2. 设备树落点与 dtb 登记**

- 现象（预期，尚未在 CI 走到）：镜像阶段取不到 `ipq6018-ax5.dtb`，只出别的板子镜像。
- 根因：本基线的内核是**外部内核树**（`CONFIG_EXTERNAL_KERNEL_TREE` → 仓内 `qca/src/linux-5.4`）。
  OpenWrt 在外部树分支的 `Kernel/Prepare/Default` 只做 `ln -s`，**不调用 `Kernel/Patch`**，
  于是 `target/linux/*/patches-5.4/` 不套用、`target/linux/*/files/` 也不复制进内核树
  （复制动作在 `include/quilt.mk` 的 `Kernel/Patch/Default` 里）。另外 32 位的
  `DTS_DIR` 是 `arch/arm/boot/dts`（内核 `KERNELNAME` 含 `dtbs`，按 `dtb-y` 列表编）。
- 判据：内核树里 `arch/arm/boot/dts/Makefile` 的 `dtb-$(CONFIG_ARCH_QCOM)` 段是否含
  `ipq6018-ax5.dtb`；`arch/arm/boot/dts/ipq6018-ax5.dts`（跳板）与
  `arch/arm64/boot/dts/qcom/ipq6018-ax5.dts`（板级内容）是否都在。
- 修法：两者都铺进 `overlay/qca/src/linux-5.4/...`；dtb 列表那一行由
  `scripts/patch-vendor-tree.sh` 定点登记（幂等、锚点校验、拒绝猜位置）。
- 锚点怎么判：脚本取「第一条同族 `ipq6018-*.dtb` 条目行」，**不要求该行以反斜杠结尾**
  （列表最后一项本来就不带）；在它前面插 `\t<name>.dtb \`，上一行的反斜杠续到新行、
  新行的反斜杠再续到原行，两种位置都合法（已用 `make -f` 解析对照验证）。
- 分支坑：该文件里 `dtb-$(CONFIG_ARCH_QCOM)` 列表出现两次——
  `ifeq ($(CONFIG_IPQ_FLASH_16M_PROFILE),y)` 分支只有 ipq5018 条目，
  我们的 `ipq6018-*.dtb` 在 `else`（大块）分支里。本基线 `target/linux/ipq60xx/config-5.4`
  是 `# CONFIG_IPQ_FLASH_16M_PROFILE is not set`，所以生效的是大块那一份，登记位置正确。
- 实测（2026-12-13，走代理取到基线 `arch/arm/boot/dts/Makefile`，1406 行）：
  插入点第 883 行、diff 只加 1 行、二次运行跳过；`verify-kernel-config.sh` 另有一道
  「dtb 是否真的编出来」的检查（`arch/arm/boot/dts/ipq6018-ax5.dtb`），把登记错分支这类
  问题在 CI 里直接暴露出来。
- 32 位跳板写法（对齐基线自带的 `ipq5018-*.dts`）：
  `#include <arm64/qcom/ipq6018-ax5.dts>` + 同目录 `"ipq6018.dtsi"`；
  `<arm64/...>` 靠内核的 `-I scripts/dtc/include-prefixes` 解析，同目录 `ipq6018.dtsi` 由基线内核树自带。

## 六、第二次云编译复盘（2026-12-13，第二次 CI）

平台族符号补齐后重跑，构建推进得更远，但仍没到镜像阶段。两个新现象都属「上一轮被掩盖」：

**1. `syncconfig` 只报第一个 NEW，别只补一个**

- 现象：这次卡在 `Connection tracking extension for dscp remark target
  (NF_CONNTRACK_DSCPREMARK_EXT) [N/y/?] (NEW) aborted!`，不再是 `ARCH_MULTI_V4`。
- 关键判据：整段 `--syncconfig` 输出里 `(NEW)` **只有 1 处**——`conf` 一遇到未落定符号就立即
  abort，所以**每次只暴露一个**。补一个就重跑一轮，是典型的打地鼠。
- 一次列全的办法：在内核目录里经由**内核自己的 make** 跑 `make ARCH=arm listnewconfig`
  —— 不要直连 `scripts/kconfig/conf`：缺 make 才会导出的 `srctree`/`SRCARCH` 会让 Kconfig 把
  `arch/$SRCARCH/Kconfig` 解析成自包含的 `arch//Kconfig`（第 36 节有完整复盘）。
  （本次已接入 `verify-kernel-config.sh`，会打印 `== 内核符号落定检查（NEW）==` 并列出全部；
  该探测也已改为经内核 make 运行。）
  凡列出的符号，逐条补进 `overlay/target/linux/ipq60xx/ipq60xx_32/config-default` 末尾。
- 为什么这些符号没有值：它们只存在于基线自带的内核树（`qca/src/linux-5.4`，含高通私有补丁），
  `target/linux/generic/config-5.4`（上游 OpenWrt 版）与 `target/linux/ipq60xx/config-5.4`
  都没有对应条目。
- 顺带确认合并链路：`Kernel/Configure/Default` 只把 `generic/config-5.4` → `ipq60xx/config-5.4`
  → `ipq60xx_32/config-default` 三份**内核配置**合并成 `.config.target`（`scripts/kconfig.pl`），
  **不做** `oldconfig`；随后编译时 `make` 才触发 `syncconfig`。所以 .config 不完整就必然 abort。
- 已用基线同款 `kconfig.pl` 实跑验证：补进 `config-default` 的 `# CONFIG_... is not set`
  在两步合并（`+ +` 与 `m+ +`）之后都留在 `.config` 里，注释行被安全跳过、无告警。

**2. 登记脚本丢了可执行位 → 静默跳过（比报错更麻烦）**

- 现象：云端「铺入 overlay」那一步**只打印两行**（`全量铺入…`、`完成…`），
  但 `记录基线指纹` 一步随即 `::warning::内核树 Makefile 里没登记 ipq6018-ax5.dtb`。
  DTS 三个文件都进去了，唯独 `Makefile` 里那一行没加。
- 根因：早前登记调用写成 `[ -x "$SELF_DIR/patch-vendor-tree.sh" ] && "$SELF_DIR/patch-vendor-tree.sh" …`。
  而仓库文件经 **GitHub 网页上传 / 某些检出方式**推送时会**丢可执行位**，
  `-x` 判定为假 ⇒ 整段登记被静默跳过（不报错，最容易漏看）。
- 本地已复现：把脚本 `chmod -x` 后跑 `apply-overlays.sh`，输出与云端一字不差。
- 修法：改按 `-f`（存在性）判定，并用 `bash "$SELF_DIR/patch-vendor-tree.sh"` 显式解释执行；
  另在工作流里加 `chmod +x scripts/*.sh 2>/dev/null || true` 兜底。
  凡是仓内脚本互相调用，一律别依赖可执行位。

## 七、阶段一刷机后的启动卡点（2026-12-13，真机串口）

`factory.ubi` 刷进去了、UBI 卷也挂上了，但 U-Boot 不进内核、掉回命令行。

**现象**

- `ubi0: attached mtd1 … user volume: 3`——kernel / ubi_rootfs / rootfs_data 三卷都在，卷名也对；
- `Read 0 bytes from volume kernel to 44000000`，紧接 `No size specified -> Using max size (3936256)`；
- `Config not available`，随后回到 `IPQ6018#`。

**别被 `Read 0 bytes` 骗了：它不是「读到 0 字节」**

- U-Boot 的 `ubi read` **先按请求长度回显**一句 `Read %lld bytes from volume %s to %lx`，没给长度就回显 0；
  真正的长度由随后那句 `No size specified -> Using max size (%lld)` 给出（`common/cmd_ubi.c` 的
  `ubi_volume_read`，参数是 `vol->used_bytes`）。所以本机 `kernel` 卷有 **3936256** 字节，
  **卷里有内容**，「kernel 卷是空的」这个方向从一开始就排除了。
- 手动 `ubi read 0x44000000 kernel` 报 `Volume kernel not found!` 是**操作顺序**造成的：前一步
  `ubi part rootfs` 已经把 UBI 卸掉了（本机分区名是 `fs`，不是 `rootfs`；正确是 `ubi part fs`），
  卸下之后再找卷必然找不到。这不是卷的问题。

**根因：FIT 的 configuration 节点名**

- 真卡点是 `Config not available`：U-Boot（高通那套 `config_select`）按**板名**去挑 FIT 的
  `/configurations` 节点，挑不到就打印这句并停住（不是 `default` 回退那条路径）。
- 基线自带 `scripts/mkits.sh` 把 `-c` 解析进 `CONFIGDEF` 后**从未使用**（`c ) CONFIGDEF=$OPTARG;;`
  之后没有任何引用），于是 `include/image.mk` 里
  `-c $(if $(DEVICE_DTS_CONFIG),…,"config@1")` 传的配置名**全部落空**，FIT 里只剩 `config@1`。
- 修法：本仓 overlay 覆盖一份 `scripts/mkits.sh`，在 for 循环里补一行
  `[ -n "$CONFIGDEF" ] && CONFIG_ID="${CONFIGDEF#config@}"`（与参考工程 `xmb505/ax5-32bit-wrt`
  的同名补丁一致）。这样 `-c "config@cp03-c1"` 生效，镜像里出现
  `/configurations/config@cp03-c1` 且 `default` 指向它。
- 判据：`grep -a 'config@cp03-c1' <build_dir>/…/fit-ax5-nand.itb` 命中；
  `verify-kernel-config.sh` 已加「FIT 配置节点名」一项自动校验（`itb` 优先，无则看 `its`；
  两者都没到就 `[skip]`）。

**还差一步真机确认**

- 目标是 `cp03-c1`——这是沿用参考工程的值，**尚未在真机上验证过**。若重刷后仍报
  `Config not available`，就把**原厂能用固件**的配置节点名对齐：刷回原固件后，在它的 U-Boot 命令行里
  `ubi part fs` → `ubi read 0x44000000 kernel` → `fdt print /configurations`，把输出的配置节点名发回来，
  改 `overlay/target/linux/ipq60xx/image/Makefile` 里的 `-c` 一处字符串即可。

## 八、第三次云编译复盘：镜像阶段 Permission denied（2026-12-13，第三次 CI）

这一轮前面全过了，卡在**最后一步**——生成 FIT 时执行 `scripts/mkits.sh` 被拒。

**现象**

- 时间线：15:40 起构建，16:04:09 在 `make -C image compile install` 阶段失败，`exit code 2`。
- 结尾几行：
  `.../qsdk-ax5-src/scripts/mkits.sh -D ipq6018-ax5 … -c "config@1" …`
  → `bash: line 1: .../qsdk-ax5-src/scripts/mkits.sh: Permission denied`
  → `make[5]: *** [Makefile:142: kernel_prepare] Error 126` → 一路冒到 `world` 失败。
- 这不是「编译挂了」：内核、`zImage`/`Image`/`Image.gz`/`Image.lzma` 都编出来了，
  `ipq6018-ax5.dtb` 也编出来了，`verify-kernel-config.sh` 里内核符号落定（NEW）、ARM 平台族、
  设备树登记全 `[OK]`。只差生成 FIT 这一跳。

**根因：又是可执行位丢失，这次是 `scripts/mkits.sh`**

- `include/image.mk` 的 `Image/BuildKernel/MkFIT` 宏是**直接以路径执行**脚本
  （`$(TOPDIR)/scripts/mkits.sh …`），不做解释器回退，所以该文件必须带 `+x`。
- 本仓 overlay 覆盖了一份 `scripts/mkits.sh`（让 `-c` 生效，见第七节），
  `apply-overlays.sh` 用 `rsync -a` 铺进源码树——`rsync -a` 保留源权限，而 overlay 源文件经
  **网页上传 / 某些检出方式**推到 GitHub 后丢掉 `+x`，铺进树里就是 644 ⇒ 执行被拒。
- 之前工作流里的 `chmod +x scripts/*.sh` 只覆盖**仓库根**的 `scripts/`，管不到 overlay 下、
  更管不到铺进源码树后的 `<树>/scripts/mkits.sh`。

**修法（本仓已改）**

- `apply-overlays.sh` 铺入后，遍历 overlay 下所有 `*.sh`，按目标树内**是否存在**补 `chmod +x`
  （不依赖 overlay 源权限位）；日志里会打印 `补执行位：scripts/mkits.sh`。
- 工作流「铺入 overlay」一步的兜底 chmod 扩到 `overlay/scripts/*.sh`，并在铺完后对
  `$QS/scripts/mkits.sh` 再显式补一次。
- `build.sh` 在 `cd "$TREE"` 后对缺 `+x` 的 `scripts/mkits.sh` 再兜一次（防手工跳步）。
- `build.yml` 自检新增一条：断言 `apply-overlays.sh` 含补位逻辑、`overlay/scripts/mkits.sh` 存在，防回归。

**判据**

- 本地：`bash scripts/apply-overlays.sh --tree <源码树>` 后，`test -x <树>/scripts/mkits.sh` 为真。
- 云端：日志里出现 `补执行位：scripts/mkits.sh`；不再出现 `Permission denied / Error 126`。

**注**：即便用 `git push`（本地已 `chmod +x`），git 会把 755 记成 mode `100755`、检出即带 `+x`；
但网页上传 / 拖拽会丢，所以流程兜底不能省。

## 九、第四次真机串口：进内核后静默 —— 原判「串口驱动没编」已更正（2026-12-14）

第三次云编译通过、产物收窄为仅 AX5 后，`factory.ubi` 刷机启动，U-Boot 这一侧**全部成功**，
问题第一次落到「跳进内核之后」。

**现象（串口）**

- UBI 正常：`attached mtd1`、72 MiB、3 个用户卷；从 `kernel` 卷读出 **3936256 字节**。
- FIT 正常：`Using 'config@cp03-c1' configuration`，kernel@1 + fdt@cp03-c1（**ipq6018-ax5.dtb**）
  crc32/sha1 校验 OK；解压 OK、设备树装载 OK。
- 打完 `Starting kernel ...` 之后**再无任何字符**，串口静默。

**先排除两个误判**

- `Read 0 bytes from volume kernel` **不是读到空**：那是 U-Boot `ubi read` 未给长度时的前置回显，
  真正长度看紧随的 `Using max size (3936256)`；卷有内容。
- `Config not available` 已随 `config@cp03-c1` 修复消失，本轮 FIT 配置选择成功。

**原判（已更正）**

- 当时怀疑「32 位配置里一个串口驱动都没开」，据此在 `ipq60xx_32/config-default` 补了
  `ARCH_QCOM`/`SERIAL_MSM`/`SERIAL_MSM_CONSOLE`/`SERIAL_CORE(_CONSOLE)`/`SERIAL_EARLYCON`/
  `TTY`/`VT`/`VT_CONSOLE`。

**更正（2026-12-14，逐项核对上游配置后）**

- 这批符号除 VT 外**全部与上游重复**，串口驱动本来就编进去了：
  - `target/linux/ipq60xx/config-5.4` 已有 `ARCH_QCOM=y`、`SERIAL_MSM=y`、
    `SERIAL_MSM_CONSOLE=y`、`SERIAL_CORE=y`、`SERIAL_CORE_CONSOLE=y`、`SERIAL_EARLYCON=y`；
  - `target/linux/generic/config-5.4` 已有 `TTY=y`，并显式写上 `# CONFIG_VT is not set`。
- 所以「console 没挂上」的旧结论不成立，`ttyMSM0` 本来就注册得出来。
- 唯一实质改动是 `CONFIG_VT=y` + `CONFIG_VT_CONSOLE=y`：它把上游「VT 关闭」翻成打开，
  在 `CONFIG_EXPERT=y` 之下展开 VT 子菜单、引出 `CONSOLE_TRANSLATIONS` 这个 (NEW) 符号，
  直接导致**第五次云编译**在内核 syncconfig 处中止（见第十节）。
- 已把整段补值从 `config-default` 删除，恢复 `# CONFIG_VT is not set`；
  `verify-kernel-config.sh` 相应去掉 VT/VT_CONSOLE 这两项检查，保留串口驱动符号检查。

**「启动后静默」的真正下一步（尚未定论）**

- 驱动与 console 都在，静默需另找原因，优先方向：
  - 核对 DTB 里 `serial0` 指向的 UART 是否就是 U-Boot 控制台那一个（U-Boot 打的是
    `serial@78B1000`）；`console=ttyMSM0` 取的是「第一个注册的 msm 端口」，顺序不对就出到别的口。
  - 核对 32 位板级 DTS 的写法：`arch/arm/boot/dts/ipq6018-ax5.dts` 现在是
    `#include <arm64/qcom/ipq6018-ax5.dts>` + `#include "ipq6018.dtsi"`，同时引入 arm 与
    arm64 两套 `ipq6018.dtsi`，需确认生成的 DTB 里 UART/时钟节点正确。
  - 对照那份「能正常使用的 QSDK 5.4 固件」：进系统 dump `/proc/device-tree`（或 `/sys/firmware/fdt`）
    与 bootargs，比对 serial 节点、alias、时钟。

## 十、第五次云编译复盘：内核 syncconfig 又 (NEW) aborted（2026-12-14，第五次 CI）

**现象**

- 校验段里「内核符号落定检查（NEW）」「ARM 平台族」「32 位串口 console」全 `[OK]`，
  但构建 `exit code 2`；日志尾部为
  `Enable character translations in console (CONSOLE_TRANSLATIONS) [Y/n/?] (NEW) aborted!` →
  `make[7]: *** [scripts/kconfig/Makefile:73: syncconfig] Error 1` → … → `world Error 2`。

**根因**

- 第九节那次「串口补值」把 `CONFIG_VT=y`/`CONFIG_VT_CONSOLE=y` 加进了 config-default，
  把通用配置里的 `# CONFIG_VT is not set` 翻成打开。`CONFIG_EXPERT=y` 时 VT 子菜单可见，
  于是多出一个从未落定的 `CONSOLE_TRANSLATIONS`，syncconfig 一问即中止。

**为什么「NEW 检查」报了假绿**

- 旧实现用 `conf --listnewconfig` 的输出做格式匹配；**输出格式随版本 / 环境变化**，
  且当时没有把 Kconfig 求值所需的 ARCH 等环境完整复现，等于没真正枚举到 NEW。
- 已改为「集合差」：复制 `.config` 到临时文件 → `KCONFIG_CONFIG=<tmp> conf --olddefconfig`
  把 NEW 按默认值补进临时文件 → 与原 `.config` 做符号集合差，差出来的就是全集。
  不解析任何子命令的输出格式，也绝不动真正的 `.config`。
- 再补一条（2026-12-17，见第 36 节）：上述「集合差」当时仍是**直连 `scripts/kconfig/conf`** 实现的，
  依旧缺 make 才会导出的 `srctree`/`SRCARCH` ⇒ conf 一执行就非 0、又被 `|| true` 吞掉，
  临时 `.config` 原封不动 ⇒ 差集恒为空 ⇒ **依旧假报「无 NEW」**。现已改为经内核自己的 make
  跑 `olddefconfig`，并把「探测未能完成」独立报 `[FAIL]`，不再与「无 NEW」混为一谈。

**根因之外：为什么一直「一次一个」**

- 目标内核的配置流程（`include/kernel-defaults.mk` 的 `Kernel/Configure/Default`）
  合并完三份配置**不跑 oldconfig**，直接进 build 由 `conf --syncconfig` 复核；
  而 QSDK 内核树带高通私有符号，天然比这三份配置多出若干项。
- 对比：同一棵树的**工具链内核头**构建会跑 `yes '' | make oldconfig`，所以它从不在此翻车。

**根治：给内核配置阶段补一步自动落定**

- 新增 `scripts/patch-kernel-config-stage.sh`：在上述文件里以「计算 vermagic 的那一行」为锚点，
  定点插入 `$(KERNEL_MAKE) olddefconfig`（失败回退 `yes "" | $(KERNEL_MAKE) oldconfig`），
  位置在 `.config` 就位之后、vermagic 之前；幂等、锚点缺失即报错。
- `apply-overlays.sh` 收尾自动调用它，并断言标记已写入；`build-full.yml` 记录指纹时再断言一次。
- 从此 QSDK 再加私有符号也不会中止——新符号按 Kconfig 默认值补齐，已显式赋值的符号不受影响。

**判据**

- 云端：不再出现 `(NEW) aborted!`；校验段「内核符号落定检查（NEW）」与「内核配置阶段注入」均 `[OK]`。
- 产物：应出现 `*squashfs-factory.ubi` 与 `vmlinux`/`fit-uImage.itb` 等。

## 十一、真机「刷完 ubi、`Starting kernel ...` 之后串口零输出」

**现象**

- U-Boot 全链路正常：`nand erase/write` 写入 ubi 分区 → 重启后 `ubi0: attaching mtd1`（72 MiB、3 卷）
  → kernel 卷读到 3936256 B → FIT `config@cp03-c1` 校验 crc32+sha1 OK → gzip 解压 OK
  → `Loading Device Tree` OK → `Starting kernel ...`。
- 之后**串口完全静默，且不重启**（没有 PBL/SBL1 重来）。两份不同内核的日志（kernel crc32 分别为
  `02a9c8f6`、`1ed027d8`）表现一致，稳定复现。

**排除项（逐条核对，不是估算）**

- 刷写位置/形态：写入 `0x1180000`（= 72 MiB ubi 分区起点），重启后 ubi 正常挂载、卷与 FIT 全部校验通过 → 不是刷错位置、不是镜像截断。
- 串口选路：SoC 层 `ipq6018.dtsi` 里 6 路 UART 全部 `status = "disabled"`；板级只 enable `&blsp1_uart3`
  （`0x78b1000`，正是 U-Boot 在用的 `serial@78B1000`）；`serial0` 别名由板级 dtsi 指向它；
  `console=ttyMSM0` 与 `SERIAL_MSM`（注册 `ttyMSM`）一致 → 不存在「console 打到别路 UART」。
- FIT 配置名：日志出现 `Using 'config@cp03-c1' configuration` → `overlay/scripts/mkits.sh` 的 `-c` 补丁已生效。
- 设备树内容：与参考工程 `xmb505/ax5-32bit-wrt` 的三份 DTS/dtsi **逐字一致**。

**根因：32 位内核没有任何架构定时器驱动**

- SoC 设备树里定时器节点是 `timer { compatible = "arm,armv8-timer"; ... }`，4 个 CPU 的
  `enable-method` 都是 `"psci"`。
- `drivers/clocksource/Makefile` 只用 `obj-$(CONFIG_ARM_ARCH_TIMER)` 决定是否编 `arm_arch_timer.o`；
  而 `ARM_ARCH_TIMER` **无 prompt**，只能由 `arch/arm/Kconfig` 的 `HAVE_ARM_ARCH_TIMER`
  （`bool "Architected timer support"`，`depends on CPU_V7`）通过 `select` 给出。
- 全树检索 `select HAVE_ARM_ARCH_TIMER`：`arch/arm/Kconfig` 里**只有 `ARCH_VIRT`**；
  `arch/arm/mach-qcom/Kconfig` 里**只有 `ARCH_MSM8974`**——`ARCH_IPQ6018` 不 select 它。
- 而 `target/linux/generic/config-5.4` 又显式写着 `# CONFIG_HAVE_ARM_ARCH_TIMER is not set`，
  子目标 `config-default` 若照抄这一行，就把它钉死在 n。
- 结果：内核没有 clocksource / clockevent，在 `console_init()` **之前**就停住——printk 只进缓冲区，
  串口一行都不出，也不会 panic（因此不重启）。`# CONFIG_DEBUG_LL is not set` 让早期输出也彻底不可见。
- 64 位不受影响：arm64 侧默认带架构定时器。这正是「64 位能编能用、32 位一进内核就死」的原因。
- 同理 `ARM_PSCI`：`arch/arm/kernel/psci_smp.c` 由它控制，关掉后 DT 的 `enable-method = "psci"`
  无人认领，只能单核跑。

**修法与判据**

- `ipq60xx_32/config-default` 里显式覆盖两个上游取值：`CONFIG_HAVE_ARM_ARCH_TIMER=y`、`CONFIG_ARM_PSCI=y`
  （上游 generic 给的是 not set，这一项属于「上游有值但不是我们要的值」，必须显式改）。
- `ipq6018-ax5.dts` 的 `bootargs` 追加 `earlycon ignore_loglevel`：`msm_serial.c` 有
  `OF_EARLYCON_DECLARE(msm_serial_dm, "qcom,msm-uartdm", ...)`，`earlycon` 单独给出时会走
  `/chosen/stdout-path`，即便 console 还没注册也能打印早期日志——万一根因不止一处，这条能立刻暴露。
- 云端判据：`scripts/verify-kernel-config.sh` 新增 4 项（`HAVE_ARM_ARCH_TIMER`、`ARM_ARCH_TIMER`、
  `GENERIC_CLOCKEVENTS`、`ARM_PSCI`）应全部 `[OK]`。
- 真机判据：`Starting kernel ...` 之后应开始有内核日志；即便仍有问题，也会出现
  `earlycon` 打出的早期输出可定位。

## 十二、真机进内核后 panic 重启；U-Boot 内置默认环境顶掉了设备树 bootargs（2026-12-14）

架构定时器补上后，真机第一次**进了内核**：`Booting Linux` 起有完整日志、4 核全部起来、
`arch_timer: cp15 and mmio timer(s) running at 24.00MHz`、`ttyMSM0` console 在 0.745s 生效。
但约 1.8s 处内核 panic，`Rebooting in 5 seconds..`（`panic_timeout=5`）后重启。

**现象**

- panic 正文（`Kernel panic - not syncing: …`）在粘贴时连同头部一起被裁掉，只剩 `CPU0: stopping`
  与栈回溯，所以**原因行缺失**——定位下一步卡在这里。
- 栈回溯之后的 `Couldn't get reading for sensor 4/5/8/14` 与 `The reading for sensor 7/13/15 is 0x…`
  出现在 `Rebooting in 5 seconds..` **之前**，更像另一个 CPU 上 deferred probe 的缓冲被 panic 路径
  一并刷出，不能当成 panic 正文来读。

**实测：设备树 bootargs 被 U-Boot 顶掉**

- 内核打印的 `Kernel command line` 是
  `console=ttyMSM0,115200n8 ubi.mtd=rootfs root=mtd:ubi_rootfs rootfstype=squashfs rootwait swiotlb=1 coherent_pool=2M`。
- 它**不等于**本仓 `ipq6018-ax5.dts` 的 `chosen/bootargs` 写的那串：`earlycon`、`loglevel`、`init=`
  都没了，根设备也换成了 `root=mtd:ubi_rootfs`。
- 机制：本机 U-Boot 日志有 `*** Warning - bad CRC, using default environment`，`bootargs` 取的是
  **编译进引导程序的内置默认值**；U-Boot 的 fdt fixup 在环境变量 `bootargs` 非空时把
  `/chosen/bootargs` **整段替换**，只把 `/chosen/bootargs-append` 追加到命令行末尾。
  实测 `swiotlb=1 coherent_pool=2M` 来自追加段、其余来自 U-Boot 默认值，与这条机制吻合。
- 结论：**设备树里的主 `bootargs` 在本机永远不会生效**；必须落地的东西只能写 `bootargs-append`，
  或在 U-Boot 里改环境（见文末）。

**这不是「参数掉光」**

- U-Boot 默认那段自带 `ubi.mtd=rootfs`、`rootfstype=squashfs`、`rootwait`，根挂载三件套并没丢；
  与本仓 README 记录的口径相比只差根设备写法（`root=mtd:ubi_rootfs` 对 `/dev/ubiblock0_1`）。

**本仓的处理**

- `ipq6018-ax5.dts`：`chosen/bootargs` 补全为自洽的一套（U-Boot 环境被清空时保底）；
  同时在 `bootargs-append` 里把根设备口径**定死**为 `root=/dev/ubiblock0_1 rootfstype=squashfs rootwait`
  （追加段排在最后、同名参数后到者为准，必然覆盖 U-Boot 默认值），并带上 `earlycon ignore_loglevel`。
- `ipq6000-xiaomi.dtsi`：删掉重复的 `bootargs-append`，避免同一属性两处定义、生效归属不清。
- `verify-kernel-config.sh`：新增「根挂载（UBI / ubiblock / squashfs）」一节，断言
  `CONFIG_MTD_UBI=y`、`CONFIG_MTD_UBI_BLOCK=y`、`CONFIG_SQUASHFS=y` —— 这三项是
  `root=/dev/ubiblock0_1` 成立的前提，缺了就在云端直接失败，不拖到刷机之后。

**下一步需要的信息**

- panic 正文那一行；若下一轮仍 panic，请把**从 `Starting kernel ...` 起的整段日志**发全，别裁中段。
- 另一条独立路径：在 U-Boot 提示符下 `printenv bootargs` 看内置默认值；必要时
  `setenv bootargs` 后再 `saveenv`（顺带修掉 bad CRC），让设备树那段重新生效。

---

### 十三、`UBI error: cannot open mtd rootfs, error -2`：UBI 分区名是 fs，不是 rootfs（第十二节作废）

2026-12-14 11:14 拿到**从 PBL 到等待根设备的完整日志**后，第十二节「panic + 参数被顶掉导致根挂不上」
的推测被证据推翻：内核根本没有 panic，而是干净地停在等待根设备；真正的错只有一行。

**实证根因（逐行）**

- `[1.323447] UBI error: cannot open mtd rootfs, error -2`：`-2` 即 `ENOENT`。内核按
  命令行 `ubi.mtd=rootfs` **按名字**找 MTD 分区，但本机 SMEM 分区表里这个 UBI 分区叫
  **`fs`**（与早前 U-Boot 里 `ubi part rootfs` 卸掉、`ubi part fs` 成功是同一事实），UBI 没 attach。
- `[1.334215] Waiting for root device /dev/ubiblock0_1...` 之后无限等待：UBI 没起来，
  `ubiblock0_1` 永不出现；且 ubiblock 默认不自动给卷建块设备。这是第十二节把根设备改成
  `/dev/ubiblock0_1` 引入的**错误方向**。
- 旁证：命令行里同时存在两个 `root=`（内置 `root=mtd:ubi_rootfs` + 追加 `root=/dev/ubiblock0_1`），
  内核取后者，于是去等那个不会出现的 ubiblock。

**为什么 `root=mtd:ubi_rootfs` 才是对的**

- 这是 OpenWrt/QSDK 对内核 `prepare_namespace` 的专有处理：`root_device_name` 以 `mtd`/`ubi`
  开头时走特殊挂载路径，由**已 attach 的 UBI 按卷名 `ubi_rootfs` 挂根**，不经过 `name_to_dev_t`，
  也不依赖 ubiblock 块设备。本机三个 UBI 卷正是 `kernel / ubi_rootfs / rootfs_data`。
- 上游 5.4/6.18 主线内核本身没有这条解析，是 OpenWrt target patch 提供；本 QSDK 基线沿用该写法
  （U-Boot 内置默认值就是它）。

**本仓的最终处理**

- `ipq6018-ax5.dts`：
  - 主 `bootargs` 保底段改为 `console=ttyMSM0,115200n8 ubi.mtd=fs root=mtd:ubi_rootfs rootfstype=squashfs rootwait`；
  - `bootargs-append` 只追加 `swiotlb=1 coherent_pool=2M ubi.mtd=fs earlycon ignore_loglevel`，
    **不再覆盖 root=**（沿用内置的 `mtd:ubi_rootfs`）。
- 两个 `ubi.mtd=` 并存是安全的：`drivers/mtd/ubi/build.c` 的 `ubi_init_attach()` 对命令行里
  每个 `ubi.mtd` 逐个 `open_mtd_device()`；UBI 编进内核（非模块）时，单个打开失败只
  `pr_err(...cannot open mtd...)` 后 `continue`，不中止。因此会先打一行 rootfs 的 `error -2`、
  再由 fs 成功 attach，该行无害。
- `verify-kernel-config.sh`：「根挂载」节只硬校验 `CONFIG_MTD_UBI=y`、`CONFIG_SQUASHFS=y`，
  **删掉**上一版错误要求的 `CONFIG_MTD_UBI_BLOCK`；设备树登记块内新增 bootargs 断言——
  出现 `ubiblock0_1` 赋值即 FAIL，含 `ubi.mtd=fs` 才 OK。

**真机验收**

- 启动日志中 `cannot open mtd rootfs, error -2` 之后应紧跟 `UBI: attaching mtd1` /
  `UBI: attached` 与 `ubi0:rootfs` 之类卷挂载，随后进入 userspace，不再卡在 Waiting for root device。
- 想彻底去掉那行无害报错，可在 U-Boot 里
  `setenv bootargs 'console=ttyMSM0,115200n8 ubi.mtd=fs root=mtd:ubi_rootfs rootfstype=squashfs rootwait'`
  后 `saveenv`（顺带修掉 bad CRC）；不改也能正常启动。

> **本节（第十三节）结论作废。** 见第十四节：`ubi.mtd=1` 同样失败（error -19），证明
> 根本不是分区名问题，而是 32 位内核没编 SMEM 分区解析器、一个 MTD 分区都没建出来。

---

### 十四、NAND 整片识别但无任何分区：32 位内核没编 SMEM 分区解析器（第十三节作废）

2026-12-14 11:54 按第十三节建议做「零成本验证」（`ubi.mtd=1` 按编号 attach），新日志把
「分区名是 fs」彻底证伪，定位到真正根因：**32 位内核只认出整片 NAND，没有建任何 MTD 分区。**

> **更正（务必先读）**：本节早前写成「缺 `CONFIG_MTD_QCOMSMEM_PARTS`（`drivers/mtd/parsers/qcomsmempart.c`）」，
> 那是错的。实测这棵 5.4 内核树里**没有** `qcomsmempart.c`（该路径 404），
> `drivers/mtd/parsers/Kconfig` 里也没有 `CONFIG_MTD_QCOMSMEM_PARTS` 的定义。
> kconfig 对**未定义符号**的处理是**静默丢弃**——写进 `config-default` 也进不了 `.config`，
> 云端校验因此报「`CONFIG_MTD_QCOMSMEM_PARTS=y` 缺失」。
> 结论：符号名、源文件名、compatible 三样都必须以**本树实际存在的**为准，别照抄别的内核版本。

**实证根因（逐行）**

- NAND 控制器与芯片正常：`[0.577] nand: ESMT GD9FS1G8F2A`、`128 MiB, SLC, erase 128KiB, page 2048`，
  说明 DTS 里 `qpic_nand` / `nand@0` 的 ECC 与总线参数都生效了。
- 但这行之后**没有**「N partitions found」/「Creating N MTD partitions」任何一条。
- 命令行 `ubi.mtd=1 root=mtd:ubi_rootfs ...`（按**编号**）→
  `[1.325] UBI error: cannot open mtd 1, error -19`（`-19` = `ENODEV`，mtd1 这个编号根本不存在）；
  设备树追加段又带来 `ubi.mtd=rootfs`（按**名字**）→
  `[1.330] UBI error: cannot open mtd rootfs, error -2`（`-2` = `ENOENT`）。
  编号、名字两条路都打不开，只能是分区层不存在，与「分区名叫什么」无关。
- U-Boot 侧却是好的：启动即打印 `smem ram ptable found: ver: 2 len: 4`，且能
  `ubi0: attached mtd1 ... 3 user volume`（kernel / ubi_rootfs / rootfs_data）。即 SMEM 分区表
  由固件放在共享内存里、U-Boot 读得到；缺的是**内核侧**去解析它的解析器。

**为什么同一张表，U-Boot 读得到、内核读不到**

- 分区解析链（内核 5.4）：`mtd_device_register()`（宏）→ `mtd_device_parse_register(types=NULL)`
  → `parse_mtd_partitions()` 默认只试 `cmdlinepart` / `ofpart`；`ofpart` 拿设备树 `partitions`
  子节点的 `compatible` 去各解析器的 `of_match_table` 里找匹配者。
- 本树**一个 SMEM 解析器都没注册**，`compatible` 谁都匹配不上 → `ofpart` 返回 0 分区 →
  整片 NAND 认得出，`/proc/mtd` 里一个分区都没有，UBI 自然无从 attach。
- 可用的解析器是 QCA 自家的（与本镜像同源，见基线
  `target/linux/ipq806x/patches-4.14/0031-mtd-add-SMEM-parser-for-QCOM-platforms.patch`）：
  - 源文件 `drivers/mtd/parsers/qcom_smem_part.c`（本仓 `overlay/` 原样铺入，**未改一行**）；
  - 开关 **`CONFIG_MTD_QCOM_SMEM_PARTS`**（`depends on QCOM_SMEM`，`QCOM_SCM` 由它 select）；
  - 运行时 `qcom_smem_get(SMEM_HOST_APPS, 9)` 读分区表，并用 SMEM 项 421（flash type，NAND=2）、
    424（block size，须等于 NAND 的 `erasesize` 128 KiB）核对启动盘；
  - 解析器注册名 `qcom-smem`，`of_match_table = "qcom,smem"`。
- 两侧读的是同一张表：U-Boot 侧 `arch/arm/cpu/armv7/qca/common/smem.c` 读的也是项 9
  （magic `0x55ee73aa` / `0xe35ebddb`、version、len）与项 421 / 424，所以「表是好的」这条结论可靠。

**只铺源文件不够：还得把解析器接进 Kconfig 与 Makefile**

这棵树里 `drivers/mtd/parsers/` 下的每个解析器都是「Kconfig 里一个 config + Makefile 里一行 obj」
成对存在。只把 `qcom_smem_part.c` 拷进去，它不会被编译（等于没编）。所以本仓的处理是**两处定点登记**
（`scripts/patch-vendor-tree.sh`，内核树里的文件不能整份覆盖，只能定点插入）：

- `drivers/mtd/parsers/Makefile`：在 `routerbootpart.o` 那行之后插入
  `obj-$(CONFIG_MTD_QCOM_SMEM_PARTS) += qcom_smem_part.o`；
- `drivers/mtd/parsers/Kconfig`：末尾追加 `config MTD_QCOM_SMEM_PARTS`（`tristate`，
  `depends on QCOM_SMEM`）。追加前先自检该文件 `if/endif`、`menu/endmenu` 配平，避免插进未闭合的条件块。
- 两处都定点、幂等（重复执行跳过）、锚点缺失即报错退出、落盘前自检行数与出现次数。

**本仓最终处理**

- `ipq60xx_32/config-default` 写 **`CONFIG_MTD_QCOM_SMEM_PARTS=y`**（`QCOM_SMEM` / `QCOM_SCM` 经
  select 自动满足，校验脚本一并断言，防被别处关掉）。旧版那条 `CONFIG_MTD_QCOMSMEM_PARTS` 已删除。
- 设备树 `ipq6000-xiaomi.dtsi` 改为 `partitions { compatible = "qcom,smem"; }`：早前照抄的
  `"qcom,smem-part"` 是 mainline 解析器的名字，**这棵树里匹配不上任何人**。
- `ipq6018-ax5.dts` 的 `bootargs` 与 `bootargs-append` 分区名**改回标准 `rootfs`**（删掉 fs）；
  追加段不再重复 `ubi.mtd`，也不另写 `root=`，避免三段拼接里两个 `root=` 互相覆盖。
- 命令行拼接机制在此更正：实测最终命令行是
  「`setenv bootargs` + chosen `bootargs` + chosen `bootargs-append`」三段拼接、同名参数后到者为准，
  **不是**早前说的「环境变量整段替换」。
- `verify-kernel-config.sh`：根挂载节改为断言 `MTD_QCOM_SMEM_PARTS / QCOM_SMEM / QCOM_SCM`，
  并新增一节核对「源文件 / Kconfig / Makefile / DTS compatible」**四处一致**（解析器
  `of_match_table` 与设备树 `partitions` 的 `compatible` 逐字比对）。
- `apply-overlays.sh` 登记后就地断言：`dts/Makefile` 有 `ipq6018-ax5.dtb`、`parsers/Makefile` 有
  obj 行、`parsers/Kconfig` 有 config 块、全量模式还要求 `qcom_smem_part.c` 在位；任缺一处直接失败。

**真机验收**

- 重编刷机（这次必须重编，加的是编进内核的解析器，靠 `setenv` 绕不过）后，`nand: GD9FS1G8F2A`
  之后应出现 `N qcom-smem partitions found on MTD device ...` 与
  `Creating N MTD partitions on ...`，随后逐条 `0x...-0x... : "0:SBL1" / ... / "rootfs"` 等；
  再往后 `UBI: attaching mtd?`、`UBI: attached`、挂 `ubi_rootfs`，进入 userspace，
  不再 `Waiting for root device`。
- 进系统后 `cat /proc/mtd` 应能看到多个分区、`cat /proc/cmdline` 含 `ubi.mtd=rootfs`。

---

## 十五、`qcom_smem_part.c` 在 5.4 编不过：`bus_find_device` 的 match 回调签名收紧（2026-12-14）

SMEM 分区解析器真正进内核树参与编译后，暴露第一处 4.14 → 5.4 的 API 债。这是这次全日志里**唯一一处致命错误**，已修。
（来源：`backup/logs_133095791474.zip`）

**现象**

- `10_构建` 里出现：
  `drivers/mtd/parsers/qcom_smem_part.c:124:49: error: passing argument 4 of 'bus_find_device' from incompatible pointer type [-Werror=incompatible-pointer-types]`
- 紧接 `make[8]: *** [.../qcom_smem_part.o] Error 1`，一路冒到
  `make: *** [toplevel.mk:254: world] Error 2`，中止在 `target/linux/install`，还没走到镜像打包。
- 同一次日志里配置阶段是**全绿**的（`Selected subtarget: ipq60xx_32`、
  `[OK] CONFIG_MTD_QCOM_SMEM_PARTS=y`、`[verify-kernel-config] 校验通过`），
  所以这是**编译**阶段的错，不是配置问题。

**根因：同一功能的回调，形参被加了 `const`**

- 报错本身说得很清楚：期望 `int (*)(struct device *, const void *)`，实际传的是
  `int (*)(struct device *, void *)`。
- 那份 `qcom_smem_part.c` 来自 4.14 的 QCA 树，自带
  `static int of_dev_node_match(struct device *dev, void *data)`（原文件第 115 行）当匹配回调。
- 而 5.4 的 `bus_find_device()` 已把第 4 个形参收紧为 `const void *`
  （本基线 `include/linux/device.h` 第 176–178 行），`void *` 版本不再兼容。
- 内核编译带 `-Werror`，这条 `incompatible-pointer-types` 警告直接升级成错误；
  编译单元一挂，`drivers/mtd` 整条链跟着失败。

**修法：删掉自带回调，改用 5.4 内置的按节点查找**

```diff
-static int of_dev_node_match(struct device *dev, void *data)
-{
-	return dev->of_node == data;
-}
-
 static bool is_spi_device(struct device_node *np)
 {
 	struct device *dev;
 
-	dev = bus_find_device(&spi_bus_type, NULL, np, of_dev_node_match);
+	/*
+	 * 5.4 的 bus_find_device() 要求 match 回调为
+	 * int (*)(struct device *, const void *)，4.14 那份自带的
+	 * of_dev_node_match() 用的是 void *，在 -Werror 下必然中止编译；
+	 * 5.4 已内置同功能的 bus_find_device_by_of_node()，直接用它。
+	 */
+	dev = bus_find_device_by_of_node(&spi_bus_type, np);
 	if (!dev)
 		return false;
```

- 全文件只有这一处改动，语义不变，都是按 `of_node` 在 SPI 总线上找设备。
- 判据（已在本基线头文件核实，别照抄别的内核版本）：
  - `include/linux/device.h` 里另有 `bus_find_device_by_of_node(`
    本基线第 200 行 `struct bus_type *bus, const struct device_node *np)`，
    内部就是 `bus_find_device(bus, NULL, np, device_match_of_node)`（第 202 行）。
  - `device_match_of_node(struct device *, const void *)` 在 `drivers/base/core.c` 第 3483 行
    无条件编译，第 3487 行 `EXPORT_SYMBOL_GPL`。
  - 本树里**没有** `of_dev_node_match`（`of.h` / `of_device.h` / `of/base.c` 都查无此符号），
    它只能是这份补丁自带的。
- 用同套原型做过最小复现：旧写法报出与 CI **一字不差**的错误，新写法通过。

**为什么这次才暴露**

- 上一次「成功」那回跑的提交里，`patch-vendor-tree.sh` 只有 5.3 KB、SMEM 命中 0 次，
  解析器根本没进内核树，自然编不到它 —— 那份固件也没有分区表解析能力，真机会卡在等根设备。
- 这次解析器真正进树编译，才把这笔 4.14 的 API 债翻出来。**这是进展，不是倒退。**

**通用经验（与第十四节并列）**

- 从别的内核版本照搬源码时，除了符号名 / 源文件名 / compatible 要以**本树**为准（第十四节），
  **函数签名、结构体成员、形参的 `const` 修饰**同样要以本树头文件为准。
- 这类问题在本基线一律是**硬失败**（`-Werror`），不会静默降级；看到
  `incompatible-pointer-types` 就按「本树头文件里的真实原型」改，不要去动编译选项。

## 十六、分区表读到了却在解析器里空指针崩溃；挂根方式从 `root=mtd:` 改为 ubiblock（2026-12-14，第七次真机）

刷入第十五节修好签名的固件后，内核第一次完整跑起来（识别 Redmi AX5、串口 console、4 核 SMP 都正常），但暴露出两个**连在一起**的根挂载问题，都已修。
（来源：2026-12-14 19:54 PuTTY 全量日志，含 U-Boot `smeminfo` 与一次内核崩溃。）

**进展（先确认好的部分）**

- `Machine model: Redmi AX5`、`earlycon: msm_serial_dm0 at MMIO 0x078b1000`、4 核 PSCI 起来、配置校验全绿。
- SMEM 分区表这次**真的读到了**：`qcom-smem: 分区表已读到 version=4 len=21 ...`（U-Boot 侧也是
  `smem ram ptable found: ver: 2 len: 4`，RAM 表；flash 分区表项是 version 4、21 个分区）。

**坑 1：把 424 项降级为「可选」后，仍无条件解引用它，空指针崩溃**

- 现象：分区表打印之后立刻
  `Unable to handle kernel paging request at virtual address fffffffe`，
  `pc : parse_qcom_smem_partitions+0x128`、`r4: fffffffe`，`Kernel panic`。
- 根因：4.14 原版逻辑里，SMEM 项 421（flash type）/ 424（block size）是**硬门槛**，读不到就
  提前 `return`，所以走到后面 `*smem_blksz` 时该指针必然有效。上一轮为「IPQ6018 不提供 421/424」
  把这两项降级成「读不到就告警、继续」，**却漏改了后面 `size/start * (*smem_blksz)`**：
  读不到 424 时 `smem_blksz` 是 `ERR_PTR(-ENOENT)`，小端 32 位下低 32 位正是 `0xfffffffe`，
  解引用即访问 `0xfffffffe` —— 与崩溃 PC 偏移、r4 完全吻合。
- 修法（只动解析器内部）：
  - 引入本地 `u64 blksz`；读得到 424 用它，并与 `master->erasesize` 比对（不一致告警）；
  - 读不到则 `blksz = master->erasesize`（NAND 上 SMEM flash_block_size 本就等于擦除块；
    本机 U-Boot `smeminfo` 打印 `flash_block_size=0x20000=131072`，与 erasesize 一致）；
  - 后续 `size/offset` 一律乘本地 `blksz`，绝不再解引用错误指针；
  - 顺带按 `len` 做 `1..SMEM_PARTS_MAX` 合法性守卫，并用 `(u64)` 转换后再乘。
- 教训：**「把一个硬门槛改成可跳过」时，必须把所有依赖该门槛副作用（指针已有效）的下游使用点一起改**；
  不能只改 `return`，否则等于把错误指针带到后面才崩。

**坑 2：`root=mtd:ubi_rootfs` 是私有挂根，实证能启动的同源固件走的是 ubiblock**

- 早先 dts 写 `root=mtd:ubi_rootfs`（断言「QSDK 基线原生按 UBI 卷名挂根」），并明文
  「不要再改成 /dev/ubiblock0_1，否则卡在 Waiting」。这次用**实证能启动**的同源固件反查，结论相反：
- 证据（对 `backup/Nwrt-ipq6018-redmi_ax5-ap.bin` 解卷 → 抽 FIT 内核 → `extract-ikconfig`）：
  - 它与本仓同构：`ipq60xx_32` / `arm_cortex-a7_neon-vfpv4` / Linux-5.4.164；
  - 内核配置 **`CONFIG_MTD_UBI_BLOCK=y`**，另含 `CONFIG_MTD_ROOTFS_ROOT_DEV=y`；
  - chosen 只有 `bootargs-append = " root=/dev/ubiblock0_1 swiotlb=1 coherent_pool=2M"`；
  - 内核二进制里有 `ubiblock: device ubiblock%d_%d (%s) set to be root filesystem`，
    说明 init 处理 `root=` 时会**自动建** ubiblock，无需 `ubi.block=` 或预建脚本。
- 卷布局两边一致（U-Boot `smeminfo` 实证）：MTD 分区名 **rootfs**；其 UBI 卷
  vol0=`kernel`、**vol1=`ubi_rootfs`**（squashfs）、vol2=`rootfs_data`。
  `root=/dev/ubiblock0_1` 里的 `0_1` = UBI 设备 0、vol_id 1，正好是 ubi_rootfs。
- 修法（三处一起，缺一仍挂不上）：
  1. `config-default` 加 `CONFIG_MTD_UBI_BLOCK=y`（上游默认关，且与 FASTMAP 互斥；FASTMAP 当前为 n）；
  2. dts 主 bootargs 改为
     `console=ttyMSM0,115200n8 ubi.mtd=rootfs root=/dev/ubiblock0_1 rootfstype=squashfs rootwait`；
  3. `verify-kernel-config.sh` 增加 `MTD_UBI_BLOCK` 硬校验，并把 bootargs 断言从
     「禁止 ubiblock0_1」翻转为「必须同时有 `ubi.mtd=rootfs` 与 `root=/dev/ubiblock0_1`」。
- 早前「ubiblock 默认不自动建块、会卡在 Waiting」的说法作废：那是**没开 `CONFIG_MTD_UBI_BLOCK`**
  时的现象；开了之后内核按 `root=` 自动建块。判据要以**同构、已实机启动**的固件配置为准，
  不能只凭记忆里的内核行为下结论。

**刷机后串口应看到的成功序列（自测点）**

- `Creating 21 MTD partitions on ...` 并列出 `0:SBL1` … `rootfs`（mtd 编号以实际为准）；
- `ubi0: attaching mtdX`（X = 名为 rootfs 的分区）成功；
- `ubiblock: device ubiblock0_1 (...) set to be root filesystem`；
- `VFS: Mounted root (squashfs filesystem) readonly on device 254:1`，随后进入用户态 init。
- 若停在 `SMEM partition magic invalid`：IPQ6018 的 flash 分区表不在项 9，需改走设备树写死分区表；
  若停在 `Unable to read partition table from SMEM`：是 SMEM 驱动层读不到，与本解析器无关。

## 十七、有线不通：交换芯片 SDK 已加载但 dp1–dp4 全部 `probe failed -14`（2026-12-14，第八次真机）

**现象（第八次真机串口）**

- 系统已完整进用户态：分区、UBI、squashfs 挂根、ubifs overlay、procd 全绿；
- `qca-ssdk`（交换芯片 SDK）能加载、`EDMA ver 1 hw init` 成功；
- 但 4 个数据口逐个失败，PHY 一个都枚举不到：

  ```
  libphy: PHY 90000.mdio:01 not found
  nss-dp: probe of 3a001000.dp1 failed with error -14
  libphy: PHY 90000.mdio:02 not found
  nss-dp: probe of 3a001200.dp2 failed with error -14
  ... dp3 / dp4 同样
  ```
  结果：内核里没有 eth0–eth3，电脑网卡一直"正在识别"、拿不到 DHCP。

**根因：DTS 网络段整体错位（节点名、寄存器、PHY 管理方式三处都错）**

以**同构、实证可联网**的 Nwrt（ipq60xx_32 / linux-5.4.164）展开 DTS 为基准逐项比对：

1. **没有 dp1 这个对外口**。dp1（寄存器 `0x3a001000`）是 ess-switch 的 **CPU 口**，不实例化成 netdev；
   对外 4 口是 **dp2/dp3/dp4/dp5**，寄存器从 `0x3a001200` 起、步进 0x200。
   旧 DTS 错写成 dp1–dp4 且从 `0x3a001000` 起，整体前移一位。
2. **PHY 不由 phylib 直接管**。QSDK 这代 PHY 由 `qca-ssdk` 统一管理：dp 节点只写
   `qcom,phy-mdio-addr` + `qcom,link-poll=<1>`，**不写 `phy-handle`**。旧 DTS 给每个 dp
   挂了 `phy-handle = <&qca8075_n>`，nss-dp 走 phylib 去 mdio 总线上找 phy 设备，找不到
   就报 `PHY 90000.mdio:0N not found` → `-14`。
3. **MDIO 子节点布局**。参考态 mdio@90000 下是平铺的 `ethernet-phy@0..@4`（各只有 `reg`），
   不是 `ethernet-phy-package@0` 里再嵌套 qca8075_1..4（嵌套包节点不是 mdiobus 直接子节点，
   地址 1–4 的 phy 设备不会被注册，同样导致 not found）。
4. `qcom,port_phyinfo` 是 5 口映射：switch port 1..5 → phy 0..4；aliases 为
   ethernet1..4 = dp2..dp5（ethernet0/eth0 来自 EDMA 管理口命名顺序）。

**netdev 接口名与 02_network（已用 rootfs 实证，不再靠推断）**

- 4 个对外 dp 注册成 eth0–eth3；从 Nwrt rootfs 里解出的真实 `/etc/board.d/02_network`：
  `redmi,ax5)` 分支就是 `ucidef_set_interfaces_lan_wan "eth0 eth1 eth2" "eth3"`，
  即 **LAN=eth0/eth1/eth2、WAN=eth3**，与本仓 overlay 的 02_network 一字不差，**接口脚本无需改动**。

**修法（只改 DTS，驱动/接口脚本都不动）**

- `arch/arm64/boot/dts/qcom/ipq6018-ax5.dts`：
  - mdio@90000 下改为平铺 `ethernet-phy@0..@4`（仅 `reg`），删除 qca8075 package 嵌套；
  - 删除 4 个 dp 的 `phy-handle`，节点改为 dp2–dp5，寄存器 `0x3a001200/1400/1600/1800`，
    `qcom,id=2..5`、`qcom,phy-mdio-addr=1..4`，保留 `qcom,link-poll=<1>`、`phy-mode="sgmii"`；
  - `qcom,port_phyinfo` 改为 port 1..5 → phy 0..4。
- `arch/arm64/boot/dts/qcom/ipq6000-xiaomi.dtsi`：aliases 改为 ethernet1..4=dp2..dp5，
  label-mac-device 改为 dp5（去掉指向 dp1 的 ethernet0）。
- 判据沉淀：QSDK nss-dp 平台的 PHY 归 ssdk 管，**DTS 里 dp 不要写 phy-handle**；
  对外口从 dp2 起、dp1 是 CPU 口。这类端口拓扑只能以同构可联网固件的展开 DTS 为准。

## 十八、第九次真机：DP 仍 probe failed -14 —— 刷到的是旧 DTB，修复其实已在仓里（2026-12-15）

- 现象：启动链路已全绿（分区表 version=4 len=21、UBI attach mtd18(rootfs)、squashfs 挂根、
  UBIFS overlay、procd init 全部正常），但有线仍不通；`qca-ssdk` 与 EDMA 初始化成功后：
  - `libphy: PHY 90000.mdio:01 not found`，`nss-dp: probe of 3a001800.dp1 failed with error -14`；
  - 另有 `3a001000.dp2 / 3a001200.dp3 / 3a001600.dp4` 同样 -14。
  - `hsl_phy_phydev_get ... phy_addr 1..4 phydev is NULL`（ssdk 在 HSL 层也拿不到 phydev）。
- 关键判据——**这次刷的 DTB 不是用仓里最新 DTS 编的**：
  - 日志里的平台设备名是 `dp1..dp4`，且仍在走 phylib 找 PHY（"PHY 90000.mdio:0N not found"
    只可能是 DTS 里带了 `phy-handle`、nss-dp 才会去 mdio bus 找 phy 设备）。
  - 而仓里 `ipq6018-ax5.dts`（第十七节改后）已经是 `dp2..dp5`、只有 `qcom,phy-mdio-addr`、
    全文件无 `phy-handle`。若是这份 DTS 编出的 DTB，平台设备名应是 `dp2..dp5`，且不会有
    任何 "libphy: PHY ... not found"。
  - 基线 `ipq6018.dtsi`（everything411/qsdk @5de7531914ee）里只有 `ess-switch@3a000000` 与
    `edma@3ab00000`，**没有任何 dp 节点**，dp 节点只来自板级 DTS——所以 dp1..4 + phy-handle
    只可能来自一份旧的板级 DTS，即这次固件的 DTB 早于第十七节的 DTS 修复。
- 结论：**不是新修复无效，是这版固件没带上第十七节的 DTS 改动**（kmod 包与 02_network 已是新的，
  但 DTS 还是旧的，属"覆盖不全/编的是中间提交"）。无需再改驱动，重编时确保新 DTS 进树即可。
- 防呆：`scripts/verify-kernel-config.sh` 的「设备树登记」节新增 DTS 拓扑断言——
  ①必须有 `dp2..dp5`、不得有 `dp1` 节点；②不得出现属性行 `phy-handle =`；
  ③不得出现 `ethernet-phy-package`（必须平铺 ethernet-phy@0..@4）。任一不满足即 [FAIL]，
  让"编了旧 DTS"在 CI 阶段直接暴露，而不是等到真机。
- 复现/辨认方法（拿到串口日志即可判断 DTB 新旧）：
  - 旧（错）：`probe of 3a001xxx.dp1..dp4 failed -14` + `libphy: PHY 90000.mdio:0N not found`；
  - 新（对）：平台设备名为 `dp2..dp5`，**无** `libphy: PHY ... not found`，`ip link` 出 eth0..eth3。

### 附：挂根方式二次翻案——`root=mtd:ubi_rootfs` 本机即可用（同次第九次真机）

- 第九次真机的命令行是 `ubi.mtd=rootfs root=mtd:ubi_rootfs rootfstype=squashfs`（旧 bootargs，
  早于 ubiblock 改动），日志明确：`ubi0: attached mtd18 (name "rootfs")` 后
  `VFS: Mounted root (squashfs filesystem) readonly on device 31:22`，随后正常进 overlay/init。
- 即本机内核**原生支持**按 UBI 卷名挂根（`root=mtd:ubi_rootfs`），并不需要 ubiblock 0_1。
  第十六节"必须 ubiblock"的结论由此作废（那是 Nwrt 的选择，不是本机的必需条件）。
- 处理：DTS 的 bootargs 改回真机实证的 `root=mtd:ubi_rootfs`；`verify-kernel-config.sh` 的
  bootargs 断言同步翻转。`CONFIG_MTD_UBI_BLOCK=y` 保留（无害，将来若要块设备访问可用）。
- 教训：同一现象（挂根）存在多条可行路径，**以本机真机日志为准**，不同固件的 chosen 写法
  只能作旁证，不能直接当本机必需条件。

## 十九、修复改了却不生效：新 DTS 被推到了错误的目录（2026-12-15）

**现象**：连续两版修复后，真机串口仍是旧拓扑 —— `dp1..dp4` + `phy-handle`，
`libphy: PHY 90000.mdio:01 not found` + `nss-dp: probe ... failed with error -14`；
CI 的配置检查全绿、镜像照常产出，看不出异常。

**根因**：仓库里同一块板存在两份板级设备树，而 CI 只认其中一份：

| 路径 | 内容 | 是否参与编译 |
| --- | --- | --- |
| `overlay/qca/src/linux-5.4/arch/arm64/boot/dts/qcom/ipq6018-ax5.dts` | 旧拓扑（dp1..dp4 + phy-handle） | 是 |
| `qca/src/linux-5.4/arch/arm64/boot/dts/qcom/ipq6018-ax5.dts` | 新拓扑（dp2..dp5、无 phy-handle） | 否 |

`scripts/apply-overlays.sh` 的取件根是 `OVERLAY="$REPO_ROOT/overlay"`（第 37-38 行），
按 `overlay/` 内同名路径 rsync 铺进基线源码树（第 81-88 行）。因此真正参与编译的是
`overlay/qca/src/...` 下那份旧的；推到仓根 `qca/` 下的新文件从未被使用。

**判据**：同一相对路径在两个位置取到的 blob sha 不同，即存在副本分叉。

**修法**：板级设备树与 dtsi 必须落在 `overlay/qca/src/linux-5.4/arch/arm64/boot/dts/qcom/` 下；
仓根多出来的 `qca/` 目录应整份删除。`scripts/`、`docs/`、`configs/` 本来就在仓根，路径不变。

**教训**：交付包内路径必须与「仓库根相对路径」逐字一致，`overlay/` 层不能省 ——
省掉就会把文件落到仓根，静默产生第二份副本，后面的修复全部不生效。

## 二十、阶段 1 收尾：32 位 UBI 固件真机打通（2026-12-15）

阶段 1 目标（32 位 + UBI + 有线可控 + 进系统）全部达成。本节作为收尾归档，
把整段踩坑链与最终真机判据集中记录，便于阶段 2 回查。

**最终真机证据**（不死 U-Boot 刷入自编 `*-squashfs-factory.ubi`）：

- LuCI 状态页：Model `Redmi AX5`，Architecture `ARMv7 Processor rev 4 (v7l)`，
  Kernel Version `5.4.213`，OpenWrt 19.07-SNAPSHOT；内存 Total 约 212 MB、Available 约 160 MB。
- 串口启动链：`Creating 21 MTD partitions`（SMEM 分区表 version=4，0:SBL1 … rootfs … overlay）
  → `ubi0: attaching mtd18 (name "rootfs", 72 MiB)` → `Mounted root (squashfs filesystem)`
  → UBIFS recovery 后 `mount_root: switching to ubifs overlay` → `procd: - init -` → `S95done`。
- 有线：`qca-ssdk module init succeeded` + `EDMA ver 1 hw init` + 内置 PHY 探测成功；
  `br-lan` 精确桥接 eth0/eth1/eth2，WAN=eth3；Windows 以太网状态实测速率 **1.0 Gbps**。

**整条启动链依次排掉的坑**（详见对应小节）：

1. 配置阶段 `olddefconfig` 被 QSDK 三处递归依赖终止 → 写种子 + defconfig + merge_config，禁用 olddefconfig，硬校验子目标。
2. SMEM 解析器缺失，整片 NAND 不建分区 → 铺入 `qcom_smem_part.c` 并登记 Kconfig/Makefile（第十四节）。
3. 4.14 代码 `of_dev_node_match` 签名在 5.4 不兼容 → 改用内置 `bus_find_device_by_of_node`（第十五节）。
4. SMEM 项 421/424 当硬门槛，IPQ6018 读不到 → 降级为可选校验（“Unable to read flash type”）。
5. 降级 424 后空指针解引用（r4=0xfffffffe）→ 本地 blksz 回退 `master->erasesize`（第十六节）。
6. 有线 `PHY not found` / `probe failed -14` → DTS 端口拓扑 dp1..dp4 改为 dp2..dp5、删 phy-handle、mdio 平铺（第十七节）。
7. 修复不生效 → 新 DTS 被推到仓根 `qca/` 而非 `overlay/qca/`，参与编译的一直是旧份（第十九节）。

**两个被真机推翻的中间结论（避免回退）**：

- 挂根**不依赖** `CONFIG_MTD_UBI_BLOCK` / `root=/dev/ubiblock0_1`：本机 5.4.213 用
  `root=mtd:ubi_rootfs` 直接挂上（device 31:22）。`MTD_UBI_BLOCK` 保留开启但非必需（第十八节）。
- 内核版本（5.4）不是有线起不来的原因：同代 QSDK 私有 NSS/qca-ssdk 栈原生基线即 5.4，
  实证能跑；所有失败均来自适配代码与 DTS，而非“内核太老”。

**两条良性噪声，不要再当故障处理**：

- 切 overlay 之前（只读 squashfs 阶段）的
  `touch /etc/config/... Read-only file system`、`uci: Entry not found`、
  `Unsupported: not found`、`can't create /etc/board.json`：挂 UBIFS overlay 后重跑即恢复。
  判据是最终 `br-lan` 精确桥接 eth0/eth1/eth2（确属 02_network 的 redmi,ax5 分支），即网络已正确初始化。
- U-Boot 下手动敲 `mtdparts` 看到的单个 `fs` 分区，是网页刷写临时视图；
  正常走 bootipq 后以 SMEM 那张 21 项表为准（`smeminfo`），两者不矛盾。

**链路速率**：若串口/对端只协商到 100M，先换确认良好的千兆网线、对端插千兆口；
PHY 驱动正常时与固件无关（本次换线后即 1.0 Gbps）。

**阶段 1 尚未覆盖、留待后续**：

- `sysupgrade.bin` 的 LuCI 在线升级与配置保留（需补 `lib/upgrade/platform.sh`，按 kernel/rootfs/rootfs_data 三卷刷写）。
- 无线（阶段 2）：已选 **QSDK 原生 qca-wifi 栈**（预编译 `nwrt-wifi` 整包），核对过程与坑见第二十一节；ath11k 只留给第二目标（换基到主线 6.x）。

---

## 二十一、阶段 2 走预编译无线栈：可行性核对与易踩的坑（2026-12-15）

阶段 2 的目标是让 AX5 出 `wlan0` / `wlan1`。路线定为 QSDK 原生 qca-wifi（不切 ath11k），
而驱动本体没有源码，只能整包引用上游编好的二进制。下面是把这件事核到"能不能加载"的过程，
以及一路容易踩空的地方。

### 21.1 三个"看着像、其实不是"的地方

**（1）`include/kernel-version.mk` 里的 `.86` 不是本基线内核版本。**
那份文件写着 `LINUX_VERSION-5.4 = .86`，很容易据此判定"内核是 5.4.86，与 5.4.213 的预编译模块
不匹配、方案不成立"。实际不是：`target/linux/ipq60xx/Makefile` 在
`CONFIG_EXTERNAL_KERNEL_TREE` 非空时，会用 `sed` 从**外部内核树** `qca/src/linux-5.4/Makefile`
读 `VERSION` / `PATCHLEVEL` / `SUBLEVEL` 重算 `LINUX_VERSION`，`kernel-version.mk` 里那个值不参与。
内核树实测 `5.4.213`，所以模块目录就是 `/lib/modules/5.4.213/`，与包内路径一致。

**（2）`package/kernel/` 下找不到 `kmod-cfg80211-linux`，不等于它不存在。**
它在 `package/kernel/linux/modules/wireless.mk` 里（`KernelPackage/cfg80211-linux`），
`FILES:=$(LINUX_DIR)/net/wireless/cfg80211.ko` —— 是**从内核树现编**的那份，不是 backports。
`package/kernel/mac80211/` 与 `qca/feeds/wlan-open/mac80211/` 里的 `KernelPackage/cfg80211`
才是 backports 版（包名 `kmod-cfg80211`），两者都写 `CONFIG_CFG80211`，**不能同时开**。

**（3）`feeds.conf` 里写了 `src-link wlan ../qca/feeds/wlan`，不代表那个 feed 存在。**
本树 `qca/feeds/` 下有 `wlan-open` / `wlan-hostapd` / `wlan-iw` / `wlan_utils`，**没有 `wlan`**；
`qca/src/qca-wifi/` 下也只有 `telemetry_agent/` 一个子目录。这正是不走源码、走预编译的原因。

### 21.2 vermagic 六项逐一对上才能 `insmod`

`insmod` 报 `invalid module format` 时，`dmesg` 会打印期望与实际两串 vermagic。本项目两串是：

```
vermagic=5.4.213 SMP preempt mod_unload ARMv7 p2v8
```

| 项 | 来源 | 本基线取值 |
| --- | --- | --- |
| `5.4.213` | 外部内核树 `Makefile` | 5.4.213 |
| `SMP` | `target/linux/ipq60xx/config-5.4`：`CONFIG_SMP=y` | 有 |
| `preempt` | 同上：`CONFIG_PREEMPT=y` | 有 |
| `mod_unload` | 未开 `MODULE_FORCE_UNLOAD` | 有 |
| `ARMv7` | 子目标 `ipq60xx_32`（`ARCH=arm` / cortex-a7） | 有 |
| `p2v8` | ARMv7 缺省 | 有 |

任何一项不同都会失败，且症状一模一样（`invalid module format`）。其中最容易出错的是
`SMP` / `preempt`：若为省内存把内核转成单核、或改成非抢占，模块立刻加载不了。

### 21.3 依赖不是"能加载"就够：核心模块都拽着 NSS 和 cfg80211

读包内 `.ko` 里 `depends=` 字段（比 `modinfo` 更直接，`.ko` 自带）：

```
qdf.ko        -> cfg80211
umac.ko       -> qdf,cfg80211,qca-nss-drv,mem_manager
qca_ol.ko     -> umac,qdf,ipq_cnss2,qca-nss-drv,mem_manager,cfg80211
wifi_3_0.ko   -> qca_ol,qdf,qca-nss-drv,umac,cfg80211
```

→ `kmod-cfg80211-linux` 与 `kmod-qca-nss-drv` 缺一不可。漏掉 `kmod-qca-nss-drv` 时，
`qdf` / `mem_manager` 看着是加载成功的，而 `qca_ol` / `umac` / `wifi_3_0` 全进不去，
很容易误判成"包坏了"。

### 21.4 固件不放单独 UBI 卷，靠 rootfs 自带的 `/lib/firmware/IPQ6018/`

包里的 `/etc/init.d/wifi_fw_mount` 是 QSDK 那套"wifi 固件单独一个 UBI 卷"的写法：去
`find_mtd_part wifi_fw`，找到就 `ubiattach` 挂载，再把卷里的文件软链到
`/lib/firmware/IPQ6018/WIFI_FW/`。本仓的 UBI 只有 `kernel` / `ubi_rootfs` / `rootfs_data`
三个卷，这一支会找不到卷、原路返回。**不影响**——预编译包本身就把固件打在 rootfs 的
`/lib/firmware/IPQ6018/` 下（`q6_fw.*`、`m3_fw.*`、`bdwlan.*`、`regdb.bin`）。
日志里出现 `wifi_fw` 相关的 `ubiattach` 报错、或 `WIFI_FW` 路径下 `ln` 失败，属这条支路的
正常表现，不是故障。

### 21.5 整包入库 + sha256 卡死

`rootfs.tgz` 是 10 MB 的二进制 tar，底盘取自上游 `xmb505/ax5-32bit-wrt`（`Redmi-AX5` 分支）；本仓在其上追加了 NSS 固件（`qca-nss0-retail.bin` / `qca-nss0.bin`），并参照上游 `AX5-NwrtKernel`
分支的 v17.0 rootfs 对其内四处做了对齐（预置有效 `caldata.bin`、采用其 `qcawificfg80211.sh`、
`wireless` 加 `force_hostapd_attach`、`read_caldata_to_fs.sh` 恢复上游分支写法，见第 24 节）。它被 Git 做换行转换、传输截断，或被人换成
另一个包，都不该继续往下编——一路走到真机才看到 `invalid module format` 的代价太高。
`scripts/apply-overlays.sh` 因此加了两道：先按 sha256 卡死
（`9d53806733e1b8cf7f8abd86cf8deb8330c136b5a549bc29b391985d3032e894`），
再断言包内 `.ko` / 固件 / 用户态工具在位。该 sha256 在 `scripts/apply-overlays.sh` 与 `.github/workflows/build.yml` 各写一份，**改包后两处都要同步**，漏一处 CI 会直接在这一关卡死。（第 26 / 27 / 29 节改包后，常量已随之更新为当前值。）另加根 `.gitattributes` 把二进制扩展名标成 `binary`。

### 21.6 配错了会怎么表现（便于对照日志）

| 现象 | 大概率原因 |
| --- | --- |
| `insmod: invalid module format`，dmesg 里有期望 vermagic | 内核版本 / `SMP` / `preempt` 与包不匹配（21.2） |
| `qdf` / `mem_manager` 成功，`qca_ol` / `umac` / `wifi_3_0` 失败 | 缺 `kmod-qca-nss-drv`（21.3） |
| `qdf` 都失败，报 `Unknown symbol ... cfg80211_*` | 缺 `kmod-cfg80211-linux`，或 `CONFIG_CFG80211` 被内建而不是模块 |
| 模块都在，却没有 `wlan0` / `wlan1` | 查 `/lib/firmware/IPQ6018/` 是否在位；用 `cfg80211tool` 枚举 radio |
| `ubiattach` 报错、`WIFI_FW` 下 `ln` 失败 | 21.4 的正常表现，不是故障 |
| 模块都在，LuCI 两个 radio 都显示 `Generic 802.11bg / Device is not active` | 21.7：模块加载链在内核符号处断了，未真正拉起基带 |
| `insmod ipq_cnss2` 报 `Unknown symbol rproc_boot / qmi_handle_init / pcie_set_link_* / mhi_*` | 21.7：缺 WCSS remoteproc/QMI/PCIe/MHI 内核符号 |
| `qdf: Unknown symbol page_address (err -2)` | 21.7：32 位内核没开 `CONFIG_HIGHMEM`，page_address 不导出 |
| `NSS core->probe: request_firmware ... -12` 且串口刷 `******FW ini file not found******` | 21.7：`CONFIG_IPQ_MEM_PROFILE` 未设 256，DTS 落到大内存布局、无 `MP_256` 节点 |

### 21.7 阶段二首刷：射频是 Generic 802.11bg、Device not active（2026-12-15 真机定位）

现象是模块包确实进了系统（LuCI 长出 wifi0/wifi1 和预置 SSID），但两个射频都不工作。
串口日志里加载链从第一环就断，根因全在**内核配置**，与启动参数、DTS 无线节点无关（节点由
基线 `ipq6018.dtsi` 经 `#include` 提供，`wifi0` 默认 `status="ok"`）：

- `qdf: Unknown symbol page_address (err -2)`：ARM 上 `page_address()` 只有开了
  `CONFIG_HIGHMEM` 才是可导出的函数；通用差量里恰好写了 `# CONFIG_HIGHMEM is not set`。
  `qdf.ko` / `qca_ol.ko` 都硬引用它。
- `ipq_cnss2` 的 `rproc_*` / `qmi_*` / `mhi_*` / `pcie_set_link_speed/width` 未解析：
  需要 WCSS 基带远程处理器闭包 `CONFIG_QCOM_Q6V5_WCSS`（自动 select Q6V5_COMMON /
  RPROC_COMMON / MDT_LOADER / SCM / MFD_SYSCON）+ `CONFIG_QCOM_SYSMON`（select
  QMI_HELPERS）+ `CONFIG_REMOTEPROC` + glink/rpmsg，以及 `CONFIG_PCIE_QCOM` 与
  `CONFIG_MHI_BUS`。`insmod` 会解析模块全部未定义符号，内置 wifi0 虽走 platform 总线，
  PCI/MHI 符号不满足时整个模块仍加载不进来。
- `NSS ... request_firmware -12 (ENOMEM)` 与 `******FW ini file not found******` 同根：
  设备是 256MB 内存，必须设 int 型 **`CONFIG_IPQ_MEM_PROFILE=256`**。该值经
  `scripts/Makefile.lib` 给 DTC 注入 `-D__IPQ_MEM_PROFILE_256_MB__`，才会：
  1) 让 `ipq6018-memory.dtsi` 选 256MB 内存/预留布局（NSS 在固定 `0x40000000` 拿到 8MB
     carveout，否则装固件申请内存失败 -12）；2) 在设备树根生成 `MP_256` 节点，
     `qcawifi.sh` 据此选 `firmware_rdp_feature_512P.ini`，没有该节点就刷 FW ini not found。
  注意这是 int 符号，写 `# ... is not set` 无效，必须 `=256`。
- `IPCRTR` 控制面：DTS `q6v5_wcss` 下 `glink-edge/qrtr_requests` 通道由 `CONFIG_QRTR` +
  `CONFIG_QRTR_SMD`（`net/qrtr/smd.c`，走通用 rpmsg，glink 同样适用）承载，缺了即使模块
  加载成功，`cnssdaemon` 与基带的 AF_QRTR 通信也起不来。

以上符号已统一落在子目标 `ipq60xx_32/config-default`（随 overlay 对全部阶段生效），
启用前先移除通用差量里对 `HIGHMEM` / `QCOM_Q6V5_COMMON` / `QCOM_SYSMON` 的显式关闭，
否则取值互相打架。


### 21.8 内存档是三件套，且子目标覆盖了基线已经给对的值（2026-12-15 复盘）

对照件：从一台**能出无线**的同型固件里用 ubi_reader 解出的**完整内核配置**（`/proc/config.gz`
形态，3562 个符号；提取件内核为 5.4 系，与本地 5.4.213 同主版本，符号层面可比对）。把它与
本地基线 `target/linux/ipq60xx/config-5.4`（记作"上游 target"）+ `target/linux/generic/config-5.4`
逐项比对，定位到两类问题。

**（1）子目标 `config-default` 把上游已经给对的值覆盖成了错的。**
上游 target 里这些本就是 32 位正确值，我们却在子目标里写反，子目标层后合并、直接覆盖：

| 符号 | 上游 target | 我们 config-default（改前） | 对照件 |
| --- | --- | --- | --- |
| `CONFIG_ARM_MODULE_PLTS` | y | not set | y |
> 注：该行“上游 target 给 y”的判断**已被 2026-12-17 真机日志推翻**——换基到
> `Redmi-AX5` 后，基线**子目标** `config-default`(第114行)与 `generic/config-5.4`(第341行)
> 都显式写 `# CONFIG_ARM_MODULE_PLTS is not set`，根本不存在“回归基线即 y”。本仓现已在
> 子目标 `config-default` 显式 `CONFIG_ARM_MODULE_PLTS=y`，详见本节末尾与第 34 节。
| `CONFIG_ARM_PATCH_IDIV` | y | not set | y |
| `CONFIG_ARM_THUMB` | y | not set | y |
| `CONFIG_SMP_ON_UP` | y | not set | y |
| `CONFIG_VDSO` | y | not set | y |
| `CONFIG_CPU_SW_DOMAIN_PAN` | not set | y | not set |
| `CONFIG_CRASH_DUMP` | not set | y | not set |
| `CONFIG_KEXEC` | not set | y | not set |
| `CONFIG_PCIE_DW_PLAT` | not set | y | 无该项 |

- `ARM_MODULE_PLTS` 被关最要命：32 位内核不开它，模块调用内核远符号没有 PLT 跳板，
  超出 ±32MB 直达窗时 `relocation 28 out of range`，qca-wifi / cnss2 / NSS 那几颗
  `.ko` 全部加载失败 —— 即便符号齐全也起不来（真机实证见第 34 节）。
- **换基后的取值更正（2026-12-17）**：当时这些符号在旧树上“上游 target 已有”，按纪律
  删子目标行、回归基线即可；但换到 `Redmi-AX5` 基线后，`ARM_MODULE_PLTS` 在基线
  **子目标** `config-default`(第114行)与 `generic/config-5.4`(第341行)里都是显式 not set，
  “回归基线”只会把它关回去。故 `ARM_MODULE_PLTS` 已在本仓子目标 `config-default`
  **显式置 y**（不再依赖上游默认）。其余 `ARM_PATCH_IDIV/ARM_THUMB/VDSO/SMP_ON_UP`
  本基线同样显式 not set，但与本次模块加载失败无因果，暂不动以保持单变量。

**（2）内存档要三件套，只有一个 int 不够。**
`-12 (ENOMEM)` / `FW ini not found` 的直接根因是内存布局仍落在"大内存"分支，而 256MB 档位由
三个符号共同界定，缺一不可：

- `CONFIG_IPQ_MEM_PROFILE=256`（int，`scripts/Makefile.lib` 据此给 DTC 注入 256M 宏）
- `CONFIG_ARCH_IPQ256M=y`（bool，与前者配套；基线两棵配置里都没有，属子目标必须自给的符号）
- `CONFIG_SKB_FIXED_SIZE_2K=y`（256M 档配套的 SKB 尺寸约束）

改前子目标里 `ARCH_IPQ256M` 与 `SKB_FIXED_SIZE_2K` 都被显式写成 `is not set`，所以即便
`IPQ_MEM_PROFILE=256` 写了，设备树仍没有 `MP_256` 节点。三者已一并落定。
`CONFIG_NF_CONNTRACK_DSCPREMARK_EXT`（QSDK 私有，NSS 侧 DSCP remark 扩展）也随对照件改为 y。
`CONFIG_CORESIGHT_STREAM` 对照件为 m，与无线无关，维持 not set 不额外编一份调试模块。

**改动范围**：只动 `overlay/target/linux/ipq60xx/ipq60xx_32/config-default`（改 5 行、删 9 行），
未改驱动、内核源码与工作流。真机仍需按 stage 2 重编后上机验证。


### 21.9 `qca_ol` 几十个 `cnss_* Unknown symbol` 的真正断点在 `ipq_cnss2.ko` 缺 PCIe 符号（2026-12-15 真机定位）

首刷阶段二固件后，日志里 `qca_ol: Unknown symbol cnss_*`（约 50 条）容易被当成 qca_ol 自身缺符号，
其实它们全由前置模块 `ipq_cnss2.ko` 导出——cnss2 没加载成功，这组符号就全都不存在，qca_ol 的报错是
连带结果。用 `nm -u ipq_cnss2.ko`（240 个未定义符号）逐项定位，断点有四类，前三类是"内核没导出/没编"，
不是模块本身问题：

1. **`pcie_set_link_speed` / `pcie_set_link_width`（最硬的一堵墙）**
   - 公开基线 `drivers/pci/controller/dwc/pcie-qcom.c` 里只有 `static qcom_pcie_set_link_speed()`，
     全文件没有任何 `EXPORT_SYMBOL`，树里也搜不到全局的 width 函数；而树外 ko 要的是这两个**全局名**。
   - `drivers/net/wireless/Kconfig` 里 `CNSS2` 的 help 文本写明：cnss2 本体是**树外内核模块**
     （即 `ipq_cnss2.ko`），内核树不编译它，只负责提供它引用的符号——所以这两个符号必须由内核侧补。
   - 修法落在 `scripts/patch-vendor-tree.sh` 任务 3：把现有 static helper 提升为全局
     `pcie_set_link_speed` 并 `EXPORT_SYMBOL`，新增语义一致的 `pcie_set_link_width`（写 0x80 Link
     Control 的 target link width 字段、保留只读状态位）后导出。幂等，带锚点签名与落盘前断言。
   - AX5 集成无线走 AHB（`wifi@c000000`），这两个函数只在 PCIe 恢复/重扫路径被调用；补它们是为让
     `insmod` 的符号解析通过，不是让无线改走 PCIe。
2. **ramdump 6 符号**：`create_ramdump_device[_file]` / `destroy_ramdump_device` / `do_ramdump` /
   `do_elf_ramdump` 由 `drivers/soc/qcom/ramdump.o` 提供，开关 `CONFIG_IPQ_SUBSYSTEM_RAMDUMP`
   （bool，depends ARCH_QCOM）。对照能跑固件该项为 y，原配置缺失。
3. **`coresight_abort`**：由 `drivers/hwtracing/coresight/coresight.o` 提供，开关 `CONFIG_CORESIGHT`
   （select ARM_AMBA/PERF_EVENTS）。只补 `CORESIGHT` + `CORESIGHT_CTI` 的最小集，不开 ETM/STM/TPDA
   等 IPQ6018 用不到的追踪源。
4. 其余未定义符号均已由已开或平台默认配置覆盖：`mhi_*`→`CONFIG_MHI_BUS`（mhi.o），`qmi_*`→
   `CONFIG_QCOM_QMI_HELPERS`，`rproc_*`→`CONFIG_REMOTEPROC` + `CONFIG_QCOM_Q6V5_COMMON`/`RPROC_COMMON`，
   `platform_msi_domain_*` 由 PCI_MSI select 的 GENERIC_MSI_IRQ_DOMAIN 提供，`pinctrl_*` 由平台默认
   `PINCTRL_IPQ6018` 提供。

**核对方法（可复用到后续任何"模块加载报 Unknown symbol"）**：
`nm -u <mod>.ko` 列未定义符号 → 拿符号名去内核树 `drivers/**/Makefile` 反查 `.o` → 再到对应
`Kconfig` 反查 CONFIG → 在能跑固件的完整配置里确认取值 → 缺则补配置或（无 CONFIG 承载时）打补丁导出。

**改动范围**：`scripts/patch-vendor-tree.sh`（新增任务 3）+ 子目标 `config-default`（新增
`IPQ_SUBSYSTEM_RAMDUMP` / `CORESIGHT` / `CORESIGHT_CTI`，并修正第 4 条注释里"符号由 QSDK 驱动导出"
的过时说法）。仍需按 stage 2 重编上机验证。

### 21.10 符号闭包全通后，cnss2 因设备树缺 `bdf_addr`/`board_id` 而 ASSERT panic（2026-12-16 真机定位）

打好 21.9 的 PCIe/ramdump/coresight 闭包重编上机，**符号问题全部消失**：日志里不再有任何
`Unknown symbol`，`ipq_cnss2`、`qca_ol`/`wifi_3_0` 正常加载，`remoteproc0` 成功给 Q6 WCSS 上电
（`QDSP6SS Version 0x100a0000`、`Booting fw image IPQ6018/q6_fw.mdt`），`QMI WLFW service connected`。
说明前置闭包这一仗已经赢了，新断点在更靠后的设备树属性：

```
cnss[2]: INFO: No board_id in device tree for QCA6018
cnss[2]: INFO: device_id : 0xfffd mem mode : [0]
cnss[2]: ERR: Error: No bdf_addr in device_tree
cnss[2]: ERR: ASSERT at line 3991        -> kernel panic（两次启动稳定复现，看门狗重启后同样）
PC is at _7+0x7f8/0x924 [ipq_cnss2]   Workqueue: cnss_driver_event
```

**根因：不能依赖 vendor dtsi 里 `#if defined(__CNSS2__)` 的自动注入。**

- vendor 内核树 `arch/arm64/boot/dts/qcom/ipq6018.dtsi` 的 `wifi0: wifi@c000000` 节点里，cnss2 私有属性
  （`mem-region` / `qcom,bdf-addr` / `qcom,caldb-addr` / `qcom,caldb-size`）整段包在
  `#if defined(__CNSS2__)`；`qcom,tgt-mem-mode=<2>`（256MB 档）包在 `__IPQ_MEM_PROFILE_256_MB__`。
- 这两个宏本应由内核树 `scripts/Makefile.lib` 在 `CONFIG_CNSS2=y`、`CONFIG_IPQ_MEM_PROFILE=256` 时给
  DTC 预处理加 `-D`（`ifeq ($(CONFIG_CNSS2),y) dtc_cpp_flags += -D __CNSS2__`）。本 32 位外部内核树
  构建里这条注入**实测没有作用到最终 DTB**：实机 `mem mode [0]`、缺 `bdf-addr`，且连 dtsi 根节点里
  **无条件**写的 `qcom,board-id=<8 0>`（ipq6018.dtsi 第 20 行）都缺失。后者尤其能说明问题：board-id
  不受任何宏控制，它也丢了，证明问题出在「DTC 预处理看到的配置视图 / 设备树合并」，而不是少敲一个 CONFIG。
- 配套的保留内存在 `ipq6018-memory.dtsi`：256MB 宏定义时是 `q6_region: wcnss@4ab00000` 40MB
  （0x4ab00000 起）；**无宏的默认分支也定义同名 label，只是 85MB**。所以即使 256MB 宏没生效，
  `q6_region` label 依然存在、`bdf-addr 0x4abc0000` / `caldb-addr 0x4b500000` 都落在保留区内，地址合法。

**修法（不依赖脆弱的 Kconfig→DTC 宏注入，板级显式补全）**，落在 `ipq6018-ax5.dts`：

1. 根节点**属性区**（`chosen` 子节点**之前**）补一行 `qcom,board-id = <0x8 0x0>;`（8 = QCA6018 板型）。注意必须早于本节点内任何子节点，否则 dtc 报 `Properties must precede subnodes` 并中止整次 dtb 构建（见 21.11）。
2. 文末新增 `&wifi0 { ... }` 引用块，显式给：
   `mem-region = <&q6_region>;`（注意是 cnss2 私有属性名 **mem-region**，不是标准的 memory-region）、
   `qcom,tgt-mem-mode=<2>`、`qcom,bdf-addr=<0x4ABC0000 0x4ABC0000 0x4ABC0000 0 0 0>`、
   `qcom,caldb-addr=<0x4B500000 0x4B500000 0x4B500000 0 0 0>`、`qcom,caldb-size=<0x480000>`、`status="ok"`。
3. **不改 memory 总量布局**：本机 U-Boot 已按实际 256MB DRAM fixup（实机 `totalpages=57088`≈223MiB、
   `Memory: 215992K/228352K`），默认 reserved-memory 也正常工作；bdf/caldb 用的是物理保留地址，不依赖
   Linux 内存档宏。dtsi 在无宏时写的标准 `memory-region` 保留，与新增的 `mem-region` 并存不冲突。

**取值依据**：把能出无线的 Nwrt 同源固件 UBI 的 kernel 卷抠出内嵌 DTB（part_3 偏移 0x5E388，
FDT magic d00dfeed），用自写 DTB 解析器读出 `wifi@c000000` 的权威形态：root `qcom,board-id=<8 0>`、
`qcom,msm-id=<402 0>`；`mem-region`→phandle 32=`wcnss@4ab00000`（reg 0x4ab00000+0x2800000）；
`qcom,rproc`→`remoteproc@cd00000`；bdf/caldb 地址与上一致；`qcom,tgt-mem-mode=2`。板级补的属性与之逐字对齐。

**旁注**：日志里 `cnss_register_subsys: Failed to get rproc handle 0` 出现在 remoteproc 上电**之前**，
随后 remoteproc 正常 `powering up`/QMI connected，属注册时序噪声，不是本次 panic 原因，不必处理。

### 21.11 板级 DTS 补属性写到了子节点之后：整个 dtb 构建 FATAL 中止（2026-12-16，阶段二重编 CI）

阶段二重编（`build-full.yml`）在设备树处直接失败，报错：

```
  DTC     arch/arm/boot/dts/ipq6018-ax5.dtb
Error: ./scripts/dtc/include-prefixes/arm64/qcom/ipq6018-ax5.dts:89.2-28 Properties must precede subnodes
FATAL ERROR: Unable to parse input tree
make[6]: *** [scripts/Makefile.lib:302: arch/arm/boot/dts/ipq6018-ax5.dtb] Error 1
make: *** [.../toplevel.mk:254: world] Error 2
```

**根因**：21.10 的修法把 `qcom,board-id` 加进了根节点 `/ { ... }`，但落在了 `chosen { ... }`
子节点**之后**。dtc 的规则是：**同一节点块内，属性必须全部先于子节点**，于是第 89 行那条属性被判违规，
parse 阶段就 FATAL，整次 `world` 中止（没有产出任何固件）。

**正确写法**：属性放回根节点属性区（`#address-cells` / `#size-cells` / `compatible` 那一簇），
即 `chosen` 子节点之前。

**一个容易忽略的边界**：dtc 的顺序检查按「每个 `{ }` 块内的书写顺序」判定，**跨块合并不算违规**。

- dtsi 的 `/ { ... }`（根属性 + 一大串子节点）先展开，本 dts 的 `/ { ... }` 再 merge；
- 本 dts 的 `/ { }` 块内只要「属性在前、子节点在后」即可；
- 板级覆盖 dtsi 的同名属性（`interrupt-parent`、`status`、`qcom,board-id` 等）是常规写法，
  dtc 以「后写覆盖先写」处理，**不会**报重复。

**另一个必须记住的后果**：DTC 在 parse 阶段 FATAL 时，**根本不会再往下做 label 与属性检查**。
所以本次失败里像 `&wifi0`、`&q6_region` 这类新引用其实**从未被验证过**——修好顺序后才会真正检查
它们。本次已离线核对：`wifi0` 与 `q6_region` 两个 label 在基线 `ipq6018.dtsi` / `ipq6018-memory.dtsi`
里均存在，且 `qcom,bdf-addr`/`qcom,caldb-addr`/`qcom,caldb-size`/`mem-region` 四个属性名与
基线 dtsi `#if defined(__CNSS2__)` 段**逐字一致**，取值（0x4ABC0000 / 0x4B500000 / 0x480000）也一致。

**已加的守卫**（把这类错挡在秒级、不再烧全量编译）：

- 新增 `scripts/check-dts-order.py`：用与 dtc 相同的规则做静态检查，只依赖 Python3 标准库；
- `build.yml` 的 selfcheck 新增一步「设备树结构（属性必须先于子节点）」，push / PR 阶段秒级拦下；
- `apply-overlays.sh` 在铺入校验段对三个 dts/dtsi 也各跑一遍，全量编译路径同样兜底。

离线自检（对修复前的文件会精确指到第 89 行 `qcom,board-id`）：

```
python3 scripts/check-dts-order.py \
  overlay/qca/src/linux-5.4/arch/arm/boot/dts/ipq6018-ax5.dts \
  overlay/qca/src/linux-5.4/arch/arm64/boot/dts/qcom/ipq6018-ax5.dts
```

---

## 21.12 阶段二第三轮：过了 bdf_addr 后 FW 请求内存失败（Need more memory 0x2740000）+ board_id 读取名是下划线

21.10/21.11 修好 DTS 属性顺序、dtb 能编出、内核正常起、`qca_ol`/`ipq_cnss2` 与 Q6 固件
（QMI WLFW service connected）都正常之后，实机两次启动稳定在新的一处 ASSERT：

```
cnss: INFO: No board_id in device tree for QCA6018
cnss: INFO: device_id : 0xfffd mem mode : [2]
cnss: ERR: Error: Need more memory 0x2740000
cnss: DBG: memory snapshot for requested membufs:
cnss: ERR: ASSERT at line 4064 ... -> kernel panic -> Rebooting in 3 seconds
```

这一轮有**两个独立问题，致命的是第二个**。

### A. board_id 一直读不到的真正原因：属性名是下划线，不是连字符

- 基线 `ipq6018.dtsi` 根节点第 20 行写的是连字符 **`qcom,board-id = <0x8 0x0>`**，21.10 也照此补。
- 但对预编译 `ipq_cnss2.ko` 做字符串反查（`strings`/符号 `cnss_set_board_id`）证实：
  驱动只读 **`qcom,board_id`（下划线）**，ko 内**不存在**连字符串，所以一直走
  「INFO: No board_id」→ device_id 落 0xfffd 默认值。
- 这条是 **INFO 级、非致命**：能出无线的 Nwrt 同源 DTB 里也只有连字符版本（FDT 解析全树
  仅 1 处 `board` 属性），照样正常出无线。补它只是消除告警、锁定板型。
- 修法：在 `&wifi0` 平台节点补标量 `qcom,board_id = <0x8>;`（驱动按 u32 变长数组读，
  单元素合法；根节点连字符属性保留给 bootloader/其他消费者）。

### B. 致命根因：tgt-mem-mode 已切 256MB 档，reserved-memory 却停在默认 512MB 摆放

- wifi0 已有 `qcom,tgt-mem-mode=<2>`（日志 `mem mode:[2]` 证实），cnss2 按 256MB 档向
  mem-region（`of_reserved_mem_lookup` 得到的 wcnss 预留区）请求 0x2740000（≈39.25MiB）
  FW 连续内存；预留区布局对不上即 `Need more memory` → ASSERT。
- 基线 `ipq6018-memory.dtsi` 的 reserved-memory 由预处理宏分三档（起始都在 0x4ab00000）：

  | 档 | wcnss 尺寸 | wcnss 结束 | q6_etr_dump | m3_dump |
  |---|---|---|---|---|
  | 256MB(`__IPQ_MEM_PROFILE_256_MB__`) | 0x2800000(40MB) | 0x4d300000 | 0x4d300000/1MB | 0x4d400000/1MB |
  | 512MB | 0x3700000(55MB) | … | … | … |
  | **无宏 `#else`（本机命中）** | **0x5500000(85MB)** | **0x50000000** | **0x50000000** | **0x50100000** |

- 本机是 256MB DDR（totalpages=57088≈223MiB；物理内存 0x40000000+0x10000000=0x50000000）。
  默认档把 wcnss 顶到 RAM 尽头、etr@0x50000000 与 m3_dump@0x50100000 已落到物理内存之外；
  而 cnss2 按 256MB 档算 FW 窗口，两者矛盾 → 预留不足。
- 修法（板级显式覆盖，不依赖 Kconfig→DTC 宏注入）：在板级根块新增 `reserved-memory` 段，
  - `wcnss@4ab00000`(label `q6_region`) 的 reg 覆盖为 `<0 0x4ab00000 0 0x02800000>`；
  - `q6_etr_dump@1`(label `q6_etr_region`) 覆盖为 `<0 0x4d300000 0 0x100000>`；
  - 默认档 `m3_dump@50100000` 无 label 且名字含地址，先 `/delete-node/ m3_dump@50100000;`
    再在 0x4d400000 重建 `m3_dump@4d400000`（1MB，带 no-map）。
  - 取值与基线 256MB 宏分支、Nwrt 参考 DTB **逐字节一致**；wcnss 结束 0x4d300000=etr 起、
    etr 结束 0x4d400000=m3 起，三段紧邻且都在物理 RAM 内。
  - `/delete-node/` 必须写在 `reserved-memory` 块内**第一个子节点之前**，否则触发
    21.11 那条「属性/指令必须先于子节点」FATAL（结构守卫会一并拦）。

### 验证

- `check-dts-order.py` 对 arm/arm64 两份 dts 均 OK；大括号配平；三段地址邻接断言通过。
- C 级 / 真机仍待 CI 全量编译与上机：预期不再出现 `Need more memory`、`No board_id`，
  cnss2 完成 FW ready 后出现 wlan 接口。

---

## 21.12 （2026-12-16 第四轮真机订正）BDF 误找 bdwlan.b08 + m3_dump 重叠

21.10 补的 wifi0 `qcom,board_id=<0x8>` 与 21.11-B 删错名字的 m3_dump，在第四轮真机
日志里各自暴露，均已修掉。这一轮证明内存关已通过，崩溃推进到 BDF 下载。

### A. 致命：cnss2 改加载不存在的 bdwlan.b08（推翻 21.10 末尾「补下划线 board_id」）

- 第四轮日志（两次启动复现）：
  - `More memory is reserved. Reserved size 0x2800000, Requested size 0x2740000.` —— 仅
    **WARNING**，21.11 的 `Need more memory` 已消失，内存预留合格（预留 40MB > 请求 39.25MB）。
  - `Downloading BDF: IPQ6018/regdb.bin, size: 24348`（regdb 成功）紧接
    `Failed to load BDF: IPQ6018/bdwlan.b08` → `ASSERT at line 1571` → undefined instruction panic。
- 根因：cnss2 下载板级数据时，只要 wifi0 节点存在下划线属性 `qcom,board_id`，就用它的数值
  按格式串 `%sbdwlan.b%02x` 拼文件名（= `bdwlan.b08`）。21.10 补的 `<0x8>` 正是这个诱因。
  固件包 `/lib/firmware/IPQ6018/` 只有 b00..b40 的零散板型文件 + 兜底 `bdwlan.bin`，**没有 b08**。
- 对 `ipq_cnss2.ko` 反查字符串确认两条分支：有 board_id 走 `bdwlan.b%02x`，无 board_id 走
  兜底 `bdwlan.bin`。能出无线的 Nwrt 同源 DTB 的 wifi0 节点**根本没有** `qcom,board_id`，
  其根节点连字符 `qcom,board-id` 驱动不读——所以它走兜底 bdwlan.bin 成功。
- 修法：从 `&wifi0` **删除** `qcom,board_id = <0x8>;`（根节点连字符属性保留）。删除后
  board_id 回落无效值、驱动加载包内存在的 `bdwlan.bin`（已与 Nwrt ref-assets 对 md5 一致）。
  `No board_id` / device_id 0xfffd 仍只是 INFO，非致命。
- 教训：INFO 级告警能消则消，但不能用会改变驱动文件选择行为的属性去「消」。

### B. reserved-memory OVERLAP：实机残留节点名是 m3_dump@4b600000，不是 50100000

- 第四轮日志启动即报：
  `OF: reserved mem: OVERLAP DETECTED! wcnss@4ab00000 (..0x4d300000) overlaps with
   m3_dump@4b600000 (0x4b600000--0x4b700000)`。
- 21.11-B 按公开基线三档（256/512/默认=4d4/4e3/5010）写的 `/delete-node/ m3_dump@50100000;`
  **没命中**：本机实际编译用内核树给出的旧节点 unit-address 是 `4b600000`（公开基线无此地址，
  属该内核树私有 memory 配置），旧节点没被删掉，仍占在 wcnss 区内造成重叠。
- 修法：以实机 DTB 为准改为 `/delete-node/ m3_dump@4b600000;`，并保留
  `/delete-node/ m3_dump@50100000;` 作公开默认档兜底；两条都写在 reserved-memory 块任何
  子节点之前。删不存在的节点 dtc 仅空操作/警告，安全。随后在 0x4d400000 重建 1MB m3_dump 不变。

### 验证

- `check-dts-order.py` 对修改后 arm64 dts OK；大括号配平（52/52）；无「属性形态」的
  `qcom,board_id =` 残留（grep 命中仅注释）；wcnss/etr/m3 三段地址紧邻不重叠断言通过。
- 真机仍待上机：预期不再出现 OVERLAP 与 `bdwlan.b08`，cnss2 改加载 `bdwlan.bin` 完成
  FW ready，随后出现 wlan 接口。

---

## 22. 阶段二·第五轮：FW ready 后握手失败 —— NSS 加速核固件缺失（致命）+ caldata 板名不匹配（次要）

第五轮串口（2026-12-16，前四轮的 Unknown symbol / No bdf_addr / Need more memory /
bdwlan.b08 / OVERLAP 全部消除）：cnss2 完成 Q6 上电、QMI WLFW connected、bdf/regdb
下载成功，但随后两条新问题导致 `ol_ath_soc_attach` 超时：

### 22.1 致命：NSS 核心固件 qca-nss0.bin 缺失，NSS 协处理器没起来

- 日志铁证（启动早期，NSS core probe）：
  `nss core: qca-nss0.bin: request_firmware failed: -2`
  `nss core: failed to load firmware: -12`，随后 qca-wifi 侧 `nss register id -1`。
- 因果链：qca_ol / umac / wifi_3_0 三颗模块的 depends 与数据面都依赖 NSS 加速核。
  NSS 核固件加载失败 → NSS 不注册 → qca-wifi 在 soc attach 阶段等不到 NSS 数据面就绪，
  约 6 秒后 `ol_ath_soc_attach: Failed to receive control message (timeout)`，
  `ol_ath_ahb_probe: failure ret -5` → ASSERT(ath_ahb.c:1487) → panic 重启。
- 为什么缺：stage2 只选了内核模块 `kmod-qca-nss-drv`，没选 NSS **固件**包。
  QSDK 里固件是独立包 `qca-nss-fw-cp-retail`（IPQ6018 属 CP 平台），其 Makefile 从
  `http://qcawebsrvr.qualcomm.com/...` 下载，该地址公网/GitHub Runner 均不可达
  （实测 502 / 连接失败），所以不能靠 `make download` 拉，必须内置二进制。
- 加载机制：`qca-nss-drv` 的 hotplug（`10-qca-nss-fw`）在 `DEVICENAME=qca-nss0*` 时，
  优先 enterprise、否则把 `/lib/firmware/qca-nss0-retail.bin` 软链成
  `/lib/firmware/qca-nss0.bin` 供内核 request_firmware。
- 修法（不依赖高通服务器）：从一台能正常出无线的 Nwrt 同型固件 rootfs 卷
  （squashfs）取出 `lib/firmware/qca-nss0.bin`（862792 字节，
  md5 db98d466280c99b77adbce53e55526ad），原样塞进 nwrt-wifi 包的 rootfs.tgz，
  同时放两份：`lib/firmware/qca-nss0-retail.bin`（hotplug 默认选它）与
  `lib/firmware/qca-nss0.bin`（兼容直接按无后缀名请求的路径）。
  性质同 bdwlan/q6_fw，均为高通专有固件二进制的原样承载。

### 22.2 次要：caldata 板名不匹配，caldata.bin 从未生成（WARN，非致命）

> **【第六轮真机订正：本节的"修法"是错的，已回退，见第 23 节】**
> 按本节加 `redmi,ax5 -> ap-cp03-c1` 映射后，脚本用 mtdblock（块设备）从
> `0:ART` skip=4096 抽取，触发 NAND ECC `I/O error`，反而生成全 0x00 的
> caldata.bin，导致 Q6 在 `phyrf_bdf.c:618` ASSERT。最终修法是**删除该映射、
> 保持"不生成 caldata、由 bdwlan.bin 兜底"**（即本节描述的原始 WARN 行为）。


- 日志：`cnss[2]: WARN: Caldata not present. Skipping caldata download:
  IPQ6018/caldata.bin`。
- 根因：`lib/read_caldata_to_fs.sh` 用
  `board=ap$(board_name | awk -F'ap' '{print$2}')` 取板名再匹配 `ap-cp*)` 等分支。
  本机 board_name 是 `redmi,ax5`，不含 "ap"，awk 取空 → board 退化成 "ap"，
  匹配不到任何分支 → 不从 `0:ART`（日志确认分区存在，0x980000-0xa00000）抽取
  校准数据，`/lib/firmware/IPQ6018/caldata.bin` 永不生成。
- 修法：在取 board 变量后加一个 redmi,ax5 → ap-cp03-c1 的显式映射，
  走与参考固件一致的 `ap-cp*)` 分支（从 0:ART skip=4096 抽 bdwlan.bin 等长校准）。
  这是 WARN 级（Nwrt 同型也能在无 caldata 时先起），但补上后射频校准才完整，
  避免后续扫描/功率异常。

### 22.3 落点与验证

- 两处都改在预编译承载包内部：
  `overlay/package/network/services/nwrt-wifi/files/rootfs.tgz`
  （新增 2 个 qca-nss0 固件文件、patch read_caldata_to_fs.sh），
  重新解包→改→`tar czf` 重打包；不改内核、不改 DTS、不改构建工作流。
- 校验：新包内两份 nss0 固件 md5 与参考件一致；read_caldata `sh -n` 通过、
  含 `redmi,ax5) board="ap-cp03-c1"`；原有 IPQ6018 无线固件（bdwlan.bin /
  q6_fw.* / regdb.bin）与 8 颗 .ko 均仍在。
- 真机待验：预期 NSS core probe 不再 -12、无 `nss register id -1`，
  qca-wifi 收到 control message 完成 attach，出现 wlan0；
  且不再有 `Caldata not present` 告警。

---

## 23. 阶段二·第六轮：NSS 已 boot，caldata 抽取读到全 0x00 致 Q6 `phyrf_bdf.c:618` ASSERT（致命）

第六轮串口（2026-12-16）确认第五轮的 NSS 固件修复**完全生效**，崩溃点只剩 caldata 一处，
且根因就是第 22.2 节引入的那条 `redmi,ax5 -> ap-cp03-c1` 映射（一次错误的"WARN 修复"）。

### 23.1 进展：此前所有断点清零，NSS 正常

- `nss_driver - fw of size 862792 bytes copied ...`，随后
  `nss core 0 booted successfully` —— 不再有 `request_firmware failed: -2`
  与 `failed to load firmware: -12`，也没有 `nss register id -1`。
- Q6 上电、`QMI WLFW service connected`、regdb.bin（24348）、bdwlan.bin（65536）
  均下载成功；`mem mode [2]`，21.12 的内存预留 WARNING 仍在但合格
  （预留 0x2800000 > 请求 0x2740000）。
- 崩溃推进到 caldata 这一最后环节。

### 23.2 致命链：映射让脚本 dd 块设备读 ART，ECC 失败产出全 0 校谁数据

- overlay 挂载时（行 565-568）已出现：
  `blk_update_request: I/O error, dev mtdblock8, sector 120 ...`
  `dd: /dev/mtdblock8: I/O error`。
  mtdblock8 即 `0:ART`（分区 0x980000-0xa00000）。
- `read_caldata_to_fs.sh` 的 `ap-cp*)` 分支执行
  `dd if=$mtdblock of=.../IPQ6018/caldata.bin bs=1 count=$FILESIZE skip=4096`，
  `$mtdblock` 由 `find_mtd_part 0:ART` 得到，是 **mtdblock 块设备**。
  本机 ART 是 NAND 特殊 raw/ECC 布局，块设备按当前 ECC 模式读 offset 4096
  处触发 ECC 校验失败（logical block 15），`dd` 提前中断。
- 脚本**不检查 dd 返回值**，仍把残缺缓冲区（有效部分全是 0x00）拷成
  `/lib/firmware/IPQ6018/caldata.bin`。于是 cnss2 这次不再"skip"，而是
  `Downloading BDF: IPQ6018/caldata.bin, size: 57344`，把一份全 0 校准传给 Q6。
- Q6 固件解析这份空校准立即：
  `fatal error received ... phyrf_bdf.c:618 Assertion 0 failed`
  -> `XXX TARGET ASSERTED XXX` -> qca_ol `ath_ahb.c:1195` 断言
  -> `Oops - undefined instruction` -> kernel panic，看门狗 3 秒重启。两次启动复现。

### 23.3 修法：回退 22.2 的映射，保持"无 caldata、bdwlan.bin 兜底"

- 删除 `do_load_ipq4019_board_bin()` 里我加的
  `case "$(board_name)" in redmi,ax5) board="ap-cp03-c1";; esac`。
- 删除后板名 `redmi,ax5` 不含 "ap"，board 变量退化为 "ap"，匹配不到任何
  `ap-cp*)` 分支 -> **不生成 caldata.bin** -> cnss2 回到
  `Caldata not present. Skipping caldata download`（INFO/WARN，非致命），
  射频校准由包内已验证、且与 Nwrt 参考件 md5 一致的 `bdwlan.bin` 兜底。
- 这与"能出无线的 Nwrt 参考固件"行为完全一致（其 wifi 流程即无 caldata、
  仅 bdwlan.bin）。教训：把一条无害 INFO/WARN 当成缺陷去"修"，在没有可靠
  ART 原始读取通道时会引入致命回归；先恢复到参考行为跑通，再议是否做真 caldata。

### 23.4 落点与验证

- 仅改承载包内一个脚本：
  `overlay/package/network/services/nwrt-wifi/files/rootfs.tgz`
  内 `./lib/read_caldata_to_fs.sh`（删除 redmi 映射块，保留说明性注释）。
  采用"单条目替换"重打包：以原包为源逐成员复制、仅替换该脚本，
  其余条目（含 8 颗 .ko、qca-nss0 双固件、全部 symlink 与 mode/uid/gid/mtime）
  字节级保留。
- 本地验证：新旧包条目集合 diff 为空；逐成员元数据仅目标脚本 size 变化；
  脚本内已无 `redmi,ax5) board=` 映射；`sh -n` 通过（644 未变）；
  sha256 门禁（`apply-overlays.sh` 与 `build.yml` 两处常量）及 7 件必需件、
  NSS 双固件在位断言全部通过。改包后已同步这两处哈希常量。
- 真机待验：预期 overlay 阶段不再有 `mtdblock8 ... I/O error`，
  cnss2 不再 `Downloading caldata.bin`、改回 skip，Q6 不再
  `phyrf_bdf.c:618` ASSERT；qca-wifi 完成 FW ready/attach 后出现 wlan0，
  可在 LuCI 扫描。

> 若日后确需启用本机真实校准（改善功率/信道一致性），正路是改用 OpenWrt
> 主线对 IPQ 板的 caldata 抽取方式（MTD **字符设备** `/dev/mtd<N>` + 正确的
> raw/OOB 处理，必要时 `caldata_valid`/补 MAC），而不是直接 `dd` mtdblock；
> 该项属"跑通之后的增强"，不在当前最小改动范围内。

> **本节结论已被第 24 节取代（2026-12-16）**：拿到上游 v17.0（`AX5-NwrtKernel` 分支，实机冷启动 +
> 双频 WiFi 验证通过）的完整 rootfs 对照后确认，上游能出双频的做法恰恰是**预置一份有效
> `caldata.bin` 并让脚本跳过 ART 现场抽取**，分支写法也保留着 `ap-cp* | ap | redmi,ax5*)`。
> 本节"无 caldata、bdwlan.bin 兜底"只是中途回退态，现已改为预置 caldata。


---

## 24. 阶段二·第七轮：以 v17.0 为权威参照，预置 caldata.bin + 私有栈 phy 路径修复（2026-12-16）

拿到上游 `xmb505/ax5-32bit-wrt` 的 `AX5-NwrtKernel` 分支完整根文件系统
（`release/ax5-32bit-v17.0-rootfs.squashfs`，16076800 B；同目录 `CHECKSUM.txt`
记录各版本的官方 SHA256 与说明），
逐项与本仓承载包对照后做了四处对齐。整包 SHA256 实测
`74cf5204e518fb9a17bdafef3b7f2591e6f01a90f2af97570c9a1b2cf220f2c0`，
与上游 `CHECKSUM.txt` 记录一致（分 8 段并行拉取后拼接校验）。

### 24.1 对照结论：闭源件本就同源，真正的差异只有四处

- 8 颗闭源 `.ko`（qca_ol / umac / qdf / wifi_3_0 / mem_manager / ipq_cnss2 /
  monitor / ath_pktlog）与 v17.0 **逐字节一致**（sha256 全等）；
- IPQ6018 固件组（`bdwlan.b*` 共 22 份、`bdwlan.bin`、`q6_fw.*`、`m3_fw.*`、
  `regdb.bin`、`qdss_trace_config.bin`、`firmware_rdp_feature.ini`）与 QCA9984
  固件组也逐字节一致 → 本仓承载包确实就是 v17.0 那套，不存在"版本错配"。
- 差异只有下表四处；另有若干无害差异（上游把 `libnl-3`/`libnl-genl-3`/`libroxml`
  等做成符号链接、本仓是实体文件；上游固件热插拔脚本名是 `10-qca-nss-fw`、
  本仓是 `11-wifi-fw`），均不影响功能，未动。

| 项 | v17.0（能出双频） | 本仓改前 | 处置 |
| --- | --- | --- | --- |
| `lib/firmware/IPQ6018/caldata.bin` | **65536 B 有效校准**（sha256 `b33fc54f…`） | 无（现场抽取失败后不再生成） | **预置**（本轮核心） |
| `lib/wifi/qcawificfg80211.sh` | `cat /sys/class/net/$phy/device/ieee80211/phy${phy##wifi}/name` | `cat /sys/class/net/$phy/phy80211/name` | 采用 v17 版 |
| `lib/read_caldata_to_fs.sh` | 分支含 `ap-cp* \| ap \| redmi,ax5*)` | 第 23 轮删成 `ap-cp*)` | 恢复上游写法 |
| `etc/config/wireless` | wifi0/wifi1 带 `force_hostapd_attach '1'` | 无该选项 | 采用 v17 版 |

### 24.2 核心：caldata 是"预置"，不是"现场抽"

- v17.0 的 `read_caldata_to_fs.sh` 在 `ap-cp01-c3*)` 分支开场即
  `[ -f /lib/firmware/IPQ6018/caldata.bin ] && exit 1`。它包内**预置了 caldata.bin**，
  preinit 阶段一进函数就退出，**根本不做 ART 现场抽取**。
- 这解释了第 23 节为何"现场抽"必失败：本机 `0:ART` 走 `mtdblock` 块设备读会触发
  ECC I/O error（`dev mtdblock8, sector 120`），抽出的缓冲有效部分全 0x00，
  Q6 解析空校准即 `phyrf_bdf.c:618` ASSERT。
- 于是照上游做法：把 v17.0 的 caldata.bin 原样放进包内（sha256 与上游一致）。
- 代价与边界：这份校准携带的是 v17.0 作者机器的 radio MAC（原始 ART 前 64 KB 段，
  偏移 0x0E 起可见 `28 d1 27 e4 13 d6` / `…d7`）。本机原厂 ART 已随刷机丢失、
  块设备读取又不可靠，故先以"能起来"为先；恢复本机 MAC 属后续增强。

### 24.3 第二处：私有栈下 `iw phy` 取 phy 名的路径不同

- 改前是标准 mac80211 路径 `$(cat /sys/class/net/$phy/phy80211/name)`；
  v17.0 用 qca-wifi 私有栈路径
  `$(cat /sys/class/net/$phy/device/ieee80211/phy${phy##wifi}/name)`，共 3 处逻辑点、
  5 行（4600/4601、4605/4606、6140）。
- 走私有 qca-wifi（非 ath11k）时 `/sys/class/net/wifiN/phy80211/` 不存在，取到空值
  会让 `iw phy "" interface add …` 失败、接口建不出来；私有栈把 phy 暴露在
  `/sys/class/net/wifiN/device/ieee80211/phyN/`。这正是"radio 起来了、却始终没有
  ath/wlan 接口"的最后一环。

### 24.4 落点与验证

- 承载包重打包（仍是"以原包为源逐成员复制"）：仅 3 处替换
  （`qcawificfg80211.sh` / `read_caldata_to_fs.sh` / `etc/config/wireless`）
  + 1 处新增（`lib/firmware/IPQ6018/caldata.bin`），其余 337 个成员
  （含 8 颗 `.ko`、NSS 双固件、全部符号链接与 mode/uid/gid/mtime）字节级保留。
- 本地验证：新旧包成员集合 diff = 「仅多 caldata.bin」；逐成员哈希比对除 4 项外全等；
  新包 caldata.bin sha256 `b33fc54f…` 与上游一致；三处 phy 路径就位；
  `read_caldata_to_fs.sh` 分支为 `ap-cp* | ap | redmi,ax5*)` 且首检 caldata 存在；
  `wireless` 两段 wifi-device 均带 `force_hostapd_attach`；`sh -n` 通过。
  两处门禁常量已随后续轮次更新（当前见 `apply-overlays.sh`/`build.yml`），必需件断言新增 caldata.bin。
- 真机待验：preinit 阶段脚本因 caldata 已存在直接退出（不再有 `mtdblock8 I/O error`、
  不再有 0x00 校准），cnss2 下载 65536 B 有效校准，Q6 不再 `phyrf_bdf.c:618` ASSERT；
  qca-wifi 完成 attach 后 `iw phy` 能取到 phy 名 → 出现 ath0/ath1（wlan0/wlan1），
  可在 LuCI 扫描并看到 SSID。

> 后续增强（不属本轮）：① 用 MTD **字符设备** `/dev/mtd<N>`（正确的 raw/OOB 处理）
> 读取本机 `0:ART`，取得本机自身校准与 MAC 以替换预置件；② 若要把 NSS 固件选择改成
> 上游的 `10-qca-nss-fw` 符号链接机制也可，但当前实体文件方式已验证可用，无需动。

## 25. 阶段二·第八轮：NSS 固件版本必须与 qca-wifi 配套（12.1 → 12.2）（2026-12-16）

第七轮（v17 对齐）之后，串口第一次一路走到 **FW ready 之后的 NSS 数据面注册**，
旧的 ASSERT（`No bdf_addr` / `Need more memory` / `phyrf_bdf.c:618`）全部消失，
但出现一个全新的、也是此前从未走到的崩溃。

### 25.1 现象：NSS core 已 boot，却在 wifili 注册后内核 Oops

- `nss core 0 booted successfully`（NSS 加速核本身已正常上电运行）。
- Q6 上电、`QMI WLFW service connected`、`regdb.bin`/`bdwlan.bin` 下载成功、
  `FW ready received`，cnss2 侧全部正常；`Caldata not present` 为 WARN（预置 caldata
  已随 v17 对齐包在位，本轮日志取自对齐前那版，仅作旁证）。
- 紧接着：
  `osif_nss_wifi_soc_setup: nss-wifili:#1 register wifili function for soc 25`
  `osif_nss_wifi_soc_setup: nss register id -1 nss config 3 Target Type 19`
- 随后内核 Oops：
  `Unable to handle kernel paging request at virtual address 89aa8f00`
  `PC is at b15_dma_inv_range` ← `arm_dma_map_page` ← `qdf(_163)` ← `qca_ol` 一串
  `_1362/_1389/_1463/_2489/_2113/_557/_1602/_2304` ← `ipq_cnss2(_237)`，
  调用链起于 `rproc_boot` 完成后的 qca-wifi probe，最终 panic + 3 秒重启，两次复现。

含义：qca-wifi 在向 NSS 注册 wifili（`Target Type 19`）时拿到 `id -1`（注册失败），
但上层未中止，继续对一个无效/未初始化缓冲做 DMA map，cache 维护指令
（`b15_dma_inv_range`，Cortex-A7 的 dcache invalidate by MVA）打到无有效页表的地址，
触发 translation page fault。**根因不在 DMA/coherent pool，而在 NSS 注册握手失败。**

### 25.2 根因：包内 NSS 固件是 12.1，与这套 wifi 主机驱动期望的 12.2 不配套

- 8 颗 wifi `.ko`（qca_ol / umac / qdf / wifi_3_0 / mem_manager / ipq_cnss2 /
  monitor / ath_pktlog）与 v17.0 rootfs 内对应文件 **sha256 逐字节相同**，主机侧同源。
- 唯一版本错位的是 NSS 固件：
  - 本仓追加的实体：`qca-nss0-retail.bin` 862792 B，`strings` 内为
    **`NSS.FW.12.1-069-CP.R`**（取自另一台参考固件，能让 NSS core boot，但与本套
    wifi 驱动的 wifili 注册协议不匹配）。
  - v17.0（能出双频）：`qca-nss0-retail.bin` 861416 B，
    **`NSS.FW.12.2-156-CP.R`**。
- NSS 固件能 boot 只代表 NSS 核与内核侧 `qca-nss-drv` 的基础握手通过；wifi 主机驱动
  还要按自身编译期约定的 wifili 接口版本（`Target Type 19`、`nss_register_wifili_if`
  等，已确认 v17 的 `qca-nss-drv.ko` 导出了 `nss_register_wifili_if` /
  `nss_wifili_thread_scheme_alloc` 等全套 wifi3.0 接口）与 NSS 固件二次握手。
  12.1 固件不识别这次注册 → `id -1` → 上层沿用无效上下文 → DMA Oops。
- 教训：**NSS core booted 不等于 NSS wifi 数据面可用**；判据要看
  `osif_nss_wifi_soc_setup ... register ... id` 是否为非 -1，而不是只看 boot 日志。

### 25.3 修法：两份实体 NSS 固件都换成 v17 的 12.2-156

- 沿用本仓"直接放实体文件"的加载方式（内核 `request_firmware("qca-nss0.bin")`
  直读，已验证能加载；不引入 v17 的 `10-qca-nss-fw` hotplug 指针/符号链接机制，
  改动最小），把包内 `lib/firmware/qca-nss0.bin` 与 `qca-nss0-retail.bin`
  **两份实体**都替换为 v17 的 861416 B `NSS.FW.12.2-156-CP.R`
  （sha256 `d1a32f13…`）。
- 重打包仍为"以原包为源逐成员复制"：341 个成员仅这两个的内容/size 变化，
  其余 339 个（8 颗 .ko、IPQ6018 全部固件、caldata.bin、符号链接、mode/uid/gid/mtime）
  字节级保留。
- 两处门禁（`scripts/apply-overlays.sh`、`.github/workflows/build.yml`）的必需件
  抽样新增 `qca-nss0.bin` / `qca-nss0-retail.bin`，sha256 常量更新为新包值
  `8503a8ab…`；以后若有人换回 12.1 旧固件，push 阶段即被拦下。

### 25.4 验证与待验

- 本地：新旧包成员集合一致（341=341）；逐成员 sha256 仅两个 NSS 固件不同，
  其余内容与元数据全等；两份新固件 `strings` 均报 `NSS.FW.12.2-156-CP.R`；
  两处门禁逻辑用真实包模拟全部命中；`bash -n`、workflow YAML 解析通过。
- 真机待验（阶段 2 重编刷机）：`osif_nss_wifi_soc_setup` 的 `nss register id`
  不再是 -1，不再有 `b15_dma_inv_range` Oops；qca-wifi 完成 attach，
  随后按 24.3 的私有栈 phy 路径出现 ath0/ath1（wlan0/wlan1），可在 LuCI 扫描。
- 后备：若换 12.2 固件后仍 `id -1`，再排查内核侧 `qca-nss-drv`——本仓该模块由基线
  开源源码内建编译，而 v17 用的是随固件配套的预编译 `qca-nss-drv.ko`（330616 B，
  vermagic 同为 `5.4.213 SMP preempt mod_unload ARMv7 p2v8`，含全套 wifi3.0 导出）。
  届时可评估改用 v17 的预编译 NSS 模块（需把内建改为模块化并核对符号闭包），
  属下一步，不在本轮最小改动内。


---

## 26. 阶段二·第九轮：NSS 内核三件套改由承载包提供（真机 id -1 的收尾 + CI 撞 opkg 文件冲突）（2026-12-16）

第 25 轮把 NSS 固件从 12.1 换到 12.2 之后，真机串口**崩溃点一字未变**：NSS 核本身完全正常
（`nss core 0 booted successfully`，`fw of size 861416` 即 12.2），QMI WLFW / regdb / bdwlan 全过，
但 `osif_nss_wifi_soc_setup` 仍拿 `nss register id -1 nss config 3 Target Type 19`，
紧接着 `b15_dma_inv_range` Oops（`Modules linked in: ... qca_nss_drv qca_nss_dp cfg80211 qca_ssdk ipq_cnss2`）。
既然换固件不动症状，固件版本就不是根因；剩下的一环是**内核侧的 NSS 驱动**——
基线内编的 `qca_nss_drv` 与包内预编译 qca-wifi（NWRT QSDK 12.2）的 wifili 数据面接口不配套。

### 26.1 修法（本轮第一步）：承载包改用 v17.0 的整套预编译三件套

- 从同源同构的 AX5-NwrtKernel v17.0 rootfs 原样取 `qca-ssdk.ko` / `qca-nss-dp.ko` /
  `qca-nss-drv.ko`，放进 `overlay/package/network/services/nwrt-wifi/files/rootfs.tgz`
  的 `lib/modules/5.4.213/`（vermagic 与自建内核、包内 wifi 模块逐字一致：
  `5.4.213 SMP preempt mod_unload ARMv7 p2v8`）；并补上 `etc/init.d/qca-ssdk`、
  `etc/init.d/qca-nss-drv` 两个**实体脚本**（原先包内 `etc/rc.d/S16qca-ssdk`、
  `S70qca-nss-drv` 是指向不存在的实体的悬空软链）。
- 加载链自足、不依赖基线 feed 包：包内 `etc/init.d/qcawifi-config-cmd` 的
  `boot_dependency()` 按 `ssdk -> dp -> drv` 顺序 `insmod`，每步都有
  `[ -f /lib/modules/*/xxx.ko ]` 存在判断。
- **符号闭包（逐名核对，不是抽样）**：`qca-nss-drv.ko` 共 157 个未定义符号，其中 9 个由
  **同一套** dp/ssdk 提供 —— `nss_dp_get_netdev_by_nss_if_num`、`nss_dp_is_in_open_state`、
  `nss_dp_override_data_plane`、`nss_dp_receive`、`nss_dp_restore_data_plane`、
  `nss_dp_start_data_plane`、`nss_phy_tstamp_rx_buf`（以上 dp）与 `ppe_vsi_alloc`、
  `ppe_vsi_free`（以上 ssdk）；其余 148 个全部由内核导出。三颗是**配套件**，
  必须成套装，不能与基线内编的那三颗混用。
- `qca_ol` / `umac` / `wifi_3_0` 的 `nss_*` 未定义引用在 drv 导出集合中缺失 0 个
  （`nss_register_wifili_if` / `nss_wifili_thread_scheme_alloc` 等 wifi3.0 全套都在）。
- ecm / bridge-mgr / pppoe / vlan / macsec / mcs 等加速件非无线启动必需，本轮不引入。

### 26.2 第一步留下的坑：三件套与基线 feed 包**同名同路径**，CI 在最后一个包炸

第一步只往包里加文件、没动配置，CI 一路编到 `package/install` 才失败：

```
Collected errors:
 * check_data_file_clashes: Package nwrt-wifi wants to install file .../etc/init.d/qca-nss-drv
        But that file is already provided by package  * kmod-qca-nss-drv
 * ... /etc/init.d/qca-ssdk                  provided by  * kmod-qca-ssdk-nohnat
 * ... /lib/modules/5.4.213/qca-nss-dp.ko    provided by  * kmod-qca-nss-dp
 * ... /lib/modules/5.4.213/qca-nss-drv.ko   provided by  * kmod-qca-nss-drv
 * ... /lib/modules/5.4.213/qca-ssdk.ko      provided by  * kmod-qca-ssdk-nohnat
 * opkg_install_cmd: Cannot install package nwrt-wifi.
make[2]: *** [package/Makefile:68: package/install] Error 255
```

- 根因：本基线（`everything411/qsdk @ 5de7531`）自带内编的 `kmod-qca-nss-drv` /
  `kmod-qca-nss-dp` / `kmod-qca-ssdk-nohnat` 三包，而 `diffconfig-stage2` 从第 2 轮起
  一直选着它们（含"有线最小集"里的 dp / ssdk）。两个提供者写同一批文件，
  opkg 的 `check_data_file_clashes` 直接拒绝安装 `nwrt-wifi`。
- 代价特征：**失败在最末尾**（`package/install`），前面几十分钟编译全白跑；
  且报错与内核 / DTS 无关，容易误判成配置写错。

### 26.3 定案：一份文件只能有一个提供者 —— 阶段二关掉基线那三包

- `configs/diffconfig-stage2`：把"有线最小集"里的 `CONFIG_PACKAGE_kmod-qca-nss-dp=y`、
  `CONFIG_PACKAGE_kmod-qca-ssdk-nohnat=y` 与阶段二那项 `CONFIG_PACKAGE_kmod-qca-nss-drv=y`
  一并改成 `# ... is not set`；ssdk / dp / drv 三颗改由 `nwrt-wifi` 承载包唯一提供。
- `overlay/package/network/services/nwrt-wifi/Makefile`：`DEPENDS` 去掉 `+kmod-qca-nss-drv`
  （本包自带，留着反而因该符号未选而告警）。
- 阶段一不受影响：`diffconfig-stage1` 没有 `nwrt-wifi`，仍用基线内编的
  `kmod-qca-nss-dp` / `kmod-qca-ssdk-nohnat` 走纯有线。
- 新增硬校验（`scripts/build.sh`，紧跟子目标校验之后）：阶段二在 `defconfig` 收敛**之后**
  再核一遍 —— 先确认 `CONFIG_PACKAGE_nwrt-wifi=y`，再逐颗确认那三包没被 select 回来，
  命中即立刻失败。把"撞车"从末尾 40 分钟的 `package/install` 提前到配置阶段，
  不依赖 `defconfig` 的默认值行为。
- 承载包本体与两处门禁（`scripts/apply-overlays.sh`、`.github/workflows/build.yml`）的
  sha256 常量、成员抽样**均不变**：本轮没有再改包内容。

### 26.4 验证与待验

- 本地：`bash -n` 通过（`build.sh` / `apply-overlays.sh`）；`diffconfig-stage2` 的
  `# ... is not set` 行经 `build.sh` 自带 `merge_config_fragment` 的 keyof 语义核对，
  确认会以否定形态合并进 `.config`；workflow YAML 解析通过；模拟 CI 门禁全命中。
- 真机待验（重编刷机）：`osif_nss_wifi_soc_setup` 的 `nss register id` 不再是 -1、
  无 `b15_dma_inv_range` Oops，qca-wifi 完成 attach，随后按 24.3 的私有栈 phy 路径
  出现 ath0 / ath1（wlan0 / wlan1），可在 LuCI 扫描。
- 若三颗预编译件与自建内核仍有隔阂（insmod 报 `invalid module format` 或
  `Unknown symbol`），下一手是只把 `qca-nss-drv.ko` 换成 v17 那颗、`dp` / `ssdk`
  仍留基线内编 —— 前提是先核实基线 dp/ssdk 确实导出 26.1 那 7 个 dp/ssdk 符号。

---

## 27. 阶段二·第十轮：换基线到 xmb505 同源树，NSS 改回树内自编（2026-12-16）

### 27.1 为什么换基线

- 第二十一节到第二十六节，卡点始终是 `osif_nss_wifi_soc_setup` 拿 `nss register id -1`，
  紧跟 `b15_dma_inv_range` Oops。第二十五节已排除「NSS 固件版本」（12.1→12.2 崩溃点一字未变）；
  第二十六节把三颗预编译件（`qca-ssdk`/`qca-nss-dp`/`qca-nss-drv`）从同源 v17.0 rootfs
  搬进承载包。真机串口（2026-12-16 复核）显示：`qca-ssdk module init succeeded` 之后，
  **v17 的 `qca-nss-dp`** 打印 `EDMA ver 1 hw init / HW Reset completed`，随即在建 EDMA ring
  做 DMA 映射时崩 —— `PC=dma_cache_maint_page`、`LR=b15_dma_map_area`，调用者在 `[qca_nss_dp]`
  模块内部。本质是它把一个**野 page 指针**交给 `dma_map_page`。

### 27.2 根因：跨内核树的二进制不能混用

- 承载包里每颗 `.ko` 的内嵌构建路径都指向同一棵树、同一个构建者：
  `/home/mosheng/ipq60xx/build_dir/target-arm_cortex-a7.../linux-ipq60xx_ipq60xx_32/linux-5.4.213`，
  wifi 版本串 `qca-wifi-g7682368-dirty-lowmem-profile`。
- 我们的内核是 `everything411/qsdk` 那棵树编的 5.4.213。两边 **vermagic 字符串相同**，只够通过
  `insmod` 的表层检查；但 `qca-nss-dp` 是直接操作 EDMA 硬件寄存器、ring 内存与 DMA 的底层件，
  两棵树在 `struct page` / DMA / ring 数据结构上的**二进制约定不一致**，第一次 `dma_map_page` 就踩空。
- 第二十六节只核对了「函数名符号闭包」，没覆盖**数据结构与硬件行为契约**这层 —— 所以“符号全对”
  并不等于“能跑”。这也解释了为什么 `ssdk` 不崩、`dp` 先崩：`ssdk` 主要管交换芯片/PHY 寄存器，
  不碰 NSS EDMA ring 的 DMA。

### 27.3 做法：默认基线换成 xmb505 同源树，NSS 改回树内自编

- `scripts/fetch-base.sh` 默认 `--variant` 由 `primary` 改为 **`ax5`** =
  `xmb505/ax5-32bit-wrt @ Redmi-AX5 @ fa6134e5c4a3`。它就是产出红米 AX5 可运行固件
  （Nwrt / QSDK 12.2，`ipq60xx_32`）的那棵 QSDK 树。
- 该树自带：AX5 设备树（`target/linux/ipq60xx/files/`）、AX5 镜像配方（`config@cp03-c1` +
  `-squashfs-factory.ubi`）、**NSS 内编源码**（`qca/feeds/nss-host/qca-nss-{drv,dp}` 与 ssdk 的
  `nohnat` 变体）、以及 `nwrt-wifi` 预编译无线栈包。
- **NSS 提供者回到树内自编**：`configs/diffconfig-stage2` 把 `kmod-qca-nss-dp` /
  `kmod-qca-ssdk-nohnat` / `kmod-qca-nss-drv` 三颗选回 `=y`（第二十六节曾显式关掉）。
  它们与 `nwrt-wifi` 预编译 qca-wifi 出自**同一套 QSDK 12.2 / 同一内核 5.4.213**，
  wifili 数据面注册配套。`build.sh` 的阶段二硬校验随之由「禁止选中」翻转为「三颗必须选上」。
- **承载包不再自带那三颗 `.ko`**：`overlay/package/network/services/nwrt-wifi/files/rootfs.tgz`
  先移除 `qca-ssdk.ko` / `qca-nss-dp.ko` / `qca-nss-drv.ko` 三颗模块与 `etc/init.d/qca-ssdk` /
  `etc/init.d/qca-nss-drv` 两个 init 脚本（改由内编包提供）；本轮再移除随其失效的
  `etc/rc.d/S16qca-ssdk` / `etc/rc.d/S70qca-nss-drv` 两个启动软链（悬空链接，目标已不存在）。
  其余成员（`qca_ol`/`qdf`/`umac`/`wifi_3_0` 等 8 颗 wifi 件、固件、caldata）字节级保留。
  `Package/nwrt-wifi` 的 `DEPENDS` 恢复上游写法，写回 `+kmod-qca-nss-drv`。
  本轮包成员数 341 → 339，新 sha256 `d14c083d…`（两处门禁 + 三处文档同步）。
- **两棵树结构几乎同源**，所以本仓既有资产在新基线下**继续适用、无需改动**：镜像配方
  （`image/Makefile` 已收窄为单机型 `ipq6018-ax5`）、`ubinize-ipq60xx_32.cfg`、`scripts/mkits.sh`、
  dts 落点（`overlay/qca/src/linux-5.4/arch/...`，因为外部内核树模式**只 ln -s、不复制 target files**）、
  SMEM 分区解析器与 `patch-vendor-tree.sh` 的三项登记（新树 dts/Makefile 已登记 `ipq6018-ax5.dtb`，
  该项幂等跳过；`pcie-qcom.c` 的 `qcom_pcie_set_link_speed` 签名与新树逐字一致，符号导出照旧）、
  `ipq60xx_32/config-default`（本仓版含 256MB 档等 AX5 定制）。

### 27.4 验证与待验

- 本地：`bash -n`（`build.sh` / `apply-overlays.sh` / `fetch-base.sh`）通过；workflow YAML 解析通过；
  `diffconfig-stage2` 三颗改回 `=y` 经 `merge_config_fragment` 的 keyof 语义核对为肯定形态；
  承载包重打后 sha256 与两处门禁、成员抽样一致（模拟 CI 门禁全命中）。
- 真机待验（换基线重编刷机）：`osif_nss_wifi_soc_setup` 的 `nss register id` 不再是 -1，
  无 `b15_dma_inv_range` Oops；`qca-ssdk / qca-nss-dp / qca-nss-drv` 依次加载成功；
  随后按 24.3 的私有栈 phy 路径出现 ath0 / ath1（wlan0 / wlan1），可在 LuCI 扫描。
- 后备：若树内自编 NSS 与预编译 qca-wifi 仍不配套（`insmod` 报 `Unknown symbol`，或仍在
  `osif_nss_wifi_soc_setup` 拿 -1），下一手是把 `qca-nss-drv.ko` 单独换回 `nwrt-wifi` 包内
  v17.0 那颗（`dp`/`ssdk` 仍留树内自编），或整体回到第二十六节的「承载包自带三件套 + 关内编」形态。
## 28. 阶段二·第十一轮：换基线后首次全量构建，卡在宿主包 libjson-c（2026-12-16，CI run 49872923393）

### 28.1 现象

- `build-full`（`variant=ax5`、`stage=2`）全量构建跑到 19:17:49 断掉，退出码 2，**没有任何固件产物**。
- 失败链（`build` 步骤日志尾部）：
  `configure: error: C compiler cannot create executables`（`build_dir/hostpkg/json-c-0.12.1`）
  → `make[3]: *** [.../json-c-0.12.1/.configured] Error 77`
  → `make[2]: *** [package/Makefile:117: package/libs/libjson-c/host/compile] Error 2`
  → `make[1]: *** [.../stamp/.package_compile] Error 2`
  → `make: *** [toplevel.mk:254: world] Error 2`。
- 断点在**宿主（x86_64）包的编译**上，连内核都还没编完 —— 不是无线栈、也不是 NSS 的问题。

### 28.2 根因：基线树里写死了 GCC 14 专有的 `-Wno-error=` 选项

- xmb505 树 `package/libs/libjson-c/Makefile` 第 33 行：
  `HOST_CFLAGS += -Wno-implicit-fallthrough -Wno-error=calloc-transposed-args`。
- `-Wcalloc-transposed-args` 是 **GCC 14** 才引入的警告名，这一行无条件带上、没有版本判断。
- GCC 对「**未知警告名**的 `-Wno-error=`」**不是给警告，而是直接致命报错**：
  `cc1: error: '-Wno-error=calloc-transposed-args': no option '-Wcalloc-transposed-args'; did you mean '-Wmemset-transposed-args'?`（exit 1）。
  GitHub `ubuntu-22.04` runner 的系统 gcc 是 **11.4.0**；本地同版本 gcc 实测复现一致。
- 于是 autoconf 得到 `checking whether the C compiler works... no`，json-c 的 host 版 configure 中止。
- 为什么同批的 usign / ncurses 没事、只有 json-c 挂：这个选项**只写在 libjson-c 自己的 Makefile** 里，
  不是全局 `HOST_CFLAGS`（该字面量在本仓与基线树里只在那一处出现）。

### 28.3 修法：宿主 gcc 自适应，只删「当前 gcc 不认识」的选项

- 探测与清理逻辑独立成脚本 `scripts/check-host-gcc-cflags.sh`（可脱离构建流水线单独运行做体检）：
  - 用宿主 gcc 逐个探测 `-Wno-error=<名字>` 是否被识别（`gcc -Wno-error=X -c probe.c`）；
  - **认识就原样保留**（例如将来 runner 升到 GCC 14），**不认识才删**；删完断言行数不变、
    被删选项不再出现、文件里仍有 CFLAGS/CXXFLAGS 变量；沿用「落盘前自检 + 失败即 die」。
  - 默认只体检（列出隐患、退出码非 0）；加 `--fix` 才就地清除。
- 候选范围 = 定点文件 `package/libs/libjson-c/Makefile` + `package/`、`include/`、`rules.mk` 下
  含 `-Wno-error=` 的 `Makefile`/`*.mk`（跳过 `feeds/`、`build_dir/`），一次把同类隐患扫全。
- `scripts/patch-vendor-tree.sh` 的「任务 4」只做委托（正式运行传 `--fix`，dry-run 传 `--dry-run`）；
  由 `apply-overlays.sh` 收尾调用 `patch-vendor-tree.sh` 时自动执行 —— 本地与云端共用同一份探测逻辑，
  避免两处各自演化后对同一棵树给出不同判定。

### 28.4 换基线本身没问题（本轮 CI 已证实）

- `build` 步骤日志：`[build] 阶段二 NSS 提供者校验通过：ssdk / dp / drv 三颗均由默认基线内编包提供（与 nwrt-wifi 预编译件同源）`
  —— 第二十七节的核心目标（NSS 改回树内自编、消除跨树二进制混用）在真实构建里成立。
- 同一条日志里，32 位子目标落定、内核 NEW 符号落定、overlay/dts/parsers 登记断言、
  阶段二硬校验全部通过；构建纯粹死在宿主包的编译器兼容性上。
- 因此本节修复与第二十七节的基线选择**互不冲突**：改的是「基线树里写死的 GCC 版本假设」，不是基线本身。

### 28.5 待验

- 重跑 `build-full`（`variant=ax5`、`stage=2`）：`package_compile` 不再停在 libjson-c，
  应一路走到 `bin/targets/ipq60xx/ipq60xx_32/` 产出 `*-squashfs-factory.ubi` 与 `*-sysupgrade.bin`。
- 若还有别的宿主包报同样的 `C compiler cannot create executables`，先看它是不是也写死了
  某个「当前 gcc 不认识」的 `-Wno-error=` 选项 —— 任务 4 已把 `package/`、`include/` 纳入扫描范围，
  正常情况下会被一并清掉。

### 28.6 独立体检入口（本轮新增）

- 新增 `scripts/check-host-gcc-cflags.sh`，可脱离构建流水线单独跑，**默认只体检、不动文件**：

  ```
  ./scripts/check-host-gcc-cflags.sh --tree ../qsdk       # 列出隐患；退出码 1 表示有不兼容选项
  ./scripts/check-host-gcc-cflags.sh --tree ../qsdk --fix # 体检并就地清除
  ```

- 退出码：`0` 全部相容（或 `--fix` 后已相容）、`1` 体检发现隐患、`2` 参数/环境错误；
  适合放进 CI 的「构建前体检」步骤，在拉起全量编译前就暴露同类隐患（不必等构建跑到宿主包才崩）。
- 本地实测（宿主 gcc 11.4）：`-Wno-error=calloc-transposed-args` 判「致命」、
  `-Wno-error=implicit-fallthrough` 判「保留」；`--fix` 后仅移除前者、行数不变、复检退出 0、二次运行幂等。
  委托链路也实测：`patch-vendor-tree.sh --tree <假树>` 正式运行自动清除、`--dry-run` 只报告不落盘。


## 29. 阶段二·第十二轮：换基线后真机首启，崩点后移到 wifili 注册 —— drv 单独换回 v17 配套预编译件（2026-12-17）

### 29.1 现象：第二十七节的 EDMA 崩溃已消失，崩点精确后移

- 刷入第 28 节修完 libjson-c 后首次全量构建出的固件（FIT 内核 `Linux-5.4.213`、ARM 32 位、
  `config@cp03-c1`、`ipq6018-ax5` dtb，构建串 `r0-fa6134e5c`），串口两次启动现象一致：
- 换基线目标达成 —— 这一段全部正常：
  `qca-ssdk module init succeeded` → `EDMA ver 1 hw init / HW Reset completed` →
  `NSS Data Plane driver` → `fw ... 861416 bytes copied ... nss_id : 0` →
  `nss core 0 booted successfully`。**第 27 节那个 `qca_nss_dp` 里的 `b15_dma`/EDMA DMA 崩溃不再出现。**
- 随后 Q6 与板数据全部就绪：`Subsystem 12 restart`、`Pil access control booting Q6`、
  CNSS `Subsystem Down/Up`、`bdwlan.bin/board.bin/QCN9000HW.1.0(CNSS2).ini`、
  `caldata ... valid, skip cal extract`、`WLAN firmware regdb.bin download successful`。
- 真正断点（两次完全相同）：
  - `osif_nss_register_module: NSS wifi ops registered` 成功；
  - `osif_nss_wifi_soc_setup` →
    `nss-wifili:#1 register interface:25 type:0 MAC [..] radioId 0 soc 25` →
    **`nss register id -1 nss config 3 Target Type 19`**；
  - 紧跟 `HTC Rx: insufficient length, got:20 expected=8712, HTC_flags:0x0`；
  - 第一次：`Unable to handle kernel paging request at virtual address 8810c020`，
    PC=`dma_cache_maint_page`，调用链 `arm_dma_map_page → [qdf] → [qca_ol](ol_ath_attach) → wifi_3_0 init`；
  - 第二次（Q6 SSR 重启后再 attach）：qca_ol 里 `undefined instruction ... PC=_1602+0x368`，
    经 cnss2 `rproc_boot` notifier 再次进入同一路径，`Kernel panic - not syncing: Fatal exception`。

### 29.2 已逐项排除（不是这些原因）

- **NSS 固件 profile / 版本**：实测加载的 retail 固件 **861416 字节**，与 v17.0 rootfs 内
  `lib/firmware/qca-nss0-retail.bin` 字节数、sha 完全一致；hotplug 也是「有 enterprise 用 enterprise、
  否则 retail」，v17 同样落到 retail。固件不是变量。
- **内存档**：v17 release `.config` 与本仓都是 `CONFIG_KERNEL_IPQ_MEM_PROFILE=256`，
  nss-drv 同样按 LOW 档编（`NSS_MEM_PROFILE_LOW`）；DTS 的 256MB Q6/BDF/caldata 布局已生效。
- **DTS / 板数据 / caldata / regdb**：第 24 节的预置 caldata 通过校验、Q6 固件与 regdb 下载成功，
  `qcom,board_id`/内存区无报错。
- **符号闭包**：现编 drv 这次没有任何 `Unknown symbol`、能正常加载，NSS core 0 boot 成功 ——
  说明 dp/ssdk↔drv 的内核符号都解析得到，问题不在「能不能 insmod」。

### 29.3 根因：现编 qca-nss-drv 与预编译 qca-wifi 的 wifili 消息 ABI 有版本代差

- 现编 NSS 走基线树 `qca/src/qca-nss-drv`（feed 用 `local-development.mk` 取树内源），该树内 nss-drv
  的提交停在 **2024-01**；而承载包里的 qca-wifi 是 `qca-wifi-g7682368-dirty-lowmem-profile`，
  按 **2023-01 配套**的 NSS 接口编译。
- `osif_nss_wifi_soc_setup` 向 NSS 注册 wifili soc 动态接口时，两边对**同一条 wifili 消息的结构长度/
  编号约定不一致**：NSS 侧回的包 `got:20`，qca-wifi 侧按自己的头文件 `expected=8712`，于是注册被拒、
  动态接口号返回 **-1**（`nss_dynamic_interface_alloc_node` 对 ALLOC_NODE 收 NACK 即返回 -1）。
- qca-wifi 没有对「注册失败」做硬返回，仍继续 `ol_ath_attach`，在 NSS context 无效的情况下下发缓冲、
  做 `dma_map_page`，把野地址交给 `dma_cache_maint_page` 而崩。
- 关键判据：`dp`/`ssdk` 走的是 EDMA 硬件/交换寄存器通道，**不经过 wifili 消息 ABI**，所以它们现编
  完全正常；只有 **drv 这一颗**处在 qca-wifi↔NSS 的 wifili 消息边界上。这与第二十七节「跨树数据结构
  约定不一致」是同类问题，但位置从 EDMA ring 收敛到了 wifili 消息。

### 29.4 改法：ssdk/dp 继续内编，仅 drv 换回与 qca-wifi 严格配套的 v17.0 预编译件

- 沿用第 27.4 节写下的首选后备：把 `qca-nss-drv.ko` 单独换成 v17.0 rootfs 内那颗
  （sha256 `636c9d7b…`，330616 字节，vermagic `5.4.213 SMP preempt mod_unload ARMv7 p2v8`），
  随 `nwrt-wifi` 的 `rootfs.tgz` 下发到 `lib/modules/5.4.213/qca-nss-drv.ko`；`dp`/`ssdk` 保留树内自编。
- **符号闭包已逐字核对成立**：v17 drv 的 `depends=qca-nss-dp,qca-ssdk`，未定义符号里对 dp 的依赖恰为
  6 个 `nss_dp_*`（receive/is_in_open_state/override/start/restore/get_netdev_by_nss_if_num）；
  基线树现编 dp 的 `qca/src/qca-nss-dp/exports/nss_dp_api_if.h` 里这 6 个**同名、同原型齐全且导出**，
  v17 dp 的 `__ksymtab_strings` 也确实导出这 6 个；ssdk 无依赖。vermagic 一致，可直接混挂。
- 配套工程改动（避免文件冲突 / 缺依赖）：
  - `configs/diffconfig-stage2`：`CONFIG_PACKAGE_kmod-qca-nss-drv` 改为
    `# ... is not set`（**关内编**，否则内编包也写 `qca-nss-drv.ko` 同路径，opkg check_data_file_clashes）；
    `kmod-qca-nss-dp=y`、`kmod-qca-ssdk-nohnat=y` 保留。
  - `nwrt-wifi/Makefile` 的 `DEPENDS` 去掉 `+kmod-qca-nss-drv`，改为
    `+kmod-qca-nss-dp +kmod-qca-ssdk-nohnat`（drv 现在由本包自带，不走包依赖）。
  - `rootfs.tgz` 在原 339 个成员基础上**只新增** `lib/modules/5.4.213/qca-nss-drv.ko`，
    其余成员逐字节 sha 比对零差异；新包 340 成员，sha256 `9d53806733e1b8cf7f8abd86cf8deb8330c136b5a549bc29b391985d3032e894`。
  - 两处功能门禁（`scripts/apply-overlays.sh`、`.github/workflows/build.yml`）的期望 sha 同步为新值，
    并把 `qca-nss-drv.ko` 加入包内必含断言；`scripts/build.sh` 阶段二硬校验反转为
    「dp/ssdk 必须选上、drv 必须关闭内编、且承载包内必须带 v17 drv.ko」。
- 加载顺序不变：包内 `S11qcawifi-config-cmd` 的 `boot_dependency()` 仍按
  `/lib/modules/*/qca-ssdk.ko → qca-nss-dp.ko → qca-nss-drv.ko` 的文件存在性依次 `insmod`，
  现编 ssdk/dp 与包内 drv 由此按同一顺序挂到同一内核。

### 29.5 待验（重编刷机后串口核对）

- `osif_nss_wifi_soc_setup` 的 `nss register id` 是 **>=0 的动态接口号**（不再是 -1），
  无 `HTC Rx: insufficient length ... expected=8712`，无 `dma_cache_maint_page`/`undefined instruction` Oops。
- 模块链：现编 `qca_ssdk` → 现编 `qca_nss_dp`（EDMA 正常）→ **包内 v17 `qca_nss_drv`** 依次加载，
  `depends` 解析无 `Unknown symbol`。
- 随后按 24.3 的私有栈 phy 路径出现 `ath0`/`ath1`（`wlan0`/`wlan1`），LuCI 能扫描。
- 后备的后备：若包内 v17 drv 与现编 dp 在运行期仍有数据结构层面的不匹配（注册成功但收发异常），
  再把 `dp`（必要时连同 `ssdk`）也换回包内 v17 配套预编译件（本地 `_nssfix/trio` 三颗 sha 与
  v17 rootfs 一致，可整组回填）；那将回到第 26 节「承载包自带三件套 + 关内编」的形态。

## 30. 阶段二·第十三轮：CI 门禁误杀 —— pipefail 下的 tar|grep -q 与 cd $TREE 后的相对路径（2026-12-17）

### 30.1 现象（CI run 49872923393，`variant=ax5`、`stage=2`）

- `build-full` 在 `build.sh` 校验段退出 1，末尾为：
  `[build][ERROR] 承载包 overlay/package/network/services/nwrt-wifi/files/rootfs.tgz 内缺少
  lib/modules/<ver>/qca-nss-drv.ko（v17 配套预编译件）；已关闭内编 drv，包内必须带这颗。`
- 但仓内那份包**确实带这颗**：340 成员、sha256 `9d538067…`，`tar tzf` 里可见
  `./lib/modules/5.4.213/qca-nss-drv.ko`。故这是**门禁误杀**，不是包缺件；本次构建一步未编、未出件。

### 30.2 两个彼此独立的缺陷（只修一个仍会失败）

1. **相对路径（本次 CI 的直接死因）**：`build.sh` 在参数解析后即 `cd "$TREE"`（源码树），
   而该存在性断言写的是**仓库相对路径** `overlay/package/…/rootfs.tgz`；运行时 CWD 已是源码树，
   该路径不存在 ⇒ `[ ! -f "$_drv_pkg" ]` 恒真 ⇒ 直接 die。修法：改用脚本头部已定义的
   `$REPO_ROOT` 拼绝对路径。die 文案里的 `${_drv_pkg#"$REPO_ROOT/"}` 只做展示，报错串形状不变。
2. **`set -o pipefail` + `tar tzf … | grep -q`**：`grep -q` 命中即退出，`tar` 写 stdout 被打断，
   报 `tar: stdout: write error`、退出码 **2**；`pipefail` 把整条管道判为失败 ⇒ `! pipeline` 为真 ⇒
   **仍判「缺件」**。修法：先把清单**整份收进变量**（`_drv_list="$(tar tzf "$_drv_pkg" 2>/dev/null || true)"`），
   再用 here-string 匹配（`grep -q … <<<"$_drv_list"`）——与 `apply-overlays.sh` 同一写法。
   实测：同一条判据在 `set -o pipefail` 下退出 2、在 `set +o pipefail` 下退出 0。

### 30.3 为什么本地自检没抓到

- 本地自检是在**仓库根**直接跑那条判据，路径成立，**绕过了缺陷 1**；
- 那次用 `grep -c`（读全量、`tar` 正常退出）统计匹配，**绕过了缺陷 2**。
- 教训：门禁的自检必须**复刻真实执行环境**——把 CWD 切到源码树、并带上 `pipefail` 再验。

### 30.4 同类写法一并改造

- `.github/workflows/build.yml` 的整包抽样（同为 `tar -tzf … | grep -qxF`）：改为循环前
  `list="$(tar -tzf "$f")"`，循环体 `grep -qxF "$w" <<<"$list"`。Actions 的默认 shell 自带
  `pipefail`，不改则 **push 阶段门禁同样会误杀**。
- `scripts/apply-overlays.sh` 的 `printf … | grep -qxF`：统一改成 here-string（printf 单行输出
  本无 SIGPIPE 风险，改是为消灭同形写法、避免将来踩坑）。
- `scripts/verify-kernel-config.sh` 的 `printf … | grep -c .` **保留不动**：`grep -c` 读全量输入、
  不提前退出，`tar`/`printf` 都能正常结束，无此问题。

### 30.5 本地复刻验证（假源码树跑真 `build.sh`）

- 造一棵假树（`scripts/feeds` 打桩、`make defconfig` 用最小 Makefile 追加 `CONFIG_TARGET_SUBTARGET`），
  让 `build.sh` 真正执行到 `cd "$TREE"` 之后的门禁段：**修复前复现同一条 die；修复后打出**
  `[build] 阶段二 NSS 提供者校验通过：ssdk / dp 由默认基线内编，drv 由承载包 v17 配套预编译件提供…`
- 负例：从清单里抽掉 `qca-nss-drv.ko` 行后，判据**仍判缺件** ⇒ 门禁没有形同虚设；正例复核在位。
- 另跑 `build.yml` 抽样逻辑（pipefail 环境）：10 个成员全部命中。

### 30.6 已知噪声（非本仓缺陷）

- 同一份日志里还有 `fatal: remote error: upload-pack: not our ref ee53a240…` 与
  `fatal: Invalid revision range ee53a240..HEAD` 各两次，来自 `feeds update` 对外部 feed 仓库的拉取
  （该 pin commit 在上游已被移除）。**不影响本仓构建**（`feeds update/install` 仍返回 0，构建照常推进）；
  `ee53a240` 在本仓与基线树 `feeds.conf*` 里均无踪迹。若之后出现据此的缺包报错，再按缺件 feed 处理。

## 31. 阶段二·第十四轮：NSS core 填充 SDMA 环时崩在 dma_map_page —— 32 位高端内存未生效（2026-12-17）

### 31.1 现象（串口实证，固件 r0-fa6134e5c，2026-08-20 runner 构建）

第二十九节的 wifili 注册问题处理后，崩点再次精确后移，这次链路已经走得很深：

- `qca-ssdk module init succeeded`、`EDMA ver 1 hw init`、`EDMA HW Reset completed`、NSS Data Plane 驱动横幅都正常；
- `nss_driver - fw of size 861416 bytes copied to load addr: 40000000, nss_id : 0` 正常；
- 打印出 `7f299b40: set sdma 8d47f100` 后立刻 panic，两次重启同一位置、同一地址，稳定复现。

关键寄存器/栈：

- `Unable to handle kernel paging request at virtual address 8f009980`，`*pgd=00000000`（该虚址所在 PGD 项为空，**线性映射根本没建**）；
- `PC=dma_cache_maint_page+0x50/0x124`，`LR=b15_dma_map_area`，调用链
  `dma_cache_maint_page ← arm_dma_map_page ← qca_nss_drv(_375=nss_core_alloc_paged_buffers) ← platform_drv_probe`；
- 进程 `insmod`（kmodloader 装载 qca_nss_drv.ko 的 probe 阶段）。

### 31.2 崩点源码：普通伙伴页做 DMA 同步

`qca-nss-drv/nss_core.c` 的 `nss_core_alloc_paged_buffers` 预填 N2H/SDMA 描述符环：

```c
npage = alloc_page(GFP_ATOMIC);                 /* 普通伙伴分配 */
skb_fill_page_desc(nbuf, 0, npage, 0, PAGE_SIZE);
buffer = dma_map_page(nss_ctx->dev, npage, 0, PAGE_SIZE, DMA_FROM_DEVICE); /* 崩在这 */
```

`arch/arm/mm/dma-mapping.c` 的 `dma_cache_maint_page` 对**非高端内存页**走：

```c
if (PageHighMem(page)) { vaddr = kmap_atomic/page; ... }   /* 高端页：动态映射，安全 */
else { vaddr = page_address(page) + offset; op(vaddr,...);}/* 低端页：直接取线性地址 —— 崩在这 */
```

这颗页被判成「低端页」，于是走 `page_address()` 拿永久线性地址做 cache 维护，但该线性地址的 PTE 为空 ⇒ 解引用 `0x8f009980` 即取指/访存异常。

### 31.3 根因：256MB 物理内存的尾段超出 32 位线性映射窗口，却没被标成高端内存

256MB 内存档（`ipq6018-memory.dtsi` 的 `__IPQ_MEM_PROFILE_256_MB__`）物理布局：

- DDR 整段 `0x40000000 + 0x10000000`（256MB），中间被 nss/uboot/sbl/tz/smem/**wcnss(0x4ab00000+0x2800000)**/etr/m3_dump 等 `no-map` 预留挖洞；
- 给 Linux 的可用 RAM 是「主段 0x41000000 起约 145MB」+「尾段 0x4d500000 起约 43MB」，合计约 223MiB（57088 页）。

故障虚址 `0x8f009980` 减 `PAGE_OFFSET(0x80000000)` = 线性偏移 `0x0f009980`，对应**物理 `0x4f000000+`**，正落在尾段（43MB 高端段）内。

32 位 ARM 2G/2G（`CONFIG_VMSPLIT_2G=y`）下，内核永久线性映射窗口约 192~197MB：

- 启动行实证 `On node 0 totalpages: 49408`、`Memory: 185528K/197632K available (... 0K highmem)`，
  即只把约 193MB 纳入**低端线性映射**，`0K highmem` 证明内核**没开 HIGHMEM**；
- 尾段里「超过低端窗口」的物理页（含 0x4f000000）虽仍被释放进伙伴系统，但没有永久线性映射；
- 不开 HIGHMEM 时它们不被识别为 `PageHighMem`，DMA 同步走错分支 ⇒ 访问空 PTE 崩溃。

一句话：**这是 32 位高端内存配置问题，不是 NSS/EDMA 驱动或跨树二进制问题**。能出双频的同源参照件 friend_config.txt 对这一段的取值是 `HIGHMEM=y + HIGHPTE=y + BOUNCE=y + VMSPLIT_2G=y + ARCH_IPQ256M=y + IPQ_MEM_PROFILE=256 + ARM_DMA_MEM_BUFFERABLE=y`，且 `KEXEC/CRASH_DUMP` 均 `not set`；崩机固件恰好是 `0K highmem`。时间线也对得上：崩机固件是 CI runner 在 2026-08-20 构建的产物（`Linux version ... #0 ... Thu Aug 20 02:10:43 2026`），早于本节 HIGHMEM 三件套落进 config-default 的时间，即那颗内核里根本没有这组修复，并非驱动缺陷。

### 31.4 修法：config-default 与参照件严格对齐

`overlay/target/linux/ipq60xx/ipq60xx_32/config-default` 落定九项（只在子目标片段里写、目标级 config-5.4 不重复）：

- 开：`CONFIG_HIGHMEM=y`、`CONFIG_HIGHPTE=y`、`CONFIG_BOUNCE=y`、`CONFIG_ARM_DMA_MEM_BUFFERABLE=y`、`CONFIG_VMSPLIT_2G=y`、`CONFIG_ARCH_IPQ256M=y`、`CONFIG_IPQ_MEM_PROFILE=256`；
- 关：`# CONFIG_KEXEC is not set`、`# CONFIG_CRASH_DUMP is not set`（基线子目标默认开 kdump，会改 crashkernel 预留、压缩低端窗口，参照件不开）。

依赖链已核实：本树 `arch/arm/Kconfig` 的 `HIGHMEM` 仅 `depends on MMU`（MMU=y），`HIGHPTE default y depends HIGHMEM`，BOUNCE 随 HIGHMEM 配套，无 QCA 私有门控，olddefconfig 不会把显式 `=y` 清掉。

### 31.5 CI 门禁：把「0K highmem 固件」在构建后直接判死

崩机固件属于「修复落进 config-default 之前」的旧产物；但只在配置片段里写 `=y` 而不校验最终内核 `.config`，将来仍可能因片段覆盖/合并疏漏再产出 `0K highmem` 的内核。为把这一类问题在出固件前拦住， `scripts/verify-kernel-config.sh` 新增「32 位 256MB 内存档」硬校验段，对 build_dir 内核 `.config` 逐项断言：

- `check_on`：HIGHMEM / HIGHPTE / BOUNCE / ARM_DMA_MEM_BUFFERABLE / VMSPLIT_2G / ARCH_IPQ256；
- `check_val IPQ_MEM_PROFILE 256`；
- `check_off`：KEXEC / CRASH_DUMP。

该校验已在 `.github/workflows/build-full.yml` 构建后无条件执行（第 258 行），任一不符即非零退出、CI 失败，不再让 0K highmem 的固件走到刷机环节。已用构造的「崩机同款坏 .config」（HIGHMEM not set、KEXEC=y）本地复刻，校验准确报 [FAIL] 且退出码 1；按 friend_config 配齐时全 [OK]。

### 31.6 待验（重编刷机后串口核对）

- 启动行应从 `0K highmem` 变为**非 0 highmem**，`totalpages` 应回到约 57088（223MiB，尾段纳入）；
- `insmod qca_nss_drv` 的 `set sdma ...` 之后**不再 panic**，NSS core 0 probe 通过；
- 随后才是第二十九节的 wifili 注册与出 wlan 接口链路，继续按既有验收清单核对扫描/接口。


---

## 32. 阶段二·第十五轮：四项内存档/kdump 仍未落定 —— 内核配置的「主配置层覆盖子目标层」（2026-12-17）

### 32.1 现象（CI 全量构建，verify-kernel-config 输出）

第三十一节把九项写进子目标 `config-default` 后，CI 复跑出现「一半生效、一半不生效」：

- `[OK]`：`HIGHMEM` / `HIGHPTE` / `BOUNCE` / `ARM_DMA_MEM_BUFFERABLE` / `VMSPLIT_2G`；
- `[FAIL]`：`CONFIG_ARCH_IPQ256M=y` **缺失**、`CONFIG_IPQ_MEM_PROFILE=0`（现值 0，不是 256）、
  `CONFIG_KEXEC=y`、`CONFIG_CRASH_DUMP=y`（两项都应关闭）。

即：写在同一段、同一文件里的九项，五生效四失效 —— 说明问题不是符号名或依赖，而是**写入的层不对**。

### 32.2 根因：内核 `.config` 的最后一层是「顶层 `.config` 的 `CONFIG_KERNEL_*`」

本基线内核 `.config` 由 `include/kernel-defaults.mk` 的 `Kernel/Configure/Default` 组装：

```make
$(LINUX_CONF_CMD) > $(LINUX_DIR)/.config.target          # generic + ipq60xx + 子目标 config-default 三份合并
awk '/^(#[[:space:]]+)?CONFIG_KERNEL/{sub("CONFIG_KERNEL_","CONFIG_");print}' $(TOPDIR)/.config >> $(LINUX_DIR)/.config.target
$(SCRIPT_DIR)/kconfig.pl 'm+' '+' $(LINUX_DIR)/.config.target /dev/null $(LINUX_DIR)/.config.override > $(LINUX_DIR)/.config.set
```

关键是第二行：**顶层 `.config`（OpenWrt 主配置）里所有 `CONFIG_KERNEL_*` 会被去掉前缀、追加到内核配置文件的末尾**；
而 `.config.target` 由 `kconfig.pl` 按「后行覆盖前行」加载（`load_config` 在该步 mod_plus=0），
所以这批追加行的优先级**高于**三份配置里的任何同名项，包括子目标 `config-default`。

于是这四项被主配置层整片压掉：

| 符号 | 子目标 config-default（本仓） | 顶层 .config 的 `CONFIG_KERNEL_*`（基线自带） | 内核 .config 实测 |
| --- | --- | --- | --- |
| `IPQ_MEM_PROFILE` | `=256` | `CONFIG_KERNEL_IPQ_MEM_PROFILE=0` | `=0` |
| `ARCH_IPQ256M` | `=y` | `# CONFIG_KERNEL_ARCH_IPQ256M is not set` | 被 not set 覆盖后清除 |
| `KEXEC` | `# ... is not set` | `CONFIG_KERNEL_KEXEC=y` | `=y` |
| `CRASH_DUMP` | `# ... is not set` | `CONFIG_KERNEL_CRASH_DUMP=y` | `=y` |

符号定义在 `config/Config-kernel.in`：`KERNEL_IPQ_MEM_PROFILE`（int，`range 0 1024`，default 0）、
`KERNEL_ARCH_IPQ256M`（bool）、`KERNEL_KEXEC`（bool）、
`KERNEL_CRASH_DUMP`（bool，**default y 且 `select KERNEL_KEXEC`** —— 顶层 `KEXEC=y` 就是被它带动开的）。
这两条本来就要求写「主配置层」，参照件 v17 的 OpenWrt 配置同样把它写在主配置层
（`CONFIG_KERNEL_IPQ_MEM_PROFILE=256`、`CONFIG_KERNEL_ARCH_IPQ256M=y`）。

而 `HIGHMEM/HIGHPTE/BOUNCE/VMSPLIT_2G/ARM_DMA_MEM_BUFFERABLE` 之所以生效，只是因为
**基线顶层 `.config` 里没有它们的同名 `CONFIG_KERNEL_*` 行**，子目标层得以唯一生效 —— 不是它们「写对了层」。

### 32.3 复刻验证（本地，真实脚本）

用基线仓的三份配置文件（`target/linux/generic/config-5.4`、`target/linux/ipq60xx/config-5.4`、
`target/linux/ipq60xx/ipq60xx_32/config-default`）+ 本仓 overlay 的 `config-default`
+ 基线顶层 `.config` 的 `CONFIG_KERNEL_*` 行，串起与 `Kernel/Configure/Default` 同构的链路
（`scripts/kconfig.pl` 取基线树内真实副本）：

- 改前：`HIGHMEM=y / HIGHPTE=y / BOUNCE=y / VMSPLIT_2G=y / ARM_DMA_MEM_BUFFERABLE=y`，
  而 `ARCH_IPQ256M` 变 `is not set`、`IPQ_MEM_PROFILE=0`、`KEXEC=y`、`CRASH_DUMP=y`
  —— 与 CI 的四项 `[FAIL]` 逐项一致；
- 改后（四项改写到主配置层）：`ARCH_IPQ256M=y`、`IPQ_MEM_PROFILE=256`、
  `# CONFIG_KEXEC is not set`、`# CONFIG_CRASH_DUMP is not set`，其余五项保持 `=y`。

### 32.4 修法：四项移到主配置层，子目标层不再重复写

- `configs/diffconfig-stage2` 新增：`CONFIG_KERNEL_IPQ_MEM_PROFILE=256`、`CONFIG_KERNEL_ARCH_IPQ256M=y`、
  `# CONFIG_KERNEL_KEXEC is not set`、`# CONFIG_KERNEL_CRASH_DUMP is not set`
  （`build.sh` 的 `merge_config_fragment` 按同名符号**原位替换**，不留旧行）；
- `overlay/target/linux/ipq60xx/ipq60xx_32/config-default` 里这四项**撤出**（改为注释说明），
  只保留 `HIGHMEM/HIGHPTE/BOUNCE/VMSPLIT_2G/ARM_DMA_MEM_BUFFERABLE` 这类主配置层没有同名项的符号；
- `scripts/build.sh` 阶段二硬校验新增四条**主配置层断言**（`CONFIG_KERNEL_IPQ_MEM_PROFILE=256`、
  `CONFIG_KERNEL_ARCH_IPQ256M=y`、两个 `# CONFIG_KERNEL_... is not set`），配置阶段即失败，
  不再等到编完固件；
- `scripts/verify-kernel-config.sh` 仍对最终内核 `.config` 断言九项，提示文字改为指明「应由主配置层落定」。

### 32.5 判据

- CI：`== 32 位 256MB 内存档 ==` 段九项应全 `[OK]`，`build.sh` 阶段二的「主配置层已落定 / 已关闭」日志出现；
- 串口：启动行 `highmem` 非 0、`set sdma ...` 之后不再 panic，随后进入 wifili 注册与出 wlan 接口链路。


## 33. 阶段二·第十六轮：内存档一落定，`dtbs` 就编到基线自带的 ipq8074 板 —— 与本机无关的 dtb 卡死 world（2026-12-17）

### 33.1 现象（CI 全量构建 STAGE=2，最终 `exit code 1`）

前段全部正常（feeds、配置、目标确认、阶段二内存档与 NSS 校验全过）。进内核构建后停在 `dtbs`：

```
  DTC     arch/arm/boot/dts/ipq8074-hk10.c2.dtb
./scripts/dtc/include-prefixes/arm64/qcom/ipq8074-hk10.c2.dts:947.16-956.4: ERROR (phandle_references): /soc/pci@20000000/pcie0_rp/wifi@0: Reference to non-existent node or label "qcn9000_pcie0"
./scripts/dtc/include-prefixes/arm64/qcom/ipq8074-hk10.c2.dts:976.16-985.4: ERROR (phandle_references): /soc/pci@10000000/pcie1_rp/wifi@1: Reference to non-existent node or label "qcn9000_pcie1"
ERROR: Input tree has errors, aborting (use -f to force output)
make[6]: *** [scripts/Makefile.lib:302: arch/arm/boot/dts/ipq8074-hk10.c2.dtb] Error 2
make[5]: *** [Makefile:1277: dtbs] Error 2
make[4]: *** [Makefile:41: .../linux-ipq60xx_ipq60xx_32/linux-5.4.213/.image] Error 2
make[3]: *** [Makefile:13: install] Error 2
make[2]: *** [target/Makefile:25: target/linux/install] Error 2
make[1]: *** [target/Makefile:19: .../staging_dir/.../stamp/.target_install] Error 2
make: *** [include/toplevel.mk:254: world] Error 2
```

注意紧挨着它的上一张同族 dtb `arch/arm/boot/dts/ipq8074-hk10.dtb`（**不带 `.c2`**）是**编过的**
（只有 `reg_format` 一类 Warning），所以不是「ipq8074 全族都编不出」，而是只有 `.c2` 变体撞上。

### 33.2 为什么本机会去编 ipq8074：`KERNELNAME` 里的 `dtbs`

- 基线 `target/linux/ipq60xx/Makefile` 第 12 行：`KERNELNAME:=zImage Image dtbs`。
  32 位构建同样带 `dtbs`，而 `dtbs` 编的是 `arch/arm/boot/dts/Makefile` 里**当前生效**的整份列表。
- 该文件里 `CONFIG_ARCH_QCOM` 的列表被拆成两支：`ifeq ($(CONFIG_IPQ_FLASH_16M_PROFILE),y)` 一支很小，
  `else` 一支是**大列表**（ipq5018 / ipq5332 / ipq6018 / ipq8074 / ipq9574 等近百张 dtb）。
- 本仓 `# CONFIG_IPQ_FLASH_16M_PROFILE is not set`，走的是大列表；`ipq6018-ax5.dtb` 是基线自带条目，
  本仓 `patch-vendor-tree.sh` 登记时只是确认它已在列表内。

### 33.3 直接原因：qcn9000 预留区 label 的定义段被 256 内存档宏整段排除

`ipq8074-hk10.c2.dts` 里 `qcn9000_pcie0` / `qcn9000_pcie1` 两个 label 的定义段被外层
`#if !defined(__IPQ_MEM_PROFILE_256_MB__)` 包住；而 `&pcie0_rp` / `&pcie1_rp` 的
**非 `__CNSS2__` 分支**（报错定位的第 947、976 行处）无条件引用这两个 label。
256 档宏一旦生效，定义段被跳过 ⇒ 引用落空 ⇒ dtc 在 `phandle_references` 阶段直接 FATAL。

### 33.4 为什么上一轮能过、这一轮才炸：宏是上一轮才真正落定的

内核树 `scripts/Makefile.lib` 里，dtc 的预处理参数按内存档加 `-D`：

```
ifeq ($(CONFIG_IPQ_MEM_PROFILE),256)
dtc_cpp_flags += -D __IPQ_MEM_PROFILE_256_MB__
else ifeq ($(CONFIG_IPQ_FLASH_16M_PROFILE),y)
dtc_cpp_flags += -D __IPQ_MEM_PROFILE_256_MB__
else ifeq ($(CONFIG_IPQ_MEM_PROFILE),512)
dtc_cpp_flags += -D __IPQ_MEM_PROFILE_512_MB__
endif
```

- 第 32 节之前：`CONFIG_IPQ_MEM_PROFILE` 被顶层 `.config` 压成 `0`，**没有** 256 宏 ⇒
  这批 dtb 反而「编得过」（label 有定义），阻塞被掩盖；
- 第 32 节把 256 真正落到主配置层后：宏生效 ⇒ 基线自带、与本机无关的 `.c2` 变体立刻编不出来。

也就是说该阻塞自换基线起一直潜伏，只是被「内存档没落定」挡住没露头。

### 33.5 修法：把 QCOM 列表收窄成单条 AX5

`scripts/patch-vendor-tree.sh` 新增任务 1b `narrow_qcom_dtb_list()`：

- 只认「紧邻上一行是 `else`」的那份 `dtb-$(CONFIG_ARCH_QCOM) +=` 块，天然避开 16M 档那一份；
- 把该列表整段替换为单条 `ipq6018-ax5.dtb`（作列表末项、不带续行符），`endif` 结构原样保留；
- 落盘前四条自检：行数必须减少、`ipq6018-ax5.dtb` 恰好 1 次、全文不得再有 `ipq8074`、
  必须存在一条独立 `ipq6018-ax5.dtb` 行且 `endif` 仍在；
- 幂等（已是单条即跳过）、支持 `--dry-run` 只打印预览。

### 33.6 门禁：校验脚本与构建脚本各一道

- `scripts/verify-kernel-config.sh` 的「设备树登记」段：AX5 条目断言兼容「带/不带续行符」两种形态；
  新增「QCOM 列表已收窄（无 ipq8074 条目）」断言；
- `scripts/build.sh` 阶段二硬校验新增一项：内核 dts Makefile 不得含 `ipq8074` 条目，配置阶段即失败。

### 33.7 判据

- CI「设备树登记」段出现 `[OK] ... QCOM 列表已收窄（无 ipq8074 条目）`，构建不再停在 `dtbs` 的 `Error 2`；
- 越过 `target/linux/install` 后，FIT 段应能取到 `fit-ax5-nand.itb`（而非 `[skip]`）。

---

## 34. 32 位模块 `relocation 28 out of range`，54 个 .ko 加载失败、NSS/无线全挂

### 34.1 现象（真机串口，2026-12-17 20:19，固件 Linux 5.4.213 / r0-fa6134e5c）

设备树收窄修复后固件能正常编出、刷机，内核这一次**没有**再崩在 NSS SDMA 环，而是顺利起到
挂载 overlay、`procd init`、`kmodloader` 加载模块阶段。随后大批模块接连报同一类错：

```
ipq_cnss2: section 2 reloc 21 sym 'printk': relocation 28 out of range (0x7f034454 -> 0x8115d314)
qca_ssdk: section 2 reloc 9  sym 'printk': relocation 28 out of range (0x7f0a10d0 -> 0x8115d314)
cfg80211: section 2 reloc 0  sym 'rtnl_is_locked': relocation 28 out of range (0x7f1a7028 -> 0x8153c5c8)
x_tables / nf_* / scsi_mod / leds_gpio / input_core / gpio_button_hotplug ... 同样 out of range
kmodloader: 54 modules could not be probed
```

连锁后果：

- `qca_nss_dp` / `qca_ssdk` 因自身没加载成功，`qca_nss_drv` 报一串 `Unknown symbol`（`nss_dp_*`、`fal_*`、`ppe_vsi_*`，err -2）；
- qca-wifi 的 `qdf` 报 `Unknown symbol cfg80211_vendor_cmd_reply`（cfg80211 没加载）；
- `qcawifi qcawificfg80211 disable radio wifi0/wifi1`、`******FW ini file not found******`，两条无线都起不来。

### 34.2 根因：32 位内核没开 ARM_MODULE_PLTS，模块到内核符号间距超过 ±32MB

- 地址实证：模块加载在 `0x7f000000` 一带（VMALLOC 模块区），被调内核符号在 `0x81xxxxxx`，
  两者间距约 **34–35MB**。ARM 的 `R_ARM_CALL`/`R_ARM_JUMP24`（日志里的 relocation 28）是
  24 位有偏立即数，直达范围只有 **±32MB**。
- 不开 `CONFIG_ARM_MODULE_PLTS` 时，32 位模块加载器不会为越界调用插入 PLT 跳板，越界即
  `relocation out of range`，整个模块加载失败；开了之后加载器自动分配 PLT 条目做中转，不再受距离限制。
- **为什么本仓此前没修到**：第 21.8 节在旧基线（everything411/qsdk 树）上判断
  `ARM_MODULE_PLTS`「上游 target 已给 y，子目标不该写、整行删除回归基线」。换到
  `xmb505/ax5-32bit-wrt` 的 `Redmi-AX5` 基线后这个前提不再成立——
  基线**子目标** `target/linux/ipq60xx/ipq60xx_32/config-default` 第 114 行显式写
  `# CONFIG_ARM_MODULE_PLTS is not set`，`target/linux/generic/config-5.4` 第 341 行也是
  not set。「回归基线」只会把它关回去。能出无线的同型参考件 `friend_config.txt` 第 442 行是
  `CONFIG_ARM_MODULE_PLTS=y`。

### 34.3 与 HIGHMEM 崩溃的关系（两个独立缺陷，且会互相掩盖）

- 这是与第 31 节 HIGHMEM/SDMA panic **不同的第二个缺陷**：第 31 节崩在内核 NSS probe；
  本次连 NSS 模块都没加载进去，自然走不到那个崩点。
- 本次串口仍打印 `0K highmem`（`Memory: .../205824K ... 0K highmem`），说明上机的是
  HIGHMEM 修复**尚未合入时构建**的旧固件；模块 PLTS 缺陷在更早阶段就把 NSS 挡住，
  HIGHMEM 缺失导致的 panic 反而被掩盖。
- 两者必须**同时**在最终固件里成立：`ARM_MODULE_PLTS=y` 让 NSS/qca-wifi 模块能加载，
  HIGHMEM 三件套让 NSS 真正跑起来后不在 256MB 尾区崩。缺一不可。

### 34.4 修法：子目标 config-default 显式置 y（不依赖上游默认）

- `overlay/target/linux/ipq60xx/ipq60xx_32/config-default`：在 `CONFIG_VMSPLIT_2G=y`
  旁显式加 `CONFIG_ARM_MODULE_PLTS=y`，并注明基线两层都显式关闭、不可回归默认。
- 这是纯 target 内核符号（非 OpenWrt `CONFIG_KERNEL_*` 白名单项），放子目标层即可，
  不需要写主配置层。
- 只改配置，不动驱动、内核源码与工作流。
- 基线同样显式关闭的 `ARM_PATCH_IDIV/ARM_THUMB/VDSO/SMP_ON_UP` 与本次故障无因果
  （`SMP_ON_UP` 在 SMP=y 下本就无意义），本轮不动，保持单变量。

### 34.5 门禁：最终内核 .config 硬校验

- `scripts/verify-kernel-config.sh` 新增「32 位模块远跳转 PLT」段，`check_on ARM_MODULE_PLTS`；
  编完内核后读最终 `.config`，不是 y 即判失败，杜绝再产出 54 模块全挂的固件。

### 34.6 重编刷机判据（串口）

- 不再出现任何 `relocation 28 out of range`；
- `kmodloader` 不再有 `54 modules could not be probed`，`qca_nss_drv` 不再报 `Unknown symbol`；
- NSS 正常 probe（出现 NSS Data Plane / 固件拷贝横幅），且**不**再崩在第 31 节的 SDMA 高地址页；
- `cnss2` / `qca-wifi` 加载，`wifi0`/`wifi1` enable，不再 `FW ini file not found`，能扫描。

## 35. PLTS 修好后模块全加载，但仍是 `0K highmem`、NSS 拷完固件崩在 dma_map_page

### 35.1 现象（真机串口，2026-12-17 21:25，Linux 5.4.213）

- 第 34 节的 `relocation 28 out of range` **全部消失**，`cnss2`/`qca_ssdk`/`qca_nss_dp`/
  `cfg80211`/`x_tables`/`nf_*`/`scsi_mod` 等全部正常加载（证明 `ARM_MODULE_PLTS=y` 已生效，
  刷的就是含最新改动的固件，不是刷旧包）。
- 但启动行仍是 `Memory: ... 0K highmem`，zone 列表里**只有 Normal zone、没有 HighMem zone**
  （开了 HIGHMEM 一定会打印 HighMem zone 行），即 HIGHMEM 实际没编进内核。
- NSS 走到 `nss_driver - fw of size 861416 bytes copied to load addr: 40000000` 之后：
  `Unable to handle kernel paging request at virtual address 9002a680`、`*pgd=00000000`、
  `PC dma_cache_maint_page`、调用者 `arm_dma_map_page <- qca_nss_drv`，随即 panic。

### 35.2 物理地址复核：崩在 256MB 尾区之外/之上的高地址页

256MB profile（`ipq6018-memory.dtsi` 的 `__IPQ_MEM_PROFILE_256_MB__` 段）物理布局：

| 区间 | 物理起 | 大小 |
|---|---|---|
| NSS 固件 | `0x40000000` | 8MB（no-map） |
| Linux 主区 | `0x40800000` | 153MB |
| uboot/sbl/tz/smem/q6 等 | `0x4A100000` 起 | 一段 no-map 预留洞 |
| **Linux 尾区** | **`0x4D500000`** | **43MB，到 `0x50000000`（DDR 顶端）** |

32 位 `VMSPLIT_2G` 下 `PAGE_OFFSET=0x80000000`、物理基址 `0x40000000`，线性偏移 `0x40000000`。
尾区 `0x4D500000` 对应内核虚址 `0x8D500000`，顶端 `0x50000000` 对应 `0x90000000`。日志崩点
虚址 `0x9002a680` 正是尾区最顶端/略过顶的页，线性映射未建（`*pgd=0`），与第 31 节同源——
**尾区 43MB 必须靠 HIGHMEM 纳入伙伴系统、靠 BOUNCE 让 DMA 恒拿低内存页**。

### 35.3 根因：合并出来是对的，但 HIGHMEM 在配置落定阶段被打回 n

- 三份配置按 OpenWrt `kconfig.pl 'm+' '+'` 合并后，刚写出的 `.config` 里 `CONFIG_HIGHMEM=y`
  **是正确的**（本地用基线真实 kconfig.pl + 真实 generic/target/subtarget 三份配置实证）。
- 关键差异在 Kconfig：`arch/arm/Kconfig` 里 **`HIGHMEM` 没有 default（默认即 n）**，而
  **`ARM_MODULE_PLTS` 是 `default y`**。
- 内核配置阶段我们插入的「NEW 符号自动落定」原本带一条危险回退
  `... olddefconfig || yes "" | make oldconfig ...`。QSDK 树有多处 Kconfig 递归依赖，
  一旦走到 `yes "" | oldconfig`，它对每个可见但无值的提问**默认回车=n**，于是无默认值的
  HIGHMEM/HIGHPTE 被打回 n；default y 的 PLTS 幸存——精准对应「PLTS 在、HIGHMEM 没了」。
  最终 `make zImage ...` 的 syncconfig 消费的就是这份被改坏的配置。
- 另一个确定性隐患：generic/config-5.4 第 6007 行有 `CONFIG_VMSPLIT_3G=y`，而 kconfig.pl 的
  m+ 规则是「旧值 y、新值 undef（`# ... is not set`）时跳过」，子目标写的
  `# CONFIG_VMSPLIT_3G is not set` 在纯合并阶段盖不掉它，合并结果 `VMSPLIT_2G=y` 与
  `VMSPLIT_3G=y` **双 y**，构成非法 choice，会让 kconfig 重算整个内存 split 菜单。

### 35.4 修法：配置阶段强制钉死内存符号，且不再用 `yes ""` 回退

- 新增 `overlay/scripts/force-kernel-memory-config.sh`（随 overlay 铺到目标树 `scripts/`）：
  在原 olddefconfig **之后**、编译之前，删除 HIGHMEM/HIGHPTE/BOUNCE/ARM_DMA_MEM_BUFFERABLE/
  VMSPLIT_2G/VMSPLIT_3G(_OPT)/VMSPLIT_1G 的所有现有行 → 追加权威取值（2G 唯一、3G 系列关）
  → **只跑非交互 olddefconfig（绝不回退 `yes "" | oldconfig`）** → 就地断言最终 `.config`，
  失败即中止。只在 `--subtarget ipq60xx_32` 时生效，幂等。
  （这步落定的调用方式在第 36 节被修正：必须走内核自己的 make，不能直连 `scripts/kconfig/conf`。）
- `scripts/patch-kernel-config-stage.sh`：注入块去掉 `yes "" | oldconfig` 危险回退，改为
  调上面的 force 脚本。
- 子目标 `config-default`：补全 `# CONFIG_VMSPLIT_1G/3G/3G_OPT is not set`（与 friend_config 一致）。
- `scripts/apply-overlays.sh`：铺入后检查清单加 `scripts/force-kernel-memory-config.sh`。

### 35.5 门禁升级：从只看 .config 到看编译真正消费的 autoconf.h

只校验 `$KD/.config` 会漏掉「.config 写着 y、syncconfig 编译态却是 n」这类偏差（本次真机即如此，
旧门禁因此放行）。`scripts/verify-kernel-config.sh` 新增：

- 读 `$KD/include/generated/autoconf.h`（zImage/modules 真正编译读取的文件），断言
  `#define CONFIG_HIGHMEM 1`、`BOUNCE 1`、`ARM_MODULE_PLTS 1`，且无 `CONFIG_VMSPLIT_3G 1`；
- 最终 `.config` 的 VMSPLIT choice 唯一性：`VMSPLIT_2G=y` 恰好 1 行、`VMSPLIT_3G=y` 0 行。

### 35.6 重编刷机判据（串口）

- 启动行不再是 `0K highmem`，应能看到非 0 的 highmem 计数，且 zone 列表出现 **HighMem zone**；
- NSS 固件拷贝后正常 probe，不再 `paging request ... *pgd=00000000`、不再 panic；
- 之后进入 `cnss2`/`qca-wifi` 起 radio 的验证（第 34.6 节后半）。

---

## 36. 内核配置阶段直连 `scripts/kconfig/conf`：缺 `srctree`/`SRCARCH` 把 `.configured` 打成 Error 1

### 36.1 现象（CI，2026-12-17 14:07–14:32 那一跑；Linux 5.4.213 / ipq60xx_32）

- 「NEW 符号自动落定」块一执行就报错，整份构建日志里 `Error 2` 只有这一条链，`[build][ERROR]` 一条也没有——
  失败发生在**内核配置目标 `.configured`**，编译根本没开始：

```
[qsdk-ax5] 内核配置：自动落定未定义（NEW）符号
sh: 1: /scripts/gcc-version.sh: not found
init/Kconfig:18: syntax error
init/Kconfig:17: invalid statement
sh: 1: /scripts/clang-version.sh: not found
Recursive inclusion detected.
Inclusion path:
  current file : arch//Kconfig
  included from: arch//Kconfig:10
make[4]: *** [Makefile:62: .../linux-ipq60xx_ipq60xx_32/linux-5.4.213/.configured] Error 1
make[3]: *** [Makefile:13: compile] Error 2
make[2]: *** [target/Makefile:25: target/linux/compile] Error 2
make: *** [include/toplevel.mk:254: world] Error 2
```

### 36.2 根因：Kconfig 的 `$VAR` 取环境变量，而只有内核 make 会导出 `srctree`/`SRCARCH`

- Kconfig 文件里 `source "arch/$SRCARCH/Kconfig"`、`$(srctree)/scripts/gcc-version.sh` 这类写法，
  `$VAR` 展开取的是**环境变量**，不是 make 变量。
- 这两个变量由内核顶层 `Makefile` 计算并显式 `export`（in-source 构建时 `srctree := .`、
  `SRCARCH := $(ARCH)`），**只有经由 make 运行才会进环境**。
- 上一版 `force-kernel-memory-config.sh` 为了「落定 .config」直接 exec
  `$KDIR/scripts/kconfig/conf --olddefconfig Kconfig`，只给了 `ARCH`/`KCONFIG_CONFIG` 而没给
  `srctree`/`SRCARCH` ⇒ `$(srctree)` 变空 → `/scripts/gcc-version.sh`；
  `arch/$SRCARCH/Kconfig` 变 `arch//Kconfig` → kconfig 判为自包含递归 →
  `Recursive inclusion detected` → conf 非 0 ⇒ `.configured` Error 1。
- 对照：同一棵树的**工具链内核头**那一步走的是 `yes '' | make -C ... --oldconfig`，经过 make、
  env 齐全，因此它从不在这一步翻车（本次日志里工具链的 `.configured`/`.built` 都正常落地）。

### 36.3 门禁那 3 条 `autoconf.h` `[FAIL]` 是症状，不是独立缺陷

- 那一跑门禁读到的 `autoconf.h` 缺 `HIGHMEM`/`BOUNCE`、且有 `VMSPLIT_3G`，但同一份 `.config`
  的那一段却全 `[OK]`——因为 `.config` 是**本次**被钉过的（脚本第 1–2 步先改 `.config`、第 3 步才失败），
  而 `autoconf.h` **不是**本次生成的：内核配置阶段夭折、编译从未开始，从没有 syncconfig 重写它。
- 树里留下的那份 `autoconf.h` 产自「工具链内核头」那一步：它当时还没有 `.config`，kconfig 于是落到
  `init/Kconfig` 的 `DEFCONFIG_LIST`（`/boot/config-$(shell,uname -r)`），拿 **runner 宿主内核配置**
  `/boot/config-6.8.0-1077-azure` 当种子，对同一棵 ARM 树跑 `--oldconfig`。ARM 侧
  `HIGHMEM` 无 default ⇒ n、`BOUNCE` 依赖 HIGHMEM ⇒ n、`VMSPLIT_3G` 是 choice 默认 ⇒ y、
  `ARM_MODULE_PLTS` 是 `default y` ⇒ y——与门禁读到的三个值逐条吻合。
- 所以：把配置阶段修好、内核真正编起来之后，syncconfig 会用我们钉死的 `.config` 重生成
  `autoconf.h`，这三条判据自然转绿。

### 36.4 修法：落定 `.config` 一律走内核自己的 make

- `overlay/scripts/force-kernel-memory-config.sh`（与仓库 `scripts/` 同名副本逐字节一致）：第 3 步改为
  `( cd "$KDIR" && export MAKEFLAGS= ; make -s ARCH="$ARCH_NAME" KCONFIG_CONFIG="$CFG" olddefconfig )`
  —— 由内核 Makefile 自己导出 `srctree`/`SRCARCH`，等价于 OpenWrt 的 `$(KERNEL_MAKE)` 语义；
  失败时把 make 的原始输出原样打印再中止，不再留下 `arch//Kconfig` 这种哑谜。清 `MAKEFLAGS`
  是为了不把外层目标树的 jobserver 参数带进这次嵌套 make。
- 新增第 5 步「编译态提示」：看 `include/generated/autoconf.h` 是否已反映 HIGHMEM/BOUNCE/PLTS，
  只提示不判决（硬门禁在 `verify-kernel-config.sh`，它在完整编译之后跑）。
- `scripts/patch-kernel-config-stage.sh`：注入块里 `... olddefconfig >/dev/null 2>&1 || true`
  改成非 0 时打印警告（旧 `|| true` 会把真实报错埋掉）；插入后新增三处关键行的自检
  （`grep -F` 字面匹配、各自恰好 1 处），块内容被改坏即报错；头部补了「为什么不能直连 conf」的说明。
- `scripts/verify-kernel-config.sh`：`autoconf.h` 段新增排查提示——缺 `$KD/.configured` 或
  `include/config/auto.conf` 时先打印 `[note] 内核配置阶段未完成`，避免把「配置阶段没跑完」
  误读成「取值被 kconfig 关掉」。
- 不动驱动源码、内核源码、工作流。

### 36.5 重跑判据（CI）

- 日志里不再出现 `Recursive inclusion detected` / `/scripts/gcc-version.sh: not found`；
- `.configured` 落地，构建越过内核配置进入编译（`make[5]: ... dtbs` 段照第 33 节那样过）；
- 门禁 `== 编译态校验：autoconf.h ==` 段三条转 `[OK]`（`HIGHMEM=1`、`BOUNCE=1`、无 `VMSPLIT_3G`）；
- 之后才谈镜像产物与真机刷写（第 35.6 节的串口判据继续适用）。

---

## 37. 门禁把「编译器探测符号」误判为未落定 —— `CC_HAS_ASM_GOTO_OUTPUT` 把校验步骤判成 exit 1

### 37.1 现象（CI，2026-12-18；Linux 5.4.213 / ipq60xx_32）

- 同一跑里**构建完全正常**：内存档全 `[OK]`（`HIGHMEM`/`HIGHPTE`/`BOUNCE`/`VMSPLIT_2G`）、
  `autoconf.h` 编译态校验三条 `[OK]`、设备树登记全 `[OK]`、`arch/arm/boot/dts/ipq6018-ax5.dtb`
  与 `fit-ax5-nand.itb` 都已编出——**配置阶段本身没有任何问题**；
- 唯一红的是门禁 `== 内核符号落定检查（NEW） ==`：

```
  [FAIL] 仍有 1 个符号未落定（内核 syncconfig 会以 (NEW) 中止）
         CONFIG_CC_HAS_ASM_GOTO_OUTPUT
```

  随后 `[verify-kernel-config][ERROR] 校验未通过` → `exit code 1`。

### 37.2 根因：该符号的值来自编译器探测，两处落定用的 `CC` 不同

- 它在 `qca/src/linux-5.4/init/Kconfig` 里是**探测型**，不是可配置项：

```
config CC_HAS_ASM_GOTO_OUTPUT
	depends on CC_HAS_ASM_GOTO
	def_bool $(success,echo 'int foo(int x) { asm goto ("": "=r"(x) ::: bar); return x; ... }' | $(CC) -x c - -c -o /dev/null)
```

  `def_bool` 意味着它**永远有取值**（探测成功=y、失败=n），因此**永远不会是 NEW、也永远不会让 syncconfig 中止**。
- 它「一边有行、一边没行」只因为两处落定用的编译器不同：
  - **构建阶段**：`include/kernel-defaults.mk` 里有

```
ifneq (,$(KERNEL_CC))
  KERNEL_MAKEOPTS += CC="$(KERNEL_CC)"
endif
```

    `$(KERNEL_MAKE)` 因此带的是**交叉 gcc**；交叉 gcc 下 `CC_HAS_ASM_GOTO` 探测为 n ⇒ 本符号
    `depends` 不满足、**不可见** ⇒ kconfig **不写这一行**；
  - **校验阶段**：`verify-kernel-config.sh` 那条 `make … olddefconfig` 没给 `CC`，退化成 **host gcc**
    ⇒ 探测为 y ⇒ 本符号**可见** ⇒ 被补上一行。
- 于是「集合差」里冒出一个符号，被读成「未落定」——**门禁误杀**。这一跑里 syncconfig 从没打印过
  `(NEW)`、`.configured` 也照常落地，检查却没看这两件事。

### 37.3 修法：给「集合差」加环境边界，别再让跨编译器差异判 FAIL

`scripts/verify-kernel-config.sh` 的 NEW 检查：

- 先判**配置阶段是否真跑完**：`$KD/.configured` 与 `$KD/include/config/auto.conf` 齐备才算；
- 差集非空时：
  - 配置阶段**已完成**（syncconfig 没被 `(NEW)` 中止）⇒ 差集只可能是跨编译器/环境漂移：全为探测型
    符号按 `[OK]` 收并附清单，混入非探测符号降为 `[WARN]` 供排查，**都不判 FAIL**；
  - 配置阶段**未完成** ⇒ 维持 `[FAIL]`，列出符号并提示「确认 `patch-kernel-config-stage.sh` 已注入」
    —— 这正是「注入失效」的真信号，检出能力照旧。
- 探测型符号按前缀归类：`^CONFIG_(CC_HAS_|CC_CAN_LINK|TOOLS_SUPPORT_)`（均为 `def_bool $(success,...)`）。
- 其余不变：`olddefconfig` 仍必须经**内核自己的 make**（拿 `srctree`/`SRCARCH`，第 36 节）；
  `olddefconfig` 返回非 0 仍独立报 `[FAIL]`，不与「无 NEW」混为一谈。

**为什么不改成「给校验的 make 补上 `CC=`（复刻构建编译器）」**：`KERNEL_CC` 的实际取值（是否带 ccache
前缀、具体路径、版本）在脚本里无法可靠复原，猜错会让校验步骤自己失败；判「配置阶段是否跑完」是
与环境无关的硬证据，比复刻环境更稳。

### 37.4 重跑判据（CI）

- `== 内核符号落定检查（NEW） ==` 不再出现 `[FAIL]`；差集只剩 `CC_HAS_*` 一类时打印
  `[OK] … 差集只剩编译器探测型符号（不影响 NEW）`，并把符号清单列在后面；
- 步骤收尾从 `[verify-kernel-config][ERROR] 校验未通过` + `exit 1` 变为
  `[verify-kernel-config] 校验通过` + `exit 0`；
- 构建侧零变化：本修法只动门禁脚本，不碰驱动源码、内核源码、构建系统与工作流。
