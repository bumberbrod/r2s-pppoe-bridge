#!/bin/bash
# tests/dhcp-netns-test.sh — поведенческая проверка клиентского DHCP на хосте:
# настоящий dnsmasq обслуживает сгенерированную движком конфигурацию, клиент —
# в отдельном сетевом namespace. Проверяется не «логика скрипта», а поведение
# протокола: выдаётся ли ровно IP сессии по MAC, игнорируется ли чужой MAC,
# доходят ли опции 3/6/26 и лиз, а также что при IP сессии, заканчивающемся на .1,
# клиент получает шлюзом адрес устройства (…​.254), а не совпадающий с ним свой.
# Карта S10: клиент spoof-сессии (client_mac_mode=1) получает по DHCP ровно IP
# своей сессии — режим «MAC клиента на WAN» не меняет L3 (сценарий C7).
# Карта S13: C8 — режим net30 на живом клиенте: маска /30 (255.255.255.252),
# шлюз — второй рабочий адрес /30-блока (сосед клиента), маршрут по умолчанию
# идёт на этот шлюз, и клиент реально видит шлюз по ICMP. В поставке net30 —
# умолчание, поэтому сценарии C1–C7 (контроль net24) задают net24 явно.
#
# Запуск (нужен root — veth/netns и порт 67):
#   sudo DNSMASQ=/path/to/dnsmasq NFT=/path/to/nft tests/dhcp-netns-test.sh
# dnsmasq 2.93 (версия образа) можно собрать из исходников, которые качает
# сборка: tar -xJf ~/openwrt-r2s-build/openwrt/dl/dnsmasq-2.93.tar.xz && make -C ...
# Если бинарь не найден или нет root — тест пропускается (код возврата 2).
#
# Композиция конфигурации повторяет штатную: prologue (то, что генерирует
# dnsmasq.init OpenWrt по /etc/config/dhcp: interface, bind-dynamic, port=0,
# leasefile) + /etc/dnsmasq.clients.conf (статическая часть из образа) +
# сгенерированный движком файл /tmp/dnsmasq.clients.d/pppoe-bridge.conf.
# cleanup гасит ИМЕННО свой процесс dnsmasq (по сохранённому PID) — запуск
# бинарника без аргументов поднял бы лишний DNS-сервер на :53 (Ф12 ревью).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
MOCK="python3 $HERE/mocks/mockctl.py"
DNSMASQ="${DNSMASQ:-$(command -v dnsmasq || true)}"
NS="pbnetns$$"
VETH_H=pbh$$     # устройство «моста» (br-lan) со стороны устройства
VETH_C=pbc$$     # клиентский интерфейс в netns
MAC_BOUND=02:00:00:00:00:05
MAC_BOUND2=02:00:00:00:00:06
MAC_BOUND3=02:00:00:00:00:07
MAC_ALIEN=02:00:00:00:00:99
IP_CLIENT=198.51.100.5
GW=198.51.100.1
DNS=203.0.113.53
IP2_CLIENT=203.0.113.9
GW2=203.0.113.1
DNS2=198.51.100.53
IP3_CLIENT=192.0.2.1		# IP сессии, заканчивающийся на .1 (проверка Ф6)
DNS3=198.51.100.54
MAC_BOUND4=02:00:00:00:00:08	# клиент spoof-сессии (карта S10)
IP4_CLIENT=198.51.100.11

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено '$1', ожидалось '$2')"; fi; }
assert_has() { if grep -q -- "$2" "$1" 2>/dev/null; then ok "$3"; else no "$3 (в $1 нет '$2')"; fi; }
assert_hasnt() { if grep -q -- "$2" "$1" 2>/dev/null; then no "$3 (в $1 всё ещё есть '$2')"; else ok "$3"; fi; }

if [ "$(id -u)" != 0 ]; then
	echo "нужен root (netns + порт 67) — тест пропущен"
	exit 2
fi
if [ -z "$DNSMASQ" ] || [ ! -x "$DNSMASQ" ]; then
	echo "бинарник dnsmasq не найден (задайте DNSMASQ=/путь/dnsmasq) — тест пропущен"
	exit 2
fi
if ! command -v busybox >/dev/null 2>&1; then
	echo "нет busybox (клиент udhcpc) — тест пропущен"
	exit 2
fi
echo "dnsmasq: $("$DNSMASQ" --version | head -1)"

T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/dhcp-netns-test.XXXXXX")}"
DNSMASQ_PID=''
cleanup() {
	# свой dnsmasq гасим по сохранённому PID (запуск "$DNSMASQ" без аргументов из
	# cleanup поднимал посторонний DNS на :53 — Ф12 ревью t_f110959e)
	if [ -n "$DNSMASQ_PID" ]; then
		kill "$DNSMASQ_PID" 2>/dev/null
		i=0
		while [ "$i" -lt 10 ] && kill -0 "$DNSMASQ_PID" 2>/dev/null; do
			sleep 0.2
			i=$((i + 1))
		done
		kill -9 "$DNSMASQ_PID" 2>/dev/null
	fi
	# остатки прошлых прогонов с конфигом из этого каталога
	pkill -f "dnsmasq -C $T/" 2>/dev/null
	ip netns del "$NS" 2>/dev/null
	ip link del "$VETH_H" 2>/dev/null
	if [ -z "${PB_TEST_DIR:-}" ]; then rm -rf "$T"; else echo "каталог прогона: $T"; fi
}
trap cleanup EXIT

# --- 1. конфигурация клиентского сегмента генерируется самим движком --------
mkdir -p "$T/etc/config" "$T/tmp" "$T/sys/class/net" "$T/ubus"
cp "$REPO/files/etc/config/network" "$T/etc/config/network"
cp "$REPO/files/etc/config/firewall" "$T/etc/config/firewall"
cp "$REPO/files/etc/config/pppoe-bridge" "$T/etc/config/pppoe-bridge"
# Контроль net24 (карта S13): в поставке умолчание — net30, поэтому сценарии
# C1–C7 (прежнее поведение: маска /24, шлюз <IP/24>.1) задают режим явно.
sed -i "s|^\toption addr_mode '[^']*'|\toption addr_mode 'net24'|" \
	"$T/etc/config/pppoe-bridge"
cat >>"$T/etc/config/pppoe-bridge" <<'EOF'

config session 'wan1'
	option username 'login1@provider'
	option password 'secret1'
	option enabled '1'

config session 'wan2'
	option username 'login2@provider'
	option password 'secret2'
	option enabled '1'

config session 'wan3'
	option username 'login3@provider'
	option password 'secret3'
	option enabled '1'

config session 'wan4'
	option username 'login4@provider'
	option password 'secret4'
	option enabled '1'
	option client_mac_mode '1'

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'

config binding
	option mac '02:00:00:00:00:06'
	option session 'wan2'

config binding
	option mac '02:00:00:00:00:07'
	option session 'wan3'

config binding
	option mac '02:00:00:00:00:08'
	option session 'wan4'
EOF
export PB_CONFIG="$T/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$T/etc/config/network"
export PB_FILE_FIREWALL="$T/etc/config/firewall"
export PB_STATE_DIR="$T/tmp/pppoe-bridge"
export PB_DNSMASQ_FILE="$T/tmp/dnsmasq.clients.d/pppoe-bridge.conf"
export PB_DNSMASQ_LEASES="$T/tmp/dhcp.clients.leases"
export PB_MOCK_ROOT="$T"
export PB_MOCK_STATE="$T/tmp/state.json"
export PB_LOG_FILE="$T/tmp/engine.log"
# shellcheck disable=SC1090
. "$LIB"
pb_run_uci() { $MOCK uci "$@"; }
pb_run_ip() { $MOCK ip "$@"; }
pb_run_nft() { $MOCK nft "$@"; }
pb_jsonfilter() { $MOCK jsonfilter "$@"; }
pb_load_settings
# шлюз третьей сессии считает сам движок: при IP, заканчивающемся на .1, pb_net24
# отдаёт …​.254 — иначе адрес устройства совпал бы с адресом клиента (Ф6 ревью)
# shellcheck disable=SC2046  # намеренный split по IFS=.: сеть/шлюз/маска
set -- $(pb_net24 "$IP3_CLIENT")
GW3="$2"
pb_state_write wan1 PB_ST_IP "$IP_CLIENT" PB_ST_GW "$GW" PB_ST_NET 198.51.100.0 \
	PB_ST_DEV pppoe-wan1 PB_ST_MAC "$MAC_BOUND" PB_ST_TABLE 101 PB_ST_PREF 2001 \
	PB_ST_DNS "$DNS"
pb_state_write wan2 PB_ST_IP "$IP2_CLIENT" PB_ST_GW "$GW2" PB_ST_NET 203.0.113.0 \
	PB_ST_DEV pppoe-wan2 PB_ST_MAC "$MAC_BOUND2" PB_ST_TABLE 102 PB_ST_PREF 2002 \
	PB_ST_DNS "$DNS2"
pb_state_write wan3 PB_ST_IP "$IP3_CLIENT" PB_ST_GW "$GW3" PB_ST_NET 192.0.2.0 \
	PB_ST_DEV pppoe-wan3 PB_ST_MAC "$MAC_BOUND3" PB_ST_TABLE 103 PB_ST_PREF 2003 \
	PB_ST_DNS "$DNS3"
# Карта S10: spoof-сессия не меняет L3 — клиент получает тот же IP сессии по DHCP
pb_state_write wan4 PB_ST_IP "$IP4_CLIENT" PB_ST_GW "$GW" PB_ST_NET 198.51.100.0 \
	PB_ST_DEV pppoe-wan4 PB_ST_MAC "$MAC_BOUND4" PB_ST_TABLE 104 PB_ST_PREF 2004 \
	PB_ST_DNS "$DNS"
pb_gen_dnsmasq
echo "--- сгенерированная часть конфигурации ---"
sed 's/^/    /' "$PB_DNSMASQ_FILE"

# Полная конфигурация инстанса: пролог dnsmasq.init (то, что OpenWrt генерирует
# из UCI) + статическая часть из образа + сгенерированная движком часть.
# Пересобирается, когда движок меняет клиентский фрагмент (сценарий strict32).
gen_dnsmasq_conf() {
	{
		echo "interface=$VETH_H"
		echo "bind-dynamic"
		echo "port=0"
		echo "no-resolv"
		echo "no-hosts"
		echo "dhcp-authoritative"
		echo "dhcp-leasefile=$T/leases"
		cat "$REPO/files/etc/dnsmasq.clients.conf"
		cat "$PB_DNSMASQ_FILE"
	} >"$T/dnsmasq.conf"
}
gen_dnsmasq_conf

# --- nftables-скрипт MSS-clamp генерируется тем же движком -------------------
pb_nft_apply
NFT_SCRIPT="$(python3 - "$PB_MOCK_STATE" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get("nft") or "", end="")
PY
)"
printf '%s\n' "$NFT_SCRIPT" >"$T/mss.nft"
echo "--- сгенерированный MSS-clamp ---"
sed 's/^/    /' "$T/mss.nft"

echo
echo "== C0 синтаксис конфигураций"
if "$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | grep -q "syntax check OK"; then
	ok "dnsmasq --test: конфигурация корректна"
else
	no "dnsmasq --test не прошёл:"
	"$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | sed 's/^/       | /'
fi
if [ -n "${NFT:-}" ] && [ -x "${NFT:-}" ]; then
	if "$NFT" -c -f "$T/mss.nft" 2>"$T/nft.err"; then
		ok "nft -c: скрипт MSS-clamp принимается ядром ($("$NFT" --version | awk '{print $2}'))"
	else
		no "nft -c отверг скрипт MSS-clamp:"
		sed 's/^/       | /' "$T/nft.err"
	fi
else
	printf '  ---- NFT не задан — проверка скрипта MSS-clamp пропущена\n'
fi

# --- 2. стенд: veth + netns -------------------------------------------------
ip netns add "$NS"
ip link add "$VETH_H" type veth peer name "$VETH_C"
ip link set "$VETH_C" netns "$NS"
ip addr replace "$GW/24" dev "$VETH_H"
ip addr replace "$GW2/24" dev "$VETH_H"      # шлюз второй сессии на том же мосту
ip addr replace "$GW3/24" dev "$VETH_H"      # шлюз третьей сессии (…​.254 при IP …​.1)
ip link set "$VETH_H" up
ip netns exec "$NS" ip link set lo up

"$DNSMASQ" -C "$T/dnsmasq.conf" -d --log-dhcp >"$T/dnsmasq.log" 2>&1 &
DNSMASQ_PID=$!
sleep 1
kill -0 "$DNSMASQ_PID" 2>/dev/null || { echo "dnsmasq не запустился:"; sed 's/^/    /' "$T/dnsmasq.log"; exit 1; }

client() {	# $1=MAC, $2=метка → печатает rc udhcpc; окружение аренды в lease.$2.env
	ip netns exec "$NS" ip link set "$VETH_C" down
	ip netns exec "$NS" ip link set "$VETH_C" address "$1"
	ip netns exec "$NS" ip link set "$VETH_C" up
	rm -f "$T/udhcpc.$2.log" "$T/lease.$2.env"
	# обработчик udhcpc получает действие ($1 = bound/deconfig), поэтому файл
	# результата задаём переменной окружения, а не именем действия
	cat >"$T/lease.sh" <<'EOF'
#!/bin/sh
# обработчик udhcpc: сохраняем то, что реально пришло в аренде
env | grep -E '^(ip|subnet|router|dns|mtu|lease|serverid|staticroutes|msstaticroutes)=' >>"$LEASE_ENV" 2>/dev/null || true
EOF
	chmod +x "$T/lease.sh"
	# -O 1/121/249: клиент спрашивает маску и оба варианта classless-маршрутов,
	# поэтому в net24 они обязаны отсутствовать, а в strict32 — прийти
	ip netns exec "$NS" env "LEASE_ENV=$T/lease.$2.env" \
		timeout 20 busybox udhcpc -i "$VETH_C" -f -q -n -t 3 -T 4 \
		-O 1 -O 3 -O 6 -O 26 -O 121 -O 249 -s "$T/lease.sh" >"$T/udhcpc.$2.log" 2>&1
	echo "rc=$?"
}

echo
echo "== C1 привязанный MAC получает ровно IP сессии + опции 3/6/26"
RC="$(client "$MAC_BOUND" bound | cut -d= -f2)"
assert_eq "$RC" 0 "клиент получил аренду"
assert_has "$T/udhcpc.bound.log" "lease of $IP_CLIENT obtained" "IP клиента = IP сессии ($IP_CLIENT)"
assert_has "$T/lease.bound.env" "subnet=255.255.255.0" "net24 (умолчание): маска клиента /24 — как в предыдущих версиях"
assert_hasnt "$T/lease.bound.env" "staticroutes=" "net24: classless-маршрут (опция 121) не выдаётся"
assert_hasnt "$T/lease.bound.env" "msstaticroutes=" "net24: опция 249 не выдаётся"
assert_has "$T/dnsmasq.log" "DHCP, static leases only on 198.51.100.0" "режим 'static leases only' (динамического пула нет)"
LOG_LEASE="$(grep -o "lease time [0-9a-z]*" "$T/dnsmasq.log" | head -1)"
assert_eq "$LOG_LEASE" "lease time 2m" "лиз 2m (минимум dnsmasq: 60s зажимается до 120s)"
if grep -q "DHCPACK" "$T/dnsmasq.log"; then
	ok "сервер подтвердил аренду (DHCPACK)"
else
	no "в логе нет DHCPACK"
fi
# опции, которые увидел клиент (udhcpc раскладывает их в окружение обработчика)
assert_has "$T/lease.bound.env" "ip=$IP_CLIENT" "опция: адрес клиента"
assert_has "$T/lease.bound.env" "router=$GW" "опция 3: шлюз клиента = <IP/24>.1"
assert_has "$T/lease.bound.env" "dns=$DNS" "опция 6: DNS провайдера (usepeerdns)"
assert_has "$T/lease.bound.env" "mtu=1492" "опция 26: MTU 1492 (PPPoE)"
if grep -q "DHCPOFFER($VETH_H) $IP_CLIENT" "$T/dnsmasq.log"; then
	ok "OFFER отдан на $IP_CLIENT (не из пула, а из статической выдачи)"
else
	no "нет OFFER на $IP_CLIENT"
fi

echo
echo "== C2 чужой MAC не обслуживается"
RC="$(client "$MAC_ALIEN" alien | cut -d= -f2)"
assert_eq "$RC" 1 "чужой MAC аренду не получил"
assert_has "$T/dnsmasq.log" "DHCPDISCOVER($VETH_H) $MAC_ALIEN ignored" "в логе: запрос чужого MAC 'ignored'"

echo
echo "== C3 выдача строго по MAC: второй заход привязанного клиента — тот же IP"
RC="$(client "$MAC_BOUND" bound2 | cut -d= -f2)"
assert_eq "$RC" 0 "повторная аренда получена"
assert_has "$T/udhcpc.bound2.log" "lease of $IP_CLIENT obtained" "тот же клиент снова получает тот же IP"

echo
echo "== C4 две сессии в разных /24 на одном мосту: каждый клиент получает IP своей"
RC="$(client "$MAC_BOUND2" bound2s | cut -d= -f2)"
assert_eq "$RC" 0 "клиент второй сессии получил аренду"
assert_has "$T/udhcpc.bound2s.log" "lease of $IP2_CLIENT obtained" "IP клиента = IP сессии wan2 ($IP2_CLIENT)"
assert_has "$T/lease.bound2s.env" "router=$GW2" "опция 3 второй сессии: шлюз $GW2"
assert_has "$T/lease.bound2s.env" "dns=$DNS2" "опция 6 второй сессии: DNS $DNS2"
assert_has "$T/dnsmasq.log" "static leases only on 203.0.113.0" "вторая /24 объявлена как static-only"
assert_eq "$(grep -c '^dhcp-range=' "$PB_DNSMASQ_FILE")" 3 "в конфигурации три диапазона (по сессии)"

echo
echo "== C5 IP сессии …​.1: клиент получает шлюз …​.254 (не совпадает со своим адресом)"
assert_eq "$GW3" "192.0.2.254" "движок (pb_net24) при IP …​.1 назначает шлюзом …​.254"
RC="$(client "$MAC_BOUND3" bound3 | cut -d= -f2)"
assert_eq "$RC" 0 "клиент третьей сессии получил аренду"
assert_has "$T/udhcpc.bound3.log" "lease of $IP3_CLIENT obtained" "IP клиента = IP сессии (…​.1)"
assert_has "$T/lease.bound3.env" "router=$GW3" "опция 3 = …​.254 (адрес устройства), а не адрес клиента"
assert_has "$T/dnsmasq.log" "static leases only on 192.0.2.0" "третья /24 объявлена как static-only"
if [ "$GW3" != "$IP3_CLIENT" ]; then
	ok "адрес шлюза и адрес клиента различаются (ARP-конфликта нет)"
else
	no "адрес шлюза совпал с адресом клиента ($GW3)"
fi

echo
echo "== C6 strict32: клиент получает ровно /32 и маршрут по умолчанию опциями 121/249"
# Переключаем режим адресации клиента (карта S2-ДОП) и пересобираем конфигурацию
sed -i "s|^\toption addr_mode '[^']*'|\toption addr_mode 'strict32'|" "$PB_CONFIG"
pb_gen_dnsmasq
gen_dnsmasq_conf
echo "--- сгенерированная часть конфигурации (strict32) ---"
sed 's/^/    /' "$PB_DNSMASQ_FILE"
if "$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | grep -q "syntax check OK"; then
	ok "dnsmasq --test: конфигурация strict32 синтаксически корректна"
else
	no "dnsmasq --test не прошёл для strict32:"
	"$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | sed 's/^/       | /'
fi
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,1,255.255.255.255" "движок выдаёт /32 (опция 1) принудительно"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,121,0.0.0.0/0,$GW" "маршрут по умолчанию 121 → шлюз <IP/24>.1"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "маска диапазона остаётся /24"
# на устройстве движок перезапускает инстанс dnsmasq при изменении конфигурации
kill "$DNSMASQ_PID" 2>/dev/null
i=0
while [ "$i" -lt 25 ] && kill -0 "$DNSMASQ_PID" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
"$DNSMASQ" -C "$T/dnsmasq.conf" -d --log-dhcp >>"$T/dnsmasq.log" 2>&1 &
DNSMASQ_PID=$!
sleep 1
kill -0 "$DNSMASQ_PID" 2>/dev/null || { echo "dnsmasq не перезапустился под strict32:"; tail -5 "$T/dnsmasq.log"; exit 1; }
RC="$(client "$MAC_BOUND" strict | cut -d= -f2)"
assert_eq "$RC" 0 "клиент получил аренду в strict32"
assert_has "$T/lease.strict.env" "ip=$IP_CLIENT" "адрес клиента — IP сессии"
assert_has "$T/lease.strict.env" "subnet=255.255.255.255" "маска клиента — ровно /32 (опция 1)"
assert_has "$T/lease.strict.env" "staticroutes=0.0.0.0/0 $GW" "маршрут по умолчанию опцией 121 (RFC 3442) через шлюз <IP/24>.1"
assert_has "$T/lease.strict.env" "msstaticroutes=0.0.0.0/0 $GW" "тот же маршрут опцией 249 (MS)"
assert_has "$T/lease.strict.env" "router=$GW" "опция 3 — для клиентов, игнорирующих 121"
assert_has "$T/lease.strict.env" "dns=$DNS" "DNS провайдера в strict32 не потерялся"
assert_has "$T/lease.strict.env" "mtu=1492" "MTU клиента (опция 26) не потерялся"
# выдача работоспособна: адрес /32 + маршрут через шлюз → связь со шлюзом есть.
# Маршрут до самого шлюза клиентский DHCP-стек ставит сам (шлюз лежит вне
# клиентской /32 — это и есть смысл strict32): dhcpcd/systemd-networkd делают
# его «on-link», Windows — по опции 249. Здесь повторяем это явно.
ip netns exec "$NS" ip addr replace "$IP_CLIENT/32" dev "$VETH_C" 2>/dev/null
ip netns exec "$NS" ip route replace "$GW/32" dev "$VETH_C" scope link 2>/dev/null
ip netns exec "$NS" ip route replace default via "$GW" 2>/dev/null
if ip netns exec "$NS" busybox ping -c 1 -W 2 "$GW" >"$T/ping-strict.log" 2>&1; then
	ok "клиент с /32 и маршрутом через $GW видит шлюз (выдача применима)"
else
	no "клиент с /32 не достучался до шлюза:"
	sed 's/^/       | /' "$T/ping-strict.log"
fi
# клиент, чей IP заканчивается на …​.1: маршрут ведёт на адрес устройства …​.254
RC="$(client "$MAC_BOUND3" strict3 | cut -d= -f2)"
assert_eq "$RC" 0 "клиент третьей сессии получил аренду в strict32"
assert_has "$T/lease.strict3.env" "staticroutes=0.0.0.0/0 $GW3" "клиент с IP …​.1 получает маршрут на адрес устройства …​.254"
assert_hasnt "$T/lease.strict3.env" "staticroutes=0.0.0.0/0 $IP3_CLIENT" "маршрут не ведёт на адрес самого клиента"

echo
echo "== C7 смешанный режим (S10): клиент spoof-сессии получает IP своей сессии"
# Режим «MAC клиента на WAN» живёт на L2 (macvlan на порту провайдера) и не
# меняет L3: выдача DHCP, шлюз и DNS — те же, что у обычной сессии.
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=$MAC_BOUND4,$IP4_CLIENT,set:pb_wan4" \
	"выдача клиенту spoof-сессии сгенерирована как у обычной"
RC="$(client "$MAC_BOUND4" bound4 | cut -d= -f2)"
assert_eq "$RC" 0 "клиент spoof-сессии получил аренду"
assert_has "$T/udhcpc.bound4.log" "lease of $IP4_CLIENT obtained" "IP клиента = IP его сессии"
assert_has "$T/lease.bound4.env" "router=$GW" "шлюз клиента — общий адрес устройства"
assert_has "$T/lease.bound4.env" "dns=$DNS" "DNS — провайдера его сессии"
assert_eq "$(grep -c '^dhcp-range=' "$PB_DNSMASQ_FILE")" 3 \
	"spoof-сессия в той же /24 не создаёт второй диапазон (смешанный режим)"

echo
echo "== C8 net30 (карта S13): клиент получает /30, шлюз — сосед, трафик через шлюз"
# Ставим net30 (в поставке это умолчание), оставляем одну сессию wan1: клиент
# IP_CLIENT=198.51.100.5 → блок …​.4/30, шлюз устройства …​.6 (второй рабочий адрес).
sed -i "s|^\toption addr_mode '[^']*'|\toption addr_mode 'net30'|" "$PB_CONFIG"
rm -f "$(pb_state_file wan2)" "$(pb_state_file wan3)" "$(pb_state_file wan4)"
pb_gen_dnsmasq
gen_dnsmasq_conf
echo "--- сгенерированная часть конфигурации (net30) ---"
sed 's/^/    /' "$PB_DNSMASQ_FILE"
GW30="$(printf '%s\n' "$(pb_addr_plan "$IP_CLIENT" net30)" | awk '{ print $2 }')"
PFX30="$(printf '%s\n' "$(pb_addr_plan "$IP_CLIENT" net30)" | awk '{ print $4 }')"
assert_eq "$GW30" "198.51.100.6" "движок (pb_addr_plan) при IP …​.5 назначает шлюзом …​.6"
assert_eq "$PFX30" "30" "движок назначает клиенту маску /30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.4,static,255.255.255.252,2m" "диапазон /30 (static)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.6" "опция 3: шлюз — сосед внутри /30"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-option-force" "опции 1/121/249 в net30 не навязываются"
if "$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | grep -q "syntax check OK"; then
	ok "dnsmasq --test: конфигурация net30 (диапазон /30) синтаксически корректна"
else
	no "dnsmasq --test не прошёл для net30:"
	"$DNSMASQ" --test -C "$T/dnsmasq.conf" 2>&1 | sed 's/^/       | /'
fi

# Стенд под net30: на «мосту» остаётся только адрес шлюза …​.6/30 — иначе dnsmasq
# выбирает контекст по адресу интерфейса в сети диапазона (старые /24 снимаем).
kill "$DNSMASQ_PID" 2>/dev/null
i=0
while [ "$i" -lt 25 ] && kill -0 "$DNSMASQ_PID" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
ip addr flush dev "$VETH_H"
ip addr replace "$GW30/30" dev "$VETH_H"
ip link set "$VETH_H" up
"$DNSMASQ" -C "$T/dnsmasq.conf" -d --log-dhcp >>"$T/dnsmasq.log" 2>&1 &
DNSMASQ_PID=$!
sleep 1
kill -0 "$DNSMASQ_PID" 2>/dev/null || { echo "dnsmasq не перезапустился под net30:"; tail -5 "$T/dnsmasq.log"; exit 1; }

RC="$(client "$MAC_BOUND" net30 | cut -d= -f2)"
assert_eq "$RC" 0 "клиент получил аренду в net30"
assert_has "$T/udhcpc.net30.log" "lease of $IP_CLIENT obtained" "IP клиента = IP сессии ($IP_CLIENT)"
assert_has "$T/lease.net30.env" "subnet=255.255.255.252" "маска клиента — ровно /30 (по факту в аренде)"
assert_hasnt "$T/lease.net30.env" "subnet=255.255.255.0" "маска /24 клиенту не выдаётся (контроль net24)"
assert_has "$T/lease.net30.env" "router=$GW30" "опция 3: шлюз — второй рабочий адрес /30-блока"
assert_hasnt "$T/lease.net30.env" "router=$IP_CLIENT" "шлюз не равен адресу самого клиента"
assert_has "$T/lease.net30.env" "dns=$DNS" "DNS провайдера в net30 не потерялся"
assert_has "$T/lease.net30.env" "mtu=1492" "MTU клиента (опция 26) не потерялся"
assert_hasnt "$T/lease.net30.env" "staticroutes=" "net30 не требует опции 121 (маршрут работает по опции 3)"
if grep -q "DHCPACK" "$T/dnsmasq.log"; then ok "сервер подтвердил аренду в net30 (DHCPACK)"; else no "в логе нет DHCPACK для net30"; fi

# Клиент применяет аренду как обычный DHCP-клиент: адрес /30 и маршрут по
# умолчанию НА ШЛЮЗ-СОСЕДА (шлюз внутри /30, поэтому on-link — без 121/249).
ip netns exec "$NS" ip addr replace "$IP_CLIENT/30" dev "$VETH_C"
ip netns exec "$NS" ip route replace default via "$GW30" dev "$VETH_C"
ROUTE_GET="$(ip netns exec "$NS" ip route get 203.0.113.53 2>/dev/null)"
if printf '%s\n' "$ROUTE_GET" | grep -q "via $GW30"; then
	ok "маршрут клиента в интернет идёт через шлюз $GW30"
else
	no "маршрут клиента не идёт через $GW30: $ROUTE_GET"
fi
if ip netns exec "$NS" busybox ping -c 1 -W 2 "$GW30" >"$T/ping-net30.log" 2>&1; then
	ok "клиент с /30 реально видит шлюз $GW30 (ARP и L3 в порядке)"
else
	no "клиент с /30 не достучался до шлюза $GW30:"
	sed 's/^/       | /' "$T/ping-net30.log"
fi
# Обратный путь: адрес клиента лежит в /30-сети устройства — пинг с «моста» доходит
if ping -c 1 -W 2 "$IP_CLIENT" >"$T/ping-net30-back.log" 2>&1; then
	ok "устройство видит клиента по адресу $IP_CLIENT (обратный маршрут /30)"
else
	no "устройство не достучалось до клиента $IP_CLIENT:"
	sed 's/^/       | /' "$T/ping-net30-back.log"
fi

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
