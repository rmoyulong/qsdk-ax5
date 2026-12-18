# app / LuCI 定制指南

你只需要改这两类东西。把文件按「目标绝对路径」放进 `customize/` 对应子目录，  
`repack.sh build` 会用 `cp -a` 覆盖进 rootfs（保留权限），再确定性重打包。

## 放置规则

`customize/app/` 和 `customize/luci/` 下的目录结构 = rootfs 内的绝对路径，去掉开头的 `/`：

```
customize/app/usr/bin/myapp            → /usr/bin/myapp
customize/app/etc/config/myapp         → /etc/config/myapp
customize/luci/usr/lib/lua/luci/controller/myapp.lua   → /usr/lib/lua/luci/controller/myapp.lua
customize/luci/usr/lib/lua/luci/view/myapp.htm         → /usr/lib/lua/luci/view/myapp.htm
customize/luci/usr/share/rpcd/acl.d/myapp.json         → /usr/share/rpcd/acl.d/myapp.json
customize/luci/www/luci-static/resources/myapp.js      → /www/luci-static/resources/myapp.js
```

注意：同名文件会**覆盖**原文件。放之前确认是不是真要覆盖。

## 加一个 app（示例）

```bash
mkdir -p customize/app/usr/bin customize/app/etc/config
cp /path/to/myapp customize/app/usr/bin/myapp
chmod +x customize/app/usr/bin/myapp        # 权限会被 cp -a 保留
cat > customize/app/etc/config/myapp <<'EOF'
config myapp 'main'
    option enabled '1'
EOF
./tools/repack.sh build myapp-fw
```

## 改 LuCI（示例）

```bash
mkdir -p customize/luci/usr/lib/lua/luci/controller
cp myapp.lua customize/luci/usr/lib/lua/luci/controller/
./tools/repack.sh build luci-fw
```

## v17 上改 LuCI 的已知坑（重要，来自实机验证记录）

1. **不要在 LuCI 网页里改 WiFi**。新版 wireless.js 不理解 QSDK 的 `qcawificfg80211` 语义，  
   点"wifi 配置迁移"会重写 `/etc/config/wireless`、触发 WCSS SSR 重启、瞬断 WiFi。  
   改 WiFi 一律用 `uci` 命令。如果你的 LuCI 改动涉及网络页，注意别踩这个。
2. **uhttpd 库分离**：v17 里新 uhttpd 用 `json-c.so.5`、旧 rpcd/ubus CLI 用 `json-c.so.2`，  
   靠 `LD_LIBRARY_PATH=/usr/lib2` 隔离。如果你新增的 app/LuCI 依赖 json-c，注意用哪套库，  
   混用会导致 `/ubus` "Parse error" 或 CLI "Invalid argument"。
3. **rpcd ACL**：新增需要 ubus 调用的 LuCI 页面，必须配套 ACL 文件  
   （`customize/luci/usr/share/rpcd/acl.d/xxx.json`），否则 `network.wireless status` 等会 Access denied。  
   v17 已有 root 全权 `root.json` 可作参考。
4. **rpcd-mod-file / iwinfo**：概览页依赖 `rpcd-mod-file`，无线状态依赖 `rpcd-mod-iwinfo`。  
   重打包不要误删 `/usr/libexec/rpcd/` 插件目录。
5. **rootfs 空间**：rootfs 卷 16MB、已用约 17MB 里的内容，余量约 7MB。  
   加 app 前先看大小：`du -sh customize/`，大文件三思。
6. **squashfs 必须 xz**：重打包脚本已固定 `-comp xz`，别改成 gzip/zstd——NWRT 内核砍了 zlib 支持，会挂载 panic。

## 预置 SSID / WiFi 密码 / root 密码（当前固件已应用）

这三项是**系统配置**，不属于 LuCI 界面文件，所以走 `customize/app/` 层：

```
customize/app/etc/config/wireless   → /etc/config/wireless   （SSID + key）
customize/app/etc/shadow            → /etc/shadow            （root 密码哈希）
```

当前固化值：SSID `Nwrt_5G` / `Nwrt_2.4G`，WiFi 密码 `12345678`，root 密码 `12345678`。

- **WPA2 密码最少 8 位**：`123456` 这类 6 位密码会让 hostapd 启动失败、两个 WiFi 直接消失，别写 6 位。
- **root 密码哈希必须用 MD5（`$1$`）**：本固件的 musl libc 的 `crypt()` 被打了  
  `crypt_size_hack` 补丁，**只实现了 MD5**，不认识 SHA-256/512（`$5$`/`$6$`）。  
  写 `$6$` 哈希会导致 LuCI 报「无效的用户名或密码」（实测踩坑）。生成方式：  
  `openssl passwd -1 -salt Ax5Nwrt2 '你的密码'`，把结果替换 shadow 第一行 root 的第二段。  
  当前值：`$1$Ax5Nwrt2$VFRxUDW2Fq4KAT6Ip0.0q0`（密码 `12345678`）。
- **权限**：`repack.sh` 已自动把 shadow 设为 `600`、wireless 设为 `644`，Windows 上丢权限也不怕。
- **上机后仍可自己改**：网页改的密码写在 `rootfs_data`（overlay）分区，重启保留；只有「恢复出厂设置」才会回到固件里固化的 `12345678`。
- **注意**：v17 的 `qcawifi-config-cmd` 启动脚本会向 wireless 追加检测到的设备配置，不会覆盖已有 SSID/key，实机已验证。

## 服务精简：构建时删光（当前固件已应用）

v17 相对精简版多装了 78 个包、多出 10 个自启服务，开机后可用内存从约 101M 降到约 76M。  
这里**不是 disable**，而是构建时把不用的服务及其专属依赖从 rootfs 里彻底删除。

**保留**：`ddns-go` / `lldpd` / `udpxy` / `cpufreq` / `autoreboot`

**删光**：`openclash`（改用 passwall2）/ `smartdns` / `ttyd` / `zerotier`，以及 openclash 专属依赖 `ruby` 全套（含 `libyaml`，共约 2.7MB，无其他包依赖它）。

实现：`tools/remove.list` 是删除清单，`tools/prune-rootfs.py` 执行删除，`repack.sh` 在「解包基线 → 注入 customize → **按清单删除** → 确定性重打包」流程里调用它。squashfs 只读不能原地删，所以必须走重打包（清单存在时脚本会自动走这条路径）。

要点（改清单前务必看懂）：

- **清单格式**：每行一条 rootfs 内相对路径（不含开头 `/`），支持 `#` 注释；`@status` 单独一行作为分界，其后每行是要从 `/usr/lib/opkg/status` 移除的包名（这些包的实际文件在 overlay 里，squashfs 里只有状态记录）。条目不存在时静默跳过。
- **同步清 opkg status**：只删文件不清记录会造成 opkg 误判包仍已安装，之后装 passwall2 依赖解析可能出错。脚本已自动处理（当前清理 24 个包记录）。
- **共享库绝不可列入**：`libjson-c.so.2` 被 procd/uhttpd/rpcd/jshn 等大量系统组件依赖，`coreutils`/`bash`/`curl` 等也被别处用。只删确认专属的部分，否则系统会崩。
- **不要动 `S99trymodedone`**：那是高通 QSDK 更新 bootconfig/trymode 的系统脚本，不是应用服务。

删光后 rootfs.squashfs 从 16076800 降到约 15085568（压缩后省约 1MB），ubi 小于 20MB 卷上限。要恢复某个服务，把对应条目从 `remove.list` 去掉即可（重打包会自动带回基线文件）。

## 固化 passwall2（当前固件已应用）

把 PassWall 2 连同 Xray 核心一起烘进固件，重刷也在，不需要刷机后再 `opkg install`。

**选包**（全部来自官方 release，架构 `arm_cortex-a7_neon-vfpv4`，与 v17 的 opkg 架构一致）：

| 包                               | 版本                | 作用                        |
| ------------------------------- | ----------------- | ------------------------- |
| `luci-app-passwall2`            | 25.9.24-1         | LuCI 界面 + 全部 Lua/Sh 脚本    |
| `luci-i18n-passwall2-zh-cn`     | 25.9.24-1         | 中文语言包                     |
| `xray-core`                     | 25.6.8-r1         | 代理核心（`usr/bin/xray`，28MB） |
| `geoview`                       | 0.1.10-r1         | 规则提取工具                    |
| `tcping`                        | 0.3-r1            | 节点延迟检测                    |
| `v2ray-geoip` / `v2ray-geosite` | 2025.07 / 2025.06 | 规则数据                      |
| `chinadns-ng`                   | 2025.06.20-r1     | DNS 分流                    |

**为什么用 `luci-19.07` 版 app**：实测 19.07 与 24.10 两版的 83 个文件内容完全一致，只是 24.10 版 control 多依赖一个 v17 未预装的 `luci-lua-runtime`，所以选依赖更少的 19.07 版。v17 的 LuCI 实际是 `git-24.102.38532-7682368-1`（24.10 分支），已装 `luci-compat` / `luci-lib-jsonc`。

> ⚠️ 上面「app 可正常工作」的旧结论是错的，已由补丁10–13 修正：见下节「必须补 Lua 运行时」。

**内核层无需任何改动**：v17 已自带 `nf_tproxy_ipv4.ko`、`xt_socket.ko`、`libxt_TPROXY.so`、`ip_set` 全套、`iptable_mangle`，passwall2 的 TPROXY 透明代理直接可用。

### 必须补 Lua 运行时（补丁10，否则菜单不出现）

v17 的 LuCI 是 **ucode 版**（`git-24.102.38532-7682368`），菜单树由 `/usr/share/luci/menu.d/*.json` 和 `/usr/share/ucode/luci/dispatcher.uc` 构建，不再是老 LuCI 的 Lua `entry()` 直接渲染。`dispatcher.uc` 的 `build_pagetree()` 会扫描 `/usr/lib/lua/luci/controller/*.lua`，但解析旧 controller 要先过 Lua 桥：

```
load_luabridge() -> require('lua')          # /usr/lib/ucode/lua.so
runtime.call('luci.dispatcher', 'process_lua_controller', file)
                                            # /usr/lib/lua/luci/ucodebridge.lua
                                            # + 新版 dispatcher.lua
```

v17 **未预装 `luci-lua-runtime` / `ucode-mod-lua`**：`opkg status` 里只有 `luci-compat`，没有 `/usr/lib/ucode/lua.so` 和 `/usr/lib/lua/luci/ucodebridge.lua`。于是 `dispatcher.uc` 只打印 `Lua controller ... present but no Lua runtime installed.` 就跳过全部 `.lua` controller —— passwall2 的 `controller/passwall2.lua` 完全不被解析，`admin/services` 因 `firstchild()` 无子节点而不显示，界面上连「服务」菜单都没有。

补丁10 从 OpenWrt 24.10 官方仓库（`arm_cortex-a7_neon-vfpv4`，ELF32 ARM / Version5 EABI / hard-float，与 v17 一致）注入 Lua 桥；**补丁11 收窄为纯 Lua + 兼容 C 扩展的最小集，补丁12 补回 ucode 适配版 `http.lua` / `util.lua` / `template.lua`**：

| 文件                                  | 性质 | 作用                                                                                   |
| ----------------------------------- | -- | -------------------------------------------------------------------------------------- |
| `/usr/lib/ucode/lua.so`             | 新增 | ucode 的 `require('lua')` 桥接模块                                                          |
| `/usr/lib/lua/luci/ucodebridge.lua` | 新增 | `runtime.call()` 在 Lua VM 内的入口                                                           |
| `/usr/lib/lua/luci/dispatcher.lua`  | 覆盖 | 提供 `process_lua_controller` / `invoke_cbi_action` / `render_lua_template`            |
| `/usr/lib/lua/luci/model/uci.lua`   | 覆盖 | 提供 `set_session_id`，否则新 dispatcher 加载即报错                                             |
| `/usr/lib/lua/luci/http.lua`        | 覆盖 | ucode 请求代理（`_G.L.http`），旧版依赖 CGI 的 `context.request`，在 ucode 桥下直接报 nil            |
| `/usr/lib/lua/luci/util.lua`        | 覆盖 | 提供 `urlencode` / `urldecode`（走 v17 自带的 `lucihttp.so`）与 `serialize_json` 等            |
| `/usr/lib/lua/luci/template.lua`    | 覆盖 | 定义 `context.viewns`（`translate`/`ifattr`/`attr` 等）并适配 `_G.L`；v17 旧版缺 `viewns`      |
| `xml.lua` + 3 个 `view/*.htm`        | 新增 | 新版库的配套片段                                                                               |

**C 扩展只保留 v17 原有版本，绝不能覆盖 `template/parser.so`**：补丁10 曾把官方 24.10 的 `parser.so` 和 `luci-lib-base` 的 4 个 Lua 库一并覆盖，实机立即 `Runtime error`：  
`Error relocating .../template/parser.so: __stat_time64: symbol not found`。原因是官方 24.10 包用 **musl 1.2 的 64 位 time_t** 编译，而 v17 是 **musl 1.1.24**（只有 `stat`）；`__stat_time64` 在旧 musl 里不存在。补丁11 撤掉了这个不兼容的 `parser.so` 覆盖，保留 v17 旧 `parser.so`（仅引用 `stat`），同时保留与旧 parser 接口配套的旧 `i18n.lua` / `sys.lua`。

**纯 Lua 库必须用新版**：旧 `http.lua` 依赖 CGI 初始化 `context.request`（`luci.sgi.cgi`），ucode 桥下永远为 nil，实机报 `http.lua:115: attempt to index field 'request' (a nil value)`；旧 `util.lua` 没有 `urlencode`/`urldecode`；旧 `template.lua` 没有 `context.viewns`。补丁12 把这三个纯 Lua 文件换回官方 24.10 版即可，它们不涉及 musl time64 ABI。`lucihttp` 使用 v17 原有的 `usr/lib/lua/lucihttp.so`（已验证导出 `urlencode`/`urldecode` 及 `ENCODE_*`/`DECODE_*` 常量）。

`version.lua` 未覆盖。`lua.so` 的 `DT_NEEDED` 只有 `liblua.so.5.1.5`/`libc.so`/`libgcc_s.so.1`，无 `*time64` 符号；其 `ucv_*`/`uc_vm_*` 符号由 v17 的 `libucode.so.20220812`（117 个导出符号）全部提供，实测无缺口，所以不需要升级 `libucode`。

**必须删掉 v17 遗留的旧版 Lua controller（补丁13）**：v17 的 `/usr/lib/lua/luci/controller/` 里还留着 QSDK 时代 19.07 风格的 9 个 `.lua` controller（`admin/filebrowser.lua`、`admin/index.lua`、`admin/network.lua`、`admin/servicectl.lua`、`admin/status.lua`、`admin/system.lua`、`admin/uci.lua`、`firewall.lua`、`rpc.lua`）。没有 Lua 运行时的时候 `dispatcher.uc` 会整批跳过它们；装上 `lua.so` 后 `build_pagetree()` 会逐个 `process_lua_controller`，旧接口 `luci.dispatcher.context.request` 已不存在，实机报 `controller/admin/uci.lua:4: bad argument #1 to 'unpack' (table expected, got nil)`。管理员页面已完全由 `/usr/share/luci/menu.d/*.json` + ucode 提供，补丁13 把 9 个旧文件加入 `tools/remove.list` 构建期删除，rootfs 里只保留 `controller/passwall2.lua`。

**上机快速验证根因**（不用重刷）：`opkg update && opkg install luci-lua-runtime` 后重登 LuCI，若「服务 → PassWall 2」出现即证实；补丁10–13 只是把这一步以兼容 v17 的方式烘进固件。

### 为固化做的四处工程改动

- **卷扩容**：`tools/ubinize-v17.cfg` 的 rootfs `vol_size` 从 16252928（15.5MiB）提到 33554432（32MiB）。原卷放不下核心二进制，ubinize 会直接报 `size of the image file ... is larger than volume size`。你这台是大分区布局，`rootfs` 分区 72MiB，扩容后 ubi 31.75MiB 只占 44%，安全。
- **可执行位兜底**：新增 `tools/exec.list`（19 条，由官方 ipk 原始权限位实测），`repack.sh` 注入后逐条 `chmod 755`。Windows 上 git apply 会把 100755 变 100644，不兜底的话 `xray`、init.d、`*.sh` 全都跑不起来。
- **`resolveip` 兼容层**：`customize/app/usr/bin/resolveip` 是一个小 shell 脚本，用 busybox `nslookup` 实现 `resolveip -4|-6 -t N host`。v17 未预装 OpenWrt 的 resolveip 包，而 `app.sh` 有一处用它解析节点域名。v17 已全面禁用 IPv6，脚本只取 IPv4。
- **修 `find | head -1` 的 SIGPIPE**：定制层文件数从 3 个涨到 96 个后，`head -1` 提前关管道会让 `find` 收到 SIGPIPE，`set -e` 下整个脚本静默退出（141）。改成 `find -print -quit`。

### 体积与验证结果

注入 99 个文件（未压缩 55MB），xz 重打包后 squashfs 28008448 bytes（26.71MiB），ubi 33292288 bytes（31.75MiB）。两次构建字节一致，kernel@1 sha1 仍是 `15639410…`。从成品 ubi 解包复查：19 个可执行文件全部 755、`shadow` 600、wireless 644、删光服务残留 0、`rc.local` 未被覆盖。

### 上机后

首次启动时 `/etc/uci-defaults/luci-passwall2` 会自动生成 `/etc/config/passwall2`、写 firewall include、`uhttpd.main.max_requests=50` 并 `chmod +x /usr/share/passwall2/*.sh`，属正常行为。之后在 LuCI 的「服务 → PassWall 2」里启用并配置节点即可。

**未装的核心**：sing-box、hysteria2、naiveproxy、tuic、shadowsocks-rust 等都没烘进来（全家桶 49MB，只挑了 Xray 路线）。需要别的协议时，把对应 ipk 的 `data/` 内容按同样方式平铺进 `customize/app`，并把它依赖的可执行路径补进 `tools/exec.list`。

## 纯净 AP 版（`VARIANT=ap`，补丁14 / 补丁15）

完整版带 passwall2（32MiB 卷、Lua 运行时、96 个文件），实测开机后内存占用明显上升。若只要「普通无线 AP」用途，用同一份仓库打纯净版，**不注入 `customize/luci` 任何内容，也不注入 passwall2**，只保留共享配置（固定 SSID/无线密码 + root 密码）+ AP 版默认网络：

```bash
VARIANT=ap bash ./tools/repack.sh build ax5-ap-clean   # 默认输出名 ax5-ap-clean
```

**默认就是「插网线即用的纯 AP」**（补丁15 起，`customize/ap/` 注入 `etc/config/network` + `etc/config/dhcp`）：

| 项目 | 默认值 | 说明 |
|---|---|---|
| AX5 管理地址 | `192.168.1.2/24`（网关/DNS `192.168.1.1`） | 主路由是 `192.168.1.1` 时直接可用；避免与主路由冲突 |
| 网桥 | `br-lan` = `eth0 eth1 eth2 eth3` | **原 WAN 口 eth3 也并进 LAN**，4 个网口等价，任意一口接主路由都行 |
| WAN 接口 | **无**（v17 自带的 `wan=eth3 DHCP` 被删掉） | 不再 NAT、不再有 `192.168.3.x` 二级网段，终端由主路由直接发 `192.168.1.x` |
| DHCP/RA | `dhcp.lan.ignore=1`，`ra/dhcpv6/ndp=disabled` | dnsmasq 不再发租约、odhcpd 不再发 RA/DHCPv6，不会和主路由抢地址 |

> v17 的 netifd 是 2021-01 的旧语法，只认 `option type 'bridge'` + `option ifname`；
> 不要改成新版 `config device 'br-lan'` + `list ports`（这颗 netifd 二进制里没有 `ports` 字段）。
> 若主路由不是 `192.168.1.1`：SSH 进 AX5 改 `/etc/config/network` 里 `lan` 的 `ipaddr/gateway` 与 `dns`，
> 或直接 `reboot` 前改好；`192.168.1.2` 若被主路由 DHCP 池占用，换成池外的地址更稳。
> AP 网络文件放在 `customize/ap/` 而不是 `customize/app/`，所以**完整版不会被改成 AP**（实测完整版 hash 仍 `2153cb28…`）。

`VARIANT` 只影响 `build` 模式（`verify` 恒为官方布局）：

| 项目 | `VARIANT=full`（默认） | `VARIANT=ap` |
|---|---|---|
| 注入内容 | `customize/app` + `customize/luci` 全部 | `customize/app/etc/config/wireless`、`etc/shadow` + `customize/ap/etc/config/network`、`dhcp` |
| 删除清单 | `tools/remove.list` | `tools/remove-ap.list`（在基础清单上追加） |
| 卷布局 | `tools/ubinize-v17.cfg`（rootfs 32MiB） | `tools/ubinize-v17-official.cfg`（rootfs 16MiB，瘦身后放得下） |
| 可执行位兜底 | `tools/exec.list`（19 条） | 跳过（无注入可执行文件） |
| 结果 | squashfs 28.0MB / ubi 33.3MB | squashfs 14.7MB / ubi 19.5MB（SHA256 `544175d6…`） |

**`remove-ap.list` 在完整版删除项（openclash/smartdns/ttyd/zerotier/ruby + 9 个旧 Lua controller）之外再删 34 个包/服务**（并清掉对应 `opkg/info` 元数据，rootfs 内残留为 0）：

- `ddns-go` + `ddns-scripts`（动态 DNS，含 `luci-app-ddns-go` / 中文包）
- `lldpd`（LLDP 邻居发现）
- `udpxy`（IPTV 组播代理残留）+ `luci-app-udpxy`
- `miniupnpd` + `luci-app-upnp`（UPnP 端口映射）+ `libminiupnpc` / `libnatpmp`
- `quagga` 全套（zebra / ripd / watchquagga / vtysh / libzebra）
- `rp-pppoe-server` / `rp-pppoe-relay` / `rp-pppoe-common`（**保留 `ppp` / `pppd` 拨号能力**）
- `relayd` + `luci-proto-relay`（伪桥中继）
- `wireguard-tools` / `luci-proto-wireguard` / `luci-app-wireguard`（及图标、proto 脚本）
- `breakpad` / `breakpad-wrapper`（崩溃上报）
- `luci-app-argon-config` / `luci-theme-argonv3`（实际主题是 bootstrap，残留模板）
- `rstp`（生成树残留，v17 里 init 脚本本就缺失）
- `iperf`（仅 opkg 记录）

保留且确认可用的 AP 栈：qca wifi（`qca-hostapd` / `qca-wpa-supplicant` / `qcawifi-config-cmd`）、NSS/ECM（`qca-nss-drv` / `qca-nss-ecm` / `qca-ssdk`）、`dnsmasq`、`firewall`、`network`、`uhttpd`、`dropbear`、`rpcd`、`sysntpd`、`cron`、`wsplcd`、`led`/`gpio_switch`/`powerctl`，以及 `cpufreq` / `autoreboot` 的 LuCI 入口（v17 基线这两者的 init 脚本本就缺失，rc.d 是悬空链接，未动）。

成品复查：opkg 包数 322 → 264；`find` 复查 ddns/lldp/udpxy/upnp/quagga/relayd/wireguard/breakpad/argon/rstp/passwall 均为 0；`/etc/shadow` 600、`/etc/config/wireless` 644；LuCI 走 v17 原版 JSON 菜单（无 Lua 运行时、无旧 controller 报错）。两次构建字节一致，`kernel@1` sha1 仍为 `15639410…`。

## 验证你的改动

```bash
./tools/repack.sh build my-fw
# 检查产物 kernel 仍是那颗签名内核（脚本已自动校验，会打印 kernel@1 sha1）
# 刷机后串口第一屏应打印: Hash value: 1563941010eac87ee9cc10e2f026209ee66564ae
```
