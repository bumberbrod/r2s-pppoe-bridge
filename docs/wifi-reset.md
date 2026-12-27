# Management WiFi AP and Factory Reset via USB Flash Drive (work item S4)

**English** | [Русский](ru/wifi-reset.md) | [简体中文](zh-CN/wifi-reset.md)

Two independent mechanisms that work “without a console”:
1. **WiFi AP** — a WiFi adapter plugged into the USB-A port brings up an open
   management access point (a second way into LuCI/SSH alongside the USB gadget);
2. **Factory reset** — a USB flash drive with a `FACTORY_RESET` file in its root
   returns the device to its factory configuration and reboots it.

Both features concern management; they do not affect the client PPPoE segment
(work items S2/S6).

---

## 1. WiFi AP in the Management Segment

### 1.1. Behavior

| Event | What the device does |
|---|---|
| A WiFi adapter is plugged into USB-A | uevent `ieee80211` (`ACTION=add`) → entry point `/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap`: radio section in `/etc/config/wireless` + access point section + `wifi up <radio>` — **without operator intervention** |
| The adapter was inserted before power-on | the same, but the event arrives during boot: procd replays uevents for already connected devices (coldplug) after switching to the main rootfs |
| Repeated uevent / manual `wifi up` | nothing changes: sections are keyed by adapter (`path`/`phy`/`macaddr`), and a repeated call is idempotent |
| Adapter removal | uevent `ieee80211` (`ACTION=remove`) → the radio is shut down (`wifi down <radio>`), our access point is disabled (`disabled 1`), the “phy → radio” registry entry is removed, and any zombie hostapd that outlived the adapter is stopped by exact pid (work item S17, §1.5) |
| Reinsertion | `ACTION=add` → the radio section and access point are found by their binding (`path`), the AP is enabled again, and the radio is brought up (`wifi up`); no second section appears — even if the kernel assigned a different `phy` name (§1.5) |
| Another adapter (different port/model) | its own radio section and access point appear; old sections remain inactive (the adapter is absent) |
| `ACTION=change` | the configuration is unchanged: this event also arrives for channel/neighbor noise changes, and netifd handles bringing the interface up |

What an access point client receives:

* an address from **the same management pool** as the USB gadget: `10.67.0.2–10.67.0.50`
  (the `mgmt` dnsmasq instance on the `br-mgmt` bridge, work item S1); gateway and DNS — `10.67.0.1`;
* access to LuCI (`http://10.67.0.1/`, `https://…`) and SSH (`ssh root@10.67.0.1`);
* **and nothing else**: the `mgmt` firewall zone permits inbound only on 22/80/443 and
  DHCP, with `forward` — REJECT. A WiFi client is not routed outside and cannot reach
  the client segment (where clients access the provider network with public IPs,
  work item S2 — WiFi has no path there).

The access point is **open** (`encryption none`) — this is required by the specification:
management comes up without prior configuration. The SSID is `PPPoEBridge<adapter MAC without
colons>`; for example, for `aa:bb:cc:dd:ee:ff` it is `PPPoEBridgeaabbccddeeff`:
the name shows exactly which adapter brought up the AP (with two adapters, there are two
APs with different names).

> Security. The SSID is open, so anyone within radio range who sees it can access
> management. The default `root` password is empty — set it
> (`passwd`) before deployment. If WiFi management is not needed, simply do not
> plug in the adapter (the AP will not come up) or remove it. The management segment
> is isolated from WAN and from the client segment — this is not a transit WiFi network.

### 1.2. What Is Created in `/etc/config/wireless`

Sections are generated when an adapter appears (there is no `/etc/config/wireless`
in the image). Example for a `phy0` adapter on port `…/usb2/2-1/2-1:1.0`:

```
config wifi-device 'radio0'
	option type 'mac80211'
	option path 'platform/ff600000.usb/usb2/2-1/2-1:1.0'   # binding to the USB port
	option band '2g'
	option channel '11'
	option htmode 'HT20'

config wifi-iface 'radio0_pbap'          # our access point (work item S4)
	option device 'radio0'
	option mode 'ap'
	option network 'mgmt'                # → br-mgmt, pool 10.67.0.2–50
	option ssid 'PPPoEBridgeaabbccddeeff'
	option encryption 'none'
	option disabled '0'

config wifi-iface 'default_radio0'       # standard wifi-scripts section
	option device 'radio0'
	option network 'lan'                 # client segment — not allowed
	option disabled '1'                  # forcibly disabled by our script
```

How the script selects the radio section: by the `path` options (stable — the USB port path),
`phy` (name from `/etc/board.json`), or `macaddr`; if there is no section, the standard
`/sbin/wifi config` detection is invoked first (it populates `band`/`channel`/
`htmode` from nl80211 data), and only if that also fails is a
minimal custom section created (`band` based on adapter capabilities, `channel auto`).
**A second radio section is never created for the same adapter** — otherwise netifd
would start two hostapd instances on one phy.

### 1.3. Supported WiFi Chips

The image contains drivers, firmware, and hostapd for three common USB families
(size estimate — landscape item 6; the `cfg80211`+`mac80211` base, `iw`,
`wireless-regdb`, and `wifi-scripts` are pulled in as dependencies):

| Package | Chips | Firmware | Band |
|---|---|---|---|
| `kmod-mt7601u` | MediaTek MT7601U (Ralink) | `mt7601u-firmware` | 2.4 GHz |
| `kmod-rtl8xxxu` | RealTek RTL8188CU/RU, RTL8191CU, RTL8192CU (firmware in the driver), RTL8188EU, RTL8192EU | `rtl8188eu-firmware`, `rtl8192eu-firmware` | 2.4 GHz |
| `kmod-ath9k-htc` | Atheros AR9271, AR7010 | `ath9k-htc-firmware` | 2.4 GHz |
| `wpad-mini` | — (hostapd/wpa_supplicant) | — | — |

Other families are **not included** (they can be added with a custom package — the automatic
AP bring-up script does not depend on the driver; it only needs a phy in
`/sys/class/ieee80211`): `kmod-rt2800-usb` (RT5370 etc.),
`kmod-mt76x0u`/`mt76x2u`/`mt7921u` (5 GHz, mt7921u — Wi-Fi 6),
`kmod-rtl8812au-ct` (dual-band 802.11ac). D-Link/Atheros adapters based on
`carl9170` are also not included.

`kmod-usb2` (EHCI) is deliberately not installed in the image: the RK3328 has no EHCI controller
— the USB-A port is served by the USB3 host (`dwc3`/`xhci`), and USB2 support is built into
the target kernel (`target/linux/rockchip/armv8/config-6.12`: `USB_EHCI_HCD=y`,
`USB_XHCI_HCD=y`, `USB_DWC3_HOST=y`).

### 1.4. How to Check (on the Device)

```sh
# 1) the adapter is visible to the kernel: a phy has appeared
ls /sys/class/ieee80211/            # phy0 … ; MAC: cat /sys/class/ieee80211/phy0/macaddress
iw dev                              # access point interface (wlan0…), SSID

# 2) automatic bring-up worked
logread | grep wifi-ap              # «точка доступа «PPPoEBridge…» включена — радио radio0, …»
uci show wireless                   # radio sections + <radio>_pbap section (network mgmt, encryption none)

# 3) the radio is actually up
ubus call network.wireless status   # up: true, ifname, ssid
iw dev wlan0 info                   # type AP, ssid PPPoEBridge…

# 4) the client landed in the management pool
#    (connect from a phone/laptop and, on the device:)
cat /tmp/dhcp.leases                # assignment from 10.67.0.2–10.67.0.50
ip -4 addr show br-mgmt             # 10.67.0.1/24, with wlan0 in the port list
```

Why a WiFi client ends up in the bridge at all: the access point section specifies
`network 'mgmt'`, and for each network interface netifd adds the wireless
device as a port to that network's bridge (in wifi-scripts this is
`wireless-device.uc → netifd.interface_handle_link({name: net, ifname: dev})`;
for `mgmt` this is `br-mgmt` with address 10.67.0.1/24 from S1). The same bridge is served by
the single `mgmt` dnsmasq instance with pool `10.67.0.2–10.67.0.50`, so
no separate DHCP range is created for WiFi; host checks verify
configuration consistency (test W8), while actual address assignment to a WiFi client is checked during
on-device acceptance (work item S5).

Automatically (without hardware), the same behavior is checked by
`tests/wifi-reset-test.sh` (mocked `ieee80211` and `block` uevents, 155 checks).

### 1.5. Removal and Reinsertion (work item S17)

Removing an adapter is a routine operation, but it requires cleanup: if our
access point is left enabled, netifd will try to bring up the AP on the disappeared
adapter, and hostapd, having outlived its interface, will occupy the ctrl socket and interfere with
the next insertion.

What `ACTION=remove` does (`pb_ap_down` in `/usr/lib/pppoe-bridge/wifi-ap.sh`):

1. finds the radio section: from the `/tmp/pppoe-bridge/ap.<phy>` registry (the entry
   is created on `add`), or, if the registry is absent, by the radio section's `option phy`;
   if the `phy` name has already been assigned to ANOTHER adapter (the remove event arrived late),
   the MAC in the registry will not match the current one — cleanup of the old adapter is not performed, and the new adapter's AP
   is not shut down;
2. `wifi down <radio>` — standard shutdown: netifd stops hostapd;
3. disables OUR access point section (`<radio>_pbap`, `disabled 1`) — it
   no longer comes up on the disappeared adapter; operator sections are not touched;
4. kills any zombie hostapd: searches `/proc` for processes by the configuration path of THIS EXACT phy
   (`/var/run/hostapd-<phy>.conf`; see `mac80211.sh` in wifi-scripts),
   waits `PB_AP_HOSTAPD_GRACE` seconds for it to exit by itself, then sends TERM and
   (after `PB_AP_HOSTAPD_KILL_GRACE`) KILL to the **exact** pids. Mass killing by
   cmdline substring is prohibited (the 27.09.2026 incident involving a production service);
5. removes the registry entry for this phy.

Reinsertion (`ACTION=add`) finds the radio section by the USB port `path`,
enables our access point, and brings up the radio (`wifi up`). The `phy` name,
which the kernel may assign differently (`phy0` → `phy1`), does not matter: the section binding is
the port path. If the adapter is inserted into a DIFFERENT port, its own radio section appears:
this is a different adapter for binding purposes, and an AP must not be duplicated on the same phy.

The “phy → radio” registry resides in tmpfs: it is absent after a reboot, but coldplug
sends `add` again for the inserted adapter and the entry is restored.
If `remove` arrives without an entry (for example, the profile was brought up manually),
fallback lookup by `option phy` is used; if nothing is found, the engine writes “nothing
to shut down” and touches nothing.

What has been verified without hardware (`tests/wifi-reset-test.sh` W9–W12): `wifi down`,
disabling our section, registry removal, stopping zombie hostapd by exact
pid (the fixture uses a real process with a hostapd cmdline), reinsertion under
a different phy name (same radio section, `wifi up`, no duplicates), remove without
a registry entry (lookup by `option phy`), and remove for an unknown phy (nothing is shut down).
Real hostapd on hardware must be checked by on-device acceptance: the
“insert → remove → insert” scenario and `ps w | grep hostapd` (there must be no
zombie).

### 1.6. Boundaries

* Bands and channels — whatever the adapter supports; with `channel auto`, hostapd selects
  the channel itself (ACS), or the first available channel if the driver does not support ACS.
* One adapter = one access point (the `mgmt` network). Multiple adapters — one AP
  each; no separate networks/pools are created.
* An open access point plus the 2.4 GHz channel of neighboring networks in an apartment building —
  an expected reduction in speed; WiFi here is only for management.
* Region/power — `wireless-regdb` in the image; the country is not set in the radio
  configuration (not critical for an open management AP).

---

## 2. Factory Reset via USB Flash Drive

### 2.1. Behavior

| Event | What the device does |
|---|---|
| A USB flash drive with a `FACTORY_RESET` file in its root is inserted | Mounts the medium **read-only** (`mount -o ro`), checks the file → `firstboot -y` (erasing the overlay = factory configuration) → `reboot` |
| The same, but the file is absent | Nothing: ro mount, check, unmount. The medium is not modified |
| The medium is already mounted (an enabled `/etc/config/fstab` entry: the standard `10-mount` runs before our `99-factory-reset`) | We do not mount it ourselves — a second `mount` of the same superblock would return `EBUSY` (ro versus rw). The trigger file is read at the **existing** mount point, and someone else's mount point is not unmounted (the medium is still only read) |
| An internal SD card partition (`mmcblk*`) with such a file | Ignored: only **USB** media trigger a reset |
| The flash drive was inserted before power-on | The `block` event may precede the appearance of the `/dev` node — so the same scan is repeated at boot (`/etc/init.d/factoryreset-usb`, `START=99`) |
| A reset is already running | Repeated events (a second partition, reinsertion) are rejected by a marker in `/tmp` |
| `firstboot` failed | No reboot (otherwise the device would reboot without being reset), and the marker is removed — inserting the medium again will retry the reset |

The trigger is **exactly the `FACTORY_RESET` file in the root** of the medium (case-sensitive).
During the check, the medium is mounted read-only and is never modified:
the file is neither renamed nor deleted.

> **The flash drive must be removed after the reset.** While a medium containing the `FACTORY_RESET`
> file is inserted, the device resets on **every** boot: after rebooting,
> the overlay is at defaults again, while the file remains on the medium. This is a deliberate choice —
> “the reset reads the medium but does not write to it”.

What is erased: the entire overlay — that is, **all** accumulated configuration
(`/etc/config/*`: PPPoE sessions, MAC bindings, root password, SSH keys,
WiFi settings). The device returns to the state “as after the initial flashing”.

### 2.2. Medium: How to Prepare It

```sh
# on the PC: a filesystem understood by the image kernel (kmod-fs-vfat in the image; ext4 in the kernel)
mkfs.vfat /dev/sdX1                 # or mkfs.ext4, mkfs.exfat — see boundaries
mount /dev/sdX1 /mnt && touch /mnt/FACTORY_RESET && sync && umount /mnt
```

### 2.3. How to Check (on the Device)

```sh
# dry-run report: what is visible, WITHOUT resetting
/etc/init.d/factoryreset-usb status
#   сброс не запускался (маркера /tmp/.factoryreset-usb.done нет)
#   sda1: найден FACTORY_RESET — при вставке или загрузке устройство сбросится в дефолт

# log
logread | grep factoryreset-usb

# manually (the same operations as the script; mount the medium ro):
mkdir -p /tmp/fr && mount -o ro /dev/sda1 /tmp/fr && ls /tmp/fr; umount /tmp/fr
```

Automatically (without hardware): `tests/wifi-reset-test.sh` — a mocked run of
`block` uevents: the order `mount -o ro` → `firstboot -y` → `reboot`, a medium without the file,
a non-USB partition, a repeated event, and a `firstboot` failure.

### 2.4. Boundaries and Risks

* The kernel of the image mounts what it supports: `vfat` (`kmod-fs-vfat` in the image), `ext4`
  (built into the target kernel). `exfat`/`ntfs`/`f2fs` — only if the
  corresponding kmod packages are added to `build/config.seed`.
* If the medium is already mounted by someone else (the operator enabled its entry in
  `/etc/config/fstab` — `auto_mount '1'` by default, and the standard `10-mount`
  runs before our `99-factory-reset`), the reset still triggers:
  we do not perform our own `mount` (it would return `EBUSY` on an ro/rw conflict for the same
  superblock), `FACTORY_RESET` is checked at the existing mount
  point, and someone else's mount point is **not** unmounted — it is outside our scope.
* A partition table is not required (a “superfloppy” with FAT also works), but on
  a medium with multiple partitions, the first partition where the file is found triggers the reset.
* The reset is irreversible and triggers “upon insertion” — a flash drive containing this file must not
  be kept near the device “just in case”.
* `firstboot -y` erases the overlay **without** touching squashfs (read-only root filesystem) or
  the internal SD card: the firmware itself and hardware settings are preserved.
* The device reboots — management (LuCI/SSH) will be unavailable during boot;
  client PPPoE sessions will also be unavailable.

---

## 3. Packages and Files in the Image (work item S4)

The package list is in `build/config.seed`; required symbols are checked by
`build/build.sh`, and presence in the image by `build/verify_image.sh` (step 4) and the manifest.

| File (overlay) | Purpose |
|---|---|
| `etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` | WiFi adapter arrival event |
| `usr/lib/pppoe-bridge/wifi-ap.sh` | automatic access point bring-up logic (shared by hotplug and tests) |
| `etc/hotplug.d/block/99-factory-reset` | USB medium arrival event |
| `etc/init.d/factoryreset-usb` | boot-time scan (START=99) + `status` (dry-run report) |
| `usr/lib/pppoe-bridge/factory-reset.sh` | reset logic (shared by hotplug, init.d, and tests) |

Environment dependencies and standard tools (checked by `build/verify_image.sh`):

* the hotplug subsystem directories (`/etc/hotplug.d/ieee80211`, `/etc/hotplug.d/block`)
  are created by our own overlay — the `99-pppoe-bridge-ap` and
  `99-factory-reset` files reside in these directories. procd invokes subsystem scripts
  under the generic “directory exists” rule (`isdir` in
  `package/system/procd/files/hotplug.json`), so a directory containing our script is
  already a sufficient condition: no packages are needed for this;
* `wifi-scripts` (pulled in by `kmod-cfg80211`) provides `/sbin/wifi` (radio detection
  and interface bring-up) and the standard `10-wifi-detect` — it creates
  `wifi-device`/`wifi-iface` sections when an adapter appears;
* `block-mount` provides `/sbin/block`, standard automatic mounting via
  `/etc/config/fstab` (its `10-mount` runs before our
  `99-factory-reset` — see §2.4), and the fstab configuration for the operator.

Tests: `tests/wifi-reset-test.sh` (host mocks, 155 checks) —
`sh -n` + `busybox ash -n` + shellcheck are clean. The on-device hardware check (real
adapter, real flash drive) is part of image acceptance (work item S5, docs/acceptance.md).
