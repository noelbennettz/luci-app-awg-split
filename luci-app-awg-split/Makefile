# SPDX-License-Identifier: MIT
#
# One page that replaces the six-tab interface form for the common case: paste a
# vpn:// link or an .conf, press one button, and the tunnel is up.
#
# Everything here is plain LuCI: the UI is JavaScript served by uhttpd, the state
# lives in UCI (network + awgsplit), and no daemon of our own runs permanently.
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-awg-split
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=actions-openwrt-x86

LUCI_TITLE:=AmneziaWG 3.1 - connect and split routing on one page
LUCI_DESCRIPTION:=Paste a vpn:// link or an AmneziaWG .conf, press Add, and the \
tunnel is created and brought up. Split routing and failover are configured on \
the same page, with pbr underneath and no second settings surface.
# luci-proto-amneziawg brings the protocol module and the interface form the
# "Advanced" link points at; pbr is the split-routing engine this app drives.
LUCI_DEPENDS:=+luci-base +luci-proto-amneziawg +pbr
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
