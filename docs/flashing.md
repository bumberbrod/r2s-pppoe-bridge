# Flashing, First Boot, and Management (R2S PPPoE Bridge)

**English** | [Русский](ru/flashing.md) | [简体中文](zh-CN/flashing.md)

Operator instructions: from writing the image to an SD card to opening the web interface.
Every check in these instructions is duplicated by host scripts
(`tests/validate_image.sh`, `build/verify_image.sh`)—this document covers what
is done manually on the hardware. The live acceptance checklist is in `docs/acceptance.md`.

What the device is and what it does is covered in `README.md`; how to build the image is covered in
`docs/build.md`.

---

## 0. What you need

| Item | Requirements |
|---|---|
| NanoPi R2S | any revision, 1 GB RAM; an included microSD card is **not required** |
| microSD card | ≥ 1 GB; 4 GB or larger recommended (A1/class 10). The image occupies 192 MiB; the rest of the card is unused (see §2) |
| Card reader | any USB reader; visible under Linux as `/dev/sdX` |
| PC | USB port: **3.x preferred**—the port powers the device (≥ 2.5 W under load: `docs/research/landscape.md` item 1.5) |
| Cable | Micro-USB (R2S) with data lines—a charge-only cable without data lines cannot be used for management |
| Optional | 3.3 V USB-UART adapter for the **CON3** debug header (3 pins, 1500000 baud, `ttyS2`)—if USB management does not start |
| Optional | USB WiFi adapter (chip list—`docs/wifi-reset.md` §1.3)—a second management path |
| Optional | USB flash drive for factory reset (a `FACTORY_RESET` file in its root) |

---

## 1. Verify the artifact

After the build, the image is in `build/out/` (the directory is not committed to git):

```
build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz   # stock OpenWrt name
build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz                 # release copy (same file)
build/out/sha256sums.txt                                                              # checksums for both copies
```

Checksum verification (both copies must match):

```sh
cd build/out
sha256sum -c sha256sums.txt            # expect "OK" on every line
```

Before going on site, it is worth running image acceptance validation once
(unpacking, overlay, UCI, script syntax, permissions, manifest, DTB):

```sh
tests/validate_image.sh                # takes the latest image from build/out
build/verify_image.sh                  # second, "build" check—structure, modules, rc.d
```

---

## 2. Write the image to the SD card

> The card will be completely erased. If you choose the wrong device, you will lose data
> on another disk, so identify the disk first.

```sh
lsblk -d -o NAME,SIZE,MODEL            # find the card, for example /dev/sdb: 7,4G … SD Card
zcat build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz |
    sudo dd of=/dev/sdX bs=4M conv=fsync status=progress                # sdX is the ENTIRE card, not a partition
sync
```

Equivalent (the archive and the stream are the same):

```sh
gunzip -c openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz | sudo dd of=/dev/sdX bs=4M conv=fsync
```

Windows: BalenaEtcher or Rufus in "DD image" mode—use the file as is
(`.img.gz`); manual decompression is not needed.

The resulting card layout (verified by `tests/validate_image.sh`):

| Area | Contents |
|---|---|
| 0–32 MiB | bootloader (idbloader/u-boot) |
| 32–48 MiB | partition 1, ext4 labeled `kernel`: `kernel.img` (FIT: kernel + DTB) and `boot.scr` |
| 48–176 MiB | partition 2, **squashfs**—read-only root filesystem (it contains the entire image, including `/etc/config`) |
| end of partition 2 | at first boot, fstools creates `rootfs_data` here—the **writable layer** (overlay) holding all changes: `/etc/config`, the root password, and SSH keys. Approximately 123 MiB is available for it (122.69 MiB on the built image: squashfs occupies 5.30 MiB of the 128 MiB partition) |

OpenWrt does not use card space beyond the image: no partition is created for it.
If more overlay space is ever needed, that is a separate operation (enlarge partition 2
and run `resize2fs`) and is outside acceptance.

---

## 3. First boot

1. Insert the card into the R2S (contacts facing the board), with the WAN/LAN patch cords disconnected—
   the device does not route anywhere on first boot.
2. Connect **Micro-USB R2S ↔ PC** (this port both powers the device and
   provides the management USB gadget). Powering from a separate charger instead of the PC
   leaves the device without a management port.
3. First boot: 30–60 seconds. During boot, `rootfs_data` is created
   on the card; the device provides nothing over USB at this stage.
4. Readiness is visible over USB: a network adapter appears on the PC (and, with
   the default `usb_serial '1'`, a serial port `/dev/ttyACM0`).

If USB management does not start, inspect the **CON3** console
(3.3 V, `ttyS2`, 1500000 baud; `console=ttyS2,1500000` in both u-boot and the kernel).

---

## 4. Check the USB gadget on the PC

The device is a composite USB gadget: an **Ethernet adapter** (the class is selected
in the configuration: RNDIS by default, or ECM or NCM) + a **CDC-ACM console**
(`usb_serial '0'` disables the console, leaving only Ethernet).

| OS | What appears | How to check |
|---|---|---|
| Linux | network interface `usb0`/`enx…`, with `rndis_host`/`cdc_ether` modules built into the kernel | `ip -br addr` → an interface with address `10.67.0.2`; `dmesg \| tail` — `RNDIS device` / `CDC Ethernet Device` |
| Windows 10/11 | "USB Ethernet/RNDIS Gadget"—usually detected automatically | `ipconfig` → adapter `10.67.0.2`; if there is no address—`ipconfig /renew` |
| macOS | Ethernet adapter (ECM) | "Network" → `10.67.0.2` |

Expected result: **the PC receives `10.67.0.2`, and the device has `10.67.0.1`**
(the dnsmasq `mgmt` instance on the `br-mgmt` bridge, pool `10.67.0.2–10.67.0.50`).

Check the address from the PC:

```sh
ip -br addr show | grep 10.67.0.2          # Linux
ping -c2 10.67.0.1
```

To change the emulation class (if the PC does not support RNDIS—for example, an old Windows
version or a nonstandard driver), use SSH or the `ttyACM0` console:

```sh
uci set pppoe-bridge.settings.usb_mode='ecm'    # or 'ncm'
uci commit pppoe-bridge
/etc/init.d/usbgadget restart
```

Then **reconnect the cable**—the USB class is redefined only upon
reconnection.

CDC-ACM console (if `usb_serial '1'`, the default):

```sh
screen /dev/ttyACM0 115200          # Linux; exit with Ctrl-A K
```

---

## 5. Login: LuCI, SSH, console

The default root password is **empty**—set it first:

```sh
ssh root@10.67.0.1                 # no password; logs in immediately
passwd                             # ← mandatory: without a password, SSH and the web interface are open to everyone in the mgmt segment
```

On the first connection after reflashing, SSH will report a changed host
key—remove the old entry: `ssh-keygen -R 10.67.0.1`.

| Access | Address |
|---|---|
| LuCI (web) | <http://10.67.0.1/> and <https://10.67.0.1/> (self-signed certificate) |
| SSH | `ssh root@10.67.0.1` |
| USB console | `/dev/ttyACM0` on the PC (115200) |
| Board console | CON3 header, 1500000 baud |

The management segment (`10.67.0.0/24`) is **management only**: the firewall
`mgmt` zone permits inbound 22/80/443 and DHCP, with `forward` set to REJECT. Traffic from
here goes neither to WAN nor to the client segment (per the requirements).

LuCI tabs (`docs/luci-plugin.md`): session status, sessions, MAC bindings,
management (device parameters, USB emulation type, reset). If a tab
is empty, check that the plugin is in the image (in OpenWrt 25.12 the package manager is
apk 3.x):

```sh
apk list --installed | grep pppoe-bridge
```

---

## 6. On-device checks (quick set)

```sh
# USB gadget: mode, UDC, bridge binding, supervision
/etc/init.d/usbgadget status
#   usb_mode:     rndis (функция: rndis)
#   usb_serial:   1
#   UDC:          ff580000.usb
#   привязан к:   ff580000.usb
#   netdev usb0:  <mac>
#   мост br-mgmt: usb0
#   надзор:       pid 1234, цикл 5 с

# management is up as designed
ip -4 addr show br-mgmt            # 10.67.0.1/24, usb0 port
cat /tmp/dhcp.leases               # PC lease: 10.67.0.2

# client segment: addressing mode and gateway address (S13 card)
/etc/init.d/pppoe-bridge status    # the "addr_mode: net30" line; the session shows "шлюз …​.26/30"
ip -4 addr show br-lan             # client gateway address (in net30—the second usable /30 address)

# read-only root filesystem; writes go to the overlay
mount | grep -E ' / |/overlay'     # /rom—squashfs (ro), /—overlay (rw)
ls /overlay/upper/etc/config       # ← UCI changes go here (text files, editable with vim)

# logs
logread | grep -E 'usbgadget|pppoe-bridge'
```

Edit the configuration as an ordinary text file, as required by the specifications:

```sh
vi /etc/config/pppoe-bridge        # sessions, MAC bindings, USB mode
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload
```

The configuration schema and engine mechanism are in `docs/pppoe-engine.md`; a complete
configuration example is in `/etc/pppoe-bridge.example` directly on the device.

### 6.1 Client MAC on WAN (S10 card): how to enable it

The mode is enabled **per session** and is disabled by default (existing
configurations are unchanged). The session must have exactly one MAC binding:

```sh
# 1) A binding already exists (the "Bindings" tab or config binding)—check:
#    binding sections are anonymous, uci prints them as @binding[N], and the MAC line
#    precedes session
uci show pppoe-bridge | grep -B1 "session='wan1'"
# expect a pair of lines (client MAC + its session):
#   pppoe-bridge.@binding[0].mac='02:00:00:00:00:05'
#   pppoe-bridge.@binding[0].session='wan1'

# 2) enable the mode for the session
uci set pppoe-bridge.wan1.client_mac_mode='1'
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload      # or LuCI: "Save & Apply"

# 3) inspect the result
uci show network | grep -A4 pvmac1   # config device type macvlan, client MAC
ip -d link show pvmac1               # macvlan with the client MAC, state UNKNOWN/UP
/etc/init.d/pppoe-bridge status      # the session has a WAN-MAC ... (macvlan pvmac1) line
logread | grep -E 'pppoe-bridge|pppd'
```

If there is no binding, the session will not start and will remain in the "waiting for binding"
state (this is not an error): add a binding on the "Bindings" tab and click
"Save & Apply". To disable the mode, run `uci set pppoe-bridge.wan1.client_mac_mode='0'`
and `reload`; the session will restart on `eth0`.

Common mode errors (all are visible in `status`/`doctor` and in `logread`):

| Symptom | Cause | Action |
|---|---|---|
| `client_mac_mode=1, привязки нет — сессия не поднимается (ждёт привязки)` | the session has no MAC binding | add a binding ("Bindings" tab), "Save & Apply" |
| `отказ валидации: у сессии больше одной привязки` | two `config binding` sections target the session | leave one binding (1:N mode is unsupported) |
| `отказ валидации: MAC привязки совпадает с MAC самого устройства` | the binding contains the MAC of `eth0`/`eth1`/`br-lan`/`usb0`/`br-mgmt` | specify the client MAC, not a port MAC |
| `отказ валидации: MAC привязки не unicast` / `широковещательный` / `нулевой` | the binding contains a multicast/broadcast/zero MAC | correct the MAC |
| `отказ валидации: MAC привязки занят другой spoof-сессией` | the same MAC is used in two spoof sessions | assign different MACs to the sessions |
| session is up, but the client has no address | the client changed its MAC (randomization)—the binding still has the old one | `doctor`: «привязанный MAC не виден в арендах»; update the binding |
| `macvlan pvmac1` is absent from `ip link`, session is down | `kmod-macvlan` is absent from the image (old firmware) | flash an S10+ image (`build/verify_image.sh` checks macvlan.ko) |
| relay is enabled—the spoof session does not start | firmware without the S10 change (the filter set contains only the port MAC) | flash an S10+ image; check `nft list table netdev pppoe_relay_wan`—the set must contain the client MAC |

### 6.2 Inbound connections to the client (WAN→LAN, S12 and S15 cards)

By default (when a binding has no `option inbound_mode`), the client behind the bridge is reachable
from outside on any port—as with an ordinary bridge: inbound SSH/VNC/web and ping to
its public IP pass through. The policy is set **on each binding** (different
clients may have different requirements) and is applied by the engine to
`/etc/config/firewall` as a rule with `dest_ip` = that client's IP
(`inb_<session>_<N>`).

```sh
# 1) Binding policy (over SSH; in LuCI—"Bindings" tab → the binding's
#    "Inbound connections (WAN→LAN)" + Save & Apply). Example: client MAC
#    02:00:00:00:00:05 on session wan1—only SSH and VNC.
uci set pppoe-bridge.@binding[0].inbound_mode='ports'   # all | none | ports
uci -q delete pppoe-bridge.@binding[0].inbound_port
uci add_list pppoe-bridge.@binding[0].inbound_port='22'    # SSH
uci add_list pppoe-bridge.@binding[0].inbound_port='5900'  # VNC
uci add_list pppoe-bridge.@binding[0].inbound_port='8080-8090'
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload

# A second client can have a different policy: its binding has its own value.
uci set pppoe-bridge.@binding[1].inbound_mode='none'
uci commit pppoe-bridge && /etc/init.d/pppoe-bridge reload

# 2) inspect the resulting firewall configuration
uci show firewall | grep 'inb_'
#   all:   firewall.inb_N_1='rule' … dest_ip='<client IP>' proto='all'
#   ports: firewall.inb_N_1='rule' … dest_ip='<client IP>' dest_port='22' …
#   none:  правил с dest_ip этого клиента нет
nft list ruleset | grep -A3 'inbound'    # fw4 rules in the forward chain

# 3) check from outside (from another host on the provider network)
ping <client public IP>                      # only in all mode
nc -vz <client public IP> 22                 # a port from the list
```

Common mode errors (visible in `status`/`doctor` and `logread`):

| Symptom | Cause | Action |
|---|---|---|
| inbound connections do not work on any port | the binding has `inbound_mode 'none'` or an empty list in `ports` | set `all` or populate the list + `reload` |
| the wrong port is open | the `ports` list does not match the client service | correct the binding's `inbound_port`, "Save & Apply" |
| `doctor`: `inbound_mode '…' некорректен — привязка …` | typo in the mode (`portz`, `All`, `port`) | use lowercase `all` / `none` / `ports` |
| `doctor`: `inbound_port '…' некорректен — привязка …` | port 0/65536, reversed range, `22 23`, extra hyphen | one entry—one port or an `A-B` range |
| `doctor`: binding rules exist, but inbound traffic does not pass | the session is down (the rule is installed on `ifup`) or the policy was rejected | inspect "Status"/`doctor` and correct the cause |
| `status`/`doctor`: `settings.inbound_mode … устарел` | the configuration remains from the S12 schema (a global setting) | move the mode to the bindings ("Bindings" tab) and delete the old option |
| ping does not pass in `ports` mode | ICMP is not covered by the mode | use `all` for diagnostics, or add a separate ICMP rule |
| inbound connections worked; after a mode change, old sessions remain | changing the mode does not terminate established connections (conntrack) | this is normal: new connections are filtered, while old ones remain until timeout |

### 6.3 Client addressing mode (S13 card): `net30` by default

Starting with the S13 firmware, the client receives the session IP with a `/30` mask, and the device takes
the **second usable address in the same /30 block** (the neighboring gateway): the client ARPs only
for the gateway, and neighbors in the provider /24 are reached through it. The previous behavior (a
`/24` mask) is enabled explicitly: `uci set pppoe-bridge.settings.addr_mode='net24'` +
`reload`. The mode is visible in `/etc/init.d/pppoe-bridge status` (the
`addr_mode: net30` line) and in the LuCI "Status" tab.

```sh
uci show pppoe-bridge.settings.addr_mode    # net30 | net24 | strict32
ip -4 addr show br-lan                      # gateway address: …​.26/30 (net30) or …​.1/24 (net24)
ip route show default                       # on the client: default via …​.26 (gateway inside its /30)
```

| Symptom | Cause | Action |
|---|---|---|
| client received a `/24` mask although the mode is `net30` | the session address is `…​.0`/`…​.3` modulo 4—it cannot be mapped into `/30`, so the session is served as net24 | this is deliberate degradation (a line in "Status"/`doctor`); ask the provider for a different address or leave it as is |
| client has no address after a mode change | the client retains its previous lease until expiration | wait for `dhcp_lease` (2m) or renew the lease on the client (`ipconfig /renew`, Wi-Fi off/on) |
| `doctor`: `адрес шлюза …​ занят клиентом сессии …` | two sessions landed in the same /30 block (one session's gateway = the other session's client address) | put the sessions on different logins/addresses, then `reload` (without it the second session is not addressed) |
| neighbors in the provider /24 cannot be pinged directly | this is the purpose of net30: the client does not ARP for them; they are behind the gateway | test through the gateway (`ping` to a neighbor goes through the tunnel)—this works |
| client sees the gateway but cannot reach the internet | the gateway address was not assigned to br-lan | `ip -4 addr show br-lan`, `logread \| grep pppoe-bridge` (the `ifup … /30` line) |

### 6.4 Rebooting the PC with the R2S connected (S14 card)

The PC can be rebooted without disconnecting the cable: when it shuts down, its USB host
resets the bus, the gadget re-enumerates, and management returns automatically within
a few seconds. `/etc/init.d/usbgadget` supervises the gadget
(a loop every ~5 seconds, running until `stop`/`restart`):

* `usb0` disappeared and reappeared → the port is returned to `br-mgmt`, the link
  is brought up, and `dropbear`/`uhttpd` reload their configurations **once**;
* `usb0` exists but `carrier` is lost (the host reset the bus, and the gadget driver remains
  disconnected) → re-bind the UDC: the gadget is unbound from the controller and
  bound again;
* the `ttyGS0` console lost its process (`login` from `/etc/inittab` is `askfirst`
  and does not restart by itself) → `login` is started again.

Check after rebooting the PC (within ~10 seconds after the adapter appears):

```sh
# on the PC
ip -br addr show | grep 10.67.0.2       # Linux; on Windows/macOS—address 10.67.0.2 in the properties
ping -c2 10.67.0.1

# on the device (SSH or ttyACM0 console)
logread | grep usbgadget | tail -5
#   usb0 исчез — жду пере-энумерации (хост перезагрузился?)
#   usb0 вернулся после пере-энумерации — возвращаю в br-mgmt
#   сервисы управления перечитали конфигурацию (dropbear/uhttpd)
/etc/init.d/usbgadget status            # the "надзор: pid …, цикл 5 с" line
```

If access is absent for more than ~15 seconds, see §10; to forcibly restart
supervision and the gadget: `/etc/init.d/usbgadget restart` (no need to disconnect the cable;
reconnecting the cable still fixes the most severe case—a full R2S reboot).

---

## 7. USB WiFi: a second management path

Insert the WiFi adapter into the **USB-A** port (host). After a few seconds,
an open access point starts:

* SSID: `PPPoEBridge<adapter MAC without colons>` (for example, `PPPoEBridgeaabbccddeeff`);
* the client receives an address from the same `10.67.0.2–10.67.0.50` pool, with gateway/DNS `10.67.0.1`;
* LuCI and SSH are available—and nothing else (the `mgmt` zone has `forward` REJECT).

Supported chips: MediaTek MT7601U, RealTek RTL8188CU/RU / RTL8191CU /
RTL8192CU / RTL8188EU / RTL8192EU, Atheros AR9271 / AR7010. The full list and
mechanism are in `docs/wifi-reset.md` §1.

Check:

```sh
ls /sys/class/ieee80211/           # phy0—the kernel sees the adapter
iw dev                             # type AP, ssid PPPoEBridge…
logread | grep wifi-ap             # «точка доступа «PPPoEBridge…» включена — радио radio0»
cat /tmp/dhcp.leases               # phone/laptop in the 10.67.0.2–50 pool
```

> The access point is **open** (as required: management without prior
> configuration). The root password is empty by default—set `passwd` before
> deployment. If you do not need WiFi, do not insert the adapter; the access point will not start.

---

## 8. Factory reset using a USB flash drive

The trigger is **exactly a `FACTORY_RESET` file in the root** of the USB storage device (case matters).

```sh
# prepare the storage device on the PC (the image kernel supports vfat: kmod-fs-vfat; ext4 is built in)
mkfs.vfat /dev/sdX1
mount /dev/sdX1 /mnt && touch /mnt/FACTORY_RESET && sync && umount /mnt
```

Insert the storage device into USB-A at any time: the device will mount it
**read-only**, detect the file, run `firstboot -y` (erasing the overlay =
factory configuration), and reboot. The storage device itself is not modified.

```sh
# dry-run report without resetting
/etc/init.d/factoryreset-usb status
```

> **Remove the flash drive after the reset.** While storage containing the file remains inserted, the device
> resets on every boot. Neither the internal SD card nor the firmware itself is
> affected—only the overlay is erased (sessions, bindings, password, keys,
> WiFi settings). Details and limitations are in `docs/wifi-reset.md` §2.

---

## 9. Firmware upgrade

From an existing OpenWrt installation on this device:

```sh
scp build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz root@10.67.0.1:/tmp/
ssh root@10.67.0.1
sysupgrade -n /tmp/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz
#          ^ -n = do not preserve settings; without -n, the configuration is carried over from the overlay
```

The device verifies the image metadata itself (`fwtool`), rewrites the partitions, and
reboots. After ~1 minute, management returns at `10.67.0.1`.

Note: `sysupgrade` does **not** touch the card beyond the partitions, but
the preserved configuration remains in the new overlay—when the
`/etc/config/pppoe-bridge` schema changes between versions, `-n` and reconfiguration are safer
(or save a copy of `/etc/config/pppoe-bridge` and restore it afterward).

---

## 10. If something is wrong

| Symptom | What to inspect |
|---|---|
| PC does not detect the adapter | `cat /sys/class/udc` on the device (empty → the DTS patch was not applied or the gadget was not built); `logread \| grep usbgadget`; switch the emulation class with `usb_mode` (§4) |
| Management access disappeared after rebooting the PC (the adapter is visible on the PC, but `10.67.0.1` does not respond) | the host reset the USB bus, and `usb0` did not return to the management bridge; supervision returns the port itself within ≤5 seconds (§6.4)—`logread \| grep usbgadget`, `/etc/init.d/usbgadget status` (the "надзор" line); if that does not help—`/etc/init.d/usbgadget restart`, no need to disconnect the cable |
| `usb0` exists, but the PC does not bring up the adapter (port `carrier` is 0) | the host reset the bus, and the gadget driver remains disconnected; supervision re-binds the UDC itself (`logread`: «пере-bind UDC»); if it recurs—check the cable/PC port and power |
| The `/dev/ttyACM0` console is silent after rebooting the PC | the `login` process on `ttyGS0` was lost (in `/etc/inittab` it is `askfirst` and does not restart by itself); supervision starts `login` again (`logread`: «консоль ttyGS0 без процесса»)—reopen the console on the PC |
| Adapter exists, but there is no address | On the PC—`dhclient`/`ipconfig /renew`; on the device—`logread \| grep dnsmasq`, `ip -4 addr show br-mgmt` |
| "Unknown USB device" in Windows | the RNDIS class was not detected—switch to `ecm`/`ncm` (§4) |
| Device reboots during operation | the PC port is underpowered (USB 2.0—2.5 W): use another port (USB 3.x), a shorter/thicker cable, or power from a 5 V/2 A adapter (USB management does not work in that case) |
| LuCI opens, but tabs are empty | the plugin is not in the image: `apk list --installed \| grep pppoe-bridge` |
| WiFi adapter did not start an access point | `ls /sys/class/ieee80211/` (is there a phy?), chip from the §7 list, `logread \| grep wifi-ap`; if the driver is absent—add the package to `build/config.seed` and rebuild |
| Flash drive did not trigger a reset | the file must be exactly `FACTORY_RESET` in the root, the storage must be USB (not the internal SD), and the filesystem must be vfat/ext4: `/etc/init.d/factoryreset-usb status` |
| Logs from the previous boot are needed | logs are in tmpfs and are cleared on reboot—capture `logread` beforehand; the CON3 console (1500000) sees the entire boot |

---

## 11. Next: acceptance

The live on-device acceptance procedure (what to check, what counts as success, and what remains
outside host checks) is in `docs/acceptance.md`. The device configuration is
stored in text UCI files and can be edited over SSH.
