#!/bin/bash
# tests/validate_image.sh — приёмочная проверка собранного sysupgrade-образа
# БЕЗ железа (карта S5). Прогоняется на выходном артефакте сборочного
# конвейера и отвечает на вопрос «можно ли нести образ на живую приёмку».
#
# Что проверяется (каждый пункт — по карте S5):
#   1) распаковка образа и раскладка squashfs+overlay: gzip-поток целый,
#      MBR на месте, есть boot-раздел (ext4/FAT с kernel.img) и rootfs
#      (squashfs — ФС только для чтения), rootfs последний, за squashfs
#      внутри его раздела остаётся место под rootfs_data — RW-overlay,
#      который fstools создаёт при первом запуске (libfstools/rootdisk.c
#      берёт offset сразу за squashfs; отсюда /etc/config становится
#      записываемым на устройстве);
#   2) все файлы overlay (files/ репозитория) в образе: есть, совпадают
#      побайтово и по режиму (rsync -a сохраняет права; 0644 вместо 0755 у
#      init-скрипта = procd не запустит его на загрузке);
#   2б) обязательные файлы образа вне files/ — то, что приезжает из пакетов:
#      conffile ppp (/etc/config/pppoe), netifd-хендлер proto pppoe, демоны и
#      init-скрипты релея, файлы плагина LuCI, стек WiFi с прошивками, nft и
#      dnsmasq, — присутствуют в rootfs. Без них функции карт не поднимаются,
#      а без этой проверки потеря пакетного файла не видна вообще (находка К1
#      QA t_b2567c4d: образ без /etc/config/pppoe получал «126/0, готов»);
#   3) UCI-файлы образа (/etc/config/*, включая пакетные) разбираются
#      штатным разборщиком репозитория build/validate_overlay.py, он же
#      проверяет смысл (адрес mgmt, пул DHCP, зоны firewall…);
#   4) все shell-скрипты образа (init.d, hotplug.d, uci-defaults,
#      usr/lib/pppoe-bridge) проходят синтаксис busybox ash -n (на
#      устройстве их исполняет именно ash из busybox);
#   5) в /etc образа нет файлов/каталогов, доступных на запись «всем»
#      (o+w) — устройство стоит в сети провайдера и в сегменте управления;
#   6) критичные пакеты (S1–S6) присутствуют в manifest сборки;
#   7) DTB внутри FIT: usb@ff580000 (usb20_otg) — dr_mode = "peripheral"
#      (без этого порта gadget нет), usb@ff600000 (USB3) — по-прежнему
#      "host", модель — NanoPi R2S;
#   8) штатные инструменты overlay в образе: fstools/mount_root (создаёт
#      rootfs_data), поддержка overlayfs в ядре, uci (правка конфигов).
#
# Запуск:
#   tests/validate_image.sh [путь-к-образу.img.gz] [--keep]
#     без аргумента берётся самый свежий образ из build/out/;
#     --keep — не удалять рабочий каталог (по умолчанию build/out/.validate)
#
# Требуется: python3, unsquashfs (squashfs-tools), dumpimage (u-boot-tools),
# fdtdump (device-tree-compiler); debugfs (e2fsprogs) — для boot-раздела ext4;
# busybox — для проверки ash-синтаксиса (без него берётся dash и об этом
# пишется в отчёте). Root не нужен: образ разбирается как файл.
#
# Коды возврата: 0 — все проверки пройдены; 1 — есть FAIL; 2 — нет образа.

set -u

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${VALIDATE_DIR:-$REPO_DIR/build/out/.validate}"
KEEP=0
IMG=""
MANIFEST="${MANIFEST:-}"

for a in "$@"; do
	case "$a" in
		--keep) KEEP=1 ;;
		*) IMG="$a" ;;
	esac
done
if [ -z "$IMG" ]; then
	IMG="$(find "$REPO_DIR/build/out" -maxdepth 1 -name '*sysupgrade.img.gz' -printf '%T@ %p\n' 2>/dev/null |
		sort -rn | head -n1 | cut -d' ' -f2- || true)"
fi
if [ -z "$IMG" ] || [ ! -f "$IMG" ]; then
	echo "не найден sysupgrade-образ: укажите путь аргументом или положите его в build/out/" >&2
	exit 2
fi

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
note() { printf '       %s\n' "$*"; }

rm -rf "$WORK"; mkdir -p "$WORK"

echo "образ:   $IMG"
echo "каталог: $WORK"

############################################################
step "1. Распаковка образа, раскладка squashfs+overlay"
############################################################
# gzip-поток = дисковый образ (MBR), за потоком — fwimage-трейлер OpenWrt.
# Разделы в MBR у этой платы помечены одним типом 0x83 → определяем ФС по
# содержимому раздела. Размер squashfs берём из её суперблока: всё, что
# осталось в разделе после него, fstools отдаст под rootfs_data (RW-overlay).
if unpack_out="$(python3 - "$IMG" "$WORK/disk.img" "$WORK/parts.txt" "$WORK/layout.txt" 2>&1 <<'PY'
import struct, sys, zlib

img, disk_out, parts_out, layout_out = sys.argv[1:5]
raw = open(img, "rb").read()
d = zlib.decompressobj(31)
disk = d.decompress(raw)
if not d.eof:
    sys.exit("gzip-поток не завершён — образ повреждён/усечён")
open(disk_out, "wb").write(disk)

mbr = disk[:512]
if mbr[510:512] != b"\x55\xaa":
    sys.exit("нет сигнатуры MBR 0x55AA — это не дисковый образ")


def kind_at(off):
    head = disk[off:off + 2048]
    if head[:4] == b"hsqs":
        return "squashfs"
    if len(head) >= 1082 and struct.unpack_from("<H", head, 1024 + 56)[0] == 0xEF53:
        return "ext"
    if head[54:57] == b"FAT" or head[82:85] == b"FAT":
        return "fat"
    return "?"


ALIGN = 64 * 1024          # ROOTDEV_OVERLAY_ALIGN (fstools libfstools/rootdisk.c)
MIN_OVERLAY = 1 << 20      # запас под rootfs_data: меньше мегабайта — уже не overlay

rows = []
for i in range(4):
    e = mbr[446 + 16 * i: 446 + 16 * (i + 1)]
    lba, cnt = struct.unpack("<II", e[8:16])
    if cnt:
        rows.append((i + 1, e[4], lba, cnt, kind_at(lba * 512)))
if not rows:
    sys.exit("таблица разделов пуста")

lines = []
lines.append(f"диск: {len(disk)} байт ({len(disk)//1048576} МиБ); хвост после gzip: {len(d.unused_data)} байт")
for n, ptype, lba, cnt, kind in rows:
    lines.append(f"  раздел {n}: тип {ptype:#04x}, LBA {lba}, {cnt} секторов "
                 f"({cnt*512//1048576} МиБ), ФС: {kind}")

root = [r for r in rows if r[4] == "squashfs"]
boot = [r for r in rows if r[4] in ("ext", "fat")]
if not root:
    sys.exit("в образе нет squashfs-раздела (rootfs)")
if not boot:
    sys.exit("в образе нет boot-раздела (ext4/FAT) — kernel.img некуда положить")

rn, rpt, rlba, rcnt, _ = root[0]
part_size = rcnt * 512
sb = disk[rlba * 512:rlba * 512 + 96]
if sb[:4] != b"hsqs":
    sys.exit("rootfs-раздел не начинается с squashfs")
block_size = struct.unpack_from("<I", sb, 12)[0]
bytes_used = struct.unpack_from("<Q", sb, 40)[0]
after = part_size - bytes_used
after_aligned = ((bytes_used + ALIGN - 1) & ~(ALIGN - 1))
free_for_overlay = part_size - after_aligned
lines.append(f"  squashfs: block_size={block_size}, размер данных {bytes_used} байт "
             f"({bytes_used/1048576:.2f} МиБ) из {part_size//1048576} МиБ раздела")
lines.append(f"  место под rootfs_data (RW-overlay) после squashfs: "
             f"{free_for_overlay/1048576:.2f} МиБ (offset {after_aligned})")

end = max(lba + cnt for _, _, lba, cnt, _ in rows) * 512
if end != len(disk):
    sys.exit(f"конец последнего раздела ({end}) не совпадает с размером диска ({len(disk)})")
if rn != max(r[0] for r in rows):
    sys.exit(f"rootfs не последний раздел образа (раздел {rn}) — "
             "после него зашит чужой раздел/rootfs_data")
if free_for_overlay < MIN_OVERLAY:
    sys.exit(f"после squashfs осталось {free_for_overlay} байт — "
             "rootfs_data (RW-overlay для /etc/config) не создастся")

open(parts_out, "w").write("".join(
    f"{n} {ptype:#04x} {lba} {cnt} {kind}\n" for n, ptype, lba, cnt, kind in rows))
open(layout_out, "w").write("".join(l + "\n" for l in lines))
print("".join("  " + l + "\n" for l in lines), end="")
PY
)"; then
	printf '%s\n' "$unpack_out"
	ok "образ распакован, gzip-поток целый, MBR на месте"
	ok "squashfs-раздел (rootfs) найден — rootfs только для чтения"
	ok "за squashfs есть место под rootfs_data — RW-overlay создаст fstools при первом запуске"
else
	printf '%s\n' "$unpack_out" | sed 's/^/       | /'
	no "образ не разбирается (сообщение выше)"
	echo
	echo "ИТОГ: 0 проверок пройдено, 1 провалена (образ не разобран)"
	exit 1
fi

read -r BLBA BCNT BKIND <<<"$(awk '$5=="ext"||$5=="fat"{print $3, $4, $5; exit}' "$WORK/parts.txt")"
read -r RLBA RCNT RKIND <<<"$(awk '$5=="squashfs"{print $3, $4, $5; exit}' "$WORK/parts.txt")"
note "boot-раздел: LBA $BLBA ($BKIND), rootfs: LBA $RLBA ($RKIND, $((RCNT * 512 / 1048576)) МиБ)"

# rootfs целиком — дальше все проверки идут по распакованному дереву.
# Возврат unsquashfs ненулевой из-за /dev/console (символьное устройство —
# создаётся только под root); смотрим на факт распаковки, а не на код возврата.
dd if="$WORK/disk.img" of="$WORK/root.sqfs" bs=512 skip="$RLBA" count="$RCNT" status=none
unsquashfs -q -d "$WORK/rootfs" "$WORK/root.sqfs" >"$WORK/unsquashfs.log" 2>&1 || true
nroot="$(find "$WORK/rootfs" 2>/dev/null | wc -l)"
if [ -d "$WORK/rootfs/etc/config" ] && [ "$nroot" -gt 200 ]; then
	ok "rootfs распакован: $nroot узлов"
else
	no "unsquashfs не распаковал rootfs (узлов: $nroot)"
	sed 's/^/       | /' "$WORK/unsquashfs.log" | tail -10
	echo; echo "ИТОГ: распаковка rootfs не удалась"; exit 1
fi

############################################################
step "2. Overlay-файлы репозитория внутри образа"
############################################################
# Каждый файл files/ обязан лежать в образе побайтово тем же и с тем же
# режимом: содержимое ловит «собрали не то», режим — «procd получит EACCES
# на init-скрипте» (rc.d-симлинки сборка делает и для 0644, ошибка молчит).
ovl_total=0
while IFS= read -r rel; do
	ovl_total=$((ovl_total + 1))
	src="$REPO_DIR/files/$rel"
	dst="$WORK/rootfs/$rel"
	if [ ! -e "$dst" ]; then
		no "нет $rel в образе"
		continue
	fi
	if cmp -s "$src" "$dst"; then
		ok "$rel — совпадает с files/$rel"
	else
		no "$rel отличается от files/$rel"
	fi
	sp="$(stat -c '%a' "$src")"
	ip="$(stat -c '%a' "$dst")"
	if [ "$sp" = "$ip" ]; then
		ok "$rel — режим $ip"
	else
		no "$rel — режим в образе $ip, в files/ $sp"
	fi
done < <(cd "$REPO_DIR/files" && find . -type f -printf '%P\n' | sort)
note "файлов overlay в files/: $ovl_total"

# Симлинки автозапуска: без них procd не поднимет сервисы на загрузке.
for l in etc/rc.d/S19usbgadget etc/rc.d/K90usbgadget \
	etc/rc.d/S18pppoe-bridge etc/rc.d/K87pppoe-bridge \
	etc/rc.d/S99factoryreset-usb \
	etc/rc.d/S50pppoe-relay etc/rc.d/K50pppoe-relay; do
	if [ -L "$WORK/rootfs/$l" ]; then
		ok "$l — симлинк на месте ($(readlink "$WORK/rootfs/$l"))"
	else
		no "нет симлинка $l — сервис не запустится/не остановится"
	fi
done

############################################################
step "2б. Обязательные файлы образа из пакетов (вне files/)"
############################################################
# Файлы репозитория (files/) сверены побайтово шагом 2, но то, что приезжает в
# rootfs из пакетов, не сторожил никто: QA (t_b2567c4d, находка К1) собрал
# образ без conffile /etc/config/pppoe и получил «126/0, образ готов к живой
# приёмке» при реальном дефекте. Ниже — файлы, без которых функции карт S1–S6
# на устройстве не поднимаются вовсе; проверяется НАЛИЧИЕ в rootfs образа
# (потеря пакетного файла = собран не тот образ). Смысл содержимого пакетных
# файлов (шаблон /etc/config/pppoe без активной секции релея) остаётся за
# build/verify_image.sh §4 — здесь только «файл на месте».
# etc/config/pppoe-bridge, init.d/hotplug-скрипты движка и uci-defaults в этот
# список не входят: они наши, лежат в files/ и проверены шагом 2.
pkg_total=0
pkg_missing=0
while IFS='|' read -r rel why; do
	case "$rel" in ''|'#'*) continue ;; esac
	pkg_total=$((pkg_total + 1))
	if [ -f "$WORK/rootfs/$rel" ]; then
		ok "в образе: $rel — $why"
	else
		pkg_missing=$((pkg_missing + 1))
		no "нет в образе: $rel — $why"
	fi
done <<'PKGFILES'
# PPPoE-транспорт, движок и релей (карты S2, S6):
etc/config/pppoe|conffile пакета ppp: секции PPPoE и pppoe_relay — свою секцию движок дописывает при загрузке
lib/netifd/proto/ppp.sh|пакет ppp: netifd-хендлер proto pppoe — без него сессии S2 не поднимаются
usr/sbin/pppd|пакет ppp: демон PPP (его запускает proto-хендлер)
usr/sbin/pppoe-relay|пакет rp-pppoe-relay: демон релея LAN↔WAN (S6)
etc/init.d/pppoe-relay|пакет rp-pppoe-relay: procd-сервис релея (S50)
# Управление (живая приёмка S5: LuCI 10.67.0.1 и SSH):
www/cgi-bin/luci|LuCI: точка входа веб-интерфейса
usr/sbin/uhttpd|LuCI: веб-сервер
etc/init.d/uhttpd|LuCI: procd-сервис веб-сервера
usr/sbin/dropbear|SSH-доступ к устройству
etc/init.d/dropbear|SSH: procd-сервис
# Плагин LuCI (карта S3):
usr/share/rpcd/ucode/pppoe-bridge.uc|rpcd-бэкенд плагина (статус, привязки, сброс)
usr/share/luci/menu.d/luci-app-pppoe-bridge.json|меню LuCI: раздел и вкладки
usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json|ACL rpcd для плагина
www/luci-static/resources/pppoe-bridge/common.js|JS плагина: общий модуль вкладок
www/luci-static/resources/view/pppoe-bridge/sessions.js|JS плагина: вкладка «Сессии PPPoE»
www/luci-static/resources/view/pppoe-bridge/bindings.js|JS плагина: вкладка «Привязки»
www/luci-static/resources/view/pppoe-bridge/status.js|JS плагина: вкладка «Статус»
www/luci-static/resources/view/pppoe-bridge/diagnostics.js|JS плагина: вкладка «Диагностика» (карта S8)
www/luci-static/resources/view/pppoe-bridge/management.js|JS плагина: вкладка «Управление»
usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo|перевод плагина (ru): его грузит каталог LuCI /usr/lib/lua/luci/i18n
usr/lib/lua/luci/i18n/pppoe-bridge.zh-cn.lmo|перевод плагина (zh_Hans → алиас zh-cn)
usr/lib/lua/luci/i18n/base.ru.lmo|перевод базового интерфейса LuCI (ru)
usr/lib/lua/luci/i18n/base.zh-cn.lmo|перевод базового интерфейса LuCI (zh-cn)
etc/uci-defaults/luci-i18n-pppoe-bridge-ru|первый запуск: язык ru попадает в /etc/config/luci (luci.languages)
etc/uci-defaults/luci-i18n-pppoe-bridge-zh-cn|первый запуск: язык zh_cn попадает в /etc/config/luci
etc/uci-defaults/luci-i18n-base-ru|первый запуск: ru доступен и в селекторе языка LuCI
etc/uci-defaults/luci-i18n-base-zh-cn|первый запуск: zh_cn доступен и в селекторе языка LuCI
# WiFi-AP (карта S4):
usr/sbin/wpad|hostapd/wpa_supplicant: точка доступа
sbin/wifi|конфигуратор радио (wifi config/up)
usr/sbin/iw|управление радиоинтерфейсом
etc/hotplug.d/ieee80211/10-wifi-detect|создаёт секции wifi-device/wifi-iface при появлении адаптера
lib/firmware/mediatek/mt7601u.bin|прошивка MT7601U
lib/firmware/ath9k_htc/htc_9271-1.4.0.fw|прошивка AR9271
lib/firmware/rtlwifi/rtl8188eufw.bin|прошивка RTL8188EU
lib/firmware/rtlwifi/rtl8192eu_nic.bin|прошивка RTL8192EU
lib/firmware/regulatory.db|база регуляторных доменов (страны и каналы)
# Сеть, фильтр, DHCP:
usr/sbin/nft|firewall4: nft (ACL релея — таблица bridge-семейства)
usr/sbin/dnsmasq|DHCP/DNS сегмента управления
etc/init.d/network|netifd: procd-сервис сети — через него поднимаются сессии S2
PKGFILES
note "обязательных пакетных файлов: $pkg_total, нет в образе: $pkg_missing"
# Скелета /etc/config/wireless в образе нет и быть не должно: секции радио
# создаёт 10-wifi-detect, когда адаптер появился (path у каждого адаптера свой,
# заранее неизвестен) — та же логика, что в build/verify_image.sh §4.
if [ -e "$WORK/rootfs/etc/config/wireless" ]; then
	note "в образе есть etc/config/wireless — ожидалось, что конфиг радио создаётся на устройстве"
else
	ok "etc/config/wireless в образе нет — секции радио создаст 10-wifi-detect при появлении адаптера"
fi

############################################################
step "3. UCI-файлы образа разбираются"
############################################################
if [ ! -d "$WORK/rootfs/etc/config" ]; then
	no "нет каталога /etc/config в образе"
else
	ncfg=$(find "$WORK/rootfs/etc/config" -type f | wc -l)
	# 3a. Разбор всех конфигов образа (включая пакетные) по грамматике UCI
	# (uci/file.c): строка — config/option/list, значение в одинарных или
	# двойных кавычках либо без них; всё остальное — ошибка синтаксиса.
	# На хосте uci нет (бинарник в образе — aarch64), поэтому разбор свой.
	if out="$(python3 - "$WORK/rootfs/etc/config" 2>&1 <<'PY'
import re, sys
from pathlib import Path

cfgdir = Path(sys.argv[1])
SEC = re.compile(r"""^[ 	]*config[ 	]+([^ 	'"]+)
                     (?:[ 	]+(?:'([^']*)'|"([^"]*)"|([^ 	]+)))?[ 	]*$""", re.X)
OPT = re.compile(r"^[ 	]*(option|list)[ 	]+([^ 	'\"=]+)(?:[ 	]+(.*))?$")

errors = []
files = nsections = noptions = 0
for cfg in sorted(p for p in cfgdir.iterdir() if p.is_file()):
    files += 1
    sections = 0
    with cfg.open(encoding="utf-8", errors="replace") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n").rstrip("\r")
            where = f"{cfg.name}:{lineno}"
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            m = SEC.match(line)
            if m:
                sections += 1
                nsections += 1
                continue
            m = OPT.match(line)
            if m:
                if not sections:
                    errors.append(f"{where}: {m.group(1)} вне секции config: {line!r}")
                noptions += 1
                val = (m.group(3) or "").strip()
                if val and val[0] in "'\"":
                    if len(val) < 2 or val[-1] != val[0]:
                        errors.append(f"{where}: незакрытая кавычка: {val!r}")
                elif re.search(r"\s", val):
                    errors.append(f"{where}: значение без кавычек содержит пробел: {val!r}")
                continue
            errors.append(f"{where}: не разобрана строка: {line!r}")
if errors:
    print("НАЙДЕНЫ ОШИБКИ:")
    for e in errors:
        print("  -", e)
    sys.exit(1)
print(f"разобрано {files} файлов, {nsections} секций, {noptions} опций")
PY
)"; then
		ok "грамматика UCI: $out"
	else
		no "часть /etc/config не разбирается грамматикой UCI"
		printf '%s\n' "$out" | sed 's/^/       | /'
	fi
	# 3b. Смысловые проверки наших конфигов (адрес mgmt, пул DHCP, зоны
	# firewall…) — штатным build/validate_overlay.py репозитория, на файлах
	# ИЗ ОБРАЗА (а не из репозитория: так проверяется именно то, что собрано).
	mkdir -p "$WORK/ovlcfg"
	novl=0
	for f in "$WORK"/rootfs/etc/config/*; do
		rel="${f#"$WORK/rootfs/etc/config/"}"
		[ -f "$REPO_DIR/files/etc/config/$rel" ] || continue
		cp -f "$f" "$WORK/ovlcfg/$rel"
		novl=$((novl + 1))
	done
	if [ "$novl" = 0 ]; then
		no "в образе нет ни одного конфига из files/etc/config"
	elif out="$(python3 "$REPO_DIR/build/validate_overlay.py" "$WORK/ovlcfg" 2>&1)"; then
		ok "смысловые проверки $novl наших конфигов из образа пройдены"
		printf '%s\n' "$out" | sed 's/^/       /'
	else
		no "смысловые проверки конфигов из образа не пройдены"
		printf '%s\n' "$out" | sed 's/^/       | /'
	fi
	note "всего в /etc/config файлов: $ncfg"
fi

############################################################
step "4. Синтаксис shell-скриптов образа (busybox ash -n)"
############################################################
ASH=""
if command -v busybox >/dev/null 2>&1; then
	ASH="busybox ash"
	note "проверка: busybox ash -n (интерпретатор устройства)"
elif command -v dash >/dev/null 2>&1; then
	ASH="dash"
	note "busybox не найден — проверка через dash -n (POSIX-подобный, слабее)"
else
	note "ни busybox, ни dash не найдены — проверка синтаксиса пропущена"
fi
if [ -n "$ASH" ]; then
	# проверяем наши скрипты (files/ репозитория) и всё, что наш overlay
	# положил в init.d/hotplug.d/uci-defaults; пакетные init-скрипты не
	# наши (их синтаксис отвечает пакет) — они в отчёт не идут
	sh_total=0
	while IFS= read -r f; do
		case "$f" in
			*etc/init.d/*|*etc/hotplug.d/*|*etc/uci-defaults/*|*usr/lib/pppoe-bridge/*) ;;
			*) continue ;;
		esac
		rel="${f#"$WORK/rootfs/"}"
		# shell-скрипт или нет — по shebang (uci-defaults её не имеют)
		first="$(head -c 120 "$f" | head -n1)"
		case "$first" in
			*sh*) ;;
			*)
				case "$rel" in etc/uci-defaults/*) ;; *) continue ;; esac
				;;
		esac
		sh_total=$((sh_total + 1))
		if $ASH -n "$f" 2>"$WORK/ash.err"; then
			ok "$rel — синтаксис чист"
		else
			no "$rel — ошибка синтаксиса: $(tr '\n' ' ' <"$WORK/ash.err" | cut -c1-160)"
		fi
	done < <(find "$WORK/rootfs/etc/init.d" "$WORK/rootfs/etc/hotplug.d" \
		"$WORK/rootfs/etc/uci-defaults" "$WORK/rootfs/usr/lib/pppoe-bridge" \
		-type f 2>/dev/null | sort)
	note "скриптов проверено: $sh_total ($ASH -n)"
fi

############################################################
step "5. Права в /etc образа (нет world-writable)"
############################################################
ww=0
while IFS= read -r line; do
	ww=$((ww + 1))
	no "world-writable (о+w) в /etc: $line"
done < <(find "$WORK/rootfs/etc" ! -type l -perm -0002 \
	-printf '%M %p\n' 2>/dev/null | sed "s#$WORK/rootfs/##")
if [ "$ww" = 0 ]; then
	ok "в /etc нет файлов/каталогов, доступных на запись всем (о+w)"
fi
ngw="$(find "$WORK/rootfs/etc" ! -type l -perm -0020 -printf '%p\n' 2>/dev/null | wc -l)"
note "доступных на запись группе (g+w) в /etc: $ngw (не нарушение: о+w не выставлен)"
nloop="$(find "$WORK/rootfs/etc" -maxdepth 1 -type f | wc -l)"
note "файлов в /etc (без подкаталогов): $nloop"

############################################################
step "6. Пакеты в manifest сборки"
############################################################
if [ -z "$MANIFEST" ]; then
	for cand in "$REPO_DIR"/build/out/*.manifest \
		"${BUILD_ROOT:-$HOME/openwrt-r2s-build}"/openwrt/bin/targets/rockchip/armv8/*.manifest; do
		[ -f "$cand" ] && { MANIFEST="$cand"; break; }
	done
fi
if [ -z "$MANIFEST" ] || [ ! -f "$MANIFEST" ]; then
	no "manifest сборки не найден (артефакт приёмки без списка пакетов — не проверить состав)"
else
	note "manifest: $MANIFEST ($(wc -l <"$MANIFEST") пакетов)"
	missing=""
	# критичное для всех карт: гаджет (S1), движок (S2), плагин (S3),
	# WiFi/сброс (S4), релей (S6)
	for p in kmod-usb-gadget kmod-usb-lib-composite kmod-usb-gadget-eth \
		kmod-usb-gadget-ncm kmod-usb-gadget-serial kmod-usb-dwc2 kmod-usb-roles \
		uhttpd luci luci-ssl luci-app-pppoe-bridge ip-full ppp ppp-mod-pppoe \
		luci-i18n-pppoe-bridge-ru luci-i18n-pppoe-bridge-zh-cn \
		luci-i18n-base-ru luci-i18n-base-zh-cn \
		dnsmasq dropbear firewall4 \
		kmod-mt7601u mt7601u-firmware kmod-rtl8xxxu rtl8188eu-firmware \
		rtl8192eu-firmware kmod-ath9k-htc ath9k-htc-firmware wpad-mini \
		wifi-scripts iw wireless-regdb kmod-usb-storage kmod-fs-vfat block-mount \
		rp-pppoe-common rp-pppoe-relay; do
		grep -q "^${p} - " "$MANIFEST" || missing="$missing $p"
	done
	if [ -z "$missing" ]; then
		ok "все критичные пакеты S1–S6 в manifest"
	else
		no "в manifest нет:$missing"
	fi
fi

############################################################
step "7. DTB в FIT: OTG переведён в peripheral"
############################################################
DEBUGFS="$(command -v debugfs || true)"
[ -n "$DEBUGFS" ] || { [ -x /sbin/debugfs ] && DEBUGFS=/sbin/debugfs; }
[ -n "$DEBUGFS" ] || { [ -x /usr/sbin/debugfs ] && DEBUGFS=/usr/sbin/debugfs; }

dd if="$WORK/disk.img" of="$WORK/boot.part" bs=512 skip="$BLBA" count="$BCNT" status=none
case "$BKIND" in
	ext)
		if [ -z "$DEBUGFS" ]; then
			no "нет debugfs (e2fsprogs) — kernel.img из ext4-boot-раздела не выгрузить"
		else
			"$DEBUGFS" -R "dump /kernel.img $WORK/fit.bin" "$WORK/boot.part" >/dev/null 2>&1 || true
		fi
		;;
	fat)
		mcopy -i "$WORK/boot.part" ::/kernel.img "$WORK/fit.bin" 2>/dev/null || true
		;;
esac
if [ ! -s "$WORK/fit.bin" ]; then
	no "не удалось выгрузить kernel.img (FIT) из boot-раздела"
else
	ok "FIT (kernel.img) выгружен: $(du -h "$WORK/fit.bin" | cut -f1)"
	DTB=""
	for p in 0 1 2 3 4; do
		dumpimage -T flat_dt -p "$p" -o "$WORK/dt-$p.dtb" "$WORK/fit.bin" >/dev/null 2>&1 || continue
		if fdtdump "$WORK/dt-$p.dtb" >"$WORK/dt-$p.dts" 2>/dev/null &&
			grep -q "usb@ff580000" "$WORK/dt-$p.dts"; then
			DTB="$WORK/dt-$p.dtb"
			note "DTB — подобраз flat_dt #$p"
			break
		fi
	done
	if [ -z "$DTB" ]; then
		no "в FIT нет DTB с узлом usb@ff580000 (usb20_otg)"
	else
		# снимаем DTS один раз в файл: grep -q в пайпе от fdtdump под pipefail
		# ловит SIGPIPE и даёт ложные FAIL
		fdtdump "$DTB" >"$WORK/dtb.dts" 2>/dev/null || true
		python3 - "$WORK/dtb.dts" >"$WORK/modes.txt" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()


def node_block(addr):
    m = re.search(r"(?m)^([ \t]*)usb@%s[ \t]*\{" % re.escape(addr), text)
    if not m:
        return None
    indent = m.group(1)
    rest = text[m.start():]
    for mm in re.finditer(r"(?m)^%s\};" % re.escape(indent), rest):
        return rest[:mm.end()]
    return rest


for addr in ("ff580000", "ff600000"):
    blk = node_block(addr)
    if blk is None:
        print("нет узла")
        continue
    m = re.search(r'dr_mode = "([a-z]+)"', blk)
    print(m.group(1) if m else "нет dr_mode")
PY
		{ read -r otg_mode; read -r usb3_mode; } <"$WORK/modes.txt"
		if [ "$otg_mode" = "peripheral" ]; then
			ok 'usb@ff580000 (usb20_otg): dr_mode = "peripheral" — USB-гаджет поднимется'
		else
			no "usb@ff580000: dr_mode = '$otg_mode', ожидалось \"peripheral\" — патч DTS не в образе"
		fi
		if [ "$usb3_mode" = "host" ]; then
			ok 'usb@ff600000 (USB3): dr_mode = "host" — патч не задел хост-порт'
		else
			no "usb@ff600000: dr_mode = '$usb3_mode', ожидалось \"host\""
		fi
		if grep -q 'NanoPi R2S' "$WORK/dtb.dts"; then
			ok "модель платы в DTB: NanoPi R2S"
		else
			no "в DTB нет модели NanoPi R2S — образ от другой платы"
		fi
	fi
fi

############################################################
step "8. Инструменты overlay в образе (RW /etc/config, uci)"
############################################################
# Записываемое /etc/config держится на трёх вещах: fstools создаёт на первом
# запуске раздел rootfs_data (libfstools/rootdisk.c — по смещению сразу за
# squashfs), ядро умеет overlayfs, uci пишет конфиги.
for f in "sbin/mount_root" "lib/preinit/80_mount_root" "lib/libfstools.so" \
	"etc/init.d/boot" "sbin/uci" "sbin/firstboot"; do
	if [ -e "$WORK/rootfs/$f" ]; then
		ok "в образе: /$f"
	else
		no "нет /$f — записываемое /etc/config на устройстве не поднимется"
	fi
done
# overlayfs на устройстве: модуль или встроен в ядро. В modules.builtin
# OpenWrt пишет только имя модуля (overlay.ko), без пути.
ovl_ko="$(find "$WORK/rootfs/lib/modules" -name 'overlay.ko*' 2>/dev/null | head -1 || true)"
ovl_builtin=""
for mb in "$WORK"/rootfs/lib/modules/*/modules.builtin; do
	[ -f "$mb" ] || continue
	grep -qE '(^|/)overlay\.ko$' "$mb" && ovl_builtin="$mb"
done
if [ -n "$ovl_ko" ]; then
	ok "overlayfs: модуль ${ovl_ko#"$WORK/rootfs/"}"
elif [ -n "$ovl_builtin" ]; then
	ok "overlayfs встроен в ядро (modules.builtin: ${ovl_builtin#"$WORK/rootfs/"})"
else
	no "в образе нет ни overlay.ko, ни записи overlayfs в modules.builtin"
fi

echo
if [ "$KEEP" = 0 ]; then rm -rf "$WORK"; else note "рабочий каталог сохранён: $WORK"; fi
echo "ИТОГ: пройдено $PASS, провалено $FAIL"
[ "$FAIL" = 0 ] && echo "образ готов к живой приёмке" || echo "образ НЕ прошёл приёмочную валидацию"
exit "$([ "$FAIL" = 0 ] && echo 0 || echo 1)"
