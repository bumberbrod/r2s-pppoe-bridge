# PPPoE Bridge LuCI Plugin (Card S3)

**English** | [Русский](ru/luci-plugin.md) | [简体中文](zh-CN/luci-plugin.md)

The `luci-app-pppoe-bridge` package is the device's web interface: PPPoE sessions,
client MAC bindings, status, and management (engine parameters, mgmt pool, and
factory reset). The package is **entirely text-based** (JS/JSON/ucode), with no Lua and no
compiled artifacts: `PKGARCH=all`, `htdocs/ru/` + `root/`.

The framework consists of LuCI client-side JS views (`view.extend` + `form.Map` on top of UCI) and
an rpcd plugin written in **ucode**; Lua controllers are not used (docs/research/landscape.md
item 4).

## 1. Package Contents

| File | Role |
|---|---|
| `Makefile` | `luci.mk` from the LuCI feed, `PKGARCH=all`, dependencies `luci-base`, `rpcd-mod-ucode`, `ucode-mod-uci`, `ucode-mod-fs` |
| `htdocs/ru/luci-static/resources/view/pppoe-bridge/common.js` | shared rules and helpers for tabs (session name, MAC, session limit, output format) |
| `.../view/pppoe-bridge/sessions.js` | “PPPoE Sessions” tab |
| `.../view/pppoe-bridge/bindings.js` | “Bindings” tab |
| `.../view/pppoe-bridge/passthrough.js` | “PPPoE Passthrough” tab (card S11): enabling the PPPoE relay and MAC ACL |
| `.../view/pppoe-bridge/status.js` | “Status” tab (rpcd data) |
| `.../view/pppoe-bridge/diagnostics.js` | “Diagnostics” tab (card S8): failure cause, engine and procd status, log, relay, USB gadget |
| `.../view/pppoe-bridge/management.js` | “Management” tab |
| `root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json` | menu: Services → PPPoE Bridge, six child items |
| `root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json` | rpcd permissions (uci, ubus object, file exec for the reset button) |
| `root/usr/share/rpcd/ucode/pppoe-bridge.uc` | rpcd plugin: ubus methods `pppoe-bridge.status` and `pppoe-bridge.diagnostics` |
| `po/templates/pppoe-bridge.pot` | translation template: all msgid strings from tabs, menu, and ACL (scanned by `build/i18n-scan.pl`) |
| `po/ru/pppoe-bridge.po`, `po/zh_Hans/pppoe-bridge.po` | translations (100% coverage): `luci.mk` builds `luci-i18n-pppoe-bridge-ru` and `-zh-cn` from them |

In the image, JS is minified (`luci.mk`: `jsmin`, `LUCI_MINIFY_JS=1`) — file names and
paths do not change, so they are the same in rootfs.

## 2. Screen Structure

Menu: **Services → PPPoE Bridge** (order 55), items — “PPPoE Sessions”,
“Bindings”, “PPPoE Passthrough” (card S11), “Status”, “Diagnostics” (card S8),
“Management”.

### 2.1. PPPoE Sessions (`sessions.js`)

`form.Map('pppoe-bridge')` + `form.TypedSection 'session'` (named sections:
section name = session name = interface name `pppoe-<name>`).

* fields: `username` (Value, required), `password` (Value, `password=true`,
  required), `enabled` (Flag, default `1`), `addr_mode`
  (`ListValue`: “same as in general settings” | `net30` | `net24` | `strict32` —
  an empty value does not write the option, the engine uses `settings.addr_mode`,
  default `net30`, card S13);
* the “Add Session” button asks for a name and validates it using the same rules
  as the engine (`pb_valid_name`/`pb_reserved_name`): `[A-Za-z0-9_-]`, no more than
  9 characters (`pppoe-<name>` ≤ IFNAMSIZ−1), not already in use, and not one of
  `wan lan mgmt loopback globals`; with 4 sessions the button is absent — replaced by
  an explanation of the limit (decision dated 13.10.2026: 2–4 sessions);
* deleting a session to which a MAC is bound is prohibited with a message (otherwise
  the binding would be left “dangling”: the engine silently ignores it, and the client remains
  without an address — the cause would be visible only in the device syslog).

### 2.2. Bindings (`bindings.js`)

`form.TypedSection 'binding'` (anonymous sections — as in the S2 schema).

* `mac` — `Value` with type `macaddr` and an additional check: MAC is required and
  unique among bindings; when written to uci, it is normalized to lowercase
  (the engine compares MACs as-is, and `pb_valid_mac` recognizes only lowercase);
* `session` — `ListValue`, values are **enabled** sessions (name + username);
  validation on save: the session must be enabled and must not have another
  binding (one binding per session — `pb_filter_bindings`);
* `inbound_mode` — `ListValue` “Incoming Connections (WAN→LAN)” with the engine's three
  values (`all`, `none`, `ports`; `o.default = 'all'`, like
  `PB_DEF_INBOUND_MODE`), `inbound_port` — `DynamicList` “Allowed Destination
  Ports”, visible only in `ports` mode (`o.depends`), each entry
  validated by `PB.inboundPortError` according to engine rules (`pb_valid_port_spec`).
  The policy applies to THIS binding: the engine installs a rule with `dest_ip` = client
  IP (docs/pppoe-engine.md §13);
* for a binding WITHOUT its own option, the form shows the **effective** mode and ports:
  obsolete `settings.inbound_mode`/`list inbound_port`, otherwise `all`
  (`PB.inboundMode`/`PB.inboundPortsEffective` — the same source selection as in
  `pb_binding_policies`). This is not cosmetic: a `ListValue` with `default='all'`
  displayed `all` for legacy `none` and wrote `all`
  into the binding on ANY “Save & Apply” (`form.js parse()` writes when `formvalue != cfgvalue`), silently
  opening inbound access completely. Fix К1 from the S15 review: the `cfgvalue` fallback makes
  `formvalue == cfgvalue`, so saving writes nothing, and the policy is
  set by a deliberate mode selection (the banner above the form about the obsolete
  setting remains);
* with no enabled sessions, the add button is replaced by an explanation, and the
  card description contains the hint “add a session first”.

### 2.3. PPPoE Passthrough (`passthrough.js`, cards S11, S12)

PPPoE relay management (card S6): before this tab, there was no switch in LuCI —
the `relay` section could only be edited through UCI/SSH. The tab is a `form.NamedSection`
over the `relay` section of `/etc/config/pppoe-bridge`, so it edits exactly the
options read by the engine (`pb_relay_load`/`pb_relay_macs`) and applies them using
the standard “Save & Apply” (procd `config.change` trigger, card S8): the tab
makes no apply ubus calls of its own.

* `enabled` — the “Enable transparent PPPoE passthrough” flag, **disabled** by default
  (`relay.enabled=0`, card S9). No option also means disabled: the engine interprets it
  the same way (`PB_DEF_RELAY_ENABLED=0`). If the `relay` section is absent from the config (the file
  was edited manually), the form creates it in the uci session — the section reaches
  disk only on “Save & Apply”;
* `mac` — `form.DynamicList` “Allowed Client MAC Addresses (ACL)”: each entry
  is validated as a MAC (`datatype 'macaddr'` plus `PB.relayMacError`), converted
  to lowercase when written, and sent to UCI as a list (`list mac …`) — the engine
  compares MACs as-is and recognizes only lowercase (`pb_valid_mac`).
  **An empty list means “all clients on the LAN port are allowed”, not “nobody
  is allowed”**: in this case the engine does not install an ACL at all
  (`pb_relay_acl_apply` removes the table, docs/pppoe-relay.md §2). The form
  hint says exactly this; otherwise an administrator would think passthrough was closed when it was
  actually open to everyone;
* warning — the PPPoE relay operates on the shared provider segment and is one-way
  (card S9): only sessions initiated from LAN are served, and the one-way WAN filter drops frames
  from a foreign MAC on the provider port; enable it deliberately;
* current-state line — from `pppoe-bridge.status` (field `relay`): whether the
  relay is enabled in the config, whether the `pppoe-relay` service is running (according to
  `/etc/init.d/pppoe-relay status`), and how many addresses are in the ACL. The form shows
  the edit draft; this line shows what is in the config and running now.

Inbound WAN→LAN connections (cards S12, S15) are **not configured** on this tab:
card S15 moved the policy into each binding (see §2.2,
“Bindings” tab), because there are multiple clients with different policies.
There is no longer a common `settings` section with `inbound_mode`/`inbound_port` in the form —
two sources of truth would diverge.

### 2.4. Status (`status.js`)

Data comes from the `pppoe-bridge.status` RPC method (see §4); the “Refresh”
button retrieves it again without reloading the page.

Per-session table: name (and username), state (up/down), public IP,
client gateway (`PB_ST_GW`), uptime (netifd), bound client MAC, issued
lease (IP + time remaining), and addressing mode. A session with an invalid name
(`name_valid:false` — the engine skips it) is marked in the table with an explanatory label.
If the engine served the session using a mode other than the configured one (card S13: address does not
fit into /30 → /24 issued — `addr.state=fallback`), or did not issue an address
at all (conflict with another live session's address — `addr.state=conflict`), the
cause is shown below the session name in the engine's own words (`addr.reason`).
Below the table is a line with the redial pause
(cause, time remaining, next pause), if one is set; the metadata caption contains
the engine state directory and lease file.

Empty state: if there are no sessions (fresh device), the explanation
“No sessions” is shown — this is not an error. An rpcd error (or ACL denial) is shown in
a separate block with the cause and a hint about `rpcd-mod-ucode`.

### 2.5. Diagnostics (`diagnostics.js`, card S8)

Data comes from the `pppoe-bridge.diagnostics` RPC method (see §4). The tab answers
“why is it not working” without requiring SSH:

* **last failure** — named in words (token from the response → translated text:
  invalid username/password, BRAS not responding, provider reset, DHCPDECLINE,
  dnsmasq error, relay failure, no device) with a hint about where to look;
  next to it is the cause source: an engine-assigned redial pause (the engine itself parsed the
  netifd/pppd error code) or log-line parsing;
* **engine state** — output of `/etc/init.d/pppoe-bridge status` as-is, plus
  a line about service registration in procd: “service is active,
  `config.change` trigger is in place — ‘Save & Apply’ will restart the engine” / “trigger
  is absent” / “service is absent from procd”. This directly checks defect 1 from on-device acceptance
  on 15.10.2026 (editing the config in LuCI did not restart the engine);
* **sessions** — name, state (`up` / `down` / `пауза повтора`), public IP,
  client MAC, and cause (redial pause in words); a missing session
  device is marked on a separate line;
* **inbound connections WAN→LAN** (cards S12, S15) — policy for EACH
  binding (mode, ports, client IP) and a “rules in firewall” column: how many
  engine rules `inb_<session>_<N>` are actually present in `/etc/config/firewall`.
  A discrepancy of “policy `ports`, 0 rules” means the session is not up
  (the rule is installed on `ifup`) or the binding policy was rejected — the cause is in
  `doctor`. Rules without a matching binding are shown in a separate
  warning: the next `ifup`/`reload` removes them. The obsolete
  `settings.inbound_mode` setting is marked with a warning;
* **PPPoE relay** — section in `/etc/config/pppoe` with server and
  client interfaces, MAC limit (ACL), and rp-pppoe-relay service state;
* **USB gadget** — controller (UDC), `usb0` interface, and its port in `br-mgmt`;
* **log** — latest `logread` lines with engine tags (`pppd`,
  `pppoe-bridge`, `pppoe-relay`, `dnsmasq`, `netifd`, `usbgadget`).

The empty state (no sessions, log empty after reboot) produces explanations, not
an error; unavailable rpcd or ACL denial is shown in a block with the cause and
a hint about `rpcd-mod-ucode`. Cause parsing in the plugin and in `doctor` must
match — `tests/procd-doctor-test.sh` guards this (the same log samples through
both entry points).

### 2.6. Management (`management.js`)

* `form.Map('pppoe-bridge')`, `settings` section in two groups: “General
  Settings” (`usb_mode`, `usb_serial`, `wan_device`, `lan_device`, `mtu`,
  `dhcp_lease`, `proxy_arp`, `addr_mode` — three options, with `net30` first and as the
  default) and “Reconnection and Link
  Monitoring” (`redial_holdoff`, `redial_max_holdoff`, `redial_auth_holdoff`,
  `lcp_echo_interval`, `lcp_echo_failure` — docs/pppoe-engine.md §4.1 requires
  configuring them together);
* `dhcp_lease` is validated strictly, like the engine (`pb_load_settings`: digits and
  suffix `s/m/h/d/w`), so the form does not accept `infinite`, which dnsmasq itself
  accepts — the engine would replace it with `2m` anyway;
* `form.Map('dhcp')`, `mgmt` section: `start`/`limit` of the management-segment pool
  and **display only** of the device address (`10.67.0.1` from `network.mgmt.ipaddr` —
  it is duplicated by DHCP option 3 and cannot be changed from the form);
* “Factory Reset” panel: confirmation → `fs.exec('/sbin/firstboot', ['-y'])`
  → `fs.exec('/sbin/reboot')` → waiting for the device to return at `10.67.0.1`.
  The commands match the package ACL character for character (rpcd compares the invocation
  string together with its arguments).

## 3. How the Package Is Installed

In our source build (build/build.sh), the package resides as a **local package in the source
tree**: `build.sh` copies `luci-app-pppoe-bridge/` from the repository into
`$SRC/package/luci-app-pppoe-bridge/` (the build scanner traverses `package/`,
following symlinks, so a separate feed is unnecessary), and `build/config.seed` enables
`CONFIG_PACKAGE_luci-app-pppoe-bridge=y`. Then `make` builds it like
an ordinary LuCI-feed package and places the files in the image (JS is minified in the image).

A Makefile requirement that is easy to miss: **the line `# call BuildPackage`**
(present in the file, with an explanation) — `include/scan.mk` greps the actual text of
Makefiles, and without it the package does not enter `.config` (`make defconfig` silently
discards `CONFIG_PACKAGE_luci-app-pppoe-bridge=y`).

`luci.mk` also builds translation packages from the `po/` directories (see §7):
`po/ru/pppoe-bridge.po` → `luci-i18n-pppoe-bridge-ru`, `po/zh_Hans/…` →
`luci-i18n-pppoe-bridge-zh-cn` (language `zh_Hans` is used under the alias `zh-cn` —
`LUCI_LC_ALIAS.zh_Hans` in luci.mk), and `config.seed` includes them in the image together
with base-interface translations `luci-i18n-base-ru` / `luci-i18n-base-zh-cn`.

Verified on the build tree (14.10.2026):

```
make package/luci-app-pppoe-bridge/compile
  → bin/packages/aarch64_generic/base/luci-app-pppoe-bridge-1.0.0-r1.apk
    arch noarch, depends: luci-base rpcd-mod-ucode ucode-mod-uci ucode-mod-fs
```

Installation into a running system (if needed separately): copy the .apk to the
device and run `apk add --allow-untrusted luci-app-pppoe-bridge-1.0.0-r1.apk`
(OpenWrt 25.12 — apk package manager). The package contains only text files,
and no reboot is needed: `postinst` from `luci.mk` clears the LuCI module cache and runs
`/etc/init.d/rpcd reload`, after which rpcd picks up
`/usr/share/rpcd/ucode/pppoe-bridge.uc`. Important: rpcd ignores scripts that are
world-writable — the plugin file must remain `0644`.

A separate device without the S2 engine (package on third-party OpenWrt): the tabs will
work, but `/etc/config/pppoe-bridge` does not exist there — the form reads it
as empty (“no settings section”); to create the schema, copy
`/etc/config/pppoe-bridge` from our image (the file is in the S2 overlay).

## 4. Status rpcd Plugin and ACL

`/usr/share/rpcd/ucode/pppoe-bridge.uc` provides two ubus methods:

```
ubus call pppoe-bridge status
{
  "ok": true, "error": null, "ubus_error": null,
  "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases",
  "settings": { "wan_device": "eth0", "lan_device": "br-lan", "mtu": "1492",
                "dhcp_lease": "2m", "addr_mode": "net30", "proxy_arp": "0" },
  "sessions": [ { "name": "wan1", "section": "wan1", "name_valid": true,
                  "username": "login@isp",
                  "enabled": true, "addr_mode": "net30",
                  "up": true, "netifd_up": true, "device_present": true,
                  "ip": "198.51.100.5", "gateway": "198.51.100.6",
                  "network": "198.51.100.4", "device": "pppoe-wan1",
                  "table": "101", "uptime": 3725,
                  "mac": "02:00:00:00:00:05",
                  "lease": { "ip": "198.51.100.5", "expires_in": 95, "hostname": null },
                  "addr": null,
                  "redial": { "reason": "auth", "delay": 600, "fails": 2,
                              "seconds_left": 574 } } ],
  "relay": { "conf": true, "enabled": false, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 1,
             "service_text": "inactive" }
}
```

The `relay` field (card S11) is provided by the same `relay_info()` function as
`pppoe-bridge.diagnostics`; the “PPPoE Passthrough” tab uses it to show the
current-state line: `enabled` — value of `relay.enabled` from the config (option
absent — `false`, as in the engine), `macs` — number of `list mac` entries (`0` — no ACL is
installed, all LAN clients are allowed), `service_rc`/`service_text` — response from
`/etc/init.d/pppoe-relay status`.

A session whose name fails `pb_valid_name` (for example, `option name`
containing “../” — the name goes into a state-file name) remains in the response with
`name_valid:false`, but its state and redial pause are not read; the
Status tab marks such a session with an explanatory label (the engine skips it).

The second method provides failure diagnostics (card S8, “Diagnostics” tab):

```
ubus call pppoe-bridge diagnostics
{
  "ok": true, "error": null, "ts": 1792170000, "ubus_error": null,
  "engine": { "available": true, "status_rc": 0,
              "status_text": "wan_device: eth0 …  релей PPPoE (S6): включён …",
              "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases" },
  "procd": { "available": true, "registered": true, "trigger": true },
  "sessions": [ { "name": "wan2", "state": "paused", "up": false, "ip": null,
                  "mac": "02:00:00:00:00:06",
                  "redial": { "reason": "auth", "delay": 600, "fails": 2, "seconds_left": 574 } } ],
  "cause": { "token": "auth", "source": "pause" },
  "log": { "lines": [ "Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed" ],
           "error": false, "limit": 20,
           "tags": [ "pppd", "pppoe-bridge", "pppoe-relay", "dnsmasq", "netifd", "usbgadget" ] },
  "relay": { "conf": true, "enabled": true, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 0, "service_text": "running" },
  "inbound": {
    "legacy": null,
    "bindings": [ { "mac": "02:00:00:00:00:05", "session": "wan1",
                    "mode": "ports", "ports": [ "5900" ],
                    "ip": "198.51.100.5", "rules": 1 } ],
    "rules": [ { "section": "inb_1_1", "name": "inbound-wan1-1",
                 "ip": "198.51.100.5", "port": "5900", "proto": null,
                 "target": "ACCEPT" } ],
    "unbound": []
  },
  "gadget": { "udc": "ff580000.usb", "netdev": true, "bridge_port": true }
}
```

The `inbound` field (cards S12, S15) contains inbound policy **per binding** and
the engine's actual rules: `bindings[]` — `config binding` sections with
`mode`/`ports` (option absent — `mode: null`, the tab shows `all`), session IP
(`ip`), and number of rules matched by `dest_ip` (`rules`); `rules[]` — rules
`inb_<session>_<N>` from `/etc/config/firewall`; `unbound[]` — rules for which
there is no binding with that IP (the next `ifup`/`reload` removes them); `legacy` —
the remaining obsolete `settings.inbound_mode` setting (`null` if absent).
The “Diagnostics” tab uses this field to render the “Incoming Connections
(WAN→LAN)” section.

The plugin deliberately does not translate token fields (`cause.token`: `auth|timeout|peer|decline|dnsmasq|relay|device|none`,
`sessions[].state`: `up|down|paused`, `cause.source`: `pause|log|none`) — the tab creates labels through `_()`, otherwise the strings would not
enter pot/po (card S7). Cause parsing here duplicates
`pb_diag_token` from `common.sh` (`doctor` over SSH) — `tests/procd-doctor-test.sh` guards the match.

The ACL grants read access to both methods (`"pppoe-bridge": [ "status", "diagnostics" ]` in
`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`): without the
`diagnostics` line, the tab would receive “Access denied” from rpcd.

Data sources (read-only):

| Data | Source |
|---|---|
| session/binding composition, `settings` | `/etc/config/pppoe-bridge` through the native `uci` module (`cursor()`) |
| public IP, client gateway, device, table, binding MAC | engine state `/tmp/pppoe-bridge/session.<name>` (`PB_ST_*`; the engine removes the address from ppp, so netifd cannot be asked for it) |
| assigned redial pause | `/tmp/pppoe-bridge/redial.<name>` |
| lease issued to the client | `/tmp/dhcp.clients.leases` (dnsmasq `clients` instance) |
| `up`/uptime | `ubus call network.interface dump` (netifd) |
| presence of the session device | `/sys/class/net/pppoe-<name>` |

ubus is invoked as an **external command** (`fs.popen`), not through the ucode module of the same name:
the plugin remains synchronous, does not pull in uloop, and its logic is checked on the host
with a substitute `ubus` (`PB_UBUS_CMD`). An unavailable ubus or one returning garbage does not
break the response: the `ubus_error` field is populated, and the remaining data (including the IP from
engine state) stays intact.

Variables `PB_STATE_DIR`, `PB_DNSMASQ_LEASES`, `PB_IFACE_DIR`, `PB_UBUS_CMD`
override paths and the command — for host checks only; they are not set in the image.

ACL (`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`):

* `read`: ubus `pppoe-bridge.status`; uci `pppoe-bridge`, `dhcp`, `network`
  (the maps read these configs);
* `write`: uci `pppoe-bridge`, `dhcp`; `file` — exactly `/sbin/firstboot -y` and
  `/sbin/reboot` (reset button), plus ubus `file exec`.

Access to menu items and tabs is gated by ACL group `luci-app-pppoe-bridge`
(field `depends.acl` in menu.d).

## 5. Host Checks

```
tests/luci-app-test.sh                # T1–T9, without hardware or a browser
tests/procd-doctor-test.sh            # P1–P4/D1–D2/A1 (card S8): procd trigger, doctor, proxy_arp
tests/i18n-image-check.sh <image>     # translations in the built image (card S7)
```

What is checked (the full list is in the script header):

* **T1** JSON syntax (menu.d, acl.d) and JS syntax (node --check on each tab file
  wrapped in a function body — the way LuCI loads them);
* **T2** tabs execute on stubs of the LuCI framework, with module loading as in
  `luci.js` (require directives + top-level `return`), while global `E`
  reproduces `L.dom.create` (a Promise in the tree is an exception, as in the browser):
  section/option declarations and value validation are checked (session name, MAC, limit of
  4 sessions, binding only to a live session), along with empty config and the reset panel
  (no commands without confirmation; firstboot/rpcd/reboot failures do not look like
  a successful reset — the browser is not sent to 10.67.0.1)
  (`tests/luci-views/views-test.js`, 300 checks; the same suite covers the
  “Diagnostics” tab: full rpcd response, empty state, rpcd error, and ACL denial;
  card S11 “PPPoE Passthrough” tab: form, default “disabled”, MAC validation and
  normalization, writing `list mac`, state line from `status.relay`, and
  absence of the inbound block (S15 moved it to bindings); the
  “Bindings” tab: per-binding inbound policy (three modes, default `all`,
  port-list visibility via `depends`, port/range validation) and
  **fix К1 from the S15 review** — on a config with obsolete `settings.inbound_mode`
  (`none` and `ports`+list), the form shows the effective mode and ports, and
  emulation of the full `parse()` from `form.js` writes neither `all` nor
  anything else into the binding);
* **T3** form saving: values from the form pass through `validate()`/
  `write()` and enter the UCI model (emulation of `CBIAbstractValue.parse` from
  `form.js`); the resulting UCI file is read by the **real S2 engine**
  (`pb_sessions`/`pb_bindings`/`pb_session_addr_mode` from `common.sh`): a disabled
  session and its binding are discarded, the session's `addr_mode` overrides the
  global value, `inbound_mode`/`inbound_port` reach `pb_inbound_*`
  (card S12), and a mode typo is rejected;
* **T4** form ranges and defaults are compared with engine constants
  (`common.sh`: `pb_uint_setting …`, `PB_DEF_*`, 576..1500 for MTU); for the relay
  (S11) — default “disabled” (`PB_DEF_RELAY_ENABLED=0`) and form fields
  (`Flag relay.enabled`, `DynamicList relay.mac`, `macaddr`,
  `PB.relayMacError`, custom `write()` with a list in uci) against what
  the tab declares, plus absence of its own apply ubus calls; for
  inbound (S12) — default `all` (`PB_DEF_INBOUND_MODE`) against the form's `o.default`,
  `DynamicList inbound_port`, `o.depends('inbound_mode', 'ports')`, and
  the `INBOUND_MODES` mode list in `common.js`;
* **T5** the rpcd plugin is executed by real **ucode** (host build from the image
  tree) with a substitute `uci` module (`tests/ucode/lib/uci.uc`), state/lease
  files, substitute `ubus`, and a `/sys/class/net` tree: empty config →
  `ok:true, sessions:[]`; populated example → IP/gateway/MAC/lease/uptime/pause;
  garbage from ubus and absent ubus → `ubus_error` without losing the response;
  `session.addr_mode` overrides `settings.addr_mode`; a lease with a non-numeric
  duration is discarded (`int()` in ucode yields NaN, not null); a session name from UCI
  does not enter state-file paths (`session.<name>` and `redial.<name>`:
  `name_valid:false`, and a foreign file is read neither as state nor as a redial
  pause);
* **T6** the “plugin response → Status tab” integration: the JS view renders JSON
  received from the real plugin (the entire data schema is checked);
* **T7** package contents: tabs listed in menu.d exist as files, tab order
  in the menu is Sessions → Bindings → Passthrough → Status → Diagnostics → Management
  (sorted by `order`), ACL covers the uci configs and exactly the commands
  run by the reset button, and the rpcd plugin is in `/usr/share/rpcd/ucode` and is not
  world-writable;
* **T8** the package is added to the build (`build/build.sh`, `build/config.seed`):
  LuCI languages are enabled (`CONFIG_LUCI_LANG_ru`, `CONFIG_LUCI_LANG_zh_Hans`), and
  after `make defconfig`, `build.sh` compares four translation packages
  (`luci-i18n-pppoe-bridge-ru`/`-zh-cn`, `luci-i18n-base-ru`/`-zh-cn`) —
  `defconfig` silently loses direct symbols of HIDDEN packages;
* **T9** localization (`tests/i18n-check.py` + `msgfmt` + `po2lmo` + LuCI scanner):
  no user-facing string outside `_()` (tokenizer in
  `tests/luci-views/views-test.js`, technical literals from the `RAW_OK` list),
  the msgid set from the sources matches `po/templates/pppoe-bridge.pot` (no
  strings missing from the template and no obsolete entries), `po/ru` and `po/zh_Hans` cover
  100% of msgid without fuzzy, `%s`/`%d` placeholders are retained, `.lmo` builds with
  the standard `po2lmo` and contains the translation, and regenerating the template with the scanner produces
  the same file.

Separately — card S8 (`tests/procd-doctor-test.sh`, script header): emulation of the
procd environment with `rc.common`/`procd.sh` mocks (the mock is compared with the image
sources: hook names, `service_triggers` call when closing the service, and trigger-command
formula) — registration of the `pppoe-bridge` service, `config.change` trigger
with command `/etc/init.d/pppoe-bridge reload`, absence of a subscription to `network`
(no loop), boot phase without restarting the network, execution of the trigger command
(“Save & Apply” applies the configuration edit), mutant without `service_triggers`
(the guard fails), `stop`/`apply`/`status` commands, `doctor` scenarios
(no sessions / auth-fail / timeout), matching cause parsing in `doctor` and the
rpcd plugin on the same log samples, and default `proxy_arp=0` (engine, form,
plugin, example) with a check that sysctl is not written at `0` but is written at `1`.

Separate image check (requires a built sysupgrade, `tests/i18n-image-check.sh`):
`.lmo` files are extracted from `/usr/lib/lua/luci/i18n` in rootfs, the
host module `luci.core` is built (the same `lib/luci.c` + `lib/lmo.c` that
`luci.mk` installs on the device), and **tab strings are translated by LuCI's own code**:
`ru` → Russian, `zh-cn` → Chinese; the control is that a language without a catalog (`de`)
leaves the string in English (`translate()` → null, and the UI substitutes msgid:
ucode `dispatcher.uc`, `_: (...args) => translate(...args) ?? args[0]`). This
covers the acceptance item “selecting RU/ZH translates both the plugin and the base
interface” to the extent possible without a browser or hardware.

Run dependencies: `node` (Debian: `apt-get install nodejs`) and a host
ucode build (`make package/utils/ucode/host/compile` in the image tree — the script
does this itself; disable with `LUCI_TEST_NO_UCODE_BUILD=1`). Without them, checks
T2/T5/T6 are marked SKIP, not “passed”.

Run on 14.10.2026 (S3 + review fixes t_8917cdb5 and t_b35e9d8d): **83 checks, 0
failures, 0 SKIP** in `luci-app-test.sh`, plus **163 checks, 0 failures** in the
views (`tests/luci-views`).

Run on 16.10.2026 (card S7 — localization): **119 checks, 0 failures, 0 SKIP** in
`luci-app-test.sh` (including T9/i18n — 13 checks, views — **165 checks, 0
failures**); the image contains `luci-i18n-pppoe-bridge-ru`/`-zh-cn` (1.0.0-r1) and
`luci-i18n-base-ru`/`-zh-cn`, image sha256
`7ad0e8bbc59cc6ffe4153999d0753058913c417e6395314886287b32f815aa19` (step 2б/5 of
`build/verify_image.sh` — 121 checks, 0 failures; `tests/validate_image.sh` —
180/0; negative control `validate_image-negative.sh` — 17/0, four mutants,
including an image without `pppoe-bridge.ru.lmo`; `tests/i18n-image-check.sh` — 13/0
(translation of tab strings by LuCI code using catalogs from the image itself: ru 15/15, zh-cn
15/15, control — a language without a catalog remains English).

## 6. Localization (EN / RU / ZH)

LuCI rule: **source text in code is English**, and it is also the `msgid`; translations
are stored in separate files and substituted by the translation catalog. The Russian text
that was in the tabs before card S7 moved entirely into `po/ru` — when Russian is selected,
the administrator sees the same wording as before.

| Item | Location | Built by |
|---|---|---|
| translation template (msgid) | `po/templates/pppoe-bridge.pot` | `build/i18n-pot.sh` → LuCI feed's `build/i18n-scan.pl` (xgettext + msguniq) |
| RU translation | `po/ru/pppoe-bridge.po` | `luci.mk` → package `luci-i18n-pppoe-bridge-ru`, file `/usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo` |
| ZH translation (Simplified) | `po/zh_Hans/pppoe-bridge.po` | `luci.mk` → `luci-i18n-pppoe-bridge-zh-cn`, file `pppoe-bridge.zh-cn.lmo` |
| base LuCI interface | feed packages `luci-i18n-base-ru`, `luci-i18n-base-zh-cn` | `build/config.seed` includes them in the image (`base.ru.lmo`, `base.zh-cn.lmo`) |

What enters the template: tab strings inside `_('…')`, `menu.d` headings
(menu items are translated from the same package), and the ACL description from `acl.d`.

How this works in LuCI: the loader determines the request language
(`determine_request_language` from `/etc/config/luci`, otherwise `HTTP_ACCEPT_LANGUAGE`),
and the translation catalog (ucode `dispatcher.uc`) loads **all** `*.<language>.lmo` files from
`/usr/lib/lua/luci/i18n`. Therefore, one translation package is sufficient, and
nothing needs to be registered in the tabs. The language list in the web interface
is built from the `languages` section of `/etc/config/luci`: it is populated by
`uci-defaults` from translation packages (`etc/uci-defaults/luci-i18n-<name>-<language>`) —
without them, the language does not appear in the dropdown list.

Rules for strings in code (guarded by the run, §5):

* all user-facing strings must go through `_('…')`; concatenations such as
  `'часть ' + 'продолжение'` are not used: a string is written as one literal,
  with substitutions via `.format()` (`%s`, `%d`), otherwise part of a phrase goes into a separate
  `msgid` and the translation diverges;
* multi-word literals outside `_()` are allowed only for technical purposes (LuCI loading
  directives, CSS classes) and only from the explicit `RAW_OK` list in
  `tests/luci-views/views-test.js`;
* the rpcd plugin does not return text for the interface: `_()` is unavailable in the rpcd
  context (the translation catalog lives in the LuCI web loader), so
  `pppoe-bridge.uc` returns data and codes (`redial.reason`:
  `auth|fail|stop|up`, `name_valid`, `enabled`), while the tab builds the labels.
  The only string in the plugin is the diagnostic field `ubus_error`
  (for `ubus call pppoe-bridge status` and syslog; not displayed in the UI).

### How to Add a Language

1. Copy the template into the language directory:
   `mkdir -p po/<lang> && cp po/templates/pppoe-bridge.pot po/<lang>/pppoe-bridge.po`.
   The directory is the language code from `LUCI_LANGUAGES` in luci.mk (`ru`, `de`, `zh_Hans`, …),
   and the file name is the package name without `luci-app-` (`pppoe-bridge`): luci.mk uses
   this pair to construct both the package name and the `.lmo` name.
2. Fill in `msgstr` for **all** msgid strings, preserving `%s`/`%d` placeholders
   (otherwise `tests/i18n-check.py` and `msgfmt --check` fail).
3. Include the translation in the image: `CONFIG_PACKAGE_luci-i18n-pppoe-bridge-<alias>=y`
   in `build/config.seed` (alias — `LUCI_LC_ALIAS.<lang>`, for `zh_Hans` this is
   `zh-cn`), add the symbol to the comparison list in `build/build.sh` (after `make defconfig`
   it fails if the symbol is absent from `.config`), and add files `<basename>.<alias>.lmo` and
   `etc/uci-defaults/luci-i18n-pppoe-bridge-<alias>` to the lists in
   `build/verify_image.sh` (step 2б) and `tests/validate_image.sh` (step 2б).
4. Run `tests/luci-app-test.sh`: T9 checks 100% coverage for each
   language, `msgfmt --check`, `.lmo` building with the standard `po2lmo`, and template freshness.

Base-interface translations are separate feed packages (`luci-i18n-base-<alias>`):
without them, selecting RU/ZH translates the plugin but not LuCI itself, so the image contains both
kinds (see the table above).

## 7. Boundaries and What Remains for On-Device Acceptance

* There is no browser acceptance in this card (the build host has neither a device nor
  a LuCI testbed): the LuCI framework is replaced with stubs, and JS is checked with `node`. The
  “Save & Apply” click path on a live device belongs to QA/S5.
* A session created with the “Add” button enters the config immediately (`handleAdd` →
  `map.save`), while username/password are required when saving the form — meaning
  a “half-filled” section in the config is possible (the engine sees it and attempts
  to dial; retries are protected by `redial_*` pauses). While such a section exists,
  LuCI does not allow the form to be saved until its username and password are entered.
* Session renaming is deliberately absent from the UI: the name is the UCI section name, and
  `binding.session` and device name `pppoe-<name>` depend on it; renaming
  is done manually in `/etc/config/pppoe-bridge` + engine `reload`.
* Changing `wan_device`/`lan_device`/`mtu` and `usb_mode` in the form does not reboot
  the device: the engine applies the parameters on `reload` (“Save and
  Apply” button), and `usb_mode` at the next reboot (card S1).
* The form does not edit `/etc/config/network` (except to display the mgmt address): client
  gateway addresses, routing rules, and MSS clamp are entirely handled by the S2 engine.
* Checking live clients (Windows/Linux/router) in `net24` and `strict32`, a live
  BRAS, and an actual button-triggered factory reset remain for hardware (QA/S5, docs/pppoe-engine.md §9).
* “PPPoE Passthrough” tab (card S11): the host checks cover the form (what exactly
  is written to uci), engine parsing of the saved config (`pb_relay_load`,
  `pb_relay_macs`), the `status` response with the `relay` field, and all three languages. A live
  “Save & Apply” click that starts and stops the `pppoe-relay` service remains for
  the device (QA): the apply path itself is the standard procd `config.change` trigger
  (card S8) and `pb_relay_apply` (cards S6/S9); the tab has no separate calls.
