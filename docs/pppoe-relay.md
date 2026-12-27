# PPPoE pass-through (LAN↔WAN relay) — S6 and S9 cards

**English** | [Русский](ru/pppoe-relay.md) | [简体中文](zh-CN/pppoe-relay.md)

Clients behind the LAN port (port 2, `br-lan`) establish **their own** PPPoE sessions with
the operator—in parallel with the device's sessions (S2 card). The relay forwards
PPPoE frames at L2 between the client bridge and the provider port; it needs no NAT, addresses,
or routes.

**The relay is DISABLED by default** (`relay.enabled=0`)—S9 card. This was prompted by
live acceptance on 15.10.2026: with the relay enabled, a neighboring PPPoE client on the shared
WAN segment could not connect, and after the relay was disabled, only
rebooting the client helped (consistent with a session stuck on the BRAS without PADT). The cause
could not be proven at the time, and we do not attribute blame to the daemon—but the requirement
for safe coexistence on a shared segment remains: **an enabled relay
serves only sessions initiated from LAN and does not touch other PPPoE traffic on
the provider port**. This is enforced by the one-way WAN filter (§7)—without it,
the relay does not start at all (fail-closed).

## 1. Mechanism: pppoe-relay from the rp-pppoe package (not a bridge or ebtables)

The selected mechanism is the **stock `pppoe-relay` daemon** (the `rp-pppoe-relay` package from
`feeds/packages`, `net/rp-pppoe`, upstream rp-pppoe 4.0)—a relay agent per
RFC 2516: a userspace daemon that holds AF_PACKET sockets on two devices
and forwards discovery (`0x8863`) and session frames (`0x8864`) between them.
The engine (S2) only renders the configuration and manages the service;
the daemon itself is started by the package's procd script (`/etc/init.d/pppoe-relay`).

**Why not a `br-lan` + `eth0` bridge with an ethertype filter.** The
"bridge WAN and LAN, passing only `0x8863/0x8864`" option was rejected:

1. it merges the provider's L2 domain with the client segment. The S2 client segment
   is an L3 island: the device takes the `<IP/24>.1` address from the
   session on `br-lan`, runs the dnsmasq `clients` instance there, and maintains static ARP and
   `proxy_arp`. In a shared domain with the provider, these mechanisms begin to
   conflict with other ARP/addresses in the same /24;
2. MAC addresses: the bridge port and bridge receive one shared MAC (the kernel copies
   the bridge address to the port when it is added to the bridge)—for the provider and for LAN this is
   the same station, which breaks MAC bindings in both directions;
3. the ethertype filter itself would have to use bridge-netfilter, which
   is absent from the image and can only be enabled together with kernel options
   (`kmod-br-netfilter`/ebtables are not selected in the build), at the cost of
   additional kmods and restructuring `br-lan` (`br-lan` contains port
   `eth1`; a second bridge with the same port is impossible, so
   `/etc/config/network` for S1/S2 would have to be reworked—outside the card's scope).

**Why the relay coexists with our pppd (analysis of `src/relay.c` 4.0).** Our
S2 sessions and the relay operate on the same `eth0`; source inspection confirmed
there is no conflict:

| frame | what the relay does |
|---|---|
| our PADI/PADR (we are the "client" to the BRAS; it leaves `eth0` broadcast/unicast) | interface `eth0` is marked as the server side (`-S`, `clientOK=0`) → the frame is dropped with a syslog entry (`PADI packet ... not permitted`); nothing is sent to the network |
| PADO/PADS from the BRAS to our pppd | there is no `Relay-Session-Id` tag → the frame is dropped (the relay adds this tag only to its own PADI/PADR) |
| session frames `0x8864` from the BRAS to our pppd | the relay hash has no pair (AC MAC, session-id) → silently dropped; the source notes this with the comment "Someone could be running the client and the relay on the same box" |
| client frames from LAN | the relay adds a `Relay-Session-Id` tag (ifIndex + client MAC) and replaces the source MAC with the device MAC, maintaining its own session-id range: to the BRAS, the client session looks like a session from the device MAC (the client MAC is inside the tag, §6.1); to the client, the AC looks like the bridge MAC |

The flip side of this mechanism (a limitation, not a defect) is that
the relay is not a transparent bridge: see §6.

The only side effect for S2 is `PADI packet ... not permitted` /
`PADO packet ... does not have Relay-Session-Id tag` lines in syslog each time
our own sessions dial. This does not affect frame processing.

## 2. Configuration

Section in `/etc/config/pppoe-bridge` (**disabled by default**, S9 card). In
LuCI this is the "PPPoE Pass-Through" tab (S11 card): the `enabled` checkbox and the
`mac` client list; `wan_if`/`lan_if`/`maxsessions`/`timeout` are not edited there—
ports are inherited from `settings`, while the session limit and timeout retain
the engine defaults (they can still be edited in UCI):

```
config relay 'relay'
	option enabled '0'          # '1' — relay enabled (shipped default: disabled)
	option wan_if 'eth0'        # provider port (default: settings.wan_device)
	option lan_if 'br-lan'      # client bridge (default: settings.lan_device)
	option maxsessions '64'     # relayed session limit, 1..65534
	option timeout '600'        # session idle time, seconds: 30..86400
	# list mac '02:00:00:00:00:05'   # empty = all LAN clients
```

The default is also disabled in the engine itself (`PB_DEF_RELAY_ENABLED=0`): an operator
who deletes the option must not get an enabled relay. An explicit value takes precedence over
the default—`enabled 'yes'/'true'/'on'/anything except 0/no/false/off` enables
the relay (`config_get_bool` semantics).

What the engine does:

* `boot` (S18, `/etc/init.d/pppoe-bridge`)—reads the section, **generates**
  `/etc/config/pppoe` (the package's stock schema), and **installs the filters** (§4, §7):

  ```
  config pppoe_relay 'relay'
  	option pbridge '1'                # engine marker (do not touch other sections)
  	option enabled '1'
  	option maxsessions '64'
  	option timeout '600'
  	list server_interface 'wan'       # netifd interface name for eth0
  	list client_interface 'lan'       # netifd interface name for br-lan
  ```

  The section is strictly one-way: the server side is the provider port, and the
  client side is the client bridge. The generator does not and must not support
  `both_interfaces` mode (daemon `-B`, "accept clients from both sides"): with
  it, the relay becomes symmetric again. Test R17 guards this
  (`tests/relay-test.sh`).

  The stock init script obtains devices through `network_get_physdev device
  <interface>`, so raw `eth0` cannot be passed to it—the engine resolves the
  device to a netifd interface name using `/etc/config/network` (the
  `pb_iface_for_dev` function). If resolution fails (no interface has the
  device), the section is not created and a line explaining why is sent to syslog—
  otherwise the stock script would silently skip the section. If the one-way WAN filter
  or ACL cannot be installed, the section is removed—the stock init (S50) then
  does not start the daemon at all (§4, §7). `boot` itself does not start the service:
  the devices appear only after S20; startup is handled by S50 and hotplug.
* `start`/`reload`/`apply`—apply the configuration: install the filters (the
  one-way WAN filter, then the ACL—so the relay never operates without restrictions for even an instant),
  restart the service only if the instance command line changed
  (procd compares the instance itself), and start it if it is not running. Failure
  of any filter in fail-closed mode is visible in the `apply` return code (1);
  `start`/`reload` return 0—the S2 engine must complete in full, with the reason
  sent to syslog.
* `stop`—stops the service and removes both filters.
* hotplug (`99-pppoe-bridge`)—if the network recreates the interface that owns
  a relay port (`wan`/`lan`), invokes the same apply operation: relay
  sockets are bound to devices, so the relay must be restarted when they are recreated
  (and the filter rebuilt if the port MAC has changed).

Boot order: S18—configuration generation **and both filters** (the one-way WAN filter
§7, then ACL §4), S20—`network` (`eth0` and `br-lan` appear), S50—the
`pppoe-relay` daemon itself (procd, `respawn`), so by daemon startup the devices
already exist and the filters are installed. Without this, there would be a window between S50 and the first lan/wan event
in which the daemon would operate without restrictions; if a filter cannot be
installed, the section is removed and S50 does not start the daemon (§4, §7). The relay starts
enabled—but only if the operator enabled it: by default
`relay.enabled=0` (S9 card).

## 3. The `maxsessions` and `timeout` parameters

* `maxsessions` (pppoe-relay `-n`): limit on simultaneous relayed sessions;
  when exhausted, the relay replies to the client with PADS containing an error. The default is 64—
  a device with 1 GB RAM and one client-segment port; the daemon itself
  allocates ~150 bytes per session, so 64 provides ample headroom.
* `timeout` (`-i`): session idle time after which the relay sends PADT to both
  sides and closes it. Range 30..86400, default 600 (same as
  upstream). **0 is not supported**: in 4.0 it genuinely means "no
  timeout"—with `IdleTimeout = 0` no alarm is scheduled
  (`if (IdleTimeout) alarm(1)`, `relay.c:337`), `Epoch` does not advance, and the cleaner
  is not called (`if (IdleTimeout) cleanSessions()`, `relay.c:787`), so
  the session table is never cleaned. Clients that disappear without PADT (an unplugged
  cable, a powered-off router) accumulate up to `maxsessions`, after which
  the relay replies to new clients with PADS containing an error—a self-inflicted DoS.
  Zero is therefore replaced with the default and logged.

## 4. ACL: allowed client list (`list mac`)

An empty list (the default) means the relay serves all clients on the LAN port. If
a list is configured, PPPoE frames from other MACs must not reach the relay. Client
frames are addressed to the client bridge MAC and are therefore delivered by the kernel
**locally**—these are exactly what the relay's AF_PACKET socket reads. The `input`
chain of the nftables bridge family runs before this delivery
(`net/bridge/br_input.c`: `br_pass_frame_up` → `NF_BR_LOCAL_IN`), so the
engine installs the table:

```
table bridge pppoe_relay_acl {
	chain input {
		type filter hook input priority filter; policy accept;
		ether type { 0x8863, 0x8864 } ether saddr != { <allowed MACs> } drop
	}
}
```

* the rule affects neither frame forwarding between bridge ports (`forward`) nor
  other ethertypes—verified on a live 6.12 kernel (`tests/relay-netns-test.sh`,
  20 checks: frames from a foreign MAC in unicast/broadcast and both ethertypes
  are dropped before local sockets, allowed MACs pass, IPv4 is unaffected,
  reapplying the batch does not accumulate rules, and a malformed transaction
  is rolled back in full);
* the scope is local delivery on ANY device bridge (the rule has no
  `iifname`: in the bridge-family `input` hook, the input device is
  the bridge port rather than the bridge itself, so matching the bridge name would be fragile).
  In practice, this means PPPoE frames from MACs outside the list also do not reach
  local sockets on the mgmt bridge—there is no relay there, so the behavior is harmless;
  forwarding PPPoE frames between clients within LAN is not restricted;
* the table exists only with a nonempty list; with an empty list it is removed;
* reapplication is **one transaction** of `nft -f`: table and chain declarations,
  `flush chain`, and the rule. There is therefore no window in which "the table has been deleted but the rule
  has not yet been inserted" (the working path never deletes the table), no duplicate
  rules, and a failed batch does not change kernel state—the previous ACL
  remains active (verified with live nft, `tests/relay-netns-test.sh`).
  A separate `delete table` remains only for the "relay disabled",
  "list empty", and full engine stop (`/etc/init.d/pppoe-bridge stop`) states;
* no separate kmod is needed: bridge-family support is compiled into
  `nf_tables.ko` (`net/netfilter/nft_chain_filter.o`, `CONFIG_NF_TABLES_BRIDGE`),
  and this module is present in the image—it is installed by `kmod-nft-core` (a
  `firewall4` dependency). `build/verify_image.sh` checks for `nf_tables.ko` in rootfs;
* **fail-closed**: if either filter cannot be installed (no
  `nft`, a kernel without bridge or netdev family support, or no MAC on the provider port),
  the engine writes this to syslog, **removes the section** from `/etc/config/pppoe`
  (the package's stock init, S50, then does not start the daemon) and **does not start**
  the relay: it is better to relay nobody than to relay everybody or touch foreign traffic.
  This takes effect at boot (S18, before S50), not only on the first network
  event; `/etc/init.d/pppoe-bridge apply` returns 1 in this case—the failure
  is visible in the return code. Apply order is the one-way WAN filter (§7), then
  ACL, then the service, so the relay never operates without restrictions for even an instant
  (test R16 in `tests/relay-test.sh` guards the order).

## 5. Live on-device acceptance (checklist)

On the device (SSH through the management port, `10.67.0.1`):

```sh
# 0. Enable the relay (disabled by default, S9 card):
uci set pppoe-bridge.relay.enabled='1'; uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload

# 1. Configuration is rendered and the service is running:
uci show pppoe                                   # config pppoe_relay 'relay' + interfaces
/etc/init.d/pppoe-relay running                  # running
ubus call service list '{"name":"pppoe-relay"}'  # command line pppoe-relay -F -S eth0 -C br-lan ...
/etc/init.d/pppoe-bridge status                  # relay lines: enabled, interfaces, ACL, one-way WAN filter

# 1a. The one-way WAN filter is installed and uses the current port MAC:
nft list table netdev pppoe_relay_wan            # ether type { 0x8863, 0x8864 } ether daddr != <MAC> drop
cat /sys/class/net/eth0/address                  # the MAC in the rule must match this
#   if it does not match (for example, the network has not yet applied macaddr from /etc/config/network)—
#   refresh: /etc/init.d/pppoe-bridge apply (hotplug does the same on ifup wan)

# 2. Relay frames are visible on both ports (a client behind the LAN port dials):
tcpdump -i br-lan -e -n 'ether proto 0x8863 or ether proto 0x8864'
tcpdump -i eth0   -e -n 'ether proto 0x8863 or ether proto 0x8864'
#   expect: PADI (broadcast) on br-lan → PADI with a Relay-Session-Id tag on eth0
#            → PADO/PADS back to br-lan, then session 0x8864 in both directions

# 2a. Other PPPoE traffic on the segment is invisible to our relay (S9 card):
tcpdump -i eth0 -e -n 'ether proto 0x8863 or ether proto 0x8864'
#   frames from another client (on the segment) are visible in the DUMP but do not reach the daemon:
#   nft -a list table netdev pppoe_relay_wan shows counters only for our frames;
#   logread contains no relay lines about foreign MACs. With the relay running, another client
#   on the segment must be able to establish its session (laboratory scenario—§7).

# 3. Our own S2 sessions are not broken:
ifstatus wan1 | grep -E '"up"|"address"'
ip -4 rule show                                  # rules 2000+N are present
logread | grep pppoe-bridge                      # no relay errors

# 4. ACL (if list mac is configured):
nft list table bridge pppoe_relay_acl             # ether saddr != { ... } drop rule
#   control: a client outside the list dials—PADI must not appear on eth0
#   (the relay session log does not grow). Capture on the bridge PORT (eth1)
#   or on the client side: the drop occurs in the bridge-family input hook—before
#   the frame is passed to the bridge's local stack—so tcpdump on br-lan
#   will NOT see the blocked frame (verified in netns: tests/relay-netns-test.sh).
#   br-lan shows frames from allowed MACs and frames forwarded between bridge ports.

# 5. Disable the relay:
uci set pppoe-bridge.relay.enabled='0'; uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload
/etc/init.d/pppoe-relay running                   # inactive
nft list table bridge pppoe_relay_acl             # no table
nft list table netdev pppoe_relay_wan             # no table
```

Environmental limitations: client sessions are established by the clients' own
equipment (an ordinary router/PC with PPPoE), so the "live" check in item 2
requires a second PPPoE client behind the LAN port; without an operator (in a lab),
you can run `pppoe-server` on the peer PC—the relay does not care who replies
to PADI, provided the AC replies with a Relay-Session-Id tag (rp-pppoe
supports this). Item 2a requires one more PPPoE client on the WAN segment itself
(for example, a second PC with PPPoE through the same switch)—its session must
be established while the relay is enabled.

## 6. Known limitations and risks

1. **The relay is not a transparent bridge, but the client MAC is sent to the operator in a tag.**
   The relay replaces the Ethernet source address with the device MAC (`eth0`,
   `src/relay.c:1051-1054`), but adds a `Relay-Session-Id` tag to every PADI/PADR,
   whose payload contains the interface ifIndex and the client's
   Ethernet address (`src/relay.c:1030-1036`; length `MY_RELAY_TAG_LEN =
   sizeof(int) + ETH_ALEN`, `relay.c:72`). A BRAS that parses the tag sees the client
   MAC (RFC 2516 permits use of `Relay-Session-Id` on the AC) and
   can bind to it; a BRAS that ignores the tag sees only the device MAC.
   Thus a "plan ↔ client MAC" binding is no longer guaranteed—it depends on whether
   the operator looks inside the tag. The client's login and password are sent as usual—in PADR/CHAP.
   The "fully transparent" option—a bridge with an ethertype filter—was rejected for the
   reasons in §1.
2. **Client sessions consume line limits.** Client sessions and device
   sessions originate from one MAC and one PPPoE port: if the operator
   limits the number of sessions per MAC/line, the limit is shared. The upper limiter is
   `maxsessions`.
3. **Provider L2 noise does not enter LAN** (unlike a bridge): the relay
   forwards only PPPoE frames addressed to it or broadcast discovery frames.
   DHCP/ARP/STP from the provider segment are not visible on the client bridge.
4. **Pre-filtering is MAC-only** (§4). Within the list, the relay does not distinguish
   logins: any allowed MAC can dial any session.
5. **Idle timeout** (§3) can close a client's "live but silent" session:
   if the client sends neither LCP echoes nor data for longer than `timeout`, the relay removes
   the session. The 600-second default is well above typical LCP echo intervals
   (10–60 seconds).
6. **Syslog entries during S2 dialing** (§1, last paragraph) are noise, not an error.
7. **The filter excludes foreign traffic "by destination", not "by origin"** (§7):
   a frame addressed to our port's MAC reaches the daemon (this is what
   AC replies look like) and is processed by its logic. If another node on the segment
   addresses us directly with a correctly sized `Relay-Session-Id` tag and an
   `ifIndex` pointing to our client interface, the relay forwards
   that frame to LAN (verified in the laboratory, `tests/relay-wan-netns-test.sh`).
   This is no longer "we touch foreign traffic", but "we were addressed directly"; it can only be closed by
   patching the daemon (validating the tag against real sessions)—outside S9 scope.
8. **Infrastructure risk of a "stuck session" on the BRAS.** If a session
   (ours or a client's) terminates without PADT—an unplugged cable, power loss,
   `kill` of the daemon—the BRAS may retain it for the MAC/login until its own
   timeout, and redialing from the same MAC fails. This is behavior of
   external equipment, not our logic. The 15.10.2026 incident looked like
   exactly this (see the note at the beginning of the document): after the relay was disabled,
   connection succeeded only after the client was rebooted. To diagnose
   a "client cannot connect" complaint, inspect the BRAS session table by
   MAC/login, not only our frames.

## 7. One-way operation: filter on the provider port (S9 card)

**Requirement.** An enabled relay serves only sessions initiated from
LAN and does not touch other PPPoE traffic on the shared WAN segment (see the note at the
beginning of the document).

**What was wrong with the stock daemon.** `pppoe-relay` itself does not forward frames
from foreign MACs arriving from the provider: role checks (`clientOK`/`acOK`
per interface) and the destination check drop them (`relay.c:986, 1079, 1109, 1195, 1313,
1341`). But **the daemon's AF_PACKET socket sees all frames on the port**, regardless of
destination: the "foreign PPPoE is untouched" property relied on library logic rather
than the kernel. One path that had to be closed separately: a foreign PADO
(or PADS) with a `Relay-Session-Id` tag whose `ifIndex` points to OUR client
interface passes the `relay.c:1145-1158` check and is forwarded to LAN—so
a frame from another node reaches our client.

**What could and could not be reproduced (laboratory, netns).** Failure of another
client could not be reproduced. A one-off laboratory probe on the host (not included in the
repository; a three-netns setup with a BRAS emulator on AF_PACKET):
another client on the segment established its session both in the "correct" layout
(`-S <port> -C <bridge>`), in the reversed layout (`-S <bridge> -C <port>`), with `-B` on
the provider port, and with `-B` on both sides—in all four variants its
session was established. This is consistent with the cause of the 15.10.2026 incident not being
proven (note at the beginning of the document). The S9 one-way WAN filter is not a "fix for
a proven defect", but a safe-coexistence requirement: it makes
one-way operation a kernel property rather than a consequence of the daemon's role checks.

**How the filter works.** The engine installs a netdev-family table
with an ingress hook on the provider port (`pb_relay_wan_guard_apply`, table `netdev pppoe_relay_wan`):

```
table netdev pppoe_relay_wan {
	chain ingress {
		type filter hook ingress device "eth0" priority filter; policy accept;
		ether type { 0x8863, 0x8864 } ether daddr != { <port MAC>, <spoof MAC…> } drop
	}
}
```

The "allow" set contains the port MAC and the MACs of all spoof sessions (S10 card:
`client_mac_mode=1`, `docs/pppoe-engine.md` §12): their PPPoE frames are addressed to the client
MAC rather than the port, and without this an enabled relay would break such a session. The set
is built from the same engine plan (`pb_spoof_macs`) and rebuilt on every
relay apply; without spoof sessions, the rule is the same as before—one port MAC.

Only discovery/session frames addressed to the port's own MAC (or a spoof client MAC)
reach the local stack (the daemon sockets and the engine's pppd)—
that is, AC replies to our sessions (the relay replaces the source MAC with the port MAC,
`relay.c:1052/1168/1284`).
Foreign PADI/PADO/PADR/PADS and session frames with a foreign MAC never reach
the daemon socket at all—neither the relay, nor pppd, nor anything else on the device sees them.

Why allowing "by port MAC" drops nothing of ours: neither the engine's pppd
(`ppp-2.5.2`, `pppd/plugins/pppoe/discovery.c:116`—"h_dest != myEth → ignore")
nor the relay itself (`relay.c:882, 944, 1109, 1225, 1341`) accepts frames with a foreign
destination: AC replies are always addressed to this MAC.

Why the `ingress` hook, and why it is sufficient: the kernel executes it
before delivering the frame to sockets for a specific ethertype (`net/core/dev.c`:
`nf_ingress()` is called before `ptype_base` is processed), so the daemon's AF_PACKET socket
really does not receive the frame. Capturing the segment remains possible:
`tcpdump` listens with `ETH_P_ALL` and receives frames before the filter—this is deliberate
(otherwise incidents could not be analyzed).

There is no `egress` hook in the image at all (kernels are built without `CONFIG_NETFILTER_EGRESS`,
and `nf_register_net_hook` would return `-EOPNOTSUPP`), and none is needed: the relay's outbound stream
is always ours—`source` = port MAC, which is checked by packet capture in the netns test.
The required kernel options are enabled in the image: `CONFIG_NETFILTER_INGRESS=y`,
`CONFIG_NF_TABLES_NETDEV=y` (verified in `build_dir/.../linux-6.12.94/.config`).

**Order and fail-closed.** The filter is installed in `pb_relay_apply` and `pb_relay_boot`
before the ACL and before the service starts. If the filter cannot be installed (no
`nft`, or a kernel without netdev-family support) or the provider port has no MAC (the device
does not exist yet), the engine removes the section from `/etc/config/pppoe` and does not start the relay—
`apply` returns 1, with the reason in syslog (§4). The MAC is read from sysfs at apply
time; if the network later changes the port MAC (`option macaddr`), the lan/wan hotplug
rebuilds the rule (`pb_relay_iface_event` → `pb_relay_apply`)—the
checklist in §5 item 1a includes the check "MAC in the rule == port MAC".

**Evidence** (S9 card, all runs on the host's 6.12 kernel):

| check | what it does | result |
|---|---|---|
| `tests/relay-test.sh` (mocks) | generates the filter ruleset (R15), checks the "filter → ACL → service" order (R16), one-way section roles and absence of `both_interfaces` (R17), fail-closed on filter failure and missing MAC (R18), disabled default (R19), single-transaction reapplication (R20), the set with spoof MACs and its regeneration (R21, S10 card) | 147 checks, 0 failures |
| `tests/relay-wan-netns-test.sh` (live kernel, real `nft`, real daemon) | negative control: without the filter, a socket bound like the relay's SEES a foreign PADI/PADO/session frame; with the filter, it does not, while frames to the port MAC and IPv4 pass; reapplication and removal; the "another client on the WAN segment" scenario with real `pppoe-relay`: both its session and the session of the client behind LAN are established and exchange data; capture shows no frame with `source` = LAN client MAC on the segment, and all PADIs with a relay tag leave with our port MAC; step 8 (S10): without a spoof MAC in the set, BRAS replies do not reach macvlan; with it, they do, while foreign traffic is still dropped | 45 checks, 0 failures |
| same without the daemon binary | the scenario portion is skipped (SKIP); filter checks run | 33 checks, 0 failures, 1 SKIP |

Daemon for the scenario: `PB_RELAY_BIN=<path>` (a source build, e.g.
`PB_RELAY_TARBALL=<rp-pppoe-4.0.tar.gz>`), otherwise `pppoe-relay` is taken from
`PATH` (the `pppoe` package on the host system).

**The filter is not blind** (negative controls, tree copy + mutation):

| mutation | turns red |
|---|---|
| `drop` → `accept` in the filter rule | `relay-test` 2 FAIL, netns suite 4 FAIL |
| filter call removed from `pb_relay_apply` | `relay-test` 11 FAIL |
| filter removed from `pb_relay_boot` (S18) | `relay-test` 4 FAIL |
| `PB_DEF_RELAY_ENABLED=1` (default enabled again) | `relay-test` 2 FAIL |

**Why not ebtables/`-B`/a custom relay** (options 2 and 3 of the card): transparent
L2 pass-through requires a WAN↔LAN bridge—this merges the provider's L2 domain with
the client segment and breaks MAC bindings (§1, rejected back in S6);
a custom raw-socket relay means rewriting a security-sensitive daemon
without any gain. The filter (option 1 of the card) preserves the stock mechanism and makes
the one-way requirement a kernel property rather than daemon logic.

## 8. Card boundaries

S6 covered the mechanism, UCI section, init.d/hotplug, firewall behavior
(§4), and documentation. Card S3 did not describe LuCI forms for the `relay` section—
the relay switch appeared in S11: the "PPPoE Pass-Through" tab
(`luci-app-pppoe-bridge/htdocs/ru/luci-static/resources/view/pppoe-bridge/passthrough.js`,
docs/luci-plugin.md §2.3) edits `relay.enabled` and the `relay.mac` list, and
the stock "Save & Apply" applies them through the procd `config.change` trigger;
`wan_if`/`lan_if`/`maxsessions`/`timeout` are still edited in UCI. S9 covers
the one-way WAN filter (§7), the "disabled" default, and tests; patching the daemon itself
(closing "direct requests to us", §6 item 7) is outside the scope.

## 9. Built and verified image

Image with the relay (S6 card, branch `r2s-bridge/t_1fc908d6`):

```
build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz
build/out/openwrt-25.12.5-r2s-pppoe-bridge-s6.img.gz   (same build, readable name)
sha256 1182a4731fb2bb3d07b2a5048f3f68c4ec9a4dfe53163329a8c64608ff25798d
```

`build/verify_image.sh` on it: **all checks passed**. In addition to the standard checks,
it verified: `/usr/sbin/pppoe-relay` (aarch64, 0755), `/etc/init.d/pppoe-relay`
(0755) and the `S50pppoe-relay`/`K50pppoe-relay` symlinks, `/etc/config/pppoe`—the package
template without active sections, `nf_tables.ko` (bridge family for the ACL),
the `config relay` section enabled by default in `etc/config/pppoe-bridge`, and
`rp-pppoe-common`/`rp-pppoe-relay` 4.0-r2 packages in the build manifest (144 packages).

This is the historical S6 card image: its `relay` section is still **enabled** by
default and it has no one-way WAN filter. Validators after S9 expect the
opposite (`option enabled '0'` + filter), so on this image
`build/verify_image.sh` fails exactly on the S9 changes—this is expected.
The current image, sha256, and validator runs are in the S9 deployment card.

Relay logic was verified on the host: `tests/relay-test.sh`—141 checks (mocks of
`uci`/`nft`/service, R1–R20: section generation, ACL, one-way WAN filter,
fail-closed, default), `tests/relay-netns-test.sh`—20 checks on a live
6.12 kernel in netns (ACL behavior, idempotence of one nft batch, rollback of a malformed
transaction), `tests/relay-wan-netns-test.sh`—28 checks (one-way operation and
the "another client on the WAN segment" scenario with the real daemon). There is no S2 engine
regression: `tests/pppoe-engine-test.sh`—256 checks, 0 failures (the same run
as before the changes). The client-segment DHCP test (`tests/dhcp-netns-test.sh`)
requires dnsmasq 2.93 built on the host—it was not run in this run.
