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

## 验证你的改动

```bash
./tools/repack.sh build my-fw
# 检查产物 kernel 仍是那颗签名内核（脚本已自动校验，会打印 kernel@1 sha1）
# 刷机后串口第一屏应打印: Hash value: 1563941010eac87ee9cc10e2f026209ee66564ae
```
