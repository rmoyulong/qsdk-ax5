# 云端编译（GitHub Actions）

本机跑不动时，用 GitHub 的 runner 编固件。工作流文件：`.github/workflows/build-full.yml`
（另有 `.github/workflows/build.yml` 只做秒级自检）。

---

## 一、先认清 runner 的真实规格

| 项 | 标准 runner（`ubuntu-22.04`） |
| --- | --- |
| CPU / 内存 | 4 vCPU / 16 GB |
| 磁盘 | **仅 14 GB SSD** |
| 大临时盘 `/mnt` | **已不再保证存在**（GitHub runner-images #13587，2026-01 起改为单盘） |
| 单 job 上限 | 6 小时 |
| 免费额度 | 公开仓库无限；私有仓库 2000 分钟/月 |

QSDK 完整编译（含工具链与内核）通常要 **几十 GB**、数小时。所以本工作流：

1. 第一步**清理**无需的预装目录（dotnet / android / ghc / boost / powershell / swift / node_modules /
   gcloud-sdk / hostedtoolcache / CodeQL，外加 docker 镜像与 apt 缓存），常见可腾出十几到二十几 GB。
2. 在 `/mnt` 与 `/` 里**挑可用空间最大的盘**做构建根，不强依赖 `/mnt`。
3. **闸门**：清理后可用若 < **20 GiB** 直接失败并说明原因，不白跑几小时。

> 仍可能不够。真遇到磁盘顶不住，两条出路：把仓库设为**临时公开**来用免费额度，或改用
> **自托管 runner**（自己的机器/云主机，把机器规格拉到 4C/16G/100GB+），工作流不用改。

---

## 二、怎么触发

1. 把本仓推到 GitHub。
2. **Actions → build-full → Run workflow**，按下表填参数：

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `variant` | `ax5` | `ax5`=xmb505 的 `Redmi-AX5`（**默认**）；`primary`=everything411/qsdk 的 `ipq60xx`（历史备选） |
| `stage` | `1` | 选 `configs/diffconfig-stageN`；留空走 `make defconfig` 默认 |
| `config_file` | 空 | 显式指定 `configs/` 下文件名，优先于 `stage` |
| `jobs` | 空 | 并行任务数，留空=按核数（runner 为 4） |
| `base_commit` | 空 | 覆盖脚本内置的固定 commit，仅排障用 |
| `use_cache` | 开 | 缓存 `dl/` 下载包，**二次构建提速最明显** |
| `skip_download` | 关 | 跳过 `make download` |

命令行等价：`gh workflow run build-full.yml -f variant=ax5 -f stage=1`

阶段 2（无线：QSDK 专有栈，预编译 `nwrt-wifi` 整包）等价于：

```sh
gh workflow run build-full.yml -f variant=ax5 -f stage=2
```

`build.sh --stage 2` 会自动选用 `configs/diffconfig-stage2`（该文件是阶段一的超集，已含阶段一
全部内容，不会被叠加）。

---

## 三、工作流做了什么

```
检出本仓 → 环境信息 → 扩展磁盘 → 装依赖 → 拉基线(固定 commit) → 恢复 dl 缓存
→ 铺 overlay（rsync + 内核树 dtb 登记 + 内核 NEW 符号自动落定）→ 记录基线指纹 → 构建(tee 落盘)
→ 校验配置目标 + 校验内核配置与设备树 → 收产物 → 上传产物 / 上传日志
```

- **拉基线**用 `scripts/fetch-base.sh`，钉在固定 commit，保证可复现；`feeds.conf` 是
  `src-link` 指向树内 `qca/feeds`，所以必须整棵树克隆。
- **铺 overlay** 用 `scripts/apply-overlays.sh`：rsync `overlay/` 之后自动调用
  `scripts/patch-vendor-tree.sh`，把 `ipq6018-ax5.dtb` 登记进内核树的
  `arch/arm/boot/dts/Makefile`。本基线的内核是**外部内核树**（`qca/src/linux-5.4`），
  `target/linux/*/files/` 与 `patches-*` 都不生效，板级资产必须落在内核树里。
  该步会先 `chmod +x scripts/*.sh overlay/scripts/*.sh` 兜底；铺入后还会遍历 overlay 下所有
  `*.sh` 按目标树内存在性补 `+x`（`include/image.mk` 会直接执行 `scripts/mkits.sh`，权限不对会在
  镜像阶段报 `Error 126`）。登记调用**不依赖可执行位**（按存在性判定 +
  `bash` 显式解释执行），避免网页上传丢了 mode 位时被静默跳过。
- **内核 NEW 符号自动落定**：铺 overlay 的最后一步会调用
  `scripts/patch-kernel-config-stage.sh`，往内核树的 `include/kernel-defaults.mk` 里
  `Kernel/Configure/Default` 的 vermagic 行前**定点、幂等**插一句 `olddefconfig`
  （失败再退 `yes "" | oldconfig`），使内核 `syncconfig` 遇到未落定符号时按 Kconfig
  默认值自动补齐，不再 `(NEW) aborted!`。它是**注入构建系统**而非猜配置值，
  比一个符号一个符号地补更稳；日志会打印 `[qsdk-ax5] 内核配置：自动落定未定义（NEW）符号`。
  排查期可加 `--skip-config-stage` 跳过（例如本地手动跑 `make menuconfig` 时）。
- **校验内核配置** 用 `scripts/verify-kernel-config.sh`：核对内核 `.config` 里
  `ARCH_MULTIPLATFORM`/`ARCH_MULTI_V7`/`CPU_V7`/`VFP`/`NEON` 都已落定、设备树已进树并登记、
  自动落定确已注入，并用「集合差」列出所有仍未落定的 (NEW) 符号（差集只在配置阶段真没跑完时
  才判失败；跨编译器导致的探测型符号漂移只作提示，见 `docs/troubleshooting.md` 第 37 节）。
  该步 `if: always()`；构建在很早阶段就失败时会打印「跳过」而不误报。
- **构建**用 `scripts/build.sh`，顺序 `feeds update/install → 写目标种子 → defconfig → 合并差量（自带 awk 实现，不调用树内 merge_config.sh）→ defconfig 收敛 → 目标硬校验 → download → make`；输出经 `tee` 落到 `build.log`。
- 依赖列表按 Ubuntu 22.04 的 OpenWrt 编译依赖补齐（含常被漏的 `bc`、`cpio`、
  `libarchive-tools`、`quilt`、`gperf`、`diffstat`、`libtool-bin`）。
- **Python 2 是硬依赖**：QSDK12 / OpenWrt 19.07 的前置检查（`include/prereq-build.mk`）
  依次探测 `python` / `python2.7` / `python2`，任一须为 2.x，否则在「配置 .config」
  阶段直接报 `Please install Python 2.x` 并中止（连编译都进不去）。工作流因此额外安装
  jammy **universe** 里的 `python2.7` / `python2`（含 `-dev`），并把
  `/usr/local/bin/python` 与 `python2` 指向 Python 2.7；`python3` 保留给现代工具。

---

## 四、产物在哪

| Artifact | 内容 |
| --- | --- |
| `ax5-<variant>-stage<N>` | `out/` 下全部固件：`*-squashfs-factory.ubi`、`*-sysupgrade.bin`、可选 `*.itb`，以及 `SHA256SUMS` |
| `build-log-<variant>` | 构建日志**末 5000 行**，失败时用它定位（完整 `V=s` 输出过大，只留尾部） |

- `factory.ubi` → 不死 U-Boot 网页（192.168.1.1）刷入。
- `sysupgrade.bin` → LuCI 系统升级页日常升级。

---

## 五、常见失败的对应处理

| 症状 | 处理 |
| --- | --- |
| 第一步就 `可用空间不足 20 GiB` | 换更大磁盘的 runner / 自托管 runner；或先把仓库设公开 |
| 6 小时超时被 kill | 开 `use_cache` 重跑（第二次命中 `dl/` 后会快很多）；或缩小构建范围 |
| `feeds update` 超时 | 重跑；或把 `feeds.conf` 换成 HTTPS 镜像源 |
| 编译中途某包报错 | 取 `build-log-*` artifact 的尾部，按 `docs/troubleshooting.md` 定位 |
| `Please install Python 2.x`（`Checking 'python'... failed`） | 前置检查要 Python2。确认依赖步骤装了 `python2.7`/`python2`（在 universe），且 `/usr/local/bin/python` 指向 2.7 而非 python3 |
| 某脚本 `python: command not found` 但要的是 3.x | 该脚本是现代工具，把它改成显式调 `python3`；不要把全局 `python` 软链改回 3.x，否则 prereq 又会失败 |
| `# Selected subtarget: generic` + `Selected profile: Default`（目标被选成 64 位） | 两种成因：①QSDK 空 `.config` 时 defconfig 默认落 64 位；②**基线树自带一份非空 generic `.config`**，旧逻辑只在 `.config` 为空时写种子，会被这份预置配置跳过（本次 CI 即此情形，日志无"已写入目标种子"行）。修复：只要给了 `--stage/--config`（或无 `.config`）就用 `configs/seed-targets.config` **强制覆盖**落定目标，再 defconfig；非 `ipq60xx_32` 判为**硬失败**。工作流另有「校验配置目标」一步打印 `Selected subtarget` |
| `make -r olddefconfig: build failed`（配置阶段中止，连编译都没进） | QSDK 存在三处 Kconfig 递归依赖（iptables/strongswan、qca-nss-ecm、qca-nss-drv-lite），使 `make olddefconfig` 返回非 0。改用 `make defconfig` 收敛（`conf --defconfig=.config` 会照常写出 .config，并打印 `# configuration written to .config`）；`build.sh` 已替换为 defconfig 并容忍其非 0 退出，随后校验 `.config` 完整性 |
| `[build][ERROR] 找不到 merge_config.sh（scripts/config/ 与 scripts/ 下都没有）`（exit 1） | 实测 everything411/qsdk 的 `ipq60xx` 分支**根本没有** `merge_config.sh`：`scripts/merge_config.sh` 返回 404，`scripts/` 下只有 `config`、`config/`、`diffconfig.sh`、`kconfig.pl` 等。`build.sh` 已改为**自带合并实现**（awk 就地叠加差量，语义等价 `merge_config.sh -m`，符号名含连字符也正确识别），不再依赖树内脚本，避免 QSDK/派生树缺脚本、或各版本输出语义不一致 |
| `ARMv4 based platforms (FA526) (ARCH_MULTI_V4) [N/y/?] (NEW) aborted!`，`syncconfig` / `include/config/auto.conf.cmd` 报错（2026-12-13 CI 实测） | 切到 `ARCH=arm` 后，`ARCH_MULTIPLATFORM`/`ARCH_MULTI_V7`/`CPU_V7`/`VFP`/`NEON` 这些「只在 arm 侧可见」的符号在通用配置（`target/linux/generic/config-5.4`）与目标配置里都没有值，`conf --syncconfig` 便逐条交互式提问，CI 里 stdin 不可交互 ⇒ aborted。修法：写进子目标 `target/linux/ipq60xx/ipq60xx_32/config-default`（随 overlay 铺入，本仓已补 263 行）。注意往 `configs/diffconfig-*`（OpenWrt 顶层 `.config`）里塞内核符号**不生效** |
| 镜像阶段取不到 `ipq6018-ax5.dtb` / 只出别的板子镜像 | 设备树落点错了：本基线的内核是**外部内核树**，OpenWrt 不复制 `target/linux/ipq60xx/files/`、也不套 `patches-5.4/`；且 32 位 `DTS_DIR` 是 `arch/arm/boot/dts`，dtb 必须在内核 `dtb-y` 列表里。修法：DTS 放 `overlay/qca/src/linux-5.4/arch/...`，并用 `scripts/patch-vendor-tree.sh` 登记 `ipq6018-ax5.dtb` |
| 镜像阶段 `scripts/mkits.sh: Permission denied` → `Error 126`（2026-12-13 CI 实测） | `include/image.mk` 以 `$(TOPDIR)/scripts/mkits.sh` 路径**直接执行**它，该文件在 GitHub 上丢了 `+x`，而工作流只 `chmod +x scripts/*.sh` 管不到 overlay。修法：`apply-overlays.sh` 铺入后按目标树内存在性给 overlay 下所有 `*.sh` 补 `+x`（日志打印 `补执行位：scripts/mkits.sh`），工作流与 `build.sh` 各再兜一次 |
| 构建停在 `dtbs`：`arch/arm/boot/dts/ipq8074-hk10.c2.dtb` 报 `ERROR (phandle_references): ... Reference to non-existent node or label "qcn9000_pcie0"` → `Makefile:1277: dtbs` Error 2 → `target/linux/install` Error 2（2026-12-17 CI 实测） | 32 位基线的 `KERNELNAME` 含 `dtbs`，会把 `arch/arm/boot/dts/Makefile` 里 `CONFIG_ARCH_QCOM` 的 `else` 大列表**全量**编译；其中 ipq8074 的 `.c2` 变体引用的 qcn9000 预留区 label 被 `#if !defined(__IPQ_MEM_PROFILE_256_MB__)` 整段包住，内存档落定 256 后 label 不落地。修法：`scripts/patch-vendor-tree.sh` 把该列表收窄为单条 `ipq6018-ax5.dtb`（`verify-kernel-config.sh` 与 `build.sh` 都加了硬门禁，见 `docs/troubleshooting.md` 第 33 节） |
| 机能正常启动、能挂 overlay，但串口刷一片 `relocation 28 out of range (0x7fxxxxxx -> 0x81xxxxxx)`，`kmodloader: 54 modules could not be probed`，NSS/qca-wifi/cfg80211 全挂、wifi0/wifi1 起不来（2026-12-17 真机实测） | 32 位内核没开 `CONFIG_ARM_MODULE_PLTS`：模块在 `0x7f000000` 段、内核符号在 `0x81xxxxxx`，间距约 34–35MB，超过 ARM `R_ARM_CALL` 的 ±32MB 直达范围，加载器又不插 PLT 跳板。换基到 `Redmi-AX5` 后基线**子目标** `config-default`(114行)与 generic(341行)都显式关它，「回归基线」即关回去。修法：本仓子目标 `config-default` 显式 `CONFIG_ARM_MODULE_PLTS=y`，`verify-kernel-config.sh` 加 `check_on ARM_MODULE_PLTS` 硬门禁，见 `docs/troubleshooting.md` 第 34 节 |
| PLTS 修好后模块全部加载成功、无 relocation，但启动仍 `0K highmem`、无 HighMem zone，NSS 拷完固件（`fw ... copied to load addr: 40000000`）即 `Unable to handle kernel paging request ... *pgd=00000000`、PC 在 `dma_cache_maint_page/arm_dma_map_page`（2026-12-17 真机实测） | 合并出来的 `.config` 里 `HIGHMEM=y` 是对的，但 `HIGHMEM` 在 Kconfig 里**无 default（默认 n）**，配置落定一旦走 `yes "" \| oldconfig`（每个无默认提问默认 n）就把它打回 n；`ARM_MODULE_PLTS` 因 `default y` 幸存，故出现「PLTS 在、HIGHMEM 没了」。另有 generic 的 `VMSPLIT_3G=y` 在 m+ 合并下盖不掉、与 `VMSPLIT_2G=y` 双 y 的非法 choice。修法：新增 `scripts/force-kernel-memory-config.sh`（随 overlay 铺入）在 olddefconfig 后强制钉死 HIGHMEM 等并清掉 3G、只跑 olddefconfig 不再 `yes ""` 回退；`verify` 增 autoconf.h 编译态校验，见第 35 节 |
| 内核配置阶段报 `Recursive inclusion detected.  current file : arch//Kconfig` + `sh: 1: /scripts/gcc-version.sh: not found` + `init/Kconfig:18: syntax error`，随后 `.configured` `Error 1` → `world` `Error 2`（2026-12-17 CI 实测） | `force-kernel-memory-config.sh` 为落定 `.config` 直接 exec 了 `scripts/kconfig/conf --olddefconfig`；Kconfig 里 `source "arch/$SRCARCH/Kconfig"`、`$(srctree)/scripts/gcc-version.sh` 取的是**环境变量**，而 `srctree`/`SRCARCH` 只有内核顶层 Makefile 会计算并 `export` ⇒ 没有它们时 `$(srctree)` 为空、`arch/$SRCARCH/Kconfig` 变成 `arch//Kconfig` 自包含递归。修法：落定一律走内核自己的 make（`cd $KDIR && export MAKEFLAGS= ; make -s ARCH=… KCONFIG_CONFIG=… olddefconfig`），失败时原样打印 make 输出再中止；注入块那行 `… \|\| true` 改为打印警告 + 插入后三处关键行自检。另注：此时门禁 `autoconf.h` 那三条 `[FAIL]` 只是「配置阶段没跑完」的症状，文件仍是工具链内核头那一步（无 `.config` 时落到 `DEFCONFIG_LIST`、拿宿主 `/boot/config-$(uname -r)` 当种子）留下的旧产物。见第 36 节 另外：门禁 `verify-kernel-config.sh` 的「NEW 符号落定检查」原本也是直连 conf 加 `|| true`，conf 一崩就被吞、差集恒空 ⇒ **假报「无 NEW」**；已一并改为经内核 make 跑 `olddefconfig`，并把「探测未能完成」独立报 `[FAIL]`（不再与「无 NEW」混为一谈）。 |
| 内核 `syncconfig` 又 `(NEW) aborted!`，且补了一个符号下次冒新的（2026-12-14 CI 实测） | 逐符号补等于打地鼠，新冒出的符号常是被**改动的上游取值**展开菜单带出来的（如把上游 `# CONFIG_VT is not set` 改成 `=y` 后即多出 `CONSOLE_TRANSLATIONS`，见 `docs/troubleshooting.md` 第十节）。修法：①**别再写上游已有符号**，`config-default` 只留 arm 侧才有值的平台族与 QSDK 私有符号；②`apply-overlays.sh` 末尾调 `scripts/patch-kernel-config-stage.sh`，往内核树 `include/kernel-defaults.mk` 的 `Kernel/Configure/Default` 注入 `olddefconfig`，由内核按 Kconfig 默认自行落定 |
| 宿主包（hostpkg）编译报 `C compiler cannot create executables`（CI 实测于 json-c） | 基线树里写死了**当前 runner 的 gcc 不认识的** `-Wno-error=` 选项（如 xmb505 树 libjson-c 的 `-Wno-error=calloc-transposed-args`，GCC 14 才有；runner 是 gcc 11.4，遇到「未知警告名的 `-Wno-error=`」会致命报错而非警告）。修法：`scripts/check-host-gcc-cflags.sh` 逐项探测（认识则保留、不认识才删），`apply-overlays.sh` 收尾由 `patch-vendor-tree.sh` 委托它自动执行；也可 `--tree ../qsdk` 单独体检、`--fix` 清理，详见 `docs/troubleshooting.md` 第 28 节 |
| 门禁/校验步骤报「承载包 rootfs.tgz 内缺少 qca-nss-drv.ko」但包内确有该成员（CI 实测） | 两个独立坑：①`build.sh` 早已 `cd "$TREE"`，断言却写仓库相对路径 `overlay/…`，运行时 CWD 是源码树 ⇒ `[ ! -f ]` 恒真；②脚本 `set -o pipefail`，而 `tar tzf … \| grep -q` 在 `grep -q` 命中即退出时把 `tar` 打成 SIGPIPE（`tar: stdout: write error`, exit 2），`pipefail` 遂判整条失败。修法：路径改用 `$REPO_ROOT`；清单**先整份收进变量**再用 here-string 匹配。同形写法（`build.yml` 的 `tar -tzf … \| grep -qxF`、`apply-overlays.sh` 的 `printf … \| grep`）一并改掉；`verify-kernel-config.sh` 的 `grep -c`（读全量）无需改。详见 `docs/troubleshooting.md` 第 30 节 |
| `verify-kernel-config` 报 `CONFIG_ARCH_IPQ256M` 缺失 / `IPQ_MEM_PROFILE=0` / `CONFIG_KEXEC=y` / `CONFIG_CRASH_DUMP=y`，而 `HIGHMEM/HIGHPTE/BOUNCE/VMSPLIT_2G` 全 `[OK]` | 这四项被写进了子目标 `config-default`，但基线顶层 `.config` 里**已有**它们的 `CONFIG_KERNEL_*` 同名项：`Kernel/Configure/Default` 会把顶层 `.config` 的 `CONFIG_KERNEL_*` 去前缀**追加到内核配置末尾**（后行覆盖前行），子目标层被无声压掉。修法：这四项写在 `configs/diffconfig-stage2`（`CONFIG_KERNEL_IPQ_MEM_PROFILE=256`、`CONFIG_KERNEL_ARCH_IPQ256M=y`、两个 `# CONFIG_KERNEL_... is not set`），子目标层撤出；`build.sh` 阶段二另有主配置层四条断言可提前失败。详见 `docs/troubleshooting.md` 第 32 节 |
| 门禁 `== 内核符号落定检查（NEW） ==` 报 `[FAIL] 仍有 1 个符号未落定` 且只有 `CONFIG_CC_HAS_ASM_GOTO_OUTPUT`，而同跑里内存档、`autoconf.h` 编译态、设备树登记全 `[OK]`、dtb 与 fit 都已编出（2026-12-18 CI 实测） | 该符号在 Kconfig 里是 `def_bool $(success,… \| $(CC) …)` 的**编译器探测型**，永远有取值、永远不会是 NEW；它「一边有行一边没行」只因为构建阶段 `$(KERNEL_MAKE)` 带 `CC="$(KERNEL_CC)"`（交叉 gcc，探测 n ⇒ 依赖 `CC_HAS_ASM_GOTO` 不满足 ⇒ 不可见 ⇒ 不写行），而校验脚本那条 `olddefconfig` 没给 `CC`、退化成 host gcc（探测 y ⇒ 可见 ⇒ 补行）。修法：NEW 检查加环境边界——`.configured`+`auto.conf` 齐备（配置阶段确已完成）时差集只当环境漂移（全为探测型符号记 `[OK]`、混入其它记 `[WARN]`，都不判 FAIL），配置阶段未完成才报 `[FAIL]`。见 `docs/troubleshooting.md` 第 37 节 |

> 本工作流只做**编排**：脚本逻辑仍在 `scripts/`，本地能跑的命令在云端跑的是同一套，便于两边比对。
