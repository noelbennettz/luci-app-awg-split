# Security

## What belongs here

This repository is one package: a LuCI page, its shell helpers and its
translation. A report belongs here when the problem is in that code — for
example a pasted link that is written somewhere it should not be, a command that
is built from user input, a permission the page asks for and does not need, or
output that escapes into the DOM unescaped.

What does not belong here:

- **OpenWrt, LuCI, `pbr` or `kmod-amneziawg` themselves.** Report those upstream
  (openwrt/openwrt, openwrt/luci, mossdef-org/pbr, AmneziaVPN). The firmware
  repository that builds this package into an image has its own policy.
- **The VPN server you connect to.** That is yours or your provider's.
- **"The tunnel does not connect."** That is not a vulnerability; press
  *Diagnose* on the connection and paste what it says.

## How to report

Open a private security advisory on this repository (Security → Report a
vulnerability) rather than a public issue. Include the version you are running
(the commit is in `SOURCES.txt` of the firmware release), what you did, and what
you observed.

## What is maintained

The current `main` branch. There are no backports to older commits; the firmware
repository pins a commit per release, and a fix means a new release.

## Known, documented limits

These are design decisions, not vulnerabilities, and are listed so they are not
reported as such:

- Split routing is by address only. That is deliberate (see README).
- **A name typed into the split list is sent to the WAN resolver.** The list
  holds addresses; the page's `Look up names` asks the router's upstream
  resolvers what a pasted name is, which tells the network operator those names
  (and when they were looked up) exactly like any other lookup from this router.
  Nothing is looked up until the button is pressed, and the only thing that
  comes back into the list is the addresses the resolver answered with.
- The failover watchdog judges a tunnel by its handshake **and** by a probe into
  it (ICMP, then a DNS question to the tunnel's own resolver). A server that
  answers neither cannot be judged, and a connection whose file carried no
  `DNS =` line is judged by its handshake alone.
- DNS is all-or-nothing: every destination shares one resolver. With the tunnel
  DNS on and no fallback, a router whose tunnels are all down cannot resolve
  names either — that is the leak-free choice, not a bug.
- The page writes UCI and restarts `pbr`/the watchdog. It requires root on the
  router, like every LuCI page that changes network settings.
