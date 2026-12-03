# luci-app-awg-split

One page for AmneziaWG 3.1 on OpenWrt: paste a `vpn://` link or a `.conf`, press
Add, and the tunnel is created and brought up. The first connection starts in
all-traffic mode, so the VPN works without a second step; later connections join
the egress order. The page is three blocks: **Connections** (paste, state,
settings), **Split routing** (IPv4/IPv6 by address), and **Failover** (egress
order, the fallback choice, and whether the router's own name lookups go through
the tunnel). A diagnosis button sits on every connection row for when it does
not connect.

This repository is an OpenWrt **feed**: the package sits in `luci-app-awg-split/`,
so a firmware build adds it with one `src-git` line instead of vendoring the
sources. The image is still built by the firmware repository; this one only
carries the UI and its shell helpers.

## Screenshots

| Two connected tunnels | Split routing and egress order |
| --- | --- |
| ![Two connected tunnels](screenshots/connected.png) | ![Split routing](screenshots/split-routing.png) |

The page carries no palette of its own: colours, fonts and borders come from the
active theme, so it looks native in all of them. The same page in three:

| bootstrap (dark) | material | openwrt-2020 |
| --- | --- | --- |
| ![bootstrap dark](screenshots/theme-dark.png) | ![material](screenshots/theme-material.png) | ![openwrt-2020](screenshots/theme-openwrt2020.png) |

## Using it in a build

```
src-git awgsplit https://github.com/noelbennettz/luci-app-awg-split.git;main
```

```
./scripts/feeds update -a
./scripts/feeds install -a
```

then select `CONFIG_PACKAGE_luci-app-awg-split=y`. Runtime dependencies
(`luci-base`, `luci-proto-amneziawg`, `pbr`) are declared in the Makefile.

The page speaks seven languages: the six official languages of the United
Nations — Arabic, Chinese, English, French, Russian and Spanish — plus
Traditional Chinese. English is the source language, so it has no catalogue of
its own; `luci.mk` turns each other directory under `po/` into a package —
`luci-i18n-awg-split-ar`, `-es`, `-fr`, `-ru`, `-zh-cn` and `-zh-tw` — and
installing one adds this page's strings to that language in LuCI's
*System → System → Language* menu.

Because `src-git` follows the branch, a firmware release records the commit it
built from in its own `SOURCES.txt`; pin with `;^<commit>` in the feed line if a
build must stay on an older UI.

## What is in it

| Part | What it does |
| --- | --- |
| `htdocs/.../view/awg-split/overview.js` | the single page: connections, paste box, split routing, failover with the DNS switch, diagnosis |
| `htdocs/.../awg-split/import.js` | `vpn://` and `.conf` parser; every error carries the line it came from |
| `htdocs/.../awg-split/dests.js` | split-list parser: IPv4/IPv6 prefixes, rejects names on purpose; also the address check used for a pasted `DNS =` line |
| `root/usr/libexec/awg-split/add.sh` | create an interface + peer from argv (never evaluated by a shell) |
| `root/usr/libexec/awg-split/boot.sh` | the *Connect when the router boots* switch: writes `network.<name>.auto` |
| `root/usr/libexec/awg-split/label.sh` | the display name in *Settings*: writes `network.<name>.description`, never the interface name |
| `root/usr/libexec/awg-split/remove.sh` | remove an interface and its peer, and the policy that named it; the split list is kept |
| `root/usr/libexec/awg-split/apply.sh` | write the pbr policy from the page's list |
| `root/usr/libexec/awg-split/failover.sh` | procd watchdog: first tunnel with a fresh handshake wins |
| `root/usr/libexec/awg-split/dns.sh` | send the router's own name lookups through the tunnel that carries traffic; with no tunnel, follow the failover choice instead of falling back on its own |
| `root/usr/libexec/awg-split/common.sh` | what more than one helper needs: handshake health and pbr's interface whitelist; sourced, never run |
| `root/usr/libexec/awg-split/diag.sh` | facts only; the page turns them into a sentence |
| `root/usr/libexec/awg-split/status.sh` | is pbr running, how many destinations the policy has, whether pbr installed it, and whether the resolver is inside the tunnel |
| `root/usr/share/rpcd/acl.d/` | the ACLs the page needs (uci, exec, ubus dump) |
| `po/ar/`, `po/es/`, `po/fr/`, `po/ru/`, `po/zh_Hans/`, `po/zh_Hant/` | the six catalogues; English is the source language, so it has none |
| `po/templates/` | the `.pot` the translations were made from (regenerate with `xgettext`) |
| `screenshots/` | what the page looks like |
| `.github/workflows/validate.yml` | shellcheck, `msgfmt`, `node --check`, YAML |

## On reboot

Two separate things decide what happens at boot:

| Question | Default | Where it lives |
| --- | --- | --- |
| Does a tunnel come up? | **yes** | `network.<name>.auto`; netifd treats a *missing* value as yes, and `add.sh` writes `1` |
| Does the failover watchdog run? | **yes** | `/etc/init.d/awgsplit`, enabled by the package's postinst |

*Disconnect* is temporary on purpose: it calls `ifdown`, which does not change
`auto`, so the tunnel is back after a reboot. To keep one down, open *Settings* on
its row and clear **Connect when the router boots**; the switch writes `auto=0`,
takes the interface down now, and the row says "not started at boot" from then on.
`boot.sh --name awg0 --off` does the same from a script. Split routing itself is
UCI, so it survives a reboot either way.

![The switch in the Settings fold](screenshots/boot-switch.png)

## Settings

The page is the only thing that writes these, but they are ordinary UCI, so a
script can drive them too.

| Option | Default | Meaning |
| --- | --- | --- |
| `awgsplit.main.mode` | `split` | `split` routes only the list; `global` routes everything except the LAN. **Add** on an empty page writes `global` for the first connection |
| `awgsplit.main.fail_open` | `0` | when every tunnel is down: `0` drops the listed destinations, `1` lets them use the WAN |
| `awgsplit.main.probe_interval` | `30` | seconds between watchdog rounds |
| `awgsplit.main.probe_stale` | `180` | a handshake older than this counts as dead; must exceed the tunnel's rekey time |
| `awgsplit.main.recover_after` | `60` | minimum seconds between two switches, so a flapping server cannot trigger a reload every round |
| `awgsplit.main.dns_tunnel` | `1` | send the router's own name lookups through the tunnel that carries traffic; with no working tunnel, lookups return to the normal resolver only when `fail_open=1` — otherwise they fail rather than leak |
| `awgsplit.rules.dest` / `dest6` | — | the IPv4 / IPv6 prefixes to send through the tunnel |
| `awgsplit.rules.via` | — | egress order; the first tunnel with a fresh handshake wins |
| `awgsplit.dns_<iface>.server` | — | the `DNS =` line of the pasted file for that connection; used only while it carries traffic |
| `pbr.awgsplit_main` | — | the policy the page generates — edit `awgsplit` instead |
| `network.awgsplit_dns<N>` | — | the host route to the resolver through the tunnel, managed by `dns.sh` — removed when the switch is off, when no connection exists, or when fail-open returns lookups to the WAN |

The interfaces themselves stay in `/etc/config/network` with the protocol's own
`awg_*` options; the page does not keep a second copy of them.

## Design rules this follows

- No internal vocabulary on screen: no `proto`, `handshake`, `CIDR`, `nftset`.
- A paste never fails as a whole: unreadable lines are reported and kept.
- Every action takes effect immediately; there is no Save/Apply to forget, and
  that includes the egress order and the fail-open switch.
- The first pasted connection starts in all-traffic mode. With no policy at all
  the tunnel would be up and unused, which users read as "the VPN is broken".
- The split list, not the file's `AllowedIPs`, decides what uses the VPN; the
  first working connection in the egress order carries it.
- The `DNS =` line of a pasted file is kept and used by one global switch, on by
  default: lookups go to that server through the connection that carries
  traffic. When no tunnel works, lookups do what the failover choice says the
  traffic does — back to the WAN with the fallback on, nowhere with it off. A
  DNS leak is still a leak, so the resolver does not decide this on its own.
- Address-only routing: the list is what routes, not a DNS lookup, so nothing
  depends on which resolver a client uses.
- The one hand-off to the standard interface page is explained first, because
  that page stages changes and can delete the connection this page routes.
- Removing a connection keeps the split list; it is the part a user retyped
  from somewhere and a new tunnel can reuse it in one Apply.
- Remove lives at the bottom of *Settings* and stays disabled while the tunnel
  is up, so a live connection cannot be deleted by one stray click on the row;
  the note under it says to disconnect first.
- Fail closed by default: a dead tunnel drops the listed destinations instead of
  leaking them, and keeps name lookups inside the tunnel instead of resolving
  them over the WAN.

## If it does not connect

Press **Diagnose** on the connection row. It answers one of: the router rejected
the settings (it quotes the reason), the server name does not resolve, nothing is
being sent (address or UDP port), sending but no answer (key or obfuscation
mismatch), or the interface never came up. The raw facts sit one click away and
are what to paste when asking for help.

## Why addresses, not domain names

The routing decision is an nft rule on the destination address. A domain rule
would depend on which resolver a client uses and when the name was last looked
up, so the page would be right only sometimes and wrong without saying so.
Resolve the name and paste the address instead.

## Repository layout

| File | What it is |
| --- | --- |
| `luci-app-awg-split/` | the package itself: `Makefile`, `htdocs/` (the page and its two parsers), `root/` (shell helpers, procd init, ACL, default config), `po/` |
| `scripts/check-upstream.sh` | the contract test: every upstream interface this app relies on, checked weekly |
| `.github/workflows/validate.yml` | shellcheck, `msgfmt`, `node --check`, YAML, the contract test |
| `screenshots/` | the page in four themes |

## Known limits

- **Handshake only.** The watchdog calls a tunnel alive when its handshake is
  fresh. A tunnel that handshakes but forwards nothing is not detected yet; an
  end-to-end HTTP probe would need `curl` and a `/32` route, and is not built in.
- **Failover, not load balancing.** One tunnel carries the policy at a time; the
  others wait in the egress order.
- **Address-only split routing.** Domain lists and the DNS hijacking they need
  were dropped on purpose (the firmware repository's design notes explain why).
- **DNS follows the tunnel, not the split list.** Lookups are all-or-nothing:
  there is no resolver per destination. A connection whose file had no `DNS =`
  line cannot carry them, and the page says so instead of silently keeping the
  old resolver.
- **Fail-closed DNS stops name resolution.** With the fallback off (the
  default), a router whose tunnels are all down cannot resolve names either —
  that is the leak-free choice, not a bug. Turn the fallback on if the internet
  must stay usable through an outage; the page states which one is in effect.
- **Existing connections are not flushed.** After a switch, sessions already in
  conntrack keep pointing at the old tunnel until they expire.

## Development

The package is plain LuCI plus POSIX shell; there is nothing to compile locally.
For a fast loop, copy the files into a running router (or a VM booted from a
stock image) and reload `rpcd`/`uhttpd`. The firmware repository has the scripts
and screenshots used to validate it.

`import.js` and `dests.js` are pure functions and can be exercised without a
router (`node --test` works on them; the browser path is exercised by pasting
into the real page).

## Licence

MIT, see [LICENSE](LICENSE). The image this package ends up in is an aggregate of
OpenWrt (GPL-2.0) and the packages it installs.
