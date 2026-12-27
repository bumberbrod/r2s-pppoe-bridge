# Сборка образа R2S PPPoE Bridge

[English](../build.md) | **Русский** | [简体中文](../zh-CN/build.md)

Образ — OpenWrt 25.12.5 (rockchip/armv8, FriendlyARM NanoPi R2S) из исходников:
нужен патч DTS (перевод OTG-порта в device-режим), которого в готовых образах и
ImageBuilder'е нет. Решение Александра от 13.10.2026 — source-build.

## Что получается

| Артефакт | Путь |
|---|---|
| sysupgrade-образ (squashfs) | `build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz` |
| релизная копия того же образа | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| контрольные суммы | `build/out/sha256sums.txt` |
| лог сборки | `build/last-build.log` (пишется в режиме `daemon`/при работе через systemd-run) |
| исходное дерево сборки | `$BUILD_ROOT/openwrt`, результат там же: `bin/targets/rockchip/armv8/` |

Версии в штатном имени нет — так формирует имя сам OpenWrt 25.12 (версия
зашита внутрь: `append-metadata`). Поэтому `build.sh` кладёт рядом вторую
копию под релизным именем `openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz`
(в имени видны версия и назначение; файл тот же самый — обе копии сверяются по
`sha256`). `build/out/` создаётся скриптом и в git не попадает.

Текущий образ: OpenWrt 25.12.5, revision `r33051-f5dae5ece4`, sha256 обеих
копий — в `build/out/sha256sums.txt`.

Образ, собранный 14.10.2026 из master (S1–S6), проверен обоими наборами
(`build/verify_image.sh` — 107 проверок, `tests/validate_image.sh` — 157 после
фикса К1, оба зелёные): 11 152 462 байта (192 МиБ после распаковки; разделы
ext4(`kernel`)/squashfs), FIT с `usb@ff580000.dr_mode = "peripheral"` и
`usb@ff600000` — `"host"`, 187 пакетов в manifest, все 20 overlay-файлов
совпадают с `files/` побайтово и по режимам (`etc/init.d/usbgadget`,
`etc/init.d/pppoe-bridge`, `etc/init.d/factoryreset-usb` — `0755`), симлинки
`etc/rc.d/S19usbgadget`/`K90usbgadget`, `S18pppoe-bridge`/`K87pppoe-bridge`,
`S99factoryreset-usb`, `S50pppoe-relay`/`K50pppoe-relay` на месте (иначе procd
не запустит сервисы на загрузке), squashfs занимает 5,30 МиБ из
128-мегабайтного раздела — остальные 122,69 МиБ отдаются под записываемый
`rootfs_data` (RW-слой для `/etc/config`). sha256 образа —
`2f94ac6f85a6d2f06e4beab380069a2a61adcec6ca25b3b97f46617f84b4e625`
(обе копии в `build/out/` совпадают). Приёмка на железе — `docs/ru/flashing.md`
и `docs/ru/acceptance.md`.

## Требования к хосту сборки

Linux x86_64, ~20 ГБ диска, ≥8 ГБ RAM, интернет (git.openwrt.org,
downloads.openwrt.org, cdn.kernel.org). Пакеты Debian/Ubuntu:

```sh
sudo apt-get install -y build-essential g++ gawk gettext libncurses-dev \
    libssl-dev zlib1g-dev unzip file rsync wget bison flex texinfo libelf-dev \
    patch diffutils subversion git python3 python3-pyelftools swig libpython3-dev
```

Проверка зависимостей делается самим buildroot (`make` ругается списком
недостающего) и дублируется в `build/build.sh` (режим `prepare`).

## Сборка с нуля

```sh
git clone https://github.com/bumberbrod/r2s-pppoe-bridge.git
cd r2s-pppoe-bridge
build/build.sh
```

Скрипт по шагам: клонирует `openwrt/openwrt@v25.12.5` в `$BUILD_ROOT/openwrt`,
копирует туда наш DTS-патч (`build/patches/*.patch` →
`target/linux/rockchip/patches-6.12/`) и overlay (`files/` → `files/` дерева),
обновляет и устанавливает фиды, раскладывает `build/config.seed` в `.config`,
делает `make defconfig`, затем `make -j$(nproc) download` и `make -j$(nproc)`.

Полная сборка занимает ~2–2,5 часа с нуля (клон + фиды + скачивание `dl/`
~1,1 ГБ + toolchain + ядро + пакеты). Прогон 13.10.2026 (6 параллельных
задач; исходники, фиды и `dl/` уже на диске) занял 83 мин — от запуска
`build.sh all` до готового sha256: подготовка (checkout + патчи + фиды +
`.config`) ~1,5 мин, затем `make` (download + сборка) ~81 мин. Якоря прогона
из журнала и дерева: unit `openwrt-r2s-build.service` — 17:34:15 → 18:57:16,
`.config` после `defconfig` — 17:35:33, первые объекты `make` — 17:37,
образ в дереве — 18:57:03. Пересборка того же дерева после правки только
overlay (`files/`, без смены ядра/конфига — патч ядра всё равно
перекомпилируется, его файл тоже менялся) — 24 мин (unit
`openwrt-r2s-fix.service` 20:00:18 → 20:24:37), из них `prepare` ~0,5 мин.
Поэтому её удобно
запустить в фоне — лог пишется в `build/last-build.log`:

```sh
build/build.sh daemon        # вернёт управление сразу, лог — build/last-build.log
tail -f build/last-build.log
```

Точечные режимы (удобно при отладке):

```sh
build/build.sh prepare       # клон + патчи + overlay + фиды + .config
build/build.sh build         # только make (после prepare) + сборка артефактов
build/build.sh clean         # make clean (следующая сборка пересоберёт всё)
```

Переменные окружения:

| Переменная | Смысл | По умолчанию |
|---|---|---|
| `BUILD_ROOT` | каталог дерева сборки | `$HOME/openwrt-r2s-build` |
| `OPENWRT_TAG` | тег OpenWrt | `v25.12.5` |
| `OPENWRT_REPO` | git-URL исходников | `https://git.openwrt.org/openwrt/openwrt.git` |
| `JOBS` | параллелизм make | `nproc` |
| `OUT_DIR` | куда копировать результат | `build/out` |

Повторный запуск — идемпотентен: повторно скачанное не качается, `.config`
перезаписывается из `build/config.seed` (источник истины по конфигу — этот
файл, а не `.config` в дереве).

### Память: лимит cgroup и `JOBS`

`make -j$(nproc)` на 8 ядрах требует ~4–6 ГБ RAM в пике (gcc/cc1plus). Если
сборка идёт из окружения с лимитом памяти (systemd-scope агента/воркера —
например, 2.5 ГБ), cc1plus убивается OOM-killer'ом и `make` падает
(`*** Terminated`) уже через час. Для фоновой сборки на такой машине:

```sh
JOBS=6 systemd-run --user --unit=openwrt-r2s-build --collect \
  --property=MemoryMax=10G --no-block \
  /bin/bash -lc 'cd <репо> && JOBS=6 bash build/build.sh all'
systemctl --user status openwrt-r2s-build      # прогресс/память
```

Так сборка идёт вне cgroup вызывающего процесса, переживает завершение
сессии агента и видна в `systemctl --user`. Пик памяти юнита виден в
`systemctl --user show openwrt-r2s-build -p MemoryPeak`.

## Проверка результата без железа

Всё сразу — одной командой (нужны `u-boot-tools` (dumpimage),
`device-tree-compiler` (fdtdump), `e2fsprogs` (debugfs — он в `/sbin`),
`squashfs-tools`, `python3`; `mtools` — только если boot-раздел FAT):

```sh
build/verify_image.sh                # берёт свежий образ из build/out/
tests/validate_image.sh              # приёмочная валидация (карта S5), тоже берёт свежий образ
tests/validate_image-negative.sh     # негативный контроль валидатора: образ-мутант без пакетного файла
```

`tests/validate_image.sh` — второй, «приёмочный» набор проверок того же образа
(карта S5): раскладка squashfs+overlay (rootfs только для чтения, за squashfs
остаётся место под `rootfs_data` — записываемый слой для `/etc/config`),
побайтовое совпадение всех overlay-файлов и их режимов, наличие 30 обязательных
файлов, которые приезжают не из `files/`, а из пакетов (conffile `ppp`, хендлер
`lib/netifd/proto/ppp.sh`, `pppd`, демон и init релея, файлы плагина LuCI, стек
WiFi с прошивками, `nft`, `dnsmasq`, сервис сети) — без них функции карт не
поднимаются, а до фикса К1 их потеря не была видна вообще; разбор UCI-файлов
образа (грамматика + смысловые проверки), синтаксис `busybox ash -n` у всех
скриптов, отсутствие world-writable файлов в `/etc`, критичные пакеты в
manifest, DTB (`dr_mode`) и инструменты overlay (`fstools`/`uci`/`firstboot`).
Живая приёмка на железе — `docs/ru/flashing.md` (прошивка и первый запуск) и
`docs/ru/acceptance.md` (чек-лист ТЗ).

`tests/validate_image-negative.sh` — доказательство того, что валидатор
действительно сторожит: он собирает образ-мутант (вырезает из rootfs образа
один обязательный файл и пересобирает squashfs/диск с той же таблицей
разделов, без пересборки OpenWrt) и требует от валидатора красного exit 1
ровно на этой проверке. Образ-эталон негатива и логи прогонов складываются
в `build/out/neg/`.

Скрипт распаковывает образ (gzip-поток + хвост `append-metadata`), определяет
разделы по содержимому (boot — ext4 с меткой `kernel`, rootfs — squashfs),
достаёт FIT (`kernel.img`) и выгружает из него DTB, проверяя
`usb@ff580000.dr_mode = "peripheral"` (это `usb20_otg`) и что USB3
(`usb@ff600000`) остался `host`; сверяет overlay-файлы внутри rootfs с
`files/` репозитория байт-в-байт и по режимам (каждый файл `files/` обязан
быть в списке `OVL`, иначе FAIL) — в частности `etc/init.d/usbgadget` должен
быть `0755`, а симлинки `etc/rc.d/S19usbgadget`/`K90usbgadget` на месте, иначе
procd не запустит гаджет (`execlp` даёт EACCES на 0644); проверяет модули
гаджета (rndis/ecm/ncm/acm, libcomposite, dwc2, configfs, udc-core) и LuCI;
проверяет стек карты S4 — модули WiFi/накопителя (`mt7601u.ko`, `rtl8xxxu.ko`,
`ath9k_htc.ko`, `cfg80211.ko`, `mac80211.ko`, `usb-storage.ko`, `vfat.ko`),
прошивки (`mediatek/mt7601u.bin`, `ath9k_htc/htc_9271-1.4.0.fw`,
`rtlwifi/rtl8188eufw.bin`, `rtlwifi/rtl8192eu_nic.bin`), `wpad`, `/sbin/wifi`,
`iw`, штатные скрипты подсистем `hotplug.d/ieee80211/10-wifi-detect` (создаёт
секции радио) и `hotplug.d/block/10-mount` (fstab-автомонтирование; каталоги
подсистем создаёт наш overlay, см. `docs/ru/wifi-reset.md` §3), и что
`/etc/config/wireless` в образе НЕТ (конфиг радио
генерируется при появлении адаптера);
сверяет метаданные образа штатным `fwtool`. Ниже — то же самое вручную.

### 1. DTS-патч действительно в образе

sysupgrade-образ — это gzip'нутый дисковый образ (MBR), а не tar; после
gzip-потока идут метаданные OpenWrt (fwimage-трейлер `FWx0`), поэтому `gzip`
и говорит «trailing garbage» — это нормально. Разделы: 1 — ext4 с меткой
`kernel` (внутри `kernel.img` = FIT с ядром и DTB, и `boot.scr`), 2 — squashfs
(rootfs). Оба помечены в MBR типом `0x83` (`scripts/gen_image_generic.sh`):
разделы надо определять по содержимому. Проверка:

```sh
gunzip -k build/out/openwrt-*-nanopi-r2s-squashfs-sysupgrade.img.gz
# 1) LBA/размеры разделов: sfdisk -d <img> либо разбор MBR (записи с 446-го байта,
#    LBA по смещению 8, размер по 12) — ФС смотреть по сигнатуре раздела
# 2) boot-раздел (ext4, метка "kernel") → FIT; usb0/… — см. debugfs
dd if=<img> of=boot.part bs=512 skip=<LBA> count=<SECTORS>
/sbin/debugfs -R "ls -l /" boot.part          # kernel.img, boot.scr
/sbin/debugfs -R "dump /kernel.img fit.bin" boot.part
dumpimage -l fit.bin                          # FIT: kernel-1 + fdt-1
dumpimage -T flat_dt -p 1 -o r2s.dtb fit.bin  # fdt-1 (проверить номер по листингу)
fdtdump r2s.dtb > r2s.dts                     # в файл: grep -q в пайпе от fdtdump
                                              # под pipefail даёт ложный FAIL (SIGPIPE)
grep -A6 "usb@ff580000" r2s.dts               # ожидаем dr_mode = "peripheral"
```

Лейблы устройств (`usb20_otg`) в dtb не сохраняются — узел адресуется по
адресу: `usb@ff580000` (DWC2 OTG на R2S), `usb@ff600000` — `usbdrd3` (USB3,
должен остаться `host`).

Ожидаемый фрагмент:

```
usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    reg = <0x00000000 0xff580000 0x00000000 0x00040000>;
    ...
    dr_mode = "peripheral";
};
```

### 2. Overlay-файлы (UCI/shell) валидны

```sh
python3 build/validate_overlay.py files/etc/config   # статический разбор UCI
sh -n files/etc/init.d/usbgadget                     # синтаксис init-скрипта
```

Скрипт проверяет не только синтаксис, но и смысл: адрес mgmt, членство usb0 в
мосту, пул DHCP 10.67.0.2–50, опцию роутера, отключённый DHCP на wan/lan,
правила зоны mgmt (22/80/443/DHCP), forward=REJECT, `usb_mode` по умолчанию.

### 3. Состав пакетов образа

Образ — не tar, а gzip'нутый дисковый образ (см. п.1), поэтому распаковываем
раздел, а не архив:

```sh
gunzip -k build/out/openwrt-*-sysupgrade.img.gz
sudo losetup -Pf --show openwrt-*-sysupgrade.img   # /dev/loopNp1 (boot, ext4), p2 (rootfs)
unsquashfs -l /dev/loopNp2 | grep -E 'usb_f_(rndis|ecm|ncm|acm)|libcomposite|dwc2|luci'
```

(нужен пакет `squashfs-tools`; всё это уже делает `build/verify_image.sh`).

Пакеты релея PPPoE (карты S6/S9) в образе: `rp-pppoe-common` (ставит
`/etc/config/pppoe`), `rp-pppoe-relay` (`/usr/sbin/pppoe-relay` +
`/etc/init.d/pppoe-relay`, START=50). Отдельные kmod'ы для фильтров релея не
нужны: ACL (bridge-семейство, `CONFIG_NF_TABLES_BRIDGE`) и сторож
односторонности (netdev-семейство + хук ingress, `CONFIG_NF_TABLES_NETDEV`,
`CONFIG_NETFILTER_INGRESS`) вкомпилированы в `nf_tables.ko`
(`net/netfilter/nft_chain_filter.o`), а его ставит `kmod-nft-core`. Проверки
(пакеты в manifest, `nf_tables.ko` в rootfs, секция `relay` в образе
выключена по умолчанию) делает `build/verify_image.sh`; поведение фильтров —
`tests/relay-netns-test.sh` и `tests/relay-wan-netns-test.sh` на живом ядре.

### 4. Режимы overlay-файлов и симлинки `rc.d`

`rsync -a` сохраняет режимы `files/` в rootfs, но гарнесс раньше сверял
только содержимое — и образ с неисполняемым init-скриптом прошёл как «всё
ок». procd на загрузке вызывает `/etc/rc.d/S19usbgadget` через `execlp`, а
файл `0644` даёт `EACCES` (симлинки `rc.d` сборка создаёт и без `+x` — она
вызывает `rc.common enable` через `bash`, поэтому сборка ошибку не заметит):

```sh
dd if=disk.img of=root.sqfs bs=512 skip=<LBA rootfs> count=<размер>
unsquashfs -ll root.sqfs | grep -E 'usbgadget|firewall.user'
#   -rwxr-xr-x root/root  10390 ... squashfs-root/etc/init.d/usbgadget
#   lrwxrwxrwx root/root     19 ... squashfs-root/etc/rc.d/S19usbgadget -> ../init.d/usbgadget
unsquashfs -q -d out root.sqfs etc/init.d/usbgadget
stat -c '%a %n' out/etc/init.d/usbgadget      # ожидаем 755
```

Для конфигов overlay режим — `644` (совпадает с `files/`), `+x` им не нужен:
`uci-defaults` читается штатным `uci_apply_defaults` через source, конфиги
разбирает `uci`.

## Что кладётся в образ (overlay `files/`)

| Файл | Назначение |
|---|---|
| `etc/config/network` | `br-mgmt` = мост управления (порт usb0), mgmt 10.67.0.1/24; wan=eth0, lan=br-lan (порт eth1) без адресов |
| `etc/config/dhcp` | dnsmasq: инстанс `mgmt` (br-mgmt, пул 10.67.0.2–50, опция роутера 10.67.0.1) и инстанс `clients` (клиентский мост, DHCP-only, карта S2) |
| `etc/config/firewall` | зона mgmt: вход только 22/80/443/DHCP, forward REJECT; зоны wan/lan — вход REJECT, без NAT; `forward lan→wan` для клиентского трафика |
| `etc/config/dropbear` | SSH только на mgmt-интерфейсе |
| `etc/config/uhttpd` | LuCI на 10.67.0.1:80 и :443 (самоподписанный сертификат) |
| `etc/config/pppoe-bridge` | схема конфига моста (карты S2 + ДОП + S6/S9/S13): `settings` (в т.ч. `addr_mode` — по умолчанию `net30`, `redial_*`, `lcp_echo_*`), секция `relay` (релей PPPoE LAN↔WAN; по умолчанию `enabled '0'`), пустые session[]/binding[]; пример — `etc/pppoe-bridge.example` |
| `etc/dnsmasq.clients.conf` | статическая часть DHCP клиентского сегмента: `dhcp-ignore=#known` (опцию 26 с MTU генерирует движок) |
| `etc/init.d/usbgadget` | сборочный конфиг USB-гаджета (START=19): ACM + Ethernet-функция, привязка к UDC, добавление usb0 в br-mgmt; постоянный надзор (карта S14): возврат usb0 в мост после пере-энумерации, пере-bind UDC при потере carrier, перезапуск login на ttyGS0 |
| `etc/init.d/pppoe-bridge` | движок S2 (START=18): раскладка сессий в network/зоны firewall, применение к поднятым сессиям, status/stop; там же раскладка секции `relay` в `/etc/config/pppoe`, её фильтры (сторож WAN netdev-ingress и ACL клиентского моста) и fail-closed (карты S6/S9) |
| `etc/hotplug.d/iface/99-pppoe-bridge` | события PPPoE-сессий S2 (ifup/ifupdate/ifdown/ifup-failed/free): правила, адреса, выдачи DHCP, ARP, MSS-clamp, решение о повторном наборе; события wan/lan дополнительно возвращают релей к конфигурации и переставляют сторож WAN при смене MAC порта (карты S6/S9) |
| `etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` | появление USB-WiFi-адаптера: открытая точка доступа `PPPoEBridge<MAC>` в сети mgmt (карта S4) |
| `etc/hotplug.d/block/99-factory-reset` | появление USB-носителя с файлом `FACTORY_RESET` в корне: сброс на дефолт (карта S4) |
| `etc/init.d/factoryreset-usb` | скан носителей при загрузке (START=99) и `status` — сухой отчёт без сброса (карта S4) |
| `usr/lib/pppoe-bridge/wifi-ap.sh` | логика автоподъёма WiFi-AP (общая для hotplug и хостовых тестов) |
| `usr/lib/pppoe-bridge/factory-reset.sh` | логика сброса флешкой (общая для hotplug, init.d и хостовых тестов) |
| `usr/lib/pppoe-bridge/common.sh` | логика движка S2 (общая для init.d, hotplug и хостовых тестов) + функции релея S6/S9 (`pb_relay_*`, в т.ч. сторож односторонности `pb_relay_wan_guard_*`) |
| `etc/uci-defaults/70-pppoe-bridge-s1` | первый запуск: MAC wan/lan из CID SD-карты, hostname, часовой пояс |
| `etc/uci-defaults/80-pppoe-bridge` | первый запуск S2: разложить включённые сессии в network до старта netifd |
| `etc/firewall.user` | точка расширения fw4 (`include` в `etc/config/firewall`); штатных правил нет — зоны и правила живут в UCI |
| `etc/pppoe-bridge.example` | полный пример `pppoe-bridge` (две сессии + два клиента по MAC; релей показан выключенным) |

Механика S2 (полумост: снятие публичного IP с ppp, `<IP/24>.1` на клиентском
мосту, policy-routing по source-IP, выдачи DHCP по MAC) — `docs/ru/pppoe-engine.md`.
Хостовые проверки: `tests/pppoe-engine-test.sh` (логика на моках) и
`tests/dhcp-netns-test.sh` (настоящий dnsmasq + udhcpc в netns, нужен root).

Пакеты S4 (WiFi-AP + сброс флешкой) — в `build/config.seed`:
`kmod-mt7601u` (+`mt7601u-firmware`), `kmod-rtl8xxxu` (+`rtl8188eu-firmware`,
`rtl8192eu-firmware`), `kmod-ath9k-htc` (+`ath9k-htc-firmware`), `wpad-mini`
(+`wifi-scripts`, `iw`, `wireless-regdb`, `hostapd-common` как зависимости),
`kmod-usb-storage`, `kmod-fs-vfat`, `block-mount`. Пакеты релея PPPoE (карта
S6) — там же: `rp-pppoe-common` (ставит `/etc/config/pppoe`) и `rp-pppoe-relay`
(`/usr/sbin/pppoe-relay`, `/etc/init.d/pppoe-relay`). `kmod-usb2` (EHCI) не
ставится: на RK3328 EHCI-контроллера нет (USB2 встроен в ядро таргета).
Поведение, проверка и список поддержанных чипов — `docs/ru/wifi-reset.md`.

DTS-патч: `build/patches/900-arm64-dts-rockchip-nanopi-r2s-usb20-otg-peripheral.patch`
(`usb20_otg.dr_mode: "host" → "peripheral"` — без него `/sys/class/udc` пуст и
configfs-гаджет не поднимается).

## Первый запуск на устройстве

1. Записать образ на SD-карту (`dd if=...img.gz` после `gunzip`, либо
   `sysupgrade -n` из уже стоящего OpenWrt).
2. Подключить MicroUSB/USB-C к ПК (порт USB 3.x — бюджет питания 4.5 Вт;
   USB 2.0 даёт 2.5 Вт, этого мало под нагрузкой, см. п.1.5 исследования).
3. Через несколько секунд на ПК появятся **два** устройства:
   - `/dev/ttyACM0` (или COM-порт) — консоль устройства. Открыть любым
     терминалом (115200/любая скорость, CDC-ACM), получить shell root.
     Пароль root по умолчанию **пустой** — так устроен OpenWrt (`ttylogin=0`),
   - Ethernet-адаптер (RNDIS в Windows, ECM/NCM в Linux/macOS), которому
     dnsmasq выдаст 10.67.0.2.
4. Первым делом задать пароль: `passwd` (после этого работает SSH и LuCI).
5. Веб: <http://10.67.0.1/> (и https://10.67.0.1/), SSH: `ssh root@10.67.0.1`.
6. Смена класса USB-эмуляции (Windows/Linux):
   `uci set pppoe-bridge.settings.usb_mode='ecm'; uci commit; /etc/init.d/usbgadget restart`,
   кабель переподключить. Доступен также `usb_serial '0'` — гаджет только с
   Ethernet-функцией (без консоли).

Проверка на устройстве одной командой:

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

## Границы карты S1

PPPoE-движок (сессии, MAC-биндинг, half-bridge), LuCI-плагин `pppoe-bridge`,
WiFi-AP на USB-адаптере и сброс флешкой — отдельные карты (S2–S4);
финальная сборка и приёмка образа — S5. В этом образе `session[]`/`binding[]`
пусты, трафик через устройство не маршрутизируется.
