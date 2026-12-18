# 把本插件加入云编译

包本身是**纯脚本 + 静态资源**（`LUCI_PKGARCH=all`，没有任何编译步骤），所以云编译里它和普通
LuCI 插件完全一样：**当源码包放进 `./package/`，再在 `.config` 里打 `=y`**。

工程里已经准备好了可直接推送的软件包目录：

```
pkg/luci-app-dockerman-compose/          <- 仓库根目录 = 包目录（Makefile 在最外层）
├── Makefile
├── root/                                -> 安装到 /
│   ├── usr/libexec/dockerman/compose-job.sh           (0755)
│   ├── usr/share/luci/menu.d/luci-app-dockerman-compose.json
│   ├── usr/share/rpcd/acl.d/luci-app-dockerman-compose.json
│   └── usr/share/rpcd/ucode/dockerman_compose.uc
└── htdocs/                              -> 安装到 /www/
    └── luci-static/resources/
        ├── dockerman/compose.css
        └── view/dockerman/compose.js
```

`files/`（IPK 直装布局）与 `pkg/` 是同一份 6 个文件，`python tools/make_pkg.py` 可随时重新同步
（强制 LF、保留 `compose-job.sh` 的 0755）。

---

## 一、准备 GitHub 仓库

把 `pkg/luci-app-dockerman-compose/` 目录里的**内容**作为仓库根推送：

```sh
cd pkg/luci-app-dockerman-compose
git init && git add -A && git commit -m "luci-app-dockerman-compose: compose orchestration for ucode Dockerman"
git remote add origin https://github.com/xchxtom/luci-app-dockerman-compose.git
git push -u origin main
```

- 建议在仓库根加一个 `.gitattributes`，防止 Windows 提交把换行改回 CRLF：
  ```
  * text=auto eol=lf
  ```
- 仓库名用 `luci-app-dockerman-compose`，和包名一致最省事。

## 二、让云编译把它拉进来（改 `Scripts/Packages.sh`）

在 `Scripts/Packages.sh` 里 `UPDATE_PACKAGE "viking" ...` 一族附近加（完整片段见
`cloud-build/packages-snippet.sh`）：

```bash
UPDATE_PACKAGE "dockerman-compose" "xchxtom/luci-app-dockerman-compose" "main"
FIX_CRLF ./package/luci-app-dockerman-compose
chmod 755 ./package/luci-app-dockerman-compose/root/usr/libexec/dockerman/compose-job.sh

if [ -f ./package/luci-app-dockerman-compose/Makefile ] &&
	grep -q 'luci\.mk' ./package/luci-app-dockerman-compose/Makefile; then
	echo "luci-app-dockerman-compose imported: $(grep -m1 '^PKG_VERSION:=' ./package/luci-app-dockerman-compose/Makefile)"
else
	echo "luci-app-dockerman-compose 导入失败"
	exit 1
fi
```

> **两个必做修正（已固化到工作区 `OpenWRT-CI-VIKINGYFY/Scripts/Packages.sh`）**：
> 1. `chmod 755 .../compose-job.sh`：GitHub 仓库由 Windows 提交，`compose-job.sh` 的 git mode 是
>    `100644`，云编装进固件后是 0644，脚本无法直接 exec。
> 2. `dockerman_compose.uc` 的后台任务必须用 `start-stop-daemon -S -b -x /usr/libexec/dockerman/compose-job.sh`
>    启动，**不能用 `-x /bin/sh`**：BusyBox `start-stop-daemon -S` 会先扫描 `/proc` 匹配同命令进程，
>    `-x /bin/sh` 会被系统常驻 shell 脚本（如 homeproxy 的 `clean_log.sh`）命中，直接报
>    `"/bin/sh is already running"` 返回 rc=1，页面所有动作都提示「启动后台任务失败（rc=1）」。
>    `Packages.sh` 的编译前 python 补丁块已包含该替换（幂等），即使 GitHub 仓库还没推新源码也能修好。

`UPDATE_PACKAGE` 会把仓库克隆到 `./package/luci-app-dockerman-compose`；因为**仓库根就是包目录**，
不需要 `"pkg"` 那个提取子目录的模式。`FIX_CRLF` 是保险（该 CI 里已有此函数）。

## 三、写下编译开关

追加到 `.config`（任选其一）：

- `Scripts/Docker.sh` 末尾那个 `cat >>./.config <<'EOF'` 块里加一行最合适（Docker 相关配置都在那儿）：
  ```
  CONFIG_PACKAGE_luci-app-dockerman-compose=y
  ```
- 或 `Config/GENERAL.txt` 对应位置（原 `CONFIG_PACKAGE_luci-app-dockerman=y` 那几行下面）
- 或 `Config/PRIVATE.txt`

依赖 `+luci-app-dockerman +docker-compose` 会在 `make defconfig` 时自动勾上，所以只要保证
`CONFIG_PACKAGE_luci-app-dockerman=y`（原有配置已满足）和 `CONFIG_PACKAGE_docker-compose=y`。

## 四、处理掉旧的 Lua/CBI 替换块（重要）——**已应用到工作区 `OpenWRT-CI-VIKINGYFY/`**

> 工作区里这份 CI 仓库已经按本文件改好（`Scripts/Packages.sh`、`Scripts/Docker.sh`、
> `Config/GENERAL.txt`、`.github/workflows/WRT-CORE.yml`），只需把 `pkg/luci-app-dockerman-compose/`
> 推到 `github.com/xchxtom/luci-app-dockerman-compose`（分支 `main`）后提交推送仓库即可编译。
> 下面保留改动理由，便于日后核对。

`Scripts/Packages.sh` 原有这段是把 feeds 的 **ucode 版** `luci-app-dockerman` 删掉换成
`xchxtom/luci-dockerman-compose`（Lua/CBI 版）：

```bash
rm -rf ./feeds/*/applications/luci-app-dockerman ... ./package/luci-app-dockerman
DOCKERMAN_SRC="./.luci-dockerman-src"
git clone ... xchxtom/luci-dockerman-compose.git "$DOCKERMAN_SRC"
cp -rf "$DOCKERMAN_SRC/applications/luci-app-dockerman" ./package/luci-app-dockerman
```

本插件的目标是 **ucode/JS 版 Dockerman**，它踩准的是 `dockerman.compose` 这个独立 ubus 对象、
`menu.d` + `view/*.js` 的 JS 渲染链路，和 Lua/CBI 版是两套东西。因此：

- **推荐**：把上面整段删掉（并删掉 `DOCKERMAN_HITS` 那段唯一性检查，uCode 版的 `luci-app-dockerman`
  留在 feeds 里不需要再查重），让 feeds 自带的 ucode `luci-app-dockerman` 照常编译，本插件叠加到它上面。
- 若坚持保留 Lua fork：**不要同时装本插件**，两套界面会打架，且该组合未经测试。

删掉后，`luci-app-dockerman` 就来自 `feeds/luci`，与我们设备（ImmortalWRT 25.12 snapshot）上的
ucode 版一致 —— 这正是插件验证过的环境。

## 五、更省事的另一条路：直接把文件塞进 rootfs（不用包管理）

如果这套 CI 支持/你也接受「不是 opkg 包」的方式，可以跳过 Makefile：

```bash
mkdir -p ./package/base-files/files
cp -a <插件>/files/. ./package/base-files/files/      # usr/ 与 www/ 原样并入
chmod 755 ./package/base-files/files/usr/libexec/dockerman/compose-job.sh
```

base-files 的 install 会把 `./files/*` 原样拷进固件根文件系统，页面/菜单/ubus 一样生效。
代价：`opkg list-installed` 里查不到它，不能 `opkg remove`（卸载要手工删那 6 个文件），
后续升级只能重新编译。**要长期维护还是走上面 1~4 的包方式**。

## 六、编译后核对

```sh
ubus -S list | grep dockerman.compose         # 应有且只有一行
opkg list-installed | grep dockerman-compose  # 应有 2026.12.12-4
/usr/libexec/dockerman/compose-job.sh 2>&1    # 无参数应打印用法而不是 not found
```

LuCI 里：**服务 → Dockerman → Compose 编排**；强刷一次浏览器（菜单树被前端缓存）。
另外记得给固件配 `registry-mirrors`：本机实测 `registry-1.docker.io` 被 DNS 污染，
不配镜像源的话「拉取 / 启动」会卡在拉镜像。

## 常见坑

| 现象 | 原因 / 解法 |
|---|---|
| `make` 报 `bad address`/`unfinished string`、`Package/... is missing` | 仓库被 CRLF 污染：`FIX_CRLF` 或 `.gitattributes` 解决；`Makefile` 里 `include` 必须是 `$(TOPDIR)/feeds/luci/luci.mk` |
| `.config` 有 `=y` 但固件里没装 | 包没进 `./package/`（clone 路径/分支名写错），或 `defconfig` 把不存在的包悄悄去掉；用 `make defconfig` 后再 `grep luci-app-dockerman-compose .config` 确认 |
| 编译报 `luci-app-dockerman` 重复 / 装出旧界面 | `./package` 与 `./feeds` 各有一份同名包；只保留 feeds 那份（见第四节） |
| 装上了但菜单没出现且 ubus 没有 `dockerman.compose` | `menu.d`/`acl.d` JSON 里有 `\r` 或被改坏；RPCD 会静默跳过坏插件 |
| 页面 404 / 403 | 未登录会话访问 LuCI 会 403；402/404 检查 `htdocs/luci-static/resources/view/dockerman/compose.js` 是否真的进了 `/www/luci-static/resources/view/dockerman/` |
| 所有动作报「启动后台任务失败（rc=1）」 | 看后端是否仍在用 `start-stop-daemon ... -x /bin/sh`（被常驻 `/bin/sh` 脚本误判 already running）；应改为 `-x /usr/libexec/dockerman/compose-job.sh` 并确保脚本 0755。设备上 `ps w \| grep bin/sh` 可复现，`start-stop-daemon -S -b -x /bin/sh -- /bin/true; echo $?` 返回 1 |
