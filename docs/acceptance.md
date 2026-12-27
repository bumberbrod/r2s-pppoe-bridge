# R2S PPPoE Bridge Acceptance — Specification Checklist

**English** | [Русский](ru/acceptance.md) | [简体中文](zh-CN/acceptance.md)

Document for on-device acceptance of the product on hardware: each specification item → where it is
implemented → what has already been checked automatically without hardware → what exactly
to check manually and which result counts as success.

Related documents: flashing and first-boot procedure — `docs/flashing.md`;
architectural decisions — `docs/decisions.md`;
subsystem behavior — `docs/pppoe-engine.md`, `docs/pppoe-relay.md`,
`docs/luci-plugin.md`, `docs/wifi-reset.md`, and `docs/build.md`.

Legend: **A** — checked automatically (host checks, without hardware);
**H** — checked only on hardware (on-device acceptance).

---

## 1. Acceptance Artifact

Build dated 14.10.2026 from master (S1–S6 merged), OpenWrt 25.12.5, revision
`r33051-f5dae5ece4`, 187 packages.

| Parameter | Value |
|---|---|
| image (release name) | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| size | 11 152 462 bytes (192 MiB after decompression) |
| sha256 (both copies match) | `2f94ac6f85a6d2f06e4beab380069a2a61adcec6ca25b3b97f46617f84b4e625` |
| layout | MBR: partition 1 — ext4 `kernel` (16 MiB, `kernel.img` FIT + `boot.scr`); partition 2 — squashfs (128 MiB, rootfs: 5.30 MiB of data + 122.69 MiB for `rootfs_data`) |
| DTB | `usb@ff580000` — `dr_mode = "peripheral"`, `usb@ff600000` — `"host"`, NanoPi R2S model |
| image validation | `tests/validate_image.sh` — 157 checks, 0 failures; `build/verify_image.sh` — 107 checks, 0 failures; negative control `tests/validate_image-negative.sh` — 13/0 |
| run logs | `build/out/validate_image-s5.log`, `build/out/verify_image-s5.log`, `build/out/last-build.log` |

Artifacts supplied for acceptance:

| Artifact | Location |
|---|---|
| sysupgrade image (squashfs) | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| standard image copy | `build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz` |
| checksums | `build/out/sha256sums.txt` |
| package list | `<build tree>/bin/targets/rockchip/armv8/*.manifest` |
| acceptance image validation | `tests/validate_image.sh` (output is in the report) |
| validation negative control | `tests/validate_image-negative.sh` (mutated image without a required package file → validator must fail) |
| build-time image check | `build/verify_image.sh` (structure, DTB, overlay, modules, rc.d) |
| subsystem host runs | `tests/*.sh` (counts are in §3) |

---

## 2. Specification Checklist

### Т1. Several simultaneous PPPoE sessions on the provider port (**A + H**)

* Specification: WAN port — one or several PPPoE clients to the provider (different
  usernames/passwords), 2–4 simultaneous sessions (`docs/decisions.md` item 2).
* Implementation: `files/usr/lib/pppoe-bridge/common.sh` (logic),
  `files/etc/init.d/pppoe-bridge` (START=18, session layout in netifd),
  `files/etc/hotplug.d/iface/99-pppoe-bridge` (session events),
  `files/etc/uci-defaults/80-pppoe-bridge` (first boot),
  `/etc/config/pppoe-bridge` (`config session` sections), packages `ppp`,
  `ppp-mod-pppoe`. Mechanics — `docs/pppoe-engine.md`.
* **A**: `tests/pppoe-engine-test.sh` — 498 checks; `tests/dhcp-netns-test.sh`
  (real dnsmasq + udhcpc in netns) — 71 checks.
* **H**: bring up two sessions with real credentials (`/etc/config/pppoe-bridge`),
  `/etc/init.d/pppoe-bridge reload`, then `ifstatus wan1`/`ifstatus wan2` —
  both `up`, each with its own provider-assigned IP.

### Т2. A client on the LAN port receives exactly the provider-assigned IP, without NAT (**A + H**)

* Specification: each device on LAN is bound by MAC to a specific session and
  receives the same IP issued by the provider; traffic passes transparently in both
  directions (`README.md`, `docs/decisions.md` item 3).
* Implementation: half-bridge in `common.sh` (address removal from `ppp`, `<IP/24>.1` on
  the client bridge, source-IP policy routing, MAC-based DHCP leases,
  MSS clamp, ARP), `/etc/config/dhcp` (`clients` instance),
  `/etc/config/firewall` (`forward lan→wan`). Addressing modes — decisions
  items 7 and 13 (`addr_mode` = `net30` (default) / `net24` / `strict32`).
* **A**: `tests/pppoe-engine-test.sh` (498) — MAC bindings, address
  layout, leases; `tests/dhcp-netns-test.sh` (71) — real DHCP leases.
* **H**: a client behind the LAN port obtains an address via DHCP; `ip -4 addr` on
  the client **matches** the PPPoE session address; `traceroute 8.8.8.8` from
  the client has no NAT node (the first hop is the client segment gateway); after
  changing the MAC binding, the client receives another session's address.

### Т3. Management port: USB-Ethernet gadget (RNDIS/ECM/NCM) (**A + H**)

* Specification: the device appears on the PC as an Ethernet adapter, with at least two
  emulation classes plus a serial console; device — `10.67.0.1`, PC — `10.67.0.2`.
* Implementation: DTS patch (`build/patches/900-…-usb20-otg-peripheral.patch`),
  `files/etc/init.d/usbgadget` (configfs gadget, `usb_mode`, `usb_serial`),
  `files/etc/config/network` (`br-mgmt`, `usb0` in the bridge),
  `files/etc/config/dhcp` (pool `10.67.0.2–50`). Configuration — the
  “Management” tab (`docs/luci-plugin.md`).
* **A**: `build/verify_image.sh` (modules `usb_f_rndis/ecm/ncm/acm`,
  `libcomposite`, `dwc2`, `udc-core`; overlay; rc.d),
  `tests/validate_image.sh` (DTB `usb@ff580000.dr_mode = "peripheral"`),
  manifest (`kmod-usb-gadget-*`).
* **H**: the PC detects the adapter and receives `10.67.0.2`; switching `usb_mode`
  between `rndis`, `ecm`, `ncm` (`uci set` + `usbgadget restart` + cable
  reconnection) — the adapter comes up in all three classes; `/dev/ttyACM0` provides
  a console; `/etc/init.d/usbgadget status` shows `usb_mode`, UDC, and bridge;
  **rebooting the PC with R2S connected** (do not disconnect the cable, card S14):
  management returns by itself within ≤10 s, `logread | grep usbgadget` shows
  re-enumeration, `status` shows the live supervisor (`надзор: pid …`).

### Т4. LuCI web interface on 10.67.0.1 (**A + H**)

* Specification: LuCI through the management port — session status, editing sessions,
  MAC bindings, management-port DHCP, and USB emulation type selection.
* Implementation: package `luci-app-pppoe-bridge/` (tabs
  `htdocs/ru/luci-static/resources/view/pppoe-bridge/*.js`, rpcd plugin
  `root/usr/share/rpcd/ucode/pppoe-bridge.uc`, menu and ACL in `root/usr/share/luci`
  and `root/usr/share/rpcd/acl.d`), `files/etc/config/uhttpd` (80/443),
  `files/etc/config/firewall` (`mgmt` zone). Screen descriptions —
  `docs/luci-plugin.md`.
* **A**: `tests/luci-app-test.sh` — 174 checks (views: 277; including
  T9 localization: completeness of po/ru and po/zh_Hans, `msgfmt --check`, building `.lmo`
  with `po2lmo`, pot freshness; the `diagnostics` method and “Diagnostics” tab
  from card S8: failure cause, engine/procd status, log, relay, USB gadget;
  “PPPoE Passthrough” tab from card S11: form fields against the engine and `status.relay`;
  “Incoming Connections (WAN→LAN)” section from card S12: mode, port list,
  checks, and engine reading of the saved configuration);
  `tests/procd-doctor-test.sh` (card S8: procd trigger, `doctor`,
  `proxy_arp=0`; card S12: cause of inbound-configuration rejection);
  `tests/validate_image.sh` (plugin files, translation `.lmo` files, and
  rpcd script mode in the image), manifest
  (`luci-app-pppoe-bridge`, `luci-i18n-pppoe-bridge-ru/-zh-cn`,
  `luci-i18n-base-ru/-zh-cn`).
* **H**: open `http://10.67.0.1/`; the “Status”, “Sessions”,
  “Bindings”, “Diagnostics”, and “Management” tabs populate without errors; editing
  a session in LuCI is applied (`uci show pppoe-bridge`); switching the USB
  emulation type in the “Management” tab works.
* **H (card S8): editing the configuration + “Save & Apply” restarts the engine
  without a manual command** — on the device: add/enable a session in the
  “PPPoE Sessions” tab, click “Save & Apply”; within ~10 s the session comes up
  by itself (`ifstatus <name>`, `logread` — `pppoe-bridge` lines about applying);
  in the “Diagnostics” tab, the procd line says “service is active, config.change trigger
  is in place”. Reverse check: `/etc/init.d/pppoe-bridge doctor`
  identifies the failure cause (for example, wrong password → “invalid username/password”).
  On the host this is only procd emulation (`tests/procd-doctor-test.sh`) — real
  procd/ubus is checked here.
* **H (languages, card S7)**: in System → Language and Style, switch the language to
  Russian and Simplified Chinese — both the plugin tabs and LuCI itself are translated
  (the image contains `luci-i18n-pppoe-bridge-ru/-zh-cn` + `luci-i18n-base-ru/-zh-cn`);
  English is the interface's source language. The language list is immediately visible
  in the selector, without manually editing `/etc/config/luci` (`uci show luci.languages`).

### Т5. Root SSH through the management port (**A + H**)

* Specification: SSH is available from the management port (and only from there).
* Implementation: `files/etc/config/dropbear` (`option Interface 'mgmt'`),
  `files/etc/config/firewall` (port 22 rule in the `mgmt` zone).
* **A**: `build/validate_overlay.py` (dropbear — `mgmt` interface; firewall —
  22/80/443), `tests/validate_image.sh` (UCI parsed from the image).
* **H**: `ssh root@10.67.0.1` connects; after changing the password, only password
  authentication works; port 22/tcp is unavailable from the client port (behind LAN).

### Т6. Management WiFi access point (optional) (**A + H**)

* Specification: when a USB-WiFi adapter is connected, an open
  AP `PPPoEBridge<mac>` automatically comes up with addressing from `10.67.0.0/24` — a second path to
  the web interface and SSH.
* Implementation: `files/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap`,
  `files/usr/lib/pppoe-bridge/wifi-ap.sh`, packages `kmod-mt7601u`,
  `kmod-rtl8xxxu`, `kmod-ath9k-htc` + firmware, `wpad-mini`, `wifi-scripts`.
  Mechanics and chip list — `docs/wifi-reset.md` §1.
* **A**: `tests/wifi-reset-test.sh` — 155 checks (scenarios W1–W12, including
  adapter removal/reinsertion S17);
  `tests/validate_image.sh` (modules, firmware, `wpad`, `/sbin/wifi`, `iw`,
  `regulatory.db`); manifest (driver packages).
* **H**: an adapter from the list in the USB-A port → SSID
  `PPPoEBridge<mac>` appears on air; a phone connects without a password and receives an address from
  `10.67.0.2–50`; LuCI and SSH open; an adapter inserted before power-on
  brings up the access point at startup (coldplug); removing the adapter and
  reinserting it into the same port does not create duplicate sections (`uci show wireless`).

### Т7. Read-only root filesystem, only configuration writable, text configuration files (**A + H**)

* Specification: read-only root filesystem (squashfs), logs in tmpfs; only
  configuration is written; configs are text files (UCI/text), editable with vim over
  SSH (`README.md`).
* Implementation: squashfs image (build/), overlay files `files/**` (UCI and
  shell), `/etc/config/*` — ordinary text files, `/etc/firewall.user`
  as an extension point.
* **A**: `tests/validate_image.sh` §1 (squashfs + space for `rootfs_data` +
  `fstools`/`overlayfs` → `/etc/config` becomes RW), §3 (all UCI files in the image
  parse), §4 (ash syntax of all scripts), §5 (no world-writable files in
  `/etc`), §8 (`uci`/`firstboot` in the image) — counts in §3.
* **H**: on the device, `mount` shows `/rom` = squashfs (`ro`) and `/` =
  overlayfs (`rw`); editing `/etc/config/pppoe-bridge` with `vi` survives
  a reboot; writing to the squashfs layer is impossible (`touch /rom/etc/x` →
  `Read-only file system`); logs are empty after reboot (tmpfs).

### Т8. Factory reset using a USB flash drive (**A + H**)

* Specification: a flash drive with a specially named file returns the
  device to factory configuration at boot.
* Implementation: `files/etc/hotplug.d/block/99-factory-reset`,
  `files/usr/lib/pppoe-bridge/factory-reset.sh`,
  `files/etc/init.d/factoryreset-usb` (START=99, `status` — dry-run report).
  Mechanics — `docs/wifi-reset.md` §2.
* **A**: `tests/wifi-reset-test.sh` — scenarios R1–R7 (order `mount -o ro` →
  `firstboot -y` → `reboot`, media without the file, non-USB partition, repeated
  event, `firstboot` error).
* **H**: a flash drive with `FACTORY_RESET` in its root → the device resets and
  reboots; after the reset, the root password is empty, LuCI tabs are empty,
  and no sessions are configured; remove the flash drive (otherwise a factory reset occurs at every boot);
  the medium remains unchanged after the check; `/etc/init.d/factoryreset-usb status`
  shows the detected medium without performing a reset.

### Т9. PPPoE pass-through relay LAN↔WAN (**A + H**)

* Specification (decision item 6): PPPoE frames are transparently relayed between port 2
  (LAN) and port 1 (WAN), clients behind LAN establish their own sessions;
  this works in parallel with the device's sessions. Since card S9 — **disabled
  by default** (`relay.enabled=0`), and an enabled PPPoE relay serves only
  sessions from the LAN side (on-device acceptance 15.10.2026, see the callout and §7 in
  `docs/pppoe-relay.md`).
* Implementation: packages `rp-pppoe-common` (`/etc/config/pppoe`) and
  `rp-pppoe-relay` (`/usr/sbin/pppoe-relay`, `/etc/init.d/pppoe-relay`,
  START=50); `config relay` section in `/etc/config/pppoe-bridge` (default
  `enabled '0'`); section layout, bridge-family ACL (LAN clients), and
  one-way WAN filter `netdev pppoe_relay_wan` (ingress hook on the provider
  port) — in `common.sh`/`files/etc/init.d/pppoe-bridge`. Description —
  `docs/pppoe-relay.md`.
* **A**: `tests/relay-test.sh` — 141 checks; `tests/relay-netns-test.sh` —
  20 checks on a live kernel (netns: relay, bridge-family ACL — foreign MAC
  is blocked, own MAC passes); `tests/relay-wan-netns-test.sh` — 28 checks
  (netns: one-way WAN filter + “foreign client on the WAN segment” scenario with
  the real daemon); `tests/validate_image.sh` (packages and
  `S50/K50pppoe-relay` symlinks); `build/verify_image.sh` (`relay` section in the image
  DISABLED by default, `nf_tables.ko` — bridge and netdev families).
* **H**: a client behind the LAN port establishes its own PPPoE session (for example, a PC with
  its own session to the same operator) — the session runs in parallel with
  the device's sessions; a foreign client on the WAN segment with the relay enabled
  establishes ITS OWN session (checked in netns, item 2a of the checklist in
  `docs/pppoe-relay.md` §5); the MAC in the filter rule matches the port MAC;
  absence of the foreign MAC in `relay.mac` → ACL is disabled (see `docs/pppoe-relay.md`).

### Т10. Management segment is isolated (management-only) (**A + H**)

* Specification (decision item 4): management port — web and SSH only; session traffic
  is not routed from it.
* Implementation: `files/etc/config/firewall` — `mgmt` zone (input 22/80/443 and
  DHCP, `forward REJECT`), `wan`/`lan` zones — input REJECT, no NAT.
* **A**: `build/validate_overlay.py` (mgmt address, DHCP pool, zones and rules),
  `tests/validate_image.sh` §3.
* **H**: from a PC on the management port, `ping 8.8.8.8` fails (no route
  outside), `10.67.0.1` is accessible; from the client port, `10.67.0.1` is unavailable;
  client IP addresses go outside without NAT (see Т2).

### Т11. Addressing and reconnection policies (**A + H**)

* Specification (decisions items 7, 8): client addressing modes `net24`/`strict32`;
  configurable redial policy with protection against being “banned” for a wrong password.
* Implementation: `settings` in `/etc/config/pppoe-bridge` (`addr_mode`,
  `redial_*`, `lcp_echo_*`), implementation — `common.sh`,
  `files/etc/hotplug.d/iface/99-pppoe-bridge`. Description — `docs/pppoe-engine.md`.
* **A**: `tests/pppoe-engine-test.sh` (including strict32 and
  redial scenarios), `tests/dhcp-netns-test.sh`.
* **H**: a client that supports an off-subnet gateway receives an address under
  `strict32` (/32 mask + route via option 121); wrong session password → no
  more than one attempt per `auth_holdoff` (log `logread | grep redial`).
  Exception — failure immediately after a link drop with unchanged credentials (card
  S18, “stuck” BRAS session): the engine follows the short
  `redial_stale_holdoff` ladder ×2 up to `auth_holdoff` (60, 120, 240, 480 s), i.e. four
  short pauses and then a return to the previous one (docs/pppoe-engine.md §16).

### Т14. Client MAC on WAN — macvlan spoof (**A + H**, card S10)

* Specification (decision dated 16.10.2026, `docs/decisions.md` item 11): for a session with
  `option client_mac_mode '1'`, the PPPoE session is established with the bound
  client's MAC (macvlan `pvmacN` on top of the provider port) — BRAS sees it as the
  client device; each session has its own MAC on WAN.
* Implementation: `common.sh` (`pb_spoof_plan`, `pb_gen_network` —
  `config device` sections of type macvlan and pppoe on `pvmacN`,
  `pb_reload_config` — restart when MAC/device changes), PPPoE relay one-way WAN filter
  with spoof MAC, `docs/pppoe-engine.md` §12.
* **A**: `tests/pppoe-engine-test.sh` T34–T44 — section generation, all
  prohibitions (two bindings, non-unicast/broadcast/zero/own/duplicate MAC),
  “waiting for binding”, ifdown→reload→ifup order when changing a binding and
  disabling the mode on a live session, client offline,
  mixed mode, link drop, relay one-way WAN filter, status/doctor;
  `tests/spoof-netns-test.sh` — live kernel: PPPoE discovery and
  session frames use the client MAC (BRAS log and `tcpdump` on the BRAS side),
  a regular session on the port MAC runs alongside, binding MAC change;
  `tests/relay-wan-netns-test.sh` step 8 — the filter passes the spoof session MAC
  (without it, BRAS replies do not arrive), foreign traffic is still blocked;
  `tests/dhcp-netns-test.sh` C7 — the spoof-session client receives its own
  session IP, DHCP is unchanged; `tests/luci-app-test.sh`/`luci-views` — plugin
  and views (WAN MAC, “waiting for binding”, validation rejection);
  `tests/procd-doctor-test.sh` P3б/P3в — “Save & Apply” and the boot path lay out macvlan;
  `build/verify_image.sh` — `macvlan.ko` (`kmod-macvlan`) in the image.
* **H**: enable `client_mac_mode` for a session with one binding
  (`docs/flashing.md` §6.1), “Save & Apply”; `ip -d link show pvmac1` —
  macvlan with the client MAC; `ifstatus <session>` — up, same IP; in BRAS
  debug/on the operator side, the session is visible with the client MAC (or `tcpdump` on
  the provider port: PADI/PADR of the spoof session — with the client MAC, of a regular
  session — with the port MAC); the client receives its IP via DHCP; changing the binding on
  a live session → the session is re-established with the new MAC, and the client receives a new IP
  without manual action; regular and spoof sessions work simultaneously.

### Т15. Inbound connections WAN→LAN (**A + H**, cards S12, S15)

* Decision dated 17.10.2026 (`docs/decisions.md` item 12): `wan→lan` forwarding is a
  setting, not a constant. Defect found during on-device acceptance on 17.10.2026: inbound
  connections to a client's public IP (SSH/VNC/ping) were blocked by the
  `wan` zone policy — only `lan→wan` forwarding worked.
* Decision dated 18.10.2026 (`docs/decisions.md` item 14, card S15): the setting belongs to
  EACH binding (`option inbound_mode` + `list inbound_port` in the
  `binding` section), because there are multiple clients with different policies.
  `all` (option absent) — the client is accessible from outside on any port and protocol,
  `none` — only replies to outbound connections, `ports` — only listed ports
  (tcp+udp). `pb_gen_firewall` installs a rule in `/etc/config/firewall` with
  `dest_ip` = client IP for that binding (`inb_<session>_<N>`) on `ifup`/
  `ifupdate`, removes it on `ifdown` and when the binding is deleted; there is no static
  `wan_lan` forwarding rule in the image — it would override the per-binding policy.
  The “Bindings” tab (for each binding) and `docs/pppoe-engine.md` §13.
* **A**: `tests/pppoe-engine-test.sh` T45 — two clients with different policies
  (A `ports 5900`, B `all`): rules are scoped by `dest_ip` and do not overlap;
  session IP change, list reduction, `none`/empty list, binding
  deletion and `ifdown`; rejection of an invalid mode or ports affects only
  its own binding (firewall is unchanged, cause is logged); migration from
  `settings`; `inbound_N` rules are removed; `status`/`doctor` show the
  policy and actual rules. `tests/luci-views/views-test.js` B —
  binding form (default `all`, three modes, port-list visibility,
  validation, warning about the obsolete global setting), C2 — inbound
  section in “Diagnostics”; `tests/luci-app-test.sh` T3/T4 — engine reads
  the policy saved by the form and rejects a typo, form and
  engine defaults match, S5 — rpcd returns the policy and rules;
  `tests/procd-doctor-test.sh` D1 — `doctor` names the rejection cause and
  effective ports, P2 — boot phase removes `wan_lan` and old `inbound_N`
  before firewall starts; `build/validate_overlay.py` — no static
  `wan→lan` forwarding, `lan→wan` forwarding exists, no `settings.inbound_mode` shipped.
* **H**: bring up two sessions with two clients and DIFFERENT policies
  (`docs/flashing.md` §6.2): client A `ports 5900`, client B `all`.
  From outside (another host in the provider network): to A, `nc -vz … 5900` succeeds,
  `… 22` fails, `ping` fails; to B, `ping` and any port
  (`ssh`) succeed. Check `uci show firewall | grep inb_` — each client has
  a rule with its own `dest_ip`; `doctor` shows the policy and rules;
  changing the client IP (reconnection) moves the rule to the new address;
  deleting the binding removes its rule. A mode typo (`portz`) —
  no new rules are installed for the policy, active rules are not overwritten
  (a rule left without a live IP is removed), and the cause is visible in
  `doctor`/`status`;
  an S12 configuration (`settings.inbound_mode`) continues to work and is marked
  as obsolete.

### Т16. Resilience to LAN-port flapping and WiFi hotplug (**A + H**, card S17)

* Specification (decision dated 18.10.2026, `docs/decisions.md` item 16): LAN-port flapping (client,
  switch, USB adapter `eth1` re-enumeration) and USB-WiFi removal/insertion
  are normal operations that require no reboot and do not lose leases;
  a client with a foreign MAC on LAN still receives no response.
* Implementation: `files/usr/lib/pppoe-bridge/common.sh` (`pb_lan_reconcile`,
  `pb_dnsmasq_ensure`, `pb_lan_iface_event`), `files/etc/hotplug.d/iface/99-pppoe-bridge`
  (client bridge events), `files/usr/lib/pppoe-bridge/wifi-ap.sh`
  (`pb_ap_down`, “phy → radio” registry, hostapd watchdog),
  `files/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` (`ACTION=remove`).
  Mechanics — `docs/pppoe-engine.md` §15, `docs/wifi-reset.md` §1.5.
* **A**: `tests/pppoe-engine-test.sh` T51 — bridge flap with mocks: gateway
  addresses and static ARP entries are restored from session state, the policy-routing rule and
  route are restored, leases and lease configuration do not
  change, and the dnsmasq instance is not restarted; a repeated call
  duplicates nothing; an omitted session is not restored (negative control); the watchdog
  starts a dead dnsmasq instance and leaves a live one alone.
  `tests/lan-flap-netns-test.sh` — live kernel, real dnsmasq and udhcpc:
  C1/C2 — lease to the bound MAC and silence for a foreign MAC; C3 — port flap (dnsmasq
  does not die, address/rule/route and leases survive carrier loss,
  and the lease is issued again after return); C4 — **negative control**:
  after bridge recreation, the client receives nothing (`which has no address` in
  the dnsmasq log); C5 — recovery restores address/ARP/rule and the same
  lease, and dnsmasq was not restarted. `tests/wifi-reset-test.sh` W9–W12 —
  removal: `wifi down`, disabling the AP section, stopping a zombie hostapd by
  exact pid; reinsertion under a different `phy` name — same radio section,
  `wifi up`, no duplicates; remove without a registry (lookup by `option phy`), remove
  of an unknown phy (nothing is stopped), and a delayed remove after reuse of the
  `phy` name (the new adapter's AP is not stopped — MAC comparison).
* **H**: (1) two clients behind LAN; unplug and reconnect a client cable and the
  switch cable — clients recover the same addresses, and `ping`/`ssh` to them
  work without a reboot; `logread` contains `LAN-сторона восстановлена` only
  when the bridge was recreated; (2) check `ip addr show dev br-lan`,
  `ip neigh show dev br-lan`, `ip rule show` — gateway addresses, ARP, and rules are
  in place after the flap; (3) USB-WiFi: plug in → the `PPPoEBridge<mac>`
  access point appears, unplug → `ps w | grep hostapd` is empty, plug in again → the access point
  comes up, `uci show wireless` has no duplicate sections; (4) a client with a foreign MAC on
  LAN receives no lease (dnsmasq `logread`: `ignored`).

### Т12. Power and thermal behavior (**H**)

* Specification: the device is powered by the same USB port that provides management
  (`docs/research/landscape.md` item 1.5).
* **H**: operation under load (two sessions + traffic) from a USB 3.x port without
  reboots; temperature monitoring — `/sys/class/thermal/thermal_zone0/temp`,
  no spontaneous reboots or `Kernel panic` in `logread`.

### Т13. Board debug console (**H**)

* Implementation/specification: UART2 on connector CON3 (3.3 V, 1500000 baud) — an access path
  before USB comes up (`docs/research/landscape.md` item 1.1).
* **H**: connect a 3.3 V USB-UART adapter → u-boot and kernel boot are visible, and a
  shell is available when the gadget has not come up.

---

## 3. Automatic Checks (without hardware)

Host-suite counts were re-recorded on 17.10.2026 on the card S10 branch (client MAC on
WAN): `tests/spoof-netns-test.sh` (live kernel) was added to the list, and
`tests/pppoe-engine-test.sh`, `relay-test.sh`, `relay-wan-netns-test.sh`,
`dhcp-netns-test.sh`, `luci-app-test.sh`, and `procd-doctor-test.sh` gained checks for
the mode. Card S12 (inbound WAN→LAN forwarding, 17.10.2026) added
T45 checks in `pppoe-engine-test.sh`, T3/T4 and views in `luci-app-test.sh`, and D1 in
`procd-doctor-test.sh` — their counts in the table were re-recorded on the S12 branch, while the other
rows refer to S10 runs. Card S16 (WAN flap, 19.10.2026) added
T47–T50 to `pppoe-engine-test.sh` — the row was re-recorded (**572 checks**), and the
`luci-app-test.sh` row was re-recorded there too (**180 checks**: the table previously said 174 —
the count from a run before S15). Card S17 (LAN flap and WiFi hotplug, 19.10.2026) added
T51 to `pppoe-engine-test.sh` (**610 checks**), scenarios W9–W12 to
`wifi-reset-test.sh` (**155 checks**), and the new `tests/lan-flap-netns-test.sh`
(**53 checks**, live kernel). The S10 image artifact has not yet been rebuilt:
`build/verify_image.sh` now
additionally requires `macvlan.ko` (`kmod-macvlan`), so on a pre-S10 image
it legitimately fails — the `validate_image.sh`/`verify_image.sh` counts will be
re-recorded when S10 is deployed (root builds the image; deployment card).

Historical counts (runs on 14.10.2026 at the head of the S5 branch) are below; they
refer to suites without S10 and are retained for trend comparison. (S1–S6 are merged.) Logs — `build/out/suites/`,
`build/out/validate_image-s5.log`, `build/out/verify_image-s5.log`.
The counts for `tests/validate_image.sh` and `build/verify_image.sh` are after the К1 QA fix
(card S5-ФИКС, 15.10.2026): the validator guards required files that
come from packages, not only `files/`. The relay-suite counts (and the
`relay-wan-netns-test.sh` row) were re-recorded on 16.10.2026 on the card S9 branch; the image-validator
counts are from a run on the card S7 image and will be re-recorded
when S9 is deployed (the `relay` section in the S7 image is still enabled, while after S9 the validators
expect it disabled). Earlier, counts were re-recorded on 16.10.2026 on the
card S7 image (localization): translation `.lmo` files were added to the required package files
(`pppoe-bridge.ru.lmo`, `pppoe-bridge.zh-cn.lmo`, `base.ru.lmo`,
`base.zh-cn.lmo`) together with translation packages' `etc/uci-defaults`; the negative control
additionally checks a mutant without `pppoe-bridge.ru.lmo`.

| Check | Coverage | Result |
|---|---|---|
| `tests/validate_image.sh` | image: squashfs+overlay layout, 20 overlay files (contents + modes), 38 required package files (ppp/relay/LuCI/WiFi/mgmt/translation `.lmo`) + absence of the `/etc/config/wireless` skeleton, 9 `/etc/config` files (UCI grammar + semantic checks), 60 shell scripts (`busybox ash -n`), `/etc` permissions, manifest, DTB, overlay tools | 180 checks, 0 failures |
| `tests/validate_image-negative.sh` | negative control for the same validator: mutated image without `etc/config/pppoe`, without `lib/netifd/proto/ppp.sh`, without the rpcd plugin, without `usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo` → fails exactly on its corresponding check | 17 checks, 0 failures (4/4 mutants) |
| `tests/i18n-image-check.sh` | S7 localization in the image: plugin and base LuCI `.lmo` in rootfs, language registration through `uci-defaults`, translation of tab strings by LuCI code (`luci.core`) into ru and zh-cn using catalogs from the image itself + control “a language without a catalog remains English” | 13 checks, 0 failures (ru 15/15 strings, zh-cn 15/15) |
| `build/verify_image.sh` | image structure and metadata (`fwtool`), DTB, overlay against `files/`, modules (including those built into the kernel), rc.d symlinks, translation `.lmo` and `uci-defaults` in rootfs, manifest | 121 checks, 0 failures |
| `tests/pppoe-engine-test.sh` | S2 engine: sessions, MAC bindings, `net30`/`net24`/`strict32` addressing (S13: /30 block, neighbor gateway, fallback to net24, conflict within /30, mode change on a live session, mixed modes), redial policy and WAN flap (S16: redial stagger by session number, all sessions down/up, IP change after redial), client MAC on WAN (S10), inbound WAN→LAN forwarding (S12: `all`/`none`/`ports` modes), LAN resilience (S17: restoring addresses/ARP/policy routing from session state, dnsmasq watchdog) | 610 checks, 0 failures |
| `tests/dhcp-netns-test.sh` | engine + real dnsmasq and udhcpc in netns (root required; dnsmasq 2.93 — image version, built from `dl/dnsmasq-2.93.tar.xz`) | 71 checks, 0 failures (C7: spoof-session client receives its own session IP; C8/S13: client in net30 receives a /30 mask and neighbor gateway, and pings the gateway) |
| `tests/luci-app-test.sh` | S3 plugin: tabs, rpcd status and diagnostics (including `client_mac_mode`/`spoof` and `addr` — net30 fallback/address conflict, S13), S11 “PPPoE Passthrough” tab (`relay.enabled`/`list mac` and `status.relay`) and its S12 “Incoming Connections” section (`inbound_mode`/`inbound_port`), engine against the configuration saved by the form; S7 localization (T9) | 180 checks, 0 failures (views: 277/0) |
| `tests/procd-doctor-test.sh` | cards S8+S10+S12: procd-environment emulation (service and `config.change` trigger, running the trigger command, mutant without `service_triggers`), boot phase lays out inbound rules before firewall starts (S12), `stop`/`apply`/`status` commands, `doctor` scenarios (including cause of inbound WAN→LAN configuration rejection), cause parsing matching the rpcd plugin, default `proxy_arp=0` | 119 checks, 0 failures |
| `tests/wifi-reset-test.sh` | S4/S17 WiFi AP and flash-drive reset (mock run of `ieee80211`/`block` uevents): adapter removal added (radio shutdown, AP section disabled, zombie hostapd by exact pid) and reinsertion under a different `phy` name | 155 checks, 0 failures |
| `tests/lan-flap-netns-test.sh` | LAN resilience on a live kernel (S17): real dnsmasq + udhcpc in netns, bridge in the device netns. C1/C2 — lease to the bound MAC and silence for a foreign MAC; C3 — port flap (dnsmasq does not die, address/rule/route and leases survive carrier loss); C4 — negative control (after bridge recreation, leasing is dead, `which has no address`); C5 — recovery restores address/ARP/rule and the same lease without restarting dnsmasq (root required; SKIP without dnsmasq/root) | 53 checks, 0 failures |
| `tests/relay-test.sh` | S6/S9 relay with mocks: `relay` section layout, ACL, one-way WAN filter, apply order, fail-closed, default “disabled”, spoof-MAC set (S10) | 147 checks, 0 failures |
| `tests/relay-netns-test.sh` | relay on a live kernel: netns, nftables bridge-family ACL (root required) | 20 checks, 0 failures |
| `tests/relay-wan-netns-test.sh` | S9 one-way behavior + spoof MAC (S10) on a live kernel: relay socket blindness to foreign PPPoE (with negative control), BRAS replies to the spoof client MAC, “foreign client on the WAN segment” scenario with the real daemon (root required; without the daemon binary the scenario is skipped) | 45 checks, 0 failures with the real daemon; 33 checks, 0 failures, 1 SKIP without `PB_RELAY_BIN` |
| `tests/spoof-netns-test.sh` | client MAC on WAN (S10) on a live kernel: macvlan from the generated section, PPPoE frames (PADI/PADR/session) with the client MAC — BRAS log and `tcpdump` on the BRAS side; regular session on the port MAC alongside; binding MAC change (root required) | 30 checks, 0 failures |
| `sha256sum -c build/out/sha256sums.txt` | entire artifact | both copies — OK |

---

## 4. What Is NOT Covered by Automatic Checks

An honest list of why on-device acceptance is needed:

1. **Real USB link** — device enumeration on the PC, RNDIS/ECM/NCM drivers
   of the specific OS, stability under load, and port power budget.
2. **Real provider** — actual IP assignment over PPPoE, behavior on
   LCP failure, line speed and quality, absence of NAT “in the field” (Т2).
3. **Real DHCP client** on LAN (macOS/Windows/Android/firewall) —
   which addressing mode (`net30`/`net24`/`strict32`) suits it; the primary
   client is macOS, for which `net30` is the default (decision dated 17.10.2026, item 13).
4. **PPPoE relay under live load** — a PPPoE client behind the LAN port while
   the device's sessions are running, no loss on large packets.
5. **WiFi** — real adapter: access-point startup, range, channels, behavior
   with two adapters, and a real client in the management pool.
6. **Flash-drive factory reset** — real medium and its filesystem.
7. **Flashing/bootloader** — booting from this specific SD card (u-boot, DTB on
   the specific board revision), behavior after power loss.
8. **Thermal behavior and sustained operation** — 24 hours under load, no
   spontaneous reboots.
9. **Board revision review** — V1.0 (MicroUSB) and V1.1 (USB-C): record
   the revision during acceptance, because the gadget and power both use this port.
10. **Real procd and the “Save & Apply” button** (card S8) — only
   procd-environment emulation has been checked on the host (`tests/procd-doctor-test.sh`): whether the
   `config.change` trigger actually comes from `reload_config` and whether `ubus call
   service set` accepts a service without instances can only be seen on the device
   (Т4, item “H (card S8)”).

---

## 5. On-Device Acceptance Procedure (Step by Step)

1. **Preparation** — `sha256sum -c build/out/sha256sums.txt`, write the image to
   the card, insert it into R2S, MicroUSB/USB-C cable → PC (`docs/flashing.md` §1–3).
2. **First boot** and PC address: `10.67.0.2` on the USB adapter (Т3).
3. **Password and login**: `passwd`, open `http://10.67.0.1/`, LuCI tabs (Т4, Т5).
4. **Ports**: determine which interface belongs to which socket (patch cable into the socket
   → `ip -br link` on the device: if `eth0` comes up, it is the provider port;
   `eth1` is the client port; driver mapping: `ethtool -i eth0|eth1`).
5. **PPPoE sessions**: fill in 2 sessions, bring them up, record their IPs (Т1).
6. **Client on LAN**: connect it, capture the DHCP address, compare with the session IP,
   verify absence of NAT and outbound connectivity (Т2, Т10).
7. **PPPoE relay**: establish a PPPoE session from a client behind LAN in parallel with the
   device's sessions (Т9).
8. **Management isolation**: from the PC — no outbound access; from LAN — no access to
   10.67.0.1 (Т10).
9. **USB emulation**: switch `usb_mode` to `ecm` and `ncm`, check the
   adapter and console (Т3).
10. **WiFi**: insert the adapter, connect with a phone, open LuCI (Т6).
11. **Client MAC on WAN (Т14, card S10)**: enable `client_mac_mode` for a
    session with one binding, “Save & Apply”; check `ip -d link show
    pvmac1` (client MAC), `ifstatus` (session up), `tcpdump -i eth0 -e` on
    the port (PADI of the spoof session — with the client MAC, of the regular one — with the port MAC), and IP
    assignment to the client; change the binding to another MAC → the session is re-established, and the client
    receives a new IP; enable the PPPoE relay (S9) and verify that the spoof session and
    a foreign client on the WAN segment both work simultaneously.
12. **Factory reset**: flash drive with `FACTORY_RESET` → device reset (Т8), then
    configure it again (or restore the saved config).
13. **Logs and temperature**: `logread | tail -100`, temperature, one hour under traffic.

## 6. Acceptance Report Form

Record: date, board revision (V1.0/V1.1), PC port type (USB 2.0/3.x),
USB-WiFi adapter model, client PC model/OS, image version
(`sha256` + `r33051-f5dae5ece4`), results for items Т1–Т13 (success/failure +
observation), and separately any deviations from expectations. An item that could not
be checked is marked “not checked”, not successful.
