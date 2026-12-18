# ---------------------------------------------------------------------------
# 追加到 Scripts/Packages.sh（放在「软件包更新」区，UPDATE_PACKAGE 已在上方定义）
#
# Dockerman Compose 编排叠加包（ucode/JS 版专用）
#   - 纯脚本 + 静态资源，无需编译，LUCI_PKGARCH=all
#   - 仓库根目录即 OpenWrt 包目录（Makefile 在最外层）
# ---------------------------------------------------------------------------
UPDATE_PACKAGE "dockerman-compose" "xchxtom/luci-app-dockerman-compose" "main"
FIX_CRLF ./package/luci-app-dockerman-compose
# 仓库在 Windows 提交时 compose-job.sh 没有可执行位（git mode 100644），必须补回 755
chmod 755 ./package/luci-app-dockerman-compose/root/usr/libexec/dockerman/compose-job.sh

if [ -f ./package/luci-app-dockerman-compose/Makefile ] &&
	grep -q 'luci\.mk' ./package/luci-app-dockerman-compose/Makefile; then
	echo "luci-app-dockerman-compose imported: $(grep -m1 '^PKG_VERSION:=' ./package/luci-app-dockerman-compose/Makefile)"
else
	echo "luci-app-dockerman-compose 导入失败"
	ls -la ./package/luci-app-dockerman-compose || true
	exit 1
fi

# 追加到 .config（Scripts/Docker.sh 的 cat >>./.config 块，或 Config/GENERAL.txt）：
#   CONFIG_PACKAGE_luci-app-dockerman-compose=y
