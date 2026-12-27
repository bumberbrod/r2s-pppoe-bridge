#!/bin/bash
# tests/wifi-reset-test.sh — прогон логики S4 на хосте: WiFi-AP управления и
# сброс на дефолт USB-флешкой. Без железа, на моках внешних команд.
#
# Что проверяется (описание поведения — docs/wifi-reset.md):
#   W1  uevent ieee80211 (ACTION=add, DEVICENAME=phy0) → точка доступа в
#       /etc/config/wireless: mode ap, network mgmt, encryption none, disabled 0,
#       SSID PPPoEBridge<MAC адаптера без двоеточий>;
#   W2  переиспользуется существующая секция wifi-device (ключ — path от штатной
#       детекции): второй секции на тот же адаптер не появляется;
#   W3  штатная секция default_radioN (смотрит в клиентский сегмент lan) гасится;
#   W3б та же секция уже выключена (disabled 1) → итог тот же, повтор — no-op;
#   W4  идемпотентность: повторный add и событие change не меняют конфиг;
#   W5  невалидный/нулевой MAC — конфигурация не меняется, причина в журнале;
#   W6  секции радио нет: сначала штатная детекция («wifi config»), при её отказе —
#       своя минимальная секция (type mac80211, path, band, channel auto);
#   W7  сквозной прогон настоящего hotplug-скрипта процессом (uevent-мок:
#       PATH-подмены uci/wifi/iw, PB_LIB_DIR — каталог репозитория);
#   W8  согласованность с S1: сеть mgmt → мост br-mgmt, один dnsmasq-инстанс
#       mgmt (пул 10.67.0.2–50) и зона firewall mgmt для WiFi-клиента;
#   W9  (S17) адаптер выдернут (uevent remove настоящим hotplug-скриптом):
#       радио погашено (wifi down), наша AP-секция выключена, реестр снят,
#       зомби hostapd, переживший адаптер, остановлен по ТОЧНОМУ pid;
#   W10 (S17) повторная вставка (в т.ч. под другим именем phy при том же
#       USB-пути): AP поднимается снова, секция радио та же, дублей нет;
#   W11 (S17) remove без реестра: радиосекция находится по option phy —
#       уборка выполняется и в этом случае;
#   W12 (S17) remove незнакомого phy: ничего не гасим, wifi не зовём,
#       причина — в журнале (отрицательный контроль);
#   R1  uevent block (ACTION=add, DEVNAME=sda1), USB-носитель с файлом
#       FACTORY_RESET в корне → mount -o ro, firstboot -y, reboot (в этом порядке);
#   R2  без файла — ничего: монтирование ro, размонтирование, сброса нет;
#   R2б носитель уже смонтирован вне нас (включённая запись fstab → штатный
#       10-mount раньше нашего 99): своего mount нет (иначе EBUSY ro/rw), файл
#       читается в существующей точке, чужую точку не размонтируем;
#   R3  не-USB раздел (mmcblk0p1) с файлом — не трогаем вообще (даже не монтируем);
#   R4  носитель не изменяется; повторное событие не запускает второй сброс;
#   R5  скан при загрузке (pb_reset_scan — то, что зовёт init.d factoryreset-usb)
#       и сухой отчёт status: находит носитель, не сбрасывает;
#   R6  сквозной прогон настоящего hotplug-скрипта block процессом;
#   R7  ошибка firstboot → перезагрузки нет, маркер снят;
#   S1  синтаксис: sh -n, busybox ash -n, shellcheck (если есть).
#
# Запуск: tests/wifi-reset-test.sh
# Требуется: python3 (мок uci), sh; busybox и shellcheck — опционально.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB_AP="$REPO/files/usr/lib/pppoe-bridge/wifi-ap.sh"
LIB_RESET="$REPO/files/usr/lib/pppoe-bridge/factory-reset.sh"
HP_AP="$REPO/files/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap"
HP_BLOCK="$REPO/files/etc/hotplug.d/block/99-factory-reset"
INITD="$REPO/files/etc/init.d/factoryreset-usb"
MOCK="python3 $HERE/mocks/mockctl.py"
T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/wifi-reset-test.XXXXXX")}"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

assert_eq() {	# <факт> <ожидаемое> <описание>
	if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено: '$1', ожидалось: '$2')"; fi
}
assert_has() {	# <файл> <шаблон grep -F> <описание>
	if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else
		no "$3 (в $1 нет '$2')"
		sed 's/^/       | /' "$1" 2>/dev/null | head -20
	fi
}
assert_hasnt() {
	if grep -qF -- "$2" "$1" 2>/dev/null; then
		no "$3 (в $1 всё ещё есть '$2')"
		grep -nF -- "$2" "$1" | head -5 | sed 's/^/       | /'
	else ok "$3"; fi
}
assert_count() {	# <файл> <шаблон grep -c> <ожидаемое> <описание>
	local n
	n=$(grep -cF -- "$2" "$1" 2>/dev/null || true)
	assert_eq "${n:-0}" "$3" "$4"
}
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else no "$3 (в выводе нет '$2')"; fi
}
assert_stream_hasnt() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then no "$3 (в выводе всё ещё есть '$2')"; else ok "$3"; fi
}

# --- фикстура ---------------------------------------------------------------
rm -rf "$T"
mkdir -p "$T/etc/config" "$T/tmp" "$T/log" "$T/bin" "$T/dev" "$T/mnt" "$T/proc" \
	"$T/sys/class/ieee80211" "$T/sys/class/block" "$T/media"
: >"$T/proc/mounts"

WIRELESS="$T/etc/config/wireless"
WIFI_LOG="$T/log/wifi.log"
IW_LOG="$T/log/iw.log"
SEQ_LOG="$T/log/seq.log"
AP_LOG="$T/log/wifi-ap.log"
RESET_LOG="$T/log/factory-reset.log"
MOUNT_LOG="$T/log/mount.log"
FB_LOG="$T/log/firstboot.log"
RB_LOG="$T/log/reboot.log"
IW_INFO="$T/log/iw-info.txt"
: >"$WIFI_LOG"; : >"$IW_LOG"; : >"$SEQ_LOG"; : >"$AP_LOG"
: >"$MOUNT_LOG"; : >"$FB_LOG"; : >"$RB_LOG"

# Пути библиотек/железа — в фикстуру (те же переменные, что и на устройстве).
export PB_LIB_DIR="$REPO/files/usr/lib/pppoe-bridge"
export PB_AP_CONFIG="$WIRELESS"
export PB_AP_PHY_DIR="$T/sys/class/ieee80211"
export PB_AP_DEVICES_ROOT="$T/sys/devices"
export PB_AP_WIFI_BIN="$T/bin/wifi"
export PB_AP_IW_BIN="$T/bin/iw"
export PB_AP_LOG_FILE="$AP_LOG"
export PB_AP_RETRIES=0
export PB_AP_RETRY_SLEEP=0
# Карта S17: реестр «phy → радио», карта процессов для поиска hostapd и нулевые
# паузы ожидания (чтобы сценарии выдёргивания шли без sleep).
export PB_AP_STATE_DIR="$T/tmp/pppoe-bridge"
export PB_AP_PROC_DIR="$T/proc"
export PB_AP_HOSTAPD_GRACE=0
export PB_AP_HOSTAPD_KILL_GRACE=0
export PB_RESET_SYS_BLOCK="$T/sys/class/block"
export PB_RESET_DEV_DIR="$T/dev"
export PB_RESET_MNT="$T/mnt"
export PB_RESET_MARK="$T/tmp/factoryreset-usb.done"
export PB_RESET_MOUNTS="$T/proc/mounts"
export PB_RESET_FIRSTBOOT_CMD="$T/bin/firstboot"
export PB_RESET_LOG_FILE="$RESET_LOG"
export PB_MOCK_ROOT="$T"
export PB_MOCK_STATE="$T/tmp/state.json"

# --- мок uci (python) -------------------------------------------------------
# Состояние UCI хранит tests/mocks/mockctl.py в файлах фикстуры (PB_MOCK_ROOT).
cat >"$T/bin/uci" <<EOF
#!/bin/sh
exec $MOCK uci "\$@"
EOF
# --- мок /sbin/wifi: «config» — штатная детекция (секция радио), «up» — журнал.
cat >"$T/bin/wifi" <<EOF
#!/bin/sh
echo "wifi \$*" >>"$WIFI_LOG"
case "\$1" in
config)
	[ "\${WIFI_CONFIG_MODE:-detect}" = "detect" ] || exit 0
	"$T/bin/uci" -q set wireless.radio0=wifi-device
	"$T/bin/uci" -q set wireless.radio0.type=mac80211
	"$T/bin/uci" -q set wireless.radio0.path=platform/ff600000.usb/usb2/2-1/2-1:1.0
	"$T/bin/uci" -q set wireless.radio0.band=2g
	"$T/bin/uci" -q set wireless.radio0.channel=11
	"$T/bin/uci" -q commit wireless
	;;
esac
exit 0
EOF
# --- мок iw: возможности адаптера (выход — файл IW_INFO, как у настоящего iw)
cat >"$T/bin/iw" <<EOF
#!/bin/sh
echo "iw \$*" >>"$IW_LOG"
case "\$*" in
"phy "*" info") cat "$IW_INFO" 2>/dev/null ;;
esac
exit 0
EOF
# --- моки опасных команд сброса --------------------------------------------
# mount: пускает только "-o ro"; «монтирование» — копия содержимого носителя из
# фикстуры media/<устройство> (проверяем вызовы и содержимое, а не ядро).
cat >"$T/bin/mount" <<EOF
#!/bin/sh
echo "mount \$*" >>"$MOUNT_LOG"
echo "mount" >>"$SEQ_LOG"
[ "\$1" = "-o" ] && [ "\$2" = "ro" ] || { echo "БЕЗ -o ro: \$*" >>"$MOUNT_LOG"; exit 1; }
dev="\$3"; mnt="\$4"
[ -n "\$dev" ] && [ -n "\$mnt" ] || exit 1
# Как ядро: тот же суперблок, уже смонтированный в другой точке (штатный
# 10-mount с rw), повторно не монтируется — EBUSY на конфликте ro/rw.
if grep -qs "^\$dev " "$PB_RESET_MOUNTS"; then
	echo "EBUSY: \$dev уже смонтирован" >>"$MOUNT_LOG"
	exit 1
fi
mkdir -p "\$mnt" || exit 1
d="\${dev##*/}"
[ -d "$T/media/\$d" ] && cp -a "$T/media/\$d/." "\$mnt/" 2>/dev/null
exit 0
EOF
cat >"$T/bin/umount" <<EOF
#!/bin/sh
echo "umount \$*" >>"$MOUNT_LOG"
echo "umount" >>"$SEQ_LOG"
case "\$1" in "$T/mnt"/*) rm -rf "\$1" ;; esac
exit 0
EOF
cat >"$T/bin/firstboot" <<EOF
#!/bin/sh
echo "firstboot \$*" >>"$FB_LOG"
echo "firstboot" >>"$SEQ_LOG"
exit "\${FIRSTBOOT_RC:-0}"
EOF
cat >"$T/bin/reboot" <<EOF
#!/bin/sh
echo "reboot \$*" >>"$RB_LOG"
echo "reboot" >>"$SEQ_LOG"
exit 0
EOF
# --- шим /etc/rc.common ------------------------------------------------------
# На хосте /etc/rc.common нет. Шим повторяет минимальную логику реального файла
# (package/base-files/files/etc/rc.common: source init-скрипта → ALL_COMMANDS,
# куда добавляется EXTRA_COMMANDS → вызов действия) — так в тесте выполняется
# НАСТОЯЩИЙ файл init.d, а не только библиотека. Базовые команды перечислены
# теми же именами, что регистрирует реальный rc.common через extra_command().
# Сам shebang `#!/bin/sh /etc/rc.common` и порядок загрузки (START=99)
# проверяются статически ниже.
cat >"$T/rc.common" <<'EOF'
#!/bin/sh
initscript=$1
action=${2:-help}
ALL_COMMANDS="boot shutdown depends start stop restart reload enable disable enabled"
EXTRA_COMMANDS=""
help() { echo "шим rc.common: доступны: $ALL_COMMANDS"; }
. "$initscript"
ALL_COMMANDS="${ALL_COMMANDS} ${EXTRA_COMMANDS}"
case " $ALL_COMMANDS " in
	*" $action "*) ;;
	*) action=help ;;
esac
"$action"
EOF
chmod 755 "$T/bin"/* "$T/rc.common"

# --- фикстуры sysfs ---------------------------------------------------------
AP_PATH="platform/ff600000.usb/usb2/2-1/2-1:1.0"

phy_fixture() {	# $1 = phy, $2 = MAC (содержимое /sys/class/ieee80211/<phy>/macaddress)
	mkdir -p "$PB_AP_PHY_DIR/$1" "$T/sys/devices/$AP_PATH"
	printf '%s\n' "$2" >"$PB_AP_PHY_DIR/$1/macaddress"
	ln -sfn "$T/sys/devices/$AP_PATH" "$PB_AP_PHY_DIR/$1/device"
}

# USB-носитель: один носитель с разделом sda1, один без таблицы разделов (sdb).
usb_block_fixture() {
	local usb="$T/sys/devices/platform/ff600000.usb/usb2/2-1"
	mkdir -p "$usb/idVendor" "$usb/2-1:1.0/host3/target3:0:0/3:0:0:0/block/sda/sda1" \
		"$usb/2-1:1.0/host3/target3:0:0/4:0:0:0/block/sdb"
	printf '1a2b\n' >"$usb/idVendor/product"
	: >"$usb/2-1:1.0/host3/target3:0:0/3:0:0:0/block/sda/sda1/partition"
	ln -sfn "$usb/2-1:1.0/host3/target3:0:0/3:0:0:0/block/sda" "$PB_RESET_SYS_BLOCK/sda"
	ln -sfn "$usb/2-1:1.0/host3/target3:0:0/3:0:0:0/block/sda/sda1" "$PB_RESET_SYS_BLOCK/sda1"
	ln -sfn "$usb/2-1:1.0/host3/target3:0:0/4:0:0:0/block/sdb" "$PB_RESET_SYS_BLOCK/sdb"
	: >"$PB_RESET_DEV_DIR/sda1"
	: >"$PB_RESET_DEV_DIR/sdb"
}

# Внутренний (не USB) раздел SD-карты: сброс с него запускаться не должен.
mmc_block_fixture() {
	local mmc="$T/sys/devices/platform/ff000000.mmc/mmc_host/mmc0/mmc0:0001/block/mmcblk0"
	mkdir -p "$mmc/mmcblk0p1"
	: >"$mmc/mmcblk0p1/partition"
	ln -sfn "$mmc/mmcblk0" "$PB_RESET_SYS_BLOCK/mmcblk0"
	ln -sfn "$mmc/mmcblk0p1" "$PB_RESET_SYS_BLOCK/mmcblk0p1"
	: >"$PB_RESET_DEV_DIR/mmcblk0p1"
}

# Носитель в фикстуре: $1 = устройство, $2 = 1 — положить файл FACTORY_RESET.
# Каждый вызов начинает носитель «с чистого листа» (в файловой системе хоста).
media_fixture() {	# $1 = sda1|sdb|mmcblk0p1, $2 = 1 — добавить FACTORY_RESET
	rm -rf "${T:?}/media/$1"
	mkdir -p "$T/media/$1"
	[ "${2:-0}" = 1 ] && : >"$T/media/$1/FACTORY_RESET"
	return 0
}

# Носитель УЖЕ смонтирован кем-то другим: запись в таблице смонтированного
# (на устройстве это /proc/mounts) + точка монтирования вне $PB_RESET_MNT, как
# после штатного 10-mount (включённая запись fstab). Своего mount наш код делать
# не должен: второй mount того же суперблока даст EBUSY (ro против rw).
foreign_mount_fixture() {	# $1 = устройство, $2 = 1 — положить FACTORY_RESET
	local mnt="$T/foreign/$1"
	rm -rf "$T/foreign"
	mkdir -p "$mnt"
	[ "${2:-0}" = 1 ] && : >"$mnt/FACTORY_RESET"
	printf '%s %s vfat rw,relatime 0 0\n' "$(pb_reset_dev_path "$1")" "$mnt" >>"$PB_RESET_MOUNTS"
}

# «Штатная» конфигурация радио: секция wifi-device по path + default_radio0
# (сеть lan) — как её создаёт /sbin/wifi config. Штатная секция ВКЛЮЧЕНА:
# mac80211.uc пишет disabled '0', если в board.json есть board.wlan.defaults,
# а оператор мог включить её и сам. Именно этот случай обязан гасить наш код
# (иначе WiFi-клиент попал бы в клиентский сегмент lan с публичными IP).
# $1 = 1 — секция уже выключена (оператор погасил сам или отработал прошлый прогон).
wireless_stock_fixture() {	# $1 = disabled штатной секции (по умолчанию 0)
	local disabled="${1:-0}"
	cat >"$WIRELESS" <<EOF
config wifi-device 'radio0'
	option type 'mac80211'
	option path '$AP_PATH'
	option band '2g'
	option channel '11'
	option htmode 'HT20'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option network 'lan'
	option mode 'ap'
	option ssid 'OpenWrt'
	option encryption 'none'
	option disabled '$disabled'
EOF
}

svc_reset() {	# очистить журналы и состояние моков между сценариями
	: >"$WIFI_LOG"; : >"$IW_LOG"; : >"$SEQ_LOG"; : >"$MOUNT_LOG"
	: >"$FB_LOG"; : >"$RB_LOG"
	rm -f "$PB_RESET_MARK" "$T/tmp/state.json"
	rm -rf "${PB_RESET_MNT:?}"
	rm -rf "$PB_AP_STATE_DIR" "$T"/proc/[0-9]*
	mkdir -p "$PB_RESET_MNT"
	: >"$T/proc/mounts"
}

# --- подключение библиотек (логика — та же, что на устройстве) --------------
# shellcheck disable=SC1090
. "$LIB_AP"
# shellcheck disable=SC1090
. "$LIB_RESET"

# Обёртки внешних команд → мок-скрипты фикстуры (устройство вызывает настоящие).
pb_ap_run_uci() { "$T/bin/uci" "$@"; }
pb_ap_run_wifi() { "$T/bin/wifi" "$@"; }
pb_ap_run_iw() { "$T/bin/iw" "$@"; }
pb_reset_run_mount() { "$T/bin/mount" "$@"; }
pb_reset_run_umount() { "$T/bin/umount" "$@"; }
pb_reset_run_reboot() { "$T/bin/reboot" "$@"; }

# uevent-мок: то же окружение, что procd передаёт скриптам hotplug.
uevent_ap() {	# $1 = phy, $2 = ACTION (по умолчанию add) — вызов точки входа
	ACTION="${2:-add}" DEVICENAME="$1" DEVPATH="/devices/$AP_PATH/ieee80211/$1" \
		pb_ap_handle_event
}
uevent_block() {	# $1 = устройство, $2 = ACTION
	ACTION="${2:-add}" DEVNAME="$1" DEVICENAME="$1" DEVPATH="/devices/block/$1" \
		pb_reset_handle_event
}

# Тот же uevent, но настоящим hotplug-скриптом как отдельным процессом
# (как это делает procd: sh -c '. /lib/functions.sh; . <скрипт>').
uevent_ap_proc() {	# $1 = phy, $2 = ACTION
	PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" ACTION="${2:-add}" DEVICENAME="$1" \
		DEVPATH="/devices/$AP_PATH/ieee80211/$1" \
		sh "$HP_AP" >/dev/null 2>&1
}

# Фейковый hostapd радиосекции (карта S17): реальный процесс + запись
# /proc/<pid>/cmdline в фикстуре. Движок ищет hostapd по пути конфигурации
# ИМЕННО этого phy в /proc — корень подменяем фикстурой, чтобы не задеть
# настоящие процессы хоста, но kill приходит по реальному pid.
# PID возвращается в FAKE_HOSTAPD_PID, а не через stdout: процесс, запущенный
# внутри $(...), умирает вместе с подстановкой — проверять было бы нечего.
FAKE_HOSTAPD_PID=''
fake_hostapd() {	# $1 = phy → FAKE_HOSTAPD_PID
	local pid
	mkdir -p "$PB_AP_PROC_DIR"
	bash -c "exec -a 'hostapd /var/run/hostapd-$1.conf' sleep 60" &
	pid=$!
	mkdir -p "$PB_AP_PROC_DIR/$pid"
	printf 'hostapd\000/var/run/hostapd-%s.conf\000' "$1" >"$PB_AP_PROC_DIR/$pid/cmdline"
	FAKE_HOSTAPD_PID="$pid"
}
uevent_block_proc() {	# $1 = устройство, $2 = ACTION
	PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" ACTION="${2:-add}" DEVNAME="$1" \
		DEVICENAME="$1" DEVPATH="/devices/block/$1" \
		sh "$HP_BLOCK" >/dev/null 2>&1
}
run_initd() {	# $1 = start|status — настоящий файл init.d через шим rc.common
	# PATH с шимами фикстуры: иначе mount/umount/firstboot/reboot ушли бы на
	# хостовые команды (реальный mount в hotplug-контексте — недопустимо).
	PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" sh "$T/rc.common" "$INITD" "$1"
}

wireless_md5() { md5sum "$WIRELESS" 2>/dev/null | awk '{print $1}'; }
iface_opt() {	# $1 = секция, $2 = опция → значение из /etc/config/wireless через мок uci
	"$T/bin/uci" -q get "wireless.$1.$2" 2>/dev/null
}

usb_block_fixture
mmc_block_fixture
phy_fixture phy0 'aa:bb:cc:dd:ee:ff'

# ============================== WiFi-AP ====================================
step "W1 uevent ieee80211: точка доступа в сегменте управления"
wireless_stock_fixture
# Сценарий события: штатная секция ВКЛЮЧЕНА (disabled 0) — проверяем, что наш
# код обязан её погасить (иначе WiFi-клиент ушёл бы в клиентский сегмент lan).
assert_eq "$(iface_opt default_radio0 disabled)" "0" "фикстура: штатная секция включена (disabled 0)"
svc_reset
uevent_ap phy0
IFACE="radio0_pbap"
assert_eq "$(iface_opt "$IFACE" device)" "radio0" "наша секция привязана к секции радио radio0"
assert_eq "$(iface_opt "$IFACE" mode)" "ap" "режим точки доступа (ap)"
assert_eq "$(iface_opt "$IFACE" network)" "mgmt" "сеть mgmt (мост управления br-mgmt из S1)"
assert_eq "$(iface_opt "$IFACE" encryption)" "none" "шифрование none (открытая точка доступа)"
assert_eq "$(iface_opt "$IFACE" disabled)" "0" "точка доступа включена (disabled 0)"
assert_eq "$(iface_opt "$IFACE" ssid)" "PPPoEBridgeaabbccddeeff" "SSID = префикс + MAC адаптера без двоеточий"
assert_stream_hasnt "$(cat "$FB_LOG")" "firstboot" "сброс не запускался (журнал сброса пуст)"
assert_has "$AP_LOG" "точка доступа «PPPoEBridgeaabbccddeeff» включена" "в журнал: точка доступа включена"
assert_has "$WIFI_LOG" "wifi up radio0" "радио поднято (wifi up radio0)"

step "W2 секция радио переиспользована (второй секции на адаптер нет)"
assert_count "$WIRELESS" "config wifi-device" 1 "в конфиге ровно одна секция wifi-device"
assert_eq "$(iface_opt radio0 path)" "$AP_PATH" "опция path секции радио не изменена (привязка к USB-порту)"
assert_hasnt "$WIFI_LOG" "wifi config" "штатная детекция не вызывалась: секция радио уже была"

step "W3 штатная секция default_radio0 (сеть lan) погашена"
assert_eq "$(iface_opt default_radio0 disabled)" "1" "default_radio0 выключена (клиент не попадёт в клиентский сегмент)"
assert_eq "$(iface_opt default_radio0 network)" "lan" "чужую сеть секции не подменяем (только гасим)"

step "W3б штатная секция уже выключена: итог тот же, повтор — no-op"
M_ON="$(wireless_md5)"	# состояние после W1–W3: секция была включена, мы её погасили
wireless_stock_fixture 1
svc_reset
uevent_ap phy0
assert_eq "$(iface_opt default_radio0 disabled)" "1" "пред-выключенная секция осталась выключенной"
assert_eq "$(wireless_md5)" "$M_ON" "итоговый конфиг не зависит от исходного disabled (наша функция только гасит)"
M_OFF="$(wireless_md5)"
uevent_ap phy0
assert_eq "$(wireless_md5)" "$M_OFF" "повторный uevent при уже выгашенной секции конфиг не меняет"
assert_eq "$(iface_opt radio0_pbap network)" "mgmt" "наша точка доступа при этом на месте (сеть mgmt)"

step "W4 идемпотентность: повторный add и событие change"
M5="$(wireless_md5)"
uevent_ap phy0
assert_eq "$(wireless_md5)" "$M5" "повторный uevent add не изменил конфигурацию"
N_BEFORE="$(grep -c . "$WIFI_LOG" || true)"
uevent_ap phy0 change
assert_eq "$(wireless_md5)" "$M5" "событие change конфигурацию не меняет"
assert_eq "$(grep -c . "$WIFI_LOG" || true)" "$N_BEFORE" "событие change не трогает радио (нет вызовов wifi)"
assert_count "$WIRELESS" "config wifi-iface" 2 "секций wifi-iface по-прежнему две (радио + наша)"

step "W5 невалидный и нулевой MAC — конфигурация не меняется"
M5="$(wireless_md5)"
: >"$AP_LOG"
printf 'не mac\n' >"$PB_AP_PHY_DIR/phy0/macaddress"
uevent_ap phy0
assert_eq "$(wireless_md5)" "$M5" "MAC не разобран — файл конфигурации не тронут"
assert_has "$AP_LOG" "не разобран" "в журнал: причина (MAC не разобран)"
printf '00:00:00:00:00:00\n' >"$PB_AP_PHY_DIR/phy0/macaddress"
uevent_ap phy0
assert_eq "$(wireless_md5)" "$M5" "нулевой MAC — файл конфигурации не тронут"
printf 'AA:BB:CC:DD:EE:FF\n' >"$PB_AP_PHY_DIR/phy0/macaddress"
assert_eq "$(pb_ap_mac_hex "$(cat "$PB_AP_PHY_DIR/phy0/macaddress")")" "aabbccddeeff" "нормализация: верхний регистр → нижний, двоеточия убраны"
assert_eq "$(pb_ap_mac_hex 'aa:bb:cc:dd:ee:f')" "" "неполный MAC отбракован"
printf 'aa:bb:cc:dd:ee:ff\n' >"$PB_AP_PHY_DIR/phy0/macaddress"

step "W6 секции радио нет: штатная детекция, затем резервная секция"
rm -f "$WIRELESS"
svc_reset
uevent_ap phy0
assert_has "$WIFI_LOG" "wifi config" "при отсутствии секции вызвана штатная детекция (wifi config)"
assert_count "$WIRELESS" "config wifi-device" 1 "детекция создала одну секцию радио"
assert_eq "$(iface_opt radio0_pbap device)" "radio0" "наша точка доступа привязана к созданной секции радио"
# Штатная детекция отказала (нет /sbin/wifi / нет board.json) — резервный путь.
rm -f "$WIRELESS"
svc_reset
printf '            2412 MHz [1] (20.0 dBm)\n' >"$IW_INFO"
WIFI_CONFIG_MODE=off uevent_ap phy0
assert_count "$WIRELESS" "config wifi-device" 1 "резерв: создана одна секция wifi-device"
assert_eq "$(iface_opt pbap0 type)" "mac80211" "резервная секция: type mac80211"
assert_eq "$(iface_opt pbap0 path)" "$AP_PATH" "резервная секция: привязка по path (устойчива к перезагрузке)"
assert_eq "$(iface_opt pbap0 band)" "2g" "резервная секция: band по возможностям адаптера (2412 МГц)"
assert_eq "$(iface_opt pbap0 channel)" "auto" "резервная секция: channel auto (ACS)"
assert_eq "$(iface_opt pbap0_pbap device)" "pbap0" "точка доступа привязана к резервной секции"
assert_eq "$(iface_opt pbap0_pbap ssid)" "PPPoEBridgeaabbccddeeff" "SSID и в резервном пути по MAC адаптера"
assert_has "$WIFI_LOG" "wifi up pbap0" "резервная секция поднята (wifi up pbap0)"
# Идемпотентность резервного пути: повторный uevent не плодит секции.
M6="$(wireless_md5)"
WIFI_CONFIG_MODE=off uevent_ap phy0
assert_eq "$(wireless_md5)" "$M6" "повторный uevent на резервном пути конфигурацию не меняет"
assert_count "$WIRELESS" "config wifi-device" 1 "второй секции радио не появилось"
# iw не ответил (нет данных о диапазоне) — band не задаём вовсе: угадывать
# 5 ГГц для 2.4-ГГц адаптера хуже, чем оставить выбор hostapd.
rm -f "$WIRELESS"
svc_reset
: >"$IW_INFO"
WIFI_CONFIG_MODE=off uevent_ap phy0
assert_eq "$(iface_opt pbap0 band)" "" "iw без данных: band не задан (диапазон не угадываем)"
assert_eq "$(iface_opt pbap0 channel)" "auto" "при этом channel auto и привязка сохранены"
assert_eq "$(iface_opt pbap0_pbap ssid)" "PPPoEBridgeaabbccddeeff" "точка доступа настроена и в этом случае"
assert_has "$AP_LOG" "band не задаём" "в журнал: диапазон адаптера не определён"

step "W7 сквозной прогон hotplug-скрипта процессом (uevent ieee80211)"
wireless_stock_fixture
svc_reset
if uevent_ap_proc phy0 add; then ok "hotplug-скрипт отработал без ошибок (код 0)"; else no "hotplug-скрипт вернул ошибку"; fi
assert_eq "$(iface_opt radio0_pbap ssid)" "PPPoEBridgeaabbccddeeff" "точка доступа настроена настоящим скриптом"
assert_eq "$(iface_opt radio0_pbap network)" "mgmt" "и сеть mgmt — тоже"
assert_has "$WIFI_LOG" "wifi up radio0" "радио поднято настоящим скриптом"

step "W8 согласованность с S1: один мост, один пул, одна зона"
NET="$(iface_opt radio0_pbap network)"
assert_eq "$NET" "mgmt" "точка доступа в сети mgmt"
assert_has "$REPO/files/etc/config/network" "option name 'br-mgmt'" "сеть mgmt — мост br-mgmt (S1)"
assert_has "$REPO/files/etc/config/dhcp" "option interface 'mgmt'" "dnsmasq обслуживает интерфейс mgmt"
assert_has "$REPO/files/etc/config/dhcp" "option instance 'mgmt_dns'" "инстанс dnsmasq mgmt_dns (тот же пул для WiFi и USB-гаджета)"
assert_has "$REPO/files/etc/config/dhcp" "option start '2'" "пул начинается с 10.67.0.2"
assert_has "$REPO/files/etc/config/dhcp" "option limit '49'" "пул 10.67.0.2–10.67.0.50 (start 2 + limit 49)"
assert_has "$REPO/files/etc/config/firewall" "list network 'mgmt'" "зона firewall mgmt покрывает сеть mgmt"
assert_has "$REPO/files/etc/config/firewall" "option name 'mgmt-dhcp'" "в зоне mgmt разрешён DHCP (udp 67-68)"
assert_hasnt "$REPO/files/etc/config/firewall" "'wlan'" "отдельной зоны/сети wlan не заводим (WiFi в mgmt)"

# ================= карта S17: хотплаг WiFi — выдёргивание и вставка ========
# Настоящего hostapd в хостовом прогоне нет (wifi — мок), но проверяется вся
# последовательность уборки, которую делает OpenWrt на remove: wifi down
# радиосекции, выключение нашей AP-секции (иначе netifd поднимал бы AP на
# исчезнувшем адаптере), снятие реестра и остановка зомби hostapd по ТОЧНОМУ
# pid (в фикстуре — реальный процесс с cmdline hostapd, как на устройстве).

step "W9 (S17) адаптер выдернут: AP гаснет, секция выключается, зомби hostapd снят"
wireless_stock_fixture
svc_reset
uevent_ap phy0 add
assert_eq "$(iface_opt radio0_pbap disabled)" "0" "подготовка: точка доступа включена"
assert_eq "$(pb_ap_state_get phy0 AP_RADIO)" "radio0" "реестр для remove: phy0 → radio0"
fake_hostapd phy0
ZOMBIE_PID="$FAKE_HOSTAPD_PID"
if kill -0 "$ZOMBIE_PID" 2>/dev/null; then ok "фейковый hostapd запущен (pid $ZOMBIE_PID)"; else no "фейковый hostapd не запустился"; fi
: >"$AP_LOG"; : >"$WIFI_LOG"
# адаптер исчез: /sys/class/ieee80211/phy0 больше нет (как после выдёргивания)
rm -rf "$PB_AP_PHY_DIR/phy0"
if uevent_ap_proc phy0 remove; then ok "hotplug-скрипт remove отработал (код 0)"; else no "hotplug-скрипт remove вернул ошибку"; fi
assert_has "$WIFI_LOG" "wifi down radio0" "радио погашено (wifi down radio0)"
assert_eq "$(iface_opt radio0_pbap disabled)" "1" "наша AP-секция выключена (AP на исчезнувшем адаптере не поднимется)"
assert_has "$AP_LOG" "адаптер выдернут" "в журнал: адаптер выдернут, точка погашена"
assert_eq "$(pb_ap_state_get phy0 AP_RADIO)" "" "реестр для выдернутого phy снят"
if kill -0 "$ZOMBIE_PID" 2>/dev/null; then
	no "зомби hostapd остался жив (pid $ZOMBIE_PID)"
	kill -9 "$ZOMBIE_PID" 2>/dev/null
else ok "зомби hostapd остановлен по точному pid"; fi
assert_has "$AP_LOG" "остановлен (TERM)" "в журнал: hostapd остановлен (TERM)"
assert_eq "$(iface_opt default_radio0 disabled)" "1" "штатная секция по-прежнему выключена"

step "W10 (S17) повторная вставка: AP поднимается снова, дублей нет"
# Тот же адаптер и тот же USB-путь, но ядро выдало другое имя phy (phy0→phy1):
# секция радио привязана по path, поэтому должна переиспользоваться.
phy_fixture phy1 'aa:bb:cc:dd:ee:ff'
svc_reset
uevent_ap phy1 add
assert_eq "$(iface_opt radio0_pbap disabled)" "0" "наша AP-секция снова включена"
assert_eq "$(iface_opt radio0_pbap ssid)" "PPPoEBridgeaabbccddeeff" "SSID по MAC того же адаптера"
assert_has "$WIFI_LOG" "wifi up radio0" "радио поднято заново"
assert_count "$WIRELESS" "config wifi-device" 1 "секция радио та же (по path) — второй нет"
assert_eq "$(iface_opt radio0 path)" "$AP_PATH" "привязка по USB-пути сохранена"
assert_count "$WIRELESS" "config wifi-iface" 2 "секций wifi-iface ровно две (штатная + наша)"
assert_eq "$(pb_ap_state_get phy1 AP_RADIO)" "radio0" "реестр обновлён: phy1 → radio0"
# повторный add (дребезг uevent) конфигурацию не меняет
M10="$(wireless_md5)"
uevent_ap phy1 add
assert_eq "$(wireless_md5)" "$M10" "повторный add после вставки — no-op"

step "W11 (S17) remove без реестра: радиосекция находится по option phy"
# Так выглядит конфигурация резервного пути (привязка по phy) и ситуация
# «реестр потерян» (tmpfs очищен): связь события с секцией даёт option phy.
rm -rf "$PB_AP_STATE_DIR"
cat >"$WIRELESS" <<EOF
config wifi-device 'radio0'
	option type 'mac80211'
	option phy 'phy0'
	option band '2g'
	option channel 'auto'

config wifi-iface 'radio0_pbap'
	option device 'radio0'
	option mode 'ap'
	option network 'mgmt'
	option ssid 'PPPoEBridgeaabbccddeeff'
	option encryption 'none'
	option disabled '0'
EOF
phy_fixture phy0 'aa:bb:cc:dd:ee:ff'
svc_reset
: >"$AP_LOG"; : >"$WIFI_LOG"
rm -rf "$PB_AP_PHY_DIR/phy0"
uevent_ap phy0 remove
assert_has "$WIFI_LOG" "wifi down radio0" "remove без реестра: радио погашено"
assert_eq "$(iface_opt radio0_pbap disabled)" "1" "remove без реестра: секция выключена"
assert_has "$AP_LOG" "адаптер выдернут" "remove без реестра: уборка выполнена"

step "W12 (S17) remove незнакомого phy: ничего не гасим, wifi не зовём"
rm -rf "$PB_AP_STATE_DIR"
: >"$AP_LOG"; : >"$WIFI_LOG"
uevent_ap phy9 remove
assert_has "$AP_LOG" "гасить нечего" "в журнал: секции радио для этого phy нет"
assert_eq "$(grep -c . "$WIFI_LOG" 2>/dev/null || true)" "0" "wifi не вызывался (гасить нечего)"
assert_eq "$(iface_opt radio0_pbap disabled)" "1" "конфигурация не тронута"
if kill -0 "$ZOMBIE_PID" 2>/dev/null; then kill -9 "$ZOMBIE_PID" 2>/dev/null; fi

step "W12б (S17) remove опоздал: имя phy занято другим адаптером — AP нового не гасим"
phy_fixture phy0 'aa:bb:cc:dd:ee:ff'
wireless_stock_fixture
svc_reset
uevent_ap phy0 add
assert_eq "$(pb_ap_state_get phy0 AP_MAC)" "aa:bb:cc:dd:ee:ff" "реестр записан для старого адаптера"
: >"$AP_LOG"; : >"$WIFI_LOG"
# на этом же phy уже другой адаптер (другой MAC), а событие remove — старое
printf '11:22:33:44:55:66\n' >"$PB_AP_PHY_DIR/phy0/macaddress"
uevent_ap phy0 remove
assert_has "$AP_LOG" "занято другим адаптером" "в журнал: имя phy переиспользовано другим адаптером"
assert_eq "$(grep -c . "$WIFI_LOG" 2>/dev/null || true)" "0" "радио живого адаптера не гасилось"
assert_eq "$(iface_opt radio0_pbap disabled)" "0" "наша AP-секция осталась включённой"
# вернуть MAC фикстуры для следующих блоков
printf 'aa:bb:cc:dd:ee:ff\n' >"$PB_AP_PHY_DIR/phy0/macaddress"

# фикстура sysfs для следующего блока (S1б запускает add для phy0)
phy_fixture phy0 'aa:bb:cc:dd:ee:ff'

# ============================ Сброс флешкой =================================
step "R1 + R4 uevent block с файлом FACTORY_RESET: сброс и перезагрузка"
wireless_stock_fixture
svc_reset
media_fixture sda1 1
uevent_block sda1
assert_has "$MOUNT_LOG" "-o ro" "носитель смонтирован только для чтения (-o ro)"
assert_has "$MOUNT_LOG" "mount -o ro $T/dev/sda1" "смонтирован именно узел носителя"
assert_has "$FB_LOG" "firstboot -y" "вызван firstboot -y"
assert_has "$RB_LOG" "reboot" "вызвана перезагрузка"
assert_eq "$(sed -n '1,3p' "$SEQ_LOG" | tr '\n' ' ')" "mount firstboot reboot " "порядок: mount → firstboot → reboot"
assert_has "$RESET_LOG" "найден FACTORY_RESET в корне носителя" "в журнал: найден файл-триггер"
if [ -f "$PB_RESET_MARK" ]; then ok "маркер «сброс запущен» создан ($PB_RESET_MARK)"; else no "маркера сброса нет"; fi
if [ -f "$T/media/sda1/FACTORY_RESET" ]; then ok "носитель не изменён: файл FACTORY_RESET на месте"; else no "файл FACTORY_RESET на носителе исчез"; fi

step "R4 повторное событие (второй носитель с файлом) — второго сброса нет"
media_fixture sdb 1
uevent_block sdb
assert_count "$FB_LOG" "firstboot" 1 "firstboot вызван ровно один раз (маркер)"
assert_has "$RESET_LOG" "сброс уже запущен" "в журнал: повтор отсечён маркером"
assert_count "$RB_LOG" "reboot" 1 "перезагрузка запрошена один раз"

step "R2 без файла FACTORY_RESET — ничего не делаем"
svc_reset
media_fixture sda1 0
media_fixture sdb 0
uevent_block sdb
assert_has "$MOUNT_LOG" "mount -o ro" "носитель всё равно проверяется монтированием ro"
assert_has "$MOUNT_LOG" "umount $T/mnt/sdb" "после проверки носитель размонтирован"
assert_count "$FB_LOG" "firstboot" 0 "firstboot не вызывался"
assert_count "$RB_LOG" "reboot" 0 "перезагрузки нет"
if [ -f "$PB_RESET_MARK" ]; then no "маркер не должен появляться без сброса"; else ok "маркер сброса не создан"; fi
assert_has "$RESET_LOG" "файла FACTORY_RESET в корне нет" "в журнал: файла нет"
unset ua

step "R2б носитель уже смонтирован штатно (fstab): своего mount нет, сброс по чужой точке"
svc_reset
media_fixture sda1 1
foreign_mount_fixture sda1 1
assert_eq "$(pb_reset_mount_point "$T/dev/sda1")" "$T/foreign/sda1" "точка монтирования найдена по таблице смонтированного"
uevent_block sda1
assert_has "$RESET_LOG" "уже смонтирован в $T/foreign/sda1" "в журнал: носитель смонтирован вне нас — переиспользуем точку"
assert_count "$MOUNT_LOG" "mount -o ro" 0 "своего монтирования нет (второй mount того же суперблока — EBUSY)"
assert_count "$FB_LOG" "firstboot" 1 "сброс запущен по файлу в существующей точке"
assert_count "$RB_LOG" "reboot" 1 "перезагрузка запрошена"
assert_count "$MOUNT_LOG" "umount" 0 "чужую точку монтирования не размонтируем (не наша зона)"

step "R2в носитель уже смонтирован, файла нет: ничего не делаем, чужую точку не трогаем"
svc_reset
media_fixture sda1 0
foreign_mount_fixture sda1 0
uevent_block sda1
assert_count "$FB_LOG" "firstboot" 0 "сброса нет"
assert_has "$RESET_LOG" "файла FACTORY_RESET в корне нет" "в журнал: файла нет"
assert_count "$MOUNT_LOG" "mount" 0 "ни монтирования, ни размонтирования: носитель не наш"

step "R3 не-USB раздел (mmcblk0p1) с файлом — не трогаем"
svc_reset
media_fixture mmcblk0p1 1
uevent_block mmcblk0p1
assert_count "$MOUNT_LOG" "mount" 0 "не-USB носитель даже не монтируется"
assert_count "$FB_LOG" "firstboot" 0 "сброс не запускается"
assert_has "$RESET_LOG" "не USB-носитель" "в журнал: причина (не USB)"
if [ -f "$T/media/mmcblk0p1/FACTORY_RESET" ]; then ok "файл на внутреннем разделе не тронут"; else no "файл внутреннего раздела пропал"; fi

step "R5 скан при загрузке и сухой отчёт status"
svc_reset
media_fixture sda1 0
media_fixture sdb 1
# init.d factoryreset-usb start → pb_reset_scan (страховка от гонки энумерации)
pb_reset_scan
assert_count "$FB_LOG" "firstboot" 1 "скан при загрузке нашёл носитель и запустил сброс"
assert_count "$RB_LOG" "reboot" 1 "и перезагрузку — тоже"
# status: тот же скан, но без сброса
svc_reset
media_fixture sda1 0
media_fixture sdb 1
REPORT="$(pb_reset_report)"
assert_stream_has "$REPORT" "sdb: найден FACTORY_RESET" "status: файл-триггер найден"
assert_stream_has "$REPORT" "sda1: файла FACTORY_RESET в корне нет" "status: раздел без файла показан"
assert_count "$FB_LOG" "firstboot" 0 "status ничего не сбрасывает"
if [ -f "$PB_RESET_MARK" ]; then no "status не должен ставить маркер"; else ok "status не ставит маркер"; fi
assert_has "$MOUNT_LOG" "umount" "status размонтирует носитель после проверки"

step "R5 список кандидатов: разделы USB и носители без таблицы разделов"
CAND="$(pb_reset_candidates | tr '\n' ' ')"
assert_eq "$CAND" "sda1 sdb " "кандидаты: sda1 (раздел) и sdb (без разделов); sda — нет; mmcblk0p1 — не USB"

step "R5б init.d (настоящий файл через шим rc.common): start сбрасывает, status — нет"
svc_reset
media_fixture sda1 0
media_fixture sdb 1
run_initd start
assert_count "$FB_LOG" "firstboot" 1 "init.d start (скан при загрузке) нашёл носитель и запустил сброс"
assert_count "$RB_LOG" "reboot" 1 "init.d start запросил перезагрузку"
svc_reset
media_fixture sda1 0
media_fixture sdb 1
OUT="$(run_initd status)"
assert_stream_has "$OUT" "sdb: найден FACTORY_RESET" "init.d status: файл-триггер найден"
assert_stream_has "$OUT" "сброс не запускался" "init.d status: состояние маркера показано"
assert_count "$FB_LOG" "firstboot" 0 "init.d status: сброса нет"

step "R6 сквозной прогон hotplug-скрипта block процессом"
svc_reset
media_fixture sda1 1
if uevent_block_proc sda1 add; then ok "hotplug-скрипт block отработал без ошибок (код 0)"; else no "hotplug-скрипт block вернул ошибку"; fi
assert_count "$FB_LOG" "firstboot" 1 "настоящий скрипт запустил сброс"
assert_count "$RB_LOG" "reboot" 1 "настоящий скрипт запросил перезагрузку"
assert_has "$MOUNT_LOG" "-o ro" "монтаж только для чтения"

step "R7 ошибка firstboot: перезагрузки нет, маркер снят"
svc_reset
media_fixture sdb 1
FIRSTBOOT_RC=1 uevent_block sdb
assert_count "$FB_LOG" "firstboot" 1 "firstboot вызван"
assert_count "$RB_LOG" "reboot" 0 "перезагрузки при ошибке firstboot нет"
if [ -f "$PB_RESET_MARK" ]; then no "маркер должен быть снят после ошибки"; else ok "маркер снят (повтор возможен)"; fi
assert_has "$RESET_LOG" "firstboot завершился с ошибкой" "в журнал: ошибка firstboot"
# и повтор возможен: следующая вставка снова пробует сбросить
uevent_block sdb
assert_count "$FB_LOG" "firstboot" 2 "после снятия маркера повторная вставка снова запускает сброс"

step "Связка init.d/hotplug со скриптами и библиотеками (статически)"
assert_has "$HP_AP" ". \"\$PB_LIB_DIR/wifi-ap.sh\"" "hotplug ieee80211 подключает библиотеку AP"
assert_has "$HP_AP" "pb_ap_handle_event" "точка входа AP вызывается"
assert_has "$HP_BLOCK" ". \"\$PB_LIB_DIR/factory-reset.sh\"" "hotplug block подключает библиотеку сброса"
assert_has "$HP_BLOCK" "pb_reset_handle_event" "точка входа сброса вызывается"
assert_has "$INITD" "START=99" "init.d factoryreset-usb стартует последним (S99)"
assert_has "$INITD" "pb_reset_scan" "start при загрузке вызывает скан носителей"
assert_has "$INITD" "pb_reset_report" "status вызывает сухой отчёт"

# =============================== синтаксис ==================================
step "S1 синтаксис: sh -n, busybox ash -n, shellcheck"
SYNTAX_OK=1
for f in "$LIB_AP" "$LIB_RESET" "$HP_AP" "$HP_BLOCK" "$INITD"; do
	if ! sh -n "$f" 2>/dev/null; then
		no "sh -n $f"
		SYNTAX_OK=0
	fi
	if command -v busybox >/dev/null 2>&1 && ! busybox ash -n "$f" 2>/dev/null; then
		no "busybox ash -n $f"
		SYNTAX_OK=0
	fi
done
[ "$SYNTAX_OK" = 1 ] && ok "sh -n и busybox ash -n: все скрипты S4 разбираются"
if command -v shellcheck >/dev/null 2>&1; then
	SC_OUT="$(shellcheck -x -S warning "$LIB_AP" "$LIB_RESET" "$HP_AP" "$HP_BLOCK" "$INITD" 2>&1)"
	if [ -z "$SC_OUT" ]; then ok "shellcheck -S warning: замечаний нет"; else
		no "shellcheck: есть замечания"
		printf '%s\n' "$SC_OUT" | head -20 | sed 's/^/       | /'
	fi
else
	printf '       shellcheck не установлен — проверка пропущена\n'
fi

step "S1б целевая оболочка: те же скрипты исполняются busybox ash"
if command -v busybox >/dev/null 2>&1; then
	printf '       busybox: %s (в образе — busybox 1.37.0)\n' "$(busybox 2>&1 | head -1)"
	wireless_stock_fixture
	svc_reset
	if (PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" ACTION=add DEVICENAME=phy0 \
		DEVPATH="/devices/$AP_PATH/ieee80211/phy0" busybox ash "$HP_AP") >/dev/null 2>&1; then
		ok "hotplug ieee80211 под busybox ash отработал (код 0)"
	else
		no "hotplug ieee80211 под busybox ash завершился ошибкой"
	fi
	assert_eq "$(iface_opt radio0_pbap ssid)" "PPPoEBridgeaabbccddeeff" "точка доступа настроена тем же кодом под ash"
	assert_has "$WIFI_LOG" "wifi up radio0" "радио поднято под ash"
	svc_reset
	media_fixture sda1 1
	media_fixture sdb 0
	if (PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" ACTION=add DEVNAME=sda1 DEVICENAME=sda1 \
		DEVPATH="/devices/block/sda1" busybox ash "$HP_BLOCK") >/dev/null 2>&1; then
		ok "hotplug block под busybox ash отработал (код 0)"
	else
		no "hotplug block под busybox ash завершился ошибкой"
	fi
	assert_count "$FB_LOG" "firstboot" 1 "сброс запущен тем же кодом под ash"
	assert_count "$RB_LOG" "reboot" 1 "перезагрузка запрошена под ash"
	svc_reset
	media_fixture sda1 0
	media_fixture sdb 1
	if (PATH="$T/bin:$PATH" PB_LIB_DIR="$PB_LIB_DIR" busybox ash "$T/rc.common" "$INITD" status) >/dev/null 2>&1; then
		ok "init.d status под busybox ash отработал (код 0)"
	else
		no "init.d status под ash завершился ошибкой"
	fi
else
	printf '       busybox не установлен — проверка пропущена\n'
fi

# ============================== итог ========================================
printf '\nИТОГ: проверок %d, провалов %d (каталог прогона %s)\n' "$((PASS + FAIL))" "$FAIL" "$T"
[ "$FAIL" = 0 ] || exit 1
exit 0
