# R2S PPPoE Bridge Landscape Research

**English** | [Русский](../ru/research/landscape.md) | [简体中文](../zh-CN/research/landscape.md)

Date: 13.10.2026.
Claim statuses: **[confirmed]** — a source/artifact exists;
**[hypothesis]** — a logical consequence requiring on-device verification;
**[not verified]** — no direct confirmation found.

Key project constraints as of the research date: the platform is selected based on
the verdict of this research; 2–4 PPPoE sessions maximum; LAN—a switch with
MAC binding; mgmt segment 10.67.0.0/24—management only (web+SSH),
device = .1, PC = .2.

## TL;DR

| # | Question | Verdict |
|---|--------|---------|
| 1 | USB-Ethernet gadget on a stock R2S | **Feasible.** MicroUSB (V1.0) / USB-C (V1.1) is wired to the RK3328 OTG controller (DWC2). One DTS line (`dr_mode`) + a composite gadget via configfs are required. Board replacement is NOT required. |
| 2 | OpenWrt on R2S | Stock rockchip/armv8 target, release 25.12.5, all required packages in the repository. Squashfs+overlay covers "RO image, only configuration is writable". |
| 3 | PPPoE→IP/DHCP without NAT | Feasible with stock tools (a working reference exists: arcboxlabs/pppoe-half-bridge). Recommendation: flush the IP from ppp + source-IP policy routing + dnsmasq static lease by MAC. |
| 4 | LuCI plugin | Client-side JS views + ubus/rpcd (ucode plugin) + form.Map over UCI. The official skeleton is luci-app-example. |
| 5 | USB flash drive reset | /etc/hotplug.d/block/ + an init.d scan at boot → firstboot -y && reboot. Stock precedents exist. |
| 6 | USB-WiFi AP in the mgmt segment | Drivers/firmware/wpad in the repository (~1.2 MB in squashfs); automatic startup modeled on /etc/hotplug.d/ieee80211/10-wifi-detect; shared br-mgmt with the gadget interface. |

---

## 1. USB-Ethernet gadget on NanoPi R2S — hardware feasibility

### 1.1. Hardware wiring [confirmed by schematics]

According to FriendlyELEC schematic `SCH_NanoPi_R2S_V1.0-1912.pdf`, sheet 10
("MicroUSB: PWR and Slave"), the MicroUSB connector is wired as follows:

```
pin1 VBUS ──→ board power (VDD_5Vin)
pin2 D−   ──→ OTG20_DM  (RK3328, sheet 6)
pin3 D+   ──→ OTG20_DP  (RK3328, sheet 6)
pin4 ID   ──→ via R57 (100R) → OTG20_ID (RK3328, sheet 6)
pin5 GND
```

The board has **no USB-UART bridge**: debug UART2 is routed to a separate
3-pin CON3 connector (DBG_UART, 1500000 baud—see the wiki section
"Configure parameters for serial port"). Therefore, "USB Slave" in
the wiki specification means USB device mode of the SoC OTG controller, not
a hardware serial console.

The V1.1-2009 schematic (`NanoPi-R2S-V1.1-2009-Schematic.pdf`, sheet 10) has the same
sheet, with the connector replaced by **USB-C 16-pin (USB-C1)**, the same
OTG20_DP/DM/ID circuits + CC via R1034/R1035 (5.1K).

Sources:
- https://wiki.friendlyelec.com/wiki/images/5/59/SCH_NanoPi_R2S_V1.0-1912.pdf
- https://wiki.friendlyelec.com/wiki/images/0/0f/NanoPi-R2S-V1.1-2009-Schematic.pdf
- https://wiki.friendlyelec.com/wiki/index.php/NanoPi_R2S ("MicroUSB:
  power input and USB Slave", "Debug Serial Port: 3.3V TTL, 3-pin")

### 1.2. Controller and dr_mode [confirmed by DTS]

RK3328 has a DWC2 USB2.0 OTG controller @ 0xff580000. Mainline
`arch/arm64/boot/dts/rockchip/rk3328.dtsi`:

```
usb20_otg: usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    dr_mode = "otg";                       # SoC default—dual-role
    g-tx-fifo-size = <256 128 128 64 32 16>;   # 6 IN endpoints in device mode
    phys = <&u2phy_otg>;
};
```

But the board-level `rk3328-nanopi-r2.dtsi` (mainline, identical in the
FriendlyELEC kernel-rockchip kernel) overrides it:

```
&usb20_otg { status = "okay"; dr_mode = "host"; };
```

OpenWrt (openwrt-25.12 branch, rockchip patches) does not change dr_mode → in
the stock image the port operates as a host, and no UDC (/sys/class/udc) appears.

**Required delta:** a DTS patch setting `dr_mode = "peripheral"` (sufficient) or
`"otg"`. Integration methods:
- a source build/SDK with a patch to `rk3328-nanopi-r2.dtsi`—the clean path;
- if the image is built only with ImageBuilder: DTB surgery. In the rockchip
  image, the DTB resides inside FIT (`kernel.img` on the boot partition, built
  as `kernel-bin | lzma | fit lzma <dtb>`—see
  `target/linux/rockchip/image/Makefile`). FIT is unpacked with
  `dumpimage`, the DTB is edited with `dtc` (one property), and FIT is rebuilt with
  `mkimage`. This can be implemented in the build pipeline.

### 1.3. OpenWrt packages [confirmed by 25.12.5 repository indexes]

Present in `targets/rockchip/armv8/kmods/6.12.94-1-…/`:
kmod-usb-gadget, kmod-usb-gadget-eth, kmod-usb-gadget-serial,
kmod-usb-gadget-ncm, kmod-usb-gadget-cdc-composite,
kmod-usb-gadget-mass-storage, kmod-usb-gadget-hid, kmod-usb-dwc2,
kmod-usb-roles. Sizes: dwc2 84.5 KB, gadget-eth 24.1 KB,
gadget-serial 15.7 KB, gadget-ncm 10.5 KB, cdc-composite 3.0 KB.

The PHY driver `CONFIG_PHY_ROCKCHIP_INNO_USB2=y` is built into the target kernel
(target/linux/rockchip/armv8/config-6.12). The target declares FEATURES
`usb usbgadget` (target/linux/rockchip/Makefile).

### 1.4. Composite serial + Ethernet gadget [confirmed by precedent]

The mechanism is stock libcomposite/configfs. A working framework precedent:
the `usbdevice` script from friendlyarm/buildroot_device_rockchip (665 lines;
functions adb/mtp/ums/uvc/**acm**/**rndis**/ntb; compositions such as
`USB_FUNCS="rndis acm"`), used by FriendlyELEC on RK3328 boards;
the R2S wiki contains a "Using ADB on Linux Systems" section (ADB works
through the same slave port—device mode on this hardware is used
as a stock feature).

Endpoint budget: 6 TX-FIFO (see the dtsi above). ACM = 2 IN-EP
(interrupt+bulk), RNDIS/ECM = 2 IN-EP → 4 ≤ 6, so they fit.

The requirement for "at least two emulation classes (RNDIS + CDC-ECM/NCM),
selected by configuration" is implemented by rebuilding the configfs gadget from
an init script according to a UCI option: functions = rndis.usb0 | ecm.usb0 | ncm.usb0
(+ acm.GS0 for the debug console). For Windows compatibility, RNDIS
must be the first interface in the configuration (os_desc). Additionally, procd
in OpenWrt 25.12 supports auto-starting consoles on ttyGS* (a rule in
/etc/hotplug.json)—the serial function immediately provides shell access.

No direct public report of "g_ether on R2S" was found **[not verified
on hardware]**—but the entire chain (wiring → dwc2 → driver → software)
is confirmed by documentation; initial on-device verification is part of
first-image acceptance.

### 1.5. Power through the same port [confirmed by measurements]

MicroUSB/USB-C is the R2S's only stock power input. When connected
to a PC, the board is powered by the host VBUS. R2S measurements:
- idle 0.3 A @5V (1.5 W), bidirectional iperf UDP 1G — 0.58 A (2.9 W)
  — stupid-projects.com/posts/benchmarking-the-nanopi-r4s (Dec 2020);
- peak under stress 4.2 W — chandlerswift.com/2023/01/04/new-year-new-router.html.

PC port budgets: USB2 = 2.5 W (marginal, insufficient under load),
**USB3 = 4.5 W (sufficient)**. Recommendation for the product documentation:
connect to a PC USB3 port or through a powered hub/Y-cable;
FriendlyELEC officially requires a 5V/2A adapter.

### 1.6. Verdict for item 1

**The requirement is feasible on a stock R2S; board replacement is unnecessary.**
Delta from the stock OpenWrt image: 1 DTS line (dr_mode) + the
kmod-usb-dwc2/gadget-* packages + an init script to assemble the composite gadget.

### 1.7. Fallback alternatives (if the hardware verdict is not confirmed in practice)

| Board | SoC | 2×GbE | OTG device | OpenWrt profile (25.12.5) | Note |
|-------|-----|-------|-----------|---------------------------|------------|
| NanoPi R2C | RK3328 | internal + RTL8153 | yes—the same "MicroUSB: power+USB Slave" [confirmed by wiki] | friendlyarm_nanopi-r2c | Complete R2S analog |
| NanoPi R2S Plus | RK3328 | internal + RTL8153 | yes—USB-C "power + USB update in maskrom", +ADB; separate USB-C debug-UART [wiki] | only in master (absent in 25.12.5) | +32GB eMMC; maskrom = BootROM device mode—hardware proof of OTG |
| NanoPi R4S(E) | RK3399 | 2× internal | USB-C power/OTG (maskrom) [wiki] | friendlyarm_nanopi-r4s(-enterprise) | More powerful, more expensive, unnecessary |
| Orange Pi R1 Plus (LTS) | RK3328 | internal + RTL8153 | USB-C OTG (OTG advertised for ADB) | xunlong_orangepi-r1-plus(-lts) | R2S analog |
| Radxa E20C | RK3528 | 2×GbE | USB-C: "Install OS on eMMC via USB" (maskrom) [docs.radxa.com/e/e20c] | radxa_e20c | Availability in Russia—check |
| Radxa E52C | RK3582 | 2×2.5GbE | USB-C (maskrom) [docs.radxa.com/e/e52c] | radxa_e52c | Excessive CPU |
| Banana Pi R2/R3 | MT7623/MT7986 | 4-5 ports | connectors and OTG—verify against schematics [not verified] | mediatek targets | Different target, different price class |

Prices (approximate, not verified on 13.10.2026): R2S/R2C ~$25–33,
R2S Plus ~$30–35, OPi R1 Plus LTS ~$20–26, E20C ~$25–35, R4S ~$50–70.

---

## 2. OpenWrt on R2S [confirmed]

- Target: rockchip/armv8, FEATURES includes `usb usbgadget squashfs ext4`.
- Current release: **25.12.5** (kernel 6.12.94). R2S images:
  `openwrt-25.12.5-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz`
  (+ ext4 variant).
- ImageBuilder:
  `https://downloads.openwrt.org/releases/25.12.5/targets/rockchip/armv8/openwrt-imagebuilder-25.12.5-rockchip-armv8.Linux-x86_64.tar.zst`,
  profile `friendlyarm_nanopi-r2s` (in the release profiles.json, 47
  profiles total; `friendlyarm_nanopi-r2s-plus` exists only in master).
- Packages (index.json of the aarch64_generic 25.12.5 feeds): base — ppp,
  ppp-mod-pppoe (13 KB), dnsmasq/dnsmasq-full, ip-full, rpcd, uhttpd,
  block-mount (fstools), wpad-mini (455 KB)/hostapd-mini (284 KB);
  luci — luci, luci-base, luci-mod-admin-full, etc.
- Squashfs+overlay: rootfs RO (squashfs); overlay (rootfs_data,
  formatted by fstools on first boot; mkf2fs+e2fsprogs in the target's
  DEFAULT_PACKAGES); pivot-overlay to /; /tmp—tmpfs (the syslog
  ring buffer writes there, as does /tmp/dhcp.leases). What is actually written to the overlay:
  /etc/config/* (UCI), dropbear keys, and anything we add ourselves.
  The requirement "RO image, only configuration is writable" = the stock OpenWrt model.
- The package manager in 25.12 is **apk** (not opkg): packages.adb indexes.

---

## 3. Transparent PPPoE→IP/DHCP converter

### 3.0. Several PPPoE sessions on one WAN port [confirmed]

PPPoE is a session protocol (RFC 2516): several sessions on one
Ethernet interface are distinguished by Session-ID/Host-Uniq. In OpenWrt, use N
`config interface` sections with `option proto pppoe`, `option device eth0`
(the same physical port), each with its own login/password; netifd starts
a separate pppd per section → devices `pppoe-<name>`. mwan3 is unnecessary
(there is no balancing/failover; routing is by source IP).
Risk: the provider BRAS may limit the number of simultaneous sessions per
line/MAC—confirm with the provider during acceptance **[hypothesis-risk]**.

### 3.1. Reference implementation (proof of feasibility)

**github.com/arcboxlabs/pppoe-half-bridge** (AGPL-3.0, ★25) + the article
arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration: a "PPPoE Offload
Device" on stock OpenWrt—dialing 1–3 sessions, assigning the public
IP to a downstream router via DHCP, without NAT. In production: >5 Gbit/s PPPoE on
BPI-R4 Pro. Their mechanism (start-half-bridge.sh, 300 lines, read in full):

1. hotplug iface/ifup on a pppoe interface → a script per session;
2. **`ip addr flush dev pppoe-N`**—the public IP is removed from the ppp
   interface → no race with local delivery (the root problem of
   "my IP = client IP");
3. on the downstream port, the device takes `<pubIP /24>.1` (e.g.
   120.36.5.67 → port = 120.36.5.1/24), DHCP pool start=<IP offset>,
   limit=1 → the client receives exactly the public IP with /24 and gw=x.x.x.1;
4. policy routing: `ip rule from <subnet>/24 table 100+N`;
   `ip route replace default dev pppoe-N table 100+N`;
5. firewall: masq=0 on the wan zone (no NAT);
6. static ARP for the downstream IP (some routers do not respond to
   unicast ARP probes → periodic disconnects);
7. when the IP changes—bounce the downstream link to force DHCP renew;
8. LCP echo interval=1 for fast redial; 60-second DHCP lease.

The license is AGPL—we take the mechanism and write our own code.

### 3.2. Approaches considered

**A. Half-bridge following arcbox (flush ppp IP + policy routing + DHCP /24).**
Advantages: production-proven, stock packages (ppp, dnsmasq, ip-full), no
fighting the local routing table, robust clients
(/24 mask, gateway inside the subnet). Disadvantages: the device takes x.x.x.1 in each
provider subnet (a dummy address—harmless); the client considers the entire
/24 on-link → ARP "to nowhere" for neighbors in the /24 (can be suppressed by proxy_arp on
LAN if desired—see 3.3).

**B. /32 + off-subnet gateway.** Client: X/32, gw = the device's private IP
(192.168.9.1) via an on-link host route. Advantages: no provider addresses
occupied, one router option for everyone. Disadvantages: some
clients are finicky about an off-subnet gw (Windows 10/11 and Linux dhclient
handle it—confirmed by DrayTek "PPPoE pass-through" practice;
embedded clients are questionable) **[hypothesis, verify in QA]**.

**C. Existing packages/projects.**
- rp-pppoe (rp-pppoe-common/server is in the repository) and pppoe-relay—the
  "client dials PPPoE through us itself" model; does not meet the requirements (the client uses
  DHCP). Unsuitable.
- "IP unnumbered"—the equivalent of B at the interface level; not packaged
  as a ready-made solution in OpenWrt; for N sessions it scales no more cleanly than A/B.
- odhcpd—IPv4 DHCP is weaker than dnsmasq (static MAC pins are more convenient in
  dnsmasq); keep dnsmasq.

### 3.3. Recommended architecture (for our requirements: one LAN port → switch, MAC binding, 2–4 sessions)

```
                 WAN eth0 (one port, VLAN if needed)
                  ├─ pppoe-wan1 (login1) ─┐
                  ├─ pppoe-wan2 (login2) ─┤  netifd: N proto pppoe sections
                  └─ …                    │
LAN eth1 → br-pppoeclients                │
   client MAC_A ──DHCP──► X1 (session 1 IP) │ gw = x1.1/24
   client MAC_B ──DHCP──► X2 (session 2 IP) │ gw = x2.1/24
```

1. **Session/binding configuration** — UCI `/etc/config/pppoe-bridge`:
   `config session` (name/user/password/…) + `config binding`
   (mac → session). Edited with vim/LuCI (item 4).
2. **ip-up hook** (hotplug.d/iface, as in arcbox): on a session ifup event:
   - `ip addr flush dev pppoe-wanN`;
   - compute gw_i = <IP/24>.1; `ip addr replace gw_i/24 dev br-X`
     (secondary addresses on the LAN bridge, one per unique
     provider /24);
   - `ip rule add from <IP>/32 table 100+N` + `ip route replace default
     dev pppoe-wanN table 100+N` (targeted /32 rules—resistant to
     two sessions having the same /24);
   - write a dnsmasq fragment to /tmp/dnsmasq.d/ (conf-dir in OpenWrt by
     default): `dhcp-host=<mac>,<IP>` +
     `dhcp-option=tag:…,3,<gw_i>` (+ option 6 DNS from
     /tmp/ppp/resolv.conf.pppoe-wanN with usepeerdns) → SIGHUP dnsmasq
     (rereads hostsdir/conf without restarting);
   - static ARP: `ip neigh replace <IP> lladdr <mac> dev br-X nud
     permanent`;
   - nft: tcpmss clamp-to-pmtu on forward to/from pppoe-wanN (MTU 1492) +
     DHCP option 26=1492 for clients.
3. **dnsmasq on LAN**: `dhcp-ignore=#known` (do not respond to foreign MACs),
   static mode via dhcp-host. The LAN input firewall zone permits only client
   DHCP/ARP; everything else is forwarded.
4. **Inbound traffic**: traffic arriving at X from ppp—after flushing the address from ppp,
   it is not local → connected route x.x.x.0/24 dev br-X → ARP (static)
   → to the client. **No NAT in either direction.** masq=0.
5. **rp_filter**: loose mode (2) on LAN, because replies are asymmetric across
   interfaces **[hypothesis—verify in QA]**.
6. **proxy_arp on LAN** (optional): respond to ARP for any addresses in the
   provider /24 except those assigned to clients → "subnet neighbors"
   communicate through the tunnel, emulating full transparency. X is not
   proxied (a connected route through the same interface—the kernel does not
   respond) **[hypothesis, typical kernel behavior]**.

Fault tolerance: a session goes down → the ip-down hook cleans rules/dnsmasq
fragment/ARP; the IP changes on redial → an update + short lease (60s)
updates the client without a link bounce (bounce is optional).

**Risks:** BRAS limit on N sessions/line; IP change on reconnect
(the client updates via DHCP renew, with an unavailability window ≈ half the lease);
duplicate sessions with the same IP (providers do not do this); MTU—
addressed by clamp+option 26; security: LAN clients are externally visible at
public IPs (this is the requirement), mgmt is inaccessible from WAN/LAN clients
(firewall zones).

---

## 4. LuCI plugin [confirmed by the luci 25.12 tree]

The current approach is **client-side JS views** (ES5 view.extend) +
**ubus over rpcd**; Lua controllers are unnecessary. Minimal skeleton
(based on the official `luci-app-example`, applications/luci-app-example in
openwrt/luci, openwrt-25.12 branch):

```
luci-app-pppoe-bridge/
├── Makefile                      # LUCI_TITLE/LUCI_DEPENDS=+luci-base, include luci.mk
├── htdocs/ru/luci-static/resources/view/pppoe-bridge/
│   ├── sessions.js               # form.Map('pppoe-bridge'): TypedSection session/binding
│   └── status.js                 # rpc.declare({object:'pppoe-bridge', method:'status'})
├── root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json     # admin/... menu items
├── root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json      # read/write uci: pppoe-bridge; ubus object
├── root/usr/share/rpcd/ucode/pppoe-bridge.uc                 # status(): sessions/IP/uptime (ucode)
└── root/etc/uci-defaults/80_pppoe-bridge                     # default /etc/config/pppoe-bridge
```

- Editing lists (sessions + MAC bindings)—form.Map over UCI
  (GridSection/TypedSection), following the pattern in luci-app-example/form.js.
- Status—an rpcd plugin in **ucode** (/usr/share/rpcd/ucode/*.uc),
  called from JS via rpc.declare; example—example.uc. Read session
  status from ubus network.interface / ifstatus.
- Live examples of similar complexity: luci-app-rp-pppoe-server (simple
  form views), luci-app-watchcat, luci-app-sqm (form+status).
- Package build: a custom feed in ImageBuilder/SDK (packages in the project),
  PKGARCH=all (JS+JSON, no compilation).

---

## 5. Factory reset using a USB flash drive [confirmed by the mechanism]

- block-mount (fstools) installs /etc/hotplug.d/block/10-mount—the
  hotplug.d/block directory is active; ACTION=add events for block devices
  arrive both when devices are inserted and at boot (procd coldplug replays
  uevents for devices that are already inserted).
- Reset: `firstboot -y && reboot` (firstboot → factoryreset/jffs2reset—
  erase the overlay, return to the squashfs default).
- Design: `/etc/hotplug.d/block/99-factory-reset`—on partition add:
  blkid → if USB (via /sys/block/*/device → usb) → mount ro → look for
  `FACTORY_RESET` in the root → firstboot -y && reboot. Plus a backup
  init.d (START≈99) with the same scan for a possible coldplug vs USB
  enumeration race **[race hypothesis—adding a safeguard]**.
- Required packages: kmod-usb2, kmod-usb-storage, kmod-fs-vfat—all are in
  the target repository (verified in 25.12.5).
- Precedents: stock OpenWrt failsafe/firstboot; vendor practice of
  recovery from USB (Turris Omnia medkit—u-boot level; ours is
  userland level, simpler and sufficient).

## 6. USB-WiFi AP in the mgmt segment [item 6 required on 13.10.2026]

- **(a) Drivers/firmware** (all in the rockchip/armv8 25.12.5 kmods repository,
  AP mode via mac80211): kmod-mt7601u 30.6KB (+fw 26.3KB),
  kmod-rtl8xxxu 74.6KB (+rtl8188eu-fw 10.7KB/rtl8192eu-fw 21KB),
  kmod-ath9k-htc 37.4KB (+ath9k-common 122KB, +fw 61.1KB),
  kmod-rt2800-usb (RT5370), kmod-mt76x0u/mt76x2u/mt7921u,
  kmod-rtl8812au-ct 532KB. Base: kmod-cfg80211 189.6KB +
  kmod-mac80211 368.9KB. Total +~1.1–1.3MB in squashfs.
- **(b) hostapd**: wpad-mini 455KB (image default—wpad-basic-mbedtls
  553KB)—wpad-mini/hostapd-mini (284KB) is sufficient for an open AP.
- **(c) Automatic startup**: stock /etc/hotplug.d/ieee80211/10-wifi-detect
  (wifi-scripts package): on ACTION=add phy → `wifi config` +
  `ubus call network.wireless retry`. Our variant: a custom hotplug script
  20-pppoebridge-ap: reads the phy MAC from /sys/class/ieee80211/*/macaddress,
  writes UCI wifi-device/wifi-iface (ssid "PPPoEBridge<mac6hex>",
  mode ap, network mgmt, encryption none) → wifi reconf. Adapter
  removal—the section identified by path survives removal (the phy path is stable per USB port).
- **(d) Unified mgmt segment**: `config device` br-mgmt (ports: usb0),
  `config interface mgmt` proto static 10.67.0.1/24; wifi-iface →
  network mgmt → both access paths in one bridge, one dnsmasq scope on br-mgmt:
  pool 10.67.0.2–10.67.0.199 (first client = .2—the "PC=.2" requirement),
  option 3/6 → 10.67.0.1. Firewall: mgmt zone input ACCEPT tcp/80,443,22
  + dhcp/dns, forward REJECT. No pool overlap—one scope.

## 7. Sources

- R2S schematics: wiki.friendlyelec.com (PDF V1.0-1912, V1.1-2009)
- Mainline DTS: github.com/torvalds/linux — rk3328.dtsi,
  rk3328-nanopi-r2.dtsi; FriendlyELEC kernel: github.com/friendlyarm/kernel-rockchip
- OpenWrt 25.12.5: downloads.openwrt.org/releases/25.12.5 (targets/
  rockchip/armv8: profiles.json, kmods index, imagebuilder); the
  openwrt/openwrt@openwrt-25.12 tree (rockchip image/Makefile, patches-6.12,
  base-files sbin/firstboot, fstools Makefile, procd hotplug.json,
  wifi-scripts hotplug 10-wifi-detect)
- R2S power: stupid-projects.com/posts/benchmarking-the-nanopi-r4s;
  chandlerswift.com/2023/01/04/new-year-new-router.html
- PPPoE half-bridge: github.com/arcboxlabs/pppoe-half-bridge (code,
  EXAMPLE.md), arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration;
  forum.mikrotik.com/t/rb5009ug-s-in-pppoe-half-bridge-script/269483
  (demand and practice: MSS clamp, mgmt lockdown)
- usbdevice (Rockchip configfs gadget): github.com/friendlyarm/
  buildroot_device_rockchip (usbdevice-wrapper)
- LuCI: github.com/openwrt/luci@openwrt-25.12 —
  applications/luci-app-example (Makefile, menu.d, acl.d, rpcd ucode,
  form.js, rpc.js)
