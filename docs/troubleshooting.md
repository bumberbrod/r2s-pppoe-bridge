# R2S PPPoE Bridge Failure Diagnostics (work item S8)

**English** | [Русский](ru/troubleshooting.md) | [简体中文](zh-CN/troubleshooting.md)

What to do when “it does not work”, and how to identify the cause in a minute — without
SSH archaeology. Alexander's decision of 15.10.2026: the failure cause must be visible
in the web interface and from a single command over SSH.

## 1. Where to look

| Input | Command / path | What it shows |
|---|---|---|
| LuCI | Services → PPPoE Bridge → **Diagnostics** | the cause of the latest failure in plain language, output of `/etc/init.d/pppoe-bridge status`, service registration in procd (whether the `config.change` trigger is installed — whether “Save & Apply” will work), session table, relay, USB gadget, and log tail by tags |
| SSH | `/etc/init.d/pppoe-bridge doctor` | the same information as a terminal summary: sessions, bindings with leases, relay, latest failure, and log lines |
| SSH | `logread -f \| grep -E 'pppd\|pppoe-bridge\|pppoe-relay\|dnsmasq\|netifd\|usbgadget'` | live log stream from the engine and the components of the data path |
| SSH | `/etc/init.d/pppoe-bridge status` | sessions, bindings, tunnels, relay line, and retry delays |
| SSH | `ubus call service list '{"name":"pppoe-bridge"}'` | what procd knows about the service: instances and triggers |

Logs reside in tmpfs and are **cleared on reboot** — if the failure occurred before a reboot,
capture `logread` in advance or inspect console CON3 (1500000).

## 2. What the cause tokens mean

The “Diagnostics” tab and `doctor` identify the cause with one of the tokens (the analysis
is identical — `pb_diag_token` in `/usr/lib/pppoe-bridge/common.sh` and the same analysis in
the rpcd plugin; consistency is guarded by `tests/procd-doctor-test.sh`):

| Token | What happened | Where to look |
|---|---|---|
| `auth` | The BRAS rejected authentication (incorrect login/password) | “PPPoE Sessions” tab: login/password; after a failure the engine waits for `redial_auth_holdoff` (600 s) — “Save & Apply” dials immediately. If the failure occurred immediately after a link loss and the credentials were unchanged, the marker `[отказ после обрыва канала: возможна залипшая сессия BRAS, короткая пауза]` is shown: the engine retries after a short delay (docs/pppoe-engine.md §16) |
| `timeout` | The BRAS is not responding (no response to PPPoE discovery or LCP) | provider cable and port, whether the line is occupied by another device, relay |
| `peer` | The provider reset the session (LCP terminated / timeout termination) | routine disconnect; the engine will redial automatically; for frequent disconnects contact the provider (LCP echo) |
| `decline` | The client rejected the assigned address (DHCPDECLINE) | `proxy_arp` (default `0`), a second DHCP/NAT in the client segment |
| `dnsmasq` | The client segment did not come up / dnsmasq rejected the configuration | `dnsmasq` lines in the log, file `/tmp/dnsmasq.clients.d/pppoe-bridge.conf` |
| `relay` | The PPPoE relay was not applied (most often the MAC ACL was not installed) | `pppoe-bridge` lines, `/etc/init.d/pppoe-relay status` |
| `device` | No device/interface (USB gadget, USB-WiFi, bridge) | `/etc/init.d/usbgadget status`, `dmesg` for USB |
| `none` | No explicit failure in the latest log lines | the “sessions” and “relay” sections of the `doctor` summary |

## 3. Symptom → cause → what to do

| Symptom | Cause | What to do |
|---|---|---|
| A session was created in LuCI and “Save & Apply” was clicked, but the session does not come up; a manual reload helps | the engine service is not registered with procd (the `config.change` trigger was not installed): the engine was not started via `/etc/init.d`, or the edit was made before the image was updated | “Diagnostics” tab → `procd` line: it must read “service active, config.change trigger present”. If the trigger is absent — `/etc/init.d/pppoe-bridge start` (registers the service), then repeat “Save & Apply” |
| The client does not receive an address, and repeated `DHCPDECLINE` entries appear in the dnsmasq log | `proxy_arp` is enabled: the device responds to ARP requests for other addresses in the provider /24, and the client (macOS) concludes that the assigned address is occupied (on-device acceptance on 15.10.2026) | `option proxy_arp '0'` in `/etc/config/pppoe-bridge` (default since 16.10.2026) + “Save & Apply”; there must be no second DHCP/NAT in the segment |
| The client does not receive an address; the dnsmasq log shows `bad dhcp-range` / a segment configuration parsing error | the engine did not issue leases: the session is not up or its IP cannot be mapped into a /24 (octet `.0`/`.255`) | “Diagnostics” → session table (state, IP); for `.0`/`.255`, contact the provider — the address is degenerate (docs/pppoe-engine.md §10) |
| The session goes down immediately after coming up; the log shows `auth fail` / `PAP authentication failed` | incorrect login or password | correct the login/password and click “Save & Apply” (the retry delay is cleared and dialing starts immediately). If the password is correct, confirm the authentication type and MAC binding with the provider |
| No dialing occurs for minutes after a failure (no attempts in the log) | a retry delay is active: after an authentication failure `redial_auth_holdoff` (600 s), after a disconnect `redial_holdoff` ×2 up to `redial_max_holdoff` | this protects against a BRAS ban for PAP/CHAP flooding — wait; to dial immediately, use “Save & Apply” or `/etc/init.d/pppoe-bridge reload` |
| After a cable flap, dialing is rejected by authentication even though the login/password are correct (“already authorized” at the provider), and `doctor` shows the marker “possible stale BRAS session” | work item S18: PADT did not reach the BRAS (a single frame that cannot leave over a dead link); the BRAS retains the OLD session until its own timeout and rejects the new login | do nothing: the engine retries after the short `redial_stale_holdoff` delay (60 s, then ×2 up to `redial_auth_holdoff`) — an outage of a few minutes instead of ten minutes. If retries do not help, the BRAS retains the session longer than the ladder — confirm the session timeout with the provider (docs/pppoe-engine.md §16) |
| After a WAN flap (the cable was pulled/reconnected, or the link bounced), sessions return **not simultaneously**: one is already up while the second is waiting | this is intentional (work item S16): all sessions go down together on a flap, and the engine staggers the first dial — session number i waits `redial_holdoff` + (i−1)×`redial_stagger` (default 3 s) so that PADI packets do not leave in one burst | wait `(i−1)×3` s; for simultaneous dialing — `option redial_stagger '0'` in `/etc/config/pppoe-bridge` + `/etc/init.d/pppoe-bridge reload` (docs/pppoe-engine.md §14) |
| After a series of flaps, sessions do not come up at all; the log shows `no PADO`/`timeout`, and the BRAS is silent | the BRAS flood limiter: a simultaneous burst of PADI from multiple sessions (or link bounce) was treated as an attack, and discovery from this MAC is temporarily discarded | wait (the limiter is released after a timeout), verify that staggering is enabled (`option redial_stagger '3'`, with `status` showing “сдвиг 3s на сессию”); the cable/patch cord and power supply are possible sources of link bounce (docs/pppoe-engine.md §14.1) |
| Sessions come up and immediately go down, and the delay after each attempt grows | link bounce: carrier disappears more often than dialing occurs; the engine increases the delay each time (×2 up to `redial_max_holdoff`) | fix the link: patch cord, provider port, power supply; while the link is bouncing, trying to establish sessions is pointless — the delay grows specifically to avoid hammering the BRAS |
| The session remains “up”, but traffic does not flow | the session address changed on the provider side, and the client retains the old lease | “Diagnostics”: compare the session IP with the issued lease; leases are refreshed automatically (lease bounce) — renew DHCP on the client or reconnect the cable |
| The log shows `LCP: timeout sending Config-Requests`, `no PADO` | the BRAS is not responding: no link on the provider port, the line is occupied, or the VLAN/port is wrong | check the cable and port 1 (WAN), and connect a PC directly with the same credentials |
| A client behind the LAN port cannot establish its own PPPoE session | the relay is disabled or was not applied (no section in `/etc/config/pppoe`, or the ACL was not installed) | “Diagnostics” → “PPPoE Relay” section: section/interfaces/service; `option enabled '1'` in `config relay`, `/etc/init.d/pppoe-relay status` (docs/pppoe-relay.md) |
| The PC does not see the management adapter | the gadget was not created: no UDC, or a cable/port without data lines | `/etc/init.d/usbgadget status`, `cat /sys/class/udc`; “Diagnostics” → “USB Gadget” section. OS-specific details — docs/flashing.md §10 |
| After a PC reboot (or sleep), access is lost: the adapter is visible on the PC, but `ping 10.67.0.1` does not respond | the PC reset the USB bus, the gadget re-enumerated, and `usb0` did not return to `br-mgmt` (defect in images before S14) | nothing needs to be done: the supervisor will return the port within ≤5 s and reload `dropbear`/`uhttpd` once (docs/flashing.md §6.4). Check `logread \| grep usbgadget` (“вернулся после пере-энумерации”), `/etc/init.d/usbgadget status` — the line `надзор: pid …`; if this does not help within ~15 s — `/etc/init.d/usbgadget restart` |
| `usb0` exists, but the PC adapter does not come up (port `carrier` is 0) | the host reset the bus, and the gadget driver remained disconnected | the supervisor automatically rebinds the UDC (`logread`: “пере-bind UDC”, “UDC … привязан после пере-bind”); if this repeats, check the PC cable/port and power supply (docs/flashing.md §10) |
| The `/dev/ttyACM0` console on the PC is silent after the PC reboots | the `login` process on `ttyGS0` was lost together with the session: in `/etc/inittab` it is `askfirst` and does not restart automatically | the supervisor starts `login` again (`logread`: “консоль ttyGS0 без процесса”); reopen the console on the PC |
| The management adapter exists, but `10.67.0.2` is not assigned | `usb0` is not in the `br-mgmt` bridge, or the `mgmt` dnsmasq instance did not start | `ip -br link show br-mgmt`, `logread \| grep mgmt`, `ubus call network.interface.mgmt status` |
| “Unknown USB device” in Windows; macOS does not bring up the interface | the PC does not understand the emulation class (RNDIS vs ECM/NCM) | switch `option usb_mode` (`rndis` \| `ecm` \| `ncm`) and run `/etc/init.d/usbgadget restart`; for macOS — `ecm`/`ncm` (docs/flashing.md §4, docs/decisions.md item 1) |
| The WiFi AP did not come up with the adapter inserted | the chip is not on the supported list, or the port did not supply enough power | `ls /sys/class/ieee80211/`; if no `phy` is present, use another adapter/a powered port (docs/flashing.md §10, docs/wifi-reset.md §1.4) |
| The WiFi adapter was removed and reinserted, but the AP did not appear | `ACTION=remove` was not handled, or the section remained enabled for the disappeared adapter | `logread \| grep wifi-ap`: it should show “адаптер выдернут — точка доступа погашена” and “точка доступа … включена” after reinsertion; `uci show wireless \| grep -E 'pbap\|disabled'` — after reinsertion our section should have `disabled '0'`; `ps w \| grep hostapd` — there should be no extra process (docs/wifi-reset.md §1.5) |
| hostapd remains in `ps` after the WiFi adapter is removed | the zombie hostapd did not exit by itself (it will occupy the ctrl socket on the next insertion) | the engine kills it by exact pid (`logread`: “hostapd (pid N) пережил выдёргивание адаптера — остановлен”); if the line is present but the process is still alive — `wifi reload`; no reboot is needed (docs/wifi-reset.md §1.5) |
| After a LAN port flap (the cable or switch was reseated, or the `eth1` USB adapter re-enumerated), the client does not receive an address | netifd recreated `br-lan`: the gateway addresses and static ARP entries installed by the engine disappeared; dnsmasq does not serve the range without an address in this network | `ip addr show dev br-lan` (session gateway addresses), `ip neigh show dev br-lan` (client ARP entries), `ip rule show`; restore with `/etc/init.d/pppoe-bridge apply` or `ifup lan` (the engine will restore the LAN side from session state — `logread \| grep 'LAN-сторона восстановлена'`), docs/pppoe-engine.md §15 |
| After a LAN port flap, the dnsmasq log shows `DHCP packet received on br-lan which has no address` | the bridge has no gateway address (it was recreated by netifd), so the DHCP range is not served | this is not a dnsmasq error but a consequence of the missing address: `/etc/init.d/pppoe-bridge apply`; the instance does not need to be restarted — `--bind-dynamic` will pick up the address automatically (docs/pppoe-engine.md §15.2–15.3) |
| The “Diagnostics” tab shows “Diagnostics unavailable” | rpcd did not return a response: `rpcd-mod-ucode`/`ucode` is absent from the image, or the plugin is corrupted | `ubus -v list pppoe-bridge`, `/etc/init.d/rpcd restart`; plugin file — `/usr/share/rpcd/ucode/pppoe-bridge.uc` |
| The device reboots under load | power supply: the PC port provides too little power, and the USB-WiFi adapter adds current draw | separate 5 V/2 A power (the USB management port does not work in this case), a shorter/thicker cable (docs/flashing.md §10) |

## 4. What to include in a report

```sh
# one summary instead of a long exchange
/etc/init.d/pppoe-bridge doctor

# session/binding state and what netifd sees
/etc/init.d/pppoe-bridge status
ubus call network.interface dump

# log (logs are in tmpfs — capture before rebooting!)
logread | grep -E 'pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget' | tail -50

# what is registered with procd (Save & Apply trigger)
ubus call service list '{"name":"pppoe-bridge"}'
```

## 5. Boundaries

* The device is a “half-bridge” without NAT: complaints about “no Internet” from a client that
  received an address and operates without NAT concern the provider channel or the
  client, not address assignment (verify by comparing the public IP and the client address
  on the “Status” tab).
* Provider-side causes (VLAN, MAC binding, shaper, flood ban)
  are visible only indirectly — through `timeout`/`auth`; the provider gives the definitive answer.
* Log analysis is limited to the last 20 lines and the engine tags
  (`pppd`, `pppoe-bridge`, `pppoe-relay`, `dnsmasq`, `netifd`, `usbgadget`):
  inspect the full `logread` for other messages.
* Acceptance checks marked “not covered by host checks” — docs/acceptance.md §4.
