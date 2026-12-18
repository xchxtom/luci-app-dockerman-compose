# SPDX-License-Identifier: GPL-2.0-only
#
# LuCI Compose orchestration page for Dockerman (ucode / JS branch).
# Pure script + static resource package: nothing to compile, LUCI_PKGARCH=all.
#
# 上游 feeds 的 luci-app-dockerman 不做任何改动，本包只是叠加。

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI Compose orchestration for Dockerman (ucode/JS)
LUCI_PKGARCH:=all
LUCI_DEPENDS:=+luci-app-dockerman +docker-compose

PKG_NAME:=luci-app-dockerman-compose
PKG_VERSION:=2026.12.18
PKG_RELEASE:=5
PKG_LICENSE:=MIT

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
