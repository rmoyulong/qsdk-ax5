# 定制层

这是你唯一需要修改的目录。分两类：

- `app/`：应用本体、配置、脚本（例：`app/usr/bin/myapp` → `/usr/bin/myapp`）
- `luci/`：LuCI controller / view / model / acl / 静态资源（例：`luci/usr/lib/lua/luci/controller/x.lua` → 同路径）
- `ap/`：**仅 `VARIANT=ap` 注入**的纯净 AP 默认网络（`etc/config/network`、`etc/config/dhcp`）。
  只给 AP 版用：4 口全桥进 `br-lan`、AX5 固定 `192.168.1.2`、无 `wan` 接口、关 LAN DHCP/RA。
  不要把这些文件挪到 `app/`，否则完整版（NAT 路由）也会被改成纯 AP。

放置规则、v17 已知坑见 `../docs/CUSTOMIZE-APP-LUCI.md`。

规则：目录结构 = rootfs 内绝对路径（去掉开头的 `/`）；同名文件覆盖原文件；
`build` 时会用 `cp -a` 保留权限，并统一时间戳以保证可复现。

改完运行：
```bash
./tools/repack.sh build 你的产物名
```
