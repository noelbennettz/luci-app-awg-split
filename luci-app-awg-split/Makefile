# SPDX-License-Identifier: MIT
#
# One page that replaces the six-tab interface form for the common case: paste a
# vpn:// link or an .conf, press one button, and the tunnel is up.
#
# Everything here is plain LuCI: the UI is JavaScript served by uhttpd, the state
# lives in UCI (network + awgsplit), and no daemon of our own runs permanently.
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-awg-split
PKG_VERSION:=0.3.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=actions-openwrt-x86

LUCI_TITLE:=AmneziaWG - connect and split routing on one page
LUCI_DESCRIPTION:=Paste a vpn:// link or an AmneziaWG .conf, press Add, and the \
tunnel is created and brought up. Split routing and failover are configured on \
the same page, with pbr underneath and no second settings surface.
# luci-proto-amneziawg brings the protocol module and the interface form the
# "Advanced" link points at; pbr is the split-routing engine this app drives.
LUCI_DEPENDS:=+luci-base +luci-proto-amneziawg +pbr
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

# luci.mk installs its own postinst only when the package does not define one
# (see its 'ifndef Package/$(PKG_NAME)/postinst'), so this replaces it and has to
# repeat the cache invalidation it does. Beyond that it enables the failover
# watchdog: a package that ships /etc/init.d/awgsplit and never enables it leaves
# the service dead after a reboot - the split-routing rules would still exist,
# but nothing would move them to a working tunnel.
define Package/luci-app-awg-split/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || { \
	rm -f /tmp/luci-indexcache.*; \
	rm -rf /tmp/luci-modulecache/; \
	/etc/init.d/rpcd reload 2>/dev/null; \
	/etc/init.d/awgsplit enable; \
	/etc/init.d/awgsplit restart >/dev/null 2>&1; \
	[ -x /usr/libexec/awg-split/guard.sh ] && \
		/usr/libexec/awg-split/guard.sh --write >/dev/null 2>&1; \
	exit 0; \
}
endef

define Package/luci-app-awg-split/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || { \
	/etc/init.d/awgsplit stop >/dev/null 2>&1; \
	/usr/libexec/awg-split/guard.sh --drop >/dev/null 2>&1 || true; \
}
endef

define Package/luci-app-awg-split/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || { \
	/etc/init.d/awgsplit disable >/dev/null 2>&1; \
	rm -f /usr/share/nftables.d/ruleset-post/40-awgsplit-guard.nft; \
}
endef

# call BuildPackage - OpenWrt buildroot signature
