# R2S PPPoE Bridge

[Русский](README.ru.md) | **English** | [简体中文](README.zh-CN.md)

A bootable OpenWrt image for the NanoPi R2S (SD card) that transparently
bridges PPPoE clients to IP/DHCP.

## Device features

- Port 1 (WAN): one or more PPPoE clients connected to the ISP, with separate
  credentials and multiple simultaneous sessions.
- Port 2 (LAN): an independent DHCP server. Each connected device is bound to
  a specific PPPoE session by MAC address and receives exactly the IP address
  assigned by the ISP over PPPoE. Ethernet/IP ↔ PPPoE/IP traffic is forwarded
  transparently in both directions without NAT.
- Management port (USB-Ethernet gadget with selectable CDC-ECM, RNDIS, or NCM
  emulation): the device appears on the PC as an Ethernet adapter. DHCP assigns
  10.67.0.2 to the PC, while the device itself is available at 10.67.0.1.
- LuCI web interface at 10.67.0.1: PPPoE session status and editing, MAC
  bindings, management-port DHCP, USB emulation selection, and diagnostics.
- Root SSH access through the management port.
- Optional WiFi: when a supported USB WiFi adapter is connected, the device
  automatically starts an open `PPPoEBridge<mac>` access point and assigns
  clients addresses from the 10.67.0.0/24 pool, providing a second path to
  LuCI and SSH.
- Read-only root filesystem (squashfs) and logs in tmpfs. Configuration is
  stored in text-based UCI files and can be edited through the web interface
  or SSH.
- Factory reset using a USB flash drive with a dedicated marker file at boot.
- PPPoE pass-through (relay): transparent forwarding of PPPoE discovery and
  session packets between LAN and WAN alongside the device's own sessions.
  Disabled by default. When enabled, it serves only LAN-side sessions and
  requires a working one-way WAN filter. See `docs/pppoe-relay.md`.
- Client MAC on WAN: a session with `option client_mac_mode '1'` uses macvlan
  with the bound client's MAC address instead of the device port's MAC address.
  Exactly one MAC binding is required; this mode is disabled by default. See
  `docs/pppoe-engine.md`, section 12.

## Prebuilt image

The prebuilt sysupgrade image and its SHA-256 checksum are available in
[Releases](https://github.com/bumberbrod/r2s-pppoe-bridge/releases).
For flashing and first-boot instructions, see `docs/flashing.md`.

## Repository structure

- `build/`: image build files, including `build.sh` (OpenWrt 25.12.5, DTS patch,
  overlay, sysupgrade), `config.seed`, `patches/`, `validate_overlay.py`, and
  `verify_image.sh`. Build output is written to `build/out/`. See `docs/build.md`.
- `files/`: rootfs overlay containing UCI configuration, init and hotplug
  scripts, USB gadget support, the PPPoE engine, WiFi support, and USB flash
  drive factory reset.
- `luci-app-pppoe-bridge/`: LuCI plugin with PPPoE Sessions, Bindings, Status,
  Diagnostics, and Management tabs. Interface source strings are in English;
  translations are in `po/ru` and `po/zh_Hans`.
- `docs/`: design decisions, subsystem documentation, build and flashing
  instructions, diagnostics, and the on-device acceptance checklist.
- `tests/`: host and netns tests for the PPPoE engine, DHCP, LuCI, procd,
  WiFi/reset, PPPoE relay, MAC spoofing, and the built image.

## Building and verification

- Building: `docs/build.md`.
- Flashing and first boot: `docs/flashing.md`.
- On-device acceptance: `docs/acceptance.md`.
- Diagnostics: `docs/troubleshooting.md`.

## License

The project's source code is licensed under the **GNU General Public License
v2 (GPL-2.0)**. The full license text is in `LICENSE`.

The Realtek binary firmware files included in this repository retain their
original license; see `licenses/Realtek-firmware.txt`. OpenWrt and third-party
packages downloaded during the build are distributed under their own licenses.
