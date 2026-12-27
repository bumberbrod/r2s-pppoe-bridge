#!/bin/bash
# tests/procd-doctor-test.sh — procd-обвязка движка и диагностика отказов
# (карта S8). Хостовый прогон без устройства.
#
# Что проверяется:
#   P1  init.d/pppoe-bridge — procd-сервис: USE_PROCD=1, START=18/STOP=87,
#       хуки start_service/stop_service/reload_service/status_service, boot()
#       уходит в procd-start, service_triggers подписан на config.change
#       пакета pppoe-bridge и НЕ подписан на network (петли нет); там же —
#       сверка мока с настоящими /etc/rc.common и /lib/functions/procd.sh из
#       дерева образа (если оно есть): имена функций, вызов service_triggers
#       на закрытии сервиса и формула команды триггера;
#   P2  эмуляция procd-окружения (мок rc.common + procd.sh): `boot` регистрирует
#       сервис и триггер, команда триггера — /etc/init.d/pppoe-bridge reload,
#       триггер ровно один; boot-фаза (S18) только раскладывает конфигурацию —
#       сеть и firewall не перезагружаются (netifd в этот момент ещё не поднят);
#   P2б мутант: без service_triggers триггер в сервисе не появляется — сторож
#       P2 умеет краснеть (проверка не тавтологична);
#   P3  прогон команды триггера (эмуляция «Save & Apply» в LuCI): сессия,
#       добавленная в конфиг после старта, раскладывается в /etc/config/network
#       и сеть перезагружается — без ручной команды на устройстве;
#   P3б/P3в (карта S10): «Save & Apply» и boot-путь раскладывают macvlan
#       (config device type macvlan, MAC клиента, pppoe на pvmacN) и
#       перезапускают сессию при смене MAC привязки (ifdown → ifup);
#   P4  остальные команды: stop (полная чистка + снятие сервиса в procd),
#       apply (применение без перезагрузки сети), status (сводка движка);
#   D1  `doctor`: нет сессий / отказ аутентификации / BRAS не отвечает —
#       сводка (сессии, привязки с арендами, релей) и человекочитаемая причина
#       с подсказкой; текст причины берётся из паузы повтора, если она есть;
#       плюс карта S12: `doctor` называет причину отказа настройки входящего
#       форвардинга (невалидный inbound_mode / порт) и перечисляет порты в
#       режиме ports;
#   D2  разбор причины в движке (pb_diag_token, awk) и в rpcd-плагине
#       (diag_token, ucode) даёт ОДИН токен на одних образцах лога — в вебе и
#       в SSH админ не увидит разных причин; там же — правило «ключи в одной
#       строке»: dnsmasq в одной строке, error в другой — это не «dnsmasq»;
#   A1  proxy_arp=0: умолчание движка и согласованность с формой LuCI и
#       rpcd-плагином; без опции в конфиге движок не пишет sysctl proxy_arp,
#       с явным '1' — пишет (живая приёмка 15.10.2026: decline-цикл клиента).
#
# Оговорка об эмуляции (важно для приёмки): procd на хосте нет. Прогон
# воспроизводит ровно те ветки rc.common/procd.sh, от которых зависит обвязка
# (см. мок в P2 и сверку с исходниками образа в P1), и НЕ проверяет поведение
# самого procd/ubus на устройстве — это дело живой приёмки (правка сессии в
# LuCI + «Save & Apply»).
#
# Запуск: tests/procd-doctor-test.sh
# Требуется: python3 (моки), sh, awk. ucode (хостовая сборка из дерева образа)
# нужен для D2, без него эта проверка — SKIP.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
INITD_SRC="$REPO/files/etc/init.d/pppoe-bridge"
UC="$REPO/luci-app-pppoe-bridge/root/usr/share/rpcd/ucode/pppoe-bridge.uc"
MOCK="python3 $HERE/mocks/mockctl.py"
T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/procd-doctor-test.XXXXXX")}"
export BUILD_ROOT="${BUILD_ROOT:-$HOME/openwrt-r2s-build}"

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

assert_eq() {
	if [ "$1" = "$2" ]; then ok "$3"; else
		no "$3 (получено: '$1', ожидалось: '$2')"
	fi
}
assert_has() {
	if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else
		no "$3 (в $1 нет '$2')"
		sed 's/^/       | /' "$1" 2>/dev/null | head -12
	fi
}
assert_hasnt() {
	if grep -qF -- "$2" "$1" 2>/dev/null; then
		no "$3 (в $1 всё ещё есть '$2')"
		grep -nF -- "$2" "$1" | head -5 | sed 's/^/       | /'
	else ok "$3"; fi
}
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else
		no "$3 (в выводе нет '$2')"
	fi
}
assert_stream_hasnt() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then
		no "$3 (в выводе всё ещё есть '$2')"
	else ok "$3"; fi
}

rm -rf "$T"
mkdir -p "$T/etc/config" "$T/etc/init.d" "$T/tmp" "$T/bin" "$T/ubus" "$T/sys/class/net"

# --- окружение движка: пути — в фикстуру, сервисы — в лог -------------------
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
export PB_RELAY_SVC="$T/bin/relay-svc"
: >"$PB_RELAY_SVC"; chmod +x "$PB_RELAY_SVC"
export PB_RELAY_CONF="pppoe"
mkdir -p "$PB_STATE_DIR"
# Фикстура MAC портов для сторожа односторонности релея (карта S9):
# без неё pb_relay_boot не ставит сторож и снимает секцию (fail-closed) —
# как в tests/relay-test.sh.
mkdir -p "$PB_IFACE_DIR/eth0" "$PB_IFACE_DIR/br-lan"
printf '02:00:00:00:00:aa\n' >"$PB_IFACE_DIR/eth0/address"
printf '02:00:00:00:00:bb\n' >"$PB_IFACE_DIR/br-lan/address"

SVC_LOG="$T/tmp/services.log"
UBUS_LOG="$T/tmp/netifd.log"
SYSCTL_LOG="$T/tmp/sysctl.log"
PROCD_LOG="$T/tmp/procd.log"
LOGFILE="$T/tmp/logread.txt"
: >"$SVC_LOG"; : >"$UBUS_LOG"; : >"$SYSCTL_LOG"; : >"$PROCD_LOG"; : >"$LOGFILE"

# ===================== P1. Статика init.d и сверка с образом ================
step "P1 procd-обвязка init.d: ключи, хуки, триггер"

assert_has "$INITD_SRC" 'USE_PROCD=1' "init.d — procd-сервис (USE_PROCD=1)"
assert_has "$INITD_SRC" 'START=18' "порядок загрузки: S18 (до netifd S20)"
assert_has "$INITD_SRC" 'STOP=87' "порядок остановки: K87"
for fn in start_service stop_service reload_service status_service service_triggers boot; do
	if grep -qE "^$fn\(\) \{" "$INITD_SRC"; then ok "хук $fn() объявлен"; else no "в init.d нет $fn()"; fi
done
assert_has "$INITD_SRC" "procd_add_reload_trigger 'pppoe-bridge'" \
	"триггер: config.change пакета pppoe-bridge (кнопка «Save & Apply»)"
assert_hasnt "$INITD_SRC" "procd_add_reload_trigger 'network'" \
	"network не подписан: секции pppoe движок генерирует сам (петли нет)"
assert_eq "$(grep -cE "^[[:space:]]*procd_add_reload_trigger '" "$INITD_SRC")" "1" \
	"ровно один procd_add_reload_trigger в init.d (комментарии не считаем)"
# boot-фаза: rcS зовёт S-симлинк с аргументом boot, а procd-ветка rc.common
# переопределяет start() — значит «фаза» передаётся флагом, иначе загрузка
# делала бы reload сети до старта netifd.
assert_has "$INITD_SRC" 'PB_BOOT_PHASE=1 start' "boot() идёт через procd-start с флагом boot-фазы"
assert_has "$INITD_SRC" 'pb_boot_config' "boot-путь раскладывает конфигурацию (pb_boot_config)"
assert_has "$LIB" 'pb_boot_config()' "pb_boot_config объявлена в движке"
assert_has "$LIB" 'pb_relay_boot' "boot-путь применяет релей (ACL до S50)"
assert_has "$INITD_SRC" 'pb_doctor' "команда doctor подключена к движку"
# Команды остались те же: status/reload/stop даёт procd-ветка rc.common
# (status_service/reload_service/stop_service), apply и doctor — наши EXTRA_COMMANDS.
assert_has "$INITD_SRC" 'EXTRA_COMMANDS="apply doctor"' \
	"apply и doctor объявлены как дополнительные команды"
RC_COMMON="$BUILD_ROOT/openwrt/package/base-files/files/etc/rc.common"
if [ -f "$RC_COMMON" ]; then
	assert_has "$RC_COMMON" 'extra_command "status" "Service status"' \
		"status объявляет procd-ветка rc.common (команда не потеряна)"
	assert_has "$RC_COMMON" 'ALL_COMMANDS="${ALL_COMMANDS} ${EXTRA_COMMANDS}"' \
		"rc.common подмешивает EXTRA_COMMANDS в список команд (apply/doctor доступны)"
else
	skip "rc.common из дерева сборки не найден — список команд не сверен"
fi

# Сверка мока с настоящими rc.common/procd.sh: если дерево сборки есть, берём
# файлы оттуда — мок обязан повторять именно их, а не наши представления.
RC_COMMON="$BUILD_ROOT/openwrt/package/base-files/files/etc/rc.common"
PROCD_SH="$(ls "$BUILD_ROOT"/openwrt/package/system/procd/files/procd.sh 2>/dev/null | head -n1)"
if [ -f "$RC_COMMON" ] && [ -n "$PROCD_SH" ] && [ -f "$PROCD_SH" ]; then
	ok "исходники образа найдены: $(basename "$RC_COMMON"), $(basename "$PROCD_SH")"
	assert_has "$RC_COMMON" 'start() {' "rc.common: procd-start"
	assert_has "$RC_COMMON" 'rc_procd start_service' "rc.common: start → rc_procd start_service"
	assert_has "$RC_COMMON" 'stop_service "$@"' "rc.common: stop → stop_service"
	assert_has "$RC_COMMON" 'type reload_service' "rc.common: reload → reload_service (иначе start)"
	assert_has "$RC_COMMON" 'type status_service' "rc.common: status → status_service (иначе procd-status)"
	assert_has "$PROCD_SH" 'service_triggers' "procd.sh: service_triggers зовётся при закрытии сервиса"
	assert_has "$PROCD_SH" '/etc/init.d/$name reload' "procd.sh: команда триггера — /etc/init.d/<имя> reload"
	assert_has "$PROCD_SH" '_procd_add_config_trigger "config.change"' "procd.sh: тип события config.change"
else
	skip "дерева сборки нет — сверка мока с rc.common/procd.sh пропущена"
fi

# ===================== P2. Эмуляция procd-окружения ========================
step "P2 мок procd: регистрация сервиса, триггер, boot-фаза"

# Копия init.d: единственная правка — путь к common.sh (на устройстве это
# /usr/lib/pppoe-bridge/common.sh). Сторож подмены — сразу после sed.
INITS="$T/etc/init.d/pppoe-bridge"
sed "s#^\. /usr/lib/pppoe-bridge/common.sh\$#. \"$LIB\"#" "$INITD_SRC" >"$INITS"
chmod 755 "$INITS"
diff "$INITD_SRC" "$INITS" >"$T/initd.diff" 2>&1 || true
assert_eq "$(grep -c '^[<>]' "$T/initd.diff")" "2" \
	"копия init.d отличается от репозитория ровно одной строкой (путь common.sh)"

# --- мок procd-окружения -----------------------------------------------------
# Фрагменты настоящих rc.common/procd.sh (сверены в P1):
#   rc_procd()      { procd_open_service "<имя>" "$initscript"; "$@"; procd_close_service; }
#   start()         { rc_procd start_service "$@"; }
#   stop()          { procd_lock; stop_service; procd_kill "<имя>"; }
#   reload()        { type reload_service && reload_service || start; }
#   status()        { type status_service && status_service || _procd_status; }
#   procd_close_service → service_triggers → ubus call service set
#   _procd_add_reload_trigger → config.change + "/etc/init.d/<имя> reload"
procd_lock() { :; }
procd_open_service() {
	printf 'service name=%s script=%s\n' "$1" "${2:-}" >>"$PROCD_LOG"
}
procd_close_service() {
	if type service_triggers >/dev/null 2>&1; then service_triggers; fi
	printf 'registered method=%s\n' "${1:-set}" >>"$PROCD_LOG"
}
procd_add_reload_trigger() {
	local file name
	name="$(basename "$(readlink -f "$INITS" 2>/dev/null || echo "$INITS")")"
	for file in "$@"; do
		printf 'trigger type=config.change package=%s run_script=/etc/init.d/%s reload\n' \
			"$file" "$name" >>"$PROCD_LOG"
	done
}
procd_open_instance() { printf 'instance %s\n' "${1:-}" >>"$PROCD_LOG"; }
procd_close_instance() { :; }
procd_set_param() { printf 'param %s\n' "${1:-}" >>"$PROCD_LOG"; }
procd_kill() { printf 'kill service=%s instance=%s\n' "$1" "${2:-}" >>"$PROCD_LOG"; }
procd_running() { return 1; }

# Действия rc.common — объявлены ДО source init.d, как в настоящем rc.common
# (поэтому boot() из init.d перекрывает это умолчание, а start() — нет: procd-ветка
# rc.common переопределяет его уже ПОСЛЕ подключения скрипта).
rc_procd() {
	local method=set
	[ -n "${2:-}" ] && method=add
	procd_open_service "$(basename "$(readlink -f "$INITS" 2>/dev/null || echo "$INITS")")" "$INITS"
	"$@"
	procd_close_service "$method"
}
start() { rc_procd start_service "$@"; }
stop() { procd_lock; stop_service "$@"; procd_kill "$(basename "$INITS")" "${1:-}"; }
reload() {
	if type reload_service >/dev/null 2>&1; then procd_lock; reload_service "$@"; else start; fi
}
status() {
	if type status_service >/dev/null 2>&1; then status_service "$@"; else echo 'active with no instances'; fi
}
boot() { start "$@"; }

# shellcheck disable=SC1090
. "$INITS"

# --- подмена внешних команд движка (после source: common.sh их переопределил) --
pb_run_uci() { $MOCK uci "$@"; }
pb_run_ip() { $MOCK ip "$@"; }
pb_jsonfilter() { $MOCK jsonfilter "$@"; }
# nft: скрипт ACL пишем в файл (тест его читает), состояние отдаём моку — как в
# tests/relay-test.sh.
pb_run_nft() {
	if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
		cat >"$T/tmp/nft.script"
		$MOCK nft -f "$T/tmp/nft.script"
	else
		echo "nft $*" >>"$T/tmp/nft.log"
		$MOCK nft "$@"
	fi
}
pb_svc_dnsmasq() { echo "dnsmasq $*" >>"$SVC_LOG"; }
pb_svc_network_reload() { echo "network reload" >>"$SVC_LOG"; }
pb_svc_firewall_reload() { echo "firewall reload" >>"$SVC_LOG"; }
pb_sysctl_set() { echo "$1=$2" >>"$SYSCTL_LOG"; }
pb_run_logread() { cat "$LOGFILE" 2>/dev/null; }
RELAY_RUNNING=0
pb_svc_relay() {
	echo "relay $*" >>"$SVC_LOG"
	case "${1:-}" in
		running) [ "$RELAY_RUNNING" = 1 ]; return $? ;;
		start | reload) RELAY_RUNNING=1 ;;
		stop) RELAY_RUNNING=0 ;;
	esac
	return 0
}
pb_run_ubus() {	# $1=call $2=network.interface.<имя> $3=метод (status|up|down)
	local iface="${2#network.interface.}" method="${3:-status}"
	case "$method" in
	up | down) echo "netifd $method $iface" >>"$UBUS_LOG"; return 0 ;;
	esac
	[ -f "$T/ubus/$iface.json" ] || return 1
	cat "$T/ubus/$iface.json"
}

do_action() {	# <действие> [аргументы] — что делает финальная строка rc.common
	local action="$1"; shift
	case "$action" in
	boot | start | stop | reload | status | apply | doctor | running) "$action" "$@" ;;
	*) echo "мок: неизвестное действие '$action'" >&2; return 1 ;;
	esac
}

ubus_set() {	# $1=сессия $2=ip $3=dns — состояние «поднятой» сессии для мока netifd
	local dns_json="[]"
	[ -n "${3:-}" ] && dns_json="[\"$(printf '%s' "$3" | sed 's/,/","/g')\"]"
	cat >"$T/ubus/$1.json" <<EOF
{"interface":"$1","up":true,"autostart":true,"l3_device":"pppoe-$1","ipv4-address":[{"address":"$2","mask":32,"peer":"100.64.0.1"}],"dns-server":$dns_json}
EOF
	mkdir -p "$PB_IFACE_DIR"
	: >"$PB_IFACE_DIR/pppoe-$1"
}

reset_logs() { : >"$SVC_LOG"; : >"$UBUS_LOG"; : >"$SYSCTL_LOG"; : >"$PROCD_LOG"; }

# Конфигурация движка: секция settings + релей (с ACL по MAC) + сессия из примера.
cfg_base() {
	cat >"$PB_CONFIG" <<'EOF'
config settings 'settings'
	option wan_device 'eth0'
	option lan_device 'br-lan'
	option mtu '1492'

config relay 'relay'
	option enabled '1'
	list mac '02:00:00:00:00:05'

config session 'wan1'
	option username 'first@isp'
	option password 'pw1'
	option enabled '1'

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'
EOF
	cp "$REPO/files/etc/config/network" "$PB_FILE_NETWORK"
	cp "$REPO/files/etc/config/firewall" "$PB_FILE_FIREWALL"
	printf '# конфигурация pppoe-server/pppoe-relay (пакет rp-pppoe)\n' >"$T/etc/config/pppoe"
	rm -f "$PB_STATE_DIR"/session.* "$PB_STATE_DIR"/redial.*
}

reset_logs; cfg_base
do_action boot >"$T/boot.out" 2>&1 || no "boot завершился с ошибкой: $(head -3 "$T/boot.out" | tr '\n' ' ')"

assert_has "$PROCD_LOG" 'service name=pppoe-bridge' "сервис зарегистрирован под именем пакета"
assert_has "$PROCD_LOG" 'registered method=set' "регистрация — через service set (как в procd.sh)"
assert_has "$PROCD_LOG" 'trigger type=config.change package=pppoe-bridge run_script=/etc/init.d/pppoe-bridge reload' \
	"триггер config.change с командой reload зарегистрирован"
assert_eq "$(grep -c '^trigger ' "$PROCD_LOG")" "1" "триггер ровно один (network не подписан)"
assert_has "$T/etc/config/network" "proto 'pppoe'" "boot-фаза разложила сессию в /etc/config/network"
assert_hasnt "$SVC_LOG" 'network reload' "boot-фаза НЕ перезагружает сеть (netifd ещё не поднят)"
assert_hasnt "$SVC_LOG" 'firewall reload' "boot-фаза НЕ перезагружает firewall"
assert_has "$T/etc/config/pppoe" "config pppoe_relay 'relay'" \
	"boot-фаза разложила секцию релея (S50 поднимет демон уже с конфигурацией)"
assert_has "$T/tmp/nft.script" 'ether saddr != { 02:00:00:00:00:05 } drop' \
	"ACL релея записан до старта демона (fail-closed, S6)"

# Карты S12/S15: boot-фаза (S18, до firewall) приводит /etc/config/firewall к
# политике привязок. Правила входящих ставятся на ifup (нужен IP клиента),
# поэтому на boot их нет; статический транзит wan→lan и правила прежней схемы
# inbound_N движок снимает — иначе зонный транзит перекрыл бы политику привязки.
reset_logs; cfg_base
{
	printf "\nconfig forwarding 'wan_lan'\n\toption src 'wan'\n\toption dest 'lan'\n"
	printf "\nconfig rule 'inbound_1'\n\toption src 'wan'\n\toption dest 'lan'\n\toption dest_port '8080'\n\toption target 'ACCEPT'\n"
} >>"$PB_FILE_FIREWALL"
do_action boot >"$T/boot-inbound.out" 2>&1 || no "boot (S15) завершился с ошибкой"
assert_hasnt "$PB_FILE_FIREWALL" "config forwarding 'wan_lan'" "boot: статический транзит wan_lan снят (S15)"
assert_hasnt "$PB_FILE_FIREWALL" "config rule 'inbound_1'" "boot: правило старой схемы inbound_1 снято"
assert_hasnt "$PB_FILE_FIREWALL" "config rule 'inb_" "boot: правил привязок нет — сессия ещё не поднята (правило ставится на ifup)"
assert_hasnt "$SVC_LOG" 'firewall reload' "boot: firewall не перезагружается (fw4 ещё не поднят)"

# ===================== P2б. Мутант: триггер без service_triggers ============
step "P2б мутант: без service_triggers триггер не появляется"

MUTANT="$T/etc/init.d/mutant"
python3 - "$INITS" "$MUTANT" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
out, n = re.subn(r"^service_triggers\(\) \{.*?^\}\n", "service_triggers() {\n\t:\n}\n",
                 src, flags=re.S | re.M)
assert n == 1, 'service_triggers не найден в init.d'
open(sys.argv[2], 'w', encoding='utf-8').write(out)
PY
if [ -s "$MUTANT" ]; then
	ok "мутант собран (service_triggers пустой)"
else
	no "мутанта собрать не удалось"
fi
(
	INITS="$MUTANT"
	PROCD_LOG="$T/tmp/procd-mutant.log"
	: >"$PROCD_LOG"
	export PROCD_LOG
	# shellcheck disable=SC1090
	. "$MUTANT"
	do_action boot >/dev/null 2>&1
)
assert_eq "$(grep -c '^trigger ' "$T/tmp/procd-mutant.log")" "0" \
	"мутант: триггера нет — сторож P2 краснеет, когда подписку убирают"

# ===================== P3. Команда триггера = «Save & Apply» ===============
step "P3 команда триггера применяет правку конфигурации (эмуляция Save & Apply)"

TRIGGER_CMD="$(sed -n 's/^trigger .* run_script=\(.*\)$/\1/p' "$PROCD_LOG" | head -n1)"
assert_eq "$TRIGGER_CMD" "/etc/init.d/pppoe-bridge reload" "команда триггера — reload init.d движка"
TRIGGER_PATH="$(printf '%s' "$TRIGGER_CMD" | awk '{print $1}')"
TRIGGER_ACTION="$(printf '%s' "$TRIGGER_CMD" | awk '{print $NF}')"
assert_eq "$TRIGGER_ACTION" "reload" "действие из команды триггера разбирается (reload)"
if [ -x "$REPO/files/etc/init.d/pppoe-bridge" ] && [ "$(basename "$TRIGGER_PATH")" = "$(basename "$INITD_SRC")" ]; then
	ok "на устройстве путь из команды разрешается в наш init.d (файл есть и исполняем)"
else
	no "команда триггера не указывает на init.d движка ($TRIGGER_PATH)"
fi

# Правка конфигурации «в LuCI»: новая сессия + привязка к ней.
reset_logs
printf "\nconfig session 'wan3'\n\toption username 'third@isp'\n\toption password 'pw3'\n\nconfig binding\n\toption mac '02:00:00:00:00:07'\n\toption session 'wan3'\n" >>"$PB_CONFIG"
ubus_set wan3 203.0.113.9 198.51.100.53
do_action "$TRIGGER_ACTION" >"$T/reload.out" 2>&1 ||
	no "reload по триггеру завершился с ошибкой: $(head -3 "$T/reload.out" | tr '\n' ' ')"

assert_has "$T/etc/config/network" "config interface 'wan3'" \
	"новая сессия разложена в /etc/config/network по триггеру"
assert_has "$SVC_LOG" 'network reload' "триггер перезагрузил сеть (netifd подхватил сессию)"
assert_has "$PB_LOG_FILE" 'wan3' "применение новой сессии отражено в логе движка"
assert_has "$T/tmp/dnsmasq.clients.d/pppoe-bridge.conf" '02:00:00:00:00:07' \
	"привязка новой сессии разложена в выдачи клиентского сегмента"

# ===================== P3б. S10: макvlan через тот же триггер ===============
step "P3б MAC клиента на WAN (S10): Save & Apply раскладывает macvlan и перезапускает сессию"
# Оба пути правки (LuCI Save & Apply → procd-триггер, vim + reload) идут через
# pb_reload_config — проверяем именно триггерную команду.
reset_logs; cfg_base
mkdir -p "$PB_IFACE_DIR/eth0" "$PB_IFACE_DIR/eth1"
printf '02:00:00:00:00:aa\n' >"$PB_IFACE_DIR/eth0/address"
printf '02:00:00:00:00:ab\n' >"$PB_IFACE_DIR/eth1/address"
do_action boot >/dev/null 2>&1
# «в LuCI включили client_mac_mode» и нажали Save & Apply
sed -i "/^config session 'wan1'\$/,/^\$/ s/^\toption enabled '1'\$/\toption enabled '1'\n\toption client_mac_mode '1'/" "$PB_CONFIG"
: >"$UBUS_LOG"; : >"$SVC_LOG"
do_action "$TRIGGER_ACTION" >"$T/spoof.out" 2>&1 ||
	no "reload по триггеру (spoof) завершился с ошибкой: $(head -3 "$T/spoof.out" | tr '\n' ' ')"
assert_has "$T/etc/config/network" "config device 'pvmac1'" \
	"триггер разложил config device macvlan (pvmac1)"
assert_has "$T/etc/config/network" "option macaddr '02:00:00:00:00:05'" \
	"macvlan получил MAC привязанного клиента"
assert_eq "$($MOCK uci -q get network.wan1.device)" "pvmac1" "сессия wan1 поднимается на pvmac1"
assert_has "$SVC_LOG" 'network reload' "сеть перезагружена (netifd создаст macvlan)"
assert_has "$UBUS_LOG" 'netifd up wan1' "сессия набрана заново после включения режима"
# смена MAC привязки: сессия опускается ДО перегенерации и поднимается ПОСЛЕ
sed -i "s/^\toption mac '02:00:00:00:00:05'\$/\toption mac '02:00:00:00:00:07'/" "$PB_CONFIG"
: >"$UBUS_LOG"
do_action "$TRIGGER_ACTION" >/dev/null 2>&1 || no "reload по триггеру (смена MAC) завершился с ошибкой"
assert_has "$T/etc/config/network" "option macaddr '02:00:00:00:00:07'" "macvlan перегенерён на новый MAC"
assert_eq "$(grep -c 'netifd down wan1' "$UBUS_LOG")" 1 "сессия опущена (MAC macvlan не меняется на живом линке)"
assert_eq "$(grep -c 'netifd up wan1' "$UBUS_LOG")" 1 "сессия поднята заново"
DOWN_LINE="$(grep -n 'netifd down wan1' "$UBUS_LOG" | cut -d: -f1)"
UP_LINE="$(grep -n 'netifd up wan1' "$UBUS_LOG" | cut -d: -f1)"
if [ -n "$DOWN_LINE" ] && [ -n "$UP_LINE" ] && [ "$DOWN_LINE" -lt "$UP_LINE" ]; then
	ok "порядок: ifdown раньше ifup"
else
	no "порядок ifdown/ifup нарушен ($DOWN_LINE/$UP_LINE)"
fi

# ===================== P3в. S10: boot-путь раскладывает macvlan ============
step "P3в MAC клиента на WAN (S10): boot-фаза (S18) раскладывает macvlan до netifd"
# Загрузка: конфигурация уже содержит client_mac_mode — секция device и pppoe
# на pvmacN обязаны появиться в boot-фазе (до S20), иначе netifd поднял бы
# сессию на порту провайдера.
reset_logs; cfg_base
sed -i "/^config session 'wan1'\$/,/^\$/ s/^\toption enabled '1'\$/\toption enabled '1'\n\toption client_mac_mode '1'/" "$PB_CONFIG"
rm -f "$PB_FILE_NETWORK"; cp "$REPO/files/etc/config/network" "$PB_FILE_NETWORK"
do_action boot >/dev/null 2>&1 || no "boot-фаза завершилась с ошибкой"
assert_has "$PB_FILE_NETWORK" "config device 'pvmac1'" "boot: секция config device macvlan разложена"
assert_has "$PB_FILE_NETWORK" "option macaddr '02:00:00:00:00:05'" "boot: MAC клиента в устройстве"
assert_eq "$($MOCK uci -q get network.wan1.device)" "pvmac1" "boot: сессия на pvmac1"
assert_hasnt "$SVC_LOG" 'network reload' "boot: сеть не перезагружается (netifd ещё не поднят)"

# ===================== P4. stop / apply / status ===========================
step "P4 команды stop/apply/status"

reset_logs; cfg_base; do_action boot >/dev/null 2>&1
ubus_set wan1 198.51.100.5 203.0.113.53
# apply: без перезагрузки сети, состояние сессии применяется повторно
: >"$SVC_LOG"
do_action apply >"$T/apply.out" 2>&1 || no "apply завершился с ошибкой"
assert_hasnt "$SVC_LOG" 'network reload' "apply не перезагружает сеть"
OUT="$(do_action status 2>&1)"
assert_stream_has "$OUT" 'wan_device: eth0' "status печатает сводку движка (status_service → pb_status)"
assert_stream_has "$OUT" 'wan1' "status показывает сессию"

# stop: полная чистка + сервис снимается из procd
: >"$SVC_LOG"
do_action stop >"/dev/null" 2>&1 || no "stop завершился с ошибкой"
assert_has "$SVC_LOG" 'relay stop' "stop гасит релей"
assert_has "$SVC_LOG" 'dnsmasq stop clients' "stop снимает клиентский сегмент dnsmasq"
assert_has "$PROCD_LOG" 'kill service=pppoe-bridge' "stop снимает сервис из procd (procd_kill)"

# ===================== D1. doctor: сценарии ===============================
step "D1 doctor: нет сессий / auth-fail / timeout"

# (1) нет сессий, лог пуст
reset_logs
{
	printf "config settings 'settings'\n\toption wan_device 'eth0'\n"
	printf "config relay 'relay'\n\toption enabled '1'\n"
} >"$PB_CONFIG"
: >"$LOGFILE"
OUT="$(do_action doctor 2>&1)"
assert_stream_has "$OUT" 'диагностика PPPoE-моста' "doctor печатает сводку"
assert_stream_has "$OUT" 'сессии:' "doctor перечисляет сессии"
assert_stream_has "$OUT" 'привязки и аренды клиентов:' "doctor показывает привязки и аренды"
assert_stream_has "$OUT" 'релей (S6):' "doctor показывает состояние релея"
assert_stream_has "$OUT" 'явного отказа в последних строках лога нет' \
	"нет отказов — причина формулируется как «отказа нет»"
assert_stream_has "$OUT" 'журнал недоступен' "пустой лог отмечен словами, а не молчанием"

# (2) отказ аутентификации: пауза повтора auth + строки pppd
reset_logs; cfg_base
mkdir -p "$PB_STATE_DIR"
printf 'REDIAL_FAILS=2\nREDIAL_REASON=auth\nREDIAL_DELAY=600\nREDIAL_UNTIL=%s\n' \
	"$(( $(date +%s) + 500 ))" >"$PB_STATE_DIR/redial.wan1"
printf '%s 02:00:00:00:00:05 198.51.100.5 client\n' "$(( $(date +%s) + 95 ))" >"$PB_DNSMASQ_LEASES"
cat >"$LOGFILE" <<'EOF'
Fri Oct 16 19:00:01 2026 daemon.notice pppoe-bridge: сессия wan1: пауза 600 с перед повтором (auth, попытка 2)
Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed
Fri Oct 16 19:00:02 2026 daemon.notice dnsmasq-dhcp[2500]: DHCPOFFER(br-lan) 198.51.100.5 02:00:00:00:00:05
Fri Oct 16 19:00:03 2026 user.notice unrelated: строка без наших тегов
EOF
OUT="$(do_action doctor 2>&1)"
assert_stream_has "$OUT" 'неверный логин/пароль' "auth-fail: причина названа человекочитаемо"
assert_stream_has "$OUT" 'Сессии PPPoE' "auth-fail: подсказка отправляет к вкладке сессий"
assert_stream_has "$OUT" 'down: пауза auth' "auth-fail: состояние сессии — пауза с причиной"
assert_stream_has "$OUT" '198.51.100.5 (осталось' "auth-fail: аренда клиента показана"
assert_stream_has "$OUT" 'PAP authentication failed' "auth-fail: строки лога показаны"
assert_stream_hasnt "$OUT" 'строка без наших тегов' "логи фильтруются по тегам движка"

# (3) BRAS не отвечает: паузы нет, причина — из лога
reset_logs; cfg_base; rm -f "$PB_STATE_DIR"/redial.*
cat >"$LOGFILE" <<'EOF'
Fri Oct 16 19:10:00 2026 daemon.notice pppd[2201]: LCP: timeout sending Config-Requests
Fri Oct 16 19:10:01 2026 daemon.notice pppd[2201]: Connection terminated.
EOF
OUT="$(do_action doctor 2>&1)"
assert_stream_has "$OUT" 'BRAS не отвечает' "timeout: причина названа человекочитаемо"
assert_stream_has "$OUT" 'down: состояния нет' "timeout: у сессии нет состояния (не поднималась)"

# (4) карта S15: невалидная политика входящих у ПРИВЯЗКИ — doctor обязан
# назвать причину (движок такую политику не применяет: новых правил по ней не
# ставит, действующие не перезаписывает; без строки в doctor админ искал бы
# причину в syslog).
reset_logs; cfg_base
sed -i "s/^\toption session 'wan1'$/\toption session 'wan1'\n\toption inbound_mode 'portz'/" "$PB_CONFIG"
OUT="$(do_action doctor 2>&1)"
assert_stream_has "$OUT" "входящие WAN→LAN (по привязкам, карта S15)" "doctor: есть раздел о входящих по привязкам"
assert_stream_has "$OUT" "inbound_mode 'portz' некорректен" "doctor: причина отказа политики привязки"
assert_stream_has "$OUT" "правила привязки не перезаписываются" "doctor: сказано, что правила по невалидной политике не перезаписываются"

# …и валидная политика называется режимом и портами, а не ошибкой
cfg_base
sed -i "s/^\toption session 'wan1'$/\toption session 'wan1'\n\toption inbound_mode 'ports'\n\tlist inbound_port '22'\n\tlist inbound_port '8080-8090'/" "$PB_CONFIG"
OUT="$(do_action doctor 2>&1)"
assert_stream_has "$OUT" "режим 'ports' — разрешены порты: 22 8080-8090" \
	"doctor: политика ports перечисляет действующие порты"

# ===================== D2. Один разбор на два входа =======================
step "D2 причина отказа: движок (awk) и rpcd-плагин (ucode) дают один токен"

UCODE=""
for cand in "$BUILD_ROOT/openwrt/staging_dir/host/bin/ucode" "$BUILD_ROOT"/openwrt/build_dir/hostpkg/ucode-*/ucode; do
	[ -x "$cand" ] && UCODE="$cand" && break
done

SAMPLES="$T/samples"
mkdir -p "$SAMPLES"
cat >"$SAMPLES/auth.txt" <<'EOF'
Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed
EOF
cat >"$SAMPLES/timeout.txt" <<'EOF'
Fri Oct 16 19:10:00 2026 daemon.notice pppd[2201]: LCP: timeout sending Config-Requests
EOF
cat >"$SAMPLES/peer.txt" <<'EOF'
Fri Oct 16 19:20:00 2026 daemon.notice pppd[2201]: LCP terminated by peer
EOF
cat >"$SAMPLES/decline.txt" <<'EOF'
Fri Oct 16 19:30:00 2026 daemon.notice dnsmasq-dhcp[2500]: DHCPDECLINE(br-lan) 198.51.100.5 02:00:00:00:00:05
EOF
cat >"$SAMPLES/dnsmasq.txt" <<'EOF'
Fri Oct 16 19:40:00 2026 daemon.err dnsmasq[2500]: bad dhcp-range at line 3 of /tmp/dnsmasq.clients.d/pppoe-bridge.conf
EOF
cat >"$SAMPLES/relay.txt" <<'EOF'
Fri Oct 16 19:50:00 2026 daemon.err pppoe-bridge: релей (S6): ACL не применён — фильтр не встал
EOF
# Третья альтернатива правила релея — «не запустил» ПОСЛЕ тега pppoe-relay;
# движок и плагин обязаны читать её одинаково (находка М1 ревью t_ea835419).
cat >"$SAMPLES/relay-ne-zapustil.txt" <<'EOF'
Fri Oct 16 21:00:00 2026 daemon.err pppoe-relay: демон не запустил интерфейс
EOF
cat >"$SAMPLES/device.txt" <<'EOF'
Fri Oct 16 20:00:00 2026 daemon.err usbgadget: нет UDC в /sys/class/udc — dwc2 не в device-режиме
EOF
cat >"$SAMPLES/none.txt" <<'EOF'
Fri Oct 16 20:10:00 2026 daemon.notice netifd: Interface 'wan1' is now down
EOF
# Правило «ключи в одной строке»: dnsmasq в одной строке, error в другой — не dnsmasq
cat >"$SAMPLES/two-lines.txt" <<'EOF'
Fri Oct 16 20:20:00 2026 daemon.notice dnsmasq-dhcp[2500]: DHCPOFFER(br-lan) 198.51.100.5 02:00:00:00:00:05
Fri Oct 16 20:20:01 2026 daemon.notice pppoe-bridge: error в другой строке — другая причина
EOF

for sample in auth timeout peer decline dnsmasq relay relay-ne-zapustil device none two-lines; do
	# движок: тот же путь, что у doctor — хвост лога по тегам (pb_diag_log), затем
	# разбор. Так сверяются и правила, и фильтр тегов обоих входов.
	cat "$SAMPLES/$sample.txt" >"$LOGFILE"
	got="$(pb_diag_token "$(pb_diag_log)")"
	want_token="$sample"
	case "$want_token" in
	two-lines)         want_token=none ;;   # «ключи в одной строке»: это не dnsmasq
	relay-ne-zapustil) want_token=relay ;;  # альтернатива «не запустил» правила релея
	esac
	assert_eq "$got" "$want_token" "движок: образец $sample → $want_token"

	if [ -z "$UCODE" ]; then
		continue
	fi

	# плагин: тот же образец через метод diagnostics (лог — единственный источник:
	# паузы повтора нет).
	cfg_base
	cat "$SAMPLES/$sample.txt" >"$T/tmp/plug-log.txt"
	rm -f "$PB_STATE_DIR"/redial.* "$PB_STATE_DIR"/session.*
	python3 "$HERE/ucode/uci2json.py" "$PB_CONFIG" "$T/etc/config/pppoe" >"$T/tmp/uci-plug.json"
	PB_MOCK_UCI_JSON="$T/tmp/uci-plug.json" PB_PLUGIN_UC="$UC" PB_PLUGIN_METHOD=diagnostics \
		PB_STATE_DIR="$PB_STATE_DIR" PB_DNSMASQ_LEASES="$PB_DNSMASQ_LEASES" \
		PB_IFACE_DIR="$PB_IFACE_DIR" PB_UBUS_CMD="$T/bin/ubus-none" \
		PB_INITD_CMD="$T/bin/initd-none" PB_RELAY_INITD_CMD="$T/bin/initd-none" \
		PB_LOGREAD_CMD="cat $T/tmp/plug-log.txt" \
		"$UCODE" -L "$HERE/ucode/lib" "$HERE/ucode/run-status.uc" >"$T/tmp/plug.json" 2>"$T/tmp/plug.err" ||
		no "плагин не отработал на образце $sample: $(head -2 "$T/tmp/plug.err" | tr '\n' ' ')"

	plug_token="$(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("нет-json"); raise SystemExit
print((d.get("cause") or {}).get("token", "нет-токена"))' "$T/tmp/plug.json" 2>/dev/null)"
	assert_eq "$plug_token" "$want_token" "плагин: образец $sample → $want_token (совпадает с doctor)"
done

if [ -z "$UCODE" ]; then
	skip "хостовая сборка ucode не найдена — сверка разбора плагина с движком пропущена"
else
	ok "ucode: $UCODE"
fi

# ===================== A1. proxy_arp = 0 ==================================
step "A1 proxy_arp: умолчание 0 (decline-цикл клиента)"

assert_has "$LIB" 'PB_DEF_PROXY_ARP=0' "движок: умолчание proxy_arp = 0"
# Движок пишет sysctl только при 1 — проверяем поведением, а не текстом.
FORM_DEFAULT="$(grep -A2 "form.Flag, 'proxy_arp'" \
	"$REPO/luci-app-pppoe-bridge/htdocs/luci-static/resources/view/pppoe-bridge/management.js" |
	sed -n "s/.*o\.default = '\([^']*\)'.*/\1/p")"
assert_eq "$FORM_DEFAULT" "0" "форма LuCI: proxy_arp по умолчанию 0 (иначе сохранение включает его)"
PLUGIN_DEFAULT="$(grep -oE "proxy_arp: '[^']*'" "$UC" | head -n1 | cut -d"'" -f2)"
assert_eq "$PLUGIN_DEFAULT" "0" "rpcd-плагин: то же умолчание в status/diagnostics"
assert_has "$REPO/files/etc/pppoe-bridge.example" "option proxy_arp '0'" "пример: proxy_arp '0'"

reset_logs; cfg_base
ubus_set wan1 198.51.100.5 203.0.113.53
# раскладка конфигурации — как на устройстве (init.d boot/reload): без неё
# движок не считает сеть своей и не трогает сессию
pb_gen_network >/dev/null 2>&1
pb_load_settings
assert_eq "$PB_PROXY_ARP" "0" "без опции в конфиге движок берёт 0"
: >"$SYSCTL_LOG"
pb_session_up wan1 pppoe-wan1 >/dev/null 2>&1
assert_has "$SYSCTL_LOG" 'net/ipv4/conf/br-lan/rp_filter=2' \
	"сессия поднята до шага sysctl (контроль: rp_filter записан)"
assert_hasnt "$SYSCTL_LOG" 'proxy_arp' "умолчание 0: sysctl proxy_arp не пишется (ARP-соседей нет)"
# обратная сторона: с явным '1' sysctl пишется — иначе проверка выше слепа
sed -i "s/^\toption lan_device 'br-lan'$/\toption lan_device 'br-lan'\n\toption proxy_arp '1'/" "$PB_CONFIG"
grep -q "option proxy_arp '1'" "$PB_CONFIG" || no "правка конфига для проверки proxy_arp не применилась"
pb_load_settings
assert_eq "$PB_PROXY_ARP" "1" "явное '1' в конфиге читается"
: >"$SYSCTL_LOG"
pb_session_up wan1 pppoe-wan1 >/dev/null 2>&1
assert_has "$SYSCTL_LOG" 'net/ipv4/conf/br-lan/proxy_arp=1' "явное '1' включает proxy_arp (проверка не слепа)"

printf '\nИТОГ (procd+doctor): проверок %d, провалов %d, пропущено %d (каталог прогона %s)\n' \
	"$((PASS + FAIL))" "$FAIL" "$SKIP" "$T"
[ "$FAIL" = 0 ] || exit 1
exit 0
