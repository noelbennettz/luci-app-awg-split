# luci-app-awg-split

A LuCI page for AmneziaWG on OpenWrt. It sets up a tunnel and the routing that
goes with it from a single page: paste a `vpn://` link or an AmneziaWG `.conf`
file, press Add, and the tunnel is created, brought up, and listed.

## What it does

- **Add a tunnel.** Paste a `vpn://` link, or paste or drop a `.conf` file. A
  link that carries several servers is offered as a list to choose from; it is
  not reduced to the first one.
- **Route by destination.** A list of IPv4 and IPv6 addresses decides what uses
  the VPN. Optionally restrict that list to specific devices.
- **Fail over between tunnels.** Keep an order of connections; the first one
  that is working carries the traffic.
- **Stay connected.** A tunnel is brought back as soon as the WAN returns, the
  watchdog does not stretch its backoff through an outage, and the split list
  cannot leave by the WAN, including in the first second of a boot.
- **Diagnose a connection.** When a tunnel looks wrong, its row offers a
  *Diagnose* button that turns the facts into one sentence instead of a log
  hunt.

The page has three sections: **Connections** (paste, state, settings), **Split
routing** (destinations, the optional IPv6 guard, and the devices they apply
to), and **If the VPN drops** (connection order, the fail-closed choice, DNS,
and what happens when the WAN itself is gone).

The first connection starts in all-traffic mode, so the VPN works without a
second step. Later connections join the connection order.

## Screenshots

| Two connected tunnels | Split routing and connection order |
| --- | --- |
| ![Two connected tunnels](screenshots/connected.png) | ![Split routing](screenshots/split-routing.png) |

The page brings no palette of its own. Colours, fonts and borders come from the
active theme, so it looks native in all of them. The same page in three:

| bootstrap (dark) | material | openwrt-2020 |
| --- | --- | --- |
| ![bootstrap dark](screenshots/theme-dark.png) | ![material](screenshots/theme-material.png) | ![openwrt-2020](screenshots/theme-openwrt2020.png) |

The first is bootstrap's built-in dark mode. The other two need
`luci-theme-material` and `luci-theme-openwrt-2020` installed. Without them LuCI
uses bootstrap, and the page keeps the fallback theme's own look.

## Requirements

Runtime dependencies (`luci-base`, `luci-proto-amneziawg`, `pbr`) are declared in
the Makefile and installed with the package.

## Install in a firmware build

This repository is an OpenWrt feed: the package sits in `luci-app-awg-split/`,
so a build adds it with one `src-git` line instead of vendoring the sources.

```
src-git awgsplit https://github.com/noelbennettz/luci-app-awg-split.git;main
```

```
./scripts/feeds update -a
./scripts/feeds install -a
```

Then select `CONFIG_PACKAGE_luci-app-awg-split=y`. Because `src-git` follows the
branch, a firmware release records the commit it built from in its own
`SOURCES.txt`; pin with `;^<commit>` in the feed line if a build must stay on an
older UI.

The page is translated into Arabic, French, Russian, Simplified Chinese, Spanish
and Traditional Chinese; English is the source language and has no catalogue of
its own. `luci.mk` turns each directory under `po/` into a package
(`luci-i18n-awg-split-ar`, `-es`, `-fr`, `-ru`, `-zh-cn`, `-zh-tw`); installing
one adds this page's strings to that language in LuCI's *System → System →
Language* menu.

## How routing works

Split routing is decided by destination address. The page writes one `pbr`
policy, `awgsplit_main`, from the lists on the page; the addresses in the list
are what routes, not a DNS lookup, so nothing depends on which resolver a
client uses. This is why the split list holds addresses and refuses domain
names: an nft rule on an address is right every time, a domain rule is right
only when a client happened to resolve it the way the rule expects.

If a name has to be routed, the page offers to resolve it on the WAN and put the
addresses in its place, including every address the resolver returned, so a
dual-stack name does not lose half its traffic. What is left in the box after
that is exactly what will be routed.

The policy can also be narrowed to specific devices (by source address), which
is how all-traffic mode becomes "everything for the TV only". An empty device
list is every device, which is pbr's own default.

The split list, not the file's `AllowedIPs`, decides what uses the VPN. The
first working connection in the connection order carries it.

## How failover works

A procd watchdog (`failover.sh`) runs a round every `probe_interval` seconds. A
tunnel counts as working when two things are true:

- its handshake is fresh (newer than `probe_stale`), and
- a probe sent into the tunnel comes back. The probe uses the connection's
  `DNS =` server: an ICMP echo first, then a DNS question when the kernel route
  really goes through that tunnel.

A tunnel that handshakes but forwards nothing is not working; after `probe_fail`
failed rounds it is demoted, and the page says "nothing is getting through"
instead of "Connected". A broken tunnel is restarted with exponential backoff,
and its endpoint name is resolved again first, so a server whose address moved
comes back without a new paste.

The first working connection in the connection order carries the policy. Only
one tunnel carries it at a time; this is failover, not load balancing. When
every tunnel is down, the switch on the page decides whether the listed
destinations are dropped (the default, `fail_open=0`) or allowed to use the WAN
(`fail_open=1`, the switch unticked).

A WAN outage is treated differently from a tunnel outage. `wan_up()` requires a
default route through something other than the LAN bridge - a router behind
another router sees a route on its LAN, and that is not its uplink - and the
watchdog does not count restart attempts while it is false. When an interface
comes up, `/etc/hotplug.d/iface/90-awgsplit` runs `failover.sh --wan-up`, which
forgets the outage backoff and runs a round at once. Without that, the backoff
built up during the outage would delay the reconnect by up to `recover_max`
seconds after the internet is already back.

A manual **Disconnect** is not undone by the watchdog: `link.sh` takes the
interface down and leaves a marker in tmpfs, which recovery respects until
**Connect** (or a reboot that clears tmpfs).

## How DNS works

The router's own name lookups can go through the tunnel that carries traffic.
The `DNS =` line of a pasted file is kept per connection and used while that
connection carries the policy.

The page shows two switches. *Use the VPN's DNS server* (`dns_tunnel`, on by
default) sends lookups into the tunnel. *Block DNS while the VPN is down*
(`dns_fallback=0`, on by default) keeps them there when no connection can
answer, so they fail instead of leaking. Unticking the second switch sets
`dns_fallback=1` and hands them to the normal resolver instead. This is
deliberately separate from `fail_open`: traffic may be allowed to fall back
while lookups are not, because a VPN that quietly answers name queries over the
WAN is a leak whatever the traffic does.

Two cases are worth knowing:

- **The endpoint name is always resolved by the WAN.** A connection may name its
  server instead of giving an address; that name cannot be looked up through
  the tunnel it is supposed to open. dnsmasq gets a per-domain forwarder
  (`/name/upstream`) that survives `noresolv`, and the watchdog asks the WAN
  resolvers directly. A phone client does the same before it connects.
- **A connection without a `DNS =` line cannot carry lookups.** With `dns_tunnel`
  on, that means the refusal above rather than a quiet fall back to the WAN.

If dnsmasq fails to start after a resolver change, every client on the LAN loses
name resolution. So `dns.sh` checks the daemon after the restart, puts the
previous state back if it did not come up, and the page reports the failure
instead of a "Saved." that is not true.

## On reboot

Two separate things decide what happens at boot:

| Question | Default | Where it lives |
| --- | --- | --- |
| Does a tunnel come up? | yes | `network.<name>.auto`; netifd treats a missing value as yes, and `add.sh` writes `1` |
| Does the failover watchdog run? | yes | `/etc/init.d/awgsplit`, enabled by the package's postinst |
| Can listed traffic leave by the WAN? | no | `/usr/share/nftables.d/ruleset-post/40-awgsplit-guard.nft`, loaded by fw4 at START=19 and on every firewall reload |

The guard chain covers the gap between fw4 (START=19), which loads pbr's saved
marking rules, and pbr itself (START=20), which installs the route table those
marks are supposed to use. It is one forward-hook chain that drops the listed
destinations and devices only when the packet would leave through a WAN device
(the `wan`/`wan6` configuration plus the default route); traffic through a
tunnel, or on the LAN, is untouched. That makes it independent of pbr: a stopped
or rejected policy cannot leak the list either. With `fail_open=1` the user
asked for the WAN, so the chain and the file are removed. Apply, *Connection
order* and a WAN interface coming up rewrite it, so the next boot and a changed
PPPoE device both match. The file lives under `/usr/share`, which a sysupgrade
does not back up; the package's postinst writes it again, and the first Apply
after an upgrade does too.

*Disconnect* is temporary on purpose: `link.sh` takes the interface down without
touching `auto`, so the tunnel is back after a reboot. To keep one down, open
*Settings* on its row and clear **Connect when the router boots**; the switch
writes `auto=0`, takes the interface down now, and the row says "not started at
boot" from then on. `boot.sh --name awg0 --off` does the same from a script.
Split routing itself is UCI, so it survives a reboot either way.

![The switch in the Settings fold](screenshots/boot-switch.png)

## After a sysupgrade

Everything the app owns is UCI: `network` (the connections, including their
`auto`), `awgsplit` (the split list, the connection order, the DNS switches) and the
`dhcp`/`pbr` entries it drives. OpenWrt's backup list is `/etc/config`, and a
package's files below it are treated as configuration, so a `sysupgrade` keeps
them; the helpers under `/usr/libexec` come back with the package, and there is
no second copy of the settings anywhere to lose. The watchdog's init script is
enabled by the package's postinst, so it is running again on the other side; its
first round re-installs the policy and the resolver state from the kept
configuration.

What does not survive is the runtime state in tmpfs (`/var/run/awgsplit`): the
manual-disconnect markers, the restart backoff and the probe verdicts. That is
the same promise *Disconnect* makes - it is temporary. A `sysupgrade -n` that
keeps nothing returns the app to its defaults.

## Settings

The page is the only thing that writes these, but they are ordinary UCI, so a
script can drive them too.

| Option | Default | Meaning |
| --- | --- | --- |
| `awgsplit.main.mode` | `split` | `split` routes only the list; `global` routes everything except the LAN. **Add** on an empty page writes `global` for the first connection |
| `awgsplit.main.iface` | — | the interface the last Apply pointed the policy at; `remove.sh` uses it to know whether a removed connection owned the policy. The live value is `pbr.awgsplit_main.interface`, which the watchdog rewrites on every switch |
| `awgsplit.main.fail_open` | `0` | when every tunnel is down: `0` drops the listed destinations (the page's *Block listed traffic while the VPN is down* is ticked), `1` lets them use the WAN |
| `awgsplit.main.block_v6` | `0` | `1` adds one fw4 rule that rejects LAN IPv6 to the WAN while the split list has no IPv6 destination. Ignored in all-traffic mode and with `fail_open=1` |
| `awgsplit.main.probe_interval` | `30` | seconds between watchdog rounds |
| `awgsplit.main.probe_stale` | `180` | a handshake older than this counts as dead; must exceed the tunnel's rekey time |
| `awgsplit.main.recover_after` | `60` | minimum seconds between two switches, so a flapping server cannot trigger a reload every round |
| `awgsplit.main.probe_fail` | `2` | probe failures in a row before a handshaking tunnel is treated as unusable |
| `awgsplit.main.probe_timeout` | `2` | seconds the ICMP/DNS probe may take |
| `awgsplit.main.recover_fail` | `2` | unusable rounds before the watchdog restarts a tunnel |
| `awgsplit.main.recover_first` | `15` | seconds before the first restart; doubles per attempt |
| `awgsplit.main.recover_max` | `300` | upper bound for that backoff |
| `awgsplit.main.dns_tunnel` | `1` | send the router's own name lookups through the tunnel that carries traffic (*Use the VPN's DNS server*) |
| `awgsplit.main.dns_fallback` | `0` | when no connection can answer lookups: `0` keeps them inside the tunnel and lets them fail (*Block DNS while the VPN is down* is ticked), `1` hands them to the normal resolver. Separate from `fail_open` on purpose |
| `awgsplit.rules.dest` / `dest6` | — | the IPv4 / IPv6 prefixes to send through the tunnel |
| `awgsplit.rules.src` / `src6` | — | the devices the policy applies to, by address or network; empty means every device on the network |
| `awgsplit.rules.via` | — | connection order; the first tunnel that handshakes and answers a probe wins |
| `awgsplit.dns_<iface>.server` | — | the `DNS =` line of the pasted file for that connection; used only while it carries traffic |
| `awgsplit.dns.epserver` | — | the per-domain forwarders that keep endpoint names resolvable while lookups are tunnelled; managed by `dns.sh`, not meant to be edited |
| `awgsplit.dns.iface` / `.server` / `.blocked` / `.prev_noresolv` | — | what `dns.sh` last installed (which connection carries the lookups, through which server, whether refusal is in force, and the previous `noresolv` so a rollback can put it back); internal state, read by `status.sh` and shown on the page |
| `pbr.awgsplit_main` | — | the policy the page generates; edit `awgsplit` instead |
| `network.awgsplit_dns<N>` | — | the host route to the resolver through the tunnel, managed by `dns.sh` |
| `/usr/share/nftables.d/ruleset-post/40-awgsplit-guard.nft` | — | the leak guard chain, written by `guard.sh --write` and loaded by fw4; not meant to be edited |
| `firewall.awgsplit_v6` | — | the IPv6 guard rule, present only while `block_v6=1` and a v4-only split list is applied |

The interfaces themselves stay in `/etc/config/network` with the protocol's own
`awg_*` options; the page does not keep a second copy of them.

## If it does not connect

Press **Diagnose** on the connection row. It answers one of: the router rejected
the settings (it quotes the reason), the server name does not resolve, nothing is
being sent (address or UDP port), sending but no answer (key or obfuscation
mismatch), or the interface never came up. The raw facts sit one click away and
are what to paste when asking for help.

## Development

The package is plain LuCI plus POSIX shell; there is nothing to compile locally.
For a fast loop, copy the files into a running router (or a VM booted from a
stock image) and reload `rpcd`/`uhttpd`.

Both test suites run without a router:

```
node --test tests/js/parsers.test.mjs   # the two page parsers
sh tests/run.sh                         # the shell helpers
```

`import.js` and `dests.js` are pure functions; the harness does what LuCI's
loader does (drops the `require` directives, passes the dependencies in), so the
same code the browser runs is what gets tested.

`tests/run.sh` replaces `uci`, `ubus`, `awg`, `ping`, `nslookup`, `nft` and the
clock with fakes, then runs the helpers through probe hysteresis, backoff, DNS
states, manual disconnects, a moved endpoint, a WAN outage and a returning WAN,
the leak guard, and the IPv6 firewall rule. It also holds the two failures that
would be reported as "the UI broke my internet": an argument `add.sh`/`apply.sh`
must refuse before writing anything, and a resolver change that leaves dnsmasq
dead and has to be rolled back.

CI runs both suites on every push and every week against upstream, parses every
script with `busybox ash` (dash accepts things the router's shell does not), and
tries every string through `msgfmt`.

## Repository layout

| File | What it is |
| --- | --- |
| `luci-app-awg-split/htdocs/.../view/awg-split/overview.js` | the single page: connections, split routing, the VPN-down card, diagnosis |
| `luci-app-awg-split/htdocs/.../awg-split/import.js` | `vpn://` and `.conf` parser; every error carries the line it came from, and `parseAll()` returns one result per server a link carries |
| `luci-app-awg-split/htdocs/.../awg-split/dests.js` | split-list parser: IPv4/IPv6 prefixes, rejects names on purpose; also the address check for a pasted `DNS =` line |
| `luci-app-awg-split/root/usr/libexec/awg-split/add.sh` | create an interface and peer from argv, validated before the first write; the name the client gave the server becomes the display name |
| `.../boot.sh` | the *Connect when the router boots* switch: writes `network.<name>.auto` |
| `.../label.sh` | the display name in *Settings*: writes `network.<name>.description`, not the interface name |
| `.../remove.sh` | remove an interface and its peer, and the policy that named it; the split list is kept |
| `.../apply.sh` | write the pbr policy from the page's lists, and the IPv6 guard rule when it is on. The page chooses which interface to name (connection order first, then health); `apply.sh` uses the one it is given |
| `.../set-egress.sh` | the connection order and the fail-closed choice, without touching the split list |
| `.../failover.sh` | procd watchdog: the first tunnel that handshakes **and** answers a probe wins; restarts broken tunnels with backoff; does not count an outage with no uplink; `--wan-up` clears the outage backoff and runs a round at once |
| `.../link.sh` | the row's Connect/Disconnect; a manual disconnect is not undone by the watchdog |
| `.../dns.sh` | send the router's own name lookups through the tunnel, block them when nothing can answer, roll back a change that kills dnsmasq |
| `.../guard.sh` | write the leak guard chain fw4 loads: listed traffic may not leave by the WAN |
| `.../common.sh` | what more than one helper needs: handshake health, the probe, endpoint re-resolution, runtime state, pbr's interface whitelist, whether an uplink exists; sourced, never run |
| `.../diag.sh` | facts only; the page turns them into a sentence |
| `.../resolve.sh` | turn the names a user pasted into the addresses the split list needs, asked of the WAN resolvers; one line per address |
| `.../status.sh` | is pbr running, how many destinations the policy has, whether pbr installed it, whether the router has an uplink, whether the resolver is inside the tunnel, which tunnels the probe demoted or the user switched off, and the numbers the rows show |
| `luci-app-awg-split/root/usr/share/rpcd/acl.d/` | the ACLs the page needs |
| `luci-app-awg-split/root/usr/share/luci/menu.d/` | the menu entry (*Network → AmneziaWG*) |
| `luci-app-awg-split/root/etc/init.d/awgsplit` | procd: keeps the watchdog running; enabled by the package's postinst |
| `luci-app-awg-split/root/etc/hotplug.d/iface/90-awgsplit` | an interface coming up asks the watchdog for a round with the outage backoff cleared, and rewrites the leak guard for the current WAN devices |
| `luci-app-awg-split/po/` | the translation catalogues and the `.pot` they were made from |
| `scripts/check-upstream.sh` | contract test: every upstream interface this app relies on, checked weekly |
| `tests/` | the shell-helper suite and the page-parser suite |
| `.github/workflows/validate.yml` | three jobs: the test suites, shellcheck and the translation/YAML gates, and the upstream contract test |
| `screenshots/` | the page and three themes |

## Limits

These are design decisions, not bugs.

- **Address-only routing.** Domain lists and the DNS hijacking they need were
dropped on purpose. The page can look a name up and put every address it
currently has in the list, but a CDN with rotating addresses will move out from
under it.
- **DNS is all-or-nothing.** Lookups follow the tunnel that carries traffic;
there is no resolver per destination.
- **Fail-closed DNS stops name resolution.** With *Block DNS while the VPN is
down* ticked (the default), a router whose tunnels are all down cannot resolve
names either. That is the leak-free choice. Untick it if the internet must stay
usable through an outage.
- **The IPv6 guard is all-or-nothing.** *Block IPv6 while only IPv4 is routed*
rejects every LAN IPv6 connection to the WAN, not just the listed destinations,
because the list has no IPv6 entry to match. It is off by default because a
household with native IPv6 may want that traffic outside the tunnel, and it is
ignored in all-traffic mode, where `::/0` is part of the policy.
- **The leak guard covers forwarded LAN traffic.** The router's own path is not
filtered: the endpoint name and the WAN resolver have to be reachable before any
tunnel can come up, so a rule there would lock the tunnel out of its own
bootstrap. Router-originated traffic to a listed destination is covered by pbr
once it is running, not by the guard.
- **The leak guard is fail-closed by design.** If pbr is stopped, crashes, or
rejects the policy, the listed traffic keeps being dropped instead of using the
WAN. That is the promise *Block listed traffic while the VPN is down* makes; to
get the WAN back, untick it or fix pbr. It matches the WAN devices only, so
LAN-to-LAN traffic - bridged or VLAN - is never touched. A secondary WAN that is
neither the default route nor named `wan`/`wan6` is not matched; the guard is a
safety net, not a full multi-WAN firewall.
- **The leak guard also matches the tunnel's own server address.** In
all-traffic mode the list is `0.0.0.0/0`, so a LAN client that connects to the
VPN server's public address is treated like any other destination; if pbr sends
it to the WAN (the usual case, because the endpoint is excluded from the
tunnel), the guard drops it. The router's own connection to the endpoint is not
affected: the guard only sees forwarded packets.
- **The refusal is only as strong as dnsmasq's server list.** The app installs no
default server and no fallback; DNS servers you configured yourself in
`/etc/config/dhcp` still resolve names. The switch covers the resolver the app
manages.
- **A fresh install is only refused once the watchdog has run.** The resolver
state lives in dnsmasq's UCI and survives a reboot; the watchdog's first round
writes it at service start, not one `probe_interval` later.
- **The probe needs something inside the tunnel.** It uses the `DNS =` server of
the connection. A file without a DNS line can only be judged by its handshake;
a server that filters both ICMP and its own resolver will look dead after
`probe_fail` rounds.
- **Recovery is a restart.** A broken tunnel is taken down and brought up again,
which briefly interrupts that interface.
- **Failover, not load balancing.** One tunnel carries the policy at a time.
- **Existing connections are not flushed.** After a switch, sessions already in
conntrack keep pointing at the old tunnel until they expire.

## Licence

MIT, see [LICENSE](LICENSE). The image this package ends up in is an aggregate of
OpenWrt (GPL-2.0) and the packages it installs.
