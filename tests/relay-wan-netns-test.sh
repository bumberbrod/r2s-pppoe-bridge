#!/bin/bash
# tests/relay-wan-netns-test.sh — односторонность релея PPPoE на живом ядре
# (карта S9): «чужой клиент на WAN-сегменте не ломается, LAN-релей работает».
#
# Требование карты: релей обслуживает ТОЛЬКО сессии, инициированные с LAN, и не
# трогает чужой PPPoE на общем WAN-сегменте. Движок ставит на порт провайдера
# таблицу netdev-семейства с хуком ingress (pb_relay_wan_guard_apply), поэтому
# до сокетов релея доходят только кадры, адресованные MAC порта.
#
# Что проверяется:
#   1) ruleset сторожа, который генерирует движок, принимается настоящим nft и
#      содержит правило «PPPoE (0x8863/0x8864) не на MAC порта — drop»;
#   2) НЕГАТИВНЫЙ КОНТРОЛЬ: без сторожа сокет, связанный как у релея
#      (AF_PACKET с конкретным ethertype), ВИДИТ чужие PADI (broadcast), чужой
#      PADO (unicast другому MAC) и чужой session-кадр — то есть тест не слепой;
#   3) со сторожем те же чужие кадры до сокета не доходят, а кадры, адресованные
#      MAC порта (ответы AC нашим сессиям) и IPv4 — доходят: сторож не режет
#      ничего своего и не трогает прочие ethertype;
#   4) переприменение — одна транзакция, правило не дублируется; снятие сторожа
#      возвращает прежнее поведение (чужое видно);
#   5) СЦЕНАРИЙ КАРТЫ (нужен бинарь pppoe-relay; PB_RELAY_BIN, PATH или сборка
#      из PB_RELAY_TARBALL): в netns сегмент из BRAS и чужого клиента, наш релей
#      между сегментом и LAN-клиентом. С работающим релеем:
#        * чужой клиент на сегменте поднимает СВОЮ сессию и получает данные;
#        * клиент за LAN-портом поднимает сессию ЧЕРЕЗ релей и получает данные;
#        * в кадрах, которые видит чужой клиент, нет source = MAC LAN-клиента и
#          все PADI с тегом Relay-Session-Id отправлены с MAC нашего порта —
#          релей не говорит на сегменте от чужого имени;
#        * остаток (осознанный): кадр, АДРЕСОВАННЫЙ нам, демон обрабатывает по
#          своей логике — сторож такие кадры пропускает (это ответы AC). Такой
#          кадр с корректным по длине чужим тегом Relay-Session-Id релей
#          переадресует в LAN; это не «мы трогаем чужое», а «к нам обратились
#          напрямую», и закрывается только патчем демона (вне объёма S9).
#
# Запуск (нужен root — netns и nft): sudo tests/relay-wan-netns-test.sh
# Без root/nft тест пропускается (код 2). Часть 5 пропускается без бинаря
# pppoe-relay (ставится пакетом pppoe в хостовой системе, либо задайте
# PB_RELAY_BIN=<путь> / PB_RELAY_TARBALL=<rp-pppoe-4.0.tar.gz>).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
SIM="$HERE/mocks/pppoe_sim.py"
TESTDIR="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/relay-wan-netns.XXXXXX")}"
NS="pbrelwan$$"
BR="brseg"

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else
		no "$3 (нет '$2')"
		printf '%s\n' "$1" | sed 's/^/       | /'
	fi
}
assert_eq() {
	if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено: '$1', ожидалось: '$2')"; fi
}

if [ "$(id -u)" != 0 ]; then
	echo "нужен root (netns + nft) — тест пропущен"
	exit 2
fi
NFT="$(command -v nft || true)"
[ -n "$NFT" ] || { [ -x /usr/sbin/nft ] && NFT=/usr/sbin/nft; }
[ -n "$NFT" ] || { echo "нет nft — тест пропущен"; exit 2; }
echo "ядро: $(uname -r), nft: $("$NFT" --version 2>/dev/null | head -1)"

# --- бинарь демона (для части 5) -------------------------------------------
RELAY_BIN="${PB_RELAY_BIN:-}"
if [ -z "$RELAY_BIN" ]; then
	RELAY_BIN="$(command -v pppoe-relay || true)"
fi
[ -n "$RELAY_BIN" ] || { [ -x /usr/sbin/pppoe-relay ] && RELAY_BIN=/usr/sbin/pppoe-relay; }
if [ -z "$RELAY_BIN" ] && [ -n "${PB_RELAY_TARBALL:-}" ] && [ -f "${PB_RELAY_TARBALL:-}" ]; then
	echo "собираю pppoe-relay из $PB_RELAY_TARBALL"
	mkdir -p "$TESTDIR"
	(cd "$TESTDIR" && tar xzf "$PB_RELAY_TARBALL" && cd rp-pppoe-*/src &&
		./configure >/dev/null 2>&1 && make pppoe-relay >/dev/null 2>&1) &&
		RELAY_BIN="$(find "$TESTDIR" -type f -name pppoe-relay -perm -u+x | head -n1)"
	[ -n "$RELAY_BIN" ] || echo "сборка из tarball не удалась — часть со сценарием будет пропущена"
fi

cleanup() {
	[ -n "${RELAYPID:-}" ] && kill "$RELAYPID" 2>/dev/null
	for pid in ${BG_PIDS:-}; do kill "$pid" 2>/dev/null; done
	ip netns del "$NS" 2>/dev/null
}
BG_PIDS=""
trap cleanup EXIT
cleanup 2>/dev/null || true

# --- фикстура движка: порт провайдера здесь — wan0 (устройство с MAC в sysfs) --
mkdir -p "$TESTDIR/etc/config" "$TESTDIR/tmp"
cp "$REPO/files/etc/config/network" "$TESTDIR/etc/config/network"
cat >"$TESTDIR/etc/config/pppoe-bridge" <<'EOF'
config settings 'settings'
	option wan_device 'wan0'
	option lan_device 'lan0'

config relay 'relay'
	option enabled '1'
	option wan_if 'wan0'
	option lan_if 'lan0'
EOF
export PB_CONFIG="$TESTDIR/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$TESTDIR/etc/config/network"
export PB_STATE_DIR="$TESTDIR/tmp/pppoe-bridge"
export PB_IFACE_DIR=/sys/class/net
export PB_MOCK_ROOT="$TESTDIR"
export PB_MOCK_STATE="$TESTDIR/tmp/state.json"
export PB_LOG_FILE="$TESTDIR/tmp/engine.log"
export PB_LIB="$LIB"
export PB_MOCKCTL="$HERE/mocks/mockctl.py"
export PB_OUT="$TESTDIR/guard.nft"
export PB_RUN="$TESTDIR"

# Генерацию ruleset делает сам движок — но ВНУТРИ netns: MAC порта он берёт из
# sysfs ($PB_IFACE_DIR/wan0/address), а устройство существует только там. Сам
# ruleset потом применяет настоящий nft.
cat >"$TESTDIR/gen-guard.sh" <<'EOS'
#!/bin/bash
# запускается внутри netns; аргумент: apply|clear
set -u
. "$PB_LIB"
pb_run_uci() { python3 "$PB_MOCKCTL" uci "$@"; }
pb_run_ip() { python3 "$PB_MOCKCTL" ip "$@"; }
pb_run_nft() {
	if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
		# батч движка только записываем: применяет его настоящий nft в сюите
		cat >"$PB_OUT"
	else
		# одиночные вызовы (delete table ...) исполняем по-настоящему
		echo "nft $*" >>"$PB_RUN/tmp/nft.log"
		nft "$@"
	fi
	return 0
}
case "${1:-}" in
apply) pb_relay_wan_guard_apply ;;
clear) pb_relay_wan_guard_clear ;;
*)
	echo "usage: gen-guard.sh apply|clear" >&2
	exit 2
	;;
esac
EOS
chmod +x "$TESTDIR/gen-guard.sh"
guard_engine() { ip netns exec "$NS" bash "$TESTDIR/gen-guard.sh" "$@"; }

step "1. Топология netns: сегмент (BRAS + чужой клиент) и наш порт провайдера"
ip netns add "$NS" || { echo "не удалось создать netns"; exit 2; }
ip -n "$NS" link add "$BR" type bridge
ip -n "$NS" link add swdev type veth peer name wan0
ip -n "$NS" link add swbras type veth peer name bras0
ip -n "$NS" link add swneigh type veth peer name neigh0
ip -n "$NS" link add lan0 type veth peer name lc0
ip -n "$NS" link set swdev master "$BR"
ip -n "$NS" link set swbras master "$BR"
ip -n "$NS" link set swneigh master "$BR"
for i in "$BR" swdev swbras swneigh bras0 neigh0 wan0 lan0 lc0; do
	ip -n "$NS" link set "$i" up
done
sleep 0.5
WAN_MAC="$(ip netns exec "$NS" cat /sys/class/net/wan0/address | tr 'A-F' 'a-f')"
LAN_MAC="$(ip netns exec "$NS" cat /sys/class/net/lc0/address | tr 'A-F' 'a-f')"
ip -n "$NS" -br link show | sed 's/^/   /'
ok "MAC порта провайдера: $WAN_MAC (клиента за LAN: $LAN_MAC)"

step "2. Ruleset сторожа из движка (pb_relay_wan_guard_apply)"
guard_engine apply && ok "движок сгенерировал сторож (rc=0, MAC взят из sysfs netns)" || no "сторож не сгенерирован"
if [ -s "$TESTDIR/guard.nft" ]; then
	sed 's/^/       | /' "$TESTDIR/guard.nft"
else
	no "файл ruleset пуст"
fi
assert_stream_has "$(cat "$TESTDIR/guard.nft" 2>/dev/null)" "table netdev pppoe_relay_wan" \
	"таблица netdev-семейства"
assert_stream_has "$(cat "$TESTDIR/guard.nft" 2>/dev/null)" \
	"type filter hook ingress device \"wan0\" priority filter; policy accept;" "хук ingress на wan0"
assert_stream_has "$(cat "$TESTDIR/guard.nft" 2>/dev/null)" \
	"ether type { 0x8863, 0x8864 } ether daddr != $WAN_MAC drop" "правило по MAC порта"

step "3. Без сторожа чужие кадры ДОХОДЯТ до сокета, связанного как у релея (негативный контроль)"
OUT_BASE="$(ip netns exec "$NS" python3 "$SIM" probe wan0 --src swdev --wan-mac "$WAN_MAC" --seconds 20 2>&1)"
printf '%s\n' "$OUT_BASE" | sed 's/^/       | /'
assert_stream_has "$OUT_BASE" "RESULT probe alien-padi-broadcast recv" "чужой PADI (broadcast) виден"
assert_stream_has "$OUT_BASE" "RESULT probe alien-pado-unicast recv" "чужой PADO (другому MAC) виден"
assert_stream_has "$OUT_BASE" "RESULT probe alien-sess-to-alien recv" "чужой session-кадр виден"
assert_stream_has "$OUT_BASE" "RESULT probe to-us-pado recv" "кадр на наш MAC виден и без сторожа"

step "4. Применяем ruleset настоящим nft и проверяем слепоту сокета"
if ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft"; then ok "nft принял ruleset без правок"; else
	no "nft отверг ruleset"
	ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" 2>&1 | sed 's/^/       | /'
fi
ip netns exec "$NS" "$NFT" -a list table netdev pppoe_relay_wan 2>&1 | sed 's/^/       | /'
OUT_GUARD="$(ip netns exec "$NS" python3 "$SIM" probe wan0 --src swdev --wan-mac "$WAN_MAC" --seconds 20 2>&1)"
printf '%s\n' "$OUT_GUARD" | sed 's/^/       | /'
assert_stream_has "$OUT_GUARD" "RESULT probe alien-padi-broadcast drop" "чужой PADI не доходит до сокета"
assert_stream_has "$OUT_GUARD" "RESULT probe alien-pado-unicast drop" "чужой PADO не доходит"
assert_stream_has "$OUT_GUARD" "RESULT probe alien-sess-to-alien drop" "чужой session-кадр не доходит"
assert_stream_has "$OUT_GUARD" "RESULT probe to-us-pado recv" "кадр на наш MAC доходит (ответы AC)"
assert_stream_has "$OUT_GUARD" "RESULT probe to-us-sess recv" "session-кадр на наш MAC доходит"
assert_stream_has "$OUT_GUARD" "RESULT probe ipv4-broadcast recv" "IPv4 правилом не затронут"

step "5. Переприменение: одна транзакция, правило не дублируется"
ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" 2>&1 | sed 's/^/       | /'
RULES="$(ip netns exec "$NS" "$NFT" -a list table netdev pppoe_relay_wan 2>&1)"
N_RULES="$(printf '%s\n' "$RULES" | grep -c 'ether daddr')"
if [ "$N_RULES" = 1 ]; then ok "после переприменения правило ровно одно"; else
	no "правил в цепочке: $N_RULES, ожидалось 1"
	printf '%s\n' "$RULES" | sed 's/^/       | /'
fi

step "6. Снятие сторожа возвращает прежнее поведение (чужое снова видно)"
guard_engine clear
if ip netns exec "$NS" "$NFT" list table netdev pppoe_relay_wan >/dev/null 2>&1; then
	no "таблица осталась после снятия"
else
	ok "таблица снята движком"
fi
OUT_AFTER="$(ip netns exec "$NS" python3 "$SIM" probe wan0 --src swdev --wan-mac "$WAN_MAC" --seconds 20 2>&1)"
assert_stream_has "$OUT_AFTER" "RESULT probe alien-padi-broadcast recv" "без сторожа чужой PADI снова виден"
# вернуть сторожа для сценария
ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" && ok "сторож возвращён (для сценария)" ||
	no "не удалось вернуть сторожа"

step "7. Сценарий карты: чужой клиент сегмента и клиент за LAN с работающим релеем"
if [ -z "$RELAY_BIN" ] || [ ! -x "$RELAY_BIN" ]; then
	skip "нет бинаря pppoe-relay (PB_RELAY_BIN/PATH/PB_RELAY_TARBALL) — сценарий пропущен"
else
	echo "   демон: $RELAY_BIN"
	# S10: spoof-сессия на macvlan рядом с релеем и чужим клиентом — «все трое
	# живы». MAC клиента обязан быть в наборе сторожа (движок его туда кладёт).
	SPOOF_MAC=02:00:00:00:be:55
	cat >>"$TESTDIR/etc/config/pppoe-bridge" <<EOF

config session 'wan1'
	option username 'spoof@provider'
	option password 'secret1'
	option enabled '1'
	option client_mac_mode '1'

config binding
	option mac '$SPOOF_MAC'
	option session 'wan1'
EOF
	ip -n "$NS" link add pvmac1 link wan0 address "$SPOOF_MAC" type macvlan ||
		no "не удалось создать macvlan pvmac1"
	ip -n "$NS" link set pvmac1 up
	guard_engine apply && ok "сторож пересобран с MAC spoof-сессии" || no "сторож не пересобран"
	ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" || no "nft не принял сторож с spoof-MAC"
	# BRAS на сегменте и мониторы: swdev — что уходит от нас в сегмент,
	# neigh0 — что видит чужой клиент
	ip netns exec "$NS" python3 "$SIM" bras bras0 --seconds 60 >"$TESTDIR/bras.log" 2>&1 &
	BG_PIDS="$BG_PIDS $!"
	ip netns exec "$NS" python3 "$SIM" monitor swdev --tag dev --seconds 60 >"$TESTDIR/mon-dev.log" 2>&1 &
	BG_PIDS="$BG_PIDS $!"
	ip netns exec "$NS" python3 "$SIM" monitor neigh0 --tag neigh --seconds 60 >"$TESTDIR/mon-neigh.log" 2>&1 &
	BG_PIDS="$BG_PIDS $!"
	sleep 0.5
	# релей — командная строка как у штатного init пакета: -F -S <порт> -C <мост>
	ip netns exec "$NS" "$RELAY_BIN" -F -S wan0 -C lan0 -n 8 -i 600 >"$TESTDIR/relay.log" 2>&1 &
	RELAYPID=$!
	sleep 0.5
	if kill -0 "$RELAYPID" 2>/dev/null; then ok "релей запущен (pid $RELAYPID)"; else
		no "релей не запустился"; sed 's/^/       | /' "$TESTDIR/relay.log"
	fi

	# (а) клиент за LAN-портом поднимает сессию ЧЕРЕЗ релей
	OUT_LAN="$(ip netns exec "$NS" timeout 25 python3 "$SIM" client lc0 --label LAN --seconds 15 2>&1)"
	printf '%s\n' "$OUT_LAN" | sed 's/^/       | /'
	assert_stream_has "$OUT_LAN" "RESULT LAN session up" "клиент за LAN поднял сессию через релей"
	assert_stream_has "$OUT_LAN" "RESULT LAN data PONG:PING:LAN" "данные ходят через релей"

	# (б) ЧУЖОЙ клиент на WAN-сегменте — своя сессия напрямую с BRAS
	OUT_NEIGH="$(ip netns exec "$NS" timeout 25 python3 "$SIM" client neigh0 --label NEIGH --seconds 15 2>&1)"
	printf '%s\n' "$OUT_NEIGH" | sed 's/^/       | /'
	assert_stream_has "$OUT_NEIGH" "RESULT NEIGH session up" \
		"чужой клиент поднял свою сессию при работающем релее"
	assert_stream_has "$OUT_NEIGH" "RESULT NEIGH data PONG:PING:NEIGH" "чужой клиент получил данные"

	# (б2) spoof-клиент на macvlan: PPPoE с MAC клиента при работающем релее
	OUT_SPOOF="$(ip netns exec "$NS" timeout 25 python3 "$SIM" client pvmac1 --label SPOOF --seconds 15 2>&1)"
	printf '%s\n' "$OUT_SPOOF" | sed 's/^/       | /'
	assert_stream_has "$OUT_SPOOF" "RESULT SPOOF session up" \
		"spoof-сессия поднялась рядом с релеем и чужим клиентом (все трое живы)"
	assert_stream_has "$OUT_SPOOF" "RESULT SPOOF data PONG:PING:SPOOF" "spoof-сессия обменялась данными"
	assert_stream_has "$(cat "$TESTDIR/bras.log" 2>/dev/null)" "PADI src=$SPOOF_MAC" \
		"BRAS: spoof-сессия пришла с MAC клиента (релей не подменил)"

	# (в) L2-инварианты по дампу: релей не говорит от чужого имени и не тащит
	# MAC клиента на сегмент
	sleep 1
	ALIEN_SRC="$(grep -c "src=$LAN_MAC" "$TESTDIR/mon-neigh.log" 2>/dev/null || true)"
	assert_eq "${ALIEN_SRC:-0}" "0" \
		"в кадрах для чужого клиента нет source = MAC клиента за LAN"
	BAD_RSID="$(grep 'PADI.*rsid=' "$TESTDIR/mon-dev.log" 2>/dev/null | grep -vc "src=$WAN_MAC" || true)"
	assert_eq "${BAD_RSID:-0}" "0" \
		"все PADI с тегом релея уходят с MAC нашего порта"
	# (г) остаток: кадр, адресованный НАМ, сторож пропускает (так выглядят ответы
	# AC) — демон обрабатывает его по своей логике. Показываем на живом демоне:
	# чужой кадр с корректным по длине тегом Relay-Session-Id и нашим ifIndex
	# доводится до LAN-клиента. Это не «мы трогаем чужое», а «к нам обратились
	# напрямую»; лечится только патчем демона — вне объёма S9, поэтому фиксируем
	# как осознанное ограничение (и как SKIP, если конкретная версия ведёт себя
	# иначе — провалом не считаем).
	: >"$TESTDIR/mon-lan.log"
	ip netns exec "$NS" python3 "$SIM" monitor lc0 --tag lan --seconds 5 >"$TESTDIR/mon-lan.log" 2>&1 &
	BG_PIDS="$BG_PIDS $!"
	sleep 0.5
	ip netns exec "$NS" python3 "$SIM" inject swdev --dst "$WAN_MAC" --src 02:00:00:00:be:ef \
		--code PADO --rsid-ifindex 1 --rsid-mac "$LAN_MAC" 2>&1 | sed 's/^/       | /'
	sleep 2
	if grep -q 'rsid=' "$TESTDIR/mon-lan.log" 2>/dev/null; then
		ok "остаток подтверждён: кадр, адресованный нам, демон обрабатывает (след в LAN есть)"
	else
		skip "кадр с тегом не дошёл до LAN (поведение версии демона иное — провалом не считаем)"
	fi
	kill "$RELAYPID" 2>/dev/null; RELAYPID=""
fi

step "8. S10: спой-сессия (macvlan на порту) при сторожа — ответы BRAS доходят"
# Коллизия карт S9+S10: пока в наборе сторожа только MAC порта, кадры,
# адресованные MAC spoof-клиента, до macvlan не доходят (негативный контроль).
# Движок добавляет MAC spoof-сессий в набор — кадры на этот MAC проходят, чужое
# по-прежнему отсекается.
SPOOF_MAC=02:00:00:00:be:55
SPOOF_MAC2=02:00:00:00:be:57
if ! grep -q "client_mac_mode" "$TESTDIR/etc/config/pppoe-bridge"; then
cat >>"$TESTDIR/etc/config/pppoe-bridge" <<EOF

config session 'wan1'
	option username 'spoof@provider'
	option password 'secret1'
	option enabled '1'
	option client_mac_mode '1'

config binding
	option mac '$SPOOF_MAC'
	option session 'wan1'
EOF
fi
ip -n "$NS" link show pvmac1 >/dev/null 2>&1 ||
	{ ip -n "$NS" link add pvmac1 link wan0 address "$SPOOF_MAC" type macvlan ||
		no "не удалось создать macvlan pvmac1"; }
ip -n "$NS" link set pvmac1 up
# Сначала — сторож БЕЗ spoof-MAC (как было бы без правки S10): кадры на MAC
# клиента отсекаются, то есть сессия на macvlan не поднялась бы.
ip netns exec "$NS" "$NFT" delete table netdev pppoe_relay_wan 2>/dev/null
cat >"$TESTDIR/guard-port-only.nft" <<EOF
table netdev pppoe_relay_wan
chain netdev pppoe_relay_wan ingress {
	type filter hook ingress device "wan0" priority filter; policy accept;
}
flush chain netdev pppoe_relay_wan ingress
add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } ether daddr != $WAN_MAC drop
EOF
ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard-port-only.nft" ||
	no "сторож без spoof-MAC не применён"
OUT_OLD="$(ip netns exec "$NS" python3 "$SIM" probe pvmac1 --src swdev --wan-mac "$SPOOF_MAC" --seconds 15 2>&1)"
printf '%s\n' "$OUT_OLD" | sed 's/^/       | /'
assert_stream_has "$OUT_OLD" "RESULT probe to-us-pado drop" \
	"без spoof-MAC в наборе ответы BRAS до macvlan НЕ доходят (коллизия S9+S10)"
# Теперь сторож из движка — MAC spoof-сессии в наборе.
guard_engine apply && ok "движок пересобрал сторож с планом spoof-режима" || no "сторож не пересобран"
sed 's/^/       | /' "$TESTDIR/guard.nft"
assert_stream_has "$(cat "$TESTDIR/guard.nft")" \
	"ether daddr != { $WAN_MAC, $SPOOF_MAC } drop" "набор пропуска: порт + MAC spoof-клиента"
if ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft"; then ok "nft принял набор из двух MAC"; else
	no "nft отверг набор из двух MAC"
	ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" 2>&1 | sed 's/^/       | /'
fi
OUT_NEW="$(ip netns exec "$NS" python3 "$SIM" probe pvmac1 --src swdev --wan-mac "$SPOOF_MAC" --seconds 15 2>&1)"
printf '%s\n' "$OUT_NEW" | sed 's/^/       | /'
assert_stream_has "$OUT_NEW" "RESULT probe to-us-pado recv" \
	"со spoof-MAC в наборе ответ BRAS доходит до macvlan (сессия поднимется)"
assert_stream_has "$OUT_NEW" "RESULT probe to-us-sess recv" "session-кадр на MAC клиента доходит"
assert_stream_has "$OUT_NEW" "RESULT probe alien-padi-broadcast drop" "чужой PADI по-прежнему отсекается"
assert_stream_has "$OUT_NEW" "RESULT probe alien-pado-unicast drop" "чужой PADO по-прежнему отсекается"
assert_stream_has "$OUT_NEW" "RESULT probe alien-sess-to-alien drop" "чужой session-кадр по-прежнему отсекается"
assert_stream_has "$OUT_NEW" "RESULT probe ipv4-broadcast recv" "IPv4 не затронут"
# Смена MAC привязки: набор перегенерируется, старый MAC перестаёт проходить.
sed -i "s/$SPOOF_MAC/$SPOOF_MAC2/" "$TESTDIR/etc/config/pppoe-bridge"
guard_engine apply && ok "сторож пересобран после смены привязки" || no "сторож не пересобран"
assert_stream_has "$(cat "$TESTDIR/guard.nft")" "{ $WAN_MAC, $SPOOF_MAC2 }" \
	"в наборе новый MAC spoof-клиента"
ip netns exec "$NS" "$NFT" -f "$TESTDIR/guard.nft" || no "nft не принял обновлённый набор"
OUT_OLD2="$(ip netns exec "$NS" python3 "$SIM" probe pvmac1 --src swdev --wan-mac "$SPOOF_MAC" --seconds 12 2>&1)"
assert_stream_has "$OUT_OLD2" "RESULT probe to-us-pado drop" \
	"после перепривязки кадры на старый MAC отсекаются"

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL, пропущено $SKIP (каталог прогона $TESTDIR)"
[ "$FAIL" = 0 ]
