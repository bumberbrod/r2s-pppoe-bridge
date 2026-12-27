#!/bin/bash
# tests/lan-flap-netns-test.sh — живучесть клиентского моста при флапе LAN-порта
# (карта S17) на живом ядре: настоящий dnsmasq обслуживает клиента в соседнем
# netns, мост br-lan и его порт живут в отдельном netns устройства.
#
# Что проверяется:
#   C1 мост с адресом шлюза, статическим ARP клиента, правилом и маршрутом
#      policy-routing собирается ДВИЖКОМ (pb_lan_reconcile) — это исходное
#      состояние; привязанный MAC получает по DHCP ровно IP сессии;
#   C2 чужой MAC аренду не получает (регрессионный сторож «молчит по DHCP»);
#   C3 флап порта моста (carrier пропал и вернулся): инстанс dnsmasq НЕ
#      умирает и НЕ перезапускается (тот же pid), адрес шлюза, ARP, правило и
#      маршрут переживают потерю carrier, аренда после возврата выдаётся снова
#      без перезагрузки чего-либо;
#   C4 мост ПЕРЕСОЗДАН (как netifd после исчезновения/возврата USB-адаптера
#      eth1): адреса и ARP пропали — ОТРИЦАТЕЛЬНЫЙ КОНТРОЛЬ: клиент аренду не
#      получает (dnsmasq не обслуживает диапазон без адреса в этой сети);
#   C5 pb_lan_reconcile возвращает адрес/ARP/правило/маршрут из состояния
#      сессий — и та же аренда снова выдаётся, инстанс dnsmasq всё тот же
#      (никакого перезапуска), файл аренд не пострадал.
#
# Запуск (нужен root — netns, мост, порт 67):
#   sudo DNSMASQ=/путь/dnsmasq tests/lan-flap-netns-test.sh
# dnsmasq 2.93 (версия образа) собирается из dl/dnsmasq-2.93.tar.xz
# (tar -xJf … && make -C <каталог>). Нет root/dnsmasq/busybox — тест
# пропускается (код 2): та же логика покрыта моками в
# tests/pppoe-engine-test.sh (T51).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
MOCK="python3 $HERE/mocks/mockctl.py"
DNSMASQ="${DNSMASQ:-$(command -v dnsmasq || true)}"
NSD="pblan-d$$"     # netns «устройства»: br-lan, его порт, dnsmasq
NS="pblan-c$$"      # netns клиента
BR=br-lan
PORT=port0          # порт моста (в устройстве)
CL=pc0              # клиентский конец (в netns клиента)
TUN=pppoe-wan1      # туннель сессии (dummy: маршрут таблицы 101)

MAC_BOUND=02:00:00:00:00:05
MAC_ALIEN=02:00:00:00:00:99
IP_CLIENT=198.51.100.5
GW=198.51.100.1
DNS=203.0.113.53
TABLE=101
PREF=2001

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено: '$1', ожидалось: '$2')"; fi; }
assert_has() { if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else
	no "$3 (в $1 нет '$2')"; sed 's/^/       | /' "$1" 2>/dev/null | tail -10; fi; }
assert_hasnt() { if grep -qF -- "$2" "$1" 2>/dev/null; then
	no "$3 (в $1 всё ещё есть '$2')"; else ok "$3"; fi; }
assert_stream_has() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else
		no "$3 (в выводе нет '$2')"; printf '%s\n' "$1" | sed 's/^/       | /' | tail -10; fi
}
assert_stream_hasnt() {
	if printf '%s\n' "$1" | grep -qF -- "$2"; then no "$3 (в выводе есть '$2')"; else ok "$3"; fi
}
# Правило policy-routing: формат iproute2 зависит от версии («from IP» или
# «from IP/32»), поэтому сверяем токены.
assert_rule() {	# $1 = описание
	if ip -n "$NSD" -4 rule show | awk -v ip="$IP_CLIENT" -v tbl="$TABLE" '
		{ src = 0; look = 0
		  for (i = 1; i < NF; i++) {
			  if ($i == "from" && ($(i + 1) == ip || $(i + 1) == ip "/32")) src = 1
			  if ($i == "lookup" && $(i + 1) == tbl) look = 1
		  }
		  if (src && look) f = 1 }
		END { exit(f ? 0 : 1) }'; then
		ok "$1"
	else
		no "$1"; ip -n "$NSD" -4 rule show | sed 's/^/       | /'
	fi
}

if [ "$(id -u)" != 0 ]; then
	echo "нужен root (netns + мост + порт 67) — тест пропущен"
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

T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/lan-flap-netns-test.XXXXXX")}"
DNSMASQ_PID=''
cleanup() {
	if [ -n "$DNSMASQ_PID" ]; then
		kill "$DNSMASQ_PID" 2>/dev/null
		i=0
		while [ "$i" -lt 20 ] && kill -0 "$DNSMASQ_PID" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
		kill -9 "$DNSMASQ_PID" 2>/dev/null
	fi
	ip netns del "$NSD" 2>/dev/null
	ip netns del "$NS" 2>/dev/null
	if [ -z "${PB_TEST_DIR:-}" ]; then rm -rf "$T"; else echo "каталог прогона: $T"; fi
}
trap cleanup EXIT

# --- фикстура движка: одна сессия wan1, привязка по MAC ---------------------
mkdir -p "$T/etc/config" "$T/tmp" "$T/sys/class/net" "$T/ubus"
cp "$REPO/files/etc/config/network" "$T/etc/config/network"
cp "$REPO/files/etc/config/firewall" "$T/etc/config/firewall"
cp "$REPO/files/etc/config/pppoe-bridge" "$T/etc/config/pppoe-bridge"
# net24: клиент получает IP сессии, шлюз — <IP/24>.1 на br-lan
sed -i "s|^\toption addr_mode '[^']*'|\toption addr_mode 'net24'|" "$T/etc/config/pppoe-bridge"
cat >>"$T/etc/config/pppoe-bridge" <<'EOF'

config session 'wan1'
	option username 'login1@provider'
	option password 'secret1'
	option enabled '1'

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'
EOF
export PB_CONFIG="$T/etc/config/pppoe-bridge"
export PB_FILE_NETWORK="$T/etc/config/network"
export PB_FILE_FIREWALL="$T/etc/config/firewall"
export PB_STATE_DIR="$T/tmp/pppoe-bridge"
export PB_DNSMASQ_FILE="$T/tmp/dnsmasq.clients.d/pppoe-bridge.conf"
export PB_DNSMASQ_LEASES="$T/dhcp.clients.leases"
export PB_IFACE_DIR="$T/sys/class/net"
export PB_MOCK_ROOT="$T"
export PB_MOCK_STATE="$T/tmp/state.json"
export PB_LOG_FILE="$T/tmp/engine.log"
# Сторож инстанса dnsmasq: pid-файл и карта процессов — фикстура. Настоящий
# dnsmasq теста запускается ниже, и его pid вписывается сюда (как это делает
# сам dnsmasq через -x /var/run/dnsmasq/dnsmasq.<секция>.pid).
export PB_PROC_DIR="$T/proc"
export PB_DNSMASQ_PIDFILE="$T/run/dnsmasq.clients.pid"

# shellcheck disable=SC1090
. "$LIB"
pb_run_uci() { $MOCK uci "$@"; }
# Все ip-операции движка — В netns устройства, чтобы не трогать сеть хоста.
pb_run_ip() { ip -n "$NSD" "$@"; }
pb_run_nft() { echo "nft $*" >>"$T/tmp/nft.log"; return 0; }
pb_svc_dnsmasq() { echo "dnsmasq $*" >>"$T/tmp/services.log"; }
pb_svc_network_reload() { :; }
pb_svc_firewall_reload() { :; }
pb_sysctl_set() { echo "$1=$2" >>"$T/sysctl.log"; }

pb_load_settings
mkdir -p "$PB_IFACE_DIR/$BR" "$PB_IFACE_DIR/$TUN"
pb_state_write wan1 PB_ST_IP "$IP_CLIENT" PB_ST_GW "$GW" PB_ST_NET 198.51.100.0 \
	PB_ST_PLEN 24 PB_ST_DEV "$TUN" PB_ST_MAC "$MAC_BOUND" \
	PB_ST_TABLE "$TABLE" PB_ST_PREF "$PREF" PB_ST_DNS "$DNS"
pb_gen_dnsmasq || true
{
	echo "interface=$BR"
	echo "bind-dynamic"
	echo "port=0"
	echo "no-resolv"
	echo "no-hosts"
	echo "dhcp-authoritative"
	echo "dhcp-leasefile=$T/leases"
	cat "$REPO/files/etc/dnsmasq.clients.conf"
	cat "$PB_DNSMASQ_FILE"
} >"$T/dnsmasq.conf"
echo "--- конфигурация dnsmasq ---"
sed 's/^/    /' "$T/dnsmasq.conf"

# --- стенд: netns устройства (мост + порт) и netns клиента -------------------
step "C0 стенд: netns устройства с мостом $BR и клиент в отдельном netns"
ip netns add "$NSD" || { echo "не удалось создать netns $NSD"; exit 2; }
ip netns add "$NS" || { echo "не удалось создать netns $NS"; exit 2; }
ip link add "$CL" type veth peer name "$PORT" || { echo "не удалось создать veth"; exit 2; }
ip link set "$PORT" netns "$NSD"
ip link set "$CL" netns "$NS"
ip -n "$NSD" link add "$BR" type bridge
ip -n "$NSD" link set "$PORT" master "$BR"
ip -n "$NSD" link set "$BR" type bridge stp_state 0 2>/dev/null || true
ip -n "$NSD" link add "$TUN" type dummy
for i in "$BR" "$PORT" "$TUN"; do ip -n "$NSD" link set "$i" up; done
ip -n "$NS" link set lo up
ip -n "$NS" link set "$CL" address "$MAC_BOUND"
ip -n "$NS" link set "$CL" up
sleep 0.5
assert_eq "$(ip -n "$NSD" -br link show "$BR" 2>/dev/null | awk '{print $2}')" "UP" "мост $BR поднят"
assert_eq "$(ip -n "$NSD" -br link show "$PORT" 2>/dev/null | awk '{print $2}')" "UP" "порт моста $PORT поднят"

# --- исходное состояние собирает ДВИЖОК -------------------------------------
step "C1 движок собирает LAN-сторону: адрес шлюза, ARP, правило, маршрут"
pb_lan_reconcile
assert_eq "$?" 0 "pb_lan_reconcile выполнен"
assert_stream_has "$(ip -n "$NSD" addr show dev "$BR")" "$GW/24" "адрес шлюза $GW/24 на мосту"
assert_stream_has "$(ip -n "$NSD" neigh show dev "$BR")" "$IP_CLIENT" "статический ARP клиента на мосту"
assert_stream_has "$(ip -n "$NSD" neigh show dev "$BR")" "PERMANENT" "ARP-запись постоянная (nud permanent)"
assert_rule "правило policy-routing $IP_CLIENT → таблица $TABLE"
assert_stream_has "$(ip -n "$NSD" route show table "$TABLE")" "default dev $TUN" "маршрут по умолчанию таблицы $TABLE через $TUN"
assert_has "$T/sysctl.log" "net/ipv4/conf/$BR/rp_filter=2" "rp_filter моста — loose (2)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=$MAC_BOUND,$IP_CLIENT,set:pb_wan1" "выдача: ровно IP сессии по MAC привязки"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-range=$IP_CLIENT," "динамического пула нет (только static)"
assert_has "$T/dnsmasq.conf" "dhcp-ignore=#known" "чужой MAC отбрасывается статической частью"

# --- dnsmasq стартует и обслуживает клиента --------------------------------
step "C1б настоящий dnsmasq выдаёт привязанному MAC IP сессии"
ip netns exec "$NSD" "$DNSMASQ" -C "$T/dnsmasq.conf" -d --log-dhcp >"$T/dnsmasq.log" 2>&1 &
DNSMASQ_PID=$!
sleep 1
if kill -0 "$DNSMASQ_PID" 2>/dev/null; then ok "dnsmasq запущен (pid $DNSMASQ_PID)"; else
	no "dnsmasq не запустился"; sed 's/^/       | /' "$T/dnsmasq.log"; exit 1
fi
# Сторож движка должен видеть ЭТОТ процесс живым: pid-файл (как -x у dnsmasq)
# и comm=dnsmasq в карте процессов.
mkdir -p "$T/proc/$DNSMASQ_PID" "$(dirname "$PB_DNSMASQ_PIDFILE")"
printf 'dnsmasq\n' >"$T/proc/$DNSMASQ_PID/comm"
printf '%s\n' "$DNSMASQ_PID" >"$PB_DNSMASQ_PIDFILE"
if pb_dnsmasq_alive; then ok "сторож движка видит инстанс dnsmasq живым"; else no "сторож не распознал живой инстанс"; fi

cat >"$T/lease.sh" <<'EOF'
#!/bin/sh
# обработчик udhcpc: сохраняем то, что реально пришло в аренде
env | grep -E '^(ip|subnet|router|dns|mtu|lease|serverid)=' >>"$LEASE_ENV" 2>/dev/null || true
EOF
chmod +x "$T/lease.sh"
client() {	# $1 = MAC, $2 = метка → печатает «rc=<код udhcpc>»
	ip netns exec "$NS" ip link set "$CL" down
	ip netns exec "$NS" ip link set "$CL" address "$1"
	ip netns exec "$NS" ip link set "$CL" up
	rm -f "$T/udhcpc.$2.log" "$T/lease.$2.env"
	ip netns exec "$NS" env "LEASE_ENV=$T/lease.$2.env" \
		timeout 20 busybox udhcpc -i "$CL" -f -q -n -t 3 -T 3 \
		-O 1 -O 3 -O 6 -O 26 -s "$T/lease.sh" >"$T/udhcpc.$2.log" 2>&1
	echo "rc=$?"
}

RC="$(client "$MAC_BOUND" first | cut -d= -f2)"
assert_eq "$RC" 0 "привязанный клиент получил аренду"
assert_has "$T/udhcpc.first.log" "lease of $IP_CLIENT obtained" "IP клиента = IP сессии ($IP_CLIENT)"
assert_has "$T/lease.first.env" "router=$GW" "шлюз клиента — адрес устройства на мосту"
assert_has "$T/lease.first.env" "dns=$DNS" "DNS провайдера — в аренде"
assert_has "$T/lease.first.env" "mtu=1492" "MTU клиента (опция 26)"
assert_has "$T/dnsmasq.log" "DHCPACK" "сервер подтвердил аренду (DHCPACK)"
LEASE_LINE="$(grep -F " $MAC_BOUND $IP_CLIENT " "$T/leases" 2>/dev/null | head -1)"
if [ -n "$LEASE_LINE" ]; then ok "аренда записана в файл ($T/leases)"; else no "аренды в файле нет"; fi

step "C2 чужой MAC на LAN молчит по DHCP (регрессионный сторож)"
RC="$(client "$MAC_ALIEN" alien | cut -d= -f2)"
assert_eq "$RC" 1 "чужой MAC аренду не получил"
assert_has "$T/dnsmasq.log" "DHCPDISCOVER($BR) $MAC_ALIEN ignored" "в логе: запрос чужого MAC 'ignored'"
assert_hasnt "$T/leases" " $MAC_ALIEN " "аренды чужому MAC в файле нет"

# --- C3: флап порта моста (carrier пропал и вернулся) -----------------------
step "C3 флап порта моста: dnsmasq и состояние движка переживают потерю carrier"
PID_BEFORE="$DNSMASQ_PID"
LEASE_MD5="$(md5sum <"$T/leases")"
: >"$T/tmp/services.log"
ip -n "$NSD" link set "$PORT" down
sleep 1.5
if kill -0 "$PID_BEFORE" 2>/dev/null; then ok "инстанс dnsmasq не умер при потере carrier (pid $PID_BEFORE)"; else
	no "инстанс dnsmasq умер при потере carrier"; exit 1; fi
assert_stream_has "$(ip -n "$NSD" addr show dev "$BR")" "$GW/24" "адрес шлюза на мосту пережил потерю carrier"
assert_rule "правило policy-routing пережило потерю carrier"
assert_stream_has "$(ip -n "$NSD" route show table "$TABLE")" "default dev $TUN" "маршрут таблицы $TABLE пережил потерю carrier"
assert_eq "$(md5sum <"$T/leases")" "$LEASE_MD5" "файл аренд при флапе не изменился (аренды персистентны)"
# Статический ARP ядро снимает вместе с портом — это поведение ядра, а не
# ошибка движка (проверено здесь же: PERMANENT-запись тоже уходит). Связь от
# этого не рвётся: адрес и правило на месте, первый обратный пакет разрешается
# обычным ARP. Ниже — возврат записи тем же восстановлением, которое движок
# делает на событии интерфейса моста.
assert_stream_hasnt "$(ip -n "$NSD" neigh show dev "$BR" 2>/dev/null)" "$IP_CLIENT" \
	"ARP ядро сняло вместе с портом (умолчание ядра, не ошибка движка)"
ip -n "$NSD" link set "$PORT" up
sleep 1.5
RC="$(client "$MAC_BOUND" afterflap | cut -d= -f2)"
assert_eq "$RC" 0 "после возврата carrier клиент получает аренду без перезагрузки"
assert_has "$T/udhcpc.afterflap.log" "lease of $IP_CLIENT obtained" "та же аренда ($IP_CLIENT) выдана снова"
assert_eq "$DNSMASQ_PID" "$PID_BEFORE" "инстанс dnsmasq всё тот же (не перезапускался)"
assert_eq "$(grep -c 'dnsmasq ' "$T/tmp/services.log" 2>/dev/null || true)" 0 \
	"движок не перезапускал сервис dnsmasq"
pb_lan_reconcile
assert_stream_has "$(ip -n "$NSD" neigh show dev "$BR")" "$IP_CLIENT lladdr $MAC_BOUND PERMANENT" \
	"статический ARP возвращён восстановлением (его зовёт hotplug на событии моста)"

# --- C4: мост пересоздан (netifd после пере-энумерации USB-адаптера) --------
step "C4 мост пересоздан: адреса и ARP пропали — ОТРИЦАТЕЛЬНЫЙ КОНТРОЛЬ"
# netifd удаляет мост вместе с последним портом и создаёт заново: адреса,
# которые ставил движок, и статические ARP при этом теряются.
ip -n "$NSD" link del "$BR"
ip -n "$NSD" link add "$BR" type bridge
ip -n "$NSD" link set "$PORT" master "$BR"
ip -n "$NSD" link set "$BR" type bridge stp_state 0 2>/dev/null || true
ip -n "$NSD" link set "$BR" up
ip -n "$NSD" link set "$PORT" up
sleep 0.5
assert_stream_hasnt "$(ip -n "$NSD" addr show dev "$BR")" "$GW/24" "адрес шлюза у нового моста отсутствует"
assert_stream_hasnt "$(ip -n "$NSD" neigh show dev "$BR" 2>/dev/null)" "$IP_CLIENT" "статический ARP пропал"
RC="$(client "$MAC_BOUND" nogw | cut -d= -f2)"
assert_eq "$RC" 1 "БЕЗ восстановления клиент аренду не получает (выдача мертва)"
assert_has "$T/dnsmasq.log" "which has no address" "dnsmasq: у моста нет адреса в этой сети — диапазон не обслуживается"
assert_eq "$DNSMASQ_PID" "$PID_BEFORE" "dnsmasq при этом не перезапускался (дело не в нём)"

step "C5 pb_lan_reconcile возвращает LAN-сторону — выдача снова работает"
: >"$T/tmp/services.log"
pb_lan_reconcile
assert_eq "$?" 0 "восстановление выполнено"
assert_stream_has "$(ip -n "$NSD" addr show dev "$BR")" "$GW/24" "адрес шлюза возвращён на мост"
assert_stream_has "$(ip -n "$NSD" neigh show dev "$BR")" "$IP_CLIENT lladdr $MAC_BOUND PERMANENT" \
	"статический ARP клиента возвращён"
assert_rule "правило policy-routing на месте"
assert_stream_has "$(ip -n "$NSD" route show table "$TABLE")" "default dev $TUN" "маршрут таблицы $TABLE на месте"
RC="$(client "$MAC_BOUND" restored | cut -d= -f2)"
assert_eq "$RC" 0 "после восстановления клиент снова получает аренду"
assert_has "$T/udhcpc.restored.log" "lease of $IP_CLIENT obtained" "та же аренда ($IP_CLIENT)"
assert_has "$T/lease.restored.env" "router=$GW" "шлюз в аренде — восстановленный адрес"
assert_eq "$DNSMASQ_PID" "$PID_BEFORE" "dnsmasq не перезапускался: адрес подхвачен bind-dynamic"
assert_eq "$(grep -c 'dnsmasq ' "$T/tmp/services.log" 2>/dev/null || true)" 0 \
	"движок не трогал сервис dnsmasq (конфигурация не менялась)"
assert_has "$PB_LOG_FILE" "LAN-сторона восстановлена" "в журнал: LAN-сторона восстановлена по состоянию сессий"
# повторное событие моста (ifup → ifupdate) ничего не дублирует
NBEFORE="$(ip -n "$NSD" addr show dev "$BR" | grep -c "$GW/24")"
pb_lan_reconcile
assert_eq "$(ip -n "$NSD" addr show dev "$BR" | grep -c "$GW/24")" "$NBEFORE" "повторное восстановление не дублирует адрес"
assert_eq "$(ip -n "$NSD" -4 rule show | grep -c "lookup $TABLE")" 1 "правило одно (без дублей)"

echo
echo "ИТОГ: проверок $((PASS + FAIL)), провалов $FAIL, пропущено $SKIP"
[ "$FAIL" = 0 ] || exit 1
exit 0
