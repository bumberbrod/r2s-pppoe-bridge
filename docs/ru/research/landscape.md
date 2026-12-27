# Исследование ландшафта R2S PPPoE Bridge

[English](../../research/landscape.md) | **Русский** | [简体中文](../../zh-CN/research/landscape.md)

Дата: 13.10.2026.
Статусы утверждений: **[подтверждено]** — есть источник/артефакт;
**[гипотеза]** — логическое следствие, требует проверки на железе;
**[не проверено]** — прямого подтверждения не найдено.

Ключевые проектные ограничения на дату исследования: платформа выбирается по
вердикту этого исследования; сессий PPPoE — 2–4 макс; LAN — коммутатор с
MAC-привязкой; mgmt-сегмент 10.67.0.0/24 — только управление (веб+SSH),
устройство = .1, ПК = .2.

## TL;DR

| # | Вопрос | Вердикт |
|---|--------|---------|
| 1 | USB-Ethernet gadget на штатном R2S | **Достижимо.** MicroUSB (V1.0) / USB-C (V1.1) разведён на OTG-контроллер RK3328 (DWC2). Нужна 1 строка в DTS (`dr_mode`) + composite-гаджет через configfs. Замена платы НЕ требуется. |
| 2 | OpenWRT на R2S | Штатный таргет rockchip/armv8, релиз 25.12.5, все нужные пакеты в репо. Squashfs+overlay покрывает «RO-образ, пишется только конфиг». |
| 3 | PPPoE→IP/DHCP без NAT | Решаемо штатными средствами (есть работающий референс arcboxlabs/pppoe-half-bridge). Рекомендация: flush IP с ppp + policy-routing по source IP + dnsmasq static-lease по MAC. |
| 4 | LuCI-плагин | Client-side JS views + ubus/rpcd (ucode-плагин) + form.Map поверх UCI. Официальный скелет — luci-app-example. |
| 5 | Сброс флешкой | /etc/hotplug.d/block/ + init.d-скан при загрузке → firstboot -y && reboot. Прецеденты штатные. |
| 6 | USB-WiFi AP в mgmt-сегмент | Драйверы/прошивки/wpad в репо (~1.2 MB в squashfs); автоподъём — по образцу /etc/hotplug.d/ieee80211/10-wifi-detect; общий br-mgmt с gadget-ифейсом. |

---

## 1. USB-Ethernet gadget на NanoPi R2S — аппаратная осуществимость

### 1.1. Железная разводка [подтверждено схемами]

По схеме FriendlyELEC `SCH_NanoPi_R2S_V1.0-1912.pdf`, лист 10
(«MicroUSB: PWR and Slave»), разъём MicroUSB:

```
pin1 VBUS ──→ питание платы (VDD_5Vin)
pin2 D−   ──→ OTG20_DM  (RK3328, лист 6)
pin3 D+   ──→ OTG20_DP  (RK3328, лист 6)
pin4 ID   ──→ через R57 (100R) → OTG20_ID (RK3328, лист 6)
pin5 GND
```

На плате **нет USB-UART моста**: отладочный UART2 выведен на отдельный
3-pin коннектор CON3 (DBG_UART, 1500000 baud — см. вики, раздел
«Configure parameters for serial port»). Следовательно, «USB Slave» в
спецификации вики = USB device-режим OTG-контроллера SoC, а не
аппаратная последовательная консоль.

Схема V1.1-2009 (`NanoPi-R2S-V1.1-2009-Schematic.pdf`, лист 10): тот же
лист, разъём заменён на **USB-C 16-pin (USB-C1)**, те же цепи
OTG20_DP/DM/ID + CC через R1034/R1035 (5.1K).

Источники:
- https://wiki.friendlyelec.com/wiki/images/5/59/SCH_NanoPi_R2S_V1.0-1912.pdf
- https://wiki.friendlyelec.com/wiki/images/0/0f/NanoPi-R2S-V1.1-2009-Schematic.pdf
- https://wiki.friendlyelec.com/wiki/index.php/NanoPi_R2S («MicroUSB:
  power input and USB Slave», «Debug Serial Port: 3.3V TTL, 3-pin»)

### 1.2. Контроллер и dr_mode [подтверждено DTS]

RK3328 имеет USB2.0 OTG-контроллер DWC2 @ 0xff580000. Mainline
`arch/arm64/boot/dts/rockchip/rk3328.dtsi`:

```
usb20_otg: usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    dr_mode = "otg";                       # дефолт SoC — dual-role
    g-tx-fifo-size = <256 128 128 64 32 16>;   # 6 IN-эндпоинтов в device-режиме
    phys = <&u2phy_otg>;
};
```

Но бордовый `rk3328-nanopi-r2.dtsi` (mainline, идентично в ядре
FriendlyELEC kernel-rockchip) переопределяет:

```
&usb20_otg { status = "okay"; dr_mode = "host"; };
```

OpenWRT (ветка openwrt-25.12, патчи rockchip) dr_mode не меняет → в
стоковом образе порт работает host'ом, UDC (/sys/class/udc) не поднимается.

**Необходимая дельта:** патч DTS `dr_mode = "peripheral"` (достаточно) или
`"otg"`. Способы внедрения:
- сборка из исходников/SDK с патчем к `rk3328-nanopi-r2.dtsi` — чистый путь;
- если образ собирается только ImageBuilder'ом: хирургия DTB. В rockchip
  образе DTB лежит внутри FIT (`kernel.img` на boot-разделе, собирается
  как `kernel-bin | lzma | fit lzma <dtb>` — см.
  `target/linux/rockchip/image/Makefile`). FIT распаковывается
  `dumpimage`, DTB правится `dtc` (одно свойство), FIT пересобирается
  `mkimage`. Реализуемо в пайплайне сборки.

### 1.3. Пакеты OpenWRT [подтверждено индексами репо 25.12.5]

В `targets/rockchip/armv8/kmods/6.12.94-1-…/` присутствуют:
kmod-usb-gadget, kmod-usb-gadget-eth, kmod-usb-gadget-serial,
kmod-usb-gadget-ncm, kmod-usb-gadget-cdc-composite,
kmod-usb-gadget-mass-storage, kmod-usb-gadget-hid, kmod-usb-dwc2,
kmod-usb-roles. Размеры: dwc2 84.5 KB, gadget-eth 24.1 KB,
gadget-serial 15.7 KB, gadget-ncm 10.5 KB, cdc-composite 3.0 KB.

PHY-драйвер `CONFIG_PHY_ROCKCHIP_INNO_USB2=y` встроен в ядро таргета
(target/linux/rockchip/armv8/config-6.12). Таргет декларирует FEATURES
`usb usbgadget` (target/linux/rockchip/Makefile).

### 1.4. Composite-гаджет serial + Ethernet [подтверждено прецедентом]

Механика — штатный libcomposite/configfs. Рабочий фреймворк-прецедент:
скрипт `usbdevice` из friendlyarm/buildroot_device_rockchip (665 строк;
функции adb/mtp/ums/uvc/**acm**/**rndis**/ntb; композиции вида
`USB_FUNCS="rndis acm"`), применяемый FriendlyELEC на RK3328-платах;
вики R2S содержит раздел «Using ADB on Linux Systems» (ADB работает
через тот же slave-порт — device-режим на этом железе эксплуатируется
штатно).

Бюджет эндпоинтов: 6 TX-FIFO (см. dtsi выше). ACM = 2 IN-EP
(interrupt+bulk), RNDIS/ECM = 2 IN-EP → 4 ≤ 6, помещаемся.

Требование «не менее двух классов эмуляции (RNDIS + CDC-ECM/NCM),
выбирается конфигом» реализуется пересборкой configfs-гаджета из
init-скрипта по UCI-опции: functions = rndis.usb0 | ecm.usb0 | ncm.usb0
(+ acm.GS0 для отладочной консоли). Для Windows-совместимости RNDIS
должен идти первым интерфейсом в конфиге (os_desc). Дополнительно: procd
в OpenWRT 25.12 умеет auto-start консоли на ttyGS* (правило в
/etc/hotplug.json) — серийная функция сразу даёт shell-доступ.

Прямого публичного отчёта «g_ether на R2S» не найдено **[не проверено
на железе]** — но вся цепочка (разводка → dwc2 → драйвер → софт)
документально подтверждена; первичная проверка на устройстве — часть
приёмки первого образа.

### 1.5. Питание через тот же порт [подтверждено замерами]

MicroUSB/USB-C — единственный штатный вход питания R2S. При подключении
к ПК плата питается от VBUS хоста. Замеры R2S:
- idle 0.3 A @5V (1.5 W), двунаправленный iperf UDP 1G — 0.58 A (2.9 W)
  — stupid-projects.com/posts/benchmarking-the-nanopi-r4s (дек 2020);
- пик под stress 4.2 W — chandlerswift.com/2023/01/04/new-year-new-router.html.

Бюджет портов ПК: USB2 = 2.5 W (впритык, под нагрузкой недостаточно),
**USB3 = 4.5 W (достаточно)**. Рекомендация в документацию изделия:
подключать к USB3-порту ПК либо через хаб с питанием/Y-кабель;
FriendlyELEC штатно требует адаптер 5V/2A.

### 1.6. Вердикт п.1

**Требование достижимо на штатном R2S, замена платы не нужна.**
Дельта к стоковому OpenWRT-образу: 1 строка DTS (dr_mode) + пакеты
kmod-usb-dwc2/gadget-* + init-скрипт сборки composite-гаджета.

### 1.7. Запасные альтернативы (если вердикт по железу не подтвердится на практике)

| Плата | SoC | 2×GbE | OTG device | OpenWRT-профиль (25.12.5) | Примечание |
|-------|-----|-------|-----------|---------------------------|------------|
| NanoPi R2C | RK3328 | внутр. + RTL8153 | да — тот же «MicroUSB: power+USB Slave» [подтверждено вики] | friendlyarm_nanopi-r2c | Полный аналог R2S |
| NanoPi R2S Plus | RK3328 | внутр. + RTL8153 | да — USB-C «power + USB update in maskrom», +ADB; отдельный USB-C debug-UART [вики] | только в master (в 25.12.5 нет) | +32GB eMMC; maskrom = BootROM device-режим — железное доказательство OTG |
| NanoPi R4S(E) | RK3399 | 2× внутр. | USB-C питание/OTG (maskrom) [вики] | friendlyarm_nanopi-r4s(-enterprise) | Мощнее, дороже, без надобности |
| Orange Pi R1 Plus (LTS) | RK3328 | внутр. + RTL8153 | USB-C OTG (заявлен OTG для ADB) | xunlong_orangepi-r1-plus(-lts) | Аналог R2S |
| Radxa E20C | RK3528 | 2×GbE | USB-C: «Install OS on eMMC via USB» (maskrom) [docs.radxa.com/e/e20c] | radxa_e20c | Наличие в РФ — проверять |
| Radxa E52C | RK3582 | 2×2.5GbE | USB-C (maskrom) [docs.radxa.com/e/e52c] | radxa_e52c | Избыточен по CPU |
| Banana Pi R2/R3 | MT7623/MT7986 | 4-5 портов | разъёмы и OTG — уточнять по схемам [не проверено] | mediatek-таргеты | Другой таргет, другая ценовая лига |

Цены (ориентировочно, не верифицировано 13.10.2026): R2S/R2C ~$25–33,
R2S Plus ~$30–35, OPi R1 Plus LTS ~$20–26, E20C ~$25–35, R4S ~$50–70.

---

## 2. OpenWRT на R2S [подтверждено]

- Таргет: rockchip/armv8, FEATURES включает `usb usbgadget squashfs ext4`.
- Актуальный релиз: **25.12.5** (ядро 6.12.94). Образы R2S:
  `openwrt-25.12.5-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz`
  (+ ext4-вариант).
- ImageBuilder:
  `https://downloads.openwrt.org/releases/25.12.5/targets/rockchip/armv8/openwrt-imagebuilder-25.12.5-rockchip-armv8.Linux-x86_64.tar.zst`,
  профиль `friendlyarm_nanopi-r2s` (в profiles.json релиза, всего 47
  профилей; `friendlyarm_nanopi-r2s-plus` есть только в master).
- Пакеты (index.json фидов aarch64_generic 25.12.5): base — ppp,
  ppp-mod-pppoe (13 KB), dnsmasq/dnsmasq-full, ip-full, rpcd, uhttpd,
  block-mount (fstools), wpad-mini (455 KB)/hostapd-mini (284 KB);
  luci — luci, luci-base, luci-mod-admin-full и т.д.
- Squashfs+overlay: rootfs RO (squashfs); overlay (rootfs_data,
  форматируется fstools при первой загрузке; mkf2fs+e2fsprogs в
  DEFAULT_PACKAGES таргета); pivot-overlay в /; /tmp — tmpfs (syslog
  кольцевой буфер пишет туда, /tmp/dhcp.leases туда же). На overlay
  реально пишутся: /etc/config/* (UCI), ключи dropbear, что положим сами.
  Требование «образ RO, пишется только конфиг» = штатная модель OpenWRT.
- Менеджер пакетов в 25.12 — **apk** (не opkg): индексы packages.adb.

---

## 3. Прозрачный PPPoE→IP/DHCP преобразователь

### 3.0. Несколько PPPoE-сессий на одном WAN-порту [подтверждено]

PPPoE — сессионный протокол (RFC 2516): несколько сессий на одном
Ethernet-интерфейсе различаются Session-ID/Host-Uniq. В OpenWRT — N
секций `config interface` с `option proto pppoe`, `option device eth0`
(один и тот же физпорт), у каждой свой логин/пароль; netifd поднимает
отдельный pppd на секцию → устройства `pppoe-<имя>`. mwan3 не нужен
(балансировки/фейловера нет; маршрутизация по source IP).
Риск: BRAS провайдера может ограничивать число одновременных сессий на
линию/MAC — уточняется у провайдера в приёмке **[гипотеза-риск]**.

### 3.1. Референс-реализация (доказательство осуществимости)

**github.com/arcboxlabs/pppoe-half-bridge** (AGPL-3.0, ★25) + статья
arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration: «PPPoE Offload
Device» на стоковом OpenWrt — дозвон по 1–3 сессиям, выдача публичного
IP downstream-роутеру по DHCP, без NAT. В бою: >5 Гбит/с PPPoE на
BPI-R4 Pro. Их механика (start-half-bridge.sh, 300 строк, читан полностью):

1. hotplug iface/ifup на pppoe-интерфейсе → скрипт на сессию;
2. **`ip addr flush dev pppoe-N`** — публичный IP снимается с ppp-
   интерфейса → нет гонки с local-доставкой (корневая проблема
   «мой IP = IP клиента»);
3. на downstream-порту устройство занимает `<pubIP /24>.1` (напр.
   120.36.5.67 → порт = 120.36.5.1/24), DHCP pool start=<offset IP>,
   limit=1 → клиент получает ровно публичный IP с /24 и gw=x.x.x.1;
4. policy-routing: `ip rule from <subnet>/24 table 100+N`;
   `ip route replace default dev pppoe-N table 100+N`;
5. firewall: masq=0 на wan-зоне (без NAT);
6. статический ARP на downstream-IP (некоторые роутеры не отвечают на
   unicast ARP probes → периодические обрывы);
7. при смене IP — bounce downstream-линка для форсажа DHCP-renew;
8. LCP echo interval=1 для быстрого редиала; лиз DHCP 60с.

Лицензия AGPL — берём механику, код пишем свой.

### 3.2. Разобранные подходы

**A. Half-bridge по arcbox (flush ppp IP + policy routing + DHCP /24).**
Плюсы: проверено в проде, штатные пакеты (ppp, dnsmasq, ip-full), нет
борьбы с local-таблицей маршрутизации, дуракоустойчивые клиенты
(маска /24, gw в подсети). Минусы: устройство занимает x.x.x.1 в каждой
провайдерской подсети (фиктивный адрес — безвреден); клиент считает всю
/24 on-link → ARP «в никуда» для соседей по /24 (гасится proxy_arp на
LAN при желании — см. 3.3).

**B. /32 + off-subnet gateway.** Клиенту: X/32, gw = приватный IP
устройства (192.168.9.1) через on-link host route. Плюсы: не занимаем
провайдерские адреса, один router-option на всех. Минусы: часть
клиентов капризна к off-subnet gw (Windows 10/11 и Linux dhclient
справляются — подтверждается практикой DrayTek «PPPoE pass-through»;
встраиваемые клиенты — под вопросом) **[гипотеза, проверять в QA]**.

**C. Существующие пакеты/проекты.**
- rp-pppoe (rp-pppoe-common/server в репо есть) и pppoe-relay — модель
  «клиент сам диалит PPPoE через нас»; не соответствует ТЗ (клиент —
  DHCP). Не подходит.
- «IP unnumbered» — аналог B на уровне интерфейсов; в OpenWRT не
  оформлен как готовое решение; для N сессий не масштабируется чище A/B.
- odhcpd — IPv4-DHCP слабее dnsmasq (статические pin по MAC удобнее в
  dnsmasq); оставляем dnsmasq.

### 3.3. Рекомендуемая архитектура (под наше ТЗ: один LAN-порт → коммутатор, MAC-биндинг, 2–4 сессии)

```
                 WAN eth0 (один порт, VLAN по необходимости)
                  ├─ pppoe-wan1 (логин1) ─┐
                  ├─ pppoe-wan2 (логин2) ─┤  netifd: N секций proto pppoe
                  └─ …                    │
LAN eth1 → br-pppoeclients                │
   клиент MAC_A ──DHCP──► X1 (IP сессии1) │ gw = x1.1/24
   клиент MAC_B ──DHCP──► X2 (IP сессии2) │ gw = x2.1/24
```

1. **Конфиг сессий/биндингов** — UCI `/etc/config/pppoe-bridge`:
   `config session` (name/user/password/…) + `config binding`
   (mac → session). Правится vim/LuCI (п.4).
2. **ip-up хук** (hotplug.d/iface, как у arcbox): на событие ifup сессии:
   - `ip addr flush dev pppoe-wanN`;
   - вычислить gw_i = <IP/24>.1; `ip addr replace gw_i/24 dev br-X`
     (вторичные адреса на LAN-мосту, по одному на уникальную
     провайдерскую /24);
   - `ip rule add from <IP>/32 table 100+N` + `ip route replace default
     dev pppoe-wanN table 100+N` (точечные /32-правила — устойчиво к
     совпадению /24 у двух сессий);
   - записать dnsmasq-фрагмент в /tmp/dnsmasq.d/ (conf-dir в OpenWRT по
     умолчанию): `dhcp-host=<mac>,<IP>` +
     `dhcp-option=tag:…,3,<gw_i>` (+ option 6 DNS из
     /tmp/ppp/resolv.conf.pppoe-wanN при usepeerdns) → SIGHUP dnsmasq
     (перечитывает hostsdir/conf без рестарта);
   - статический ARP: `ip neigh replace <IP> lladdr <mac> dev br-X nud
     permanent`;
   - nft: tcpmss clamp-to-pmtu на forward в/из pppoe-wanN (MTU 1492) +
     DHCP option 26=1492 клиентам.
3. **dnsmasq на LAN**: `dhcp-ignore=#known` (чужим MAC не отвечаем),
   static-режим по dhcp-host. Входной firewall-зоной LAN разрешён только
   DHCP/ARP клиентов; всё остальное — forward.
4. **Входящий трафик**: к X пришедший из ppp — после flush адреса с ppp
   не local → connected-маршрут x.x.x.0/24 dev br-X → ARP (статический)
   → клиенту. **Без NAT в обе стороны.** masq=0.
5. **rp_filter**: режим loose (2) на LAN, т.к. ответы асимметричны по
   интерфейсам **[гипотеза — проверить в QA]**.
6. **proxy_arp на LAN** (опция): отвечать на ARP любых адресов
   провайдерских /24, кроме выданных клиентам → «соседи по подсети»
   ходят через туннель, эмуляция полной прозрачности. X не
   проксируется (connected-маршрут через тот же интерфейс — ядро не
   отвечает) **[гипотеза, поведение ядра типовое]**.

Отказоустойчивость: сессия упала → ip-down хук чистит правила/dnsmasq-
фрагмент/ARP; IP сменился при редиале → обновление + короткий лиз (60с)
подтянет клиента без bounce линка (bounce — опция).

**Риски:** ограничение BRAS на N сессий/линию; смена IP при реконнекте
(клиент обновит по DHCP-renew, окно недоступности ≈ половина лиза);
двойные сессии с одинаковым IP (провайдер так не делает); MTU —
закрывается clamp+option 26; безопасность: LAN-клиенты видны наружу
публичными IP (это и есть ТЗ), mgmt недоступен с WAN/LAN-клиентов
(зоны firewall).

---

## 4. LuCI-плагин [подтверждено деревом luci 25.12]

Актуальный способ — **client-side JS views** (ES5 view.extend) +
**ubus поверх rpcd**; Lua-контроллеры не нужны. Минимальный скелет
(по официальному `luci-app-example`, applications/luci-app-example в
openwrt/luci, ветка openwrt-25.12):

```
luci-app-pppoe-bridge/
├── Makefile                      # LUCI_TITLE/LUCI_DEPENDS=+luci-base, include luci.mk
├── htdocs/ru/luci-static/resources/view/pppoe-bridge/
│   ├── sessions.js               # form.Map('pppoe-bridge'): TypedSection session/binding
│   └── status.js                 # rpc.declare({object:'pppoe-bridge', method:'status'})
├── root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json     # пункты меню admin/...
├── root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json      # read/write uci: pppoe-bridge; ubus-объект
├── root/usr/share/rpcd/ucode/pppoe-bridge.uc                 # status(): сессии/IP/аптайм (ucode)
└── root/etc/uci-defaults/80_pppoe-bridge                     # дефолтный /etc/config/pppoe-bridge
```

- Редактирование списков (сессии + MAC-биндинги) — form.Map поверх UCI
  (GridSection/TypedSection), паттерн как в luci-app-example/form.js.
- Статус — rpcd-плагин на **ucode** (/usr/share/rpcd/ucode/*.uc),
  вызывается из JS через rpc.declare; пример — example.uc. Статус
  сессий читаем из ubus network.interface / ifstatus.
- Близкие по сложности живые примеры: luci-app-rp-pppoe-server (простые
  form-вьюхи), luci-app-watchcat, luci-app-sqm (form+status).
- Сборка пакета: своим feed'ом в ImageBuilder/SDK (packages в проекте),
  PKGARCH=all (JS+JSON, без компиляции).

---

## 5. Сброс на дефолт флешкой [подтверждено механикой]

- block-mount (fstools) ставит /etc/hotplug.d/block/10-mount — каталог
  hotplug.d/block активен; события ACTION=add по блочным устройствам
  приходят и при втыкании, и при загрузке (procd coldplug воспроизводит
  uevents для уже воткнутых устройств).
- Сброс: `firstboot -y && reboot` (firstboot → factoryreset/jffs2reset —
  стирание overlay, возврат к squashfs-дефолту).
- Дизайн: `/etc/hotplug.d/block/99-factory-reset` — на add раздела:
  blkid → если USB (по /sys/block/*/device → usb) → mount ro → ищем
  `FACTORY_RESET` в корне → firstboot -y && reboot. Плюс страховочный
  init.d (START≈99) с тем же сканом для случая гонки coldplug vs USB-
  энумерация **[гипотеза по гонке — страхуемся]**.
- Нужные пакеты: kmod-usb2, kmod-usb-storage, kmod-fs-vfat — все есть в
  репо таргета (проверено 25.12.5).
- Прецеденты: штатный failsafe/firstboot OpenWRT; vendor-практика
  восстановления с USB (Turris Omnia medkit — uboot-уровень; у нас
  userland-уровень, проще и достаточно).

## 6. USB-WiFi AP в mgmt-сегмент [п.6 по требованию от 13.10.2026]

- **(а) Драйверы/прошивки** (все в kmods-репо rockchip/armv8 25.12.5,
  AP-режим через mac80211): kmod-mt7601u 30.6KB (+fw 26.3KB),
  kmod-rtl8xxxu 74.6KB (+rtl8188eu-fw 10.7KB/rtl8192eu-fw 21KB),
  kmod-ath9k-htc 37.4KB (+ath9k-common 122KB, +fw 61.1KB),
  kmod-rt2800-usb (RT5370), kmod-mt76x0u/mt76x2u/mt7921u,
  kmod-rtl8812au-ct 532KB. База: kmod-cfg80211 189.6KB +
  kmod-mac80211 368.9KB. Итого +~1.1–1.3MB в squashfs.
- **(б) hostapd**: wpad-mini 455KB (дефолт образов — wpad-basic-mbedtls
  553KB) — для открытой AP достаточно wpad-mini/hostapd-mini (284KB).
- **(в) Автоподъём**: штатный /etc/hotplug.d/ieee80211/10-wifi-detect
  (пакет wifi-scripts): на ACTION=add phy → `wifi config` +
  `ubus call network.wireless retry`. Наш вариант: свой hotplug-скрипт
  20-pppoebridge-ap: читает MAC phy из /sys/class/ieee80211/*/macaddress,
  пишет UCI wifi-device/wifi-iface (ssid "PPPoEBridge<mac6hex>",
  mode ap, network mgmt, encryption none) → wifi reconf. Удаление
  адаптера — секция по path переживает извлечение (phy path по USB-порту
  стабилен).
- **(г) Единый mgmt-сегмент**: `config device` br-mgmt (ports: usb0),
  `config interface mgmt` proto static 10.67.0.1/24; wifi-iface →
  network mgmt → оба входа в один мост, один dnsmasq-scope на br-mgmt:
  пул 10.67.0.2–10.67.0.199 (первый клиент = .2 — требование «ПК=.2»),
  опция 3/6 → 10.67.0.1. Firewall: зона mgmt input ACCEPT tcp/80,443,22
  + dhcp/dns, forward REJECT. Пересечения пулов нет — scope один.

## 7. Источники

- Схемы R2S: wiki.friendlyelec.com (PDF V1.0-1912, V1.1-2009)
- Mainline DTS: github.com/torvalds/linux — rk3328.dtsi,
  rk3328-nanopi-r2.dtsi; ядро FriendlyELEC: github.com/friendlyarm/kernel-rockchip
- OpenWRT 25.12.5: downloads.openwrt.org/releases/25.12.5 (targets/
  rockchip/armv8: profiles.json, kmods index, imagebuilder); дерево
  openwrt/openwrt@openwrt-25.12 (rockchip image/Makefile, patches-6.12,
  base-files sbin/firstboot, fstools Makefile, procd hotplug.json,
  wifi-scripts hotplug 10-wifi-detect)
- Питание R2S: stupid-projects.com/posts/benchmarking-the-nanopi-r4s;
  chandlerswift.com/2023/01/04/new-year-new-router.html
- PPPoE half-bridge: github.com/arcboxlabs/pppoe-half-bridge (код,
  EXAMPLE.md), arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration;
  forum.mikrotik.com/t/rb5009ug-s-in-pppoe-half-bridge-script/269483
  (спрос и практика: MSS-clamp, mgmt-локдаун)
- usbdevice (Rockchip configfs-гаджет): github.com/friendlyarm/
  buildroot_device_rockchip (usbdevice-wrapper)
- LuCI: github.com/openwrt/luci@openwrt-25.12 —
  applications/luci-app-example (Makefile, menu.d, acl.d, rpcd ucode,
  form.js, rpc.js)
