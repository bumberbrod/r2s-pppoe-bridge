#!/bin/bash
# tests/relay-test.sh — прогон логики релея PPPoE LAN↔WAN (карты S6/S9) на хосте.
#
# Что проверяется (без железа, на моках внешних команд):
#   R1  из config relay /etc/config/pppoe-bridge получается секция
#       config pppoe_relay 'relay' в /etc/config/pppoe (схема пакета
#       rp-pppoe-relay): устройства eth0/br-lan разрешаются в ИМЕНА интерфейсов
#       netifd (server_interface wan, client_interface lan), enabled=1,
#       maxsessions/timeout переносятся; сервис получает reload;
#   R2  идемпотентность: повторный вызов не переписывает файл и не дёргает
#       сервис; «running» не запускает второй инстанс;
#   R3  relay.enabled=0 — секция снимается, сервис останавливается, фильтры сняты;
#   R4  список relay.mac: ACL-таблица bridge-семейства одной транзакцией
#       (0x8863/0x8864 + разрешённые MAC), мусор отбракован, дубли убраны,
#       регистр приведён к нижнему; таблица в рабочем пути не удаляется
#       (окна «ACL снят, правило ещё не встало» нет);
#   R5  пустой список MAC — таблица ACL удаляется (все клиенты LAN);
#   R6  значения вне диапазона (maxsessions 0, timeout 5, битый wan_if,
#       отсутствующие опции) → умолчания + сообщения в лог;
#   R7  устройство без интерфейса netifd → секция не создаётся, в лог — почему
#       (штатный init-скрипт молча пропустил бы секцию);
#   R8  чужая (непомеченная) секция pppoe.relay не перезаписывается;
#   R9  события сети: pb_relay_iface_event узнаёт интерфейсы портов релея;
#   R10 релей не трогает /etc/config/network (сессии S2 остаются как были);
#   R11 stop движка гасит сервис релея и снимает оба фильтра;
#   R12 status показывает состояние релея и сторож односторонности;
#   R13 синтаксис (sh -n) и shellcheck (если есть) для тронутых скриптов;
#   R14 boot-путь релея (S18): фильтры ставятся до S50; при отказе фильтра
#       секция снимается из /etc/config/pppoe и демон пакета не поднимается
#       (fail-closed на загрузке, а не постфактум на hotplug).
# Карта S9 (односторонний релей):
#   R15 сторож односторонности: таблица netdev-семейства с хуком ingress на
#       порту провайдера, правило «PPPoE не на MAC порта — drop»; MAC берётся из
#       sysfs; одна транзакция, правило не дублируется;
#   R16 порядок применения: сторож WAN ставится ДО ACL и ДО старта сервиса;
#   R17 секция генератора односторонняя: server_interface — порт провайдера,
#       client_interface — клиентский мост, никаких both_interfaces (-B), иначе
#       демон стал бы симметричным;
#   R18 fail-closed по сторожу: сторож не встал или у порта нет MAC — релей не
#       поднимается вовсе, секция снимается, apply возвращает 1;
#   R19 дефолт выключен: поставляемый конфиг и отсутствие опции enabled дают
#       выключенный релей (карта S9);
#   R20 сторож снимается при выключении релея и в stop движка.
# Карта S10 (MAC клиента на WAN): R21 сторож пропускает MAC spoof-сессий
# (`ether daddr != { <порт>, <spoof>… }`) и перегенерируется при смене/снятии
# привязки и при выключении режима; отказ валидации набор не расширяет.
#
# Запуск: tests/relay-test.sh
# Требуется: python3 (моки), sh.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
MOCK="python3 $HERE/mocks/mockctl.py"
T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/relay-test.XXXXXX")}"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

assert_eq() {
	if [ "$1" = "$2" ]; then ok "$3"; else
		no "$3 (получено: '$1', ожидалось: '$2')"
	fi
}
# assert_has <файл> <шаблон grep -F> <описание>
assert_has() {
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
assert_count() {
	local n
	n=$(grep -cF -- "$2" "$1" 2>/dev/null || true)
	assert_eq "${n:-0}" "$3" "$4"
}

rm -rf "$T"
mkdir -p "$T/etc/config" "$T/tmp" "$T/sys/class/net"
cp "$REPO/files/etc/config/network" "$T/etc/config/network"
# sysfs-мок порта провайдера: сторож односторонности берёт MAC порта отсюда.
mkdir -p "$T/sys/class/net/eth0" "$T/sys/class/net/eth9"
printf '02:00:00:00:00:aa\n' >"$T/sys/class/net/eth0/address"
printf '02:00:00:00:00:bb\n' >"$T/sys/class/net/eth9/address"

# /etc/config/pppoe от пакета rp-pppoe-relay — файл из одних комментариев
# (проверять зависимость теста от дерева сборки не нужно)
cat >"$T/etc/config/pppoe" <<'EOF'
# конфигурация pppoe-server/pppoe-relay (пакет rp-pppoe)
#config pppoe_relay
#	list server_interface eth1
#	list client_interface eth0
EOF

export PB_CONFIG="$T/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$T/etc/config/network"
export PB_FILE_FIREWALL="$T/etc/config/firewall"
export PB_STATE_DIR="$T/tmp/pppoe-bridge"
export PB_DNSMASQ_FILE="$T/tmp/dnsmasq.clients.d/pppoe-bridge.conf"
export PB_DNSMASQ_LEASES="$T/tmp/dhcp.clients.leases"
export PB_IFACE_DIR="$T/sys/class/net"
export PB_MOCK_ROOT="$T"
export PB_MOCK_STATE="$T/tmp/state.json"
export PB_LOG_FILE="$T/tmp/engine.log"
# Путь сервиса: движок проверяет его исполнимость (пакет в образе). Сам вызов
# всё равно перехвачен функцией pb_svc_relay ниже.
export PB_RELAY_SVC="$T/relay-svc"
: >"$PB_RELAY_SVC"; chmod +x "$PB_RELAY_SVC"

SVC_LOG="$T/tmp/services.log"
NFT_LOG="$T/tmp/nft.log"
NETIFD_LOG="$T/tmp/netifd.log"
ORDER_LOG="$T/tmp/order.log"
: >"$SVC_LOG"; : >"$NFT_LOG"; : >"$NETIFD_LOG"; : >"$ORDER_LOG"

# shellcheck disable=SC1090
. "$LIB"

# --- подмена внешних команд -------------------------------------------------
pb_run_uci() { $MOCK uci "$@"; }
pb_run_ip() { $MOCK ip "$@"; }
pb_jsonfilter() { $MOCK jsonfilter "$@"; }
pb_svc_dnsmasq() { echo "dnsmasq $*" >>"$SVC_LOG"; }
pb_svc_network_reload() { echo "network reload" >>"$SVC_LOG"; }
pb_svc_firewall_reload() { echo "firewall reload" >>"$SVC_LOG"; }
pb_sysctl_set() { echo "$1=$2" >>"$SVC_LOG"; }
pb_run_ubus() { return 1; }

# nft: батчи копятся в $T/tmp/nft.script (каждый — с заголовком «### batch N»,
# чтобы видеть и содержимое, и порядок применения), одиночные вызовы — в
# nft.log. В общий order.log пишем вид батча: по нему проверяется, что сторож
# WAN встаёт до ACL и до старта сервиса (карта S9).
# GUARD_FAIL=1 — имитация ядра/утилиты без netdev-семейства (сторож не встал).
ACL_FAIL=0
GUARD_FAIL=0
NFT_BATCH=0
pb_run_nft() {
	if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
		local batch kind
		batch="$(cat)"
		NFT_BATCH=$((NFT_BATCH + 1))
		{
			printf '### batch %s\n' "$NFT_BATCH"
			printf '%s\n' "$batch"
		} >>"$T/tmp/nft.script"
		case "$batch" in
		*"table netdev"*) kind=guard ;;
		*"table bridge"*) kind=acl ;;
		*) kind=other ;;
		esac
		echo "nft:$kind" >>"$ORDER_LOG"
		[ "$ACL_FAIL" = 1 ] && [ "$kind" = acl ] && return 1
		[ "$GUARD_FAIL" = 1 ] && [ "$kind" = guard ] && return 1
		printf '%s\n' "$batch" | $MOCK nft -f -
	else
		echo "nft $*" >>"$NFT_LOG"
		echo "nft:$*" >>"$ORDER_LOG"
		$MOCK nft "$@"
	fi
}

# Сервис релея: наличие «запущенного» инстанса моделируем переменной
RELAY_RUNNING=0
pb_svc_relay() {
	echo "relay $*" >>"$SVC_LOG"
	echo "svc:$1" >>"$ORDER_LOG"
	case "${1:-}" in
	running)
		[ "$RELAY_RUNNING" = 1 ]
		return $?
		;;
	start | reload) RELAY_RUNNING=1 ;;
	stop) RELAY_RUNNING=0 ;;
	esac
	return 0
}

# --- фикстуры ---------------------------------------------------------------
# cfg_shipped — конфигурация из репозитория (у неё есть секция relay, релей по
# умолчанию выключен — критерий карты S9)
cfg_shipped() {
	cp "$REPO/files/etc/config/pppoe-bridge" "$T/etc/config/pppoe-bridge"
}
# cfg_relay <строки settings> <строки relay> — своя конфигурация
cfg_relay() {
	{
		printf "config settings 'settings'\n%s\n\n" "$1"
		printf "config relay 'relay'\n%s\n" "$2"
	} >"$T/etc/config/pppoe-bridge"
}
# cfg_relay_on [<строки relay без enabled>] — релей включён явно (типовой путь
# для шагов, которые проверяют работу включённого релея)
cfg_relay_on() {
	cfg_relay "" "	option enabled '1'
	option wan_if 'eth0'
	option lan_if 'br-lan'
${1:-}"
}
reset_pppoe() {
	cat >"$T/etc/config/pppoe" <<'EOF'
# конфигурация pppoe-server/pppoe-relay (пакет rp-pppoe)
EOF
}
reset_logs() {
	: >"$SVC_LOG"; : >"$NFT_LOG"; : >"$T/tmp/engine.log"
	: >"$T/tmp/nft.script"; : >"$ORDER_LOG"; NFT_BATCH=0
}
# first_after <метка-раньше> <метка-позже> — 0, если первая встречается в
# order.log раньше второй
first_after() {
	local a b
	a="$(grep -n "^$1\$" "$ORDER_LOG" | head -n1 | cut -d: -f1)"
	b="$(grep -n "^$2\$" "$ORDER_LOG" | head -n1 | cut -d: -f1)"
	[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
# before_first_svc <метка> — 0, если метка встретилась раньше первого вызова
# сервиса релея (start или reload — какой именно, зависит от того, менялась ли
# конфигурация, поэтому проверяем «раньше любого»)
before_first_svc() {
	local a b
	a="$(grep -n "^$1\$" "$ORDER_LOG" | head -n1 | cut -d: -f1)"
	b="$(grep -n "^svc:" "$ORDER_LOG" | head -n1 | cut -d: -f1)"
	[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

step "R1 генерация /etc/config/pppoe из config relay (релей включён явно)"
reset_logs; reset_pppoe; cfg_relay_on
RELAY_RUNNING=0
pb_relay_apply
assert_has "$T/etc/config/pppoe" "config pppoe_relay 'relay'" "создана секция pppoe_relay 'relay'"
assert_has "$T/etc/config/pppoe" "list server_interface 'wan'" "eth0 разрешён в интерфейс netifd 'wan'"
assert_has "$T/etc/config/pppoe" "list client_interface 'lan'" "br-lan разрешён в интерфейс netifd 'lan'"
assert_has "$T/etc/config/pppoe" "option enabled '1'" "секция включена"
assert_has "$T/etc/config/pppoe" "option maxsessions '64'" "предел сессий перенесён"
assert_has "$T/etc/config/pppoe" "option timeout '600'" "простой сессии перенесён"
assert_has "$T/etc/config/pppoe" "option pbridge '1'" "секция помечена как наша (pbridge=1)"
assert_has "$SVC_LOG" "relay reload" "сервису отдан reload (конфигурация изменилась)"
assert_has "$T/tmp/engine.log" "relay: конфигурация обновлена" "изменение отмечено в логе"
assert_has "$NFT_LOG" "nft delete table bridge pppoe_relay_acl" "ACL без списка MAC снят"
assert_hasnt "$T/tmp/nft.script" "ether saddr" "таблица ACL не создаётся без списка MAC"

step "R2 идемпотентность: повторный apply не переписывает конфиг и не дёргает сервис"
SUM1="$(sha256sum "$T/etc/config/pppoe" | cut -d' ' -f1)"
reset_logs
RELAY_RUNNING=1		# сервис работает с тем же инстансом
pb_relay_apply
SUM2="$(sha256sum "$T/etc/config/pppoe" | cut -d' ' -f1)"
assert_eq "$SUM2" "$SUM1" "файл /etc/config/pppoe не изменился"
assert_hasnt "$SVC_LOG" "relay reload" "reload не вызывается (конфигурация та же)"
assert_hasnt "$SVC_LOG" "relay start" "второй инстанс не поднимается (running=0)"
assert_eq "$(grep -cF 'relay ' "$SVC_LOG")" "1" "сервис спрошен ровно один раз (running)"
reset_logs
RELAY_RUNNING=0
pb_relay_apply
assert_has "$SVC_LOG" "relay running" "незапущенный сервис проверяется"
assert_has "$SVC_LOG" "relay start" "незапущенный сервис поднимается"

step "R3 relay.enabled 1→0: секция снимается, сервис гасится, фильтры убраны"
reset_logs; reset_pppoe; RELAY_RUNNING=0
cfg_relay_on
pb_relay_apply			# сначала включаем (как на устройстве после настройки)
assert_has "$T/etc/config/pppoe" "config pppoe_relay" "секция создана (шаг «включено»)"
assert_eq "$RELAY_RUNNING" "1" "сервис поднят"
reset_logs
cfg_relay "" "	option enabled '0'
	option wan_if 'eth0'
	option lan_if 'br-lan'"
pb_relay_apply
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" "секция убрана из /etc/config/pppoe"
assert_has "$SVC_LOG" "relay stop" "сервис остановлен"
assert_eq "$RELAY_RUNNING" "0" "инстанс погашен"
assert_has "$T/tmp/engine.log" "relay: выключен" "выключение отмечено в логе"
assert_has "$NFT_LOG" "nft delete table bridge pppoe_relay_acl" "ACL снят"
assert_has "$NFT_LOG" "nft delete table netdev pppoe_relay_wan" "сторож WAN снят"
assert_hasnt "$T/tmp/nft.script" "ether saddr" "таблица ACL не создаётся при выключенном релее"
assert_hasnt "$T/tmp/nft.script" "table netdev" "сторож не создаётся при выключенном релее"

step "R4 ACL по списку relay.mac"
reset_logs; reset_pppoe; RELAY_RUNNING=1
cfg_relay "" "	option enabled '1'
	option wan_if 'eth0'
	option lan_if 'br-lan'
	list mac '02:00:00:00:00:05'
	list mac '02:00:00:00:00:06'
	list mac '02:00:00:00:00:05'
	list mac 'XX:00:00:00:00:07'"
pb_relay_acl_apply
assert_has "$T/tmp/nft.script" "table bridge pppoe_relay_acl" "таблица bridge-семейства создана"
assert_count "$T/tmp/nft.script" "table bridge pppoe_relay_acl" 1 "объявление таблицы ровно одно (один батч)"
assert_has "$T/tmp/nft.script" "flush chain bridge pppoe_relay_acl input" "правило переписывается flush'ем в той же транзакции"
assert_has "$T/tmp/nft.script" "type filter hook input priority filter; policy accept;" "хук input (кадры, доставленные мосту локально)"
assert_has "$T/tmp/nft.script" \
	"ether type { 0x8863, 0x8864 } ether saddr != { 02:00:00:00:00:05, 02:00:00:00:00:06 } drop" \
	"правило: PPPoE не от разрешённых MAC — drop (дубль убран)"
assert_count "$T/tmp/nft.script" "02:00:00:00:00:05" 1 "MAC не дублируется в списке"
assert_hasnt "$T/tmp/nft.script" "XX:00:00:00:00:07" "негодный MAC в правило не попал"
assert_hasnt "$NFT_LOG" "nft delete table bridge pppoe_relay_acl" \
	"таблица не удаляется перед созданием: окна без ACL нет"
assert_has "$T/tmp/engine.log" "не MAC-адрес" "мусор в списке отмечен в логе"

step "R4b ACL не встал (нет bridge-семейства): релей не обслуживает никого"
reset_logs; reset_pppoe; RELAY_RUNNING=1
cfg_relay "" "	option enabled '1'
	option lan_if 'br-lan'
	list mac '02:00:00:00:00:05'"
ACL_FAIL=1
pb_relay_apply; RC=$?
assert_eq "$RC" "1" "отказ виден по коду возврата (M3: apply вернёт nonzero)"
assert_has "$T/tmp/engine.log" "ACL не применён" "сбой ACL отмечен в логе"
assert_has "$T/tmp/engine.log" "секция снята из /etc/config/pppoe" "снятие секции объяснено в логе"
assert_hasnt "$SVC_LOG" "relay start" "сервис не поднят (fail-closed: лучше не релеить, чем релеить всех)"
assert_hasnt "$SVC_LOG" "relay reload" "сервис не перезапущен с нерабочим ACL"
assert_has "$SVC_LOG" "relay stop" "работавший инстанс погашен"
assert_eq "$RELAY_RUNNING" "0" "инстанс не работает"
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" \
	"секция снята: штатный init (S50) демон не поднимет"
reset_logs
ACL_FAIL=0
pb_relay_apply
# секция пересоздана (была снята при отказе ACL) → procd применяет её reload'ом;
# если бы конфигурация не менялась, был бы start — принимаем оба
if grep -qE "relay (reload|start)" "$SVC_LOG"; then ok "после починки ACL сервис применён"; else
	no "после починки ACL сервис не применён"; sed 's/^/       | /' "$SVC_LOG"
fi
assert_eq "$RELAY_RUNNING" "1" "инстанс работает"
assert_has "$T/tmp/engine.log" "разрешены только MAC" "ACL применён, ограничение зафиксировано"
assert_has "$T/etc/config/pppoe" "config pppoe_relay 'relay'" "секция возвращена вместе с рабочим ACL"

step "R4c сервиса релея нет в образе: в лог, без запуска"
reset_logs; reset_pppoe; RELAY_RUNNING=0
cfg_relay "" "	option enabled '1'"
SVC_SAVE="$PB_RELAY_SVC"
PB_RELAY_SVC="$T/no-such-relay-svc"
pb_relay_apply
assert_has "$T/tmp/engine.log" "нет сервиса" "отсутствие сервиса отмечено в логе"
assert_hasnt "$SVC_LOG" "relay start" "сервис не запускается вслепую"
PB_RELAY_SVC="$SVC_SAVE"

step "R5 пустой список MAC: таблица ACL снимается (все клиенты LAN)"
reset_logs
cfg_relay "" "	option enabled '1'"
pb_relay_acl_apply
assert_hasnt "$T/tmp/nft.script" "ether saddr" "с пустым списком правило не создаётся"
assert_has "$NFT_LOG" "nft delete table bridge pppoe_relay_acl" "старая таблица снята"

step "R6 значения вне диапазона и битые опции → умолчания"
reset_logs; reset_pppoe; RELAY_RUNNING=0
cfg_relay "	option wan_device 'eth0'
	option lan_device 'br-lan'" "	option enabled '1'
	option wan_if 'плохое имя!'
	option maxsessions '0'
	option timeout '5'"
pb_relay_apply
assert_has "$T/tmp/engine.log" "relay.wan_if 'плохое имя!' некорректен" "битый wan_if отмечен"
assert_has "$T/etc/config/pppoe" "list server_interface 'wan'" "взят интерфейс устройства провайдера по умолчанию"
assert_has "$T/tmp/engine.log" "relay.maxsessions '0' вне 1..65534" "maxsessions вне диапазона"
assert_has "$T/tmp/engine.log" "relay.timeout '5' вне 30..86400" "timeout вне диапазона"
assert_has "$T/etc/config/pppoe" "option maxsessions '64'" "maxsessions — умолчание"
assert_has "$T/etc/config/pppoe" "option timeout '600'" "timeout — умолчание"
reset_logs; reset_pppoe
cfg_relay "	option wan_device 'eth0-lan'" ""		# wan_if/lan_if отсутствуют
pb_relay_load
assert_eq "$PB_RELAY_WAN" "eth0-lan" "wan_if по умолчанию = settings.wan_device"
assert_eq "$PB_RELAY_LAN" "br-lan" "lan_if по умолчанию = settings.lan_device"

step "R7 устройство без интерфейса netifd → секция не создаётся, причина в логе"
reset_logs; reset_pppoe
cfg_relay "" "	option enabled '1'
	option wan_if 'eth9'
	option lan_if 'br-lan'"
if pb_relay_gen_conf; then no "генерация с неразрешимым устройством не должна сообщать об изменении"; else
	ok "генерация сообщила «изменений нет» (секция не создана)"
fi
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" "секция не появилась"
assert_has "$T/tmp/engine.log" "нет интерфейса netifd для eth9/br-lan" "в логе сказано, почему релей не настроен"

step "R8 чужая секция pppoe.relay (без метки) не перезаписывается"
reset_logs
cat >"$T/etc/config/pppoe" <<'EOF'
config pppoe_relay 'relay'
	list server_interface 'eth5'
	list client_interface 'eth6'
EOF
SUM3="$(sha256sum "$T/etc/config/pppoe" | cut -d' ' -f1)"
if pb_relay_gen_conf; then no "чужую секцию генератор не должен считать изменением"; else
	ok "чужая секция распознана (изменений нет)"
fi
assert_eq "$(sha256sum "$T/etc/config/pppoe" | cut -d' ' -f1)" "$SUM3" "файл чужой секции не изменён"
assert_has "$T/tmp/engine.log" "не помечена движком" "факт защиты записан в лог"

step "R9 события сети: интерфейсы портов релея распознаются"
reset_pppoe; cfg_shipped
pb_relay_load
assert_eq "$PB_RELAY_IF_WAN" "wan" "порт провайдера → интерфейс wan"
assert_eq "$PB_RELAY_IF_LAN" "lan" "клиентский мост → интерфейс lan"
pb_relay_iface_event lan && ok "событие по lan — наше" || no "событие по lan не распознано"
pb_relay_iface_event wan && ok "событие по wan — наше" || no "событие по wan не распознано"
pb_relay_iface_event wan1 && no "чужой интерфейс wan1 принят за порт релея" || ok "чужой интерфейс (wan1) не наш"
pb_relay_iface_event "" && no "пустое имя интерфейса принято" || ok "пустое имя интерфейса не наш случай"

step "R10 релей не трогает /etc/config/network (сессии S2 как были)"
NETSUM1="$(sha256sum "$T/etc/config/network" | cut -d' ' -f1)"
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=1
pb_relay_apply
assert_eq "$(sha256sum "$T/etc/config/network" | cut -d' ' -f1)" "$NETSUM1" \
	"/etc/config/network не изменён применением релея"

step "R11 stop движка: сервис релея погашен, оба фильтра сняты"
reset_logs; RELAY_RUNNING=1
pb_teardown
assert_has "$SVC_LOG" "relay stop" "stop сервиса вызван"
assert_has "$NFT_LOG" "nft delete table bridge pppoe_relay_acl" "таблица ACL удалена"
assert_has "$NFT_LOG" "nft delete table netdev pppoe_relay_wan" "сторож WAN удалён"
assert_has "$T/tmp/engine.log" "релей и конфигурация клиентского сегмента сняты" "итог в логе"

step "R12 status показывает релей и сторож односторонности"
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=1
OUT="$(pb_status 2>&1)"
if printf '%s\n' "$OUT" | grep -qF "релей PPPoE (S6): включён"; then ok "статус: включён"; else
	no "в статусе нет строки о релее"; printf '%s\n' "$OUT" | sed 's/^/       | /' | tail -12
fi
if printf '%s\n' "$OUT" | grep -qF "server='wan' client='lan'"; then ok "статус: интерфейсы netifd"; else
	no "в статусе нет интерфейсов netifd"
fi
if printf '%s\n' "$OUT" | grep -qF "ACL: нет (все клиенты LAN)"; then ok "статус: ACL (пустой список)"; else
	no "в статусе нет строки ACL"
fi
if printf '%s\n' "$OUT" | grep -qF "сторож WAN (односторонность): netdev ingress на eth0, проходят только кадры на MAC 02:00:00:00:00:aa"; then
	ok "статус: сторож с MAC порта провайдера"
else
	no "в статусе нет строки сторожа WAN"
fi
cfg_relay "" "	option enabled '0'"
OUT="$(pb_status 2>&1)"
if printf '%s\n' "$OUT" | grep -qF "релей PPPoE (S6): выключен"; then ok "статус: выключен"; else
	no "статус не отражает relay.enabled=0"
fi
# порт провайдера без sysfs (устройства ещё нет) — в статусе видно, почему
# включённый релей всё равно не поднимется (fail-closed сторожа)
cfg_relay "" "	option enabled '1'
	option wan_if 'eth7'
	option lan_if 'br-lan'"
OUT="$(pb_status 2>&1)"
if printf '%s\n' "$OUT" | grep -qF "нет MAC"; then ok "статус: отсутствие MAC порта видно"; else
	no "статус не сообщает об отсутствии MAC порта провайдера"
fi

step "R13 синтаксис и shellcheck тронутых скриптов"
for f in files/etc/init.d/pppoe-bridge files/etc/hotplug.d/iface/99-pppoe-bridge \
	files/usr/lib/pppoe-bridge/common.sh; do
	if sh -n "$REPO/$f" 2>/dev/null; then ok "sh -n: $f"; else no "sh -n: $f"; fi
done
if command -v shellcheck >/dev/null 2>&1; then
	SC="$(shellcheck -s dash "$REPO/files/usr/lib/pppoe-bridge/common.sh" \
		"$REPO/files/etc/init.d/pppoe-bridge" \
		"$REPO/files/etc/hotplug.d/iface/99-pppoe-bridge" 2>&1 || true)"
	if [ -z "$SC" ]; then ok "shellcheck: чисто"; else
		no "shellcheck: замечания"; printf '%s\n' "$SC" | sed 's/^/       | /' | head -20
	fi
else
	ok "shellcheck недоступен — проверка пропущена"
fi

step "R14 boot-путь релея: фильтры до S50, при отказе фильтра секция снимается"
# С карты S8 init.d — procd-сервис, и загрузка идёт по цепочке
#   boot() → procd-`start` (флаг PB_BOOT_PHASE) → start_service (boot-фаза) →
#   pb_boot_config → pb_relay_boot (ACL + сторож односторонности S9)
# Цепочка проверяется ПО ТЕКСТУ реальных файлов (иначе сторож не заметил бы, что
# вызов релея из boot-пути убрали или заменили), а затем исполняется сам
# boot-путь (pb_boot_config) на моках.
BOOT_FN="$(sed -n '/^boot() {/,/^}/p' "$REPO/files/etc/init.d/pppoe-bridge")"
BOOT_SVC="$(sed -n '/^start_service() {/,/^}/p' "$REPO/files/etc/init.d/pppoe-bridge")"
BOOT_CFG="$(sed -n '/^pb_boot_config() {/,/^}/p' "$LIB")"
if [ -z "$BOOT_FN" ]; then
	no "не удалось извлечь boot() из files/etc/init.d/pppoe-bridge"
elif [ -z "$BOOT_SVC" ]; then
	no "не удалось извлечь start_service() из files/etc/init.d/pppoe-bridge"
elif [ -z "$BOOT_CFG" ]; then
	no "не удалось извлечь pb_boot_config() из common.sh"
else
	printf '%s\n' "$BOOT_FN" | grep -qF "PB_BOOT_PHASE=1 start" ||
		no "boot() не уходит в procd-start с флагом boot-фазы"
	printf '%s\n' "$BOOT_SVC" | grep -qF "pb_boot_config" ||
		no "start_service() не зовёт pb_boot_config в boot-фазе"
	printf '%s\n' "$BOOT_CFG" | grep -qF "pb_relay_boot" ||
		no "boot-путь движка не применяет релей через pb_relay_boot"
	# (а) список MAC задан, ACL не встал: демон пакета (S50) поднимать нельзя
	reset_logs; reset_pppoe; RELAY_RUNNING=0
	cfg_relay_on "	list mac '02:00:00:00:00:05'"
	ACL_FAIL=1
	pb_boot_config
	assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" \
		"при отказе ACL включённой секции в /etc/config/pppoe нет"
	assert_has "$T/tmp/engine.log" "ACL не применён" "причина отказа записана в лог"
	assert_has "$T/tmp/engine.log" "секция снята из /etc/config/pppoe" "снятие секции объяснено в логе"
	assert_hasnt "$SVC_LOG" "relay start" "сервис из boot не поднимается"
	assert_eq "$RELAY_RUNNING" "0" "инстанс не поднят"
	# (б) сторож односторонности (карта S9) не встал: та же fail-closed логика
	reset_logs; reset_pppoe
	ACL_FAIL=0; GUARD_FAIL=1
	pb_boot_config
	assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" \
		"при отказе сторожа WAN включённой секции в /etc/config/pppoe нет"
	assert_has "$T/tmp/engine.log" "сторож односторонности не применён" "причина отказа сторожа в логе"
	assert_hasnt "$SVC_LOG" "relay start" "сервис из boot не поднимается и без сторожа"
	# (в) фильтры встали: секция остаётся и помечена, оба ruleset'а записаны до
	# S50 — демон поднимется уже с фильтрами (окна «демон без фильтров» нет)
	reset_logs; reset_pppoe
	GUARD_FAIL=0
	pb_boot_config
	assert_has "$T/etc/config/pppoe" "config pppoe_relay 'relay'" "при рабочих фильтрах секция на месте"
	assert_has "$T/etc/config/pppoe" "option enabled '1'" "секция включена — S50 поднимет демон"
	assert_has "$T/tmp/nft.script" "ether saddr != { 02:00:00:00:00:05 } drop" \
		"ACL записан до старта сервиса"
	assert_has "$T/tmp/nft.script" "add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } ether daddr != 02:00:00:00:00:aa drop" \
		"сторож WAN записан до старта сервиса"
	first_after "nft:guard" "nft:acl" && ok "в boot-пути сторож встаёт раньше ACL" ||
		no "в boot-пути сторож поставлен позже ACL (порядок из apply)"
	assert_hasnt "$SVC_LOG" "relay start" "сервис поднимают только S50/hotplug"
fi

step "R15 сторож односторонности: netdev-ingress на порту провайдера"
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=1
pb_relay_wan_guard_apply; GRC=$?
assert_eq "$GRC" "0" "сторож применён (rc=0)"
assert_has "$T/tmp/nft.script" "table netdev pppoe_relay_wan" "таблица netdev-семейства объявлена"
assert_count "$T/tmp/nft.script" "table netdev pppoe_relay_wan" 1 "объявление таблицы ровно одно (один батч)"
assert_has "$T/tmp/nft.script" "chain netdev pppoe_relay_wan ingress {" "цепочка ingress"
assert_has "$T/tmp/nft.script" 'type filter hook ingress device "eth0" priority filter; policy accept;' \
	"хук ingress привязан к порту провайдера"
assert_has "$T/tmp/nft.script" "flush chain netdev pppoe_relay_wan ingress" \
	"правило переписывается flush'ем в той же транзакции"
assert_has "$T/tmp/nft.script" \
	"add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } ether daddr != 02:00:00:00:00:aa drop" \
	"правило: PPPoE не на MAC порта провайдера — drop"
assert_hasnt "$NFT_LOG" "nft delete table netdev pppoe_relay_wan" \
	"таблица не удаляется перед созданием: окна без сторожа нет"
assert_has "$T/tmp/engine.log" "чужой PPPoE на eth0 отсекается" "установка сторожа отмечена в логе"

step "R16 порядок применения: сторож WAN раньше ACL и раньше сервиса"
reset_logs; reset_pppoe; cfg_relay_on "	list mac '02:00:00:00:00:05'"; RELAY_RUNNING=0
pb_relay_apply
first_after "nft:guard" "nft:acl" && ok "сторож ставится до ACL" ||
	no "ACL поставлен раньше сторожа (релей без сторожа WAN)"
before_first_svc "nft:guard" && ok "сторож ставится до старта сервиса" ||
	no "сервис поднят раньше сторожа"
before_first_svc "nft:acl" && ok "ACL ставится до старта сервиса" ||
	no "сервис поднят раньше ACL"

step "R17 секция релея односторонняя: серверная сторона — провайдер, клиентская — LAN"
reset_logs; reset_pppoe; cfg_relay_on
pb_relay_gen_conf
assert_has "$T/etc/config/pppoe" "list server_interface 'wan'" "server_interface — интерфейс порта провайдера"
assert_has "$T/etc/config/pppoe" "list client_interface 'lan'" "client_interface — клиентский мост"
assert_hasnt "$T/etc/config/pppoe" "both_interface" \
	"никаких both_interfaces: демон не должен принимать клиентов с обеих сторон (-B)"
# одна и та же опция не должна попасть в обе роли (иначе релей снова симметричен)
SRV="$(grep -oF "list server_interface '" "$T/etc/config/pppoe" | wc -l)"
CLI="$(grep -oF "list client_interface '" "$T/etc/config/pppoe" | wc -l)"
assert_eq "$SRV,$CLI" "1,1" "в секции ровно по одному server_interface и client_interface"

step "R18 fail-closed: без сторожа односторонности релей не поднимается"
# (а) netdev-семейство недоступно (ядро/утилита) — сторож не встал
reset_logs; reset_pppoe; RELAY_RUNNING=1
cfg_relay_on
GUARD_FAIL=1
pb_relay_apply; RC=$?
assert_eq "$RC" "1" "отказ виден по коду возврата (apply → 1)"
assert_has "$T/tmp/engine.log" "сторож односторонности не применён" "сбой сторожа отмечен в логе"
assert_hasnt "$SVC_LOG" "relay start" "сервис не поднят без сторожа"
assert_hasnt "$SVC_LOG" "relay reload" "сервис не перезапущен с нерабочим сторожем"
assert_has "$SVC_LOG" "relay stop" "работавший инстанс погашен"
assert_eq "$RELAY_RUNNING" "0" "инстанс не работает"
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" \
	"секция снята: штатный init (S50) демон не поднимет"
# (б) у порта провайдера нет MAC (устройства ещё нет) — тот же fail-closed
reset_logs; reset_pppoe
GUARD_FAIL=0
cfg_relay "" "	option enabled '1'
	option wan_if 'eth7'
	option lan_if 'br-lan'"
pb_relay_apply; RC=$?
assert_eq "$RC" "1" "без MAC порта apply тоже возвращает 1"
assert_has "$T/tmp/engine.log" "у eth7 нет MAC" "причина записана в лог"
assert_hasnt "$SVC_LOG" "relay start" "сервис не поднят без сторожа"
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" "секция не оставлена включённой"
# (в) починка: сторож встаёт — релей возвращается в работу
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=0
pb_relay_apply; RC=$?
assert_eq "$RC" "0" "после починки apply возвращает 0"
assert_eq "$RELAY_RUNNING" "1" "инстанс работает"
assert_has "$T/etc/config/pppoe" "config pppoe_relay 'relay'" "секция возвращена вместе со сторожем"

step "R19 дефолт выключен (карта S9): поставляемый конфиг и отсутствие опции"
reset_logs; reset_pppoe; RELAY_RUNNING=0
cfg_shipped
pb_relay_load
assert_eq "$PB_RELAY_ENABLED" "0" "в поставляемом конфиге релей выключен"
pb_relay_apply
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" "секция не создаётся (выключен)"
assert_hasnt "$SVC_LOG" "relay start" "сервис не поднимается"
assert_hasnt "$T/tmp/nft.script" "table netdev" "сторож не ставится"
cfg_relay "" "	# option enabled отсутствует
	option wan_if 'eth0'
	option lan_if 'br-lan'"
pb_relay_load
assert_eq "$PB_RELAY_ENABLED" "0" "без опции enabled релей тоже выключен (умолчание движка)"
pb_relay_gen_conf
assert_hasnt "$T/etc/config/pppoe" "config pppoe_relay" "секция не появляется без явного enabled=1"
# явное включение значением-синонимом (yes/true/on — как config_get_bool)
cfg_relay "" "	option enabled 'yes'
	option wan_if 'eth0'
	option lan_if 'br-lan'"
pb_relay_load
assert_eq "$PB_RELAY_ENABLED" "1" "enabled='yes' включает релей (семантика config_get_bool)"

step "R20 сторож переприменяется одной транзакцией и не накапливает правила"
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=1
pb_relay_wan_guard_apply
pb_relay_wan_guard_apply
LAST="$(awk '/^### batch /{n++} {b[n]=b[n] $0 "\n"} END{printf "%s", b[n]}' "$T/tmp/nft.script")"
N_RULE="$(printf '%s\n' "$LAST" | grep -cF 'add rule netdev pppoe_relay_wan ingress')"
assert_eq "$N_RULE" "1" "в последнем батче правило ровно одно (flush + add, а не накопление)"
N_BATCH="$(grep -c '^### batch ' "$T/tmp/nft.script")"
assert_eq "$N_BATCH" "2" "два применения — два батча (переприменение не холостое и не дублирующее)"
# (в рабочем пути таблица не удаляется ни разу)
assert_hasnt "$NFT_LOG" "nft delete table netdev pppoe_relay_wan" "рабочий путь таблицу не удаляет"

step "R21 (S10) сторож пропускает MAC spoof-сессий и перегенерируется при правке привязок"
# Коллизия карт S9+S10: PPPoE-кадры spoof-сессии адресованы MAC клиента, а не
# порту — сторож обязан их пропускать, иначе включённый релей рвёт spoof-сессию.
reset_logs; reset_pppoe; cfg_relay_on; RELAY_RUNNING=1
cat >>"$T/etc/config/pppoe-bridge" <<'EOF'

config session 'wan1'
	option username 'login1@provider'
	option password 'secret1'
	option enabled '1'
	option client_mac_mode '1'

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'
EOF
mkdir -p "$T/sys/class/net/br-lan" "$T/sys/class/net/eth1"
printf '02:00:00:00:00:cc\n' >"$T/sys/class/net/br-lan/address"
printf '02:00:00:00:00:dd\n' >"$T/sys/class/net/eth1/address"
pb_relay_wan_guard_apply
assert_has "$T/tmp/nft.script" \
	"ether daddr != { 02:00:00:00:00:aa, 02:00:00:00:00:05 } drop" \
	"набор пропуска: MAC порта + MAC spoof-клиента"
assert_count "$T/tmp/nft.script" "add rule netdev pppoe_relay_wan ingress" 1 \
	"правило сторожа ровно одно (набор, а не второе правило)"
# смена MAC привязки — набор перегенерируется в той же транзакции
sed -i "s/option mac '02:00:00:00:00:05'/option mac '02:00:00:00:00:07'/" "$T/etc/config/pppoe-bridge"
reset_logs
pb_relay_wan_guard_apply
assert_has "$T/tmp/nft.script" "{ 02:00:00:00:00:aa, 02:00:00:00:00:07 }" \
	"после смены привязки в наборе новый MAC"
assert_hasnt "$T/tmp/nft.script" "02:00:00:00:00:05" "старого MAC в наборе нет"
# режим выключили — прежняя форма правила (только MAC порта)
sed -i "/client_mac_mode/d" "$T/etc/config/pppoe-bridge"
reset_logs
pb_relay_wan_guard_apply
assert_has "$T/tmp/nft.script" \
	"add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } ether daddr != 02:00:00:00:00:aa drop" \
	"без spoof-сессий — правило по одному MAC порта"
# spoof-сессия с негодной привязкой (MAC порта) в набор не попадает: сессии нет
sed -i "s/option mac '02:00:00:00:00:07'/option mac '02:00:00:00:00:aa'/" "$T/etc/config/pppoe-bridge"
sed -i "/^config session 'wan1'\$/,/^\$/ s/^\toption enabled '1'\$/\toption enabled '1'\n\toption client_mac_mode '1'/" "$T/etc/config/pppoe-bridge"
reset_logs
pb_relay_wan_guard_apply
assert_has "$T/tmp/nft.script" \
	"ether daddr != 02:00:00:00:00:aa drop" \
	"отказ валидации (MAC порта) не расширяет набор пропуска"

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL (каталог прогона $T)"
[ "$FAIL" = 0 ]
