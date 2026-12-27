#!/bin/sh
# shellcheck shell=busybox  # целевая оболочка — busybox ash (OpenWrt)
# /usr/lib/pppoe-bridge/wifi-ap.sh — автоподъём WiFi-AP mgmt-сегмента (карта S4).
#
# Назначение: воткнутый в порт USB-A WiFi-адаптер поднимает открытую точку
# доступа управления без вмешательства оператора. Цепочка событий:
#   uevent ieee80211 (ACTION=add, phy)→ /etc/hotplug.d/ieee80211/99-pppoe-bridge-ap
#   → pb_ap_apply: секция wifi-device (привязка к адаптеру) + секция wifi-iface
#   (AP, SSID «PPPoEBridge<MAC адаптера без двоеточий>», шифрование none, сеть
#   mgmt) → `wifi up <радио>`.
#
# Почему так:
#   * клиент точки доступа попадает в тот же мост br-mgmt, что и USB-гаджет:
#     единый dnsmasq-инстанс mgmt (/etc/config/dhcp) — пул 10.67.0.2–10.67.0.50,
#     шлюз/DNS/LuCI 10.67.0.1. Отдельный пул не нужен, пересечений с клиентским
#     сегментом (br-lan, карта S2) нет;
#   * зона firewall mgmt уже покрывает сеть mgmt (/etc/config/firewall): вход
#     только 22/80/443/DHCP, forward REJECT — WiFi-клиент не маршрутизируется
#     наружу. WiFi здесь — второй вход в управление, а не рабочий сегмент;
#   * SSID содержит MAC именно этого адаптера: при двух адаптерах (или замене)
#     точки различимы, а оператор видит, какой адаптер поднялся;
#   * конфигурация идемпотентна: секции ключуются по адаптеру (path/phy/macaddr),
#     повторный uevent (или повторный запуск скрипта) не плодит дубликаты и не
#     меняет файл.
#
# Как скрипт находит «своё» радио (так же, как штатные wifi-scripts): секция
# wifi-device привязывается к адаптеру одной из опций path (стабильна — путь
# USB-порта, переживает извлечение/вставку), phy (имя phy из /etc/board.json)
# или macaddr. Скрипт ищет готовую секцию по этим признакам; если её нет —
# вызывает штатную детекцию `/sbin/wifi config` (она создаёт radioN с band/
# channel/htmode по данным nl80211); если и это не сработало — заводит
# минимальную свою секцию (path/phy + band по возможностям адаптера + channel
# auto). Вторая секция на тот же адаптер не создаётся никогда: иначе netifd
# поднял бы hostapd дважды на одном phy.
#
# Штатная секция default_radioN (её же генерирует `wifi config`) гасится: она
# смотрит в сеть lan — клиентский сегмент с публичными IP (карта S2), куда
# WiFi-клиенту хода быть не должно. Секции с другими именами, заведённые
# оператором, не трогаем.
#
# Все внешние команды вызываются через обёртки pb_ap_run_* — логика целиком
# прогоняется на хосте с моками (tests/wifi-reset-test.sh), без железа.

PATH="${PATH:-/usr/sbin:/usr/bin:/sbin:/bin}"
export PATH

# --- параметры и пути (в тестах переопределяются) ---------------------------#
: "${PB_AP_CONFIG:=/etc/config/wireless}"     # UCI-конфиг радио (генерируется)
: "${PB_AP_PHY_DIR:=/sys/class/ieee80211}"    # каталог phy-устройств ядра
: "${PB_AP_DEVICES_ROOT:=/sys/devices}"       # корень sysfs-путей устройств
: "${PB_AP_WIFI_BIN:=/sbin/wifi}"             # управление радио (wifi config/up)
: "${PB_AP_IW_BIN:=iw}"                       # nl80211-утилита (возможности адаптера)
: "${PB_AP_LOG_FILE:=}"                       # файл журнала (на устройстве — syslog)
: "${PB_AP_SSID_PREFIX:=PPPoEBridge}"         # SSID = префикс + MAC без двоеточий
: "${PB_AP_NETWORK:=mgmt}"                    # сеть netifd (br-mgmt из S1)
: "${PB_AP_SECTION_SUFFIX:=pbap}"             # имя нашей секции: <радио>_pbap
: "${PB_AP_RETRIES:=5}"                       # попыток чтения MAC после uevent
: "${PB_AP_RETRY_SLEEP:=1}"                   # пауза между попытками, сек
: "${PB_AP_DISABLE_DEFAULT_IFACE:=1}"         # гасить штатную default_radioN
# Состояние движка WiFi-AP (карта S17): реестр «phy → секция радио» нужен
# событию remove — после выдёргивания адаптера /sys/class/ieee80211/<phy> уже
# нет, и связать phy из события с секцией /etc/config/wireless иначе нечем.
: "${PB_AP_STATE_DIR:=/tmp/pppoe-bridge}"
: "${PB_AP_PROC_DIR:=/proc}"                  # поиск зомби hostapd (по cmdline)
# hostapd OpenWrt пишет конфигурацию радиосекции в <префикс>-<phy>.conf; по
# этому пути и находим ЕГО процессы (никаких kill по подстроке cmdline —
# инцидент 27.09.2026: массовый kill по шаблону убил боевой сервис).
: "${PB_AP_HOSTAPD_CONF_PFX:=/var/run/hostapd}"
: "${PB_AP_HOSTAPD_GRACE:=2}"                 # ждать самостоятельного выхода, с
: "${PB_AP_HOSTAPD_KILL_GRACE:=2}"            # ждать после TERM до KILL, с
PB_AP_RADIO_PREFIX=pbap                       # имя своей секции wifi-device (резерв)

# --- журнал ----------------------------------------------------------------#
# В тестах (PB_AP_LOG_FILE задан) пишем только в файл: иначе `logger` соррил бы
# в системный журнал хоста. На устройстве файла нет — сообщения уходят в syslog.
pb_ap_log() {
	if [ -n "$PB_AP_LOG_FILE" ]; then
		printf '%s wifi-ap: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$PB_AP_LOG_FILE"
		return 0
	fi
	if command -v logger >/dev/null 2>&1; then
		logger -t pppoe-bridge -p daemon.notice "wifi-ap: $*" 2>/dev/null || true
	else
		printf 'wifi-ap: %s\n' "$*" >&2
	fi
	return 0
}

# --- обёртки внешних команд (точки подмены в тестах) -----------------------#
pb_ap_run_uci() { uci "$@"; }
pb_ap_run_wifi() { "$PB_AP_WIFI_BIN" "$@"; }
pb_ap_run_iw() { "$PB_AP_IW_BIN" "$@"; }

# --- MAC адаптера ----------------------------------------------------------#
pb_ap_valid_mac() {
	printf '%s' "$1" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
}

# MAC в hex без разделителей (для SSID). Принимает любой регистр;
# невалидный или нулевой MAC — ошибка (SSID из нулей оператору ничего не даёт).
pb_ap_mac_hex() {
	local mac
	mac="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
	case "$mac" in
		'' | 00:00:00:00:00:00) return 1 ;;
	esac
	pb_ap_valid_mac "$mac" || return 1
	printf '%s' "$mac" | tr -d ':'
}

# --- событие hotplug -------------------------------------------------------#
# phy из окружения procd: hotplug-call экспортирует DEVICENAME = basename(DEVPATH),
# в событии ieee80211 это имя phy (phy0, phy1, …).
pb_ap_event_phy() {
	if [ -n "${DEVICENAME:-}" ]; then
		printf '%s' "${DEVICENAME##*/}"
		return 0
	fi
	case "${DEVPATH:-}" in
		'') return 1 ;;
	esac
	printf '%s' "${DEVPATH##*/}"
}

# MAC адаптера из sysfs. После uevent атрибут может появиться не сразу
# (драйвер регистрирует phy и лишь затем проставляет адрес) — поэтому
# ограниченный повтор, а не один чтение.
pb_ap_phy_mac() {
	local phy="$1" i=0 mac
	while :; do
		if [ -r "$PB_AP_PHY_DIR/$phy/macaddress" ]; then
			mac="$(cat "$PB_AP_PHY_DIR/$phy/macaddress" 2>/dev/null)"
			[ -n "$mac" ] && {
				printf '%s' "$mac"
				return 0
			}
		fi
		[ "$i" -ge "$PB_AP_RETRIES" ] && return 1
		i=$((i + 1))
		sleep "$PB_AP_RETRY_SLEEP"
	done
}

# sysfs-путь адаптера в том же виде, в каком его пишет штатная детекция в
# option path (wifi-detect.uc: realpath(<phy>/device) без префикса /sys/devices).
# У нас USB-адаптеры; PCI-вариант (снятие platform/ и индекс «+N» для
# многорадиочипов) не нужен — «+N» учитывается при сравнении.
pb_ap_phy_path() {
	local phy="$1" p
	p="$(readlink -f "$PB_AP_PHY_DIR/$phy/device" 2>/dev/null)"
	case "$p" in
		"$PB_AP_DEVICES_ROOT"/*)
			printf '%s' "${p#"$PB_AP_DEVICES_ROOT"/}"
			return 0
			;;
	esac
	return 1
}

# --- UCI -------------------------------------------------------------------#
pb_ap_run_get() {	# $1 = секция.опция → значение (пусто при отсутствии)
	pb_ap_run_uci -q get "$1" 2>/dev/null
}

pb_ap_set() {		# $1 = «секция.опция», $2 = значение
	pb_ap_run_uci -q set "$1=$2"
}

# Создаёт секцию, если её ещё нет (повторный вызов — no-op: так повторный
# uevent не меняет файл).
pb_ap_set_section() {	# $1 = имя секции, $2 = тип
	[ -n "$(pb_ap_run_get "wireless.$1")" ] && return 0
	pb_ap_run_uci -q set "wireless.$1=$2"
}

# Имена секций заданного типа: `uci show wireless` → строки
# wireless.<имя>=<тип>; кавычки снимаем, тип сверяем точно.
pb_ap_sections() {	# $1 = wifi-device | wifi-iface | ...
	pb_ap_run_uci -q show wireless 2>/dev/null |
		tr -d "'" |
		awk -F= -v t="$1" '
			$1 ~ /^wireless\./ && $2 == t { sub(/^wireless\./, "", $1); print $1 }'
}

# --- состояние (реестр «phy → секция радио», карта S17) ---------------------#
# После remove адаптера /sys/class/ieee80211/<phy> уже нет: phy из события
# остаётся единственной связью с секцией /etc/config/wireless, поэтому при add
# записываем, какую секцию радио подняли этим phy, а при remove — читаем.
# Файлы живут в $PB_AP_STATE_DIR (tmpfs) и, как остальное состояние движка, не
# переживают перезагрузку; coldplug при загрузке снова даёт add для вставленных
# адаптеров, так что запись восстанавливается.
pb_ap_state_file() { printf '%s/ap.%s\n' "$PB_AP_STATE_DIR" "$1"; }

pb_ap_state_get() {	# $1 = phy, $2 = ключ → значение (пусто при отсутствии)
	local f
	f="$(pb_ap_state_file "$1")"
	[ -f "$f" ] || return 1
	awk -v k="$2" -F= '$1 == k { sub("^" k "=", ""); print; exit }' "$f"
}

pb_ap_state_write() {	# $1 = phy, далее пары KEY VALUE
	local phy="$1" f tmp
	shift
	f="$(pb_ap_state_file "$phy")"
	mkdir -p "$PB_AP_STATE_DIR"
	tmp="$f.tmp.$$"
	: >"$tmp"
	while [ $# -ge 2 ]; do
		printf '%s=%s\n' "$1" "$2" >>"$tmp"
		shift 2
	done
	mv "$tmp" "$f"
}

pb_ap_state_clear() { rm -f "$(pb_ap_state_file "$1")"; }

# Записи исчезнувших phy (адаптер выдернули, событие remove потеряли) — мусор.
pb_ap_state_prune() {
	local f p
	for f in "$PB_AP_STATE_DIR"/ap.*; do
		[ -f "$f" ] || continue
		p="${f##*/ap.}"
		[ -d "$PB_AP_PHY_DIR/$p" ] || rm -f "$f"
	done
}

# Совпадение пути секции и пути адаптера: один — хвост другого (как
# radio_exists() в wifi-scripts сравнивает по хвосту), плюс допускаем
# индекс «+N» у многорадиочипов и лишний ведущий компонент.
pb_ap_path_match() {	# $1 = option path секции, $2 = путь адаптера
	local a="$1" b="$2"
	[ -n "$a" ] && [ -n "$b" ] || return 1
	a="${a%+*}"
	case "$a" in
		"$b" | *"$b") return 0 ;;
	esac
	case "$b" in
		"$a" | *"$a") return 0 ;;
	esac
	return 1
}

# Секция wifi-device, привязанная к этому адаптеру (по macaddr, phy или path).
pb_ap_find_radio() {	# $1 = phy, $2 = путь, $3 = MAC в hex без двоеточий
	local phy="$1" path="$2" hex="$3" sec p ph m
	for sec in $(pb_ap_sections wifi-device); do
		m="$(pb_ap_run_get "wireless.$sec.macaddr")"
		if [ -n "$m" ] && [ "$(pb_ap_mac_hex "$m")" = "$hex" ]; then
			printf '%s' "$sec"
			return 0
		fi
		ph="$(pb_ap_run_get "wireless.$sec.phy")"
		if [ -n "$ph" ] && [ "$ph" = "$phy" ]; then
			printf '%s' "$sec"
			return 0
		fi
		p="$(pb_ap_run_get "wireless.$sec.path")"
		if pb_ap_path_match "$p" "$path"; then
			printf '%s' "$sec"
			return 0
		fi
	done
	return 1
}

# Секция wifi-device, у которой явно записан option phy <phy> (резервный
# признак для remove без реестра: секции штатной детекции привязываются по
# path, но наша резервная секция может нести phy).
pb_ap_radio_for_phy() {	# $1 = phy → имя секции
	local phy="$1" sec
	for sec in $(pb_ap_sections wifi-device); do
		[ "$(pb_ap_run_get "wireless.$sec.phy")" = "$phy" ] || continue
		printf '%s' "$sec"
		return 0
	done
	return 1
}

# Имя свободной секции wifi-device для резервного варианта.
pb_ap_free_radio_name() {
	local name n=0
	while :; do
		name="$PB_AP_RADIO_PREFIX$n"
		[ -z "$(pb_ap_run_get "wireless.$name")" ] && {
			printf '%s' "$name"
			return 0
		}
		n=$((n + 1))
	done
}

# Диапазон адаптера для резервной секции: 2g, если адаптер умеет 2412 МГц,
# иначе 5g. Если `iw` не дал данных — пусто (band не задаём вовсе: угадывать
# 5 ГГц для дешёвого 2.4-ГГц адаптера хуже, чем отдать выбор hostapd).
# Нужен только при ручном создании секции (штатная детекция заполняет
# band/channel/htmode сама).
pb_ap_phy_band() {
	local info
	info="$(pb_ap_run_iw phy "$1" info 2>/dev/null)"
	[ -n "$info" ] || return 1
	case "$info" in
		*'2412 MHz'*) printf '2g' ;;
		*) printf '5g' ;;
	esac
}

# Секция wifi-device для адаптера: существующая или созданная.
pb_ap_ensure_radio() {	# $1 = phy, $2 = путь, $3 = MAC hex → имя секции
	local phy="$1" path="$2" hex="$3" radio band bind
	radio="$(pb_ap_find_radio "$phy" "$path" "$hex")" && {
		printf '%s' "$radio"
		return 0
	}
	# Штатная детекция: создаёт radioN с band/channel/htmode по nl80211.
	pb_ap_run_wifi config >/dev/null 2>&1 || true
	radio="$(pb_ap_find_radio "$phy" "$path" "$hex")" && {
		printf '%s' "$radio"
		return 0
	}
	# Резерв: минимальная своя секция. Привязка — path (устойчив к перезагрузке,
	# ключуется по USB-порту), иначе phy.
	radio="$(pb_ap_free_radio_name)"
	pb_ap_set_section "$radio" wifi-device
	pb_ap_set "wireless.$radio.type" mac80211
	if [ -n "$path" ]; then
		pb_ap_set "wireless.$radio.path" "$path"
		bind="path=$path"
	else
		pb_ap_set "wireless.$radio.phy" "$phy"
		bind="phy=$phy"
	fi
	band="$(pb_ap_phy_band "$phy")" || band=""
	if [ -n "$band" ]; then
		pb_ap_set "wireless.$radio.band" "$band"
	else
		pb_ap_log "$phy: диапазон адаптера не определён (iw не ответил) — band не задаём"
	fi
	# channel auto: ACS, а при его неподдержке драйвером — первый свободный канал
	pb_ap_set "wireless.$radio.channel" auto
	pb_ap_log "создана секция радио $radio ($phy, привязка по $bind)"
	printf '%s' "$radio"
	return 0
}

# Гасит штатную секцию default_<радио> (смотрит в клиентский сегмент lan).
pb_ap_disable_default_iface() {	# $1 = радио, $2 = наша секция wifi-iface
	local radio="$1" ours="$2" sec dev net
	[ "$PB_AP_DISABLE_DEFAULT_IFACE" = 1 ] || return 0
	for sec in $(pb_ap_sections wifi-iface); do
		[ "$sec" = "$ours" ] && continue
		case "$sec" in default_*) ;; *) continue ;; esac
		dev="$(pb_ap_run_get "wireless.$sec.device")"
		[ "$dev" = "$radio" ] || continue
		net="$(pb_ap_run_get "wireless.$sec.network")"
		pb_ap_set "wireless.$sec.disabled" 1
		pb_ap_log "секция $sec выключена (её сеть «${net:-не задана}» — не сегмент управления)"
	done
	return 0
}

# Наша секция wifi-iface: AP, SSID по MAC, шифрование none, сеть mgmt.
pb_ap_write_iface() {	# $1 = радио, $2 = SSID
	local sec="${1}_${PB_AP_SECTION_SUFFIX}"
	pb_ap_set_section "$sec" wifi-iface
	pb_ap_set "wireless.$sec.device" "$1"
	pb_ap_set "wireless.$sec.mode" ap
	pb_ap_set "wireless.$sec.network" "$PB_AP_NETWORK"
	pb_ap_set "wireless.$sec.ssid" "$2"
	pb_ap_set "wireless.$sec.encryption" none
	pb_ap_set "wireless.$sec.disabled" 0
	printf '%s' "$sec"
}

# Наши секции wifi-iface, привязанные к радиосекции (суффикс <радио>_pbap).
pb_ap_ifaces_of() {	# $1 = радио → имена секций
	local radio="$1" sec
	for sec in $(pb_ap_sections wifi-iface); do
		case "$sec" in *"_$PB_AP_SECTION_SUFFIX") ;; *) continue ;; esac
		[ "$(pb_ap_run_get "wireless.$sec.device")" = "$radio" ] || continue
		printf '%s\n' "$sec"
	done
}

# PID'ы hostapd, обслуживающие ЭТУ радиосекцию: у hostapd OpenWrt в cmdline
# есть путь конфигурации <префикс>-<phy>.conf (mac80211.sh: /var/run/hostapd-$phy.conf,
# для vif-суффикса — hostapd-$phy-N.conf). Ищем по /proc и берём ТОЧНЫЕ pid'ы:
# kill по подстроке cmdline запрещён (инцидент 27.09.2026 — так убили боевой
# sor-web), а здесь совпадение идёт по пути конфигурации ИМЕННО этого phy.
pb_ap_hostapd_pids() {	# $1 = phy → «pid pid …»
	local phy="$1" d cmd
	for d in "$PB_AP_PROC_DIR"/[0-9]*; do
		[ -r "$d/cmdline" ] || continue
		cmd=" $(tr '\0' ' ' <"$d/cmdline" 2>/dev/null) "
		case "$cmd" in
		*hostapd*" $PB_AP_HOSTAPD_CONF_PFX-$phy.conf "* | \
			*hostapd*" $PB_AP_HOSTAPD_CONF_PFX-$phy-"*".conf "*)
			printf '%s ' "${d##*/}"
			;;
		esac
	done
}

# hostapd выдернутого адаптера должен завершиться сам (интерфейса больше нет).
# Если он всё-таки жив — это зомби, который займёт ctrl-сокет при следующей
# вставке: гасим его точные pid'ы (TERM, затем KILL после паузы).
pb_ap_hostapd_stop() {	# $1 = phy
	local phy="$1" pids pid i
	pids="$(pb_ap_hostapd_pids "$phy")"
	[ -n "$pids" ] || return 0
	i=0
	while [ -n "$pids" ] && [ "$i" -lt "$PB_AP_HOSTAPD_GRACE" ]; do
		sleep 1
		i=$((i + 1))
		pids="$(pb_ap_hostapd_pids "$phy")"
	done
	[ -n "$pids" ] || return 0
	for pid in $pids; do
		kill "$pid" 2>/dev/null &&
			pb_ap_log "$phy: hostapd (pid $pid) пережил выдёргивание адаптера — остановлен (TERM)"
	done
	i=0
	while [ -n "$pids" ] && [ "$i" -lt "$PB_AP_HOSTAPD_KILL_GRACE" ]; do
		sleep 1
		i=$((i + 1))
		pids="$(pb_ap_hostapd_pids "$phy")"
	done
	[ -n "$pids" ] || return 0
	for pid in $pids; do
		kill -9 "$pid" 2>/dev/null &&
			pb_ap_log "$phy: hostapd (pid $pid) не завершился по TERM — снят KILL"
	done
	return 0
}

# --- выдёргивание адаптера (карта S17) -------------------------------------#
# AP гаснет вместе с адаптером, но за нами остаётся уборка: погасить радио
# (netifd останавливает hostapd), выключить нашу секцию — иначе netifd будет
# пытаться поднять AP на исчезнувшем адаптере — и снять зомби hostapd, если он
# не завершился сам. Повторная вставка даёт add: pb_ap_apply включит секцию и
# поднимет радио заново.
pb_ap_down() {		# $1 = phy
	local phy="$1" radio iface cur_mac reg_mac
	# Имя phy могло быть переиспользовано другим адаптером (событие remove
	# опоздало): реестр тогда принадлежит старому адаптеру, и гасить AP нового
	# нельзя. Сверяем MAC, если sysfs ещё отвечает.
	if [ -r "$PB_AP_PHY_DIR/$phy/macaddress" ]; then
		cur_mac="$(tr 'A-F' 'a-f' <"$PB_AP_PHY_DIR/$phy/macaddress" 2>/dev/null)"
		reg_mac="$(pb_ap_state_get "$phy" AP_MAC)" || reg_mac=''
		reg_mac="$(printf '%s' "$reg_mac" | tr 'A-F' 'a-f')"
		if [ -n "$reg_mac" ] && [ -n "$cur_mac" ] && [ "$cur_mac" != "$reg_mac" ]; then
			pb_ap_log "$phy: имя phy занято другим адаптером ($cur_mac) — уборку старого пропускаю"
			return 0
		fi
	fi
	radio="$(pb_ap_state_get "$phy" AP_RADIO)" || radio=''
	[ -n "$radio" ] || { radio="$(pb_ap_radio_for_phy "$phy")" || radio=''; }
	if [ -z "$radio" ]; then
		pb_ap_log "$phy: секции радио нет (и записи о подъёме тоже) — гасить нечего"
		pb_ap_state_clear "$phy"
		return 0
	fi
	# wifi down штатно останавливает hostapd радиосекции; ошибка возможна и
	# штатна — адаптера уже нет в системе
	pb_ap_run_wifi down "$radio" >/dev/null 2>&1 ||
		pb_ap_log "$radio: wifi down вернул ошибку (адаптер уже исчез — штатно)"
	for iface in $(pb_ap_ifaces_of "$radio"); do
		pb_ap_set "wireless.$iface.disabled" 1
		pb_ap_log "секция $iface выключена (адаптер выдернут)"
	done
	pb_ap_run_uci -q commit wireless
	pb_ap_hostapd_stop "$phy"
	pb_ap_state_clear "$phy"
	pb_ap_log "$phy ($radio): адаптер выдернут — точка доступа погашена; при повторной вставке поднимется снова"
	return 0
}

# --- главная процедура -----------------------------------------------------#
# Конфигурирует и поднимает точку доступа для адаптера. Повторный вызов
# (повторный uevent, ручной запуск) безопасен: конфигурация не меняется.
pb_ap_apply() {		# $1 = phy (необязательно: по умолчанию — из окружения события)
	local phy="${1:-}" mac hex path radio ssid iface

	pb_ap_state_prune
	if [ -z "$phy" ]; then
		phy="$(pb_ap_event_phy)" || phy=""
	fi
	if [ -z "$phy" ]; then
		pb_ap_log "не удалось определить phy адаптера (DEVICENAME/DEVPATH события) — пропуск"
		return 1
	fi

	mac="$(pb_ap_phy_mac "$phy")" || {
		pb_ap_log "$phy: MAC адаптера не прочитан ($PB_AP_PHY_DIR/$phy/macaddress) — конфигурация не изменена"
		return 1
	}
	hex="$(pb_ap_mac_hex "$mac")" || {
		pb_ap_log "$phy: MAC адаптера «$mac» не разобран — конфигурация не изменена"
		return 1
	}

	path="$(pb_ap_phy_path "$phy")" || path=""
	radio="$(pb_ap_ensure_radio "$phy" "$path" "$hex")" || {
		pb_ap_log "$phy: не удалось определить секцию радио — конфигурация не изменена"
		return 1
	}
	ssid="$PB_AP_SSID_PREFIX$hex"

	iface="$(pb_ap_write_iface "$radio" "$ssid")"
	pb_ap_disable_default_iface "$radio" "$iface"
	pb_ap_set "wireless.$radio.disabled" 0
	pb_ap_run_uci -q commit wireless

	pb_ap_run_wifi up "$radio" >/dev/null 2>&1 || true
	# реестр для события remove (карта S17): адаптер исчезнет вместе с phy, и
	# связать событие с секцией будет нечем
	pb_ap_state_write "$phy" AP_RADIO "$radio" AP_IFACE "$iface" \
		AP_MAC "$mac" AP_SSID "$ssid" AP_PATH "$path"
	pb_ap_log "$phy ($mac): точка доступа «$ssid» включена — радио $radio, секция $iface, сеть $PB_AP_NETWORK, шифрование none"
	return 0
}

# Точка входа hotplug-скрипта: появление (add) и выдёргивание (remove)
# адаптера. change конфигурацию не трогает: он приходит и на смену канала/шума
# соседей, где наша секция не меняется, а подъём делает netifd.
pb_ap_handle_event() {
	local phy
	case "${ACTION:-}" in
		add | remove) ;;
		*) return 0 ;;
	esac
	phy="$(pb_ap_event_phy)" || return 0
	[ -n "$phy" ] || return 0
	case "$ACTION" in
		add) pb_ap_apply "$phy" ;;
		remove) pb_ap_down "$phy" ;;
	esac
}
