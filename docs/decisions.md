# Decisions on Open Questions

**English** | [Русский](ru/decisions.md) | [简体中文](zh-CN/decisions.md)

Decisions by Alexander. Date: 13.10.2026.

1. **USB gadget / platform.** Alexander's hypothesis (13.10.2026):
   The R2S MicroUSB port emulates a USB slave serial device ⇒ the OTG controller is already in
   device mode ⇒ we attach a composite gadget (serial + RNDIS/CDC-ECM/NCM, selected by
   configuration) to the same port via configfs. Work item
   t_c945795d verifies: dr_mode in the DTS, kmod-usb-gadget-* in the repository,
   compatibility with the serial console, and the power budget when powered by PC USB.
   If confirmed, the board remains R2S; otherwise, we use a board with OTG.
2. **Number of PPPoE sessions:** design for a maximum of 2–4 concurrent sessions.
3. **LAN port:** multiple devices via a switch, with device↔session
   MAC binding strictly by MAC address.
4. **Management port (USB-Ethernet, 10.67.0.0/24):** management only —
   LuCI + SSH; traffic from it is not routed into PPPoE sessions.
   Device = 10.67.0.1; the PC adapter receives 10.67.0.2 via DHCP.
5. **WiFi management (Alexander's addition, 13.10.2026).** When a
   USB-WiFi adapter is connected to the USB-A host port, an open AP is automatically
   brought up: SSID PPPoEBridge<mac-address> (normalized
   from “PPPoEBrigge”), DHCP from the 10.67.0.0/24 pool, management only
   (web + SSH). Design detail: bridge the mgmt interfaces (usb-gadget + wlan)
   into a single br-mgmt with one DHCP scope so that the pools do not
   overlap.
6. **PPPoE pass-through relay (Alexander's addition, 13.10.2026).**
   PPPoE frames (discovery+session) are transparently relayed LAN↔WAN:
   clients behind port 2 can establish their own PPPoE sessions to the provider
   in parallel with the device's own sessions. Implementation — stage
   S6 (t_1fc908d6), default — enabled.
7. **Client addressing (Alexander, 14.10.2026).** Two modes, UCI
   `option addr_mode`: 'net24' (default, synthesized /24, gateway .1 — any
   DHCP client) and 'strict32' (exactly /32 + default via option 121/249 —
   for clients that can handle an off-subnet gateway).
8. **Redial policy (Alexander, 14.10.2026).** The reconnection
   interval is configurable (holdoff/max/auth-holdoff,
   lcp-echo), with a long pause after an authentication failure — protection
   against being banned for PAP/CHAP flooding with an incorrect password. Implementation — S2-ДОП
   (t_e096ec09).
9. **LuCI localization (Alexander, 15.10.2026).** The plugin and base LuCI —
   at least three languages: English (source msgid), Russian, and Chinese
   (simplified). Standard LuCI i18n (po→lmo, i18n packages). Stage S7.
10. **Failure diagnostics (Alexander, 15.10.2026).** Failure causes
    must be visible: a “Diagnostics” tab in LuCI (pppd/engine/
    dnsmasq/relay logs + human-readable causes) and the `doctor` CLI over SSH.
    Stage S8.
11. **Client MAC on WAN (Alexander, 16.10.2026).** We are implementing a mode in
    which the PPPoE session is established with the bound client's MAC
    (macvlan interface pvmacN on top of the provider port), rather than the MAC
    of eth0. Motivation: each session has its own MAC on WAN — bypassing
    provider limits on “sessions per MAC/port”, and the provider's session accounting
    maps to specific devices; it is also a fallback if the BRAS
    mishandles multiple sessions from one MAC (Host-Uniq).
    Enabled per session (`option client_mac_mode '1'`), disabled by default
    — existing configurations are unchanged. Mechanics,
    limitations, and races — `docs/pppoe-engine.md` §12; stage S10.
12. **Inbound WAN→LAN forwarding (Alexander, 17.10.2026).** On-device acceptance
    on 17.10.2026 showed that forwarding was only lan→wan, and inbound connections to
    a client's public IP (SSH/VNC/ping) were blocked by the wan zone. An urgent fix
    restored forwarding with the static section `config forwarding wan_lan`, but
    Alexander's requirement is to make this a **setting**, not a constant:
    UCI `option inbound_mode` = `all` (default, “transparent bridge” —
    the previous behavior and what was tested on-device on 17.10), `none` (inbound
    connections prohibited, only replies to outbound connections) or `ports` (only the
    ports/ranges listed in `list inbound_port`). Control — the “PPPoE
    Forwarding” tab in LuCI (second section) + UCI over SSH. The engine
    rejects invalid values with a log entry (visible in `doctor`/`status`); no default
    is substituted for a typo. Mechanics and boundaries — `docs/pppoe-engine.md`
    §13; stage S12.
13. **net30 addressing mode — new default (Alexander, 17.10.2026).** Analysis of
    the net24 defect: the client receives a /24 mask, treats the entire provider /24
    as on-link, and ARPs for neighbors directly; the device does not respond to that ARP
    (`proxy_arp=0`; with `1`, clients reject the assigned address due to an ARP conflict —
    on-device acceptance on 15.10.2026), and communication with neighbors in the provider segment
    is dead even though they are reachable through the tunnel. strict32 removes the defect but
    breaks on macOS's poor support for options 121/249 — macOS devices are the primary clients.
    Solution: a third mode, `net30` — the client receives the session IP with a /30 mask, and
    the device takes the SECOND usable address of the same /30 block (the neighboring gateway):
    the client ARPs only for the gateway, and everything else goes through it; the mask and gateway
    are delivered by ordinary options 1 and 3, so any DHCP client understands the mode,
    including macOS. `net30` is designated the **default**; `net24` remains for
    compatibility, and `strict32` is unchanged. Deliberate edge cases:
    an address `…​.0/…​.3` modulo 4 cannot be mapped into a /30 — such a session
    is served as net24 (degradation with a log/status entry, not a failure:
    otherwise a quarter of provider addresses would be left without connectivity); two sessions in
    one /30 block are incompatible (one session's gateway = the other session's client address) — the second
    is not assigned an address, with the cause in the log/status; mixed modes are supported.
    Stage S13, mechanics and checks — `docs/pppoe-engine.md` §5.1.
14. **Inbound forwarding — policy for EACH binding (Alexander, 18.10.2026,
    correction to decision 12 during on-device S12 acceptance).** The S12 setting was
    global (`settings.inbound_mode` for the entire device), but there are
    multiple clients with different policies: one needs only VNC, another —
    full access. Alexander pointed out the discrepancy during acceptance. Decision:
    the mode and port list move to the `binding` section
    (`option inbound_mode`, `list inbound_port`; if the option is absent — `all`, i.e.
    the previous “transparent bridge” behavior for that client). The engine installs in
    `/etc/config/firewall` a rule PER BINDING with `dest_ip` = the public IP
    of the client for that session (`inb_<session number>_<N>`): `all` — one
    `proto 'all'` rule (all ports and protocols, including ping), `ports` — a rule for
    each port without `proto` (fw4 expands it to tcp+udp), `none` — no rule.
    Rules are generated on `ifup`/`ifupdate` (following IP changes)
    and removed on `ifdown` and when the binding is deleted.
    **The static `config forwarding wan_lan` has been removed from the image** — and this
    is the main consequence: wan→lan zone forwarding permits ANY inbound traffic
    to ALL clients at once and would override the per-binding policy (`ports 5900` for
    one would mean nothing next to `none` for another). The guard
    `build/validate_overlay.py` has been rewritten: wan→lan forwarding in the image is a
    build error, `lan→wan` is mandatory, and `settings.inbound_mode` is prohibited in the shipped
    configuration. Configuration left over from S12 continues to work: the old setting
    is read as a DEPRECATED default for bindings without their own option (with a
    log entry, in `status`, `doctor`, and a warning on the “Bindings” tab), and
    the engine removes its `inbound_N` rules on the first generation. Mechanics —
    `docs/pppoe-engine.md` §13, stage S15.
15. **WAN flap — staggering session redials (Alexander, 18.10.2026, “install everything”).**
    When `eth0` flaps, all PPPoE sessions go down at once, and their netifd pauses were
    identical: after the pause, PADI from every session went out in one burst. On a
    restrictive BRAS this looks like a flood, and when the link bounces the burst
    repeats — discovery from our MAC may be rejected for minutes.
    Decision: each session has its OWN initial holdoff — `redial_holdoff` +
    (i−1)×`redial_stagger` (i is the enabled session number, the same as for the
    policy-routing table and inbound rule; authentication failure — `redial_auth_holdoff`
    + (i−1)×step), then the pause doubles from its own value up to
    `redial_max_holdoff`. The value is passed to `option holdoff` in the `proto
    pppoe` section and to the engine's own timer. The default step is 3 s — less than
    the five-second PADO wait in pppd (`PADI_TIMEOUT` in ppp-2.5.2) and greater than
    one second; 0 disables staggering. Cost: after a flap, sessions do not return
    simultaneously (up to (N−1)×step seconds apart) — this is deliberate. Mechanics,
    rationale, and checks — `docs/pppoe-engine.md` §14, stage S16.
16. **Resilience to LAN port flaps and WiFi hotplug (Alexander, 18.10.2026).**
    Routine operations such as “the client cable was reseated”, “the switch was rebooted”,
    and “the USB-WiFi adapter was removed/reinserted” must not require a device reboot
    and must not lose leases. Decision: (a) the engine's LAN side (gateway addresses,
    static ARP entries, policy routing, sysctl) is restored from the state of
    established sessions by the `pb_lan_reconcile` function on a client bridge interface
    event (`hotplug.d/iface`, work item S17) — when netifd recreates
    `br-lan`, it does not restore these entries, and without a gateway address dnsmasq does not
    serve the range; (b) the `clients` dnsmasq instance is not restarted on a flap
    (`--bind-dynamic` picks up the address), and the `pb_dnsmasq_ensure` guard
    starts it only if the process has actually died, without losing the lease
    file; (c) removing the WiFi adapter shuts down the radio (`wifi down`), disables
    our AP section, and kills any zombie hostapd by its EXACT pid (searching by the
    configuration path `/var/run/hostapd-<phy>.conf`, not by a cmdline substring —
    incident of 27.09.2026); reinsertion brings the AP up again on the same
    radio section (the binding is the USB port `path`; the `phy` name may change).
    Deliberate boundary: netifd does not emit a carrier-only event to hotplug.d
    (“no hotplug.d calls for link up”), so a static ARP entry lost during a flap
    is restored at the next interface/reload event rather than
    immediately; connectivity is not interrupted meanwhile (ordinary ARP). If on-device acceptance
    shows that netifd does not send `ifupdate` even after USB adapter re-enumeration,
    the remedy is to call the same function periodically from the supervisor. Mechanics and
    checks — `docs/pppoe-engine.md` §15, `docs/wifi-reset.md` §1.5, stage S17.
17. **“Stale” BRAS session after a flap — short return delay
    (Alexander, 18.10.2026).** On-device observation: during a link flap (and during
    a session restart when the provider device has already gone down), PADT does not reach the BRAS;
    the BRAS retains the old session until its own timeout and rejects fresh
    authentication (“already authorized”). Our `auth_holdoff`=600
    extended the outage from one minute to ten. We cannot lengthen the flood of attempts — that risks a
    BRAS ban.
    Failure analysis (ppp-2.5.2): “busy” and “incorrect password” arrive via the SAME
    path — PAP/CHAP-Nak → `PAP authentication failed` → pppd exit 19 →
    `AUTH_TOPEER_FAILED`. Neither the code nor the timing distinguishes them; the BRAS
    text is printed only as `Remote message` and is arbitrary (RADIUS
    `Reply-Message`), so it cannot be a trigger. Therefore, we recognize not the failure but
    the CONTEXT: the session was working moments ago with THESE SAME credentials and did not go down
    at our request — meaning the BRAS most likely still holds the old session.
    Decision: in this case the pause starts at `redial_stale_holdoff` (60 s) and
    doubles up to `redial_auth_holdoff` (60, 120, 240, 480, 600…); the
    “freshness” window for the disconnect is `redial_stale_window` (600 s). An incorrect password on
    a stable link, the first connection “from scratch”, credential edits, and a disconnect older than the window
    retain the previous 600 s. The ladder converges to `redial_auth_holdoff`, i.e.
    it adds four short pauses (60, 120, 240, 480 s), after which the interval
    is the previous one — 600 s; no additional PAP/CHAP flooding is introduced.
    Separately recorded (item 2 of the work item): pppd DOES SEND PADT on a clean shutdown
    (`PPPOEDisconnectDevice` → `sendPADT`), but this is a single frame without retries;
    it cannot leave over a dead link, and pppd does not send it if the line has already
    hung (`auth.c:753`, “XXX we may not be able to do this if the line has
    hung up!”); the `Sent PADT` line is printed in the log even when sending fails.
    We do not resend PADT: the previous session's session-id is not stored reliably, and
    the shell engine has no means to send raw 0x8863 frames. Mechanics, checks, and
    boundaries — `docs/pppoe-engine.md` §16, stage S18.
