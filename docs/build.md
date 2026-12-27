# Building the R2S PPPoE Bridge Image

**English** | [Русский](ru/build.md) | [简体中文](zh-CN/build.md)

The image is OpenWrt 25.12.5 (rockchip/armv8, FriendlyARM NanoPi R2S) built from source:
a DTS patch is required (to switch the OTG port to device mode), which is absent from
the prebuilt images and ImageBuilder. Alexander's decision of 13.10.2026 was a source build.

## What the build produces

| Artifact | Path |
|---|---|
| sysupgrade image (squashfs) | `build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz` |
| release copy of the same image | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| checksums | `build/out/sha256sums.txt` |
| build log | `build/last-build.log` (written in `daemon` mode/when running via systemd-run) |
| source build tree | `$BUILD_ROOT/openwrt`, with the result in the same tree: `bin/targets/rockchip/armv8/` |

The stock name contains no version—this is how OpenWrt 25.12 itself forms the name (the version
is embedded by `append-metadata`). Therefore, `build.sh` places a second copy alongside it
under the release name `openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz`
(the name shows the version and purpose; it is the same file—both copies are compared by
`sha256`). `build/out/` is created by the script and is not committed to git.

Current image: OpenWrt 25.12.5, revision `r33051-f5dae5ece4`; the sha256 of both
copies is in `build/out/sha256sums.txt`.

The image built on 14.10.2026 from master (S1–S6) passed both suites
(`build/verify_image.sh` — 107 checks, `tests/validate_image.sh` — 157 after
fix K1, both green): 11,152,462 bytes (192 MiB after decompression;
ext4(`kernel`)/squashfs partitions), FIT with `usb@ff580000.dr_mode = "peripheral"` and
`usb@ff600000` — `"host"`, 187 packages in the manifest, all 20 overlay files
match `files/` byte-for-byte and by mode (`etc/init.d/usbgadget`,
`etc/init.d/pppoe-bridge`, `etc/init.d/factoryreset-usb` — `0755`), and the symlinks
`etc/rc.d/S19usbgadget`/`K90usbgadget`, `S18pppoe-bridge`/`K87pppoe-bridge`,
`S99factoryreset-usb`, `S50pppoe-relay`/`K50pppoe-relay` are present (otherwise procd
will not start the services at boot). Squashfs occupies 5.30 MiB of the
128 MB partition; the remaining 122.69 MiB is allocated to the writable
`rootfs_data` (the RW layer for `/etc/config`). The image sha256 is
`2f94ac6f85a6d2f06e4beab380069a2a61adcec6ca25b3b97f46617f84b4e625`
(both copies in `build/out/` match). On-device acceptance is covered by `docs/flashing.md`
and `docs/acceptance.md`.

## Build host requirements

Linux x86_64, ~20 GB of disk space, ≥8 GB RAM, and internet access (git.openwrt.org,
downloads.openwrt.org, cdn.kernel.org). Debian/Ubuntu packages:

```sh
sudo apt-get install -y build-essential g++ gawk gettext libncurses-dev \
    libssl-dev zlib1g-dev unzip file rsync wget bison flex texinfo libelf-dev \
    patch diffutils subversion git python3 python3-pyelftools swig libpython3-dev
```

Dependencies are checked by buildroot itself (`make` reports a list of
missing items) and again in `build/build.sh` (`prepare` mode).

## Building from scratch

```sh
git clone https://github.com/bumberbrod/r2s-pppoe-bridge.git
cd r2s-pppoe-bridge
build/build.sh
```

The script performs the following steps: clones `openwrt/openwrt@v25.12.5` into `$BUILD_ROOT/openwrt`,
copies our DTS patch there (`build/patches/*.patch` →
`target/linux/rockchip/patches-6.12/`) and the overlay (`files/` → the tree's `files/`),
updates and installs the feeds, expands `build/config.seed` into `.config`,
runs `make defconfig`, then `make -j$(nproc) download` and `make -j$(nproc)`.

A full build from scratch takes ~2–2.5 hours (clone + feeds + downloading `dl/`
~1.1 GB + toolchain + kernel + packages). The 13.10.2026 run (6 parallel
jobs; sources, feeds, and `dl/` already on disk) took 83 minutes—from launching
`build.sh all` to the finished sha256: preparation (checkout + patches + feeds +
`.config`) ~1.5 minutes, then `make` (download + build) ~81 minutes. Run landmarks
from the journal and tree: unit `openwrt-r2s-build.service` — 17:34:15 → 18:57:16,
`.config` after `defconfig` — 17:35:33, first `make` objects — 17:37,
image in the tree — 18:57:03. Rebuilding the same tree after changing only the
overlay (`files/`, without changing the kernel/configuration—the kernel patch is
recompiled anyway because its file also changed) took 24 minutes (unit
`openwrt-r2s-fix.service` 20:00:18 → 20:24:37), including `prepare` at ~0.5 minutes.
It is therefore convenient to run it in the background; the log is written to `build/last-build.log`:

```sh
build/build.sh daemon        # returns immediately; log: build/last-build.log
tail -f build/last-build.log
```

Individual modes (convenient for debugging):

```sh
build/build.sh prepare       # clone + patches + overlay + feeds + .config
build/build.sh build         # only make (after prepare) + artifact assembly
build/build.sh clean         # make clean (the next build rebuilds everything)
```

Environment variables:

| Variable | Meaning | Default |
|---|---|---|
| `BUILD_ROOT` | build tree directory | `$HOME/openwrt-r2s-build` |
| `OPENWRT_TAG` | OpenWrt tag | `v25.12.5` |
| `OPENWRT_REPO` | source git URL | `https://git.openwrt.org/openwrt/openwrt.git` |
| `JOBS` | make parallelism | `nproc` |
| `OUT_DIR` | where to copy the result | `build/out` |

Rerunning is idempotent: previously downloaded files are not downloaded again, and `.config`
is overwritten from `build/config.seed` (this file, not `.config` in the tree, is the
source of truth for the configuration).

### Memory: cgroup limit and `JOBS`

`make -j$(nproc)` on 8 cores requires ~4–6 GB RAM at peak (gcc/cc1plus). If
the build runs in an environment with a memory limit (an agent/worker systemd scope—
for example, 2.5 GB), cc1plus is killed by the OOM killer and `make` fails
(`*** Terminated`) after as little as an hour. For a background build on such a machine:

```sh
JOBS=6 systemd-run --user --unit=openwrt-r2s-build --collect \
  --property=MemoryMax=10G --no-block \
  /bin/bash -lc 'cd <repo> && JOBS=6 bash build/build.sh all'
systemctl --user status openwrt-r2s-build      # progress/memory
```

This runs the build outside the calling process's cgroup, survives the end of the
agent session, and is visible in `systemctl --user`. The unit's peak memory is shown by
`systemctl --user show openwrt-r2s-build -p MemoryPeak`.

## Verifying the result without hardware

Everything at once with one command each (requires `u-boot-tools` (dumpimage),
`device-tree-compiler` (fdtdump), `e2fsprogs` (debugfs—it is in `/sbin`),
`squashfs-tools`, `python3`; `mtools` is needed only if the boot partition is FAT):

```sh
build/verify_image.sh                # takes the latest image from build/out/
tests/validate_image.sh              # acceptance validation (S5 card), also takes the latest image
tests/validate_image-negative.sh     # negative control for the validator: a mutant image without a package file
```

`tests/validate_image.sh` is the second, "acceptance" suite for the same image
(S5 card): squashfs+overlay layout (read-only root filesystem, space remains after squashfs
for `rootfs_data`—the writable layer for `/etc/config`), byte-for-byte matching of all
overlay files and their modes, presence of 30 required files that come not from `files/`
but from packages (the `ppp` conffile, the `lib/netifd/proto/ppp.sh` handler, `pppd`,
the relay daemon and init script, LuCI plugin files, the WiFi stack with firmware,
`nft`, `dnsmasq`, the network service)—without them the card features do not work,
and before fix K1 their loss was not detected at all; parsing the image's UCI files
(grammar + semantic checks), `busybox ash -n` syntax checks for all scripts,
absence of world-writable files in `/etc`, critical packages in the manifest,
DTB (`dr_mode`), and overlay tools (`fstools`/`uci`/`firstboot`).
Live on-device acceptance is covered by `docs/flashing.md` (flashing and first boot) and
`docs/acceptance.md` (the requirements checklist).

`tests/validate_image-negative.sh` proves that the validator actually guards the image:
it builds a mutant image (removes one required file from the image rootfs and rebuilds
the squashfs/disk with the same partition table, without rebuilding OpenWrt) and requires
the validator to return a failing exit 1 on exactly that check. The negative reference
image and run logs are stored in `build/out/neg/`.

The script unpacks the image (gzip stream + `append-metadata` trailer), identifies
partitions by their contents (boot—ext4 labeled `kernel`, rootfs—squashfs),
extracts the FIT (`kernel.img`) and dumps the DTB from it, checking
`usb@ff580000.dr_mode = "peripheral"` (this is `usb20_otg`) and that USB3
(`usb@ff600000`) remains `host`; it compares the overlay files inside rootfs with
the repository's `files/` byte-for-byte and by mode (every `files/` file must be
in the `OVL` list, otherwise FAIL)—in particular, `etc/init.d/usbgadget` must be
`0755`, and the symlinks `etc/rc.d/S19usbgadget`/`K90usbgadget` must be present, otherwise
procd will not start the gadget (`execlp` returns EACCES on 0644); it checks the gadget
modules (rndis/ecm/ncm/acm, libcomposite, dwc2, configfs, udc-core) and LuCI;
it checks the S4 card stack—WiFi/storage modules (`mt7601u.ko`, `rtl8xxxu.ko`,
`ath9k_htc.ko`, `cfg80211.ko`, `mac80211.ko`, `usb-storage.ko`, `vfat.ko`),
firmware (`mediatek/mt7601u.bin`, `ath9k_htc/htc_9271-1.4.0.fw`,
`rtlwifi/rtl8188eufw.bin`, `rtlwifi/rtl8192eu_nic.bin`), `wpad`, `/sbin/wifi`,
`iw`, the stock subsystem scripts `hotplug.d/ieee80211/10-wifi-detect` (creates
radio sections) and `hotplug.d/block/10-mount` (fstab automounting; our overlay creates
the subsystem directories, see `docs/wifi-reset.md` §3), and that
`/etc/config/wireless` is NOT in the image (the radio configuration
is generated when an adapter appears);
it verifies the image metadata with the stock `fwtool`. The same procedure manually is below.

### 1. The DTS patch is actually in the image

The sysupgrade image is a gzipped disk image (MBR), not a tar archive; OpenWrt metadata
(an fwimage `FWx0` trailer) follows the gzip stream, so `gzip` reports
"trailing garbage"—this is normal. Partitions: 1—ext4 labeled
`kernel` (containing `kernel.img` = FIT with the kernel and DTB, and `boot.scr`), 2—squashfs
(rootfs). Both are marked type `0x83` in the MBR (`scripts/gen_image_generic.sh`):
partitions must be identified by their contents. Check:

```sh
gunzip -k build/out/openwrt-*-nanopi-r2s-squashfs-sysupgrade.img.gz
# 1) Partition LBAs/sizes: sfdisk -d <img> or parse the MBR (entries from byte 446,
#    LBA at offset 8, size at 12)—identify filesystems by the partition signature
# 2) boot partition (ext4, label "kernel") → FIT; for usb0/… see debugfs
dd if=<img> of=boot.part bs=512 skip=<LBA> count=<SECTORS>
/sbin/debugfs -R "ls -l /" boot.part          # kernel.img, boot.scr
/sbin/debugfs -R "dump /kernel.img fit.bin" boot.part
dumpimage -l fit.bin                          # FIT: kernel-1 + fdt-1
dumpimage -T flat_dt -p 1 -o r2s.dtb fit.bin  # fdt-1 (check the number against the listing)
fdtdump r2s.dtb > r2s.dts                     # to a file: grep -q in an fdtdump pipeline
                                              # produces a false FAIL under pipefail (SIGPIPE)
grep -A6 "usb@ff580000" r2s.dts               # expect dr_mode = "peripheral"
```

Device labels (`usb20_otg`) are not preserved in the dtb—the node is addressed by
address: `usb@ff580000` (DWC2 OTG on the R2S), `usb@ff600000`—`usbdrd3` (USB3,
which must remain `host`).

Expected fragment:

```
usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    reg = <0x00000000 0xff580000 0x00000000 0x00040000>;
    ...
    dr_mode = "peripheral";
};
```

### 2. Overlay files (UCI/shell) are valid

```sh
python3 build/validate_overlay.py files/etc/config   # static UCI parsing
sh -n files/etc/init.d/usbgadget                     # init script syntax
```

The script checks semantics as well as syntax: the mgmt address, usb0 membership in
the bridge, the DHCP pool 10.67.0.2–50, the router option, disabled DHCP on wan/lan,
mgmt zone rules (22/80/443/DHCP), forward=REJECT, and the default `usb_mode`.

### 3. Image package contents

The image is a gzipped disk image, not a tar archive (see item 1), so unpack
the partition rather than an archive:

```sh
gunzip -k build/out/openwrt-*-sysupgrade.img.gz
sudo losetup -Pf --show openwrt-*-sysupgrade.img   # /dev/loopNp1 (boot, ext4), p2 (rootfs)
unsquashfs -l /dev/loopNp2 | grep -E 'usb_f_(rndis|ecm|ncm|acm)|libcomposite|dwc2|luci'
```

(The `squashfs-tools` package is required; `build/verify_image.sh` already does all of this.)

The PPPoE relay packages (S6/S9 cards) in the image are: `rp-pppoe-common` (installs
`/etc/config/pppoe`) and `rp-pppoe-relay` (`/usr/sbin/pppoe-relay` +
`/etc/init.d/pppoe-relay`, START=50). Separate kmods for the relay filters are not
needed: the ACL (bridge family, `CONFIG_NF_TABLES_BRIDGE`) and the
one-way WAN filter (netdev family + ingress hook, `CONFIG_NF_TABLES_NETDEV`,
`CONFIG_NETFILTER_INGRESS`) are compiled into `nf_tables.ko`
(`net/netfilter/nft_chain_filter.o`), which is installed by `kmod-nft-core`. The checks
(packages in the manifest, `nf_tables.ko` in rootfs, the `relay` section in the image
disabled by default) are performed by `build/verify_image.sh`; filter behavior is checked by
`tests/relay-netns-test.sh` and `tests/relay-wan-netns-test.sh` on a live kernel.

### 4. Overlay file modes and `rc.d` symlinks

`rsync -a` preserves the `files/` modes in rootfs, but the harness previously compared
only contents—so an image with a non-executable init script passed as "all
OK". At boot, procd invokes `/etc/rc.d/S19usbgadget` via `execlp`, and
a `0644` file produces `EACCES` (the build creates the `rc.d` symlinks even without `+x`—it
invokes `rc.common enable` through `bash`, so the build does not notice the error):

```sh
dd if=disk.img of=root.sqfs bs=512 skip=<rootfs LBA> count=<size>
unsquashfs -ll root.sqfs | grep -E 'usbgadget|firewall.user'
#   -rwxr-xr-x root/root  10390 ... squashfs-root/etc/init.d/usbgadget
#   lrwxrwxrwx root/root     19 ... squashfs-root/etc/rc.d/S19usbgadget -> ../init.d/usbgadget
unsquashfs -q -d out root.sqfs etc/init.d/usbgadget
stat -c '%a %n' out/etc/init.d/usbgadget      # expect 755
```

Overlay configuration files use mode `644` (matching `files/`) and do not need `+x`:
`uci-defaults` is read by the stock `uci_apply_defaults` via source, and configuration
files are parsed by `uci`.

## What goes into the image (the `files/` overlay)

| File | Purpose |
|---|---|
| `etc/config/network` | `br-mgmt` = management bridge (usb0 port), mgmt 10.67.0.1/24; wan=eth0, lan=br-lan (eth1 port) without addresses |
| `etc/config/dhcp` | dnsmasq: the `mgmt` instance (br-mgmt, pool 10.67.0.2–50, router option 10.67.0.1) and the `clients` instance (client bridge, DHCP-only, S2 card) |
| `etc/config/firewall` | mgmt zone: inbound only 22/80/443/DHCP, forward REJECT; wan/lan zones—inbound REJECT, no NAT; `forward lan→wan` for client traffic |
| `etc/config/dropbear` | SSH only on the mgmt interface |
| `etc/config/uhttpd` | LuCI on 10.67.0.1:80 and :443 (self-signed certificate) |
| `etc/config/pppoe-bridge` | bridge configuration schema (S2 + ADDITIONAL + S6/S9/S13 cards): `settings` (including `addr_mode`—default `net30`, `redial_*`, `lcp_echo_*`), the `relay` section (PPPoE relay LAN↔WAN; default `enabled '0'`), empty session[]/binding[]; example—`etc/pppoe-bridge.example` |
| `etc/dnsmasq.clients.conf` | static part of client-segment DHCP: `dhcp-ignore=#known` (the engine generates option 26 with the MTU) |
| `etc/init.d/usbgadget` | USB gadget assembly configuration (START=19): ACM + Ethernet function, binding to the UDC, adding usb0 to br-mgmt; continuous supervision (S14 card): return usb0 to the bridge after re-enumeration, re-bind the UDC when carrier is lost, restart login on ttyGS0 |
| `etc/init.d/pppoe-bridge` | S2 engine (START=18): renders sessions into network/firewall zones, applies them to established sessions, status/stop; also renders the `relay` section into `/etc/config/pppoe`, its filters (the WAN netdev-ingress one-way WAN filter and the client-bridge ACL), and fail-closed behavior (S6/S9 cards) |
| `etc/hotplug.d/iface/99-pppoe-bridge` | S2 PPPoE session events (ifup/ifupdate/ifdown/ifup-failed/free): rules, addresses, DHCP leases, ARP, MSS clamp, redial decision; wan/lan events also restore the relay configuration and rebuild the one-way WAN filter when the port MAC changes (S6/S9 cards) |
| `etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` | USB WiFi adapter appears: open access point `PPPoEBridge<MAC>` on the mgmt network (S4 card) |
| `etc/hotplug.d/block/99-factory-reset` | USB storage appears with a `FACTORY_RESET` file in its root: factory reset (S4 card) |
| `etc/init.d/factoryreset-usb` | scans storage at boot (START=99) and provides `status`—a dry-run report without resetting (S4 card) |
| `usr/lib/pppoe-bridge/wifi-ap.sh` | WiFi AP auto-start logic (shared by hotplug and host checks) |
| `usr/lib/pppoe-bridge/factory-reset.sh` | USB flash drive reset logic (shared by hotplug, init.d, and host checks) |
| `usr/lib/pppoe-bridge/common.sh` | S2 engine logic (shared by init.d, hotplug, and host checks) + S6/S9 relay functions (`pb_relay_*`, including the `pb_relay_wan_guard_*` one-way WAN filter functions) |
| `etc/uci-defaults/70-pppoe-bridge-s1` | first boot: wan/lan MAC from the SD card CID, hostname, time zone |
| `etc/uci-defaults/80-pppoe-bridge` | S2 first boot: render enabled sessions into network before netifd starts |
| `etc/firewall.user` | fw4 extension point (`include` in `etc/config/firewall`); no stock rules—zones and rules live in UCI |
| `etc/pppoe-bridge.example` | complete `pppoe-bridge` example (two sessions + two clients by MAC; the relay is shown disabled) |

The S2 mechanism (half-bridge: removing the public IP from ppp, `<IP/24>.1` on the client
bridge, source-IP policy routing, MAC-based DHCP leases) is described in `docs/pppoe-engine.md`.
Host checks: `tests/pppoe-engine-test.sh` (logic with mocks) and
`tests/dhcp-netns-test.sh` (real dnsmasq + udhcpc in netns, root required).

The S4 packages (WiFi AP + USB flash drive reset) are in `build/config.seed`:
`kmod-mt7601u` (+`mt7601u-firmware`), `kmod-rtl8xxxu` (+`rtl8188eu-firmware`,
`rtl8192eu-firmware`), `kmod-ath9k-htc` (+`ath9k-htc-firmware`), `wpad-mini`
(+`wifi-scripts`, `iw`, `wireless-regdb`, `hostapd-common` as dependencies),
`kmod-usb-storage`, `kmod-fs-vfat`, `block-mount`. The PPPoE relay packages (S6
card) are there as well: `rp-pppoe-common` (installs `/etc/config/pppoe`) and `rp-pppoe-relay`
(`/usr/sbin/pppoe-relay`, `/etc/init.d/pppoe-relay`). `kmod-usb2` (EHCI) is not
installed: RK3328 has no EHCI controller (USB2 is built into the target kernel).
Behavior, verification, and the list of supported chips are in `docs/wifi-reset.md`.

DTS patch: `build/patches/900-arm64-dts-rockchip-nanopi-r2s-usb20-otg-peripheral.patch`
(`usb20_otg.dr_mode: "host" → "peripheral"`—without it `/sys/class/udc` is empty and
the configfs gadget does not start).

## First boot on the device

1. Write the image to the SD card (`dd if=...img.gz` after `gunzip`, or
   `sysupgrade -n` from an existing OpenWrt installation).
2. Connect MicroUSB/USB-C to the PC (a USB 3.x port—4.5 W power budget;
   USB 2.0 provides 2.5 W, which is insufficient under load; see item 1.5 of the research).
3. After a few seconds, **two** devices appear on the PC:
   - `/dev/ttyACM0` (or a COM port)—the device console. Open it with any
     terminal (115200/any speed, CDC-ACM) to get a root shell.
     The default root password is **empty**—this is how OpenWrt works (`ttylogin=0`),
   - an Ethernet adapter (RNDIS on Windows, ECM/NCM on Linux/macOS), to which
     dnsmasq assigns 10.67.0.2.
4. Set a password first: `passwd` (SSH and LuCI work after this).
5. Web: <http://10.67.0.1/> (and https://10.67.0.1/), SSH: `ssh root@10.67.0.1`.
6. Changing the USB emulation class (Windows/Linux):
   `uci set pppoe-bridge.settings.usb_mode='ecm'; uci commit; /etc/init.d/usbgadget restart`,
   then reconnect the cable. `usb_serial '0'` is also available—a gadget with only the
   Ethernet function (no console).

On-device check with one command:

```sh
/etc/init.d/usbgadget status
# usb_mode:     rndis (функция: rndis)
# usb_serial:   1
# UDC:          ff580000.usb
# привязан к:   ff580000.usb
# netdev usb0:  <mac>
# мост br-mgmt: usb0
# надзор:       pid 1234, цикл 5 с
```

## S1 card boundaries

The PPPoE engine (sessions, MAC binding, half-bridge), the `pppoe-bridge` LuCI plugin,
WiFi AP on a USB adapter, and USB flash drive reset are separate cards (S2–S4);
the final image build and acceptance are S5. In this image, `session[]`/`binding[]`
are empty and traffic is not routed through the device.
