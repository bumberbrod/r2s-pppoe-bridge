#!/bin/bash
# tests/pppoe-engine-test.sh — прогон логики движка PPPoE→IP/DHCP на хосте.
#
# Что проверяется (без железа, на моках внешних команд):
#   T1  генерация /etc/config/network по включённым сессиям (proto pppoe, порт
#       провайдера, логин/пароль; выключенная сессия не попадает);
#   T2  идемпотентность генерации (повторный вызов не меняет файл);
#   T3  выключение сессии убирает её секцию из network;
#   T4  зона wan firewall получает сессии (и не дублирует их при повторе);
#   T5  ifup: публичный IP снят с ppp, <IP/24>.1 на клиентском мосту,
#       ip rule/table, статический ARP, конфигурация DHCP клиентского сегмента;
#   T6  идемпотентность ifup: двойной вызов (как ifup+ifupdate) не создаёт
#       дублей правил/адресов/соседей/строк dhcp-host;
#   T7  выдача ровно PPPoE-IP по MAC; чужой MAC в выдачах отсутствует, в сегменте
#       нет динамического пула (только <сеть>,static) + dhcp-ignore=#known;
#   T8  смена IP сессии: старые правило/ARP убраны, новые поставлены, аренда
#       клиента сброшена (bounce), инстанс dnsmasq перезапущен;
#   T9  ifdown: полная чистка (правила, маршрут таблицы, адрес шлюза, ARP,
#       выдачи dnsmasq, устройство в MSS-clamp);
# T10 отсутствие NAT: masq=0 во всех зонах, в nft-скрипте нет nat/masquerade;
#   T11 синтаксис: sh -n для всех скриптов overlay + shellcheck (если есть);
#   T12 (Ф1) логин/пароль с «|» и кавычкой проходят в network без искажений;
#   T13 (Ф2) hotplug не захватывает чужой интерфейс с именем сессии;
#   T14 (Ф3) сдвиг индексов (выключение wan1) не сносит правила выжившей wan2;
#   T15 (Ф5) имя сессии длиннее 9 символов отбраковано (pppoe-<имя> ≤ IFNAMSIZ−1);
#   T16 (Ф6) IP сессии …​.1: адрес устройства не совпадает с адресом клиента (…​.254);
#   T17 (Ф8) опция 26 (MTU клиентов) генерируется из settings.mtu;
#   T18 (Ф9) невалидные DNS провайдера отбрасываются;
#   T19 (Ф4) MSS-clamp = MTU туннеля − 40 (порог и значение);
#   T20 (Ф7) временные файлы уникальны (.$$) — гонка reload ↔ hotplug;
#   T21 (R1) потерянный state-файл сессии не сносит правило/маршрут ЧУЖОЙ живой
#       сессии (pb_state_read обнуляет PB_ST_* перед проверкой файла);
#   T22 (М1) смена IP внутри той же /24 убирает с моста прежний адрес шлюза
#       (…​.254 → …​.1), но не трогает адрес шлюза соседней сессии; там же —
#       ifdown, после которого адрес уходящей сессии больше никем не нужен;
#   T23 IP сессии …​.255 (broadcast /24) не раскладывается в /24 — сессия не
#       поднимается, выдача DHCP по ней не выпускается;
#   T24 (ДОП-1) addr_mode net24 (умолчание): фрагмент dnsmasq как раньше, без
#       опций /32; мусор в addr_mode → умолчание + сообщение в лог;
#   T25 (ДОП-1) addr_mode strict32: клиенту опцией 1 — /32, маршрут по умолчанию
#       опциями 121 (RFC 3442) и 249 (MS) на шлюз <IP/24>.1 (и …​.254 при IP …​.1),
#       опция 3 остаётся, маска dhcp-range — по-прежнему /24;
#   T26 (ДОП-1) session.addr_mode переопределяет settings.addr_mode в обе стороны
#       (в том числе для секции с `option name`);
#   T27 (ДОП-2) секция сети: keepalive = '<lcp_echo_failure> <lcp_echo_interval>'
#       (раскладка ppp.sh → lcp-echo-interval/failure), authfail 1 и holdoff из
#       redial_holdoff — по умолчанию и после переопределения;
#   T28 (ДОП-2) отказ аутентификации: пауза redial_auth_holdoff, автоподъём netifd
#       подавлен (ifdown), по истечении паузы таймер поднимает сессию ровно один
#       раз, успешный подъём обнуляет счётчик;
#   T29 (ДОП-2) обычный обрыв: пауза redial_holdoff ×2^(n−1) с пределом
#       redial_max_holdoff (живой прогон двух неудач подряд), остановка по
#       запросу (USER_REQUEST) и уже поднявшаяся сессия повтор не назначают;
#   T30 (ДОП-2) выключение сессии и stop движка снимают назначенную паузу и
#       глушат таймер; T31 — status показывает режим адресации и висящую паузу;
#   T32 (ДОП-2) набор не запущен (netifd не принял вызов) — движок не теряет
#       сессию, а назначает повтор заново;
#   T33 (ДОП-2) hotplug реагирует на ifdown/ifup-failed/free (проверка склейки
#       скрипта с движком; сам netifd на хосте сборки недоступен).
# Карта S10 (MAC клиента на WAN, macvlan-spoof):
#   T34 spoof-сессия: секция config device type macvlan (pvmacN, ifname порта,
#       MAC клиента) + pppoe на pvmacN; обычная сессия остаётся на eth0;
#       идемпотентность; pppd получит nic-pvmacN (раскладка proto_pppoe_setup);
#   T35 «ждёт привязки»: включённый режим без привязки — секции сети нет,
#       состояние waiting, это не ошибка; появилась привязка — сессия поднялась
#       на своём macvlan;
#   T36 отказы валидации (секции и macvlan не создаются, причина в состоянии
#       и логе): две привязки на одну сессию, MAC не unicast, broadcast,
#       нулевой MAC, MAC самого R2S, один MAC в двух spoof-сессиях;
#   T37 смена MAC привязки на живой: ifdown → перегенерация device → ifup
#       (строго в этом порядке); reload без изменений сессию не дёргает;
#   T38 удаление привязки: сессия опущена, «ждёт привязки», повтор не назначается;
#   T39 клиент офлайн (нет аренды) — сессия не трогается (привязка
#       административная);
#   T40 смешанный режим: обычная + spoof одновременно (правила, выдачи);
#   T41 сторож релея (S9) пропускает MAC spoof-сессий и перегенерируется при
#       смене/удалении привязки;
#   T42 обрыв/PADT: повтор на том же macvlan, MAC не меняется;
#   T43 имя pvmacN занято устройством (сессия отбракована), status/doctor
#       показывают WAN-MAC / «ждёт привязки» / предупреждение об отсутствии
#       аренды, stop движка снимает состояние режима;
#   T44 выключение режима на ЖИВОЙ сессии (spoof→off): ifdown → device обратно
#       на порт провайдера → ifup строго в этом порядке, секция pvmacN и
#       состояние режима сняты, повторный reload без изменений сессию не трогает.
#
# Карты S12/S15 (входящий форвардинг WAN→LAN):
#   T45 политика входящих у КАЖДОЙ привязки (карта S15): option inbound_mode
#       ('all' без опции / 'none' / 'ports' + list inbound_port) и правило
#       firewall на привязку с dest_ip = IP клиента этой сессии (all — одно
#       правило proto 'all', ports — правило на каждый порт без proto, fw4 →
#       tcp+udp). Проверки: два клиента с РАЗНЫМИ политиками — правила scoped
#       по dest_ip и не пересекаются; смена IP сессии обновляет dest_ip;
#       сокращение списка портов снимает лишние правила; удаление привязки и
#       ifdown снимают правила; невалидная политика отвергается ТОЛЬКО у своей
#       привязки (firewall не тронут, причина в логе/status/doctor); заморозка
#       не переживает сессию: ifdown и смена IP снимают правило и у привязки с
#       невалидной политикой, нового правила не ставят (фикс К1 ревью S15);
#       устаревшая настройка settings.inbound_mode/list inbound_port работает
#       умолчанием для привязок без своей опции (миграция) и отмечается в логе;
#       правила старой схемы inbound_N снимаются генерацией; на конфиге образа
#       (без привязок) правил нет вовсе, а статического транзита wan→lan образ
#       больше не содержит (иначе зонный транзит перекрыл бы политику).
#
# Карта S16 (флап WAN — сдвиг редиала сессий):
#   T47 генерация: у сессий разные option holdoff, монотонно разнесённые по
#       номеру включённой сессии (holdoff + (i−1)×redial_stagger), номер
#       пересчитывается при выключении сессии (стабильно с table/pref), шаг 0 —
#       сдвига нет, начальная пауза ограничена redial_max_holdoff; рост паузы
#       ×2 идёт от паузы СВОЕЙ сессии, auth-пауза тоже со сдвигом;
#   T48 имитация флапа eth0 (мок линка/netifd): все четыре включённые сессии
#       уходят в down, паузы у них разные и монотонные, автоподъём netifd
#       подавлен у всех, по возвращении carrier каждая набирает ровно один раз
#       в свой срок, никто не потерян (правила/выдачи DHCP всех четырёх на
#       месте), сторож релея флап переживает (таблицу за окно флапа не снимали,
#       после возврата carrier она на месте);
#   T49 смена IP после редиала — перегенерация (регрессия S2): правило
#       policy-routing, ARP, выдача DHCP и правило входящих следуют за новым
#       адресом, старых записей не остаётся, аренда клиента сброшена;
#   T50 отрицательный контроль: шаг 0 выключает сдвиг, мусор в redial_stagger —
#       умолчание 3 с и запись в лог, неизвестная сессия считается как первая
#       (без сдвига), сессии не набирают раньше своей паузы, auth-пауза сдвигом
#       не сокращается.
#
# Карта S17 (живучесть при флапе LAN-порта):
#   T51 флап клиентского моста (netifd пересоздал br-lan): адреса шлюзов и
#       статические ARP, поставленные движком, пропадают — pb_lan_reconcile
#       возвращает их из состояния сессий; policy-routing (ip rule/table 100+N)
#       и маршруты проверяются и восстанавливаются; аренды и конфигурация
#       dnsmasq не меняются, инстанс НЕ перезапускается; повторный вызов
#       побитово ничего не меняет; опущенная сессия не возвращается
#       (отрицательный контроль); сторож pb_dnsmasq_ensure поднимает мёртвый
#       инстанс и не трогает живой; hotplug-скрипт вызывает восстановление
#       именно на событии интерфейса моста.
#
# Карта S18 («залипшая» сессия BRAS после обрыва канала):
#   T52 отказ аутентификации сразу после обрыва канала (сессия РАБОТАЛА, креды
#       те же, падение не по нашей просьбе) — короткая пауза
#       redial_stale_holdoff вместо auth-паузы, лестница ×2 до auth-паузы,
#       успешный подъём снимает подозрение, автоподъём подавлен;
#   T53 отрицательный контроль: сессия ни разу не работала, пароль правили
#       после разрыва, разрыв старше redial_stale_window, остановка по
#       USER_REQUEST, мусор в redial_stale_* → полная auth-пауза и умолчания
#       с записью в журнал;
#   T54 флап двух сессий: короткие паузы разные (со сдвигом redial_stagger),
#       status/doctor показывают пометку, сессии набирают ровно по одному разу,
#       stop движка снимает состояние S18.
#
# Запуск: tests/pppoe-engine-test.sh
# Требуется: python3 (моки), sh; shellcheck — опционально.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LIB="$REPO/files/usr/lib/pppoe-bridge/common.sh"
MOCK="python3 $HERE/mocks/mockctl.py"
T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/pppoe-engine-test.XXXXXX")}"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

# assert_eq <факт> <ожидаемое> <описание>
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
# assert_count <файл> <шаблон grep -c> <ожидаемое число> <описание>
assert_count() {
	local n
	n=$(grep -cF -- "$2" "$1" 2>/dev/null || true)
	assert_eq "${n:-0}" "$3" "$4"
}
# Для проверок ВЫВОДА команды (не файла): assert_has/assert_hasnt принимают путь,
# поэтому раньше проверки вида assert_hasnt "$(st_nft)" ... проходили вхолостую
# (grep ругался на отсутствующий файл и возвращал ошибку).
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

# --- фикстура ---------------------------------------------------------------
# Конфигурация движка (две включённые сессии, одна выключенная, привязки по MAC)
# в функции: каждый сценарий должен стартовать с одного и того же конфига.
# Режим адресации фиксируется явно (карта S13): в поставке умолчание — net30,
# а сценарии T5–T26 проверяют поведение net24 (шлюз <IP/24>.1). Проверки
# самого net30 — в блоке T46 (там ключ переключается намеренно).
cfg_fixture() {
	cp "$REPO/files/etc/config/pppoe-bridge" "$T/etc/config/pppoe-bridge"
	# явный net24 (ключ в поставке есть — правим значение на месте)
	sed -i "s|^	option addr_mode '[^']*'|	option addr_mode 'net24'|" \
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
	option enabled '0'

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'

config binding
	option mac '02:00:00:00:00:06'
	option session 'wan2'
EOF
}

rm -rf "$T"
mkdir -p "$T/etc/config" "$T/tmp" "$T/sys/class/net" "$T/ubus"
cp "$REPO/files/etc/config/network" "$T/etc/config/network"
cp "$REPO/files/etc/config/firewall" "$T/etc/config/firewall"
cfg_fixture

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
# Карта S17: карта процессов и pid-файл инстанса dnsmasq — фикстура, чтобы
# сторож pb_dnsmasq_alive/ensure проверялся без настоящего dnsmasq.
export PB_PROC_DIR="$T/proc"
export PB_DNSMASQ_PIDFILE="$T/run/dnsmasq.clients.pid"

SVC_LOG="$T/tmp/services.log"
SYSCTL_LOG="$T/tmp/sysctl.log"
NETIFD_LOG="$T/tmp/netifd.log"
# журнал вызовов nft (пишет мок mockctl.py): состояние ip/nft в моке хранит
# только ПОСЛЕДНИЙ скрипт, а «таблицу сторожа за флап никто не снимал»
# проверяется по истории вызовов (карта S16)
NFTLOG="$T/tmp/nft.log"
: >"$SVC_LOG"
: >"$SYSCTL_LOG"
: >"$NETIFD_LOG"
: >"$NFTLOG"

# shellcheck disable=SC1090
. "$LIB"

# --- подмена внешних команд -------------------------------------------------
pb_run_uci() { $MOCK uci "$@"; }
pb_run_ip() { $MOCK ip "$@"; }
pb_run_nft() { $MOCK nft "$@"; }
pb_jsonfilter() { $MOCK jsonfilter "$@"; }
pb_svc_dnsmasq() { echo "dnsmasq $*" >>"$SVC_LOG"; }
pb_svc_network_reload() { echo "network reload" >>"$SVC_LOG"; echo "network reload" >>"$NETIFD_LOG"; }
pb_svc_firewall_reload() { echo "firewall reload" >>"$SVC_LOG"; }
pb_sysctl_set() { echo "$1=$2" >>"$SYSCTL_LOG"; }
pb_run_ubus() {		# $1=call $2=network.interface.<имя> $3=метод (status|up|down)
	local iface="${2#network.interface.}" method="${3:-status}"
	case "$method" in
	up | down)
		# netifd на хосте сборки нет: фиксируем вызовы движка (подъём по
		# таймеру паузы и подавление автоподъёма), сценарий сам решает,
		# чем закончится набор — статус меняется через ubus_set/ubus_fail.
		# UBUS_UP_FAIL=1 — имитация «netifd не принял вызов».
		echo "netifd $method $iface" >>"$NETIFD_LOG"
		if [ "$method" = up ] && [ -n "${UBUS_UP_FAIL:-}" ]; then return 1; fi
		return 0
		;;
	esac
	[ -f "$T/ubus/$iface.json" ] || return 1
	cat "$T/ubus/$iface.json"
}

# состояние «поднятой сессии» для netifd-мока
ubus_set() {		# $1=сессия $2=ip $3=dns-строка (через запятую)
	local dns_json="[]"
	if [ -n "$3" ]; then
		dns_json="[\"$(printf '%s' "$3" | sed 's/,/","/g')\"]"
	fi
	cat >"$T/ubus/$1.json" <<EOF
{"interface":"$1","up":true,"autostart":true,"l3_device":"pppoe-$1","ipv4-address":[{"address":"$2","mask":32,"peer":"100.64.0.1"}],"dns-server":$dns_json}
EOF
	echo "pppoe-$1" >"$PB_IFACE_DIR/pppoe-$1"
}

# состояние «сессия упала»: $1=сессия, $2=код ошибки netifd ('' — нет ошибки),
# $3=autostart (0|1 — 1 значит, что netifd собирается/уже начал набирать сам)
ubus_fail() {
	local s="$1" code="$2" auto="${3:-0}" errs='' auto_json=false
	[ -n "$code" ] && errs=",\"errors\":[{\"subsystem\":\"pppoe\",\"code\":\"$code\"}]"
	[ "$auto" = 1 ] && auto_json=true
	cat >"$T/ubus/$s.json" <<EOF
{"interface":"$s","up":false,"autostart":$auto_json,"l3_device":"pppoe-$s","ipv4-address":[],"dns-server":[]$errs}
EOF
	rm -f "$PB_IFACE_DIR/pppoe-$s"
}
ubus_del() { rm -f "$T/ubus/$1.json" "$PB_IFACE_DIR/pppoe-$1"; }

mget() { pb_run_uci -q get "$1"; }		# чтение UCI через мок
mip() { $MOCK ip "$@"; }
st_nft() { $MOCK nft list ruleset; }
st_ip_state() { cat "$PB_MOCK_STATE"; }

# Реконструкция разбора keepalive из /lib/netifd/proto/ppp.sh образа (строки
# 137–141): именно она решает, какие аргументы ppp.sh передаст pppd. Проверяем,
# что из UCI уходит lcp-echo-failure = первое поле, lcp-echo-interval = второе.
ppp_args_from_keepalive() {
	local keepalive="$1" lcp_failure lcp_interval lcp_adaptive='lcp-echo-adaptive'
	lcp_failure="${keepalive%%[, ]*}"
	lcp_interval="${keepalive##*[, ]}"
	[ "${lcp_failure:-0}" -lt 1 ] && lcp_failure=''
	[ "$lcp_interval" != "$keepalive" ] || lcp_interval=5
	printf 'lcp-echo-interval %s lcp-echo-failure %s %s' "$lcp_interval" "$lcp_failure" "$lcp_adaptive"
}

# cfg_set <ключ> <значение> — переписать option в рабочем конфиге движка.
# Дописывать вторую секцию `config settings` нельзя: движок (как и uci) берёт
# ПЕРВОЕ значение ключа в файле, а в поставке значения уже заданы явно.
cfg_set() {
	if grep -q "^	option $1 '" "$PB_CONFIG"; then
		sed -i "s|^	option $1 '[^']*'|	option $1 '$2'|" "$PB_CONFIG"
	else
		sed -i "/^config settings 'settings'\$/,/^\$/ s|^\(	option usb_serial .*\)|\1\n	option $1 '$2'|" "$PB_CONFIG"
	fi
}

runtime_reset() {
	rm -rf "$T/tmp/pppoe-bridge" "$T/tmp/dnsmasq.clients.d" "$T/tmp/dhcp.clients.leases" "$PB_MOCK_STATE" "$T/ubus" "$T/run" "$T/proc"
	: >"$SVC_LOG"; : >"$SYSCTL_LOG"; : >"$NETIFD_LOG"; : >"$NFTLOG"
	cp "$REPO/files/etc/config/network" "$T/etc/config/network"
	cp "$REPO/files/etc/config/firewall" "$T/etc/config/firewall"
	mkdir -p "$T/ubus"
	cfg_fixture
}

# --- помощники карты S10 (MAC клиента на WAN) ------------------------------
# MAC портов самого устройства в sysfs-моке: на них проверяется запрет
# «MAC привязки = MAC самого R2S».
mac_fixture() {
	local d mac
	for d in eth0 eth1 br-lan usb0 br-mgmt; do
		case "$d" in
		eth0) mac=02:00:00:00:aa:01 ;;
		eth1) mac=02:00:00:00:aa:02 ;;
		br-lan) mac=02:00:00:00:aa:03 ;;
		usb0) mac=02:00:00:00:aa:04 ;;
		br-mgmt) mac=02:00:00:00:aa:05 ;;
		esac
		mkdir -p "$PB_IFACE_DIR/$d"
		printf '%s\n' "$mac" >"$PB_IFACE_DIR/$d/address"
	done
}

# spoof_on <сессия> — включить client_mac_mode у сессии из фикстуры
spoof_on() {
	sed -i "/^config session '$1'\$/,/^\$/ s/^	option enabled '1'\$/	option enabled '1'\n	option client_mac_mode '1'/" "$PB_CONFIG"
}

# spoof_off <сессия> — выключить client_mac_mode у сессии (админ снимает режим)
spoof_off() {
	sed -i "/^config session '$1'\$/,/^\$/ s/^\toption client_mac_mode '1'\$/\toption client_mac_mode '0'/" "$PB_CONFIG"
}

# rebind <старый MAC> <новый MAC> — перебиндить MAC привязки (админ меняет MAC)
rebind() {
	sed -i "s/^\(	option mac '\)$1\('\)$/\1$2\2/" "$PB_CONFIG"
}

# binding_to <старая сессия> <новая сессия> — увести привязку на другую сессию
# (для движка это то же, что удалить привязку: сессия остаётся без MAC).
binding_to() {
	sed -i "s/^\(	option session '\)$1\('\)$/\1$2\2/" "$PB_CONFIG"
}

# relay_on — включить релей (карта S9/S10: сторож с MAC spoof-сессий)
relay_on() {
	sed -i "/^config relay 'relay'\$/,/^\$/ s/^	option enabled '0'\$/	option enabled '1'/" "$PB_CONFIG"
}

# =========================== T1: генерация network ==========================
step "T1 генерация /etc/config/network по включённым сессиям"
runtime_reset
pb_load_settings
pb_gen_network
assert_eq "$(mget network.wan1.proto)" pppoe "wan1: proto pppoe"
assert_eq "$(mget network.wan1.device)" eth0 "wan1: физический порт провайдера eth0"
assert_eq "$(mget network.wan1.username)" 'login1@provider' "wan1: логин перенесён"
assert_eq "$(mget network.wan1.password)" 'secret1' "wan1: пароль перенесён"
assert_eq "$(mget network.wan1.mtu)" 1492 "wan1: MTU 1492"
assert_eq "$(mget network.wan2.proto)" pppoe "wan2: proto pppoe"
assert_eq "$(mget network.wan3)" "" "выключенная wan3 в network не попала"
assert_eq "$(grep -c "^config interface 'wan[0-9]" "$PB_FILE_NETWORK")" 2 "в network ровно две секции сессий"

# ======================= T2: идемпотентность генерации ======================
step "T2 идемпотентность генерации network"
SUM1="$(md5sum <"$PB_FILE_NETWORK")"
if pb_gen_network; then
	no "повторная генерация сообщила об изменениях"
else
	ok "повторная генерация изменений не нашла"
fi
assert_eq "$(md5sum <"$PB_FILE_NETWORK")" "$SUM1" "файл network байт-в-байт тот же"

# ==================== T3: выключение сессии убирает секцию ==================
step "T3 выключение сессии убирает её из network"
sed -i "s/^config session 'wan2'/config session 'wan2x'/" "$PB_CONFIG"
pb_gen_network
assert_eq "$(mget network.wan2)" "" "секция wan2 удалена (имя сессии исчезло)"
assert_eq "$(mget network.wan2x.proto)" pppoe "новая сессия wan2x разложена"
sed -i "s/^config session 'wan2x'/config session 'wan2'/" "$PB_CONFIG"
pb_gen_network
assert_eq "$(mget network.wan2.proto)" pppoe "возврат имени сессии снова даёт секцию wan2"

# ========================= T4: firewall зона wan ============================
step "T4 зона wan получает сессии PPPoE"
pb_gen_firewall
assert_eq "$(mget firewall.wan.network)" 'wan wan1 wan2' "list network зоны wan = wan + сессии"
if pb_gen_firewall; then
	no "повторная генерация firewall сообщила об изменениях"
else
	ok "повторная генерация firewall без изменений (нет дублей в списке)"
fi
assert_eq "$(mget firewall.wan.network)" 'wan wan1 wan2' "список зоны wan не задублирован"

# ==================== T5: ifup — правила, адрес, DHCP, ARP ==================
step "T5 ifup сессии: policy-routing, адрес шлюза, ARP, выдачи DHCP"
runtime_reset
# как на устройстве: сначала init.d раскладывает сессии в /etc/config/network
# (секции с маркером pbridge), и уже потом netifd шлёт ifup — движок обрабатывает
# только СВОИ секции (проверка Ф2), поэтому без генерации шага нет
pb_gen_network
printf '1480000000 02:00:00:00:00:05 198.51.100.5 * 01:02:00:00:00:05\n' >"$PB_DNSMASQ_LEASES"
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(mip addr show dev pppoe-wan1 | wc -l)" 0 "публичный IP снят с ppp-интерфейса (addr flush)"
assert_eq "$(mip addr show dev br-lan | tr -s ' ' | awk '{$1="";$2="";print}' | tr -d ' ')" "198.51.100.1/24" "устройство занимает <IP/24>.1 на клиентском мосту"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "ip rule: from 198.51.100.5/32"
assert_has "$PB_MOCK_STATE" '"table": 101' "ip rule: таблица 100+N = 101"
assert_has "$PB_MOCK_STATE" '"pref": 2001' "ip rule: приоритет 2001 (без коллизий с fw4/netifd)"
assert_has "$PB_MOCK_STATE" '"dev": "pppoe-wan1"' "маршрут по умолчанию в таблице сессии"
assert_has "$PB_MOCK_STATE" '"198.51.100.5"' "статический ARP на клиента"
assert_has "$PB_MOCK_STATE" '"lladdr": "02:00:00:00:00:05"' "ARP указывает на MAC клиента"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "DHCP: диапазон только static (нет динамического пула)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.5,set:pb_wan1" "DHCP: MAC клиента → ровно IP сессии"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.1" "DHCP: шлюз клиента = <IP/24>.1"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,6,203.0.113.53" "DHCP: DNS провайдера (usepeerdns)"
assert_has "$SVC_LOG" "dnsmasq stop clients" "инстанс dnsmasq 'clients' перезапущен под новую конфигурацию"

# ================== T6: идемпотентность ifup (ifup + ifupdate) ==============
step "T6 повторный ifup (ifupdate) не создаёт дублей"
pb_session_up wan1 pppoe-wan1
assert_count "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' 1 "правило from <IP>/32 ровно одно"
assert_count "$PB_MOCK_STATE" '"pref": 2001' 1 "правило с приоритетом 2001 ровно одно"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "адрес <IP/24>.1 на мосту ровно один"
assert_count "$PB_MOCK_STATE" '"198.51.100.5"' 1 "ARP-запись ровно одна"
assert_count "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05" 1 "строка dhcp-host ровно одна"
assert_hasnt "$PB_DNSMASQ_FILE" "02:00:00:00:00:99" "чужого MAC нет в выдачах"
assert_eq "$(grep -c 'dnsmasq stop' "$SVC_LOG")" 1 "перезапуск dnsmasq был один раз (конфигурация не менялась)"

# ===================== T7: ровно PPPoE-IP по MAC, чужой MAC =================
step "T7 выдача строго по MAC; чужой MAC не обслуживается"
assert_hasnt "$PB_DNSMASQ_FILE" "02:00:00:00:00:99" "чужого MAC нет в выдачах"
assert_eq "$(grep -c '^dhcp-host=' "$PB_DNSMASQ_FILE")" 1 "в выдачах ровно одна привязка (только wan1)"
assert_has "$REPO/files/etc/dnsmasq.clients.conf" "dhcp-ignore=#known" "чужие MAC игнорируются (dhcp-ignore)"
assert_eq "$(grep -c 'dhcp-range=.*,static' "$PB_DNSMASQ_FILE")" 1 "динамического пула нет: только static-диапазон"

# ========================= T8: смена IP сессии ==============================
step "T8 смена IP сессии: обновление правил и сброс аренды клиента"
ubus_set wan1 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_has "$PB_MOCK_STATE" '"198.51.100.9"' "новый IP клиента прописан (ARP)"
assert_hasnt "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "старое правило удалено"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.9/32"' "новое правило добавлено"
assert_hasnt "$PB_MOCK_STATE" '"198.51.100.5"' "старая ARP-запись удалена"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "адрес шлюза не задублирован"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.9,set:pb_wan1" "выдача DHCP обновлена на новый IP"
assert_eq "$(wc -l <"$PB_DNSMASQ_LEASES" | tr -d ' ')" 0 "аренда клиента сброшена (bounce)"
assert_count "$SVC_LOG" "dnsmasq stop clients" 2 "инстанс dnsmasq перезапущен повторно (смена IP)"

# ============================ T9: ifdown ====================================
step "T9 ifdown: полная чистка"
pb_session_down wan1
assert_hasnt "$PB_MOCK_STATE" '"src": "198.51.100.9/32"' "правило сессии удалено"
assert_hasnt "$PB_MOCK_STATE" '"pref": 2001' "правило по приоритету удалено"
assert_eq "$(mip addr show dev br-lan | wc -l)" 0 "адрес <IP/24>.1 снят с клиентского моста"
assert_hasnt "$PB_MOCK_STATE" '"198.51.100.9"' "ARP-запись снята"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05" "выдача DHCP снята"
assert_stream_hasnt "$(st_nft)" "pppoe-wan1" "устройство убрано из MSS-clamp"

# ====================== T10: нигде нет NAT ==================================
step "T10 отсутствие NAT/masquerade"
assert_eq "$(grep -c 'option masq' "$PB_FILE_FIREWALL")" "$(grep -c "option masq '0'" "$PB_FILE_FIREWALL")" "все зоны firewall с masq=0"
assert_eq "$(grep -cE 'option masq '"'"'[^0]'"'"'' "$PB_FILE_FIREWALL")" 0 "зон с masq≠0 нет"
NAT_HITS="$(for f in "$REPO/files/usr/lib/pppoe-bridge/common.sh" \
	"$REPO/files/etc/init.d/pppoe-bridge" "$REPO/files/etc/hotplug.d/iface/99-pppoe-bridge"; do
	sed 's/#.*$//' "$f"
done | grep -ciE 'masquerade|masq=1|(^|[[:space:]])nat ' || true)"
assert_eq "${NAT_HITS:-0}" 0 "в коде движка нет nat/masquerade (комментарии не считаем)"
assert_stream_hasnt "$(st_nft)" "nat" "в nft-скрипте движка нет nat-цепочек"

# ========================= T11: синтаксис скриптов ==========================
step "T11 синтаксис и shellcheck"
SYNTAX_OK=1
for f in "$REPO"/files/usr/lib/pppoe-bridge/common.sh \
	"$REPO"/files/etc/init.d/pppoe-bridge \
	"$REPO"/files/etc/hotplug.d/iface/99-pppoe-bridge \
	"$REPO"/files/etc/uci-defaults/80-pppoe-bridge \
	"$REPO"/files/etc/uci-defaults/70-pppoe-bridge-s1; do
	if ! sh -n "$f" 2>/dev/null; then
		no "sh -n $f"
		SYNTAX_OK=0
	fi
done
[ "$SYNTAX_OK" = 1 ] && ok "sh -n: все скрипты overlay разбираются"
if command -v shellcheck >/dev/null 2>&1; then
	SC_OUT="$(shellcheck -x -S warning \
		"$REPO"/files/usr/lib/pppoe-bridge/common.sh \
		"$REPO"/files/etc/init.d/pppoe-bridge \
		"$REPO"/files/etc/hotplug.d/iface/99-pppoe-bridge \
		"$REPO"/files/etc/uci-defaults/80-pppoe-bridge 2>&1 || true)"
	if [ -z "$SC_OUT" ]; then
		ok "shellcheck ($(shellcheck --version | awk '/version:/{print $2}'), warning+): замечаний нет"
	else
		no "shellcheck нашёл замечания:"
		printf '%s\n' "$SC_OUT" | sed 's/^/       | /' | head -30
	fi
else
	printf '  ---- shellcheck не установлен, проверка пропущена\n'
fi

# ============== T12 (Ф1): значения с «|» и кавычкой в логине/пароле =========
step "T12 (Ф1) логин/пароль с «|» и кавычкой доходят до network без искажений"
runtime_reset
# libuci пишет кавычку внутри значения как '\'' — ниже в файле буквально
# option password 'pa'\''ss', то есть значение pa'ss
cat >>"$PB_CONFIG" <<'EOF'

config session 'wanp'
	option username 'user|pipe@provider'
	option password 'pa'\''ss'
	option enabled '1'
EOF
pb_gen_network
assert_eq "$(mget network.wanp.username)" 'user|pipe@provider' "логин с «|» перенесён целиком"
assert_eq "$(mget network.wanp.password)" "pa'ss" "пароль с кавычкой перенесён целиком (эскейп снят)"
assert_has "$PB_FILE_NETWORK" "option username 'user|pipe@provider'" "в network логин записан без искажений"
assert_has "$PB_FILE_NETWORK" "option password 'pa'\\''ss'" "в network пароль записан в UCI-форме (кавычка экранирована)"
assert_eq "$(pb_sessions | grep '^wanp' | cut -f2)" 'user|pipe@provider' "pb_sessions: значение с «|» не режется по разделителю"
assert_eq "$(pb_sessions | grep '^wanp' | cut -f3)" "pa'ss" "pb_sessions: значение с кавычкой не искажается"

# ============ T13 (Ф2): чужой интерфейс с именем сессии не трогаем ==========
step "T13 (Ф2) hotplug не захватывает чужой интерфейс с именем сессии"
runtime_reset
# «админский» интерфейс wan1: static на br-admin, без маркера движка
cat >>"$PB_FILE_NETWORK" <<'EOF'

config interface 'wan1'
	option device 'br-admin'
	option proto 'static'
	option ipaddr '10.10.0.5'
	option netmask '255.255.255.0'
EOF
mip addr replace 10.10.0.5/24 dev br-admin
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 br-admin
assert_has "$PB_MOCK_STATE" '"10.10.0.5/24"' "адрес чужого интерфейса не снят (flush не выполнен)"
assert_eq "$(mip addr show dev br-lan | wc -l)" 0 "адрес шлюза на клиентский мост не поставлен"
assert_eq "$(grep -c '"pref"' "$PB_MOCK_STATE" || true)" 0 "правил маршрутизации не создано"
assert_eq "$(grep -c 'dnsmasq start' "$SVC_LOG" || true)" 0 "инстанс dnsmasq не перезапускался"
assert_has "$PB_LOG_FILE" "не размечена движком" "в лог: секция не движка — пропускаем"
# положительный контроль: своя секция (маркер pbridge + proto pppoe)
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(mip addr show dev br-lan | tr -s ' ' | awk '{$1="";$2="";print}' | tr -d ' ')" "198.51.100.1/24" "своя секция движка обрабатывается (адрес шлюза на мосту)"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "правило своей сессии создано"

# ============ T14 (Ф3): сдвиг индексов при выключении сессии ================
step "T14 (Ф3) выключение wan1 сдвигает индексы wan2 — правила wan2 не теряются"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan2 203.0.113.9 198.51.100.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_has "$PB_MOCK_STATE" '"pref": 2001' "wan1 поднята с pref 2001"
assert_has "$PB_MOCK_STATE" '"pref": 2002' "wan2 поднята с pref 2002"
# админ выключает wan1: её pref/table (2001/101) теперь достаются wan2
sed -i "/^config session 'wan1'\$/,/^\$/s/option enabled '1'/option enabled '0'/" "$PB_CONFIG"
# (б) прямой ifupdate wan2 без reload: сессия сама снимает свои прежние pref/table
pb_session_up wan2 pppoe-wan2
assert_hasnt "$PB_MOCK_STATE" '"pref": 2002' "старое правило wan2 (pref 2002) снято самой сессией"
assert_stream_hasnt "$(mip route show table 102)" 'pppoe-wan2' "маршрут wan2 в старой таблице 102 снят"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.9/32"' "новое правило wan2 (pref 2001) на месте"
# (а) reload: cleanup выключенной wan1 не должен снести НОВОЕ правило wan2
pb_apply_all
assert_eq "$(grep -c '"pref": 2001' "$PB_MOCK_STATE")" 1 "правило с pref 2001 ровно одно (не снесено cleanup'ом)"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.9/32"' "выжившая сессия wan2 сохранила правило"
assert_has "$PB_MOCK_STATE" '"dev": "pppoe-wan2"' "маршрут таблицы — на устройство wan2"
assert_stream_hasnt "$(cat "$PB_MOCK_STATE")" 'pppoe-wan1' "остатки wan1 (маршрут/адрес/ARP) убраны"
assert_eq "$(grep -c '"src": "198.51.100.5/32"' "$PB_MOCK_STATE" || true)" 0 "правило выключенной wan1 убрано"
assert_eq "$(pb_kv_get "$(pb_state_file wan2)" PB_ST_PREF)" 2001 "состояние wan2 совпадает с реальностью (pref 2001)"
assert_eq "$(pb_kv_get "$(pb_state_file wan2)" PB_ST_TABLE)" 101 "состояние wan2: таблица 101"
if [ -f "$(pb_state_file wan1)" ]; then no "состояние выключенной wan1 осталось"; else ok "состояние выключенной wan1 снято"; fi

# ============ T15 (Ф5): предел имени сессии (IFNAMSIZ) ======================
step "T15 (Ф5) имя сессии длиннее 9 символов отбраковано (pppoe-<имя> ≤ 15)"
runtime_reset
cat >>"$PB_CONFIG" <<'EOF'

config session 'wan1long9'
	option username 'user9'
	option password 'pass9'
	option enabled '1'

config session 'wan1long10'
	option username 'user10'
	option password 'pass10'
	option enabled '1'
EOF
pb_gen_network
assert_eq "$(printf 'pppoe-%s' wan1long9 | wc -c | tr -d ' ')" 15 "арифметика: 6 («pppoe-») + 9 = 15 = IFNAMSIZ−1"
assert_eq "$(mget network.wan1long9.proto)" pppoe "имя из 9 символов принято"
assert_eq "$(mget network.wan1long10)" "" "имя из 10 символов отбраковано (устройство было бы 16 символов)"
assert_has "$PB_LOG_FILE" "недопустимое имя" "в лог: имя длиннее предела — пропущено"
if pb_is_session 'wan1long.'; then
	no "pb_is_session 'wan1long.': точка сработала как regexp-шаблон"
else
	ok "pb_is_session считает имя буквально (grep -F), а не шаблоном"
fi

# ============ T16 (Ф6): IP сессии заканчивается на .1 =======================
step "T16 (Ф6) IP сессии …​.1: адрес устройства не совпадает с адресом клиента"
runtime_reset
pb_gen_network
ubus_set wan1 203.0.113.1 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(mip addr show dev br-lan | tr -s ' ' | awk '{$1="";$2="";print}' | tr -d ' ')" "203.0.113.254/24" "адрес шлюза на мосту = последний адрес /24"
assert_stream_hasnt "$(mip addr show dev br-lan)" "203.0.113.1/24" "на мосту нет адреса, равного адресу клиента"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,203.0.113.254" "опция 3 клиенту = адрес устройства (…​.254)"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.1/32"' "policy-routing по адресу клиента (…​.1)"
assert_has "$PB_MOCK_STATE" '"203.0.113.1"' "статический ARP на клиента …​.1"
assert_has "$PB_LOG_FILE" "первый адрес /24" "в лог: шлюз смещён на последний адрес /24"

# ============ T17 (Ф8): MTU клиентов (опция 26) из settings.mtu =============
step "T17 (Ф8) MTU клиентов (опция 26) генерируется из settings.mtu"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=26,1492" "по умолчанию опция 26 = 1492"
assert_hasnt "$REPO/files/etc/dnsmasq.clients.conf" "dhcp-option=26" "в статике опции 26 больше нет (не зашита)"
printf '\nconfig settings\n\toption mtu %s\n' "'1480'" >>"$PB_CONFIG"
pb_gen_dnsmasq
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=26,1480" "при settings.mtu = 1480 опция 26 = 1480"
assert_eq "$(grep -c '^dhcp-option=26' "$PB_DNSMASQ_FILE")" 1 "опция 26 объявлена ровно один раз"

# ============ T18 (Ф9): невалидные DNS провайдера ===========================
step "T18 (Ф9) DNS провайдера: невалидные адреса отбрасываются с логом"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 "203.0.113.53,not-an-ip,999.1.1.1,198.51.100.54"
pb_session_up wan1 pppoe-wan1
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,6,203.0.113.53,198.51.100.54" "в опцию 6 попали только корректные IPv4"
assert_hasnt "$PB_DNSMASQ_FILE" "not-an-ip" "мусорный DNS в конфигурацию не попал"
assert_hasnt "$PB_DNSMASQ_FILE" "999.1.1.1" "адрес вне диапазона отброшен"
assert_has "$PB_LOG_FILE" "не IPv4-адрес, отброшен" "в лог: отброшенный DNS"

# ============ T19 (Ф4): MSS-clamp = MTU туннеля − 40 ========================
step "T19 (Ф4) MSS-clamp: порог и значение = MTU туннеля − 40 (IP 20 + TCP 20)"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
MSS_SET="$(st_nft | grep -o 'maxseg size set [0-9]*' | awk '{print $NF}')"
MSS_GT="$(st_nft | grep -o 'maxseg size gt [0-9]*' | awk '{print $NF}')"
assert_eq "$MSS_SET" 1452 "при MTU 1492 значение clamp = 1452"
assert_eq "$MSS_GT" "$MSS_SET" "порог gt равен значению set (MSS выше заявленного не поднимаем)"
assert_eq "$((MSS_SET + 40))" "$PB_MTU" "MSS + 40 (заголовки IP+TCP) = MTU туннеля ($PB_MTU)"
if [ 1460 -gt "$MSS_GT" ]; then
	ok "типовой клиентский MSS 1460 попадает под правило (прежнее «gt 1492» было мертво)"
else
	no "MSS 1460 не попадает под правило (порог $MSS_GT)"
fi
assert_stream_hasnt "$(st_nft)" "maxseg size set 1492" "старого правила «set 1492» (сегменты 1532 > MTU) больше нет"
assert_stream_has "$(st_nft)" "oifname" "правило привязано к устройствам сессий (oifname)"
# не константа: при другом MTU предел пересчитывается
printf '\nconfig settings\n\toption mtu %s\n' "'1480'" >>"$PB_CONFIG"
pb_nft_apply
assert_eq "$(st_nft | grep -o 'maxseg size set [0-9]*' | awk '{print $NF}')" 1440 "при MTU 1480 значение clamp = 1440 (тот же −40)"

# ============ T20 (Ф7): временные файлы с суффиксом .$$ =====================
step "T20 (Ф7) временные файлы уникальны (.\$\$): гонка reload ↔ hotplug"
assert_eq "$(find "$PB_STATE_DIR" -maxdepth 1 -type f ! -name 'session.*' | wc -l | tr -d ' ')" 0 "в каталоге состояния только файлы сессий (нет .states/.sessions.gen/.tmp)"
grep -qF -- '.dnsmasq.conf.$$' "$LIB" && ok "файл конфигурации dnsmasq — с суффиксом .\$\$" || no "файл конфигурации dnsmasq без .\$\$"
grep -qF -- 'f.tmp.$$' "$LIB" && ok "запись состояния — через f.tmp.\$\$" || no "запись состояния без уникального временного файла"
grep -qF -- '.states.$$' "$LIB" && ok "выгрузка состояний — через .states.\$\$" || no "выгрузка состояний без .\$\$"
# параллельная запись одного состояния двумя процессами не должна оставить битый файл
pb_state_write wan1 PB_ST_IP 198.51.100.5 PB_ST_TABLE 101
pb_state_write wan1 PB_ST_IP 198.51.100.7 PB_ST_TABLE 101 &
wait
IP_AFTER="$(pb_kv_get "$(pb_state_file wan1)" PB_ST_IP || true)"
case "$IP_AFTER" in
198.51.100.5 | 198.51.100.7) ok "состояние после параллельной записи целое ($IP_AFTER)" ;;
*) no "файл состояния побит после параллельной записи: '$IP_AFTER'" ;;
esac
assert_eq "$(find "$PB_STATE_DIR" -maxdepth 1 -name '*.tmp*' | wc -l | tr -d ' ')" 0 "временных файлов .tmp после записи не осталось"

# ========= T21 (R1): сессия без state-файла не сносит чужое правило =========
# Гонка «netifd завершил ifup раньше, чем hotplug записал состояние»: устройство
# и IPv4 у сессии есть, state-файла нет. Проверяются физические последствия для
# ЧУЖОЙ живой сессии (правило pref/src и маршрут таблицы), а не само сообщение.
step "T21 (R1) сессия без state-файла не сносит правило чужой живой сессии"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan2 203.0.113.9 198.51.100.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "подготовка: правило wan1 на месте"
assert_count "$PB_MOCK_STATE" '"pref": 2001' 1 "подготовка: правило pref 2001 ровно одно"
rm -f "$(pb_state_file wan2)"		# состояние wan2 потеряно (гонка hotplug)
: >"$PB_LOG_FILE"
pb_apply_all
assert_count "$PB_MOCK_STATE" '"pref": 2001' 1 "правило wan1 (pref 2001) цело — ровно одно"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "правило wan1 (from 198.51.100.5/32) цело"
assert_stream_has "$(mip route show table 101)" "pppoe-wan1" "маршрут wan1 в таблице 101 цел"
assert_count "$PB_MOCK_STATE" '"dev": "pppoe-wan1"' 1 "маршрут wan1 ровно один (dev pppoe-wan1)"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_IP)" 198.51.100.5 "состояние wan1: IP не подменён чужими значениями"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_PREF)" 2001 "состояние wan1 совпадает с реальностью (pref 2001)"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_TABLE)" 101 "состояние wan1: таблица 101"
assert_hasnt "$PB_LOG_FILE" "индексы сместились" "в лог не попало ложное «индексы сместились»"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.9/32"' "wan2 поднята со своим правилом"
assert_has "$PB_MOCK_STATE" '"pref": 2002' "wan2 поднята со своим pref 2002"
assert_eq "$(pb_kv_get "$(pb_state_file wan2)" PB_ST_TABLE)" 102 "состояние wan2: своя таблица 102"
assert_has "$PB_MOCK_STATE" '"dev": "pppoe-wan2"' "маршрут wan2 — на своё устройство"

# ========= T22 (М1): смена IP внутри /24 не оставляет адрес-сироту ==========
step "T22 (М1) смена IP внутри /24: прежний адрес шлюза снят с моста"
runtime_reset
pb_gen_network
# (а) IP …​.1 (адрес устройства …​.254) → IP …​.7 той же /24 (адрес устройства …​.1)
ubus_set wan1 203.0.113.1 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.254/24" "подготовка: при IP …​.1 устройство заняло …​.254"
ubus_set wan1 203.0.113.7 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_hasnt "$(mip addr show dev br-lan)" "203.0.113.254/24" "прежний адрес шлюза …​.254 снят с моста"
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "новый адрес шлюза …​.1 на месте"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "на клиентском мосту ровно один адрес (сироты нет)"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.7/32"' "правило переставлено на новый IP"
assert_hasnt "$PB_MOCK_STATE" '"src": "203.0.113.1/32"' "правило прежнего IP снято"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,203.0.113.1" "опция 3 клиенту — новый адрес шлюза"
# (б) регресс-контроль Ф6: …​.1 → другая /24 по-прежнему снимает старый …​.254
runtime_reset
pb_gen_network
ubus_set wan1 192.0.2.1 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "192.0.2.254/24" "подготовка: адрес …​.254 прежней /24"
ubus_set wan1 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_hasnt "$(mip addr show dev br-lan)" "192.0.2.254/24" "кросс-префиксный bounce снимает прежний …​.254"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "новая /24: адрес устройства …​.1"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "на мосту ровно один адрес"
# (в) сосед по прежней /24 тоже работает через …​.1: его адрес не трогаем
runtime_reset
pb_gen_network
ubus_set wan1 203.0.113.7 203.0.113.53
ubus_set wan2 203.0.113.5 198.51.100.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
ubus_set wan1 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "адрес …​.1 нужен соседу wan2 — не снят"
assert_eq "$(mip addr show dev br-lan | wc -l)" 2 "на мосту адрес соседа и адрес новой /24 (и ничего лишнего)"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.5/32"' "правило соседа wan2 цело"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.9/32"' "wan1 переставлена на адрес новой /24"
# (г) ifdown: адрес устройства, которым пользуется сосед по той же /24, остаётся
runtime_reset
pb_gen_network
ubus_set wan1 203.0.113.7 203.0.113.53
ubus_set wan2 203.0.113.9 198.51.100.53	# сосед в той же /24, шлюз тот же …​.1
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "подготовка: адрес wan1 стоит на мосту"
pb_session_down wan1
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "ifdown: адрес …​.1 остался — он шлюз соседа wan2"
assert_hasnt "$PB_MOCK_STATE" '"src": "203.0.113.7/32"' "правило опущенной сессии снято"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.9/32"' "правило соседа цело"
# (д) ifdown последней сессии сегмента: адрес шлюза снят, сироты не остаётся
pb_session_down wan2
assert_stream_hasnt "$(mip addr show dev br-lan)" "203.0.113.1/24" "ifdown последней сессии: адрес шлюза снят с моста"
# (е) конфликт адресов (карта S13): клиент соседа занимает адрес, который нужен
#     устройству как шлюз (…​.1 занят клиентом wan2) — вторая сессия не адресуется
runtime_reset
: >"$PB_LOG_FILE"
pb_gen_network
ubus_set wan1 203.0.113.7 203.0.113.53		# шлюз …​.1
ubus_set wan2 203.0.113.1 198.51.100.53		# клиент занял …​.1
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
if [ -f "$(pb_state_file wan2)" ]; then
	no "wan2 адресована, хотя её адрес клиента занят шлюзом wan1"
else
	ok "wan2 не адресована: адрес клиента …​.1 занят шлюзом wan1"
fi
assert_has "$PB_LOG_FILE" "адрес клиента 203.0.113.1 занят шлюзом сессии wan1" "в лог: причина отказа адресации"
assert_eq "$(pb_addr_state_get wan2 ADDR_STATE)" conflict "состояние wan2: конфликт адресов"
assert_stream_has "$(pb_status 2>/dev/null)" "адрес клиента 203.0.113.1 занят шлюзом сессии wan1" \
	"status показывает причину отказа адресации"
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "адрес шлюза wan1 на мосту не тронут"

# ===== T23: адрес …​.255 (broadcast /24) → сессия не поднимается =============
# Заметка ре-ревью t_b6ce6e7a: pb_net24 принимал d=255, и клиент получал бы
# широковещательный адрес /24 молча. Решение — отбраковка с логом (как для
# адреса сети …​.0), и такая сессия не должна ломать конфигурацию DHCP сегмента.
step "T23 адрес …​.255 (broadcast /24) отбракован: сессия не поднимается"
runtime_reset
: >"$PB_LOG_FILE"		# утверждения про лог — только о событиях этого шага
pb_gen_network
ubus_set wan1 198.51.100.255 203.0.113.53
if pb_session_up wan1 pppoe-wan1; then
	no "сессия с адресом …​.255 принята (клиент получил бы broadcast)"
else
	ok "сессия с адресом …​.255 отброшена (pb_session_up ≠ 0)"
fi
assert_eq "$(mip addr show dev br-lan | wc -l)" 0 "адрес на клиентский мост не поставлен"
if [ -f "$PB_MOCK_STATE" ]; then
	assert_eq "$(grep -c '"pref"' "$PB_MOCK_STATE" || true)" 0 "правил маршрутизации не создано"
else
	ok "правил маршрутизации не создано (состояния ip нет вовсе)"
fi
assert_has "$PB_LOG_FILE" "не посчитать адрес" "в лог: адрес не раскладывается в /24"
if [ -f "$(pb_state_file wan1)" ]; then no "состояние сессии с адресом …​.255 записано"; else ok "состояние сессии не записано"; fi
# генератор конфигурации DHCP: запись по такому адресу не выпускается, иначе в
# файл ушёл бы пустой dhcp-range и сломал бы DHCP всем клиентам сегмента
pb_state_write wan1 PB_ST_IP 198.51.100.255 PB_ST_GW 198.51.100.1 \
	PB_ST_NET 198.51.100.0 PB_ST_DEV pppoe-wan1 PB_ST_MAC 02:00:00:00:00:05 \
	PB_ST_TABLE 101 PB_ST_PREF 2001 PB_ST_DNS 203.0.113.53
pb_gen_dnsmasq
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-range=,static" "в конфигурации нет пустого dhcp-range"
assert_hasnt "$PB_DNSMASQ_FILE" "198.51.100.255" "запись по нераскладываемому IP не выпущена"
assert_has "$PB_LOG_FILE" "не раскладывается (режим net24)" "в лог: выдача по сессии пропущена"

# ========= T24 (ДОП-1): addr_mode net24 — совместимость и отбраковка мусора ===
step "T24 (ДОП-1) addr_mode net24 (явно): опций /32 в выдачах нет"
runtime_reset
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(pb_session_addr_mode wan1)" net24 "режим из явной настройки — net24"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "диапазон /24 (как раньше)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.1" "опция 3: шлюз <IP/24>.1"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-option-force" "маску и маршрут опциями 1/121/249 не навязываем"
assert_hasnt "$PB_DNSMASQ_FILE" ",121," "маршрут по умолчанию (121) в net24 не выдаётся"
# ключа нет вовсе — работает умолчание движка: карта S13 сделала им net30
sed -i "/^\toption addr_mode /d" "$PB_CONFIG"
: >"$PB_LOG_FILE"
pb_gen_dnsmasq
assert_eq "$(pb_session_addr_mode wan1)" net30 "без ключа addr_mode — умолчание движка net30 (S13)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.4,static,255.255.255.252,2m" \
	"умолчание net30: диапазон /30 блока клиента (…​.4-.7)"
assert_hasnt "$PB_LOG_FILE" "addr_mode" "умолчание не сопровождается сообщением об ошибке"
# мусор в настройках: режим не переключается, в лог — сообщение
cfg_set addr_mode bogus
: >"$PB_LOG_FILE"
pb_gen_dnsmasq
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-option-force" "некорректный addr_mode не включает strict32"
assert_eq "$(pb_session_addr_mode wan1)" net30 "некорректный addr_mode → умолчание net30"
assert_has "$PB_LOG_FILE" "addr_mode 'bogus' некорректен" "в лог: некорректный addr_mode"

# ========= T25 (ДОП-1): addr_mode strict32 — /32 и маршрут 121/249 ==========
step "T25 (ДОП-1) addr_mode strict32: /32 и маршрут 121/249 на шлюз <IP/24>.1"
runtime_reset
cfg_set addr_mode strict32
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan2 203.0.113.1 198.51.100.53	# IP …​.1 — шлюз устройства …​.254 (Ф6)
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_eq "$(pb_session_addr_mode wan1)" strict32 "режим strict32 взят из settings"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "маска dhcp-range остаётся /24 — dnsmasq не обслуживает /32-диапазон"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,1,255.255.255.255" "клиенту wan1 — ровно /32 (опция 1)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,121,0.0.0.0/0,198.51.100.1" "маршрут по умолчанию RFC 3442 (121) ведёт на шлюз сессии"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,249,0.0.0.0/0,198.51.100.1" "то же для MS-клиентов (опция 249)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.1" "опция 3 осталась (клиентам, игнорирующим 121)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,6,203.0.113.53" "DNS сессии выдаётся и в strict32"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan2,121,0.0.0.0/0,203.0.113.254" "при IP …​.1 маршрут ведёт на адрес устройства …​.254"
assert_hasnt "$PB_DNSMASQ_FILE" "121,0.0.0.0/0,203.0.113.1" "маршрут не ведёт на адрес самого клиента"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "адрес шлюза <IP/24>.1 остаётся на мосту (ARP шлюза, обратный маршрут)"
assert_eq "$(grep -c '^dhcp-range=' "$PB_DNSMASQ_FILE")" 2 "по одному диапазону на сессию"

# ========= T26 (ДОП-1): session.addr_mode переопределяет settings ===========
step "T26 (ДОП-1) session.addr_mode переопределяет settings.addr_mode"
runtime_reset
cfg_set addr_mode strict32
cat >>"$PB_CONFIG" <<'EOF'

config session 'wan4'
	option username 'user4'
	option password 'pass4'
	option enabled '1'
	option addr_mode 'net24'

config session 'sect9'
	option name 'wan9'
	option username 'user9'
	option password 'pass9'
	option enabled '1'
	option addr_mode 'net24'

config binding
	option mac '02:00:00:00:00:04'
	option session 'wan4'

config binding
	option mac '02:00:00:00:00:09'
	option session 'wan9'
EOF
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan4 198.51.100.6 203.0.113.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan4 pppoe-wan4
assert_eq "$(pb_session_addr_mode wan1)" strict32 "wan1 без своей опции — режим из settings"
assert_eq "$(pb_session_addr_mode wan4)" net24 "wan4: переопределение на сессию"
assert_eq "$(pb_session_addr_mode wan9)" net24 "секция с option name: переопределение найдено по имени сессии"
assert_eq "$(pb_session_addr_mode sect9)" strict32 "имя секции (не сессии) режима не находит — берётся settings"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option-force=tag:pb_wan1,1,255.255.255.255" "wan1 получает /32"
assert_hasnt "$PB_DNSMASQ_FILE" "tag:pb_wan4,1,255.255.255.255" "wan4 остался на /24 (своя настройка)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan4,3,198.51.100.1" "wan4 получает обычную опцию 3"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:04,198.51.100.6,set:pb_wan4" "выдача wan4 на месте"

# ===== T27 (ДОП-2): секция сети — keepalive/authfail/holdoff из настроек =====
step "T27 (ДОП-2) секция сети: keepalive из lcp_echo_*, authfail, holdoff"
runtime_reset
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(mget network.wan1.keepalive)" "5 20" "keepalive = '<lcp_echo_failure> <lcp_echo_interval>' = '5 20'"
assert_eq "$(ppp_args_from_keepalive "$(mget network.wan1.keepalive)")" \
	'lcp-echo-interval 20 lcp-echo-failure 5 lcp-echo-adaptive' \
	"pppd получит lcp-echo-interval 20 и lcp-echo-failure 5 (разбор ppp.sh)"
assert_eq "$(mget network.wan1.authfail)" 1 "authfail 1: после отказа аутентификации netifd не набирает сам"
assert_eq "$(mget network.wan1.holdoff)" 5 "holdoff 5 с доезжает до pppd (ppp.sh: holdoff N)"
cfg_set lcp_echo_interval 7
cfg_set lcp_echo_failure 3
cfg_set redial_holdoff 11
pb_gen_network
assert_eq "$(mget network.wan1.keepalive)" "3 7" "keepalive следует за lcp_echo_failure/lcp_echo_interval"
assert_eq "$(ppp_args_from_keepalive "$(mget network.wan1.keepalive)")" \
	'lcp-echo-interval 7 lcp-echo-failure 3 lcp-echo-adaptive' \
	"новые значения доезжают до pppd"
assert_eq "$(mget network.wan1.holdoff)" 11 "holdoff следует за redial_holdoff"
# некорректные значения: умолчание + запись в лог
runtime_reset
: >"$PB_LOG_FILE"
cfg_set lcp_echo_interval 0
cfg_set redial_holdoff 99999
pb_gen_network
assert_eq "$(mget network.wan1.keepalive)" "5 20" "lcp_echo_interval 0 (вне 1..3600) → умолчание 20"
assert_eq "$(mget network.wan1.holdoff)" 5 "redial_holdoff 99999 (вне 1..3600) → умолчание 5"
assert_has "$PB_LOG_FILE" "lcp_echo_interval '0' вне 1..3600" "в лог: интервал LCP вне диапазона"
assert_has "$PB_LOG_FILE" "redial_holdoff '99999' вне 1..3600" "в лог: пауза вне диапазона"
# предел меньше базовой паузы: движок поднимает предел до неё (иначе пауза
# «уменьшалась» бы после неудачи — обратный смысл настройки)
runtime_reset
: >"$PB_LOG_FILE"
cfg_set redial_holdoff 30
cfg_set redial_max_holdoff 10
pb_load_settings
assert_eq "${PB_REDIAL_MAX_HOLDOFF:-}" 30 "предел поднят до redial_holdoff"
assert_eq "$(pb_redial_delay fail 5)" 30 "пауза не превышает предел и не уменьшается"
assert_has "$PB_LOG_FILE" "redial_max_holdoff 10 < redial_holdoff 30" "в лог: предел меньше базовой паузы"

# ==== T28 (ДОП-2): отказ аутентификации — длинная пауза и набор по таймеру ===
step "T28 (ДОП-2) отказ аутентификации: redial_auth_holdoff, затем набор таймером"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 2
cfg_set redial_auth_holdoff 3
pb_gen_network
: >"$PB_LOG_FILE"; : >"$NETIFD_LOG"
# netifd: сессия упала на аутентификации; autostart снят — это делает ppp.sh
# через proto_block_restart, потому что в секции стоит option authfail 1
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" auth "причина — отказ аутентификации"
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 3 "пауза = redial_auth_holdoff (в прогоне 3 с)"
assert_eq "$(pb_redial_get wan1 REDIAL_FAILS)" 1 "счётчик неудач = 1"
assert_has "$NETIFD_LOG" "netifd down wan1" "автоподъём netifd подавлен (ifdown сессии)"
assert_has "$PB_LOG_FILE" "пауза 3 с перед повтором (auth" "в лог: пауза и причина"
sleep 1
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "до истечения паузы набор не запущен"
sleep 3
assert_has "$NETIFD_LOG" "netifd up wan1" "по истечении паузы таймер поднял сессию"
assert_eq "$(grep -c 'netifd up wan1' "$NETIFD_LOG")" 1 "набор ровно один (таймер не задублировался)"
# сессия поднялась: назначение снимается, счётчик обнуляется
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
if [ -f "$(pb_redial_file wan1)" ]; then no "успешный подъём не снял назначение"; else ok "успешный подъём снял назначение (счётчик обнулён)"; fi
# всплеск hotplug на одну аварию (ifdown + ifup-failed) срок не сдвигает
: >"$NETIFD_LOG"
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
U1="$(pb_redial_get wan1 REDIAL_UNTIL)"; P1="$(pb_redial_get wan1 REDIAL_PID)"
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_UNTIL)" "$U1" "повторное событие той же аварии срок не сдвигает"
assert_eq "$(pb_redial_get wan1 REDIAL_PID)" "$P1" "второй таймер не создаётся"
sleep 2
assert_eq "$(grep -c 'netifd up wan1' "$NETIFD_LOG")" 1 "набор по таймеру ровно один"
# отказ аутентификации продлевает уже назначенную паузу до redial_auth_holdoff
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" auth "причина обновлена на отказ аутентификации"
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 3 "пауза продлена до redial_auth_holdoff"
: >"$NETIFD_LOG"
sleep 4
assert_eq "$(grep -c 'netifd up wan1' "$NETIFD_LOG")" 1 "продлённая пауза выдержана, набор один"
pb_redial_cancel wan1

# ====== T29 (ДОП-2): обрыв — пауза ×2 до предела; остановка не набирает =====
step "T29 (ДОП-2) обычный обрыв: пауза ×2 до redial_max_holdoff; USER_REQUEST — стоп"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 4
cfg_set redial_auth_holdoff 5
pb_load_settings
assert_eq "$(pb_redial_delay fail 1)" 1 "первая пауза = redial_holdoff"
assert_eq "$(pb_redial_delay fail 2)" 2 "вторая — ×2"
assert_eq "$(pb_redial_delay fail 3)" 4 "третья — ×4"
assert_eq "$(pb_redial_delay fail 4)" 4 "четвёртая упирается в redial_max_holdoff"
assert_eq "$(pb_redial_delay fail 9)" 4 "и дальше не растёт"
assert_eq "$(pb_redial_delay auth 1)" 5 "отказ аутентификации — redial_auth_holdoff"
assert_eq "$(pb_redial_delay auth 7)" 5 "и не зависит от числа неудач"
pb_gen_network
: >"$NETIFD_LOG"
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 1 "живой цикл: первая пауза 1 с"
sleep 3
assert_has "$NETIFD_LOG" "netifd up wan1" "набор по таймеру после паузы"
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_FAILS)" 2 "попытка не удалась — счётчик неудач = 2"
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 2 "вторая пауза удвоена"
pb_redial_reset wan1
# остановка по запросу (USER_REQUEST — так netifd помечает ifdown) — не поднимаем
ubus_fail wan1 USER_REQUEST 0
: >"$NETIFD_LOG"
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_UNTIL)" "" "USER_REQUEST: повтор не назначен"
assert_hasnt "$NETIFD_LOG" "netifd down" "и автоподъём не подавляется (остановили осознанно)"
sleep 2
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "набор не запускается"
# сессия уже поднялась сама (netifd успел переподключиться) — тоже не трогаем
ubus_set wan1 198.51.100.5 203.0.113.53
pb_redial_event wan1
if [ -f "$(pb_redial_file wan1)" ]; then no "поднятой сессии назначили повтор"; else ok "поднятая сессия назначения не получает"; fi
# errors[] пуст, но autostart=1 — netifd уже набирает: это обрыв
ubus_fail wan1 '' 1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" fail "errors[] пуст + autostart=1 → обрыв"
pb_redial_cancel wan1

# == T30 (ДОП-2): выключение сессии и stop движка снимают назначенную паузу ===
step "T30 (ДОП-2) выключение сессии и stop движка снимают паузу и глушат таймер"
runtime_reset
cfg_set redial_holdoff 2
cfg_set redial_max_holdoff 2
pb_gen_network
: >"$NETIFD_LOG"
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 2 "пауза назначена"
sed -i "/^config session 'wan1'\$/,/^\$/s/option enabled '1'/option enabled '0'/" "$PB_CONFIG"
pb_session_down wan1
if [ -f "$(pb_redial_file wan1)" ]; then no "выключение сессии не сняло назначение"; else ok "выключение сессии сняло назначение"; fi
sleep 3
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "таймер не поднял выключенную сессию"
sed -i "/^config session 'wan1'\$/,/^\$/s/option enabled '0'/option enabled '1'/" "$PB_CONFIG"
ubus_fail wan2 HANGUP 1
pb_redial_event wan2
assert_eq "$(pb_redial_get wan2 REDIAL_DELAY)" 2 "пауза wan2 назначена"
pb_teardown
REDIAL_LEFT=0
for f in "$PB_STATE_DIR"/redial.*; do
	[ -f "$f" ] && REDIAL_LEFT=$((REDIAL_LEFT + 1))
done
assert_eq "$REDIAL_LEFT" 0 "stop движка снял назначения"
sleep 3
assert_hasnt "$NETIFD_LOG" "netifd up wan2" "после stop набор не выполняется"

# ============ T31 (ДОП): status показывает режим и висящую паузу =============
step "T31 (ДОП) status: режим адресации, LCP-эхо, назначенный повтор"
runtime_reset
cfg_set addr_mode strict32
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
ST="$(pb_status)"
assert_stream_has "$ST" "addr_mode: strict32" "status: режим адресации устройства"
assert_stream_has "$ST" "LCP-эхо: interval 20s, failure 5" "status: параметры LCP-эхо"
assert_stream_has "$ST" "wan1     addr_mode: strict32" "status: режим сессии в списке"
assert_stream_has "$ST" "переподключение: пауза 5s ×2 до 300s" "status: политика переподключения"
ubus_fail wan2 HANGUP 1
pb_redial_event wan2
ST="$(pb_status)"
assert_stream_has "$ST" "пауза: wan2" "status: назначенный повтор виден"
assert_stream_has "$ST" "причина fail" "status: причина повтора"
pb_redial_cancel wan2

# ==== T32 (ДОП-2): netifd не принял вызов набора — повтор назначается снова ===
step "T32 (ДОП-2) набор не запущен (netifd не принял вызов) → повтор по паузе"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 2
pb_gen_network
: >"$PB_LOG_FILE"; : >"$NETIFD_LOG"
UBUS_UP_FAIL=1
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
sleep 2
assert_has "$PB_LOG_FILE" "набор не запущен (netifd не принял вызов)" "в лог: вызов netifd не прошёл"
assert_stream_has "$(cat "$NETIFD_LOG")" "netifd up wan1" "движок попытался набрать номер"
if [ -f "$(pb_redial_file wan1)" ]; then ok "сессия не потеряна: повтор назначен заново"; else no "повтор не назначен — сессия осталась бы опущенной"; fi
FAILS1="$(pb_redial_get wan1 REDIAL_FAILS)"
if [ -n "$FAILS1" ] && [ "$FAILS1" -ge 2 ]; then ok "счётчик неудач вырос ($FAILS1)"; else no "счётчик неудач не вырос: '$FAILS1'"; fi
# netifd снова принимает вызовы — назначенный повтор доходит до набора
unset UBUS_UP_FAIL
BEFORE="$(grep -c 'netifd up wan1' "$NETIFD_LOG" || true)"
sleep 3
AFTER="$(grep -c 'netifd up wan1' "$NETIFD_LOG" || true)"
if [ "$AFTER" -gt "$BEFORE" ]; then ok "после снятия сбоя набор повторён ($BEFORE → $AFTER)"; else no "повторов после снятия сбоя не было ($BEFORE → $AFTER)"; fi
pb_redial_cancel wan1

# ============ T33 (ДОП-2): склейка hotplug-скрипта с движком =================
# netifd на хосте сборки нет — поведение событий проверяется вызовами движка
# (T28–T32), а здесь — что скрипт вообще вызывает нужные точки входа на
# ifdown/ifup-failed/free (иначе решения о повторе никто не примет).
step "T33 (ДОП-2) hotplug: ifdown/ifup-failed → повтор, free → отмена"
HP="$REPO/files/etc/hotplug.d/iface/99-pppoe-bridge"
assert_has "$HP" "ifdown | ifup-failed)" "падение сессии и неудачный набор обрабатываются"
assert_has "$HP" 'pb_redial_event "$INTERFACE"' "на падение вызывается решение о повторе"
assert_has "$HP" "free)" "free (интерфейс убран из конфига) обрабатывается"
assert_has "$HP" 'pb_redial_cancel "$INTERFACE"' "на free назначенный повтор снимается"
# Карта S17 добавила вторую ветку ifup|ifupdate — события клиентского моста
# (LAN-сторона движка); ветка сессии по-прежнему одна.
assert_eq "$(grep -c 'ifup | ifupdate)' "$HP")" 2 \
	"ветки ifup/ifupdate: сессия и клиентский мост (S17)"
assert_eq "$(grep -c 'pb_session_up "\$INTERFACE"' "$HP")" 1 "подъём сессии вызывается ровно один раз"

# ================== карта S10: MAC клиента на WAN (macvlan-spoof) ==========
step "T34 (S10) spoof-сессия: config device macvlan + pppoe на pvmacN; обычная — на eth0"
runtime_reset
mac_fixture
spoof_on wan1
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(mget network.pvmac1)" device "pvmac1 — секция config device"
assert_eq "$(mget network.pvmac1.type)" macvlan "pvmac1: option type macvlan"
assert_eq "$(mget network.pvmac1.name)" pvmac1 "pvmac1: option name (имя устройства netifd)"
assert_eq "$(mget network.pvmac1.ifname)" eth0 "pvmac1: macvlan поверх порта провайдера"
assert_eq "$(mget network.pvmac1.macaddr)" 02:00:00:00:00:05 "pvmac1: MAC привязанного клиента"
assert_eq "$(mget network.pvmac1.pbridge)" 1 "pvmac1 помечен как секция движка"
assert_eq "$(mget network.wan1.device)" pvmac1 "сессия wan1 поднимается на pvmac1"
assert_eq "$(mget network.wan2.device)" eth0 "обычная wan2 осталась на порту eth0 (смешанный режим)"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" ok "состояние режима: ok"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_DEV)" pvmac1 "состояние: устройство pvmac1"
assert_eq "$(printf '%s' pvmac4 | wc -c | tr -d ' ')" 6 "pvmacN короче IFNAMSIZ (6 символов)"
# ppp.sh зовёт pppd с «nic-<iface>»: устройство сессии — macvlan, а не порт
assert_eq "nic-$(mget network.wan1.device)" nic-pvmac1 "pppd получит nic-pvmac1 (proto_pppoe_setup)"
if pb_gen_network; then
	no "повторная генерация сообщила об изменениях"
else
	ok "повторная генерация с macvlan изменений не нашла"
fi

step "T35 (S10) «ждёт привязки»: режим включён, привязки нет — сессии нет, это не ошибка"
runtime_reset
mac_fixture
cat >>"$PB_CONFIG" <<'EOF'

config session 'wan4'
	option username 'login4@provider'
	option password 'secret4'
	option enabled '1'
	option client_mac_mode '1'
EOF
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(mget network.wan4)" "" "секции сети у «ждёт привязки» нет"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan4)" SPOOF_STATE)" waiting "состояние режима: waiting"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan4)" SPOOF_REASON)" nobinding "причина: привязки нет"
assert_has "$PB_LOG_FILE" "ждёт привязки" "в лог: сессия ждёт привязки (не ошибка)"
if pb_session_wanted wan4; then no "сессия «ждёт привязки» попала в поднимаемые"; else ok "сессия не в списке поднимаемых"; fi
# привязка появилась — сессия раскладывается на своём macvlan
cat >>"$PB_CONFIG" <<'EOF'

config binding
	option mac '02:00:00:00:00:08'
	option session 'wan4'
EOF
pb_gen_network
assert_eq "$(mget network.wan4.device)" pvmac3 "привязка появилась — сессия на pvmac3 (третья включённая)"
assert_eq "$(mget network.pvmac3.macaddr)" 02:00:00:00:00:08 "pvmac3: MAC из привязки"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan4)" SPOOF_STATE)" ok "состояние режима: ok"

step "T36 (S10) отказы валидации: секции и macvlan не создаются, причина в логе"
# (а) две привязки на одну spoof-сессию — непонятно, чей MAC ставить
runtime_reset
mac_fixture
spoof_on wan1
cat >>"$PB_CONFIG" <<'EOF'

config binding
	option mac '02:00:00:00:00:06'
	option session 'wan1'
EOF
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(mget network.wan1)" "" "две привязки: секции сети нет"
assert_eq "$(mget network.pvmac1)" "" "две привязки: macvlan не создан"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" invalid "состояние: invalid"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" multibinding "причина: multibinding"
assert_has "$PB_LOG_FILE" "больше одной привязки" "в лог: режим 1:N запрещён"
# (б) MAC не unicast (групповой)
runtime_reset
mac_fixture
spoof_on wan1
rebind 02:00:00:00:00:05 01:00:5e:00:00:01
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" notunicast "групповой MAC: notunicast"
assert_has "$PB_LOG_FILE" "не unicast" "в лог: MAC не unicast"
assert_eq "$(mget network.pvmac1)" "" "групповой MAC: macvlan не создан"
# (в) широковещательный MAC
runtime_reset
mac_fixture
spoof_on wan1
rebind 02:00:00:00:00:05 ff:ff:ff:ff:ff:ff
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" bcast "broadcast: bcast"
assert_has "$PB_LOG_FILE" "широковещательный" "в лог: MAC широковещательный"
# (г) MAC самого устройства (eth0)
runtime_reset
mac_fixture
spoof_on wan1
rebind 02:00:00:00:00:05 02:00:00:00:aa:01
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" selfmac "MAC порта: selfmac"
assert_has "$PB_LOG_FILE" "совпадает с MAC самого устройства" "в лог: MAC принадлежит устройству"
assert_eq "$(mget network.pvmac1)" "" "MAC порта: macvlan не создан"
# (д) нулевой MAC
runtime_reset
mac_fixture
spoof_on wan1
rebind 02:00:00:00:00:05 00:00:00:00:00:00
pb_gen_network
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" zeromac "нулевой MAC: zeromac"
# (е) один MAC в двух spoof-сессиях — отказ обеим
runtime_reset
mac_fixture
spoof_on wan1
spoof_on wan2
rebind 02:00:00:00:00:06 02:00:00:00:00:05
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_REASON)" dupmac "дубль MAC: wan1 invalid"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan2)" SPOOF_REASON)" dupmac "дубль MAC: wan2 invalid"
assert_eq "$(mget network.wan1)" "" "дубль MAC: секции wan1 нет"
assert_eq "$(mget network.wan2)" "" "дубль MAC: секции wan2 нет"
assert_eq "$(mget network.pvmac1)$(mget network.pvmac2)" "" "дубль MAC: macvlan-устройств нет"

step "T37 (S10) смена MAC привязки на живой: ifdown → перегенерация → ifup"
runtime_reset
mac_fixture
spoof_on wan1
: >"$SVC_LOG"; : >"$NETIFD_LOG"; : >"$PB_LOG_FILE"
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "подготовка: сессия поднята на pvmac1"
: >"$NETIFD_LOG"
rebind 02:00:00:00:00:05 02:00:00:00:00:07
pb_reload_config
assert_eq "$(mget network.pvmac1.macaddr)" 02:00:00:00:00:07 "device перегенерён на новый MAC"
assert_eq "$(mget network.wan1.device)" pvmac1 "сессия по-прежнему на pvmac1 (имя стабильно)"
assert_has "$NETIFD_LOG" "netifd down wan1" "сессия опущена ДО перегенерации"
assert_has "$NETIFD_LOG" "netifd up wan1" "сессия поднята ПОСЛЕ перегенерации"
DN="$(grep -n 'netifd down wan1' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
RL="$(grep -n 'network reload' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
UP="$(grep -n 'netifd up wan1' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
if [ -n "$DN" ] && [ -n "$RL" ] && [ -n "$UP" ] && [ "$DN" -lt "$RL" ] && [ "$RL" -lt "$UP" ]; then
	ok "порядок: ifdown → reload сети → ifup"
else
	no "порядок перезапуска неверен (down=$DN reload=$RL up=$UP)"
fi
assert_has "$PB_LOG_FILE" "macvlan пересоздаётся" "в лог: причина перезапуска сессии"
# reload без изменений сессию не дёргает
: >"$NETIFD_LOG"
pb_reload_config
assert_hasnt "$NETIFD_LOG" "netifd down wan1" "без изменений reload сессию не опускает"
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "без изменений reload сессию не поднимает"

step "T38 (S10) удаление привязки: сессия опущена, «ждёт привязки», повтор не назначается"
runtime_reset
mac_fixture
spoof_on wan1
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
: >"$NETIFD_LOG"
binding_to wan1 wanX		# привязка ушла на несуществующую сессию = удалена
pb_reload_config
assert_has "$NETIFD_LOG" "netifd down wan1" "сессия опущена"
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "сессия не поднимается обратно (ждёт привязки)"
assert_eq "$(mget network.wan1)" "" "секция сети снята"
assert_eq "$(mget network.pvmac1)" "" "macvlan-устройство снято"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" waiting "состояние: waiting"
# обрыв такой сессии не назначает повтор: набирать нечего
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
if [ -f "$(pb_redial_file wan1)" ]; then no "«ждёт привязки» получила назначенный повтор"; else ok "повтор не назначается"; fi
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "сессия не поднята"

step "T39 (S10) клиент офлайн (нет аренды): привязка административная — сессию не трогаем"
runtime_reset
mac_fixture
spoof_on wan1
pb_gen_network
rm -f "$PB_DNSMASQ_LEASES"
ubus_set wan1 198.51.100.5 203.0.113.53
: >"$NETIFD_LOG"
pb_session_up wan1 pppoe-wan1
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "сессия поднята без аренды клиента"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" ok "состояние режима: ok (офлайн клиента не влияет)"
assert_hasnt "$NETIFD_LOG" "netifd down wan1" "сессию не опускают из-за офлайна клиента"
assert_eq "$(mget network.pvmac1.macaddr)" 02:00:00:00:00:05 "MAC macvlan не изменился"

step "T40 (S10) смешанный режим: обычная и spoof-сессия одновременно"
runtime_reset
mac_fixture
spoof_on wan1
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan2 203.0.113.9 198.51.100.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_eq "$(mget network.wan1.device)" pvmac1 "wan1: устройство pvmac1"
assert_eq "$(mget network.wan2.device)" eth0 "wan2: устройство eth0"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "правило spoof-сессии"
assert_has "$PB_MOCK_STATE" '"src": "203.0.113.9/32"' "правило обычной сессии"
assert_has "$PB_MOCK_STATE" '"pref": 2001' "pref spoof-сессии"
assert_has "$PB_MOCK_STATE" '"pref": 2002' "pref обычной сессии"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.5,set:pb_wan1" "выдача клиенту spoof-сессии"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:06,203.0.113.9,set:pb_wan2" "выдача клиенту обычной сессии"
assert_eq "$(grep -c '^dhcp-range=' "$PB_DNSMASQ_FILE")" 2 "по диапазону на сессию — DHCP не меняется"

step "T41 (S10+S9) сторож релея пропускает MAC spoof-сессий и перегенерируется"
runtime_reset
mac_fixture
relay_on
pb_gen_network
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "ether daddr != 02:00:00:00:aa:01 drop" \
	"без spoof-сессий — прежняя форма правила (MAC порта)"
spoof_on wan1
pb_gen_network
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "ether daddr != { 02:00:00:00:aa:01, 02:00:00:00:00:05 } drop" \
	"набор пропуска: MAC порта + MAC spoof-клиента"
rebind 02:00:00:00:00:05 02:00:00:00:00:07
pb_gen_network
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "02:00:00:00:00:07" "смена привязки — набор перегенерирован"
assert_stream_hasnt "$(st_nft)" "02:00:00:00:00:05" "старого MAC в наборе нет"
binding_to wan1 wanX
pb_gen_network
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "ether daddr != 02:00:00:00:aa:01 drop" \
	"привязки нет — набор снова только MAC порта"

step "T42 (S10) обрыв/PADT: набор заново на том же macvlan, MAC не меняется"
runtime_reset
mac_fixture
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 2
spoof_on wan1
pb_gen_network
: >"$NETIFD_LOG"
ubus_fail wan1 HANGUP 1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" fail "обрыв: назначена пауза повтора"
assert_eq "$(pb_spoof_reset_plan)" "" "macvlan пересоздавать не нужно (MAC тот же)"
assert_eq "$(mget network.pvmac1.macaddr)" 02:00:00:00:00:05 "MAC macvlan не меняется при обрыве"
sleep 3
assert_has "$NETIFD_LOG" "netifd up wan1" "по паузе сессия набрана заново"
pb_redial_cancel wan1

step "T43 (S10) имя pvmacN занято устройством; status/doctor показывают режим"
runtime_reset
mac_fixture
cat >>"$PB_CONFIG" <<'EOF'

config session 'pvmac1'
	option username 'x'
	option password 'y'
EOF
: >"$PB_LOG_FILE"
pb_gen_network
assert_eq "$(mget network.pvmac1)" "" "сессия с именем pvmac1 не разложена"
assert_has "$PB_LOG_FILE" "занято macvlan-устройством" "в лог: имя занято macvlan-устройством"
# status и doctor: WAN-MAC, «ждёт привязки», предупреждение об отсутствии аренды
runtime_reset
mac_fixture
spoof_on wan1
pb_gen_network
ST="$(pb_status)"
assert_stream_has "$ST" "WAN-MAC 02:00:00:00:00:05 (macvlan pvmac1)" "status: строка WAN-MAC spoof-сессии"
DOC="$(pb_doctor)"
assert_stream_has "$DOC" "MAC клиента на WAN" "doctor: раздел spoof-режима"
assert_stream_has "$DOC" "WAN-MAC 02:00:00:00:00:05 (macvlan pvmac1)" "doctor: WAN-MAC и macvlan"
assert_stream_has "$DOC" "привязанный MAC не виден в арендах" "doctor: предупреждение о неизвестном MAC"
# «ждёт привязки» видно в status и doctor, но это не отказ
spoof_on wan2
binding_to wan2 wanX
pb_gen_network
ST="$(pb_status)"
assert_stream_has "$ST" "ждёт привязки" "status: состояние «ждёт привязки»"
DOC="$(pb_doctor)"
assert_stream_has "$DOC" "ждёт привязки — сессия не поднимается (это не ошибка)" "doctor: «ждёт привязки» — не ошибка"
# stop движка снимает состояние режима
pb_teardown
if [ -f "$(pb_spoof_file wan1)" ]; then no "stop движка оставил состояние spoof-режима"; else ok "stop движка снял состояние spoof-режима"; fi

step "T44 (S10) выключение режима на живой сессии: ifdown → device=eth0 → ifup"
runtime_reset
mac_fixture
spoof_on wan1
: >"$SVC_LOG"; : >"$NETIFD_LOG"; : >"$PB_LOG_FILE"
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(mget network.wan1.device)" pvmac1 "подготовка: сессия поднята на macvlan"
assert_eq "$(pb_kv_get "$(pb_spoof_file wan1)" SPOOF_STATE)" ok "подготовка: состояние режима ok"
: >"$NETIFD_LOG"; : >"$PB_LOG_FILE"
spoof_off wan1
pb_reload_config
assert_eq "$(mget network.wan1.device)" eth0 "device вернулся на порт провайдера"
assert_eq "$(mget network.pvmac1)" "" "секция macvlan pvmac1 снята"
assert_has "$NETIFD_LOG" "netifd down wan1" "сессия опущена ДО перегенерации"
assert_has "$NETIFD_LOG" "netifd up wan1" "сессия поднята ПОСЛЕ перегенерации"
DN="$(grep -n 'netifd down wan1' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
RL="$(grep -n 'network reload' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
UP="$(grep -n 'netifd up wan1' "$NETIFD_LOG" | head -1 | cut -d: -f1)"
if [ -n "$DN" ] && [ -n "$RL" ] && [ -n "$UP" ] && [ "$DN" -lt "$RL" ] && [ "$RL" -lt "$UP" ]; then
	ok "порядок: ifdown → reload сети → ifup"
else
	no "порядок перезапуска неверен (down=$DN reload=$RL up=$UP)"
fi
assert_has "$PB_LOG_FILE" "macvlan пересоздаётся" "в лог: причина перезапуска сессии"
if [ -f "$(pb_spoof_file wan1)" ]; then no "состояние spoof-режима осталось после выключения"; else ok "состояние spoof-режима снято (state=off)"; fi
# reload без изменений сессию не дёргает
: >"$NETIFD_LOG"
pb_reload_config
assert_hasnt "$NETIFD_LOG" "netifd down wan1" "повторный reload сессию не опускает"
assert_hasnt "$NETIFD_LOG" "netifd up wan1" "повторный reload сессию не поднимает"

# ============ T45 (S12/S15) входящий форвардинг WAN→LAN: привязки ===========
step "T45 (S12/S15) входящий форвардинг WAN→LAN: политика у каждой привязки"
runtime_reset

# Правила движка в firewall: per-binding inb_<номер сессии>_<N> (карта S15) и
# правила старой схемы S12 (inbound_N).
inbound_rules() {
	$MOCK uci -q show firewall 2>/dev/null |
		sed -n 's/^firewall\.\(inb_[0-9][0-9]*_[0-9][0-9]*\)=.*/\1/p'
}
legacy_inbound_rules() {
	$MOCK uci -q show firewall 2>/dev/null |
		sed -n 's/^firewall\.\(inbound_[0-9][0-9]*\)=.*/\1/p'
}

# binding_policy_set <mac> <режим> [порт...] — записать политику входящих в
# секцию binding этого клиента (снять прежние inbound_* этой секции).
binding_policy_set() {
	python3 - "$PB_CONFIG" "$@" <<'PY'
import re, sys
path, mac, mode, ports = sys.argv[1], sys.argv[2].lower(), sys.argv[3], sys.argv[4:]
text = open(path, encoding='utf-8').read()
parts = re.split(r'(?m)^(?=config\s)', text)
out = []
for part in parts:
    if part.startswith('config binding') and re.search(r"option\s+mac\s+'%s'" % re.escape(mac), part):
        keep = [l for l in part.rstrip('\n').split('\n')
                if not re.match(r"\s*(option\s+inbound_mode|list\s+inbound_port)\b", l)]
        keep.append("\toption inbound_mode '%s'" % mode)
        keep += ["\tlist inbound_port '%s'" % p for p in ports]
        out.append('\n'.join(keep) + '\n\n')
    else:
        out.append(part)
open(path, 'w', encoding='utf-8').write(''.join(out))
PY
}

# binding_del <mac> — убрать привязку клиента целиком.
binding_del() {
	python3 - "$PB_CONFIG" "$1" <<'PY'
import re, sys
path, mac = sys.argv[1], sys.argv[2].lower()
parts = re.split(r'(?m)^(?=config\s)', open(path, encoding='utf-8').read())
out = [p for p in parts
       if not (p.startswith('config binding')
               and re.search(r"option\s+mac\s+'%s'" % re.escape(mac), p))]
open(path, 'w', encoding='utf-8').write(''.join(out))
PY
}

# legacy_inbound_set <режим> [порт...] — устаревшая настройка схемы S12 в
# секции settings (миграция: конфиг, правленный до S15).
legacy_inbound_set() {
	local mode="$1" line ports=''
	shift
	for line in "$@"; do ports="${ports:+$ports|}$line"; done
	awk -v mode="$mode" -v ports="$ports" '
		BEGIN { q = sprintf("%c", 39); n = split(ports, a, "|") }
		/^config settings / && !done {
			print
			print "\toption inbound_mode " q mode q
			for (i = 1; i <= n; i++)
				if (a[i] != "") print "\tlist inbound_port " q a[i] q
			done = 1
			next
		}
		/^[[:space:]]*option inbound_mode / { next }
		/^[[:space:]]*list inbound_port / { next }
		{ print }
	' "$PB_CONFIG" >"$PB_CONFIG.new" && mv "$PB_CONFIG.new" "$PB_CONFIG"
}

# --- отрицательный контроль: конфиг ОБРАЗА (без сессий и привязок) ----------
# На свежем устройстве движок не создаёт ни одного правила входящих и не
# возвращает статический транзит wan→lan (карта S15 убрала его из образа).
cp "$REPO/files/etc/config/pppoe-bridge" "$PB_CONFIG"
cp "$REPO/files/etc/config/firewall" "$PB_FILE_FIREWALL"
pb_gen_firewall
assert_eq "$(inbound_rules)" "" "база: на конфиге образа правил входящих нет"
assert_eq "$(legacy_inbound_rules)" "" "база: правил старой схемы нет"
assert_eq "$(mget firewall.wan_lan)" "" "база: статического транзита wan→lan нет"
assert_eq "$(mget firewall.lan_wan)" forwarding "база: транзит lan→wan на месте (клиент выходит наружу)"
assert_stream_has "$(pb_inbound_status_lines)" "привязок нет" \
	"статус: привязок нет — входящие к клиентам не проходят"

# --- два клиента с РАЗНЫМИ политиками (карта S15) ---------------------------
runtime_reset
pb_gen_network				# секции proto pppoe, как при boot
binding_policy_set 02:00:00:00:00:05 ports 5900
ubus_set wan1 198.51.100.25 203.0.113.53
ubus_set wan2 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2

assert_eq "$(inbound_rules | tr '\n' ' ')" "inb_1_1 inb_2_1 " \
	"A(ports 5900) и B(all): по правилу на клиента"
assert_eq "$(mget firewall.inb_1_1.dest_ip)" 198.51.100.25 "A: dest_ip — IP клиента A (сессия wan1)"
assert_eq "$(mget firewall.inb_1_1.dest_port)" 5900 "A: открыт только порт 5900"
assert_eq "$(mget firewall.inb_1_1.proto)" "" "A: proto не задан — fw4 раскроет в tcp+udp"
assert_eq "$(mget firewall.inb_1_1.src)" wan "A: правило из зоны wan"
assert_eq "$(mget firewall.inb_1_1.dest)" lan "A: правило в зону lan"
assert_eq "$(mget firewall.inb_1_1.target)" ACCEPT "A: target ACCEPT"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 "B: dest_ip — IP клиента B (сессия wan2)"
assert_eq "$(mget firewall.inb_2_1.dest_port)" "" "B(all): порт не ограничен"
assert_eq "$(mget firewall.inb_2_1.proto)" all "B(all): proto all — все порты и протоколы (ping тоже)"
assert_eq "$(mget firewall.wan_lan)" "" "транзита wan→lan нет: политика задаётся правилами привязок"
# правила не пересекаются: у каждого клиента свой dest_ip, дублей нет
assert_eq "$(inbound_rules | wc -l)" 2 "по одному правилу на клиента"
assert_eq "$(mget firewall.inb_1_1.dest_ip) $(mget firewall.inb_2_1.dest_ip)" \
	"198.51.100.25 198.51.100.9" "правила scoped по dest_ip: адреса клиентов разные"
if pb_gen_firewall; then no "A/B: повторная генерация сообщила об изменениях"; else ok "A/B: повторная генерация без изменений"; fi

# --- смена IP сессии: dest_ip правила следует за адресом --------------------
ubus_set wan1 198.51.100.42 203.0.113.53
: >"$PB_LOG_FILE"
pb_session_up wan1 pppoe-wan1
assert_eq "$(mget firewall.inb_1_1.dest_ip)" 198.51.100.42 "смена IP: dest_ip правила A обновлён"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 "смена IP: правило B не тронуто"
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_1_1 inb_2_1 " "смена IP: число правил не изменилось"

# --- список портов: сокращение снимает лишние правила -----------------------
binding_policy_set 02:00:00:00:00:05 ports 5900 8080-8090
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_1_1 inb_1_2 inb_2_1 " \
	"A: два порта — два правила (плюс правило B)"
assert_eq "$(mget firewall.inb_1_2.dest_port)" 8080-8090 "A: второе правило — диапазон 8080-8090"
assert_eq "$(mget firewall.inb_1_2.dest_ip)" 198.51.100.42 "A: у второго правила тот же dest_ip"
binding_policy_set 02:00:00:00:00:05 ports 5900
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_1_1 inb_2_1 " "A: список сократился — лишнее правило снято"

# --- режим none: правил у клиента нет, у соседа остаются --------------------
binding_policy_set 02:00:00:00:00:05 none
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " "A(none): правило снято"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 "A(none): правило B не тронуто"

# --- 'ports' с пустым списком: входящие запрещены (как none) ----------------
binding_policy_set 02:00:00:00:00:05 ports
: >"$PB_LOG_FILE"
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " "A(ports, пустой список): правил нет"
assert_has "$PB_LOG_FILE" "список inbound_port пуст" \
	"A(ports, пустой список): в лог записано, что входящие запрещены"

# --- удаление привязки: правила клиента снимаются ---------------------------
binding_policy_set 02:00:00:00:00:05 all
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_1_1 inb_2_1 " "подготовка: у A снова правило"
binding_del 02:00:00:00:00:05
pb_reload_config
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " "удаление привязки A снимает её правило"
assert_eq "$(pb_binding_mac wan1)" "" "удаление привязки: клиента A больше нет в конфиге"

# --- опускание сессии: правило живёт, пока у клиента есть IP ----------------
pb_session_down wan2
assert_eq "$(inbound_rules)" "" "ifdown wan2 снял правило клиента B"
pb_gen_firewall
assert_eq "$(inbound_rules)" "" "после ifdown правил нет вовсе"

# --- невалидная политика: отказ ТОЛЬКО для этой привязки --------------------
runtime_reset
pb_gen_network
binding_policy_set 02:00:00:00:00:05 ports 5900
ubus_set wan1 198.51.100.25 203.0.113.53
ubus_set wan2 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
FW_SUM="$(md5sum <"$PB_FILE_FIREWALL")"
binding_policy_set 02:00:00:00:00:05 portz
pb_gen_firewall
assert_eq "$(md5sum <"$PB_FILE_FIREWALL")" "$FW_SUM" \
	"невалидный режим: firewall не тронут (правила не меняются)"
assert_eq "$(pb_binding_inbound_error 02:00:00:00:00:05 wan1)" \
	"inbound_mode 'portz' некорректен (all|none|ports) — привязка 02:00:00:00:00:05 (сессия wan1)" \
	"невалидный режим: причина называет привязку и сессию"
assert_has "$PB_LOG_FILE" "inbound_mode 'portz' некорректен" "невалидный режим: причина в логе"
assert_stream_has "$(pb_inbound_status_lines)" "inbound_mode 'portz' некорректен" \
	"status показывает причину отказа политики"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 \
	"невалидный режим A: правило соседа B не тронуто"
for bad in 0 65536 8090-8080 8080- abc '22 23' 8080-8090-1200 -80 '10-20-30'; do
	binding_policy_set 02:00:00:00:00:05 ports "$bad"
	FW_SUM="$(md5sum <"$PB_FILE_FIREWALL")"
	pb_gen_firewall
	assert_eq "$(md5sum <"$PB_FILE_FIREWALL")" "$FW_SUM" "невалидный порт '$bad': firewall не тронут"
	assert_has "$PB_LOG_FILE" "inbound_port '$bad' некорректен" "невалидный порт '$bad': причина в логе"
done
# M1: валидатор не сыплет в stderr (на устройстве это мусор в procd-логе)
VAL_ERR="$(for bad in '-80' '8080-' 'abc' '22 23' '10-20-30'; do
	pb_valid_port_spec "$bad"
done 2>&1 >/dev/null)"
assert_eq "$VAL_ERR" "" "M1: отказ валидации порта не пишет в stderr"

# --- фикс К1 ревью S15: заморозка НЕ переживает сессию ----------------------
# Опечатка в политике не должна примораживать правило к мёртвому адресу:
# правило привязки защищено заморозкой, только пока сессия поднята и его
# dest_ip совпадает с текущим IP сессии (PB_ST_IP). Опустили сессию или
# провайдер выдал другой адрес — правило снимается, хотя политика невалидна.
# Новое правило по невалидной политике при этом не ставится.
binding_policy_set 02:00:00:00:00:05 portz
pb_gen_firewall
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_1_1 inb_2_1 " \
	"К1: подготовка — правило A живое (сессия wan1 поднята, IP тот же)"

# (1) смена IP ЖИВОЙ сессии (опускания не было): заморозка держит правило,
#     только пока его dest_ip совпадает с текущим адресом сессии. Провайдер
#     отдал адрес — ACCEPT на прежний dest_ip обходил бы политику нового
#     владельца, поэтому правило снимается. Нового по невалидной политике нет.
ubus_set wan1 198.51.100.77 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " \
	"К1: смена IP живой сессии сняла frozen-правило со старым dest_ip"
assert_eq "$(mget firewall.inb_1_1.dest_ip)" "" \
	"К1: нового правила по невалидной политике нет"

# (2) ifdown: клиента с этим адресом больше нет — правило A снимается.
#     Правило возвращаем валидной политикой и снова ломаем политику: пока
#     сессия жива и адрес совпадает, заморозка обязана его удержать — иначе
#     проверка ниже прошла бы вхолостую (правила уже нет).
binding_policy_set 02:00:00:00:00:05 ports 5900
pb_gen_firewall
binding_policy_set 02:00:00:00:00:05 portz
pb_gen_firewall
pb_session_down wan1
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " \
	"К1: ifdown при невалидной политике снял устаревшее правило A"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 "К1: правило соседа B не тронуто"

# (3) подъём сессии с новым IP: правило по невалидной политике не появляется
ubus_set wan1 198.51.100.77 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(inbound_rules | sort | tr '\n' ' ')" "inb_2_1 " \
	"К1: подъём с новым IP правило по невалидной политике не ставит"
assert_eq "$(mget firewall.inb_1_1.dest_ip)" "" "К1: нового правила по невалидной политике нет"
assert_stream_hasnt "$(pb_fw_snapshot)" "198.51.100.77" \
	"К1: правило на новый IP живой сессии не поставлено"
assert_eq "$(mget firewall.inb_2_1.dest_ip)" 198.51.100.9 "К1: правило соседа B по-прежнему цело"

# --- миграция из настроек S12: устаревшее умолчание действует на все привязки
runtime_reset
pb_gen_network
legacy_inbound_set ports 22
ubus_set wan1 198.51.100.25 203.0.113.53
ubus_set wan2 198.51.100.9 203.0.113.53
: >"$PB_LOG_FILE"
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_eq "$(pb_binding_inbound_mode 02:00:00:00:00:05 wan1)" ports \
	"миграция: у привязки без своей опции режим берётся из settings"
assert_eq "$(mget firewall.inb_1_1.dest_port)" 22 "миграция: правило A — порт 22 из settings.inbound_port"
assert_eq "$(mget firewall.inb_2_1.dest_port)" 22 "миграция: правило B — порт 22 из settings.inbound_port"
assert_has "$PB_LOG_FILE" "settings.inbound_mode 'ports' устарел" \
	"миграция: в лог записано, что старая настройка устарела"
assert_stream_has "$(pb_inbound_status_lines)" "устарел" "status предупреждает об устаревшей настройке"

# ...а своя опция привязки важнее старой настройки целиком (и режим, и порты)
binding_policy_set 02:00:00:00:00:05 ports 5900
pb_gen_firewall
assert_eq "$(mget firewall.inb_1_1.dest_port)" 5900 "миграция: своя опция A важнее settings"
assert_eq "$(mget firewall.inb_2_1.dest_port)" 22 "миграция: не тронутая привязка B осталась на settings"

# --- правила старой схемы S12 (inbound_N) снимаются генерацией ---------------
$MOCK uci set firewall.inbound_1=rule
$MOCK uci set firewall.inbound_1.src=wan
$MOCK uci set firewall.inbound_1.dest=lan
$MOCK uci set firewall.inbound_1.dest_port=8080
$MOCK uci set firewall.inbound_1.target=ACCEPT
assert_eq "$(legacy_inbound_rules)" "inbound_1" "подготовка: старое правило inbound_1 в firewall"
pb_gen_firewall
assert_eq "$(legacy_inbound_rules)" "" "генерация сняла правило старой схемы S12"

# --- status/doctor: политика привязки и ФАКТИЧЕСКИЕ правила -----------------
assert_stream_has "$(pb_inbound_status_lines)" \
	"wan1 (02:00:00:00:00:05): режим 'ports' — разрешены порты: 5900" \
	"status: политика привязки A"
assert_stream_has "$(pb_inbound_status_lines)" \
	"wan2 (02:00:00:00:00:06): режим 'ports' — разрешены порты: 22" \
	"status: политика привязки B"
DOCTOR="$(pb_doctor 2>/dev/null)"
assert_stream_has "$DOCTOR" "входящие WAN→LAN (по привязкам, карта S15)" "doctor: раздел входящих"
assert_stream_has "$DOCTOR" "inb_1_1: dest_ip 198.51.100.25, порт 5900" \
	"doctor: фактическое правило клиента A"
assert_stream_has "$(pb_status 2>/dev/null)" "входящие WAN→LAN (по привязкам)" "status: раздел входящих"

# ============ T46 (S13) режим адресации net30: /30 и шлюз-сосед =============
step "T46 (S13) net30: расчёт /30-блока для граничных адресов"
runtime_reset

# Расчёт блока — единственная точка pb_net30: клиент занимает свой IP сессии,
# устройство — второй рабочий адрес того же /30 (он же шлюз клиента).
assert_eq "$(pb_net30 198.51.100.24)" "" "…​.24 — адрес сети /30, в /30 не раскладывается"
assert_eq "$(pb_net30 198.51.100.25)" "198.51.100.24 198.51.100.26 255.255.255.252" \
	"…​.25 (первый рабочий адрес блока): шлюз — второй рабочий …​.26"
assert_eq "$(pb_net30 198.51.100.26)" "198.51.100.24 198.51.100.25 255.255.255.252" \
	"…​.26 (последний рабочий): шлюз — первый рабочий …​.25"
assert_eq "$(pb_net30 198.51.100.27)" "" "…​.27 — широковещательный адрес /30, в /30 не раскладывается"
assert_eq "$(pb_net30 198.51.100.1)" "198.51.100.0 198.51.100.2 255.255.255.252" \
	"…​.1: шлюз …​.2 (не совпадает с адресом клиента)"
assert_eq "$(pb_net30 198.51.100.2)" "198.51.100.0 198.51.100.1 255.255.255.252" "…​.2: шлюз …​.1"
assert_eq "$(pb_net30 198.51.100.254)" "198.51.100.252 198.51.100.253 255.255.255.252" \
	"…​.254: блок …​.252-.255, шлюз …​.253"
assert_eq "$(pb_net30 198.51.100.255)" "" "…​.255 — broadcast /24 (и …​.3 своего /30), отказ"
assert_eq "$(pb_addr_plan 198.51.100.100 net30)" "198.51.100.0 198.51.100.1 255.255.255.0 24 net24" \
	"…​.100 (…​.0 по модулю 4) — план откатывается на net24"
assert_eq "$(pb_addr_plan 198.51.100.26 net30)" "198.51.100.24 198.51.100.25 255.255.255.252 30 net30" \
	"…​.26 — план /30 с шлюзом …​.25"
assert_eq "$(pb_addr_plan 198.51.100.26 strict32)" "198.51.100.0 198.51.100.1 255.255.255.0 24 strict32" \
	"strict32 остаётся на /24 (маску /32 несёт опция 1)"

# --- живой подъём: клиент …​.25 → устройство …​.26/30, выдача /30 и шлюз-сосед
step "T46 (S13) net30: клиент …​.25 получает /30, устройство занимает …​.26/30"
runtime_reset
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.25 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.26/30" "адрес устройства — второй рабочий адрес блока (…​.26/30)"
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.26/24" "маска адреса — /30, а не /24"
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.1/24" "адрес …​.1/24 в net30 не ставится вовсе"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "на мосту ровно один адрес"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_GW)" 198.51.100.26 "состояние: шлюз — адрес устройства"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_PLEN)" 30 "состояние: маска адреса устройства — /30"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_NET)" 198.51.100.24 "состояние: сеть — /30-блок клиента"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.24,static,255.255.255.252,2m" "диапазон /30 (static, без пула)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.25,set:pb_wan1" "клиенту — ровно IP сессии"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.26" "опция 3: шлюз — сосед внутри /30"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-option-force" "опции 1/121/249 не навязываются (macOS разбирает 121/249 криво)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,6,203.0.113.53" "DNS провайдера — как раньше"
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.25/32"' "policy-routing по source IP сессии не изменился"
assert_stream_has "$(pb_status 2>/dev/null)" "шлюз 198.51.100.26/30" "status показывает адрес шлюза с маской /30"
assert_stream_has "$(pb_status 2>/dev/null)" "addr_mode: net30" "status показывает режим сессии"

# --- граничный IP: клиент — последний рабочий адрес блока → шлюз первый
step "T46 (S13) net30: клиент …​.26 — шлюз …​.25 (граничные адреса блока)"
runtime_reset
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.26 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.25/30" "устройство заняло …​.25/30 (клиент …​.26)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.25" "шлюз клиента — …​.25"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.26" "шлюз не равен адресу самого клиента"

# --- redial с новым IP: /30 и серверная аренда пересчитываются
step "T46 (S13) net30: новый IP после набора — прежний /30 снят, аренда сброшена"
runtime_reset
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.25 203.0.113.53
pb_session_up wan1 pppoe-wan1
mkdir -p "$(dirname "$PB_DNSMASQ_LEASES")"
printf '%s %s %s * *\n' "$(($(date +%s) + 120))" 02:00:00:00:00:05 198.51.100.25 >"$PB_DNSMASQ_LEASES"
: >"$PB_LOG_FILE"
ubus_set wan1 198.51.100.42 203.0.113.53	# …​.42 = 2 по модулю 4 → блок …​.40, шлюз …​.41
pb_session_up wan1 pppoe-wan1
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.26/30" "прежний адрес шлюза …​.26/30 снят с моста"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.41/30" "новый адрес шлюза …​.41/30"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "сироты на мосту нет"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.40,static,255.255.255.252,2m" "выдача пересчитана на новый /30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.42,set:pb_wan1" "клиент — новый IP сессии"
assert_hasnt "$PB_DNSMASQ_LEASES" "02:00:00:00:00:05" "серверная аренда клиента сброшена"
assert_has "$PB_LOG_FILE" "IP сменился 198.51.100.25 → 198.51.100.42" "в лог: смена IP и сброс аренды"

# --- смена режима на живой сессии (reload): net24 …​.1/24 → net30 …​.1/30
step "T46 (S13) смена режима на живой сессии: reload пересчитывает адрес и выдачу"
runtime_reset
cfg_set addr_mode net24
pb_gen_network
ubus_set wan1 198.51.100.2 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "подготовка (net24): адрес устройства …​.1/24"
: >"$SVC_LOG"
mkdir -p "$(dirname "$PB_DNSMASQ_LEASES")"
printf '%s %s %s * *\n' "$(($(date +%s) + 120))" 02:00:00:00:00:05 198.51.100.2 >"$PB_DNSMASQ_LEASES"
cfg_set addr_mode net30
pb_apply_all				# как reload движка на живой сессии
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.1/24" "прежний адрес …​.1/24 снят с моста"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/30" "новый адрес …​.1/30 (клиент …​.2 — граничный случай)"
assert_eq "$(mip addr show dev br-lan | wc -l)" 1 "на мосту ровно один адрес (сироты нет)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.252,2m" "выдача пересчитана на /30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.1" "шлюз выдачи — …​.1 (адрес устройства)"
assert_has "$SVC_LOG" "dnsmasq stop clients" "инстанс dnsmasq перезапущен с новой маской"
assert_has "$SVC_LOG" "dnsmasq start clients" "инстанс dnsmasq поднят заново"
assert_hasnt "$PB_DNSMASQ_LEASES" "02:00:00:00:00:05" "серверная аренда сброшена — клиент перевыпустит её"
assert_eq "$(pb_kv_get "$(pb_state_file wan1)" PB_ST_PLEN)" 30 "состояние: маска адреса устройства обновлена"

# --- две сессии net30 одновременно: два /30 на одном мосту
step "T46 (S13) две сессии net30: два /30 на мосту одновременно"
runtime_reset
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53		# блок …​.4-.7, шлюз …​.6
ubus_set wan2 198.51.100.9 198.51.100.53	# блок …​.8-.11, шлюз …​.10
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.6/30" "wan1: адрес устройства …​.6/30"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.10/30" "wan2: адрес устройства …​.10/30"
assert_eq "$(mip addr show dev br-lan | wc -l)" 2 "на мосту два /30-адреса (блоки не пересекаются)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.4,static,255.255.255.252,2m" "wan1: диапазон …​.4/30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.8,static,255.255.255.252,2m" "wan2: диапазон …​.8/30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.6" "wan1: шлюз …​.6"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan2,3,198.51.100.10" "wan2: шлюз …​.10"
assert_eq "$(grep -c '^dhcp-range=' "$PB_DNSMASQ_FILE")" 2 "по диапазону на каждую сессию"

# --- две сессии в ОДНОМ /30-блоке: вторая не адресуется (ARP-конфликт)
step "T46 (S13) две сессии в одном /30-блоке: вторая не адресуется"
runtime_reset
: >"$PB_LOG_FILE"
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.25 203.0.113.53	# блок …​.24-.27: клиент …​.25, шлюз …​.26
ubus_set wan2 198.51.100.26 198.51.100.53	# клиент …​.26 → его шлюз …​.25 = адрес клиента wan1
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
if [ -f "$(pb_state_file wan2)" ]; then
	no "wan2 адресована в чужом /30-блоке"
else
	ok "wan2 не адресована: /30-блок занят сессией wan1"
fi
assert_has "$PB_LOG_FILE" "адрес шлюза 198.51.100.25 занят клиентом сессии wan1" \
	"в лог: причина (шлюз = адрес клиента соседа)"
assert_eq "$(pb_addr_state_get wan2 ADDR_STATE)" conflict "состояние wan2: конфликт адресов"
assert_stream_has "$(pb_status 2>/dev/null)" "адрес шлюза 198.51.100.25 занят клиентом сессии wan1" \
	"status показывает причину отказа адресации"
assert_hasnt "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:06" "выдачи для wan2 нет — клиент адрес не получит"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.26/30" "адрес шлюза wan1 на мосту не тронут"

# --- откат на /24: адрес, не раскладывающийся в /30
step "T46 (S13) адрес не раскладывается в /30 — обслуживается как net24"
runtime_reset
: >"$PB_LOG_FILE"
cfg_set addr_mode net30
pb_gen_network
ubus_set wan1 198.51.100.100 203.0.113.53	# …​.100 = 0 по модулю 4 → адрес сети /30
pb_session_up wan1 pppoe-wan1
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "откат: адрес устройства …​.1/24 (как в net24)"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "откат: диапазон /24"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan1,3,198.51.100.1" "откат: шлюз …​.1"
assert_has "$PB_LOG_FILE" "не раскладывается в /30" "в лог: причина отката"
assert_eq "$(pb_addr_state_get wan1 ADDR_STATE)" fallback "состояние: откат на net24"
assert_stream_has "$(pb_status 2>/dev/null)" "не раскладывается в /30" "status показывает причину отката"

# --- смешанные режимы: одна сессия net30, другая — net24 (переопределение)
step "T46 (S13) смешанные режимы: net30 на устройстве, net24 у одной сессии"
runtime_reset
cfg_set addr_mode net30
cat >>"$PB_CONFIG" <<'EOF'

config session 'wan4'
	option username 'user4'
	option password 'pass4'
	option enabled '1'
	option addr_mode 'net24'

config binding
	option mac '02:00:00:00:00:04'
	option session 'wan4'
EOF
pb_gen_network
ubus_set wan1 198.51.100.25 203.0.113.53	# net30: …​.26/30
ubus_set wan4 198.51.100.5 203.0.113.53		# net24: …​.1/24
pb_session_up wan1 pppoe-wan1
pb_session_up wan4 pppoe-wan4
assert_eq "$(pb_session_addr_mode wan1)" net30 "wan1 — режим устройства net30"
assert_eq "$(pb_session_addr_mode wan4)" net24 "wan4 — переопределение на net24"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.26/30" "net30-сессия: …​.26/30"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "net24-сессия: …​.1/24"
assert_eq "$(mip addr show dev br-lan | wc -l)" 2 "на мосту два адреса — режимы не мешают друг другу"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.24,static,255.255.255.252,2m" "net30: диапазон /30"
assert_has "$PB_DNSMASQ_FILE" "dhcp-range=198.51.100.0,static,255.255.255.0,2m" "net24: диапазон /24"
assert_has "$PB_DNSMASQ_FILE" "dhcp-option=tag:pb_wan4,3,198.51.100.1" "net24-сессия: шлюз …​.1"
assert_hasnt "$PB_DNSMASQ_FILE" "tag:pb_wan4,1,255.255.255.255" "net24-сессия маску /32 не получает"

# --- один адрес шлюза с РАЗНЫМИ масками (.1/24 и .1/30): ifdown снимает только
#     свою запись и не трогает чужую (карта S13, смешанные режимы)
step "T46 (S13) один адрес шлюза с разными масками: ifdown снимает только свою запись"
runtime_reset
cfg_set addr_mode net30
cat >>"$PB_CONFIG" <<'EOF'

config session 'wan4'
	option username 'user4'
	option password 'pass4'
	option enabled '1'
	option addr_mode 'net24'

config binding
	option mac '02:00:00:00:00:04'
	option session 'wan4'
EOF
pb_gen_network
ubus_set wan1 198.51.100.2 203.0.113.53		# net30: клиент …​.2, шлюз …​.1/30
ubus_set wan4 198.51.100.5 203.0.113.53		# net24: клиент …​.5, шлюз …​.1/24
pb_session_up wan1 pppoe-wan1
pb_session_up wan4 pppoe-wan4
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/30" "net30-сессия: адрес …​.1/30"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "net24-сессия: тот же адрес …​.1/24 (отдельная запись)"
assert_eq "$(mip addr show dev br-lan | wc -l)" 2 "на мосту две записи одного адреса с разными масками"
pb_session_down wan4
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.1/24" "ifdown net24-сессии снял её запись …​.1/24"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/30" "запись соседа …​.1/30 не тронута"

# ================= карта S16: флап WAN — сдвиг редиала сессий ===============
# При флапе eth0 падают ВСЕ сессии разом, и netifd-паузы у них одинаковы —
# PADI уходят одним всплеском, что на прижимистом BRAS выглядит как флуд.
# Карта S16 даёт каждой сессии собственный начальный holdoff:
#   base_i = redial_holdoff      + (i−1)×redial_stagger  (обычный обрыв)
#   base_i = redial_auth_holdoff + (i−1)×redial_stagger  (отказ аутентификации)
# i — номер ВКЛЮЧЁННОЙ сессии (тот же, что у таблицы policy-routing и правила
# входящих), дальше пауза растёт ×2 от своего base_i до redial_max_holdoff.

# four_sessions — включить все четыре сессии (как в поставке), привязки у всех:
# wan1/wan2 из фикстуры, wan3 включается на месте, wan4 дописывается.
four_sessions() {
	sed -i "/^config session 'wan3'\$/,/^\$/s/option enabled '0'/option enabled '1'/" "$PB_CONFIG"
	cat >>"$PB_CONFIG" <<'EOF'

config session 'wan4'
	option username 'login4@provider'
	option password 'secret4'
	option enabled '1'

config binding
	option mac '02:00:00:00:00:07'
	option session 'wan3'

config binding
	option mac '02:00:00:00:00:08'
	option session 'wan4'
EOF
}

# holdoff_of <сессия> → option holdoff её секции сети («-», если секции нет)
holdoff_of() {
	local v
	v="$(mget "network.$1.holdoff")"
	printf '%s\n' "${v:--}"
}
# holdoffs → holdoff секций сети в порядке wan1..wan4 через пробел
holdoffs() { printf '%s\n' "$(holdoff_of wan1) $(holdoff_of wan2) $(holdoff_of wan3) $(holdoff_of wan4)"; }

step "T47 (S16) генерация: у сессий разные holdoff, монотонно разнесены"
runtime_reset
: >"$PB_LOG_FILE"
four_sessions
cfg_set redial_holdoff 5
cfg_set redial_max_holdoff 300
cfg_set redial_stagger 3
pb_load_settings
pb_gen_network
assert_eq "$(holdoffs)" "5 8 11 14" "holdoff = redial_holdoff + (i−1)×redial_stagger"
assert_eq "$(pb_redial_base wan1 fail)" 5 "первая сессия — базовая пауза без сдвига"
assert_eq "$(pb_redial_base wan4 fail)" 14 "четвёртая — плюс три шага"
assert_eq "$(pb_redial_base wan3 auth)" 606 "отказ аутентификации: auth-пауза плюс сдвиг"
assert_eq "$(pb_redial_delay fail 2 "$(pb_redial_base wan3 fail)")" 22 "рост ×2 идёт от паузы СВОЕЙ сессии"
assert_eq "$(pb_redial_delay fail 9 "$(pb_redial_base wan4 fail)")" 300 "предел redial_max_holdoff не нарушен"
# номер сессии — среди ВКЛЮЧЁННЫХ (как table/pref): выключили wan2 — wan3/wan4
# сдвинулись, и holdoff следует за новыми номерами
sed -i "/^config session 'wan2'\$/,/^\$/s/option enabled '1'/option enabled '0'/" "$PB_CONFIG"
pb_load_settings
pb_gen_network
assert_eq "$(holdoffs)" "5 - 8 11" "выключение wan2 перенумеровало wan3/wan4 (стабильно с table/pref)"
# шаг 0 — прежнее поведение: паузы у всех равны базовой
cfg_set redial_stagger 0
sed -i "/^config session 'wan2'\$/,/^\$/s/option enabled '0'/option enabled '1'/" "$PB_CONFIG"
pb_load_settings
pb_gen_network
assert_eq "$(holdoffs)" "5 5 5 5" "redial_stagger 0 — сдвига нет"
# сдвиг не выводит паузу за предел: начальный holdoff тоже ограничен
cfg_set redial_stagger 3
cfg_set redial_max_holdoff 10
pb_load_settings
pb_gen_network
assert_eq "$(holdoffs)" "5 8 10 10" "начальная пауза ограничена redial_max_holdoff"

# --- (б) флап eth0: все сессии падают разом и возвращаются ----------------
step "T48 (S16) флап eth0: падение разом → возврат по сдвигу, никто не потерян"
runtime_reset
four_sessions
mac_fixture
relay_on
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 60
cfg_set redial_stagger 1
pb_load_settings
pb_gen_network
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "table netdev pppoe_relay_wan" "исходно: сторож релея стоит на eth0"
# все четыре сессии подняты (net24: клиенты .5…​.8, шлюз устройства …​.1/24)
i=5
for s in wan1 wan2 wan3 wan4; do
	ubus_set "$s" "198.51.100.$i" 203.0.113.53
	pb_session_up "$s" "pppoe-$s"
	i=$((i + 1))
done
assert_eq "$(pb_state_list | wc -l | tr -d ' ')" 4 "подготовка: подняты все четыре сессии"
: >"$NETIFD_LOG"; : >"$NFTLOG"; : >"$PB_LOG_FILE"
# carrier пропал: netifd роняет ВСЕ сессии разом (hotplug ifdown у каждой,
# autostart у netifd ещё 1 — он готов набирать сам)
i=1
for s in wan1 wan2 wan3 wan4; do
	ubus_fail "$s" '' 1
	pb_session_down "$s"
	pb_redial_event "$s"
	# срок проверяем сразу: таймер первой сессии (1 с) к концу цикла уже может
	# сработать и переписать файл назначения
	assert_eq "$(pb_redial_get "$s" REDIAL_DELAY)" "$i" "пауза $s — $i с (номер среди включённых)"
	i=$((i + 1))
done
assert_eq "$(pb_state_list | wc -l | tr -d ' ')" 0 "все сессии опущены, состояние снято"
assert_has "$PB_LOG_FILE" "сессия wan1: пауза 1 с перед повтором" "в лог: пауза wan1"
assert_has "$PB_LOG_FILE" "сессия wan2: пауза 2 с перед повтором" "в лог: пауза wan2"
assert_has "$PB_LOG_FILE" "сессия wan3: пауза 3 с перед повтором" "в лог: пауза wan3"
assert_has "$PB_LOG_FILE" "сессия wan4: пауза 4 с перед повтором" "в лог: пауза wan4"
assert_eq "$(grep -c 'netifd down' "$NETIFD_LOG")" 4 "автоподъём netifd подавлен у всех четырёх"
# carrier вернулся: каждый таймер набирает свой номер в свой срок
sleep 6
for s in wan1 wan2 wan3 wan4; do
	assert_eq "$(grep -c "netifd up $s" "$NETIFD_LOG")" 1 "набор $s по таймеру — ровно один"
done
# netifd вернул адреса (у wan2 — новый IP после набора), hotplug ifup применил
i=5
for s in wan1 wan2 wan3 wan4; do
	ubus_set "$s" "198.51.100.$i" 203.0.113.53
	pb_session_up "$s" "pppoe-$s"
	i=$((i + 1))
done
assert_eq "$(pb_state_list | wc -l | tr -d ' ')" 4 "после возврата carrier подняты все четыре — никто не потерян"
assert_eq "$(grep -c '"src"' "$PB_MOCK_STATE")" 4 "правило policy-routing на каждую сессию"
assert_eq "$(grep -c '^dhcp-host=' "$PB_DNSMASQ_FILE")" 4 "выдачи DHCP всех четырёх клиентов на месте"
# сторож релея флап переживает: за окно флапа таблицу никто не снимал, после
# возврата carrier она на месте (hotplug wan/lan зовёт pb_relay_apply — T33/T41)
assert_stream_hasnt "$(cat "$NFTLOG")" "delete table netdev" "таблица сторожа за флап не снималась"
pb_relay_wan_guard_apply
assert_stream_has "$(st_nft)" "ether daddr != 02:00:00:00:aa:01 drop" "после возврата carrier сторож на месте"

# --- (в) смена IP после редиала: перегенерация (регрессия S2) -------------
step "T49 (S16) смена IP после редиала: правила, ARP, DHCP и входящие перегенерированы"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 4
cfg_set redial_stagger 1
binding_policy_set 02:00:00:00:00:05 ports 5900
pb_load_settings
pb_gen_network
pb_gen_firewall
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(mget firewall.inb_1_1.dest_ip)" 198.51.100.5 "исходно: правило входящих на прежний IP"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.5,set:pb_wan1" "исходно: выдача на прежний IP"
# аренда клиента на прежний IP (формат dnsmasq: <срок> <MAC> <IP> <имя> …)
printf '1700000000 02:00:00:00:00:05 198.51.100.5 client1 *\n' >"$PB_DNSMASQ_LEASES"
assert_eq "$(wc -l <"$PB_DNSMASQ_LEASES" | tr -d ' ')" 1 "подготовка: аренда клиента на прежний IP есть"
: >"$NETIFD_LOG"
ubus_fail wan1 '' 1
pb_session_down wan1
pb_redial_event wan1
sleep 3
assert_has "$NETIFD_LOG" "netifd up wan1" "редиал состоялся по таймеру"
# провайдер выдал ДРУГОЙ адрес — состояние прошлой сессии не должно пережить набор
ubus_set wan1 198.51.100.9 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_has "$PB_MOCK_STATE" '"src": "198.51.100.9/32"' "новое правило policy-routing"
assert_hasnt "$PB_MOCK_STATE" '"src": "198.51.100.5/32"' "старого правила нет"
assert_has "$PB_MOCK_STATE" '"198.51.100.9"' "ARP на новый адрес"
assert_hasnt "$PB_MOCK_STATE" '"198.51.100.5"' "старой ARP-записи нет"
assert_has "$PB_DNSMASQ_FILE" "dhcp-host=02:00:00:00:00:05,198.51.100.9,set:pb_wan1" "выдача DHCP на новый IP"
assert_eq "$(mget firewall.inb_1_1.dest_ip)" 198.51.100.9 "правило входящих следует за новым IP"
assert_eq "$(inbound_rules | tr '\n' ' ')" "inb_1_1 " "правило входящих одно — без дублей"
assert_eq "$(wc -l <"$PB_DNSMASQ_LEASES" | tr -d ' ')" 0 "аренда клиента сброшена (bounce)"

# --- (г) отрицательный контроль ------------------------------------------
step "T50 (S16) отрицательный контроль: 0/мусор/неизвестная сессия, раннего набора нет"
runtime_reset
four_sessions
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 60
cfg_set redial_stagger 5
pb_load_settings
pb_gen_network
assert_eq "$(holdoffs)" "1 6 11 16" "подготовка: паузы по шагу 5 с"
: >"$NETIFD_LOG"
for s in wan1 wan2 wan3 wan4; do
	ubus_fail "$s" '' 1
	pb_session_down "$s"
	pb_redial_event "$s"
done
sleep 3
assert_eq "$(grep -c 'netifd up wan1' "$NETIFD_LOG")" 1 "wan1 набрал по своей паузе (1 с)"
assert_eq "$(grep -c 'netifd up wan2' "$NETIFD_LOG")" 0 "wan2 раньше своей паузы (6 с) не набирает"
assert_eq "$(grep -c 'netifd up wan3' "$NETIFD_LOG")" 0 "wan3 раньше своей паузы (11 с) не набирает"
pb_redial_cancel wan2
pb_redial_cancel wan3
pb_redial_cancel wan4
# мусор в настройке не ломает движок: умолчание + запись в лог
cfg_set redial_stagger 61
: >"$PB_LOG_FILE"
pb_load_settings
assert_eq "$PB_REDIAL_STAGGER" 3 "redial_stagger 61 (вне 0..60) → умолчание 3"
assert_has "$PB_LOG_FILE" "redial_stagger '61' вне 0..60" "в лог: шаг вне диапазона"
# сессия не из списка включённых: номера нет — работает базовая пауза, без сдвига
cfg_set redial_holdoff 7
pb_load_settings
assert_eq "$(pb_redial_base wanX fail)" 7 "неизвестная сессия — базовая пауза без сдвига"
# сдвиг не сокращает защитную паузу после отказа аутентификации
assert_eq "$(pb_redial_delay auth 1 "$(pb_redial_base wan4 auth)")" 609 "auth-пауза не меньше redial_auth_holdoff + сдвиг (600 + 3×3)"

# ============ карта S17: живучесть клиентского моста (флап LAN) ============
# Флап LAN-порта (переткнутый кабель, коммутатор, пере-энумерация USB-адаптера
# eth1) сам по себе состояние движка не теряет: аренды dnsmasq лежат в файле,
# конфигурация выдачи — в /tmp, правила policy-routing — в ядре. Но br-lan —
# устройство netifd, и его пересоздание снимает то, что поставил ТОЛЬКО движок:
# адреса шлюзов на мосту и статические ARP клиентов. Без них dnsmasq не
# обслуживает диапазон (нет адреса в этой сети), а обратный трафик не находит
# клиента — выдача «мертва» до перезагрузки. pb_lan_reconcile возвращает
# LAN-сторону из состояния сессий; ниже — восстановление и отрицательные
# контроли (не перезапускать dnsmasq, не возвращать опущенную сессию).

step "T51 (S17) флап LAN: адреса, ARP и policy-routing возвращаются из состояния"
runtime_reset
mkdir -p "$PB_IFACE_DIR/br-lan"
cfg_set addr_mode net24
pb_gen_network
ubus_set wan1 198.51.100.5 203.0.113.53
ubus_set wan2 203.0.113.9 198.51.100.53
pb_session_up wan1 pppoe-wan1
pb_session_up wan2 pppoe-wan2
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "подготовка: адрес шлюза wan1 на мосту"
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "подготовка: адрес шлюза wan2 на мосту"
assert_eq "$(grep -c '"src"' "$PB_MOCK_STATE")" 2 "подготовка: два правила policy-routing"
# аренды клиентов и конфигурация выдачи — то, что обязано пережить флап
mkdir -p "$(dirname "$PB_DNSMASQ_LEASES")"
printf '1700000001 02:00:00:00:00:05 198.51.100.5 client1 *\n' >"$PB_DNSMASQ_LEASES"
printf '1700000002 02:00:00:00:00:06 203.0.113.9 client2 *\n' >>"$PB_DNSMASQ_LEASES"
LEASES_MD5="$(md5sum <"$PB_DNSMASQ_LEASES")"
CFG_MD5="$(md5sum <"$PB_DNSMASQ_FILE")"
# Инстанс dnsmasq «жив»: pid-файл + карта процессов (иначе сторож справедливо
# решит, что процесса нет, и позовёт start — проверять «не перезапускался»
# будет не на чем). pid — свой процесс теста, comm — dnsmasq.
mkdir -p "$T/run" "$T/proc/$$"
printf 'dnsmasq\n' >"$T/proc/$$/comm"
printf '%s\n' "$$" >"$PB_DNSMASQ_PIDFILE"
: >"$SVC_LOG"; : >"$SYSCTL_LOG"; : >"$PB_LOG_FILE"
# netifd пересоздал мост: адреса и соседи пропали, у wan2 пропали ещё правило
# и маршрут (второй контроль — «пропало не всё, восстанавливаем недостающее»)
$MOCK ip addr flush dev br-lan
$MOCK ip neigh del 198.51.100.5 dev br-lan
$MOCK ip neigh del 203.0.113.9 dev br-lan
$MOCK ip rule del from 203.0.113.9/32 table 102 pref 2002
$MOCK ip route del default dev pppoe-wan2 table 102
assert_stream_hasnt "$(mip addr show dev br-lan)" "198.51.100.1/24" "флап: адрес шлюза wan1 снят (так делает netifd)"
assert_stream_hasnt "$(mip neigh show)" "198.51.100.5" "флап: статический ARP wan1 пропал"
assert_eq "$(grep -c '"src"' "$PB_MOCK_STATE")" 1 "флап: правило wan2 пропало, правило wan1 осталось"
assert_eq "$(pb_lan_iface_event lan; echo $?)" 0 "интерфейс lan распознан как клиентский мост"
assert_eq "$(pb_lan_iface_event wan1; echo $?)" 1 "интерфейс сессии мостом не считается (не трогаем)"
pb_lan_reconcile
assert_eq "$?" 0 "восстановление выполнено"
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "адрес шлюза wan1 возвращён"
assert_stream_has "$(mip addr show dev br-lan)" "203.0.113.1/24" "адрес шлюза wan2 возвращён"
assert_eq "$(mip addr show dev br-lan | wc -l | tr -d ' ')" 2 "на мосту ровно два адреса (без дублей)"
assert_stream_has "$(mip neigh show)" "198.51.100.5 dev br-lan lladdr 02:00:00:00:00:05" "статический ARP wan1 возвращён"
assert_stream_has "$(mip neigh show)" "203.0.113.9 dev br-lan lladdr 02:00:00:00:00:06" "статический ARP wan2 возвращён"
assert_stream_has "$(mip rule show)" "from 203.0.113.9/32 lookup 102" "правило wan2 в таблице 102 возвращено"
assert_stream_has "$(mip route show table 102)" "default dev pppoe-wan2" "маршрут таблицы 102 возвращён"
assert_eq "$(grep -c '"src"' "$PB_MOCK_STATE")" 2 "в ядре снова два правила policy-routing"
assert_eq "$(md5sum <"$PB_DNSMASQ_LEASES")" "$LEASES_MD5" "аренды клиентов не тронуты (персистентность)"
assert_eq "$(md5sum <"$PB_DNSMASQ_FILE")" "$CFG_MD5" "конфигурация выдачи не менялась"
assert_eq "$(grep -c 'dnsmasq ' "$SVC_LOG" 2>/dev/null || true)" 0 "инстанс dnsmasq НЕ перезапускался (аренды живы)"
assert_has "$SYSCTL_LOG" "net/ipv4/conf/br-lan/rp_filter=2" "rp_filter моста восстановлен (у нового моста — умолчание)"
assert_has "$PB_LOG_FILE" "LAN-сторона восстановлена" "в журнал: LAN-сторона восстановлена по состоянию сессий"
# идемпотентность: повторное событие моста (ifup → ifupdate) ничего не меняет
STATE1="$(st_ip_state)"
pb_lan_reconcile
assert_eq "$(st_ip_state)" "$STATE1" "повторное восстановление побитово ничего не меняет"
assert_eq "$(mip addr show dev br-lan | wc -l | tr -d ' ')" 2 "адреса не задвоились"
assert_eq "$(grep -c '"src"' "$PB_MOCK_STATE")" 2 "правила не задвоились"

step "T51 (S17) отрицательный контроль: опущенная сессия не возвращается"
pb_session_down wan2
$MOCK ip addr flush dev br-lan
: >"$PB_LOG_FILE"
pb_lan_reconcile
assert_stream_has "$(mip addr show dev br-lan)" "198.51.100.1/24" "живая сессия wan1 восстановлена"
assert_stream_hasnt "$(mip addr show dev br-lan)" "203.0.113.1/24" "адрес опущенной wan2 не возвращается"
assert_stream_hasnt "$(mip rule show)" "from 203.0.113.9/32" "правило опущенной wan2 не возвращается"
assert_stream_hasnt "$(mip neigh show)" "203.0.113.9" "ARP опущенной wan2 не возвращается"

step "T51 (S17) сторож dnsmasq: мёртвый инстанс поднимается, живой не трогается"
mkdir -p "$T/proc" "$T/run"
sleep 30 &
LIVE_PID=$!
mkdir -p "$T/proc/$LIVE_PID"
printf 'dnsmasq\n' >"$T/proc/$LIVE_PID/comm"
printf '%s\n' "$LIVE_PID" >"$PB_DNSMASQ_PIDFILE"
if pb_dnsmasq_alive; then ok "живой инстанс dnsmasq распознан (pid $LIVE_PID)"; else no "живой инстанс принят за мёртвый"; fi
: >"$SVC_LOG"
pb_dnsmasq_ensure
assert_eq "$(grep -c 'dnsmasq ' "$SVC_LOG" 2>/dev/null || true)" 0 "живой инстанс не перезапускался"
kill "$LIVE_PID" 2>/dev/null
wait "$LIVE_PID" 2>/dev/null
if pb_dnsmasq_alive; then no "мёртвый процесс считается живым (pid $LIVE_PID)"; else ok "мёртвый инстанс распознан"; fi
: >"$SVC_LOG"; : >"$PB_LOG_FILE"
pb_dnsmasq_ensure
assert_has "$SVC_LOG" "dnsmasq start clients" "мёртвый инстанс поднят заново"
assert_has "$PB_LOG_FILE" "поднят заново" "в журнал: инстанс поднят, аренды сохранены"

step "T51 (S17) склейка: hotplug вызывает восстановление на событии моста"
HP="$REPO/files/etc/hotplug.d/iface/99-pppoe-bridge"
assert_has "$HP" 'pb_lan_iface_event "$INTERFACE" && pb_lan_reconcile' \
	"на ifup/ifupdate интерфейса моста вызывается pb_lan_reconcile"
assert_has "$HP" 'pb_lan_iface_event "$INTERFACE" &&' "события моста отфильтрованы по интерфейсу"
assert_eq "$(grep -c 'pb_lan_iface_event' "$HP")" 2 "восстановление и лог опускания — только для моста"

# ============== карта S18: «залипшая» сессия BRAS после обрыва канала =======
# При обрыве линка PADT до BRAS не доходит (один кадр без повторов; при мёртвом
# линке он вообще не уходит — source в common.sh и docs/pppoe-engine.md §16).
# BRAS держит старую сессию до своего таймаута и отбивает аутентификацию нового
# набора. Отказ по коду/тексту/таймингу НЕ отличим от неверного пароля, поэтому
# повод — контекст: сессия только что работала с этими же кредами и оборвалась
# без нашего запроса. Тогда пауза начинается с redial_stale_holdoff и
# удваивается до redial_auth_holdoff (1, 2, 4, …, auth-пауза), а не держит
# auth-паузу с первого отказа.

step "T52 (S18) отказ после обрыва канала: короткая пауза вместо auth-паузы"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 60
cfg_set redial_auth_holdoff 5
cfg_set redial_stagger 0
cfg_set redial_stale_holdoff 1
cfg_set redial_stale_window 120
pb_load_settings
pb_gen_network
: >"$PB_LOG_FILE"; : >"$NETIFD_LOG"
# сессия РАБОТАЛА: подъём с адресом = креды прошли аутентификацию
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
assert_eq "$(pb_stale_get wan1 STALE_BROKE_AT)" "" "подозрений нет: здоровый подъём файл не создаёт"
# обрыв канала: netifd код HANGUP (pppd exit 16), autostart ещё 1
ubus_fail wan1 HANGUP 1
pb_session_down wan1
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" fail "обрыв — обычная причина fail"
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 1 "обычная пауза redial_holdoff"
case "$(pb_stale_get wan1 STALE_BROKE_AT)" in
'' | *[!0-9]*) no "момент разрыва работавшей сессии не записан" ;;
*) ok "момент разрыва работавшей сессии записан" ;;
esac
if [ -n "$(pb_stale_get wan1 STALE_CREDS)" ]; then ok "отпечаток кредов на момент обрыва записан"; else no "отпечатка кредов нет"; fi
# набор отбит аутентификацией: BRAS ещё держит старую сессию
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_REASON)" auth "причина — отказ аутентификации"
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 1 "короткая пауза redial_stale_holdoff=1, а не auth-пауза 5"
assert_has "$PB_LOG_FILE" "подозрение на залипшую сессию BRAS" "в журнал: подозрение и короткая пауза"
assert_has "$NETIFD_LOG" "netifd down wan1" "автоподъём подавлен и на короткой паузе"
# лестница: 1 → 2 → 4 → упирается в auth-паузу 5 и дальше не растёт
for want in 2 4 5 5; do
	pb_redial_cancel wan1	# снимаем таймер, не дожидаясь паузы (срок — вопрос T54)
	ubus_fail wan1 AUTH_TOPEER_FAILED 0
	pb_redial_event wan1
	assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" "$want" "лестница коротких пауз: $want с"
done
# сессия поднялась (BRAS отпустил старую) — подозрение снято
pb_redial_cancel wan1
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
if [ -f "$(pb_stale_file wan1)" ]; then no "успешный подъём не снял подозрение"; else ok "успешный подъём снял подозрение (файл удалён)"; fi

step "T53 (S18) отрицательный контроль: неверный пароль остаётся на auth-паузе"
runtime_reset
cfg_set redial_auth_holdoff 5
cfg_set redial_stale_holdoff 1
cfg_set redial_stale_window 120
pb_load_settings
pb_gen_network
: >"$PB_LOG_FILE"
# (а) сессия ещё ни разу не работала — отказ означает именно креды
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 5 "первый набор (не работала ни разу) — полная auth-пауза"
pb_redial_cancel wan1
# (б) сессия работала, но пароль правили ПОСЛЕ разрыва — тоже полная пауза
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
ubus_fail wan1 HANGUP 1
pb_session_down wan1
pb_redial_event wan1
pb_redial_cancel wan1
sed -i "/^config session 'wan1'\$/,/^\$/ s/^\toption password 'secret1'\$/\toption password 'secret1-typo'/" "$PB_CONFIG"
assert_eq "$(mget pppoe-bridge.wan1.password)" 'secret1-typo' "подготовка: пароль сессии изменён"
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 5 "креды изменили — полная auth-пауза (возможна опечатка)"
pb_redial_cancel wan1
# (в) разрыв старше окна — подозрение не срабатывает
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
ubus_fail wan1 HANGUP 1
pb_session_down wan1
pb_redial_event wan1
pb_redial_cancel wan1
cfg_set redial_stale_window 1
pb_load_settings
sleep 2
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 5 "разрыв старше окна — полная auth-пауза"
pb_redial_cancel wan1
# (г) остановка по запросу (админ/apply) обрывом не считается
cfg_set redial_stale_window 120
pb_load_settings
ubus_set wan1 198.51.100.5 203.0.113.53
pb_session_up wan1 pppoe-wan1
ubus_fail wan1 USER_REQUEST 0
pb_session_down wan1
pb_redial_event wan1
assert_eq "$(pb_stale_get wan1 STALE_BROKE_AT)" "" "USER_REQUEST — не обрыв, отметки нет"
ubus_fail wan1 AUTH_TOPEER_FAILED 0
pb_redial_event wan1
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 5 "и отказ после неё — полная auth-пауза"
pb_redial_cancel wan1
# (д) мусор в настройках — умолчания и запись в журнал
cfg_set redial_stale_holdoff 'abc'
cfg_set redial_stale_window 99999
: >"$PB_LOG_FILE"
pb_load_settings
assert_eq "$PB_REDIAL_STALE_HOLDOFF" 60 "мусор в redial_stale_holdoff → умолчание 60"
assert_eq "$PB_REDIAL_STALE_WINDOW" 600 "redial_stale_window вне 1..3600 → умолчание 600"
assert_has "$PB_LOG_FILE" "redial_stale_holdoff" "в журнал: значение отвергнуто"

step "T54 (S18) флап: у сессий свои короткие паузы; status/doctor и stop движка"
runtime_reset
cfg_set redial_holdoff 1
cfg_set redial_max_holdoff 60
cfg_set redial_auth_holdoff 60
cfg_set redial_stagger 3
cfg_set redial_stale_holdoff 2
cfg_set redial_stale_window 300
pb_load_settings
pb_gen_network
i=5
for s in wan1 wan2; do
	ubus_set "$s" "198.51.100.$i" 203.0.113.53
	pb_session_up "$s" "pppoe-$s"
	i=$((i + 1))
done
: >"$NETIFD_LOG"
# carrier пропал: обе сессии падают разом (netifd ещё готов набирать сам)
for s in wan1 wan2; do
	ubus_fail "$s" HANGUP 1
	pb_session_down "$s"
	pb_redial_event "$s"
done
# carrier вернулся, но BRAS держит обе старые сессии: набор отбит
for s in wan1 wan2; do
	pb_redial_cancel "$s"
	ubus_fail "$s" AUTH_TOPEER_FAILED 0
	pb_redial_event "$s"
done
assert_eq "$(pb_redial_get wan1 REDIAL_DELAY)" 2 "wan1: короткая пауза 2 с (номер 1 — без сдвига)"
assert_eq "$(pb_redial_get wan2 REDIAL_DELAY)" 5 "wan2: короткая пауза 2 + сдвиг 3 с (номер 2)"
# счёт «ровно один набор» — только за текущие короткие паузы: таймеры первой
# аварии (fail-пауза 1 с у wan1) могли сработать, пока назначалась wan2
: >"$NETIFD_LOG"
sleep 7
for s in wan1 wan2; do
	assert_eq "$(grep -c "netifd up $s" "$NETIFD_LOG")" 1 "пауза выдержана, набор $s ровно один"
done
# пометка в status/doctor живёт в файле состояния S18, а не в назначении повтора
assert_stream_has "$(pb_status)" "возможна залипшая сессия BRAS" "status: пометка короткой паузы"
assert_stream_has "$(pb_doctor)" "возможна залипшая сессия BRAS" "doctor: пометка короткой паузы"
pb_teardown
for s in wan1 wan2; do
	if [ -f "$(pb_stale_file "$s")" ]; then no "stop движка оставил состояние S18 ($s)"; else ok "stop движка снял состояние S18 ($s)"; fi
done

# ============================== итог ========================================
printf '\nИТОГ: проверок %d, провалов %d (каталог прогона %s)\n' "$((PASS + FAIL))" "$FAIL" "$T"
[ "$FAIL" = 0 ] || exit 1
exit 0
