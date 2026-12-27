# PPPoE→IP/DHCP Engine (S2 work item)

**English** | [Русский](ru/pppoe-engine.md) | [简体中文](zh-CN/pppoe-engine.md)

A client behind the LAN port receives **exactly the public IP of its PPPoE session**
via DHCP and accesses the provider network using that IP **without NAT**. The device is a
“half-bridge”: it removes the public address from the ppp interface, claims `<IP/24>.1`
on the client bridge, assigns addresses according to MAC bindings, and routes client
traffic by source IP. It uses the mechanics of the reference implementation
`github.com/arcboxlabs/pppoe-half-bridge` (AGPL) — **the code is our own**; only the
principles were taken from the publication (see `docs/research/landscape.md`, item 3).

Configuration decisions are in `docs/decisions.md` (2–4 sessions, LAN is a switch,
device↔session binding by MAC, management segment for management only).

PPPoE relay between LAN and WAN (clients behind the LAN port establish **their own**
sessions with the operator) is a separate mechanism on the same `eth0`, work items
S6/S9: disabled by default; when enabled, it serves only LAN-initiated sessions
(one-way WAN filter on the provider port) — `docs/pppoe-relay.md`.

Client MAC on WAN (S10 work item): a session can be established not with the port MAC,
but with the MAC of the bound client — through a macvlan interface `pvmacN` on top of
`eth0`; enabled per session (`option client_mac_mode '1'`), disabled by default —
§12.

## 1. Data flow

```
   provider (BRAS)
        │  N PPPoE sessions (RFC 2516) on one physical port
   ┌────┴───────────────────────────────────────────────┐
   │ eth0 → pppoe-wan1 (IP X1)   pppoe-wan2 (IP X2)     │
   │        │  addr flush: public IP removed from ppp   │
   │        │  ip rule from X1/32 → table 101           │
   │        │  ip rule from X2/32 → table 102           │
   │        │  (table contains: default dev pppoe-wanN) │
   │ br-lan ├── client 1 gateway: /30 neighbor in block │
   │  (eth1)│   (in net24 — X1/24.1)                    │
   │        ├── client 2 gateway: /30 neighbor in block │
   └────────┴───────────────────────────────────────────┘
        │  switch
     client MAC_A (DHCP → X1: /30 mask and neighbor gateway, provider DNS)
     client MAC_B (DHCP → X2: /30 mask and neighbor gateway, provider DNS)
```

* Client packets (source X1) go to table 101 → `default dev pppoe-wan1`.
* Return traffic arrives on `pppoe-wan1`, but address X1 has been **removed**
  locally → the kernel uses the connected route of the client subnet (`X1/30` in
  net30, `X1.0/24` in net24) → static ARP → delivery to the client. There is no NAT
  in either direction (`masq=0` in all zones).
* A client with an unrelated (unbound) MAC receives nothing: the client segment has
  no dynamic pool, only static assignments by MAC.

## 2. Session setup/teardown mechanics

Events are supplied by netifd: `/etc/hotplug.d/iface/99-pppoe-bridge` (variables
`ACTION` = ifup|ifdown|ifupdate|free, `INTERFACE` = session name, `DEVICE` =
`pppoe-<name>`; the address and DNS are not passed in the environment — the script
requests them from netifd through `ubus call network.interface.<name> status` +
`jsonfilter`).

On `ifup`/`ifupdate` (`pb_session_up`):

| # | Action | Command |
|---|---|---|
| 1 | remove the public IP from ppp (otherwise dst=X is delivered locally) | `ip -4 addr flush dev pppoe-wanN` |
| 2 | claim the client gateway address on the bridge | `ip addr replace <IP/24>.1/24 dev br-lan` |
| 3 | session route in its own table | `ip -4 route replace default dev pppoe-wanN table 100+N` |
| 4 | rule for the client source IP | `ip -4 rule del pref 2000+N`; `ip -4 rule add from <IP>/32 table 100+N pref 2000+N` |
| 5 | session state (`/tmp/pppoe-bridge/session.<name>`) | — |
| 6 | DHCP assignments for the client segment (+ lease bounce when the IP changes) | file `…/dnsmasq.clients.d/pppoe-bridge.conf`, instance restart |
| 7 | static ARP for the client (clients do not always reply to unicast probes) | `ip neigh replace <IP> lladdr <MAC> dev br-lan nud permanent` |
| 8 | MSS clamp according to tunnel MTU | dedicated `inet pppoe_bridge` table (see item 6) |
| 9 | asymmetric routing: loose `rp_filter`, `proxy_arp` | `/proc/sys/net/ipv4/conf/<if>/{rp_filter,proxy_arp}` |

On `ifdown`/`free` (`pb_session_down`), cleanup is performed in reverse: the rule is
removed by priority (and again by `from`+table), the table route is deleted, and the
`<IP/24>.1` address is removed **only if no other active session is using it**
(life within /24 continues through the neighboring device's address — during `ifdown`
of a session whose address is no longer needed by anyone, the orphan is removed); ARP
is removed, and DHCP assignments and MSS clamp are rebuilt without this session.

## 2.1 Reconnection after a link failure (protection against a BRAS ban)

With an incorrect password, pppd exits with code 19 (`AUTH_TOPEER_FAILED`), and without
throttling this turns into a stream of PAP/CHAP attempts to the BRAS — providers ban
the line for that. The intervals between attempts are controlled by the `redial_*` and
`lcp_echo_*` settings (table in §4); the engine mechanics are:

* the network learns about channel death from pppd: LCP echo every
  `lcp_echo_interval` seconds, failure after `lcp_echo_failure` consecutive misses.
  These two numbers go into the network UCI section as one option,
  `keepalive '<failure> <interval>'` — this is exactly the order in which they are
  parsed by `/lib/netifd/proto/ppp.sh` in the image
  (`lcp_failure=${keepalive%%[, ]*}`, `lcp_interval=${keepalive##*[, ]}`) and by the
  LuCI form (`write_keepalive` in `luci-proto-ppp`);
* after a failure, netifd restarts pppd **immediately**
  (`interface_handle_config_change` → `interface_set_up`, `autostart=1`). The engine
  receives the session hotplug event (`ifdown`/`ifup-failed`), determines the cause
  from netifd status (`ubus call network.interface.<session> status`, field
  `errors[].code`), and schedules a delay: an ordinary failure —
  `redial_holdoff`×2^(n−1), but no more than `redial_max_holdoff`; authentication
  failure — `redial_auth_holdoff`;
* while the delay is in effect, automatic setup is suppressed: the engine performs
  `ifdown` on the session, netifd clears `autostart` and stops dialing
  (`proto-shell.c: interface_set_down`). After an authentication failure, netifd also
  clears `autostart` itself — with `option authfail 1` in the section, `ppp.sh` calls
  `proto_block_restart` (`proto_shell_block_restart` = `autostart=false`), and this
  happens even before the engine makes its decision;
* when the delay expires, the engine brings up the session itself (`ubus call
  network.interface.<session> up`); successful setup (`hotplug ifup`) cancels the
  schedule and resets the failure counter;
* `USER_REQUEST` in `errors[].code` (this is how `ifdown` is marked, including our own)
  does not schedule a retry — the engine does not “poke” a session stopped by the
  administrator. The standard way to stop a session is `option enabled '0'` plus
  `reload`: then its state is removed and the scheduled delay is canceled.

The schedule lives in `/tmp/pppoe-bridge/redial.<session>`
(`REDIAL_FAILS/REASON/DELAY/UNTIL/TOKEN/PID`) — like the rest of the engine state, it
lasts until reboot — and is visible in `status`:

```
  пауза: wan1     причина auth повтор через 574 с (после него 600 с)
```

The delay is calculated from the session's own INITIAL delay, not from the global
setting: during a WAN flap all sessions fail simultaneously, and without staggering
their PADI would go out in one burst. The initial holdoff of session number i is
`redial_holdoff` + (i−1)×`redial_stagger` (the same number as the policy-routing
table); the formula, rationale for the step, and behavior during a flap are in §14.

After correcting the password, dial immediately without waiting for the delay:

```sh
/etc/init.d/pppoe-bridge reload     # reload/apply cancels the delay and dials
```

A special case is authentication failure **immediately after a channel failure**
(S18 work item): PADT did not reach the BRAS (it is a single frame, and on a dead link
it is not sent at all), the BRAS retains the old session and rejects the new login,
while the credentials are known to be correct — the session was working with them
moments ago. Such a failure is indistinguishable from an incorrect password by
code/text/timing, so the engine examines the context (a working session + a failure
not requested by us + unchanged credentials) and starts the delay at
`redial_stale_holdoff` (60 s), doubling it up to `redial_auth_holdoff`. An incorrect
password on a stable link still receives 600 s. The mechanics and limits are in §16.

Why not pppd `persist`: pppd has one delay of its own for all cases (`holdoff` works
only together with `persist`), whereas different behavior is needed for a channel
failure and an authentication failure. Therefore `holdoff` from the configuration
still reaches pppd (`ppp.sh` inserts it), but the engine controls the retry cadence.
The delay timer is a separate process (`sleep <delay>` followed by setup); it blocks
neither init.d nor hotplug.

Idempotency: addresses are set with `replace`, routes with `replace`, rules with
`del pref` + `add`; the state and dnsmasq file are rewritten in full, and dnsmasq is
restarted only when the contents change. A repeated `ifup` (netifd sends `ifupdate`
when the address changes) duplicates nothing — proven by test T6.

The session state (`/tmp/pppoe-bridge/session.<name>`) is the basis for leftover
cleanup, so `pb_state_read` first resets `PB_ST_*` and only then reads the file:
otherwise, if the state file were absent (a race where “netifd finished `ifup` before
hotplug wrote the state”; state lost), the variables would retain values from the
PREVIOUS read, and step 0 would remove the rule and route of another active session,
while that session's own state would diverge from reality (finding R1 of re-review
t_b6ce6e7a, check T21).

Rules and routes are removed **strictly by the full set of selectors**
(`from <IP>/32` + `table` + `pref`; route — `default dev <pppoe-N> table`), and
`pb_apply_all` first removes the state of sessions no longer present in the
configuration and only then re-establishes the surviving ones. Thus disabling one
session does not destroy another's rules: the departed session's `pref`/`table` are
immediately assigned to the next session in the list (`table = 100+N`,
`pref = 2000+N`, based on the enabled session number) — otherwise cleanup “by pref”
would delete the moved session's NEW rule, and `session.<name>` state would diverge
from reality (finding Ф3 of review t_f110959e, check T14).

If the session IP changes, the client lease is reset (bounce): the lease file is edited
**between** stopping and starting the dnsmasq instance (on stop, dnsmasq itself
overwrites the file with its leases), after which the client receives the new address
within ≤30 s (half of the 2m lease).

Together with the lease, the session's previous gateway address is removed from the
bridge when it differs from the new one (`old_gw != gw`). This covers not only a /24
change, but also an IP change **within** the same /24: with `…​.1 → …​.7`, the gateway
moves `…​.254 → …​.1`, and without removal the previous `…​.254` would remain orphaned
on `br-lan` — an address that DHCP could assign to another client (ARP conflict, the
session silently dies). The address is not removed if it serves as the gateway of
another active session (a neighbor in the same /24 works through the same `…​.1`) —
finding М1 of re-review t_b6ce6e7a, check T22.

## 3. Files (overlay `files/`)

| File | Role | Mode |
|---|---|---|
| `etc/config/pppoe-bridge` | UCI schema: `settings`/`session`/`binding` (item 4) | 644 |
| `etc/pppoe-bridge.example` | complete configuration example (two sessions, two clients) | 644 |
| `etc/config/network` | client bridge `br-lan` (eth1 port), `wan`=eth0, mgmt | 644 |
| `etc/config/dhcp` | dnsmasq instances `mgmt` and `clients` (item 5) | 644 |
| `etc/dnsmasq.clients.conf` | static part of client DHCP: `dhcp-ignore=#known` | 644 |
| `etc/config/firewall` | `forward lan→wan` (without NAT), DHCP in the lan zone, sessions in the wan zone | 644 |
| `usr/lib/pppoe-bridge/common.sh` | all engine logic (one implementation for init.d/hotplug/tests) | 644 |
| `etc/init.d/pppoe-bridge` | engine procd service (S8 work item): `start_service`/`reload_service`/`stop_service`/`status_service` + `config.change` trigger; network/firewall generation (S18, before netifd), rendering the relay section into `/etc/config/pppoe` + its ACL (S6, fail-closed), `apply`, `doctor` | 755 |
| `etc/hotplug.d/iface/99-pppoe-bridge` | session events (ifup/ifupdate/ifdown/ifup-failed/free) and redial decision | 755 |
| `etc/uci-defaults/80-pppoe-bridge` | first run: render sessions before netifd starts | 644 |

Scripts: `/bin/sh` (busybox ash), shellcheck-clean (`# shellcheck shell=busybox`;
suppressions only for intentional splitting on `IFS=.`).

On-device commands:

```sh
/etc/init.d/pppoe-bridge status     # sessions, bindings, established tunnels, relay
/etc/init.d/pppoe-bridge reload     # after editing /etc/config/pppoe-bridge
/etc/init.d/pppoe-bridge apply      # only apply to established sessions
/etc/init.d/pppoe-bridge doctor     # failure diagnostics (S8 work item, §11)
/etc/init.d/pppoe-bridge stop       # remove rules/addresses/assignments
```

### 3.1 procd service and the “Save & Apply” trigger (S8 work item)

The init.d script is a procd service (`USE_PROCD=1`), like the standard firewall
(fw4): the engine has no daemon of its own; the service object in procd is needed for
triggers.

* `start_service` — configuration rendering + application (same as `reload`); during
  the boot phase (S18, before netifd and firewall) — rendering only
  (`pb_boot_config`), since services that have not started yet have nothing to reload;
* `reload_service` — this receives the `config.change` trigger for the `pppoe-bridge`
  package (`service_triggers` → `procd_add_reload_trigger`): editing the configuration
  in LuCI + “Save & Apply” restarts the engine without a manual command (the
  `config.change` ubus event is sent by rpcd — the `uci` CLI cannot do this). A bare
  `uci commit` over SSH sends no events: after it, the engine is restarted with
  `/etc/init.d/pppoe-bridge reload` (or `reload_config`, `docs/flashing.md` §6);
* `stop_service` — `pb_teardown`; `status_service` — `pb_status`;
* `boot()` (S18) calls procd `start` so that the service and trigger are installed at
  boot rather than after the first manual `start`.

The `network` trigger is deliberately NOT subscribed: the engine itself generates the
`proto pppoe` sections in `/etc/config/network` (`pb_gen_network`), and subscribing to
`network` would close the loop `reload → pb_reload_config → uci commit network →
config.change network → reload`. Boot symlinks are unchanged: `S18` (before netifd
S20) and `K87`.

The host-side trigger check is `tests/procd-doctor-test.sh` (emulation of the procd
environment: service registration, trigger, running the trigger command, and checking
that the configuration was applied). On a live device, the trigger is checked during
on-device acceptance: edit a session in LuCI + “Save & Apply” — the session comes up
by itself.

## 4. UCI schema `/etc/config/pppoe-bridge`

```uci
config settings 'settings'          # all options are optional
	option wan_device 'eth0'    # provider port for PPPoE sessions
	option lan_device 'br-lan'  # client bridge (the <IP/24>.1 address is assigned here)
	option mtu '1492'           # session MTU/MRU and option 26 for clients
	option dhcp_lease '2m'      # client lease (dnsmasq minimum, see item 7)
	option proxy_arp '0'        # '1' — answer ARP for clients in the provider /24
	                            # (default '0': with it enabled, clients reject the address — §10)
	option addr_mode 'net30'    # client addressing mode: net30 | net24 | strict32 (§5.1)
	option redial_holdoff '5'   # delay before redialing, s (§2.1)
	option redial_max_holdoff '300'   # delay growth limit, s
	option redial_auth_holdoff '600'  # delay after authentication failure, s
	option redial_stagger '3'         # stagger between sessions' first retries, s (§14)
	option redial_stale_holdoff '60'  # short delay if failure arrives immediately
	                                  # after a channel failure; ×2 up to the auth delay (§16)
	option redial_stale_window '600'  # freshness window of the failure for this suspicion, s
	option lcp_echo_interval '20'     # LCP echo interval, s
	option lcp_echo_failure '5'       # missed LCP echoes before “channel is dead”
	option usb_mode 'rndis'     # S1 work item: USB emulation class of the management port
	option usb_serial '1'       # S1 work item: ACM console
	option inbound_mode 'all'   # S12 work item: inbound WAN→LAN — all | none | ports (§13)
	list inbound_port '5900'    # S12 work item: port/range, only with inbound_mode 'ports'

config session 'wan1'               # section name = session name = interface name
	option username 'login@provider'
	option password 'secret'
	option enabled '1'          # '0' — session is not established (default '1')
	option addr_mode 'strict32' # optional: overrides settings (net30|net24|strict32, §5.1)
	option client_mac_mode '0'  # '1' — PPPoE with the bound client's MAC (§12)

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'       # one MAC can correspond to this session
```

### 4.1 Names, types, and ranges (for the LuCI form, S3 work item)

All options are in the `settings` section except `addr_mode`, which can also be in the
`session` section (a per-session override). Out-of-range or non-numeric values do not
break the engine: it writes a message to syslog (tag `pppoe-bridge`) and uses the
default.

| Option | Type | Range | Default | Purpose |
|---|---|---|---|---|
| `addr_mode` | enum | `net30` \| `net24` \| `strict32` | `net30` | client addressing: /30 (gateway is the second usable address of the block, §5.1), /24 (gateway `<IP/24>.1`), or exactly /32 with a route via options 121/249 |
| `redial_holdoff` | int, s | 1..3600 | 5 | delay before retry after a failure; doubles after each failure (§2.1) |
| `redial_max_holdoff` | int, s | 1..86400 | 300 | delay growth limit (if less than `redial_holdoff`, `redial_holdoff` is used) |
| `redial_auth_holdoff` | int, s | 1..86400 | 600 | delay after authentication failure (pppd exit 11/19) |
| `redial_stagger` | int, s | 0..60 | 3 | stagger between sessions' first retries: initial holdoff of session i = `redial_holdoff` + (i−1)×`redial_stagger` (spreads PADI during a WAN flap; §14). `0` — no stagger |
| `redial_stale_holdoff` | int, s | 1..86400 | 60 | short delay when authentication failure arrives immediately after a channel failure (stale BRAS session); doubles up to `redial_auth_holdoff` (§16). An incorrect password on a stable link does not receive it |
| `redial_stale_window` | int, s | 1..3600 | 600 | how recent the channel failure must be to suspect a stale session; older than the window — ordinary `redial_auth_holdoff` (§16) |
| `lcp_echo_interval` | int, s | 1..3600 | 20 | LCP echo interval → `lcp-echo-interval` |
| `lcp_echo_failure` | int | 1..100 | 5 | consecutive missed LCP echoes → `lcp-echo-failure` |
| `mtu` | int | 576..1500 | 1492 | session MTU/MRU and option 26 for clients |
| `dhcp_lease` | string | — | `2m` | client lease (dnsmasq enforces a 2m minimum) |
| `proxy_arp` | bool | — | `0` | answer ARP for clients in the provider /24. Enabling it causes a DHCPDECLINE loop on clients (macOS) — see §10 and `docs/troubleshooting.md` |
| `wan_device` / `lan_device` | dev | — | `eth0` / `br-lan` | provider port / client bridge |
| `inbound_mode` | enum | `all` \| `none` \| `ports` | `all` | inbound WAN→LAN connections: all forwarding / denied / only ports from `inbound_port` (§13) |
| `inbound_port` | list: int \| `A-B` | 1..65535, A ≤ B | — (empty) | ports for `ports` mode; one `config rule` per entry, `proto` is not set → tcp+udp (§13) |
| `client_mac_mode` | bool, in the `session` section | — | `0` (disabled) | PPPoE session uses the bound client's MAC through macvlan `pvmacN` (§12) |

The S3 form must show `lcp_echo_*` and `redial_*` in one “reconnection” group: the
administrator configures them together. The network receives
`option keepalive '<lcp_echo_failure> <lcp_echo_interval>'` — the field order is
exactly this (`ppp.sh` and the LuCI proto-ppp form put the failure threshold first);
the form must not offer `lcp_echo_failure = 0` (disable liveness checking) — the engine
uses the default anyway because 0 is outside the range.

The engine renders enabled sessions into `/etc/config/network` as `proto pppoe`
sections on `wan_device`, adds them to `list network` in the firewall `wan` zone, and
considers only sections marked `option pbridge '1'` to be its own (unrelated sections
with the same name are left untouched). The `pppoe-<name>` device is created by netifd
(ppp.sh: `ifname "${proto}-${config}"`).

Value checks: session name — `[A-Za-z0-9_-]` **up to 9 characters** and not one of the
reserved names (`wan lan mgmt loopback globals`); MAC — strict pattern; invalid entries
are skipped with a message to syslog (tag `pppoe-bridge`).

The 9-character limit (rather than “up to 15”) comes from IFNAMSIZ: the session device
is named `pppoe-<name>` (ppp.sh: `ifname "${proto}-${config}"`), an interface name has
15 significant characters, leaving 6+9 for the name. pppd 2.5.2 silently truncates a
longer `ifname` through `strlcpy` (options.c: `req_ifname[IFNAMSIZ]`), after which the
engine cannot find the `pppoe-<name>` device, and two long sessions collapse into one
truncated name.

Usernames/passwords never appear on the shell command line — only in
`uci set network.<session>.username=<value>` (the value is passed to uci as an
argument; `eval` is not used). Parsing of `/etc/config/pppoe-bridge` is our own
(without `/lib/functions.sh`), but follows libuci rules: the value is in single quotes;
a quote inside the value is written as quote+backslash+two quotes. Fields in the
engine's internal formats (`.sessions.gen`, state) are separated by TAB, not `|`: a
provider username such as `login|domain` would otherwise be silently split at the
delimiter (finding Ф1 of review t_f110959e, check T12).

## 5. Client DHCP

The client segment is served by a **separate dnsmasq instance** `clients`
(`config dnsmasq 'clients'` in `/etc/config/dhcp`): `list interface 'lan'`,
`port 0` (we do not serve DNS — the client receives the provider DNS via option 6),
and a separate lease file `/tmp/dhcp.clients.leases`.

The instance configuration consists of three parts:

1. `prologue` — what the standard `dnsmasq.init` generates from UCI
   (`--interface=br-lan --bind-dynamic --port=0 --dhcp-authoritative …`);
2. `/etc/dnsmasq.clients.conf` — static configuration from the image:
   `dhcp-ignore=#known` (unrelated MACs are `ignored`);
3. `/tmp/dnsmasq.clients.d/pppoe-bridge.conf` — generated by the engine:

```
dhcp-option=26,1492                                   # client MTU = settings.mtu
dhcp-range=198.51.100.4,static,255.255.255.252,2m   # net30 (default): client /30 block
dhcp-host=02:00:00:00:00:05,198.51.100.5,set:pb_wan1
dhcp-option=tag:pb_wan1,3,198.51.100.6               # gateway — second usable address of the block
dhcp-option=tag:pb_wan1,6,203.0.113.53               # session DNS (usepeerdns)
```

In `net24` mode (§5.1), the same lines look as before — a /24 range and gateway
`<IP/24>.1`:

```
dhcp-range=198.51.100.0,static,255.255.255.0,2m      # net24: entire provider /24
dhcp-option=tag:pb_wan1,3,198.51.100.1               # gateway = <IP/24>.1
```

In `strict32` mode (§5.1), three more lines are added to the session record — the
client receives /32 and a default route:

```
dhcp-option-force=tag:pb_wan1,1,255.255.255.255      # client mask — exactly /32
dhcp-option-force=tag:pb_wan1,121,0.0.0.0/0,198.51.100.1   # RFC 3442
dhcp-option-force=tag:pb_wan1,249,0.0.0.0/0,198.51.100.1   # same for MS clients
```

`dhcp-range` with the word `static` is the only way to allow dnsmasq to serve static
assignments without creating a dynamic pool (man dnsmasq:
“…mode static … tells dnsmasq to enable DHCP for the network specified, but not
to dynamically allocate IP addresses: only hosts which have static addresses
given via --dhcp-host … will be served”). Without it, dnsmasq disables DHCP entirely —
verified on 2.93 (log “started … DNS disabled” and not a single DHCP event). A range
is declared for each unique client subnet (in net30 — for each /30 block, in net24 —
for each /24); dnsmasq itself sends the range mask to the client in option 1, so in
net30 the client receives exactly `255.255.255.252` (verified with a live `udhcpc` in
netns — scenario C8). The session tag carries options 3/6; dnsmasq itself sets the
`known` tag for MACs from `dhcp-host`.

Leases: `option dhcp_lease`, default `2m`. dnsmasq **enforces a minimum of 2 minutes**
(empirically: `60s` → assignment of 120 s, log “lease time 2m”) — therefore the
configuration contains the effective value rather than 60s from the work item.

### 5.1 Client addressing modes: `net30` (default), `net24`, `strict32`

The mode is set per device (`settings.addr_mode`) and overridden for an individual
session (`option addr_mode` in `config session`). Addressing is calculated by one
function, `pb_addr_plan` (common.sh): it is used both by session setup (address on
br-lan) and by the dnsmasq generator (network/mask/gateway of the assignment), so the
client assignment cannot diverge from the device address.

| Mode | Client receives | Gateway (device address) | Suitable for | Drawbacks |
|---|---|---|---|---|
| `net30` (default, S13 work item) | session IP with a `/30` mask | **second usable address** of the same /30 block | all DHCP clients, including macOS | the client address shares the /30 with a neighbor: two sessions in one block are incompatible; addresses `…​.0/…​.3` modulo 4 are served as net24 |
| `net24` | session IP with a `/24` mask | `<IP/24>.1` (for IP `…​.1` — `…​.254`, §7) | previous behavior, compatibility | the client considers the provider /24 on-link and ARPs for neighbors — with `proxy_arp=0`, communication with them is dead |
| `strict32` | exactly `/32` (option 1) | `<IP/24>.1`, route via options 121/249 | Linux (dhcpcd/systemd-networkd/NetworkManager), recent Windows | macOS parses 121/249 poorly; old Windows and some embedded clients do not support them |

**Why net30 (the net24 defect).** In net24, the client receives a /24 mask and
considers the entire provider /24 on-link: when accessing a segment neighbor, it ARPs
for it directly, and the device does not answer that ARP (`proxy_arp=0` — with `1`,
clients reject the assigned address due to an ARP conflict, on-device acceptance
15.10.2026). As a result, communication with neighbors in the provider segment is dead,
although they are reachable through the tunnel. `strict32` solves this problem (the
client does not know the /24), but runs into poor support for options 121/249 in macOS —
the primary clients. net30 covers both cases: the client and gateway are neighbors
within a /30, so the client ARPs only for the gateway, and everything else (including
neighbors in the /24) goes through it; the mask and gateway are delivered by ordinary
options 1 and 3, which any DHCP client understands.

**net30 mechanics.** A /30 block has four addresses: network, two usable addresses, and
broadcast. The client claims its session IP (it must be one of the two usable
addresses), and the device claims the second usable address of the same block:

```
Session IP 198.51.100.25 → block 198.51.100.24/30, device/gateway 198.51.100.26
Session IP 198.51.100.26 → block 198.51.100.24/30, device/gateway 198.51.100.25
```

The device assigns the gateway address with a /30 mask to the client bridge, dnsmasq
provides that /30 range (static) with the neighboring gateway, and return traffic uses
the connected route `198.51.100.24/30 dev br-lan` (static ARP for the client — as in
net24; only the mask changes). The routing policy (`ip rule from <IP>/32`) does not
depend on the mode.

**Edge cases (deliberate decisions).**

* **Address cannot be mapped into /30** — last octet `…​.0` or `…​.3` modulo 4
  (network address / broadcast address of its /30). Such an address cannot be assigned
  to a client with a /30 mask, so the session **is served as net24** (degradation,
  not rejection: otherwise a quarter of provider addresses would be left without
  connectivity). The reason goes to the log, to `addr.<session>` state, and to
  “Status”/`doctor`.
* **Two sessions in one /30 block** (the provider assigned `…​.25` and `…​.26` to
  different usernames): one session's gateway coincides with the other session's
  client address — ARP conflict, the session silently dies. The engine compares the
  planned gateway address and client address with the state of other active sessions
  (`pb_addr_conflict`) and **does not address the second** session (the first session
  established retains its address): the reason goes to the log, `addr.<session>` state
  = conflict, and a line in “Status”. After resolving the conflict, `reload` is
  required.
* **Mixed modes** (one session net30, another net24/strict32) — supported: there is
  no L3 conflict as long as one session's gateway address does not coincide with
  another session's client address (the same `pb_addr_conflict` check). Automatic
  degradation of an individual session to net24 also looks this way. The same gateway
  address with different masks (`.1/24` and `.1/30`) represents two different address
  entries: `ifdown` of one session removes only its own; the other remains.

**Changing the mode on a live session.** `reload`/“Save & Apply” → `pb_apply_all` →
`pb_session_up` recalculates the address according to the new mode: the old gateway
address (different mask or different address) is removed from the bridge, the new one
is assigned, the dnsmasq configuration is regenerated, and the client's server-side
lease is reset. The client itself renews an already issued lease no later than
`dhcp_lease` (default 2m) — the DHCP protocol cannot force this.

**Checks.** `tests/pppoe-engine-test.sh` — T46 (block calculation for all boundary
octets, device /30 address and mask in state, dnsmasq assignment, boundary IPs, mode
change on a live session with lease recalculation, two net30 sessions, conflict in one
/30 block, fallback to net24, mixed modes); `tests/dhcp-netns-test.sh` — C8 (live
`udhcpc` in netns receives mask `255.255.255.252` and the neighboring gateway, the
default route points to that gateway, the client pings the gateway, and the device
pings the client). Run of 18.10.2026 on dnsmasq 2.93 (image version): 498 and 71
checks, 0 failures.

`net24` is the previous behavior: the client receives the session IP with a /24 mask
and sees the entire provider /24 as its own (neighbors are emulated by `proxy_arp`,
§10). It is retained for compatibility: one session can remain on /24 while the others
operate in net30.

`strict32` is needed where /24 cannot be trusted or is occupied by unrelated addresses:
the client is assigned **exactly /32** (option 1 = `255.255.255.255`), and the default
route arrives via options 121 (RFC 3442) and 249 (MS) — both point to `<IP/24>.1`, the
device address on the client bridge. The device continues to claim `<IP/24>.1/24` — it
is needed both as the gateway (the client ARPs for this address) and as the return
connected route `X.0/24 dev br-lan` to the client. Option 3 remains in the assignment:
clients that ignore 121/249 will at least receive the gateway address.

Analysis of the variants on dnsmasq 2.93 (empirically, using the same binary as in the
image): dnsmasq syntactically accepts a range with a /32 mask but does not issue a
lease (“no address range available”); therefore the `dhcp-range` mask remains /24,
while option 1 carries /32 to the client — it overrides the range mask. Options
1/121/249 are issued through `dhcp-option-force`: otherwise a client that did not
request them in the parameter request list (for example, reduced embedded clients)
would be left without a default route — verified with an empty PRL. dnsmasq serves a
range with a /30 mask normally (verified on 2.93 with a live client, C8).

Clients that handle strict32: Linux clients (`dhcpcd`, `systemd-networkd`,
NetworkManager — they understand option 121 and install the route to the gateway as
“on-link” themselves) and recent Windows (they request 249). Clients that do not
understand 121/249 are left with a /32 address and option 3 and will not get online;
there is no clarity about them — the S2-ДОП work item explicitly states “old Windows —
do not understand; embedded — questionable”, so the mode is set **per session**
(`option addr_mode 'strict32'` in `config session`), while `settings.addr_mode` is the
default mode for sessions where it is not set. Real clients are in the QA list (§9.7).

Host check: `tests/dhcp-netns-test.sh` (scenario C6) — real dnsmasq 2.93 and `udhcpc`
in netns: the client receives `subnet=255.255.255.255`,
`staticroutes=0.0.0.0/0 <gateway>`, `msstaticroutes=0.0.0.0/0 <gateway>`, options
3/6/26, and actually pings the gateway; the `net24` control has none of those records,
and the mask is /24.

## 6. MSS clamp

Dedicated table (fw4 is not touched; the `wan` zone also has `mtu_fix 1`):

```
table inet pppoe_bridge {
	chain mss {
		type filter hook postrouting priority mangle + 5; policy accept;
		oifname { "pppoe-wan1", "pppoe-wan2" } tcp flags syn tcp option maxseg size gt 1452 tcp option maxseg size set 1452
	}
}
```

MSS is the payload **without** IP (20 bytes) and TCP (20 bytes) headers, so the limit
equals tunnel MTU − 40: at MTU 1492 this is 1452 (the value is calculated from
`settings.mtu`; at 1480 it is 1440). The `gt` threshold is intentional: MSS must not
be raised above what the peer advertised; only an excessively large value is lowered.
The previous version of the rule (`gt 1492` / `set 1492`) was dead for the typical
client MSS 1460 (MTU 1500), and when it did fire, it produced segments of
1492+40 = 1532 > tunnel MTU.

The alternative `set rt mtu` (as in fw4 `zone-mssfix`: the kernel `nft_rt.c` returns
`mtu − 40` according to the route) gives the same value but depends on the routing
table at processing time; the constant from `settings.mtu` is deterministic and matches
the MTU that the engine assigns to `proto pppoe` sections. The `wan` zone in fw4
retains `mtu_fix 1` (a second, independent clamp) — the dedicated table is needed as a
guarantee for engine devices (`oifname = pppoe-*`) and does not depend on firewall
edits. The table is rebuilt in full whenever the session set changes (idempotently).
There is no NAT/masquerading in the table.

## 7. Deviations from the letter of the S2 work item (each with evidence)

| S2 work item | Implemented | Why |
|---|---|---|
| “SIGHUP dnsmasq” after generating the file | restart only the `clients` instance (`/etc/init.d/dnsmasq stop|start clients`) and only when the contents change | SIGHUP does **not** re-read configuration files (man dnsmasq 2.93: “SIGHUP does NOT re-read the configuration file”); only `/etc/hosts`, `/etc/ethers`, `--addn-hosts`, `--dhcp-hostsfile/-dir`, `--dhcp-optsfile/-dir` are re-read. `dhcp-range` ranges cannot be placed in hostsdir/optsdir, so restarting the instance is the only reliable method. The instance starts/stops in ~0.3 s; the management segment is unaffected. |
| “session name — up to 15 characters” | 9-character limit (`pppoe-<name>` ≤ 15 = IFNAMSIZ−1) | pppd 2.5.2 silently truncates `ifname` through `strlcpy` (options.c: `req_ifname[IFNAMSIZ]`): the `pppoe-<long name>` device is truncated, `pb_apply_all` cannot find it, and two long sessions collapse into one name (finding Ф5 of review t_f110959e). Check — T15. |
| “client gateway = `<IP/24>.1`” | if the provider assigned the client the first address of the /24 (`X.Y.Z.1`), the gateway is `X.Y.Z.254` | otherwise the device address on `br-lan` would coincide with the client address from `dhcp-host`: ARP conflict, the session silently dies (finding Ф6). `.254` cannot coincide with the client address; `dhcp-option 3`, static ARP, and routing rules take the gateway from session state (already parameterized). Checks — T16 and C5 in the netns test. |
| “nft tcpmss clamp (MTU 1492)” | `tcp option maxseg size gt <MTU−40> … set <MTU−40>` (1452 at MTU 1492) | MSS is payload without IP/TCP headers: the previous “`gt 1492` / `set 1492`” did not fire for the typical MSS 1460, and when it did fire, it produced segments of 1532 > MTU (finding Ф4). Details — item 6. Check — T19. |
| option 26 for clients — hardcoded in `/etc/dnsmasq.clients.conf` | generated by the engine (`dhcp-option=26,$PB_MTU` from `settings.mtu`) | static 1492 did not track the MTU setting of 576..1500 (finding Ф8). Check — T17. |
| “hotplug by interface name” | process only our own sections: `network.<name>.pbridge=1` or `proto=pppoe` | hotplug is called on ifup of ANY netifd interface: an unrelated interface with a session's name (for example, an administrator's static interface on `br-admin`) would have its addresses `addr flush`ed, would receive a gateway address on `br-lan`, and routing rules (finding Ф2). Check — T13. |
| `/tmp/dnsmasq.d/pppoe-bridge.conf` | `/tmp/dnsmasq.clients.d/pppoe-bridge.conf` | the dnsmasq configuration directory in OpenWrt is per instance (`/tmp/dnsmasq.<name>.d`). A shared `/tmp/dnsmasq.d` would mean that `dhcp-ignore=#known` also reaches the mgmt instance, where the PC has no `dhcp-host` — the PC would stop receiving an address. |
| DHCP on br-lan in `/etc/config/dhcp` | same file, but in the `clients` instance; `config dhcp` sections are bound with `option instance` | the `config dhcp 'lan'` section with `ignore 1` from S1 (and any section without `instance`) applies to **all** instances (`filter_dnsmasq()` in `dnsmasq.init`) — without binding, it would disable DHCP for the client instance (`--no-dhcp-interface=br-lan`). Therefore the management instance is named `mgmt` and sections are bound to it. |
| “dhcp-ignore=#known” | `dhcp-ignore=#known` (as in the work item) + `dhcp-range …,static` | `#` is tag negation in dnsmasq (full form `tag:!known`); verified on 2.93: DISCOVER from an unrelated MAC → `ignored`. By itself, the protection rule is weaker than having no pool: ranges are `static` only. |
| “lease 60s” | `2m` (effective dnsmasq minimum) | 60 s is clamped by dnsmasq to 120 s — verified empirically on 2.93. |
| “holdoff: delay before retry” | `option holdoff` reaches pppd, but the engine controls retry cadence (`redial_*`, §2.1) | pppd has one delay for all cases (`holdoff` works only with `persist`), whereas different behavior is needed for a channel failure and an authentication failure. We do not enable `persist`: with it, pppd retries itself with a fixed `holdoff`, netifd does not see the failure, and the engine's decision (including `redial_auth_holdoff`) never takes effect. |
| “strict32: client gets /32” | the `dhcp-range` mask remains /24; option 1 carries /32 to the client | dnsmasq 2.93 syntactically accepts a range with a /32 mask but issues no leases for it (verified by a probe); option 1 overrides the range mask, and the `dhcp-range` mask/options 121/249 are issued with `force` so that a client without 121 in the PRL is not left without a route. |
| “hotplug handler verified behaviorally” | wiring is checked statically (T32), behavior — by engine calls (T28–T30) and probes | the build host has no netifd (and there is nothing with which to establish pppd sessions), so there is no way to check real `ifdown/ifup-failed/free` events; the script wiring is pinned down by string checks, engine decisions — by runs with ubus mocks, and the redial rules themselves are derived from the netifd/ppp.sh sources of the image versions. Real redial is in the QA list (§9). |
| network generation “uci-defaults or hotplug” | `etc/uci-defaults/80-pppoe-bridge` (first run) + `init.d` (boot, S18) + hotplug (session events) | uci-defaults runs only on the first boot; after configuration edits, sessions must be rendered again, so generation lives in init.d (boot/reload), while uci-defaults is retained for the scenario “SD card flashed with sessions already configured”. |
| `/etc/config/pppoe-bridge`: `config session 'wan1'..` | schema and templates in the file + complete example in `/etc/pppoe-bridge.example`; shipped `session[]/binding[]` are empty | “fresh device without sessions” is the S1 state, checked by `build/validate_overlay.py` (`session[]/binding[] должны быть пусты`); a device with an empty configuration = management without PPPoE. Sessions are added by the administrator (vim) or LuCI (S3 work item). |
| client port — `eth1` (S1) | `lan` = bridge `br-lan` with port `eth1` | the S2 work item refers to `<IP/24>.1 on br-lan`; the bridge provides a stable device name for addresses/ARP and headroom for future ports; nothing changes for future WiFi (it goes to mgmt, decision of 13.10.2026, item 5). |
| do not touch `build/` | `build/verify_image.sh` changed: new overlay files added to the `OVL` list, checks for `S18/K87pppoe-bridge` and mode `0755` for `etc/init.d/pppoe-bridge` added | the harness itself requires “every file from `files/` must be in OVL, otherwise the check goes blind” — without this, S2/S5 image acceptance would fail. Build logic (`build.sh`, `config.seed`, DTS patch) was not changed: packages `ppp`, `ppp-mod-pppoe`, `ip-full`, `nftables-json`, `dnsmasq` were already in the S1 seed. |

## 8. Host checks (without hardware)

```sh
tests/pppoe-engine-test.sh                    # engine logic on mocks (uci/ip/nft/jsonfilter)
sudo DNSMASQ=<dnsmasq> NFT=<nft> tests/dhcp-netns-test.sh   # DHCP/nft behavior on real binaries
```

`pppoe-engine-test.sh` replaces external commands with `pb_run_*` wrappers (mocks with
saved state), so it checks the engine logic itself rather than stubs: generation of
`network` sections for enabled sessions and its idempotency, the `wan` zone,
rules/addresses/ARP on `ifup`, **double ifup without duplicates** (acceptance
criterion), assignment strictly by MAC, IP change (rules updated, lease reset), full
cleanup on `ifdown`, absence of NAT, `sh -n`, and shellcheck. Additionally (findings of
review t_f110959e) — T12: username/password containing `|` and a quote pass into
`network` without distortion; T13: an unrelated interface with a session's name is not
processed; T14: index shifting does not destroy the surviving session's rules; T15:
name limit (IFNAMSIZ); T16: IP `…​.1` → gateway `…​.254`; T17: option 26 from
`settings.mtu`; T18: invalid DNS rejected; T19: MSS = MTU−40; T20: unique temporary
files (`.$$`). Re-review t_b6ce6e7a added three guards: T21 — loss of a session state
file does not destroy the rule and route of ANOTHER active session (hotplug race);
T22 — an IP change within the same /24 does not leave the previous gateway address
`…​.254` on the bridge (and does not remove the neighbor's address; the same invariant
is checked on `ifdown`); T23 — address `…​.255` (/24 broadcast) is rejected.

The S2-ДОП work item added T24–T32: T24 — `addr_mode` (no /32 options in the
assignment) and rejection of an invalid value with a log message; T25 — `strict32`:
option 1 = `255.255.255.255`, 121 and 249 point to the session gateway (and to `…​.254`
when the client IP is `…​.1`), option 3 and DNS are present, and the `dhcp-range` mask
remains /24; T26 — `session.addr_mode` overrides `settings.addr_mode` in both
directions, including a section with `option name`; T27 — the network section carries
`keepalive '<failure> <interval>'` (with a check that `ppp.sh` turns this into
`lcp-echo-interval 20 lcp-echo-failure 5`), `authfail 1`, `holdoff`; T28–T30 — redial:
delay on authentication failure, suppression of automatic setup (`ifdown`), a live
timer brings up the session exactly once, a hotplug burst does not move the deadline,
authentication failure extends an already scheduled delay, delay growth ×2 up to
`redial_max_holdoff`, `USER_REQUEST` and an already established session receive no
retry, disabling a session and `stop` cancel the delay and kill the timer; T31 —
`status`; T32 — the case “netifd did not accept the dial request” (the session is not
lost, the retry is scheduled again); T33 — hotplug-to-engine wiring.

The S13 work item added T46 (net30 mode): /30 block calculation for all boundary
octets (`…​.24` and `…​.27` cannot be mapped, `…​.25` → gateway `…​.26`, `…​.26` →
gateway `…​.25`, `…​.1` → `…​.2`, `…​.254` → `…​.253`), device address `/30` and
`PB_ST_PLEN` in state, `/30` range and neighboring gateway in the dnsmasq assignment
(options 1/121/249 are not forced), boundary client IP, new IP after dialing (previous
/30 removed, lease reset), mode change on a live session (`reload`: `…​.1/24` →
`…​.1/30`, dnsmasq restarted, lease reset), two net30 sessions simultaneously, two
sessions in the SAME /30 block (the second is not addressed, reason in log and status),
fallback to net24 for address `…​.100`, mixed modes (net30 + net24 on one device), and
one gateway address with different masks (`.1/24` and `.1/30`: `ifdown` removes only
its own entry).

The S16 work item added T47–T50 (WAN flap): T47 — generation of `option holdoff` with
a stagger by session number (`holdoff + (i−1)×redial_stagger`), number recalculation
when a session is disabled (like `table`/`pref`), `stagger 0` — no stagger, initial
delay limited by `redial_max_holdoff`, growth ×2 from the session's own delay, auth
delay also staggered; T48 — simulation of an `eth0` flap on a netifd mock: four
sessions fail together with DIFFERENT delays, automatic setup is suppressed for all,
and after carrier returns each dials exactly once at its own deadline, none is lost
(rules and DHCP assignments of all four), and the relay guard does not lose its table
during the flap; T49 — IP change after redial (S2 regression): the rule, ARP, DHCP
assignment, and inbound rule follow the new address, and the lease is reset; T50 —
negative control: `stagger 0` disables the stagger, an invalid setting produces the
default and a log entry, an unknown session is treated as the first, sessions do not
dial before their delay, and the auth delay is not shortened by the stagger.

Run of 19.10.2026 (S16 work item): **572 checks, 0 failures** — the previous 522
checks of S14+S15 plus T47–T50 (WAN flap: holdoff staggering, simulated `eth0` failure,
IP change after redial, negative control); `shellcheck` and `sh -n` over the overlay —
no findings. S16 negative control: replacing `pb_redial_base` (base without
`(i−1)×redial_stagger`, i.e. previous behavior) fails **16 checks** in T47/T48/T50
(holdoffs are not staggered, delays during a flap coincide, auth stagger disappears,
sessions dial before their delay) — the guards can go red.

The S18 work item added T52–T54 (“stale” BRAS session after a channel failure): T52 —
failure context (working session → failure → authentication failure) produces the
short `redial_stale_holdoff` delay instead of the auth delay, the ×2 ladder stops at
`redial_auth_holdoff`, successful setup clears the suspicion, and automatic setup is
suppressed; T53 — negative control: the session has never worked, the password was
edited after the failure, the failure is older than `redial_stale_window`, stop via
`USER_REQUEST`, invalid settings → full auth delay and defaults with a log entry;
T54 — flap of two sessions: short delays with staggering, marker in `status`/`doctor`,
dial exactly once each, and engine `stop` removes S18 state.

Run of 20.10.2026 (S18 work item): **641 checks, 0 failures**
(`tests/pppoe-engine-test.sh`); alongside it — `tests/procd-doctor-test.sh` 119/0 and
`tests/luci-app-test.sh` 180/0 (including comparison of pot with sources), `sh -n` +
`shellcheck -S warning` over `common.sh` and the test — no findings,
`build/validate_overlay.py files/etc/config` — OK (the shipped configuration with the
new options parses, `session[]`/`binding[]` are empty); netns suites on the same tree:
`tests/spoof-netns-test.sh` 30/0, `tests/relay-netns-test.sh` 20/0,
`tests/dhcp-netns-test.sh` and `tests/lan-flap-netns-test.sh` skipped (the tree has no
built dnsmasq binary — they are run on the image after the build). S18 negative
control: disable the `pb_stale_suspect` check in `pb_redial_schedule` (previous
behavior) — **10 checks** fail in T52/T54 (no short delay or ladder, no marker in
`status`/`doctor`), while T53 remains green: it checks precisely the cases where there
must be NO short delay, so the guards distinguish “suspicion triggered” from “no
suspicion” rather than stretching the answer.

Run of 18.10.2026: **498 checks, 0 failures** (`shellcheck 0.10.0 -x -S warning` over
all overlay scripts — 0 findings, `sh -n` busybox). Negative control (S2-ДОП work
item): the same checks on head `2fd44e9` (code before that work item) produce **67
failures / 256** — the guards can go red. In the S13 work item, negative control used
two replacements: default `net24` instead of `net30` in
`files/etc/config/pppoe-bridge` fails `build/validate_overlay.py`, and replacing the
gateway selection in `pb_net30` (always the first usable address of the block) fails
**12 T46 checks** (gateway, address on the bridge, option 3, “Status”).

`dhcp-netns-test.sh` takes the configuration generated by the engine itself and starts
real `dnsmasq` on the host (2.93 — the image version, built from
`dl/dnsmasq-2.93.tar.xz`) with a `udhcpc` client in a separate netns, while the MSS
clamp script checks real `nft -c`. Run of 18.10.2026: **71 checks, 0 failures** — the
bound MAC receives exactly the session IP with options 3/6/26, a 2m lease; an
unrelated MAC is `ignored`; a repeated lease gives the same address; two sessions in
different /24s on one bridge are each served in their own subnet (the wan2 client
receives 203.0.113.9 with gateway 203.0.113.1 and its session DNS); and the client with
IP `192.0.2.1` (last octet 1) receives gateway `192.0.2.254` — the device address, not
its own (C5). Scenario C6 (S2-ДОП work item) switches the engine to `strict32`,
restarts the dnsmasq instance (as the engine does on the device), and checks the live
protocol: `subnet=255.255.255.255`, `staticroutes` and `msstaticroutes` =
`0.0.0.0/0 <gateway>`, options 3/6/26 are present, a client with /32 and a route via
the gateway can actually see the gateway (`ping`), and a client with IP `…​.1`
receives a route to `…​.254`; in the net24 control (C1), the mask is /24 and there are
no 121/249 records. Scenario C8 (S13 work item) switches the engine to `net30`: real
dnsmasq 2.93 serves the `/30` range (static), live `udhcpc` receives
`subnet=255.255.255.252` and `router=…​.6` (the second usable address of the block,
not the client address), the default route points to that gateway, the client pings
the gateway, and the device pings the client at its address in the `/30` — the
assignment works in both directions. Scenarios C1–C7 (net24 control) set `addr_mode`
explicitly: the shipped default is `net30`.

The image with the engine was built and checked with the same harness (rebuild of
14.10.2026 after the S2-ДОП work item, `build/build.sh all`):
`build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz`,
sha256 `bf4fb421fdb8b7055384de586450752aa3134c79d774424c4cd64529c4649561`,
`build/verify_image.sh` — “все проверки пройдены” (57 checks, 0 failures): all overlay
files match `files/` byte-for-byte and by mode (including
`usr/lib/pppoe-bridge/common.sh` — the current version with redial and `addr_mode`),
symlinks `etc/rc.d/S18pppoe-bridge` and `K87pppoe-bridge` are present, the DTS patch is
in FIT (`usb@ff580000` — `peripheral`), and the package set is as in S1. Previous
images: `7a653e32…` and `d18690b9…` — before this overlay change (the first was an
intermediate rebuild run, the second corresponded to head `2fd44e9` of the S2-ФИКС-2
work item); even earlier, `38f43311…` corresponded to head `577fe14`.

## 9. What remains to be checked on hardware (QA/S5)

1. Provider BRAS: whether it allows N simultaneous sessions per line/MAC
   (risk from `landscape.md`, item 3.0).
2. Real clients (Windows/Linux/router): DHCP, acceptance of inbound connections,
   MTU/PMTU, provider /24 “neighbors” through `proxy_arp`.
3. Redial: IP change from the provider → client receives the new address within ≤30 s,
   logs contain no duplicate rules (`/etc/init.d/pppoe-bridge status`, `ip rule show`).
4. Disabling one session while the second is running: the second session's /24 does not
   lose its address, and the firewall zone is updated.
5. MSS clamp on a live tunnel (only syntax/kernel acceptance has been checked in
   tests).
6. Complete “2–4 sessions + switch” test bench (S5 — image acceptance).
7. `strict32` on real clients (S2-ДОП work item): Linux (dhcpcd/systemd-
   networkd/NetworkManager), Windows 10/11, “old” Windows, a router client, and one
   embedded client — check that the client receives /32 and the route (121/249), that
   it sees the gateway and external addresses, and that mixed mode (one session in
   `net24`, another in `strict32`) is served correctly.
8. Authentication failure on a live BRAS: incorrect password → the session does not
   dial more often than once per `redial_auth_holdoff` (the device syslog has no stream
   of PAP/CHAP attempts), and `status` shows the line “пауза … причина auth”; after
   correcting the password, `/etc/init.d/pppoe-bridge reload` dials immediately without
   waiting for the delay.
9. Channel failure by the provider: retry on a timer (`status` shows a “пауза” line),
   delay grows ×2 up to `redial_max_holdoff`, and the client returns without manual
   action; LCP echo with `lcp_echo_interval`/`lcp_echo_failure` does not break a live
   channel (compare with actual BRAS behavior: some shapers drop echo).
10. `net30` on real clients (S13 work item, default mode): macOS (primary client) and
    Windows — the client receives mask `255.255.255.252` and the neighboring gateway,
    sees the gateway and external addresses, and neighbors in the provider /24 are
    reachable through the gateway (in net24 they were dead); a mode change on a live
    session is picked up by the client no later than the lease expiry; two /30s on one
    bridge do not interfere with each other; address `…​.0/…​.3` modulo 4 is served as
    net24 (line in “Status”).

## 10. Limitations

* The addressing model is per session (§5.1): `net30` (default, S13 work item) — the
  client receives /30, and the device claims the second usable address of the block;
  `net24` — the previous /24 with gateway `<IP/24>.1`; `strict32` — /32 + route
  121/249. Calculation lives in one function, `pb_addr_plan` (internally —
  `pb_net30`/`pb_net24`), used by both session setup and the dnsmasq generator.
  Provider subnets with another mask (not derived from /24) will require further work.
  Coincidence of the device address with the client address is prevented: for IP
  `X.Y.Z.1` in net24, the gateway is `X.Y.Z.254` (item 7); in net30, it is the second
  usable address of the block. If one session's gateway address coincides with another
  session's client address (including two sessions in one /30 block), the conflict is
  caught by `pb_addr_conflict`: the second session is not addressed, and the reason is
  in the log/status (§5.1).
* The engine's internal formats (`.sessions.gen`, state files) are TAB-separated —
  control characters in the username/password are not supported (they do not occur in
  PPPoE credentials; quote and `|` are supported, see item 4).
* A session address with last octet `0` (/24 network address) or `255` (/24 broadcast)
  cannot be mapped into /24: a client with such an address cannot work (it is its own
  broadcast), so the session is not established, a message is written to syslog, and
  its record does not enter the client-segment DHCP configuration — otherwise an empty
  `dhcp-range` would break DHCP for all clients (re-review note t_b6ce6e7a, check T23).
  The provider does not assign such addresses; this is a degenerate case. In net30,
  addresses `…​.0`/`…​.3` modulo 4 are added to them (network address / broadcast
  address of their /30): the session is not rejected but served as net24 (degradation,
  §5.1).
* `proxy_arp` on the client bridge emulates a “shared /24” (the client sees neighbors
  on-link). **Default is `0`**: with `proxy_arp` enabled, the device answers ARP for
  other addresses in the provider /24, and the client (macOS) decides that its assigned
  address is occupied — a DHCPDECLINE loop, leaving the client without an address
  (on-device acceptance 15.10.2026, `docs/troubleshooting.md`). Enable only deliberately
  (`option proxy_arp '1'`). In `net30` mode, the client sees only its own /30 on-link
  (itself and the gateway); in `strict32` — only its own address — it will not see
  provider /24 “neighbors” at all (this is the price of strict mode); gateway
  `<IP/24>.1` lies outside the client /32, so the client DHCP stack installs the route
  to it itself (dhcpcd/systemd-networkd — “on-link”, Windows — via option 249). A
  client that does not understand 121/249 will remain with a /32 address and option 3 —
  it will not work: such clients must remain on `net24` (the mode is set per session).
* Retry delays (§2.1) and the failure counter live in `/tmp` and do not survive reboot:
  after reboot, netifd establishes sessions normally, and an incorrect password again
  hits `redial_auth_holdoff`. While the delay is in effect, automatic session setup is
  suppressed (`autostart=false` in netifd) — if the administrator needs to dial right
  now, use engine `reload`/`apply` (or manual `ifup <session>`).
* Management-segment traffic is not routed into sessions (decision of 13.10.2026,
  item 4): forwarding exists only for `lan→wan`.
* The device establishes N sessions and receives a default route in the main table
  (standard netifd behavior) — this is the device's own traffic (NTP); it does not
  affect clients: their routing is in separate tables 100+N.

## 11. Failure diagnostics (S8 work item)

The failure cause is visible without SSH archaeology — three entry points, all using
the same data:

1. **LuCI, “Diagnostics” tab** (`view/pppoe-bridge/diagnostics.js`): latest `logread`
   lines for tags `pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget`, engine
   status (`/etc/init.d/pppoe-bridge status`), session state (up/down, IP, cause of the
   last failure with human-readable text), relay and USB gadget state, and service
   registration in procd (whether the `config.change` trigger was installed, i.e.
   whether “Save & Apply” will work). Data is collected by the rpcd plugin (ubus method
   `pppoe-bridge.diagnostics`);
2. **CLI**: `/etc/init.d/pppoe-bridge doctor` — summary (sessions, bindings with
   leases, relay, last failure, log tail) with hints on where to look;
3. **`docs/troubleshooting.md`** — “symptom → cause → what to do” table based on
   on-device acceptance (decline loop, dhcp `parse error`, no power for USB-WiFi,
   RNDIS on macOS, etc.).

The cause token (`auth|timeout|peer|decline|dnsmasq|relay|device|none`) is calculated
by two implementations — `pb_diag_token` in `common.sh` (for `doctor`) and parsing in
the rpcd plugin (for the tab); `tests/procd-doctor-test.sh` guards parsing consistency
(the same log samples through both entry points) so that the web UI and SSH do not show
different causes.

## 12. Client MAC on WAN: macvlan spoofing (S10 work item)

A session with `option client_mac_mode '1'` is established **not on the provider port,
but on macvlan interface `pvmacN`** with the MAC of the client bound to that session.
The BRAS sees both discovery (PADI/PADR) and the session itself as coming from the
client device's MAC — as if the client were connected directly to the line. Alexander's
decision of 16.10.2026 — `docs/decisions.md`, item 11; motivation: each session has its
own MAC on WAN (bypassing provider limits on “sessions per MAC/port” and per-device
session accounting by the operator) and a fallback discovery demultiplexing path if the
BRAS mishandles multiple sessions from one MAC (Host-Uniq).

### 12.1 What is generated

For a spoofing session, `pb_gen_network` adds two sections to `/etc/config/network`
(**netifd itself** creates the macvlan declaratively — the engine does not run its own
`ip link add`):

```uci
config device 'pvmac1'          # name = pvmac + enabled session number (1..4)
	option pbridge '1'      # engine marker (unrelated sections are not touched)
	option type 'macvlan'
	option name 'pvmac1'
	option ifname 'eth0'    # settings.wan_device
	option macaddr '02:00:00:00:00:05'   # bound client's MAC

config interface 'wan1'
	option proto 'pppoe'
	option device 'pvmac1'  # instead of eth0
	...
```

Why this is sufficient (verified against the sources of the image versions and on a
live 6.12 kernel — `tests/spoof-netns-test.sh`):

* netifd (`devices/macvlan.c`: `system_macvlan_add` = `RTM_NEWLINK` + `IFLA_LINK` +
  `IFLA_ADDRESS`; mode not set → kernel default VEPA) creates macvlan on top of the
  provider port **before** establishing pppoe — the interface waits for the device's
  `DEV_EVENT_ADD`;
* `ppp.sh` (`proto_pppoe_setup "$config" "$iface"`) passes `nic-pvmac1` to pppd — pppd
  opens the PPPoE socket specifically on macvlan, so the source MAC of
  discovery/session frames is the client MAC;
* while macvlan exists, the kernel keeps the provider port in promiscuous mode
  (`dev_set_promiscuity` in `macvlan_open`), so BRAS replies to the client MAC reach
  macvlan (`macvlan_handle_frame` by destination), while the port's own PPPoE sockets
  ignore them (pppd: `h_dest != myEth`).

Name `pvmacN`: N is the session number among enabled sessions (the same as for table
`100+N` and priority `2000+N`), so the name is stable across regenerations and, with
≤4 sessions, no longer than 6 characters (IFNAMSIZ−1 = 15 — ample headroom). The
engine rejects session names beginning with `pvmac`: a network section with such a
name would overlap the device.

### 12.2 Validation: session states

The mode plan is calculated by `pb_spoof_plan` (`common.sh`) — the **single** source of
truth: sections are rendered from it, the MAC set for the relay guard (§12.6) is built
from it, and `status`/`doctor`/LuCI lines are produced from it. State of each enabled
session:

| State | When | Engine behavior |
|---|---|---|
| `ok` | mode enabled, exactly one binding, MAC is valid | renders macvlan and pppoe on it |
| `waiting` | mode enabled, no binding | session is **NOT established**; this is normal “waiting for binding”, not an error (there is no network section at all) |
| `invalid` | binding exists, but the mode is impossible with it | session is **NOT established**; reason is in syslog and state (`spoof.<session>`) |
| `off` | mode disabled (default) | ordinary session on the provider port |

Hard requirements (violation → `invalid`, session is not established):

* **exactly one binding** — `option client_mac_mode` is forbidden with multiple
  `config binding` sections for one session: it would be unclear whose MAC to use. In
  ordinary mode, a second binding is still simply ignored with a log message;
* binding MAC must be **unicast** (bit 0 of the first octet = 0), not broadcast
  (`ff:…`), not zero (`00:…`), and not the R2S's own MAC (`eth0`, `eth1`, `br-lan`,
  `usb0`, `br-mgmt`, as well as `wan_device`/`lan_device` from settings — the MAC is
  read from `/sys/class/net/<if>/address`);
* MAC must be **unique** among spoofing sessions. If one MAC is configured for two
  spoofing sessions, **both** are rejected (fail-closed): choosing the “first in the
  file” would be guessing.

A session in `waiting`/`invalid` receives no sections in `/etc/config/network`, so
netifd does not establish it; in addition, the engine does not schedule a retry delay
for it (`pb_redial_event` checks `pb_session_wanted`) and removes leftover
rules/addresses if it was previously established.

### 12.3 Changing the MAC binding on a live session

The MAC of a live macvlan cannot be changed, and when `macaddr` changes in the `device`
section, netifd recreates the device (`macvlan_reload` → `DEV_CONFIG_RESTART`) **only
after** the network reload — by that time pppd holds a socket on the deleted device.
Therefore `pb_reload_config` (the common path for LuCI “Save & Apply” through the procd
trigger and for `vim` + `reload`, §3.1) performs an explicit restart:

1. `pb_spoof_reset_plan` finds sessions whose device/MAC will diverge from the plan
   (binding changed, mode enabled/disabled, the session set shifted the `pvmacN`
   number, session stopped being established);
2. **before** regeneration — `ifdown` the session (netifd clears `autostart`);
3. `pb_gen_network` rewrites `config device` (new MAC) and the interface's
   `option device`; `network reload` — netifd recreates macvlan;
4. **afterward** — `ifup` for sessions that should be established.

The `ifdown → network reload → ifup` order is guarded by
`tests/pppoe-engine-test.sh` (T37) and `tests/procd-doctor-test.sh` (P3б); the kernel
behavior (recreated macvlan with a new MAC actually establishes the session) is checked
by `tests/spoof-netns-test.sh`. If nothing changed, reload does not touch the session.

### 12.4 Other edge cases

* **Deleting a binding** (or moving it to another session) → the session is brought
  down, state becomes “waiting for binding”, the macvlan section is removed, and no
  retry is scheduled.
* **Client offline / lease expired** — the session is **NOT touched**: a binding is an
  administrative entity and does not depend on the client being online. `doctor` shows
  this as the warning “привязанный MAC не виден в арендах”.
* **Client changed its MAC** (randomization on a phone/laptop): the binding points to
  the old MAC → the session continues to work with the **old** MAC on WAN, and the
  client with the new MAC receives no IP (binding mismatch) — S2 behavior, not a
  regression. `doctor`/“Diagnostics” show an unknown-MAC warning.
* **PADT/failure from BRAS** — ordinary pppd redial on the same macvlan: MAC and device
  do not change, recreation is unnecessary, and `redial_*` (§2.1) works as for an
  ordinary session (T42).
* **Boot** — `device`/`interface` sections are rendered in `pb_boot_config` (S18,
  before netifd S20); netifd creates macvlan and pppoe in the normal order — no races.
* **Mixed mode** — ordinary sessions remain on `eth0` and work in parallel with
  spoofing sessions (`eth0` being in promiscuous mode because of macvlan disturbs no
  one: the port's pppd filters frames by destination); DHCP/L3 are unchanged.
* **L3 is unchanged**: DHCP assignment, policy routing `/32`, MSS clamp, and
  `addr_mode` are the same; the client on LAN uses its real MAC on `br-lan`, and the
  spoof MAC lives only on the port's macvlan (the L2 segments are not connected).

### 12.5 Relay guard (S9 ↔ S10 collision)

The relay one-way WAN filter (§ “Guard” in `docs/pppoe-relay.md`) is executed by an
**ingress hook on the provider port** — that is, before frames are delivered to
macvlan. While the rule contained only the port MAC, BRAS replies to the spoofed client
MAC were dropped, and **an enabled relay broke the spoofing session**. Therefore the
“allow” set is built from the same mode plan:

```
add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } \
	ether daddr != { <port MAC>, <MAC spoof1>, … } drop
```

The set is rebuilt every time the relay is applied — that is, on engine `reload`
(binding edits) and on network events; an empty spoof-MAC list produces the previous
form of the rule (one port MAC). Checks: `tests/relay-test.sh` (R21); live kernel —
`tests/relay-wan-netns-test.sh` (step 8: without the spoof MAC, frames to the client
MAC do not reach macvlan; with it, they do; unrelated traffic is still dropped; in the
scenario with the real daemon — “все трое живы”).

### 12.6 Diagnostics

* `status` (CLI and “Status” tab): a spoofing session has the line
  `WAN-MAC <mac> (macvlan pvmacN)`; one waiting for a binding — “ждёт привязки”; a
  rejected one — “отказ валидации (<reason>)”;
* `doctor` (CLI) and the “Diagnostics” tab: macvlan state (device present/absent),
  match between the macvlan MAC and the binding MAC (via sysfs), and the warning
  “привязанный MAC не виден в арендах”;
* mode state is stored in `/tmp/pppoe-bridge/spoof.<session>` (`SPOOF_STATE`,
  `SPOOF_MAC`, `SPOOF_DEV`, `SPOOF_REASON`) — the rpcd plugin reads it as-is; there is
  no second copy of validation in ucode;
* “Diagnostics”/`doctor` do not replace the failure cause: `invalid` is a configuration
  rejection (visible even without the log), while `waiting` is normal waiting.

### 12.7 Checks

| Check | Coverage |
|---|---|
| `tests/pppoe-engine-test.sh` T34–T44 | section generation, all prohibitions, “waiting for binding”, changing/deleting a binding and disabling the mode on a live session (ifdown→reload→ifup order, `device` returns to the provider port), offline client, mixed mode, relay guard, failure/redial, `pvmacN` name, status/doctor |
| `tests/spoof-netns-test.sh` | live kernel: macvlan from the generated section, PPPoE frames with the client MAC (BRAS log + tcpdump), ordinary session alongside it, MAC binding change |
| `tests/relay-wan-netns-test.sh` step 8 | guard with spoof MAC: BRAS replies reach macvlan, unrelated traffic is dropped |
| `tests/relay-test.sh` R21 | regeneration of the guard set when a binding is changed/removed and the mode is disabled |
| `tests/dhcp-netns-test.sh` C7 | DHCP is unchanged: the spoofing session's client receives its session IP |
| `tests/luci-app-test.sh`, `tests/luci-views` | plugin returns `client_mac_mode`/`spoof`; tabs display WAN-MAC, “waiting for binding”, and rejection |
| `tests/procd-doctor-test.sh` P3б | “Save & Apply” (procd trigger) renders macvlan and restarts the session |
| `build/verify_image.sh`, `build/build.sh`, `build/config.seed` | `kmod-macvlan` in the image (macvlan.ko) |

### 12.8 Limitations

* The client MAC is **visible to the provider on WAN** — this is the purpose of the
  mode; in the client segment (`br-lan`), the client still uses its own MAC, and the L2
  segments are not connected.
* The mode does not “hide” the client from the operator and does not change RADIUS
  accounting: from the BRAS perspective, this is a device with the client MAC.
* One MAC — one spoofing session (uniqueness); one client cannot serve two spoofing
  sessions.
* The macvlan MAC can be changed only by recreating the device — therefore changing a
  binding always restarts the session (a short interruption, new IP — the normal IP
  change path from §2).
* The kernel must support macvlan (`kmod-macvlan`, present in the image); the target
  kernel is built without `CONFIG_MACVLAN`, so the module is mandatory.

## 13. Inbound WAN→LAN forwarding by MAC bindings (S12, S15 work items)

### 13.1 Why

The device is a transparent bridge: the client receives the public session IP and is
responsible for its own firewall. While forwarding was only `lan→wan`, this
“transparency” was one-way: client outbound connections worked, but **inbound
connections to its public IP** (VNC/SSH/web, ping) were blocked by the `wan` zone
policy (`forward REJECT`). `conntrack established/related` covers only replies to flows
initiated by the client. The defect was exposed by on-device acceptance on 17.10.2026
(nothing worked from outside).

The S12 work item made forwarding configurable, but GLOBALLY (`settings.inbound_mode`
for the entire device). During on-device acceptance, Alexander pointed out the
mismatch: there are multiple clients with different policies — one needs only VNC,
another needs full access. The S15 work item moved the setting into EACH binding
(`docs/decisions.md`, item 14).

### 13.2 Schema

The policy lives in the `config binding` section of `/etc/config/pppoe-bridge`:

```uci
config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'
	option inbound_mode 'ports'     # all (option absent) | none | ports
	list inbound_port '5900'         # port or range '8080-8090'
	list inbound_port '22'
```

| Option | Type | Value | Behavior |
|---|---|---|---|
| `inbound_mode` | enum | `all` (option absent) | client is accessible from outside on any port and protocol — previous bridge behavior, rule with `proto 'all'` |
| | | `none` | binding has no rule: new inbound connections are denied; only replies to the client's outbound flows pass |
| | | `ports` | one `config rule` per `inbound_port` entry (tcp+udp) |
| `inbound_port` | list | `1..65535` or `A-B` | read only with `inbound_mode 'ports'` |

No `inbound_mode` = `all` (compatibility: a configuration manually edited before S15
behaves as before). An empty `inbound_port` in `ports` mode means “inbound connections
denied” (equivalent to `none`) — the engine logs this but does not reject the policy:
an empty list is a meaningful state.

### 13.3 What the engine generates

On every `ifup`/`ifupdate`, `reload`, and `boot`, `pb_gen_firewall` (common.sh) brings
`/etc/config/firewall` into line with the binding policies. A rule is created PER
BINDING and contains `dest_ip` = the public client IP of that session, so different
clients' rules do not overlap and their policies do not interfere with each other:

```uci
# binding A: inbound_mode 'ports', inbound_port '5900'
config rule 'inb_1_1'
	option name 'inbound-A-1'
	option src 'wan'
	option dest 'lan'
	option dest_ip '198.51.100.25'   # client A IP (session wan1)
	option dest_port '5900'
	option target 'ACCEPT'

# binding B: inbound_mode not set → all
config rule 'inb_2_1'
	option name 'inbound-B-1'
	option src 'wan'
	option dest 'lan'
	option dest_ip '198.51.100.9'    # client B IP (session wan2)
	option proto 'all'
	option target 'ACCEPT'
```

* Section name — `inb_<session number>_<rule number>`. The session number is its
  position among enabled sessions (like policy-routing `table`/`pref`), so names are
  stable across generations. This is the **engine's namespace**: it removes such
  sections when a binding disappears, a session goes down, or the port list shrinks.
* `option proto 'all'` is set only in `all` mode: fw4 parses `all` (`any`/`*`) as “any
  protocol” (fw4.uc `parse_proto`), so all ports **and ICMP** (ping) pass.
* In `ports` mode, `option proto` is **not set**: fw4 parses a `rule` without `proto`
  as `tcpudp` (`parse_rule`: `proto: [ "protocol", "tcpudp", … ]`, fw4.uc) and installs
  two rules — `tcp dport` and `udp dport`. This is exactly what an administrator means
  by “open port 5900”.
* Port/range normalization: surrounding whitespace is trimmed, leading zeros are
  removed (`' 022 '` → `22`), and duplicates are collapsed (one rule per unique
  port/range).
* The device itself is **not opened**: zone input policies are unchanged (`wan`
  REJECT, `lan` — DHCP only, `mgmt` — 22/80/443/DHCP). This concerns only forwarding
  to the client.

### 13.4 When rules appear and disappear

| Event | Engine behavior |
|---|---|
| session `ifup`/`ifupdate` (`pb_session_up`) | recalculates binding rules: `dest_ip` = new IP; if the configuration changed — `firewall reload` |
| session `ifdown` (`pb_session_down`) | no state → rules for this binding are removed |
| binding removal/disable (`reload`) | generation sees a binding without a session/without an IP → rules removed |
| `boot` (`pb_boot_config`, S18) | installs the `wan` zone and removes rules from the previous schema; binding rules appear on `ifup` (an IP is required) |
| engine `stop` (`pb_teardown`) | removes all `inb_*` and old `inbound_N` — no open rules remain |

Regeneration is idempotent: if nothing changed, `pb_gen_firewall` returns “изменений нет”
and the firewall is not reloaded.

A rule lives exactly as long as the client address lives. Freezing on an invalid policy
(§13.5) does not change this: `ifdown` and an IP change remove the rule **even for a
binding with an invalid policy** — otherwise the firewall would retain an `ACCEPT` for
a dead `dest_ip`, and after the provider assigned that address to another client, this
rule would bypass that client's policy.

### 13.5 Rejection of an invalid policy

Invalid values are **not replaced with defaults** — otherwise a typo would silently
open all inbound connections (`portz` → `all`) or close the client (`0` instead of a
port). Rejection applies **only to that binding**: no new rules are installed for its
policy, and active rules are not overwritten — but neither are they retained if the
client address is already gone. Freezing protects a rule only while the session is up
and the rule's `dest_ip` matches its current IP (`PB_ST_IP`): after `ifdown` or an IP
change, the rule is removed and no new one is installed (there is nothing valid to
install from a typo) — otherwise the firewall would retain an `ACCEPT` for a dead
address, and after the provider assigned that address to another client, it would
bypass that client's policy. Policies of other bindings are applied as usual. The
reason goes to syslog (tag `pppoe-bridge`) and is repeated in `status`/`doctor`:

| Value | Rejection reason |
|---|---|
| `inbound_mode 'portz'` | `inbound_mode 'portz' некорректен (all\|none\|ports) — привязка <mac> (сессия <name>)` |
| `inbound_port '0'` / `'65536'` | `inbound_port '…' некорректен (порт 1..65535 или диапазон A-B) — привязка <mac> (сессия <name>)` |
| `inbound_port '8090-8080'` | same (range start is greater than its end) |
| `inbound_port '22 23'` | same: an entry with an internal space is one entry, not two ports |
| `inbound_port '8080-'`, `'8080-8090-1200'` | same (truncated/extra hyphen) |

One invalid port invalidates the binding's **entire** policy (rather than the line
being “skipped”): the administrator must see that not a single rule was applied, not
assume the port is open. The `wan` zone list (`list network` with sessions) is
generated independently of inbound validity.

To inspect the result:

```sh
uci show pppoe-bridge | grep -E 'inbound_mode|inbound_port'
uci show firewall | grep 'inb_'
/etc/init.d/pppoe-bridge status | sed -n '/входящие/,/dnsmasq/p'
/etc/init.d/pppoe-bridge doctor | sed -n '/входящие/,/procd/p'
logread | grep 'входящий форвардинг'
```

`status` prints each binding's policy; `doctor` prints the policy **and actual rules**
(`dest_ip`, port, proto), indicating that there are no rules if the session is not up
yet.

### 13.6 Migration from the S12 schema

A configuration left over from S12 (`option inbound_mode` + `list inbound_port` in the
`settings` section) continues to work without edits:

* the old setting is read as a **deprecated default** for bindings without their own
  `inbound_mode` option; the binding's own option completely overrides the old setting
  (both the mode and the port list);
* a log line, a warning in `status`/`doctor`, and a warning on the LuCI “Bindings” tab
  are produced so that the setting is moved to bindings;
* old-schema `inbound_N` rules are removed by the engine on the very first generation;
* in-place migration (writing options into bindings on reload) is deliberately NOT
  performed: the engine does not edit the user configuration, and
  `settings.inbound_mode` is no longer shipped (guard `build/validate_overlay.py`).

### 13.7 Consistency and application

* **There is NO static `wan→lan` forwarding in the image.** Zone forwarding would
  allow ANY inbound traffic to ALL clients at once and would override the per-binding
  policy. Guard `build/validate_overlay.py` treats `wan→lan` forwarding as a build
  error, requires `lan→wan`, and forbids `settings.inbound_mode`/`inbound_port` in the
  shipped configuration. A `wan_lan` section left over from the previous schema or an
  old image is removed on the first generation.
* **Application** is standard: `Save & Apply` in LuCI (procd `config.change` trigger,
  §3.1), `uci commit` + `/etc/init.d/pppoe-bridge reload` over SSH, or device boot. The
  firewall is reloaded only if generation changed something.
* **LuCI** — “Bindings” tab: each binding has a mode list and a dynamic port list
  visible only in `ports` mode; the form validates ports using the same rules as the
  engine and shows a warning about the deprecated `settings.inbound_mode` setting
  (`docs/luci-plugin.md` §2.3).
* **Diagnostics** — the rpcd plugin's `diagnostics` method returns `inbound`
  (`bindings` with mode/ports/IP and rule count, `rules`, `unbound`, `legacy`); the
  “Diagnostics” tab displays the “Inbound connections (WAN→LAN)” section.

### 13.8 Checks

| Check | Coverage |
|---|---|
| `tests/pppoe-engine-test.sh` T45 | two clients with DIFFERENT policies (A `ports 5900`, B `all`): rules are scoped by `dest_ip` and do not overlap; a session IP change updates `dest_ip`; shrinking the port list removes excess rules; `none` and empty `ports` remove rules; binding removal and `ifdown` remove rules; an invalid policy is rejected only for its own binding (firewall untouched, reason in log/`status`/`doctor`, ten kinds of port typos); freezing does not survive the session: `ifdown` and an IP change remove the rule even for a binding with an invalid policy, and no new rule is installed (fix К1); migration from `settings`; `inbound_N` rules are removed; the image configuration has no rules and no static forwarding; `status`/`doctor` show policy and actual state |
| `tests/luci-views/views-test.js` B | binding form: `inbound_mode` (default `all`, three values), `inbound_port` (`depends('inbound_mode','ports')`), port/range validation, reading policy from the section, deprecated-setting warning |
| `tests/luci-views/views-test.js` C2 | “Diagnostics” tab displays the inbound section: binding policy and rules column |
| `tests/luci-app-test.sh` T3 | engine reads policy saved by the form (`aa:bb:cc:dd:ee:ff|wan3|ports|22 8080-8090`), a binding without the option = `all`, and a mode typo is rejected |
| `tests/luci-app-test.sh` S5 | rpcd `diagnostics` returns `inbound.bindings` (mode, ports, `rules`) and `inbound.rules` (rule port) |
| `tests/procd-doctor-test.sh` D1 | `doctor` shows the binding policy rejection reason and its active ports |
| `tests/procd-doctor-test.sh` P2 | boot phase (S18, before firewall) removes `wan_lan` and old `inbound_N` without reloading the not-yet-started firewall, and installs no rules without an IP |
| `build/validate_overlay.py` | no static `wan→lan`, `lan→wan` present, no `settings.inbound_mode`/`inbound_port`; value format |

### 13.9 Limitations

* This is **not DNAT or port forwarding to another host**: the rules open inbound
  access to the client behind the bridge on its own public IP. Redirection “WAN port →
  another LAN address” is not supported (the client has no private address — the device
  has no NAT at all).
* `ports` opens only TCP/UDP on the specified ports. ICMP (ping) does not pass in this
  mode — channel diagnostics require `all` or a separate `proto icmp` rule.
* The policy is tied to the client IP: while the session is down, there are no rules;
  on an IP change, the rule moves to the new address in the same `ifup`.
* Changing the mode does not break established connections: conntrack entries live
  until their timeouts expire. New connections after `none` do not pass.
* The mode does not replace the client firewall: the device merely stops filtering
  forwarding toward the client; what the client listens on and whom it answers is its
  own responsibility.

## 14. WAN flap: staggering session redials (S16 work item)

### 14.1 What happens during an `eth0` flap

A flap is a brief loss of carrier on the provider port: reconnecting a patch cord,
link bouncing, or rebooting upstream equipment. Sequence:

1. carrier lost → netifd brings down the PPPoE interfaces of **all** sessions on this
   port (including macvlan spoofing sessions — they sit on the same `eth0`) and sends
   hotplug `ifdown` for each (the reason for the S16 work item: during an `eth0` flap,
   sessions failed together);
2. the engine hotplug handler runs `pb_session_down` on each `ifdown` (removes gateway
   address, rule, route, ARP, DHCP assignments, MSS clamp) and `pb_redial_event`;
3. `pb_redial_event` schedules a delay and suppresses automatic setup (session
   `ifdown` → `autostart=false` in netifd) — otherwise netifd would start dialing
   immediately;
4. carrier returns: each timer brings up its own session at its own deadline (`ubus
   call network.interface.<session> up`);
5. sessions come up (the provider may assign different IPs) → hotplug `ifup` renders
   the address, rule, assignments, and inbound rules again (§2, §13).

The defect addressed by the S16 work item: all sessions had the same delays, and after
a flap all sessions' PADI went out in one burst. Four PADI is not many, but when the
link bounces the burst repeats, and the BRAS flood limiter may start dropping discovery
from that MAC for minutes: the sessions will not come up at all. The anti-ban delay
(S2-ДОП) did not cover this case — it did not stagger the simultaneous start.

### 14.2 Mechanism: each session's own holdoff

Formula (i is the **enabled** session number, 1..N: the same number as for
policy-routing table `100+i` and inbound rules, so it is stable across regenerations):

```
ordinary failure:  base_i = min(redial_holdoff      + (i−1) × redial_stagger, redial_max_holdoff)
auth failure:      base_i =      redial_auth_holdoff + (i−1) × redial_stagger

delay before attempt n:  delay_i(n) = min(base_i × 2^(n−1), redial_max_holdoff)
```

That is, the session's initial holdoff is shifted by (i−1) steps, and then the delay
grows ×2 **from its own** base_i — no “catch-up” session appears. Example for defaults
(`redial_holdoff` 5, `redial_stagger` 3, limit 300) and four sessions:

| session | 1st delay | 2nd | 3rd | 4th | … |
|---|---|---|---|---|---|
| wan1 | 5 | 10 | 20 | 40 | … up to 300 |
| wan2 | 8 | 16 | 32 | 64 | … up to 300 |
| wan3 | 11 | 22 | 44 | 88 | … up to 300 |
| wan4 | 14 | 28 | 56 | 112 | … up to 300 |

Where the value goes:

* `option holdoff` in the `proto pppoe` section — this session's initial holdoff.
  `ppp.sh` passes it to pppd (`holdoff N`), and it takes effect if the session is ever
  switched to `persist` (§7); it also serves as a visible statement of intent in the
  configuration;
* the engine's own timer (`pb_redial_delay` with the session base) — this is what
  controls retry cadence, because pppd `persist` is not enabled (§7).

Why the default step is 3 s:

* pppd waits for PADO for **5 s** (`PADI_TIMEOUT` in ppp-2.5.2
  `pppd/plugins/pppoe/pppoe.h`; after each failure, the discovery timeout doubles —
  `discovery.c`). A step shorter than this window places the next session's first PADI
  inside the previous session's wait: the BRAS does not see a batch at one instant,
  while recovery remains on the same time scale;
* the step is greater than one second so that frames from neighboring sessions do not
  fall into the same BRAS processing interval;
* four sessions are spread over 9 s with a base delay of 5 s — noticeable to the flood
  limiter and imperceptible to the client.

The value is configurable (`0..60`): `0` disables staggering — previous behavior.

### 14.3 Relay guard during a flap

A flap does not remove the guard's netdev table: `pb_relay_wan_guard_clear` is called
only when the relay is disabled and during engine `teardown`, while session events
touch only the `inet` MSS-clamp table. After carrier returns, wan/lan hotplug
(`pb_relay_iface_event` → `pb_relay_apply`) reinstalls the guard in one transaction —
there is no window where “the guard is removed but the rule is not yet installed”
(§13.7, S9).

### 14.4 Diagnostics

* `status`: line `переподключение: пауза 5s ×2 до 300s, сдвиг 3s на сессию, после
  отказа аутентификации 600s`;
* lines `пауза: wan_i причина fail повтор через N с` — during a flap, session deadlines
  are **different**, and this is normal (staggering), not a malfunction;
* if simultaneous dialing is needed (for example, the BRAS tolerates a stretched return
  poorly): `option redial_stagger '0'` + `reload`;
* one session is up while a neighbor is still waiting for its delay — this is by
  design; wait `(i−1)×redial_stagger` seconds or `reload` the engine.

### 14.5 Checks

| Check | Coverage |
|---|---|
| `tests/pppoe-engine-test.sh` T47 | generation: sessions have different monotonic `option holdoff` (`holdoff + (i−1)×stagger`), the number is recalculated when a session is disabled (like `table`/`pref`), `stagger 0` — no stagger, initial delay limited by `redial_max_holdoff`, growth ×2 from the session's own delay, auth delay staggered |
| `tests/pppoe-engine-test.sh` T48 | flap simulation (netifd mock): all four sessions go down, delays are different and monotonic, automatic setup is suppressed for all, after carrier returns each dials exactly once at its own deadline, none is lost (rules and DHCP assignments of all four), relay guard survives the flap |
| `tests/pppoe-engine-test.sh` T49 | IP change after redial (S2 regression): rule, ARP, DHCP assignment, and inbound rule follow the new address, no old entries, lease reset |
| `tests/pppoe-engine-test.sh` T50 | negative control: `stagger 0` disables staggering, invalid setting → default and log entry, unknown session — no stagger, sessions do not dial before their delay, auth delay is not shortened by staggering |

### 14.6 Limitations

* The stagger is **deterministic** (by session number), not random jitter: it is
  reproducible and testable. The price is that sessions that did not fail simultaneously
  still receive a delay according to their number rather than their failure order.
* `redial_max_holdoff` equalizes delays on later attempts (`min()` in the formula):
  after several doublings, all reach the limit. This is a property of the limit, not a
  defect: the important thing is to spread out the first burst.
* Staggering does not change the failure counter or the “retry/not” decision — only the
  time of the first attempt.
* Authentication failure is also staggered (`redial_auth_holdoff` + (i−1)×step):
  anti-ban protection is not weakened (the delay is no shorter than the base), but
  neighboring sessions' first attempts occur seconds later.
* While the delay is in effect, automatic session setup is suppressed; to restore
  dialing earlier — engine `reload`/`apply` or manual `ifup <session>` (§2.1).

## 15. Surviving a LAN port flap (S17 work item)

### 15.1 What is lost and what is not

A client-port flap means a replugged cable, a switch reboot, or re-enumeration of the
`eth1` USB adapter (RTL8153). Component-by-component analysis (verified on a live kernel
in `tests/lan-flap-netns-test.sh`):

| What | Fate during a flap | Why |
|---|---|---|
| client leases | **survive** | `$PB_DNSMASQ_LEASES` file (tmpfs); dnsmasq does not rewrite it on carrier loss |
| dnsmasq `clients` instance | **survives** | separate process under procd (`respawn`); `--bind-dynamic` tracks interface addresses itself; restarted only when the configuration changes |
| assignment configuration | **survives** | `$PB_DNSMASQ_FILE`, generated by the engine |
| gateway addresses on `br-lan` | **survive carrier loss** | an address on an administratively up device does not lose carrier |
| policy routing (`ip rule` + table `100+i`) | **survives** | rules and routes are not tied to carrier |
| client static ARP entries | **removed by the kernel** together with the port (even `nud permanent`) | kernel behavior when the bridge's last port leaves; connectivity is not interrupted — the first return packet is resolved by ordinary ARP |
| addresses and ARP after `br-lan` is **recreated** | **disappear** | `br-lan` is a netifd device: netifd deletes the bridge together with its last port and recreates it, while ONLY the engine assigns gateway addresses and ARP (they are not in UCI) |

The last row is the reason for the work item. Without a gateway address, dnsmasq does
not serve the range: it has no address in that network, and the client receives nothing
(log `DHCP packet received on br-lan which has no address`; verified in netns). Without
static ARP, return traffic finds the client through ordinary ARP — this works, but the
protection for clients that do not answer unicast probes is lost (§2).

### 15.2 Mechanism: `pb_lan_reconcile`

Recovery is based not on the configuration, but on the **state of established sessions**
(`$PB_STATE_DIR/session.*`: IP, gateway, mask, binding MAC, table, pref):

1. gateway address `addr replace <gateway>/<mask> dev <lan_device>` — if absent;
2. client static ARP (`neigh replace <IP> lladdr <MAC> nud permanent`);
3. route `default dev <tunnel> table 100+i` and rule `from <IP>/32 lookup 100+i` — if
   missing (the rule is added only when absent: `ip rule add` does not deduplicate);
4. DHCP assignments: `pb_apply_dnsmasq` (if the file is unchanged, the instance is not
   touched);
5. dnsmasq process guard — `pb_dnsmasq_ensure` (§15.3);
6. `rp_filter=2` (and `proxy_arp`, if enabled) on `lan_device` — a recreated bridge's
   sysctls are reset to defaults;
7. MSS clamp (`pb_nft_apply`).

The function is idempotent: each step first checks actual state (`pb_lan_addr_present`,
`pb_lan_rule_present`, `pb_lan_route_present`) and writes only what is missing. A
repeated call duplicates neither addresses nor rules and restarts nothing.

The call site is `/etc/hotplug.d/iface/99-pppoe-bridge`: on `ifup`/`ifupdate` of the
interface that owns `settings.lan_device` (in the image, `lan` → `br-lan`; the name is
found through `pb_iface_for_dev`, as for the relay). On `ifdown`/`free`, the engine only
writes a log line: session state remains, and restoring it is the job of the next setup.
An unrelated interface is not touched (`pb_lan_iface_event`).

### 15.3 dnsmasq: why it is not restarted on a flap

The `clients` instance is a separate process (`/etc/init.d/dnsmasq` → procd, `respawn`)
with `--bind-dynamic`: when an address appears/disappears on the interface, dnsmasq
opens/closes the socket itself, without a restart. Therefore `pb_lan_reconcile`
restarts the service only if the generated file changed (`pb_gen_dnsmasq` returned 0),
and the configuration does not change during a flap. Leases reside in the file and
survive even a restart. dnsmasq itself also has no restart on a bridge event:
`add_interface_trigger` in `dnsmasq.init` subscribes to the interface only for `config
dhcp` sections with `ignore 0`, while `config dhcp 'lan'` in the image has `ignore '1'`
(the client segment's DHCP is handled by the `clients` instance, not the `lan`
section).

Guard `pb_dnsmasq_ensure` closes another hole: procd restarts only a **crashed**
process, while an instance stopped by a command (interrupted application, manual
`stop`) or killed by OOM will not return by itself. The check uses pid file
`/var/run/dnsmasq/dnsmasq.clients.pid` + process name (`comm = dnsmasq`) so that a pid
left after reboot is not mistaken for another process; if absent — `start clients`.
Leases are in the file, so startup loses nothing.

### 15.4 Diagnostics

* `status`: line `dnsmasq: инстанс 'clients', конфигурация …`; after recovery, the log
  receives `lan: LAN-сторона восстановлена по состоянию сессий (адресов N, ARP N,
  правил N; сессий N)`;
* a missing bridge address is visible in `doctor`/the log through the dnsmasq line
  `DHCP packet received on br-lan which has no address` (this is not a dnsmasq failure —
  the cause token remains `none`, and the remedy is address restoration, §15.2);
* manual check: `ip addr show dev br-lan` (gateway addresses), `ip neigh show dev
  br-lan` (client ARP), `ip rule show`, and `ip route show table 101` (policy routing);
* restore the LAN side manually without waiting for an event:
  `/etc/init.d/pppoe-bridge apply` (reapplies addresses, ARP, rules, and sysctls for
  live sessions) — or `pb_lan_reconcile` from the shell with the library loaded (this is
  what hotplug does, plus the dnsmasq process guard);

### 15.5 Checks

| Check | Coverage |
|---|---|
| `tests/pppoe-engine-test.sh` T51 | bridge flap (netifd mock): gateway addresses and ARP are restored from state, rule and route are recovered; leases and the assignment file do not change, dnsmasq instance is not restarted; repeated call changes nothing bitwise; a down session is not restored; the guard starts a dead instance and leaves a live one alone; hotplug invokes recovery only on a bridge event |
| `tests/lan-flap-netns-test.sh` | live kernel: real dnsmasq and udhcpc in netns. C1 — engine assembles the LAN side, bound MAC receives the session IP; C2 — unrelated MAC is ignored; C3 — port flap: dnsmasq does not die (same pid), address/rule/route and leases survive carrier loss, after return the lease is issued again, ARP is returned by recovery; C4 — recreated bridge: **negative control** (without recovery the client receives nothing, dnsmasq log says “which has no address”); C5 — recovery: the same lease is issued again, dnsmasq was not restarted (bind-dynamic picked up the address) |

### 15.6 Limitations

* `pb_lan_reconcile` does not create the bridge: if `br-lan` does not exist yet, it
  writes a log line and defers recovery — the event will arrive when netifd creates the
  bridge.
* netifd does **not** deliver carrier-only events to `hotplug.d` (`interface-event.c`:
  “no hotplug.d calls for link up”), and with `force_link '1'`, the interface is not
  brought down on carrier loss. Therefore static ARP lost during a flap will be restored
  by the engine at the next interface event (`ifup`/`ifupdate`) or `reload`/`apply` —
  not instantly. This does not affect connectivity (ordinary ARP), but there is a window
  for a client that does not answer ARP probes. If on-device acceptance shows that
  netifd does not send `ifupdate` even after USB adapter re-enumeration, the remedy is
  periodic invocation of `pb_lan_reconcile` from supervision (the function is ready for
  this: without state it is a no-op, and a repeated call duplicates nothing).
* Recovery relies on `/tmp/pppoe-bridge/session.*`. After reboot there is no state — but
  there is also nothing to restore: sessions are established anew and render the LAN
  side themselves.
* The policy-routing rule is switched during recovery (`rule add` only when absent) —
  there is no window without a rule for a live session.

## 16. “Stale” BRAS session after a channel failure (S18 work item)

### 16.1 What happens on the BRAS side

A PPPoE session lives on the BRAS until an explicit disconnect: while the session
exists, the BRAS considers a new login with the same username to be a second connection.
The standard way to remove a session is a PADT frame, but it is **not guaranteed**:

* PADT is one frame without retransmissions (`ppp-2.5.2`,
  `pppd/plugins/pppoe/common.c`: `sendPADT` → `sendPacket` — one `send(2)`; an error is
  only logged as `error sending pppoe packet`, while `Sent PADT` is printed in any case,
  so the log cannot tell whether the frame was sent);
* on a broken link, the frame does not leave the device (no carrier — nothing to
  transmit on), and with an already hung-up line pppd does not send PADT at all:
  `pppd/auth.c:753` — `if (devfd >= 0 && the_channel->disconnect)` with the comment
  “XXX we may not be able to do this if the line has hung up!”. If the provider
  interface was recreated/brought down (flap, device `ifdown`), the channel is already
  closed — `disconnect` is not called;
* `kill -9` of pppd, removal of the `pppoe` module, and power loss also occur without
  PADT.

Result: the BRAS retains the old session until ITS OWN timeout (LCP echo from its side +
RADIUS accounting) and rejects our new dial with the same username — observed live on
18.10.2026 as an “already authorized” authentication failure. Downtime in this case is
measured in minutes, not seconds.

### 16.2 Why the failure cannot be identified from the failure itself

| Indicator | “BRAS retains old session” | “incorrect password” | Distinguishable? |
|---|---|---|---|
| pppd code | 19 `EXIT_AUTH_TOPEER_FAILED` (`pppd/pppd.h:112`) | same 19 | **no** |
| netifd code | `AUTH_TOPEER_FAILED` (`ppp.sh`: `19) AUTH_TOPEER_FAILED`) | same | **no** |
| log line | `PAP authentication failed` (`pppd/upap.c:519`) / `CHAP authentication failed` | same | **no** |
| text from BRAS | `Remote message: …` (`pppd-private.h:533` — the Auth-Nak message is printed) | also `Remote message`, often empty | **no**: the text is arbitrary, depends on the vendor and RADIUS `Reply-Message`, and cannot be parsed |
| timing | Auth-Nak immediately after LCP | Auth-Nak immediately after LCP | **no** |

There are no other codes for this scenario: both “busy” and “incorrect password” are
PAP/CHAP-Nak. Therefore the S18 work item does **not** pretend to recognize the failure
and does not introduce parsing of BRAS text. What is distinguished is not the failure,
but the **context** (see 16.3).

### 16.3 Mechanism: short delay based on local context

The engine remembers three facts per session in `/tmp/pppoe-bridge/stale.<session>`.
The file appears **only** when a working session fails without our request (the session
had an address, and the failure cause is not `USER_REQUEST`), so a healthy device has
no S18 state at all.

| Key | When written | Purpose |
|---|---|---|
| `STALE_BROKE_AT` | `pb_session_down` when a working session fails | session WAS WORKING (had an address) and failed without our request — exactly when PADT might not have arrived |
| `STALE_CREDS` | same place | fingerprint (`md5`) of the username and password at the time of failure: credentials with which the session had just authenticated could not suddenly become incorrect. The password itself is not written to `/tmp` |
| `STALE_N` | when a short delay is assigned | how many short delays have already been used for this failure |

An authentication failure is considered consistent with a stale session if both
conditions hold:

1. there is a record of a working session's failure (`STALE_BROKE_AT`), and it is no
   older than `redial_stale_window` (default 600 s) — a “fresh flap”;
2. the username and password **have not changed** since the failure (`STALE_CREDS`).

Then the delay follows its own ladder:

```
base = redial_stale_holdoff + (i−1) × redial_stagger        (default 60 s)
cap  = redial_auth_holdoff + (i−1) × redial_stagger         (default 600 s)
delay(n) = min(base × 2^(n−1), cap)                          n — short-delay number
```

That is, with defaults: **60, 120, 240, 480, 600, 600…**: suspicion produces not one
“head-on” attempt but several, until the BRAS releases the old session, after which
behavior returns to the previous one (`redial_auth_holdoff`). The short-delay counter
is reset by successful setup (`pb_session_up` deletes the file) and by a new failure.

Why this does not increase the PAP/CHAP flood to the BRAS (the work item's main
requirement): the ladder **converges** to `redial_auth_holdoff`, meaning it adds four
short delays (60, 120, 240, 480 s — for the first session; for the i-th session,
(i−1)×`redial_stagger` is added to each), and from the fifth delay the interval is
exactly the same as before. An incorrect password on a stable link, a first dial “from
scratch”, credential edits, and a failure older than the window receive no short delay
at all — as before, they get `redial_auth_holdoff` (600 s). Separately: `USER_REQUEST`
(administrator stopped the session, engine `reload`/`apply`, our own `ifdown` while
suppressing automatic setup) is not considered a failure — no record is created.

### 16.4 Diagnostics

* log (`logread | grep pppoe-bridge`): `сессия wan1: отказ аутентификации после обрыва
  канала — короткая пауза 60 с (подозрение на залипшую сессию BRAS, попытка 1)`;
* `status` and `doctor` append the marker `[отказ после обрыва канала: возможна
  залипшая сессия BRAS, короткая пауза]` to the delay line;
* the policy line in `status` also shows the new parameters: `… после обрыва канала —
  короткая 60s ×2 до неё, окно 600s`.

### 16.5 Checks

| Check | Coverage |
|---|---|
| `tests/pppoe-engine-test.sh` T52 | context: session worked → failure (`HANGUP`, ordinary `redial_holdoff` delay) → authentication failure produces the SHORT `redial_stale_holdoff` delay rather than the auth delay; the 1→2→4 ladder stops at the auth delay and grows no further; successful setup deletes state (suspicion cleared), healthy setup does not create the file; netifd automatic setup is suppressed during the short delay too |
| `tests/pppoe-engine-test.sh` T53 | negative control: (a) session has never worked — full auth delay; (b) password edited after the failure — full; (c) failure older than the window — full; (d) `USER_REQUEST` — not a failure, a subsequent rejection gets the full delay; (e) invalid values in `redial_stale_holdoff`/`redial_stale_window` → defaults and a log entry |
| `tests/pppoe-engine-test.sh` T54 | two-session flap: short delays differ (staggered by `redial_stagger`), `status`/`doctor` show the marker, each session dials exactly once when its delay expires, engine `stop` removes S18 state |

### 16.6 Limitations

* PADT is **not retransmitted**: the previous session's session-id is not reliably
  stored anywhere (it exists only in the pppd log, in the sources `Send PADT`), and the
  shell engine has no means of sending raw 0x8863 frames. The work item treats the
  symptom — delayed recovery — not the cause.
* If the BRAS retains the old session longer than the ladder (60+120+240+480 ≈ 900 s),
  all remaining attempts use `redial_auth_holdoff` — that is, up to 10 minutes of
  downtime, as before the work item. The remedy is on the operator side (session
  timeout) or a deliberate reduction of `redial_auth_holdoff`.
* BRAS failure text (`Remote message:`) is not parsed — it is arbitrary.
* Suspicion relies on local facts. If credentials changed on the operator side (rather
  than in the configuration), the engine considers them “its own” and allows up to three
  short delays — a deliberate price: 3 attempts in ~7 minutes instead of 1 in 10.
* `redial_stale_holdoff`/`redial_stale_window` are available through UCI (like
  `redial_stagger` from S16); they have no fields in the LuCI form — that is separate
  work.
