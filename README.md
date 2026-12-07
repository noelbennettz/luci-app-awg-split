# luci-app-awg-split

One page for AmneziaWG 3.1 on OpenWrt: paste a `vpn://` link or a `.conf` (or
drop the file on the box), press Add, and the tunnel is created, brought up and
listed under the name the client gave the server. A link that carries several
servers is offered as a list to tick, not silently reduced to the first one. The
first connection starts in all-traffic mode, so the VPN
works without a second step; later connections join the egress order. The page
is three blocks: **Connections** (paste, state, settings), **Split routing**
(IPv4/IPv6 by address, and which devices it applies to), and **Failover**
(egress order, the fallback choice, and whether the router's own name lookups
go through the tunnel). A row shows a diagnosis button when its tunnel looks
wrong, so "it does not connect" leads to a sentence rather than a log hunt. The
watchdog checks more than the handshake: it sends a probe into each tunnel
(ICMP, then a DNS question to the tunnel's own resolver), treats a tunnel that
stops passing traffic as unusable, and restarts a broken one with exponential
backoff after resolving its endpoint name again.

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

The first is bootstrap's own dark mode; the other two need `luci-theme-material`
and `luci-theme-openwrt-2020` installed. Without them LuCI falls back to
bootstrap and marks the page `Theme fallback`, which is what an earlier version
of these two images showed.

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
| `htdocs/.../view/awg-split/overview.js` | the single page: connections (paste, drop a file, pick from a link that holds several), split routing (destinations and the devices they apply to, with a lookup for names), failover with the two DNS switches, diagnosis |
| `htdocs/.../awg-split/import.js` | `vpn://` and `.conf` parser; every error carries the line it came from, and `parseAll()` returns one result per server a link carries |
| `htdocs/.../awg-split/dests.js` | split-list parser: IPv4/IPv6 prefixes, rejects names on purpose; also the address check used for a pasted `DNS =` line |
| `root/usr/libexec/awg-split/add.sh` | create an interface + peer from argv (never evaluated by a shell); every value is checked before the first write, and the name the client gave the server becomes the display name |
| `root/usr/libexec/awg-split/boot.sh` | the *Connect when the router boots* switch: writes `network.<name>.auto` |
| `root/usr/libexec/awg-split/label.sh` | the display name in *Settings*: writes `network.<name>.description`, never the interface name |
| `root/usr/libexec/awg-split/remove.sh` | remove an interface and its peer, and the policy that named it; the split list is kept |
| `root/usr/libexec/awg-split/apply.sh` | write the pbr policy from the page's lists - the destinations, and optionally the devices they apply to; it names the connection that carries traffic (egress order first, health second), not whichever one UCI happens to list first |
| `root/usr/libexec/awg-split/set-egress.sh` | the egress order and the traffic fallback choice, without touching the split list |
| `root/usr/libexec/awg-split/failover.sh` | procd watchdog: the first tunnel that handshakes **and** answers a probe wins; restarts broken tunnels with backoff |
| `root/usr/libexec/awg-split/link.sh` | the row's Connect/Disconnect; a manual disconnect is not undone by the watchdog |
| `root/usr/libexec/awg-split/dns.sh` | send the router's own name lookups through the tunnel that carries traffic; when nothing can answer them, refuse them unless `dns_fallback` is on. Endpoint names always go to the WAN, and a restart that leaves dnsmasq dead is rolled back |
| `root/usr/libexec/awg-split/common.sh` | what more than one helper needs: handshake health, the probe, endpoint re-resolution, runtime state and pbr's interface whitelist; sourced, never run |
| `root/usr/libexec/awg-split/diag.sh` | facts only; the page turns them into a sentence |
| `root/usr/libexec/awg-split/resolve.sh` | turns the names a user pasted into the addresses the split list needs, asked of the WAN resolvers; one line per name |
| `root/usr/libexec/awg-split/status.sh` | is pbr running, how many destinations the policy has, whether pbr installed it, whether the resolver is inside the tunnel, which tunnels the probe demoted or the user switched off, and the numbers the rows show: round-trip time, restart count, when the policy last moved |
| `root/usr/share/rpcd/acl.d/` | the ACLs the page needs (uci, exec, ubus dump) |
| `root/usr/share/luci/menu.d/` | the menu entry (*Network → AmneziaWG*) |
| `root/etc/init.d/awgsplit` | procd: keeps the watchdog running, enabled by the package's postinst |
| `po/ar/`, `po/es/`, `po/fr/`, `po/ru/`, `po/zh_Hans/`, `po/zh_Hant/` | the six catalogues; English is the source language, so it has none |
| `po/templates/` | the `.pot` the translations were made from (regenerate with `xgettext`) |
| `screenshots/` | what the page looks like |
| `.github/workflows/validate.yml` | three jobs: the test suites, shellcheck and the translation/YAML gates, and the upstream contract test |

## On reboot

Two separate things decide what happens at boot:

| Question | Default | Where it lives |
| --- | --- | --- |
| Does a tunnel come up? | **yes** | `network.<name>.auto`; netifd treats a *missing* value as yes, and `add.sh` writes `1` |
| Does the failover watchdog run? | **yes** | `/etc/init.d/awgsplit`, enabled by the package's postinst |

*Disconnect* is temporary on purpose: `link.sh` takes the interface down without
touching `auto`, so the tunnel is back after a reboot. The watchdog's recovery
loop knows the difference between a broken tunnel and a deliberate disconnect:
the latter leaves a marker in tmpfs and is left alone until **Connect** (or the
reboot that clears tmpfs). To keep one down, open *Settings* on
its row and clear **Connect when the router boots**; the switch writes `auto=0`,
takes the interface down now, and the row says "not started at boot" from then on.
`boot.sh --name awg0 --off` does the same from a script. Split routing itself is
UCI, so it survives a reboot either way.

![The switch in the Settings fold](screenshots/boot-switch.png)

## After a sysupgrade

Everything the app owns is UCI: `network` (the connections, including their
`auto`), `awgsplit` (the split list, the egress order, the DNS switches) and the
`dhcp`/`pbr` entries it drives. OpenWrt's backup list is `/etc/config`, and a
package's files below it are treated as configuration, so a `sysupgrade` keeps
them; the helpers under `/usr/libexec` come back with the package, and there is
no second copy of the settings anywhere to lose. The watchdog's init script is
enabled by the package's postinst (or, for a package built into the image, when
that image installs it), so it is running again on the other side; its first
round re-installs the policy and the resolver state from the kept configuration.

What does not survive a reboot or an upgrade is the runtime state in tmpfs
(`/var/run/awgsplit`): the manual-disconnect markers, the restart backoff and
the probe verdicts. That is the same promise *Disconnect* makes - it is
temporary. A `sysupgrade -n` that keeps nothing returns the app to its defaults,
because there is nothing left to keep.

## Settings

The page is the only thing that writes these, but they are ordinary UCI, so a
script can drive them too.

| Option | Default | Meaning |
| --- | --- | --- |
| `awgsplit.main.mode` | `split` | `split` routes only the list; `global` routes everything except the LAN. **Add** on an empty page writes `global` for the first connection |
| `awgsplit.main.iface` | — | which connection the policy names right now; the watchdog rewrites it on every switch, and removing that connection clears it |
| `awgsplit.main.fail_open` | `0` | when every tunnel is down: `0` drops the listed destinations, `1` lets them use the WAN |
| `awgsplit.main.probe_interval` | `30` | seconds between watchdog rounds |
| `awgsplit.main.probe_stale` | `180` | a handshake older than this counts as dead; must exceed the tunnel's rekey time |
| `awgsplit.main.recover_after` | `60` | minimum seconds between two switches, so a flapping server cannot trigger a reload every round |
| `awgsplit.main.probe_fail` | `2` | probe failures in a row before a handshaking tunnel is treated as unusable |
| `awgsplit.main.probe_timeout` | `2` | seconds the ICMP/DNS probe may take |
| `awgsplit.main.recover_fail` | `2` | unusable rounds before the watchdog restarts a tunnel |
| `awgsplit.main.recover_first` | `15` | seconds before the first restart; doubles per attempt |
| `awgsplit.main.recover_max` | `300` | upper bound for that backoff |
| `awgsplit.main.dns_tunnel` | `1` | send the router's own name lookups through the tunnel that carries traffic |
| `awgsplit.main.dns_fallback` | `0` | when no connection can answer lookups, use the normal resolver instead of refusing them. Separate from `fail_open` on purpose: traffic may fall back while lookups do not |
| `awgsplit.rules.dest` / `dest6` | — | the IPv4 / IPv6 prefixes to send through the tunnel |
| `awgsplit.rules.src` / `src6` | — | the devices the policy applies to, by address or network; empty means every device on the network |
| `awgsplit.rules.via` | — | egress order; the first tunnel that handshakes and answers a probe wins |
| `awgsplit.dns_<iface>.server` | — | the `DNS =` line of the pasted file for that connection; used only while it carries traffic |
| `awgsplit.dns.epserver` | — | the per-domain forwarders that keep endpoint **names** resolvable while lookups are tunnelled — managed by `dns.sh`, not meant to be edited |
| `awgsplit.dns.iface` / `.server` / `.blocked` / `.prev_noresolv` | — | what `dns.sh` last installed (which connection carries the lookups, through which server, whether refusal is in force, and the previous `noresolv` so a rollback can put it back) — internal state, read by `status.sh` and shown on the page |
| `pbr.awgsplit_main` | — | the policy the page generates — edit `awgsplit` instead |
| `network.awgsplit_dns<N>` | — | the host route to the resolver through the tunnel, managed by `dns.sh` — removed when the switch is off, when no connection exists, or when the resolver is not pointing into a tunnel |

The interfaces themselves stay in `/etc/config/network` with the protocol's own
`awg_*` options; the page does not keep a second copy of them.

## Design rules this follows

- No internal vocabulary on screen: no `proto`, `handshake`, `CIDR`, `nftset`.
- A paste never fails as a whole: unreadable lines are reported and kept. A
  file dropped on the box is the same text, read and checked before Add.
- A link that carries several servers is a list to tick, not a silent "the first
  one is used": a backup link is what a user actually has.
- Every action takes effect immediately; there is no Save/Apply to forget, and
  that includes the egress order, the fail-open switch and the split list. The
  list is written once the typing stops (and only when every line parses), so a
  list typed and then abandoned is not lost; the button stays for applying on
  demand.
- The first pasted connection starts in all-traffic mode. With no policy at all
  the tunnel would be up and unused, which users read as "the VPN is broken".
- The split list, not the file's `AllowedIPs`, decides what uses the VPN; the
  first working connection in the egress order carries it.
- "Working" means the handshake is fresh **and** a probe sent into the tunnel
  comes back. A tunnel that handshakes but forwards nothing is not working, and
  the page says "nothing is getting through" instead of "Connected".
- A broken tunnel is restarted with exponential backoff; the endpoint name is
  resolved again first, so a server whose address moved comes back without a
  paste. Disconnect writes a marker in tmpfs, so recovery leaves it alone until
  Connect (or a reboot) clears it.
- The `DNS =` line of a pasted file is kept and used by one global switch, on by
  default: lookups go to that server through the connection that carries
  traffic. When no connection can answer them they are **refused**, not sent to
  the internet; a second switch (`dns_fallback`, off by default) hands them to
  the normal resolver instead. This is deliberately independent of `fail_open`:
  traffic may be allowed to fall back while lookups are not, and a VPN that
  quietly answers name queries over the WAN is a leak whatever the traffic does.
- **Nothing but the endpoint names resolves in that state.** dnsmasq is left
  with no default server at all (`noresolv=1`, no `server=` entry), so a
  program on the LAN asking for a name gets REFUSED, while the forwarders that
  point at the WAN for a connection's own server name keep working. The page
  says "name lookups are being refused" rather than leaving it to be discovered.
- **The endpoint's own name is always resolved by the WAN.** A connection may
  name its server instead of giving an address; that name cannot be looked up
  through the tunnel it is supposed to open, so dnsmasq gets a per-domain
  forwarder (`/name/upstream`) that survives `noresolv`, and the watchdog asks
  the WAN resolvers directly. This is what a phone client does when it resolves
  the endpoint with the system resolver before connecting. Every configured
  connection gets its forwarder, including one that is not in the egress order
  yet: a tunnel resolves its own endpoint when it is brought up, so `add.sh`
  refreshes the forwarders before the new interface's first `ifup`.
- Address-only routing: the list is what routes, not a DNS lookup, so nothing
  depends on which resolver a client uses.
- **A name in the list gets one step of help, not a rule that cannot work.**
  The page refuses a domain because an address is what routes, and offers to
  look the names up on the WAN and put the addresses in their place — every
  address the resolver answered with, so a dual-stack name does not lose half
  its traffic. What is left in the box after that is exactly what will be
  routed.
- **The devices can be narrowed without leaving the page.** pbr matches the
  source as well as the destination, so the same list can mean "these
  destinations, for these devices", and all-traffic mode can mean "everything
  for the TV only". Empty is every device, which is pbr's own default.
- The one hand-off to the standard interface page is explained first, because
  that page stages changes and can delete the connection this page routes.
- Removing a connection keeps the split list; it is the part a user retyped
  from somewhere and a new tunnel can reuse it in one Apply.
- Remove lives at the bottom of *Settings* and stays disabled while the tunnel
  is up, so a live connection cannot be deleted by one stray click on the row;
  the note under it says to disconnect first.
- **The numbers on a row are measurements, not estimates.** The round-trip time
  is the probe that decided the tunnel is working, the restart count is what
  the watchdog actually did, and both disappear instead of going stale when
  the measurement behind them stops passing.
- Fail closed by default: a dead tunnel drops the listed destinations instead of
  leaking them, and keeps name lookups inside the tunnel instead of resolving
  them over the WAN.
- **A resolver change that keeps dnsmasq from starting is undone.** The switch
  tells dnsmasq to stop using the lease servers and to ask the tunnel's resolver;
  if the daemon then fails to start, every client on the LAN loses name
  resolution - so `dns.sh` checks it after the restart, puts the previous state
  back, and the page shows the failure instead of a "Saved." that is not true.
- **The scripted entry points validate too.** `add.sh` and `apply.sh` are
  documented ways to create a connection and a policy from a script, so they do
  not rely on the page having checked the values: a name, port, key, address or
  destination that could not work is refused before the first write, and nothing
  is half-created.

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
| `tests/` | fake-command suite for the watchdog (`sh tests/run.sh`) and the two page parsers (`node --test tests/js/parsers.test.mjs`) |
| `.github/workflows/validate.yml` | three jobs: `Test` (both suites, `node --check`, and every script parsed by `busybox ash`), `Lint` (shellcheck, `msgfmt`, YAML), `Upstream interfaces` |
| `screenshots/` | the page itself and three themes |

## Known limits

- **The probe needs something inside the tunnel.** It uses the `DNS =` server
  of the connection: ICMP out of the device first, then a DNS question when the
  host route really goes through that tunnel. A file without a DNS line can
  only be judged by its handshake. A server that filters both ICMP and its own
  resolver will look dead after `probe_fail` rounds.
- **The refusal is only as strong as dnsmasq's server list.** The app installs
  no default server and no fallback; if you configured DNS servers on the router
  yourself (`list server` in `/etc/config/dhcp`), dnsmasq still uses those and
  names keep resolving — the app does not delete your configuration. The switch
  covers the resolver the app manages.
- **A fresh install is only refused once the watchdog has run.** The installed
  or refused resolver state lives in dnsmasq's own UCI, so it survives a
  reboot; the watchdog's first round is what writes it, and that round runs as
  the service starts — procd starts it at boot, and the package's postinst
  restarts it on install — not one `probe_interval` later. The window is the
  seconds before that, or however long the service is stopped by hand.
- **A connection without a DNS line cannot carry lookups.** With `dns_tunnel`
  on, that means the refusal above rather than a quiet fall back to the WAN; add
  a `DNS =` line to the paste, or turn the DNS fallback on.
- **Recovery is a restart.** A broken tunnel is taken down and brought up again,
  which briefly interrupts that interface. The endpoint name is resolved again
  on every restart, and if the WAN cannot resolve it at all the restart cannot
  help - the name stays as configured and the next round tries again.
- **Failover, not load balancing.** One tunnel carries the policy at a time; the
  others wait in the egress order.
- **Address-only split routing.** Domain lists and the DNS hijacking they need
  were dropped on purpose (the firmware repository's design notes explain why).
  The page can look a pasted name up and put every address it currently has in
  the list - a dual-stack name yields both - but that is what the resolver
  answered at that moment, and a company with a CDN and rotating addresses will
  move out from under it.
- **DNS follows the tunnel, not the split list.** Lookups are all-or-nothing:
  there is no resolver per destination. A connection whose file had no `DNS =`
  line cannot carry them; with the DNS fallback off that means the refusal
  above, with it on they go to the normal resolver — either way the page states
  which one is in effect.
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
router: `node --test tests/js/parsers.test.mjs`. The harness does what LuCI's
loader does (drops the `'require …'` directives, passes the dependencies in),
so the same code the browser runs is what gets tested.

The watchdog's health model has a test suite that needs neither root nor a
router: `sh tests/run.sh`. It replaces `uci`, `ubus`, `awg`, `ping`, `nslookup`,
`dnsmasq` and the clock with fakes, then runs `failover.sh --once`, `dns.sh`,
`diag.sh`, `add.sh`, `apply.sh` and `link.sh` through probe hysteresis, backoff,
DNS states, manual disconnects and a moved endpoint. It also holds the two
failures that would be reported as "the UI broke my internet": an argument
`add.sh`/`apply.sh` must refuse before writing anything, and a resolver change
that leaves dnsmasq dead and has to be rolled back. CI runs both suites on every
push, and parses every script with `busybox ash` - dash accepts a few things the
router's shell does not.

## Licence

MIT, see [LICENSE](LICENSE). The image this package ends up in is an aggregate of
OpenWrt (GPL-2.0) and the packages it installs.
