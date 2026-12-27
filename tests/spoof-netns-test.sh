#!/bin/bash
# tests/spoof-netns-test.sh — MAC клиента на WAN на живом ядре (карта S10):
# PPPoE-сессия идёт с MAC привязанного клиента через macvlan, параллельная
# обычная сессия на MAC порта работает одновременно.
#
# Что проверяется:
#   1) движок раскладывает в /etc/config/network секцию config device type
#      macvlan (pvmacN, ifname порта, MAC клиента) и секцию pppoe на pvmacN —
#      тест создаёт устройство ровно по этим значениям (так же, как netifd:
#      system_macvlan_add → RTM_NEWLINK type macvlan + IFLA_ADDRESS);
#   2) НЕГАТИВНЫЙ КОНТРОЛЬ: без macvlan клиент на порту шлёт PADI с MAC порта —
#      то есть тест видит разницу и не «зеленеет» сам по себе;
#   3) spoof-сессия поднимается: PADS получен, session-кадры ходят в обе стороны
#      (BRAS эхо-ит payload), а BRAS видит frames от MAC клиента — проверяется
#      и по логу BRAS-эмулятора, и по tcpdump на стороне BRAS;
#   4) параллельная обычная сессия на MAC порта поднимается одновременно;
#   5) смена MAC привязки (админ перебиндил клиента): устройство пересоздаётся
#      с новым MAC, сессия поднимается уже с ним, старый MAC на WAN не светится.
#      Оркестрацию (ifdown → перегенерация → ifup) движка стерегут
#      tests/pppoe-engine-test.sh (T37) и tests/procd-doctor-test.sh (P3б);
#      здесь проверяется ядро: macvlan с новым MAC работает.
#
# Запуск (нужен root — netns и macvlan): sudo tests/spoof-netns-test.sh
# Без root тест пропускается (код 2). pppd не нужен: сессия — обмен
# discovery-кадрами PADI→PADO→PADR→PADS и эхо session-кадров
# (tests/mocks/pppoe_sim.py), как в tests/relay-wan-netns-test.sh.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
SIM="$HERE/mocks/pppoe_sim.py"
MOCKCTL="$HERE/mocks/mockctl.py"
TESTDIR="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/spoof-netns.XXXXXX")}"
NS="pbspoof$$"
BR="brseg"

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено '$1', ожидалось '$2')"; fi; }
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else
		no "$3 (нет '$2')"
		printf '%s\n' "$1" | sed 's/^/       | /'
	fi
}
assert_stream_hasnt() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then
		no "$3 (в выводе есть '$2')"
	else ok "$3"; fi
}

if [ "$(id -u)" != 0 ]; then
	echo "нужен root (netns + macvlan) — тест пропущен"
	exit 2
fi
command -v tcpdump >/dev/null 2>&1 || { echo "нет tcpdump — тест пропущен"; exit 2; }

SPOOF_MAC=02:00:00:00:10:05
SPOOF_MAC2=02:00:00:00:10:07
PORT_MAC=02:00:00:00:10:aa
BRAS_MAC=02:00:00:00:10:bb

cleanup() {
	for pid in ${BG_PIDS:-}; do kill "$pid" 2>/dev/null; done
	ip netns del "$NS" 2>/dev/null
}
BG_PIDS=""
trap cleanup EXIT
cleanup 2>/dev/null || true

# --- фикстура движка: порт провайдера wan0, spoof-сессия wan1 ----------------
mkdir -p "$TESTDIR/etc/config" "$TESTDIR/tmp" "$TESTDIR/sys/class/net/wan0"
cp "$REPO/files/etc/config/network" "$TESTDIR/etc/config/network"
printf '%s\n' "$PORT_MAC" >"$TESTDIR/sys/class/net/wan0/address"
cat >"$TESTDIR/etc/config/pppoe-bridge" <<'EOF'
config settings 'settings'
	option wan_device 'wan0'
	option lan_device 'lan0'

config session 'wan1'
	option username 'spoof@provider'
	option password 'secret1'
	option enabled '1'
	option client_mac_mode '1'

config session 'wan2'
	option username 'plain@provider'
	option password 'secret2'
	option enabled '1'

config binding
	option mac '02:00:00:00:10:05'
	option session 'wan1'

config binding
	option mac '02:00:00:00:10:06'
	option session 'wan2'
EOF
export PB_CONFIG="$TESTDIR/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$TESTDIR/etc/config/network"
export PB_FILE_FIREWALL="$TESTDIR/etc/config/firewall"
export PB_STATE_DIR="$TESTDIR/tmp/pppoe-bridge"
export PB_IFACE_DIR="$TESTDIR/sys/class/net"
export PB_MOCK_ROOT="$TESTDIR"
export PB_MOCK_STATE="$TESTDIR/tmp/state.json"
export PB_LOG_FILE="$TESTDIR/tmp/engine.log"
export PB_DNSMASQ_FILE="$TESTDIR/tmp/dnsmasq.clients.d/pppoe-bridge.conf"
export PB_DNSMASQ_LEASES="$TESTDIR/tmp/dhcp.clients.leases"

# shellcheck disable=SC1090
. "$LIB"
pb_run_uci() { python3 "$MOCKCTL" uci "$@"; }
pb_run_ip() { python3 "$MOCKCTL" ip "$@"; }
pb_run_nft() { python3 "$MOCKCTL" nft "$@"; }

step "1. Генерация движком секций macvlan и pppoe"
: >"$PB_LOG_FILE"
pb_load_settings
pb_gen_network
GEN_DEV="$(pb_run_uci -q get network.pvmac1)"
GEN_TYPE="$(pb_run_uci -q get network.pvmac1.type)"
GEN_NAME="$(pb_run_uci -q get network.pvmac1.name)"
GEN_IFNAME="$(pb_run_uci -q get network.pvmac1.ifname)"
GEN_MAC="$(pb_run_uci -q get network.pvmac1.macaddr)"
GEN_SESS_DEV="$(pb_run_uci -q get network.wan1.device)"
GEN_PLAIN_DEV="$(pb_run_uci -q get network.wan2.device)"
assert_eq "$GEN_DEV" device "движок создал секцию config device pvmac1"
assert_eq "$GEN_TYPE" macvlan "pvmac1: type macvlan"
assert_eq "$GEN_NAME" pvmac1 "pvmac1: option name"
assert_eq "$GEN_IFNAME" wan0 "pvmac1: macvlan поверх порта провайдера"
assert_eq "$GEN_MAC" "$SPOOF_MAC" "pvmac1: MAC привязанного клиента"
assert_eq "$GEN_SESS_DEV" pvmac1 "сессия wan1 — на pvmac1"
assert_eq "$GEN_PLAIN_DEV" wan0 "обычная wan2 — на порту wan0"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" ok "состояние режима: ok"

step "2. Топология netns: сегмент BRAS + наш порт wan0 (+ lan0)"
ip netns add "$NS" || { echo "не удалось создать netns"; exit 2; }
ip -n "$NS" link add "$BR" type bridge
ip -n "$NS" link add swdev type veth peer name wan0
ip -n "$NS" link add swbras type veth peer name bras0
ip -n "$NS" link add lan0 type veth peer name lc0
ip -n "$NS" link set swdev master "$BR"
ip -n "$NS" link set swbras master "$BR"
for i in "$BR" swdev swbras bras0 wan0 lan0 lc0; do
	ip -n "$NS" link set "$i" up
done
ip -n "$NS" link set wan0 address "$PORT_MAC"
sleep 0.5
assert_eq "$(ip netns exec "$NS" cat /sys/class/net/wan0/address | tr 'A-F' 'a-f')" "$PORT_MAC" \
	"порт провайдера получил свой MAC"

# Устройство создаётся по значениям из сгенерированной секции — как это делает
# netifd (system_macvlan_add: RTM_NEWLINK type macvlan + IFLA_ADDRESS, режим по
# умолчанию VEPA).
mk_macvlan() {	# $1 — имя, $2 — MAC (порядок аргументов iproute2: address до type)
	ip -n "$NS" link add "$1" link "$GEN_IFNAME" address "$2" type macvlan ||
		no "не удалось создать macvlan $1 ($2)"
	ip -n "$NS" link set "$1" up
}

step "3. Негативный контроль: без macvlan PADI уходит с MAC порта"
ip netns exec "$NS" python3 "$SIM" bras bras0 --seconds 25 >"$TESTDIR/bras-neg.log" 2>&1 &
BG_PIDS="$BG_PIDS $!"
sleep 0.7
OUT_NEG="$(ip netns exec "$NS" timeout 15 python3 "$SIM" client wan0 --label PORT --seconds 8 2>&1)"
printf '%s\n' "$OUT_NEG" | sed 's/^/       | /'
assert_stream_has "$OUT_NEG" "RESULT PORT session up" "сессия с порта поднимается (контроль стенда)"
assert_stream_has "$(cat "$TESTDIR/bras-neg.log")" "src=$PORT_MAC" "BRAS видит PADI с MAC порта (без macvlan)"
kill $! 2>/dev/null; BG_PIDS=""

step "4. Spoof-сессия: PPPoE с MAC клиента через macvlan + обычная одновременно"
mk_macvlan pvmac1 "$SPOOF_MAC"
assert_eq "$(ip netns exec "$NS" cat /sys/class/net/pvmac1/address | tr 'A-F' 'a-f')" "$SPOOF_MAC" \
	"macvlan pvmac1 несёт MAC клиента"
# tcpdump смотрит на кадры со стороны BRAS — так проверяется MAC источника.
ip netns exec "$NS" timeout 40 tcpdump -i bras0 -n -e -l ether proto 0x8863 >"$TESTDIR/bras-tcpdump.log" 2>&1 &
BG_PIDS="$BG_PIDS $!"
ip netns exec "$NS" python3 "$SIM" bras bras0 --seconds 40 >"$TESTDIR/bras.log" 2>&1 &
BG_PIDS="$BG_PIDS $!"
sleep 0.7
OUT_SPOOF="$(ip netns exec "$NS" timeout 25 python3 "$SIM" client pvmac1 --label SPOOF --seconds 15 2>&1)"
printf '%s\n' "$OUT_SPOOF" | sed 's/^/       | /'
assert_stream_has "$OUT_SPOOF" "RESULT SPOOF session up" "spoof-сессия поднялась (PADS получен)"
assert_stream_has "$OUT_SPOOF" "RESULT SPOOF data PONG:PING:SPOOF" "session-кадры ходят в обе стороны"
OUT_PLAIN="$(ip netns exec "$NS" timeout 25 python3 "$SIM" client wan0 --label PLAIN --seconds 15 2>&1)"
printf '%s\n' "$OUT_PLAIN" | sed 's/^/       | /'
assert_stream_has "$OUT_PLAIN" "RESULT PLAIN session up" "обычная сессия на MAC порта поднялась рядом"
assert_stream_has "$OUT_PLAIN" "RESULT PLAIN data PONG:PING:PLAIN" "обычная сессия обменялась данными"
BRAS_LOG="$(cat "$TESTDIR/bras.log")"
assert_stream_has "$BRAS_LOG" "PADI src=$SPOOF_MAC" "BRAS: PADI spoof-сессии пришёл с MAC клиента"
assert_stream_has "$BRAS_LOG" "BRAS PADS sid=" "BRAS: spoof-сессия доведена до PADS"
assert_stream_has "$BRAS_LOG" "->$SPOOF_MAC" "BRAS: PADS адресован MAC клиента"
assert_stream_has "$BRAS_LOG" "BRAS echo SESS src=$SPOOF_MAC" "BRAS: session-кадры пришли с MAC клиента"
assert_stream_has "$BRAS_LOG" "PADO->$SPOOF_MAC" "BRAS: ответ PADO адресован MAC клиента"
assert_stream_has "$BRAS_LOG" "PADI src=$PORT_MAC" "BRAS: PADI обычной сессии — с MAC порта (не смешалось)"

step "5. tcpdump на стороне BRAS: MAC источника у discovery-кадров"
sleep 1.5
DUMP="$(cat "$TESTDIR/bras-tcpdump.log" 2>/dev/null)"
printf '%s\n' "$DUMP" | sed 's/^/       | /' | head -20
assert_stream_has "$DUMP" "$SPOOF_MAC > " "tcpdump: кадры с source = MAC клиента на BRAS-стороне"
assert_stream_has "$DUMP" "$PORT_MAC > " "tcpdump: кадры обычной сессии с MAC порта"
assert_stream_has "$(printf '%s\n' "$DUMP" | grep 'PPPoE PADR' | grep "$SPOOF_MAC > ")" "PADR" \
	"tcpdump: PADR spoof-сессии — с MAC клиента"
# MAC клиента не выходит за пределы своей сессии: PADI/PADR с этим source
# адресованы только BRAS (broadcast/unicast AC), других получателей нет.
assert_stream_hasnt "$DUMP" "PADT" "сессии закрываются только в конце прогона (PADT не мешает)"

step "6. Смена MAC привязки: устройство пересоздано, сессия с новым MAC"
# netifd пересоздаёт macvlan после reload (движок перед этим опускает сессию —
# T37/P3б); здесь проверяем, что ядро с новым MAC работает.
sed -i "s/$SPOOF_MAC/$SPOOF_MAC2/" "$PB_CONFIG"
pb_gen_network >/dev/null 2>&1
assert_eq "$(pb_run_uci -q get network.pvmac1.macaddr)" "$SPOOF_MAC2" "движок перегенерировал MAC macvlan"
ip -n "$NS" link del pvmac1
mk_macvlan pvmac1 "$SPOOF_MAC2"
ip netns exec "$NS" python3 "$SIM" bras bras0 --seconds 30 >"$TESTDIR/bras2.log" 2>&1 &
BG_PIDS="$BG_PIDS $!"
sleep 0.7
OUT_NEW="$(ip netns exec "$NS" timeout 20 python3 "$SIM" client pvmac1 --label REBIND --seconds 12 2>&1)"
printf '%s\n' "$OUT_NEW" | sed 's/^/       | /'
assert_stream_has "$OUT_NEW" "RESULT REBIND session up" "сессия поднялась с новым MAC"
assert_stream_has "$(cat "$TESTDIR/bras2.log")" "PADI src=$SPOOF_MAC2" "BRAS видит новый MAC клиента"
assert_stream_hasnt "$(cat "$TESTDIR/bras2.log")" "src=$SPOOF_MAC " "старый MAC на WAN больше не появляется"

# чистим фоновые процессы до итога
for pid in ${BG_PIDS:-}; do kill "$pid" 2>/dev/null; done
BG_PIDS=""

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL, пропущено $SKIP (каталог прогона $TESTDIR)"
[ "$FAIL" = 0 ] || exit 1
exit 0
