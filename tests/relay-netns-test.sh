#!/bin/bash
# tests/relay-netns-test.sh — поведенческая проверка ACL релея (карта S6) на
# живом ядре: генерируемый движком ruleset bridge-семейства применяется
# настоящим nft в изолированном netns, а кадры PPPoE (0x8863/0x8864) шлются
# сокетами, как их видят стороны pppoe-relay (AF_PACKET на мосту и на порту).
#
# Что проверяется:
#   * базовая линия: кадры, адресованные MAC моста (так клиент обращается к
#     релею) и широковещательные PADI, доставляются ядром локально — их и
#     читает релей;
#   * с ACL: кадры PPPoE от MAC вне списка relay.mac (unicast и broadcast,
#     discovery и session) не доходят до локальных сокетов — то есть до релея;
#   * MAC из списка проходят, прочие ethertype (IPv4) правилом не затронуты —
#     ACL не ломает ни обычную работу моста, ни чужой трафик;
#   * ruleset, который генерирует движок (pb_relay_acl_apply), принимается
#     nft без правок; повторное применение ТЕМ ЖЕ батчем не дублирует правило,
#     а битая транзакция не трогает работающий ACL (нет окна fail-open).
#
# Запуск (нужен root — netns и nft):
#   sudo tests/relay-netns-test.sh
# Нет root или нет nft — тест пропускается (код возврата 2): ACL всё равно
# покрыт логическими проверками tests/relay-test.sh (R4/R5).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
MOCK="python3 $HERE/mocks/mockctl.py"
TESTDIR="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/relay-netns-test.XXXXXX")}"
NS="pbrel$$"
BR="brpb"
V0="vpb0"
V1="vpb1"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else
		no "$3 (в выводе нет '$2')"
		printf '%s\n' "$1" | sed 's/^/       | /'
	fi
}

if [ "$(id -u)" != 0 ]; then
	echo "нужен root (netns + nft) — тест пропущен"
	exit 2
fi
NFT="$(command -v nft || true)"
[ -n "$NFT" ] || { [ -x /usr/sbin/nft ] && NFT=/usr/sbin/nft; }
[ -n "$NFT" ] || { echo "нет nft — тест пропущен"; exit 2; }
echo "ядро: $(uname -r), nft: $("$NFT" --version 2>/dev/null | head -1)"

cleanup() {
	ip netns del "$NS" 2>/dev/null
}
trap cleanup EXIT

# --- фикстура движка: relay включён, разрешены два MAC ----------------------
mkdir -p "$TESTDIR/etc/config" "$TESTDIR/tmp"
cp "$REPO/files/etc/config/network" "$TESTDIR/etc/config/network"
cat >"$TESTDIR/etc/config/pppoe-bridge" <<'EOF'
config settings 'settings'
	option wan_device 'eth0'
	option lan_device 'br-lan'

config relay 'relay'
	option enabled '1'
	option wan_if 'eth0'
	option lan_if 'br-lan'
	list mac '02:00:00:00:00:05'
	list mac '02:00:00:00:00:06'
EOF
export PB_CONFIG="$TESTDIR/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$TESTDIR/etc/config/network"
export PB_STATE_DIR="$TESTDIR/tmp/pppoe-bridge"
export PB_IFACE_DIR="$TESTDIR/sys/class/net"
export PB_MOCK_ROOT="$TESTDIR"
export PB_MOCK_STATE="$TESTDIR/tmp/state.json"
export PB_LOG_FILE="$TESTDIR/tmp/engine.log"

# shellcheck disable=SC1090
. "$LIB"
pb_run_uci() { $MOCK uci "$@"; }
pb_run_ip() { $MOCK ip "$@"; }
# Генерацию ruleset только записываем: применяет его настоящий nft в netns
pb_run_nft() {
	if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
		cat >"$TESTDIR/acl.nft"
	else
		echo "nft $*" >>"$TESTDIR/tmp/nft.log"
	fi
	return 0
}

echo
echo "1. Ruleset из движка (pb_relay_acl_apply)"
pb_relay_acl_apply
if [ -s "$TESTDIR/acl.nft" ]; then
	ok "движок сгенерировал ruleset ACL"
	sed 's/^/       | /' "$TESTDIR/acl.nft"
else
	no "движок не сгенерировал ruleset (в фикстуре задан relay.mac)"
fi
grep -qF "ether saddr != { 02:00:00:00:00:05, 02:00:00:00:00:06 }" "$TESTDIR/acl.nft" &&
	ok "в правиле — ровно разрешённые MAC" || no "в правиле не те MAC"

echo
echo "2. Netns: мост $BR с портом $V1 (клиент — $V0)"
ip netns add "$NS" || { echo "не удалось создать netns"; exit 2; }
ip -n "$NS" link add "$BR" type bridge
ip -n "$NS" link add "$V0" type veth peer name "$V1"
ip -n "$NS" link set "$V1" master "$BR"
ip -n "$NS" link set "$BR" up
ip -n "$NS" link set "$V0" up
ip -n "$NS" link set "$V1" up
sleep 0.5

echo
echo "3. Базовая линия (без правил): кадры клиента доходят до локальных сокетов"
OUT_BASE="$(ip netns exec "$NS" python3 "$HERE/mocks/macacl_probe.py" "$BR" "$V0" base 2>&1)"
printf '%s\n' "$OUT_BASE" | sed 's/^/       | /'
assert_stream_has "$OUT_BASE" "RESULT base-unicast-to-bridge recv" "кадр на MAC моста доставлен локально"
assert_stream_has "$OUT_BASE" "RESULT base-broadcast recv" "широковещательный PADI доставлен локально"

echo
echo "4. Применяем сгенерированный ruleset настоящим nft"
if ip netns exec "$NS" "$NFT" -f "$TESTDIR/acl.nft"; then ok "nft принял ruleset без правок"; else
	no "nft отверг ruleset"
	ip netns exec "$NS" "$NFT" -f "$TESTDIR/acl.nft" 2>&1 | sed 's/^/       | /'
fi
ip netns exec "$NS" "$NFT" list table bridge pppoe_relay_acl 2>&1 | sed 's/^/       | /'

echo
echo "5. Поведение с ACL"
OUT_ACL="$(ip netns exec "$NS" python3 "$HERE/mocks/macacl_probe.py" "$BR" "$V0" acl 2>&1)"
printf '%s\n' "$OUT_ACL" | sed 's/^/       | /'
assert_stream_has "$OUT_ACL" "RESULT acl-alien-unicast-0x8863 drop" "PPPoE-discovery чужого MAC (unicast) отсечён"
assert_stream_has "$OUT_ACL" "RESULT acl-alien-broadcast-0x8863 drop" "PPPoE-discovery чужого MAC (broadcast) отсечён"
assert_stream_has "$OUT_ACL" "RESULT acl-alien-0x8864 drop" "PPPoE-session чужого MAC отсечён"
assert_stream_has "$OUT_ACL" "RESULT acl-allowed1-0x8863 recv" "разрешённый MAC №1 проходит"
assert_stream_has "$OUT_ACL" "RESULT acl-allowed2-0x8864 recv" "разрешённый MAC №2 проходит"
assert_stream_has "$OUT_ACL" "RESULT acl-ipv4-not-touched recv" "IPv4 правилом не затронут"

echo
echo "6. Повторное применение ТЕМ ЖЕ батчем (без delete table): правило не дублируется"
REAPPLY_OUT="$(ip netns exec "$NS" "$NFT" -f "$TESTDIR/acl.nft" 2>&1)"; REAPPLY_RC=$?
printf '%s\n' "$REAPPLY_OUT" | sed 's/^/       | /'
if [ "$REAPPLY_RC" = 0 ]; then
	ok "батч принят повторно (таблица и цепочка уже есть)"
else
	no "повторное применение батча не прошло (rc=$REAPPLY_RC)"
fi
RULES="$(ip netns exec "$NS" "$NFT" -a list table bridge pppoe_relay_acl 2>&1)"
printf '%s\n' "$RULES" | sed 's/^/       | /'
assert_stream_has "$RULES" "ether saddr != { 02:00:00:00:00:05, 02:00:00:00:00:06 } drop" \
	"после переприменения правило на месте"
N_RULES="$(printf '%s\n' "$RULES" | grep -c 'ether saddr')"
if [ "$N_RULES" = 1 ]; then ok "правило ровно одно (flush chain + add, а не накопление)"; else
	no "правил в цепочке: $N_RULES, ожидалось 1"
fi
OUT_ACL2="$(ip netns exec "$NS" python3 "$HERE/mocks/macacl_probe.py" "$BR" "$V0" acl 2>&1)"
assert_stream_has "$OUT_ACL2" "RESULT acl-alien-broadcast-0x8863 drop" \
	"после переприменения фильтр по-прежнему отсекает чужие кадры"

echo
echo "7. Битая транзакция не ломает работающий ACL (окна fail-open нет)"
# Негодный MAC в правиле: nft обязан отвергнуть батч ЦЕЛИКОМ — таблица и правило
# остаются прежними, flush не применяется
sed 's/ether saddr != { \([^}]*\) } drop/ether saddr != { not-a-mac } drop/' \
	"$TESTDIR/acl.nft" >"$TESTDIR/acl-broken.nft"
if grep -qF "not-a-mac" "$TESTDIR/acl-broken.nft" && [ "$(wc -l <"$TESTDIR/acl-broken.nft")" = "$(wc -l <"$TESTDIR/acl.nft")" ]; then
	ok "подготовлен такой же батч, но с негодным MAC"
else
	no "не удалось собрать битый ruleset"
fi
ip netns exec "$NS" "$NFT" -f "$TESTDIR/acl-broken.nft" >/dev/null 2>&1; BROKEN_RC=$?
if [ "$BROKEN_RC" = 0 ]; then
	no "nft принял ruleset с негодным MAC (ожидался отказ)"
else
	ok "битый батч отвергнут (rc=$BROKEN_RC)"
fi
RULES2="$(ip netns exec "$NS" "$NFT" -a list table bridge pppoe_relay_acl 2>&1)"
printf '%s\n' "$RULES2" | sed 's/^/       | /'
assert_stream_has "$RULES2" "ether saddr != { 02:00:00:00:00:05, 02:00:00:00:00:06 } drop" \
	"прежний ACL уцелел (транзакция откачена целиком)"
N_RULES2="$(printf '%s\n' "$RULES2" | grep -c 'ether saddr')"
if [ "$N_RULES2" = 1 ]; then ok "правило по-прежнему одно"; else
	no "после битого батча правил: $N_RULES2, ожидалось 1"
fi
OUT_ACL3="$(ip netns exec "$NS" python3 "$HERE/mocks/macacl_probe.py" "$BR" "$V0" acl 2>&1)"
assert_stream_has "$OUT_ACL3" "RESULT acl-alien-0x8864 drop" \
	"фильтр продолжает работать после неудачной транзакции"

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL (каталог прогона $TESTDIR)"
[ "$FAIL" = 0 ]
