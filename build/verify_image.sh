#!/bin/bash
#
# verify_image.sh — приёмочная проверка собранного образа без железа.
#
# Структура образа (rockchip/armv8, FriendlyARM NanoPi R2S):
#   *.img.gz = gzip-поток (дисковый образ) + хвост append-metadata
#              (fwimage-трейлер "FWx0" вне gzip-потока — отсюда «trailing
#              garbage» у gzip; разбирается и перепроверяется fwtool'ом);
#   диск     = MBR: раздел 1 — ext4 с меткой "kernel" (kernel.img = FIT,
#              boot.scr), раздел 2 — squashfs (rootfs). Оба раздела помечены
#              в MBR типом 0x83 (scripts/gen_image_generic.sh без GUID делает
#              make_ext4fs), поэтому разделы определяются ПО СОДЕРЖИМОМУ, а не
#              по типу.
#
# Что проверяется:
#   1) распаковка, метаданные OpenWrt (структура + crc32 через fwtool),
#      таблица разделов, boot/root определяются по содержимому;
#   2) DTS-патч: из FIT (kernel.img) выгружается DTB; в узле usb@ff580000
#      (это лейбл usb20_otg, DWC2 0xff580000; в dtb лейблы не сохраняются,
#      поэтому ищем по адресу) должно быть dr_mode = "peripheral", а у
#      usb@ff600000 (usbdrd3) — по-прежнему "host"; модель — NanoPi R2S;
#   3) overlay-файлы внутри rootfs: побайтовое совпадение с files/ репозитория,
#      сохранённые режимы и симлинки автозапуска rc.d (procd стартует
#      /etc/rc.d/S19usbgadget через execlp — файл 0644 даёт EACCES); каждый
#      файл из files/ обязан быть в списке OVL, иначе проверка слепнет;
#   4) в rootfs есть модули гаджета (rndis/ecm/ncm/acm, libcomposite, dwc2,
#      configfs, udc-core) и LuCI;
#   5) если доступен manifest сборки — все критичные пакеты в нём.
#
# Использование: build/verify_image.sh [путь-к-sysupgrade.img.gz] [--keep]
#   по умолчанию берётся самый свежий образ из build/out/
#   --keep — не удалять рабочий каталог после проверки
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${VERIFY_DIR:-$REPO_DIR/build/out/.verify}"
FAIL=0

pass() { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=1; }
note() { printf '       %s\n' "$*"; }

KEEP=0
IMG=""
for a in "$@"; do
	case "$a" in
		--keep) KEEP=1 ;;
		*) IMG="$a" ;;
	esac
done
if [ -z "$IMG" ]; then
	IMG="$(ls -1t "$REPO_DIR"/build/out/*sysupgrade.img.gz 2>/dev/null | head -n1 || true)"
fi
[ -n "$IMG" ] && [ -f "$IMG" ] || { echo "не найден sysupgrade-образ (укажите путь аргументом)"; exit 2; }

# debugfs часто лежит в /sbin, которого нет в PATH обычного пользователя
DEBUGFS="$(command -v debugfs || true)"
[ -n "$DEBUGFS" ] || { [ -x /sbin/debugfs ] && DEBUGFS=/sbin/debugfs; }
[ -n "$DEBUGFS" ] || { [ -x /usr/sbin/debugfs ] && DEBUGFS=/usr/sbin/debugfs; }

echo "образ: $IMG"
rm -rf "$WORK"; mkdir -p "$WORK"

############################################################
echo
echo "1. Распаковка, метаданные, таблица разделов"
############################################################
# Образ = gzip-поток (диск) + append-metadata за его пределами. Усечённый
# gzip отсекается проверкой d.eof; хвост обязан быть fwimage-блоком с
# JSON-метаданными OpenWrt (magic "FWx0", тип INFO, size по факту).
python3 - "$IMG" "$WORK/disk.img" "$WORK/parts.txt" "$WORK/meta.json" <<'PY'
import json, struct, sys, zlib
img, disk_out, parts_out, meta_out = sys.argv[1:5]
raw = open(img, "rb").read()
d = zlib.decompressobj(31)
disk = d.decompress(raw)
if not d.eof:
    sys.exit("gzip-поток не завершён — образ повреждён/усечён")
meta = d.unused_data
open(disk_out, "wb").write(disk)

info = f"диск: {len(disk)} байт ({len(disk)//1024//1024} МиБ); хвост после gzip: {len(meta)} байт"
if meta:
    # Хвост — struct fwimage_trailer (big-endian): magic "FWx0", crc32, type
    # (1 = FWIMAGE_INFO), pad[3], size; внутри — JSON-метаданные OpenWrt.
    if len(meta) < 16:
        sys.exit(f"хвост короче fwimage-трейлера: {meta!r}")
    tr = meta[-16:]
    magic = int.from_bytes(tr[0:4], "big")
    crc = int.from_bytes(tr[4:8], "big")
    typ, size = tr[8], int.from_bytes(tr[12:16], "big")
    if magic != 0x46577830:
        sys.exit(f"в хвосте нет fwimage-трейлера (magic={magic:#x}, ждали 0x46577830 'FWx0') — "
                 "образ не от OpenWrt или обрезан")
    if typ != 1:
        sys.exit(f"тип fwimage-блока {typ}, ожидался 1 (FWIMAGE_INFO)")
    if size != len(meta):
        sys.exit(f"размер блока в трейлере ({size}) не совпадает с длиной хвоста ({len(meta)})")
    body = meta[:-16].lstrip(b"\0").rstrip(b"\0")
    obj, _ = json.JSONDecoder().raw_decode(body.decode("utf-8", "replace"))
    ver = obj.get("version", {})
    info += (f"; fwtool: type=INFO, crc32={crc:#010x}, size={size}; metadata: "
             f"{ver.get('dist')} {ver.get('version')} ({ver.get('revision')}), "
             f"devices={obj.get('supported_devices')}")
    open(meta_out, "w").write(json.dumps(obj, ensure_ascii=False, indent=1))
print("  " + info)

mbr = disk[:512]
if mbr[510:512] != b"\x55\xaa":
    sys.exit("нет сигнатуры MBR 0x55AA — это не дисковый образ")


def kind_at(off):
    """Тип ФС по содержимому раздела (в MBR у nanoPi-r2s у обоих 0x83)."""
    head = disk[off:off + 2048]
    if head[:4] == b"hsqs":
        return "squashfs"
    if len(head) >= 1082 and struct.unpack_from("<H", head, 1024 + 56)[0] == 0xEF53:
        return "ext"
    if head[54:57] == b"FAT" or head[82:85] == b"FAT":
        return "fat"
    return "?"


rows = []
for i in range(4):
    e = mbr[446 + 16 * i: 446 + 16 * (i + 1)]
    ptype = e[4]
    lba, cnt = struct.unpack("<II", e[8:16])
    if cnt:
        rows.append((i + 1, ptype, lba, cnt, kind_at(lba * 512)))
if not rows:
    sys.exit("таблица разделов пуста")
print("  разделы (N: тип в MBR, LBA старта, размер, содержимое):")
for n, ptype, lba, cnt, kind in rows:
    print(f"    {n}: MBR {ptype:#04x}, LBA {lba} ({lba*512//1024//1024} МиБ), "
          f"{cnt} секторов ({cnt*512//1024//1024} МиБ), ФС: {kind}")
end = max(lba + cnt for _, _, lba, cnt, _ in rows) * 512
if end != len(disk):
    sys.exit(f"конец последнего раздела ({end}) не совпадает с размером диска ({len(disk)})")
if not any(k == "squashfs" for *_, k in rows):
    sys.exit("в образе нет squashfs-раздела (rootfs)")
with open(parts_out, "w") as fh:
    for n, ptype, lba, cnt, kind in rows:
        fh.write(f"{n} {ptype:#04x} {lba} {cnt} {kind}\n")
PY

# Кросс-проверка метаданных штатным fwtool (он же проверяет crc32 блока).
# ВАЖНО: fwtool -i <файл> ОТКРЫВАЕТ <файл> НА ЗАПИСЬ (fopen "w") — работать
# только с копией внутри рабочего каталога, никогда с самим артефактом.
FWTOOL="${FWTOOL_PATH:-${BUILD_ROOT:-$HOME/openwrt-r2s-build}/openwrt/staging_dir/host/bin/fwtool}"
if [ ! -x "$FWTOOL" ]; then
	FWTOOL="$(command -v fwtool || true)"
fi
if [ -z "$FWTOOL" ] || [ ! -x "$FWTOOL" ]; then
	note "fwtool не найден — кросс-проверка метаданных пропущена"
else
	cp -f "$IMG" "$WORK/img.gz"
	if "$FWTOOL" -q -i "$WORK/meta.fwtool.json" "$WORK/img.gz" 2>/dev/null &&
		[ -s "$WORK/meta.fwtool.json" ]; then
		if python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2])); sys.exit(0 if a==b else 1)' \
			"$WORK/meta.json" "$WORK/meta.fwtool.json"; then
			pass "fwtool -i: метаданные читаются, crc32 сошёлся, JSON идентичен разобранному"
		else
			fail "fwtool извлёк другие метаданные, чем разобрал скрипт"
		fi
	else
		fail "fwtool не смог прочитать метаданные образа (трейлер/crc32)"
	fi
	cmp -s "$IMG" "$WORK/img.gz" ||
		fail "копия образа изменилась после fwtool (-i пишет в свой аргумент!)"
	rm -f "$WORK/img.gz"
fi

BOOT=""; ROOT=""
while read -r _n _ptype lba cnt kind; do
	case "$kind" in
		squashfs) ROOT="$lba $cnt $kind" ;;
		ext|fat) BOOT="$lba $cnt $kind" ;;
	esac
done < "$WORK/parts.txt"
[ -n "$BOOT" ] || { fail "в образе нет boot-раздела (ext4/FAT)"; exit 1; }
[ -n "$ROOT" ] || { fail "в образе нет rootfs (squashfs)"; exit 1; }
read -r BLBA BCNT BKIND <<<"$BOOT"
read -r RLBA RCNT RKIND <<<"$ROOT"
pass "boot-раздел: LBA $BLBA, ФС $BKIND"
pass "rootfs-раздел: LBA $RLBA, ФС $RKIND ($((RCNT*512/1024/1024)) МиБ)"

############################################################
echo
echo "2. DTS-патч в собранном FIT"
############################################################
dd if="$WORK/disk.img" of="$WORK/boot.part" bs=512 skip="$BLBA" count="$BCNT" status=none
case "$BKIND" in
	ext)
		if [ -z "$DEBUGFS" ]; then
			fail "нет debugfs (e2fsprogs) — не выгрузить kernel.img из ext4"
		else
			note "содержимое boot-раздела:"
			"$DEBUGFS" -R "ls -l /" "$WORK/boot.part" 2>/dev/null | sed -n '2,$p' | sed 's/^/         /' || true
			"$DEBUGFS" -R "dump /kernel.img $WORK/fit.bin" "$WORK/boot.part" >/dev/null 2>&1 || true
		fi
		;;
	fat)
		mdir -i "$WORK/boot.part" :: > "$WORK/boot.list" 2>/dev/null || true
		note "содержимое boot-раздела: $(tr '\n' ' ' < "$WORK/boot.list" | tr -s ' ')"
		mcopy -i "$WORK/boot.part" ::/kernel.img "$WORK/fit.bin" 2>/dev/null || true
		;;
esac
if [ -s "$WORK/fit.bin" ]; then
	pass "FIT (kernel.img) извлечён из образа: $(du -h "$WORK/fit.bin" | cut -f1)"
else
	fail "не удалось извлечь kernel.img из boot-раздела"
fi

if [ -s "$WORK/fit.bin" ]; then
	dumpimage -l "$WORK/fit.bin" > "$WORK/fit.list" 2>&1 || true
	note "FIT: $(grep -c 'Image [0-9]' "$WORK/fit.list" || echo 0) подобраз(ов)"
	DTB=""
	for p in 0 1 2 3 4; do
		dumpimage -T flat_dt -p "$p" -o "$WORK/dt-$p.dtb" "$WORK/fit.bin" >/dev/null 2>&1 || continue
		if fdtdump "$WORK/dt-$p.dtb" > "$WORK/dt-$p.dts" 2>/dev/null &&
			grep -q "usb@ff580000" "$WORK/dt-$p.dts"; then
			DTB="$WORK/dt-$p.dtb"; note "DTB — подобраз flat_dt #$p"
			break
		fi
	done
	if [ -z "$DTB" ]; then
		fail "в FIT не найден DTB с узлом usb@ff580000 (usb20_otg)"
	else
		# Снимаем DTS один раз в файл и дальше грепаем файл: grep -q в пайпе
		# от fdtdump под pipefail ловит SIGPIPE и даёт ложные FAIL.
		fdtdump "$DTB" > "$WORK/dtb.dts" 2>/dev/null || true
		# В dtb лейблы не сохраняются: usb20_otg адресуется как usb@ff580000,
		# usbdrd3 (USB3) — usb@ff600000. Начало узла ищем регуляркой, иначе
		# поймаем алиас ethernet1 = "/usb@ff600000/device@2".
		python3 - "$WORK/dtb.dts" > "$WORK/dtb-modes.txt" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()


def node_block(addr):
    m = re.search(r"(?m)^([ 	]*)usb@%s[ 	]*\{" % re.escape(addr), text)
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
		{ read -r otg_mode; read -r usb3_mode; } < "$WORK/dtb-modes.txt"
		if [ "$otg_mode" = "peripheral" ]; then
			pass 'usb@ff580000 (usb20_otg): dr_mode = "peripheral" — DTS-патч в образе'
		else
			fail "usb@ff580000: dr_mode = '$otg_mode', ожидалось \"peripheral\" — патч не попал в образ"
		fi
		if [ "$usb3_mode" = "host" ]; then
			pass 'usb@ff600000 (usbdrd3): dr_mode = "host" — патч не задел USB3'
		else
			note "usb@ff600000 (usbdrd3): dr_mode = $usb3_mode"
		fi

		if grep -q 'NanoPi R2S' "$WORK/dtb.dts"
		then pass "модель платы в dtb: $(grep -o 'NanoPi R2S' "$WORK/dtb.dts" | head -1)"
		else fail "в dtb нет модели NanoPi R2S"; fi
	fi
fi

############################################################
echo
echo "3. Overlay-файлы внутри rootfs (содержимое + режимы + rc.d)"
############################################################
dd if="$WORK/disk.img" of="$WORK/root.sqfs" bs=512 skip="$RLBA" count="$RCNT" status=none
OVL=(etc/config/network etc/config/dhcp etc/config/firewall etc/config/dropbear
	etc/inittab
	etc/config/uhttpd etc/config/pppoe-bridge etc/init.d/usbgadget
	etc/uci-defaults/70-pppoe-bridge-s1 etc/firewall.user
	etc/dnsmasq.clients.conf etc/pppoe-bridge.example etc/init.d/pppoe-bridge
	etc/hotplug.d/iface/99-pppoe-bridge etc/uci-defaults/80-pppoe-bridge
	usr/lib/pppoe-bridge/common.sh
	etc/hotplug.d/ieee80211/99-pppoe-bridge-ap etc/hotplug.d/block/99-factory-reset
	etc/init.d/factoryreset-usb usr/lib/pppoe-bridge/wifi-ap.sh
 usr/lib/pppoe-bridge/factory-reset.sh
 lib/firmware/rtlwifi/rtl8710bufw_SMIC.bin lib/firmware/rtlwifi/rtl8710bufw_UMC.bin)
unsquashfs -q -d "$WORK/rootfs" "$WORK/root.sqfs" "${OVL[@]}" >/dev/null 2>&1 || true
# Листинги: -l (пути) нужен ещё и на шаге 4, -ll (тип/права) — для режимов и
# симлинков. Усечённые списки не считаем ошибкой — проверки ниже отчитаются.
unsquashfs -l "$WORK/root.sqfs" > "$WORK/root.list" 2>/dev/null || true
unsquashfs -ll "$WORK/root.sqfs" > "$WORK/root.ll" 2>/dev/null || true

# Полнота покрытия: каждый файл overlay из files/ обязан быть в OVL — новый
# файл в files/ без строки в массиве = FAIL, а не молчаливое «все проверки
# пройдены» (именно так был пропущен etc/firewall.user).
while IFS= read -r rel; do
	case " ${OVL[*]} " in
		*" $rel "*) ;;
		*) fail "files/$rel не покрыт списком OVL — проверка режимов/содержимого для него не делается" ;;
	esac
done < <(cd "$REPO_DIR/files" && find . -type f -printf '%P\n' | sort)

for f in "${OVL[@]}"; do
	if [ ! -f "$WORK/rootfs/$f" ]; then
		fail "нет $f в rootfs"
	elif cmp -s "$WORK/rootfs/$f" "$REPO_DIR/files/$f"; then
		pass "$f — совпадает с files/$f"
	else
		fail "$f отличается от files/$f"
	fi
	# Режим в образе обязан совпадать с режимом в files/ (rsync -a → rootfs):
	# сверка одного содержимого (cmp) пропускала 0644 вместо 0755.
	src_perm="$(stat -c '%a' "$REPO_DIR/files/$f" 2>/dev/null || echo '?')"
	img_perm="$(stat -c '%a' "$WORK/rootfs/$f" 2>/dev/null || echo '?')"
	if [ "$src_perm" = "$img_perm" ]; then
		pass "$f — режим $img_perm совпадает с files/ ($src_perm)"
	else
		fail "$f — режим в образе $img_perm, в files/ $src_perm"
	fi
done

# Гаджет: procd (rcS) берёт /etc/rc.d/S19usbgadget и делает execlp() — при
# 0644 это EACCES, USB-гаджет (usb0/ttyGS0, весь mgmt-сегмент) не поднимается.
# То же требование к движку S2 (/etc/init.d/pppoe-bridge): без 0755 procd
# не выполнит S18pppoe-bridge и PPPoE-сессии не разложатся в network.
# И к S4-скану сброса (factoryreset-usb, S99).
for initd in usbgadget pppoe-bridge factoryreset-usb; do
	perm="$(stat -c '%a' "$WORK/rootfs/etc/init.d/$initd" 2>/dev/null || echo '?')"
	if [ "$perm" = 755 ]; then
		pass "etc/init.d/$initd — 0755: procd запустит скрипт на загрузке"
	else
		fail "etc/init.d/$initd — режим $perm, ожидался 0755 (procd получит EACCES)"
	fi
done
usb_ll="$(grep -F 'etc/init.d/usbgadget' "$WORK/root.ll" | head -n1 || true)"
case "$usb_ll" in
	-rwxr-xr-x*) pass "листинг squashfs: usbgadget — ${usb_ll%% *}" ;;
	'') fail "в листинге squashfs (unsquashfs -ll) нет etc/init.d/usbgadget" ;;
	*) fail "листинг squashfs: usbgadget — ${usb_ll%% *}, ожидалось -rwxr-xr-x" ;;
esac

# Симлинки автозапуска создаёт сборка (include/rootfs.mk → rc.common enable):
# без S19usbgadget гаджет не стартует, без K90usbgadget не останавливается.
# Движок S2: S18pppoe-bridge (до network S20) / K87pppoe-bridge.
# Скан сброса S4: S99factoryreset-usb (последним — после появления /dev-узлов).
# Релей S6: S50pppoe-relay (после network) / K50pppoe-relay.
for l in etc/rc.d/S19usbgadget etc/rc.d/K90usbgadget \
	etc/rc.d/S18pppoe-bridge etc/rc.d/K87pppoe-bridge \
	etc/rc.d/S99factoryreset-usb \
	etc/rc.d/S50pppoe-relay etc/rc.d/K50pppoe-relay; do
	if grep -qF "$l" "$WORK/root.list" && grep -qF "$l -> " "$WORK/root.ll"; then
		pass "$l — симлинк на месте"
	else
		fail "нет симлинка $l в rootfs (procd не запустит/не остановит сервис)"
	fi
done

# Секция релея в конфигурации движка (карты S6/S9): она должна быть в образе,
# но ВЫКЛЮЧЕННОЙ — живая приёмка 15.10.2026 показала, что штатный релей без
# сторожа односторонности трогает чужой PPPoE на общем WAN-сегменте. Содержимое
# файла уже сверено с files/ выше.
if grep -q "^config relay" "$WORK/rootfs/etc/config/pppoe-bridge" 2>/dev/null &&
	grep -q "option enabled '0'" "$WORK/rootfs/etc/config/pppoe-bridge"; then
	pass "etc/config/pppoe-bridge: секция config relay есть и выключена по умолчанию (карта S9)"
else
	fail "в образе нет выключенной по умолчанию секции config relay (релей поднялся бы без сторожа односторонности)"
fi

############################################################
echo
echo "4. Модули гаджета и LuCI в rootfs"
############################################################
# root.list (unsquashfs -l) построен на шаге 3. Модуль считается на месте,
# если он либо лежит в /lib/modules/<ver>/*.ko, либо вкомпилирован в ядро и
# назван в modules.builtin: ядро таргета собирает часть подсистем внутрь
# (rockchip/armv8/config-6.12: CONFIG_USB_STORAGE=y, CONFIG_CONFIGFS_FS=y,
# CONFIG_OVERLAY_FS=y), и тогда .ko в образе нет — это НЕ ошибка (проверка
# «нет .ko = FAIL» ложно валила исправный образ на usb-storage).
# В modules.builtin OpenWrt пишет только имена модулей, без путей.
BUILTIN_LIST=""
bl_line="$(grep -m1 'modules\.builtin$' "$WORK/root.list" || true)"
if [ -n "$bl_line" ]; then
	bpath="${bl_line#squashfs-root/}"
	if unsquashfs -q -d "$WORK/moddir" "$WORK/root.sqfs" "$bpath" >/dev/null 2>&1 &&
		[ -f "$WORK/moddir/$bpath" ]; then
		BUILTIN_LIST="$WORK/moddir/$bpath"
	fi
fi

module_check() {	# <имя>.ko — модуль в rootfs или запись в modules.builtin
	local name="$1" re
	re="(^|/)${name//./\\.}\$"
	if grep -qE "$re" "$WORK/root.list"; then
		pass "модуль $name"
	elif [ -n "$BUILTIN_LIST" ] && grep -qxF "$name" "$BUILTIN_LIST"; then
		pass "$name встроен в ядро (modules.builtin образа)"
	else
		fail "нет модуля $name (и нет записи в modules.builtin)"
	fi
}

for name in libcomposite.ko usb_f_rndis.ko usb_f_ecm.ko usb_f_acm.ko \
	usb_f_ncm.ko dwc2.ko udc-core.ko configfs.ko; do
	module_check "$name"
done
for f in "www/cgi-bin/luci" "usr/share/ucode/luci/uhttpd.uc" "etc/init.d/dropbear" "usr/sbin/dnsmasq" \
	"usr/sbin/pppoe-relay" "etc/init.d/pppoe-relay" "etc/config/pppoe" "usr/sbin/nft"; do
	if grep -q "$f" "$WORK/root.list"; then pass "в образе: $f"; else fail "нет в образе: $f"; fi
done
# Пакет LuCI-приложения (карта S3): вкладки, меню, ACL и rpcd-плагин статуса
# приезжают из пакета luci-app-pppoe-bridge (наличие пакета в образе не видно по
# файлам overlay — они в files/ не лежат).
for f in "usr/share/rpcd/ucode/pppoe-bridge.uc" \
	"usr/share/luci/menu.d/luci-app-pppoe-bridge.json" \
	"usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json" \
	"www/luci-static/resources/pppoe-bridge/common.js" \
	"www/luci-static/resources/view/pppoe-bridge/sessions.js" \
	"www/luci-static/resources/view/pppoe-bridge/bindings.js" \
	"www/luci-static/resources/view/pppoe-bridge/status.js" \
	"www/luci-static/resources/view/pppoe-bridge/diagnostics.js" \
	"www/luci-static/resources/view/pppoe-bridge/management.js"; do
	if grep -qF "$f" "$WORK/root.list"; then pass "в образе: $f (плагин S3)"; else fail "нет в образе: $f (плагин S3 не установлен)"; fi
done
for f in "usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo" \
	"usr/lib/lua/luci/i18n/pppoe-bridge.zh-cn.lmo" \
	"usr/lib/lua/luci/i18n/base.ru.lmo" \
	"usr/lib/lua/luci/i18n/base.zh-cn.lmo" \
	"etc/uci-defaults/luci-i18n-pppoe-bridge-ru" \
	"etc/uci-defaults/luci-i18n-pppoe-bridge-zh-cn" \
	"etc/uci-defaults/luci-i18n-base-ru" \
	"etc/uci-defaults/luci-i18n-base-zh-cn"; do
	if grep -qF "$f" "$WORK/root.list"; then pass "в образе: $f (переводы S7)"; else fail "нет в образе: $f (пакет перевода не установлен)"; fi
done
# Каталог переводов LuCI (карта S7): загрузчик каталога (ucode dispatcher.uc:
# load_catalog(lang, '/usr/lib/lua/luci/i18n')) подхватывает ВСЕ *.<язык>.lmo из
# каталога, поэтому наличие файлов = перевод и плагина, и базового интерфейса.
# Имя <basename>.<язык>.lmo собирает luci.mk: po2lmo из po/<язык>/<basename>.po,
# где <basename> — имя пакета без luci-app-, <язык> — алиас (zh_Hans → zh-cn).# rpcd грузит только не-world-writable скрипты (rpcd/ucode.c) — 0644 в образе.
uc_ll="$(grep -F 'usr/share/rpcd/ucode/pppoe-bridge.uc' "$WORK/root.ll" | head -n1 || true)"
case "$uc_ll" in
	-rw-r--r--*) pass "листинг squashfs: rpcd-плагин — ${uc_ll%% *}" ;;
	'') fail "в листинге squashfs нет usr/share/rpcd/ucode/pppoe-bridge.uc" ;;
	*) fail "листинг squashfs: rpcd-плагин — ${uc_ll%% *}, ожидалось -rw-r--r--" ;;
esac

# --- S4: стек WiFi-AP и USB-накопителя (карта S4) ---------------------------
# module_check якорит имя по концу пути: «fat.ko» не совпадёт с «vfat.ko»
# (иначе одна и та же проверка ловила бы два разных модуля) и учитывает
# встроенные в ядро подсистемы (usb-storage.ko = CONFIG_USB_STORAGE=y).
for name in mt7601u.ko rtl8xxxu.ko ath9k_htc.ko cfg80211.ko \
	mac80211.ko usb-storage.ko vfat.ko fat.ko nls_cp437.ko; do
	module_check "$name"
done
# MAC клиента на WAN (карта S10): macvlan.ko нужен netifd, чтобы создать
# устройство pvmacN для сессии с client_mac_mode=1 (kmod-macvlan). Ядро
# таргета без CONFIG_MACVLAN, поэтому модуль обязан быть в rootfs (или в
# modules.builtin, если сборка его вкомпилирует).
module_check macvlan.ko
# Прошивки (без них драйверы не поднимут адаптер) и hostapd/wifi-тулинг.
for f in "lib/firmware/mediatek/mt7601u.bin" "lib/firmware/ath9k_htc/htc_9271-1.4.0.fw" \
	"lib/firmware/rtlwifi/rtl8188eufw.bin" "lib/firmware/rtlwifi/rtl8192eu_nic.bin" \
	"usr/sbin/wpad" "sbin/wifi" "usr/sbin/iw" "lib/firmware/regulatory.db"; do
	if grep -q "$f" "$WORK/root.list"; then pass "в образе: $f"; else fail "нет в образе: $f"; fi
done
# Каталоги подсистем hotplug: procd вызывает /etc/hotplug.d/<подсистема>/* по
# generic-правилу hotplug.json «isdir» — каталог в образе создаёт наш собственный
# overlay (files/etc/hotplug.d/<подсистема>/99-…), так что для этого пакеты не
# нужны. Проверяем штатные скрипты подсистем, без которых наша логика осталась
# бы без полезной работы: 10-wifi-detect (создаёт секции wifi-device/wifi-iface
# при появлении адаптера) и 10-mount (штатное fstab-автомонтирование; работает
# раньше нашего 99-factory-reset — см. pb_reset_probe).
for d in "etc/hotplug.d/ieee80211/10-wifi-detect" "etc/hotplug.d/block/10-mount"; do
	if grep -q "$d" "$WORK/root.list"; then pass "в образе: $d"; else fail "нет в образе: $d"; fi
done
# Конфига радио в образе быть не должно: секции wifi-device/wifi-iface создаются
# при появлении адаптера (path у каждого адаптера свой — заранее неизвестен).
if grep -q "etc/config/wireless" "$WORK/root.list"; then
	note "в образе есть etc/config/wireless — ожидалось, что конфиг радио генерируется на устройстве"
else
	pass "etc/config/wireless в образе нет — конфиг радио создаётся при появлении адаптера"
fi

# Релей (S6) опирается на nft-таблицу bridge-семейства для ACL (relay.mac), а
# сторож односторонности (S9) — на таблицу netdev-семейства с хуком ingress на
# порту провайдера. Отдельных модулей нет: оба семейства компилируются внутрь
# nf_tables.ko (net/netfilter/nft_chain_filter.o, CONFIG_NF_TABLES_BRIDGE и
# CONFIG_NF_TABLES_NETDEV), а сборка образа вырезает из модулей только имена
# символов, не код. Поэтому проверяем наличие самого nf_tables.ko (его даёт
# kmod-nft-core).
NFKO="$(grep -m1 -E "lib/modules/[^/]+/nf_tables\.ko$" "$WORK/root.list" | head -n1 || true)"
if [ -n "$NFKO" ]; then
	pass "lib/modules: nf_tables.ko на месте ($NFKO) — bridge- и netdev-семейства nft для релея"
	note "поведение фильтров проверяется на живом ядре: tests/relay-netns-test.sh, tests/relay-wan-netns-test.sh"
else
	fail "в rootfs нет nf_tables.ko — таблицы bridge/netdev-семейств (ACL и сторож релея) не создадутся"
fi

# /etc/config/pppoe из пакета — шаблон из одних комментариев: активную секцию
# pppoe_relay дописывает движок при загрузке (/etc/init.d/pppoe-bridge, S18).
# Файл обязан быть в образе: раньше проверка молчала при его отсутствии —
# `[ -f ] && grep -q` в условии FAIL'а давала «шаблон без секций» и на образе,
# где файла нет вовсе (та же дыра, что находка К1 в tests/validate_image.sh).
unsquashfs -q -d "$WORK/pkgcfg" "$WORK/root.sqfs" etc/config/pppoe >/dev/null 2>&1 || true
if [ ! -f "$WORK/pkgcfg/etc/config/pppoe" ]; then
	fail "в образе нет /etc/config/pppoe (conffile пакета ppp) — движку некуда класть секции PPPoE и релея"
elif grep -qE "^[[:space:]]*config[[:space:]]+pppoe_relay" "$WORK/pkgcfg/etc/config/pppoe"; then
	fail "в образе /etc/config/pppoe уже содержит активную секцию pppoe_relay (ждём шаблон пакета)"
else
	pass "etc/config/pppoe: шаблон пакета без активных секций (секцию создаёт движок)"
fi

############################################################
echo
echo "5. Manifest сборки (если найден)"
############################################################
MANIFEST="${MANIFEST:-}"
if [ -z "$MANIFEST" ]; then
	for cand in "$REPO_DIR"/build/out/*.manifest \
		"${BUILD_ROOT:-$HOME/openwrt-r2s-build}"/openwrt/bin/targets/rockchip/armv8/*.manifest; do
		[ -f "$cand" ] && { MANIFEST="$cand"; break; }
	done
fi
if [ -z "$MANIFEST" ] || [ ! -f "$MANIFEST" ]; then
	note "manifest не найден — шаг пропущен (проверка модулей в rootfs сделана выше)"
else
	note "manifest: $MANIFEST ($(wc -l < "$MANIFEST") пакетов)"
	missing=""
	for p in kmod-usb-gadget kmod-usb-lib-composite kmod-usb-gadget-eth \
		kmod-usb-gadget-ncm kmod-usb-gadget-serial kmod-usb-dwc2 kmod-usb-roles \
		uhttpd luci luci-ssl luci-app-pppoe-bridge ip-full ppp ppp-mod-pppoe \
		luci-i18n-pppoe-bridge-ru luci-i18n-pppoe-bridge-zh-cn \
		luci-i18n-base-ru luci-i18n-base-zh-cn \
		dnsmasq dropbear firewall4 \
		kmod-mt7601u mt7601u-firmware kmod-rtl8xxxu rtl8188eu-firmware rtl8188fu-firmware \
		rtl8192eu-firmware kmod-ath9k-htc ath9k-htc-firmware wpad-mini \
		wifi-scripts iw wireless-regdb kmod-usb-storage kmod-fs-vfat block-mount \
		usb-modeswitch \
		rp-pppoe-common rp-pppoe-relay kmod-macvlan; do
		grep -q "^${p} - " "$MANIFEST" || missing="$missing $p"
	done
	if [ -z "$missing" ]; then
		pass "все критичные пакеты в manifest"
	else
		fail "в manifest нет:$missing"
	fi
fi

echo
if [ "$KEEP" = 0 ]; then rm -rf "$WORK"; else note "рабочий каталог сохранён: $WORK"; fi
if [ "$FAIL" = 0 ]; then
	echo "ИТОГ: все проверки пройдены"
else
	echo "ИТОГ: есть проваленные проверки (см. FAIL выше)"
fi
exit "$FAIL"
