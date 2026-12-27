#!/bin/sh
# shellcheck shell=busybox  # целевая оболочка — busybox ash (OpenWrt)
# /usr/lib/pppoe-bridge/factory-reset.sh — сброс на дефолт USB-флешкой (карта S4).
#
# Назначение: восстановление устройства без консоли. Носитель (USB-флешка) с
# файлом FACTORY_RESET в корне → сброс overlay к дефолту первого запуска
# (`firstboot -y`) и перезагрузка. Файл в корне — единственный триггер:
#   * носитель обязан быть USB (внутренние mmc/SD-разделы сброс не запускают);
#   * носитель монтируется ТОЛЬКО для чтения (-o ro) и в него никогда не
#     пишут: ни файл-триггер не переименовывается, ни что-либо ещё. Отсюда
#     требование к оператору — ВЫНУТЬ флешку после сброса: пока файл
#     FACTORY_RESET лежит в корне воткнутого носителя, устройство сбрасывается
#     при каждой загрузке (после перезагрузки overlay снова дефолтный, а файл
#     на носителе остался). Это задокументировано в docs/wifi-reset.md;
#   * без файла — не делается ничего: монтирование ro, проверка, размонтирование;
#   * если носитель УЖЕ смонтирован (включённая запись /etc/config/fstab
#     монтируется штатным 10-mount раньше нашего 99-factory-reset), своего
#     монтирования не делаем: второй mount того же суперблока дал бы EBUSY
#     (конфликт ro/rw), и сброс молча не сработал бы. Файл-триггер читается в
#     существующей точке монтирования, чужая точка не снимается;
#   * если `firstboot` завершился ошибкой, перезагрузка не выполняется —
#     иначе устройство уйдёт в ребут без сброса;
#   * «сброс уже запущен» помечается маркером в /tmp (tmpfs): несколько
#     разделов одного носителя или повторное событие не запускают сброс дважды.
#
# Точки входа:
#   /etc/hotplug.d/block/99-factory-reset — воткнули носитель (ACTION=add);
#   /etc/init.d/factoryreset-usb (START=99) — страховка от гонки энумерации при
#   загрузке (холодный повтор uevent может прийти раньше, чем появятся /dev-узлы);
#   `factoryreset-usb status` — ручная проверка: что видно, не сбрасывая.
#
# Все внешние команды — через обёртки pb_reset_run_*: логика целиком
# прогоняется на хосте с моками (tests/wifi-reset-test.sh), без железа.

PATH="${PATH:-/usr/sbin:/usr/bin:/sbin:/bin}"
export PATH

# --- параметры и пути (в тестах переопределяются) ---------------------------#
: "${PB_RESET_TRIGGER:=FACTORY_RESET}"            # имя файла-триггера в корне
: "${PB_RESET_MNT:=/tmp/factoryreset-usb}"        # каталог точек монтирования
: "${PB_RESET_MARK:=/tmp/.factoryreset-usb.done}" # маркер «сброс запущен»
: "${PB_RESET_SYS_BLOCK:=/sys/class/block}"       # блочные устройства ядра
: "${PB_RESET_DEV_DIR:=/dev}"                     # узел устройства
: "${PB_RESET_MOUNTS:=/proc/mounts}"              # таблица смонтированного
: "${PB_RESET_FIRSTBOOT_CMD:=/sbin/firstboot}"    # сброс overlay (firstboot -y)
: "${PB_RESET_LOG_FILE:=}"                        # файл журнала (на устройстве — syslog)

# --- журнал ----------------------------------------------------------------#
# В тестах (PB_RESET_LOG_FILE задан) пишем только в файл, чтобы не сорить в
# системный журнал хоста. На устройстве файла нет — сообщения уходят в syslog.
pb_reset_log() {
	if [ -n "$PB_RESET_LOG_FILE" ]; then
		printf '%s factoryreset-usb: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$PB_RESET_LOG_FILE"
		return 0
	fi
	if command -v logger >/dev/null 2>&1; then
		logger -t pppoe-bridge -p daemon.notice "factoryreset-usb: $*" 2>/dev/null || true
	else
		printf 'factoryreset-usb: %s\n' "$*" >&2
	fi
	return 0
}

# --- обёртки внешних команд (точки подмены в тестах) -----------------------#
pb_reset_run_mount() { mount "$@"; }
pb_reset_run_umount() { umount "$@"; }
pb_reset_run_mkdir() { mkdir -p "$1"; }
pb_reset_run_reboot() { reboot; }
# Именно `firstboot -y` (без -y firstboot спрашивает подтверждение, а stdin
# у hotplug-скрипта — /dev/null): сброс overlay и возврат к squashfs-дефолту.
pb_reset_run_firstboot() { "$PB_RESET_FIRSTBOOT_CMD" -y; }

# --- распознавание носителя ------------------------------------------------#
pb_reset_dev_path() {	# $1 = имя блочного устройства → путь узла
	printf '%s/%s' "$PB_RESET_DEV_DIR" "$1"
}

# USB-носитель? Идём вверх по sysfs-пути устройства в поисках узла USB-устройства
# (каталог с idVendor). Так проверка не зависит от имён шин (usb1/usb2 и т.п.)
# и от того, на каком контроллере висит порт.
pb_reset_is_usb() {
	local dev="$1" d p
	[ -n "$dev" ] || return 1
	p="$(readlink -f "$PB_RESET_SYS_BLOCK/$dev" 2>/dev/null)"
	[ -n "$p" ] || return 1
	d="$p"
	while [ -n "$d" ] && [ "$d" != "/" ]; do
		[ -e "$d/idVendor" ] && return 0
		case "$d" in
			*/usb[0-9]*) return 0 ;;
		esac
		d="${d%/*}"
	done
	return 1
}

# Точка монтирования устройства по таблице смонтированного ($PB_RESET_MOUNTS —
# на устройстве это /proc/mounts): печатает её, если носитель уже смонтирован
# кем-то другим (штатный fstab-автомонт или ручной mount оператора).
pb_reset_mount_point() {	# $1 = узел устройства (…/sda1)
	local dev="$1" name="${1##*/}" src tgt _tail
	[ -r "$PB_RESET_MOUNTS" ] || return 1
	while read -r src tgt _tail; do
		# Источник в таблице — узел устройства, но допускаем и другой путь к
		# тому же узлу (например /dev/disk/by-uuid/…): сверяем и basename.
		[ "$src" = "$dev" ] || [ "${src##*/}" = "$name" ] || continue
		[ -n "$tgt" ] || continue
		printf '%s' "$tgt"
		return 0
	done <"$PB_RESET_MOUNTS"
	return 1
}

# --- проверка одного устройства ---------------------------------------------#
# Коды возврата: 0 — файл-триггер найден; 1 — файла нет; 2 — устройство не
# подходит/не смонтировалось (сброса не будет).
pb_reset_probe() {	# $1 = имя устройства, $2 = 1 — только проверка (dry), без сброса
	local dev="$1" dry="${2:-0}" devpath mnt mounted own=0
	devpath="$(pb_reset_dev_path "$dev")"
	mnt="$PB_RESET_MNT/$dev"

	if [ ! -e "$devpath" ]; then
		pb_reset_log "$dev: нет блочного устройства $devpath — пропуск"
		return 2
	fi
	if ! pb_reset_is_usb "$dev"; then
		pb_reset_log "$dev: не USB-носитель — пропуск"
		return 2
	fi

	# Носитель может быть уже смонтирован кем-то другим: включённая запись
	# /etc/config/fstab монтируется штатным 10-mount раньше нашего
	# 99-factory-reset. Второй mount того же суперблока дал бы EBUSY (конфликт
	# ro/rw) и сброс молча не сработал бы. В этом случае только ЧИТАЕМ файл в
	# существующей точке: своего монтирования нет, чужую точку не снимаем.
	mounted="$(pb_reset_mount_point "$devpath")" || mounted=""
	case "$mounted" in
		"")
			pb_reset_run_mkdir "$mnt" || {
				pb_reset_log "$dev: не создать точку монтирования $mnt — пропуск"
				return 2
			}
			# Только для чтения: сброс не должен менять носитель (см. шапку файла).
			if ! pb_reset_run_mount -o ro "$devpath" "$mnt"; then
				pb_reset_log "$dev: не смонтировать только для чтения (-o ro) — пропуск"
				return 2
			fi
			own=1
			;;
		"$PB_RESET_MNT"/*)
			# Наша точка монтирования (прошлая проверка в этой же загрузке)
			# — не монтируем второй раз.
			mnt="$mounted"
			own=1
			pb_reset_log "$dev: уже смонтирован в $mnt — переиспользую"
			;;
		*)
			# Чужая точка монтирования (штатный fstab, ручной mount) — не наша
			# зона: ничего не монтируем и не размонтируем.
			mnt="$mounted"
			pb_reset_log "$dev: уже смонтирован в $mnt (вне нас) — читаю файл-триггер там, носитель не трогаю"
			;;
	esac

	if [ -f "$mnt/$PB_RESET_TRIGGER" ]; then
		pb_reset_log "$dev: найден $PB_RESET_TRIGGER в корне носителя ($mnt)"
		[ "$dry" = 1 ] && [ "$own" = 1 ] && pb_reset_run_umount "$mnt" 2>/dev/null
		return 0
	fi

	pb_reset_log "$dev: файла $PB_RESET_TRIGGER в корне нет — устройство не трогаем"
	[ "$own" = 1 ] && pb_reset_run_umount "$mnt" 2>/dev/null
	return 1
}

# Маркер «сброс запущен». Пишем в подоболочке: `:` — special builtin, и ошибка
# перенаправления (например, /tmp переполнен) иначе убьёт вызывающий скрипт
# до запуска firstboot.
pb_reset_mark() {
	(: 2>/dev/null >>"$PB_RESET_MARK")
}

# --- собственно сброс ------------------------------------------------------#
pb_reset_apply() {	# $1 = устройство с подтверждённым файлом-триггером
	pb_reset_log "$1: запускаю сброс к заводским настройкам (firstboot -y) и перезагрузку"
	pb_reset_mark || pb_reset_log "$1: маркер $PB_RESET_MARK не записан"
	if ! pb_reset_run_firstboot; then
		pb_reset_log "$1: firstboot завершился с ошибкой — перезагрузка не выполняется, маркер снят"
		rm -f "$PB_RESET_MARK"
		return 1
	fi
	pb_reset_run_reboot || pb_reset_log "$1: команда reboot вернула ошибку"
	return 0
}

# --- обработка устройства и скан --------------------------------------------#
pb_reset_device() {	# $1 = устройство, $2 = 1 — только проверка
	local dev="$1" dry="${2:-0}" rc
	if [ -z "$dev" ]; then
		pb_reset_log "имя устройства не передано (DEVNAME события block) — пропуск"
		return 2
	fi
	if [ "$dry" != 1 ] && [ -f "$PB_RESET_MARK" ]; then
		pb_reset_log "$dev: сброс уже запущен (маркер $PB_RESET_MARK) — пропуск"
		return 0
	fi
	pb_reset_probe "$dev" "$dry"
	rc=$?
	[ "$rc" = 0 ] || return "$rc"
	[ "$dry" = 1 ] && return 0
	pb_reset_apply "$dev"
}

# Кандидаты: разделы USB-носителей и USB-носители целиком (таблица разделов
# не обязательна — у «superfloppy» с FAT её нет).
pb_reset_candidates() {
	local d entry has_part
	for d in "$PB_RESET_SYS_BLOCK"/*; do
		[ -d "$d" ] || continue
		d="${d##*/}"
		pb_reset_is_usb "$d" || continue
		if [ -e "$PB_RESET_SYS_BLOCK/$d/partition" ]; then
			printf '%s\n' "$d"
			continue
		fi
		has_part=""
		for entry in "$PB_RESET_SYS_BLOCK/$d"/*; do
			[ "$entry" = "$PB_RESET_SYS_BLOCK/$d/*" ] && break
			case "${entry##*/}" in
				"$d"*) has_part=1 ;;
			esac
		done
		[ -n "$has_part" ] || printf '%s\n' "$d"
	done
	return 0
}

# Скан всех кандидатов. $1 = 1 — только проверка (без сброса).
# Возврат: 0 — найден носитель с файлом-триггером, 1 — не найден.
pb_reset_scan() {
	local dry="${1:-0}" dev rc=1
	for dev in $(pb_reset_candidates); do
		pb_reset_device "$dev" "$dry"
		if [ "$?" = 0 ]; then
			rc=0
			[ "$dry" = 1 ] || break	# сброс запущен — дальше сканировать нечего
		fi
	done
	return "$rc"
}

# Ручная проверка (`factoryreset-usb status`): что видно, не сбрасывая.
pb_reset_report() {
	local dev rc found=0
	if [ -f "$PB_RESET_MARK" ]; then
		printf 'сброс уже запускался (маркер %s)\n' "$PB_RESET_MARK"
	else
		printf 'сброс не запускался (маркера %s нет)\n' "$PB_RESET_MARK"
	fi
	for dev in $(pb_reset_candidates); do
		found=$((found + 1))
		pb_reset_probe "$dev" 1
		rc=$?
		case "$rc" in
			0) printf '  %s: найден %s — при вставке или загрузке устройство сбросится в дефолт\n' "$dev" "$PB_RESET_TRIGGER" ;;
			1) printf '  %s: файла %s в корне нет — сброса не будет\n' "$dev" "$PB_RESET_TRIGGER" ;;
			*) printf '  %s: проверить не удалось (см. журнал)\n' "$dev" ;;
		esac
	done
	[ "$found" -gt 0 ] || printf '  USB-носителей не найдено\n'
	return 0
}

# Точка входа hotplug-скрипта: интересно только появление носителя.
# DEVNAME — имя блочного устройства от ядра (sda1); DEVICENAME — basename(DEVPATH),
# который добавляет /sbin/hotplug-call (на случай события без DEVNAME).
pb_reset_handle_event() {
	case "${ACTION:-}" in
		add) pb_reset_device "${DEVNAME:-${DEVICENAME:-}}" ;;
		*) return 0 ;;
	esac
}
