#!/bin/sh
# shellcheck shell=busybox  # целевая оболочка — busybox ash (OpenWrt)
# /usr/lib/pppoe-bridge/common.sh — общая библиотека движка PPPoE→IP/DHCP (карта S2).
#
# Назначение: превратить «N включённых PPPoE-сессий + MAC-привязки» из
# /etc/config/pppoe-bridge в работающее устройство:
#   * секции proto pppoe в /etc/config/network (+ сессии в list network зоны wan);
#   * при подъёме сессии — снятие публичного IP с ppp-интерфейса, адрес шлюза
#     <IP/24>.1 на клиентском мосту, policy-routing по source IP, выдачи
#     dnsmasq по MAC, статический ARP на клиента, MSS-clamp, rp_filter/proxy_arp;
#   * при опускании — полная обратная чистка; повторный вызов не создаёт дублей.
#
# Библиотека подключается из /etc/init.d/pppoe-bridge и
# /etc/hotplug.d/iface/99-pppoe-bridge. Все внешние команды вызываются только
# через обёртки pb_run_* / pb_svc_* — это позволяет прогонять всю логику на
# хосте со скриптами-моками (tests/pppoe-engine-test.sh), без железа.
#
# Модель (механика reference-реализации arcboxlabs pppoe-half-bridge; код свой):
#   клиент MAC_C получает по DHCP ровно публичный IP X своей сессии, а шлюзом —
#   адрес устройства на клиентском мосту (этот адрес клиент и ARP-ит). Пакеты
#   клиента (source X) уходят в таблицу 100+N → default dev pppoe-wanN; обратный
#   трафик приходит на pppoe-wanN, но X локально снят (addr flush) → идёт по
#   connected-маршруту клиентской подсети dev br-lan на клиента (статический
#   ARP). NAT нет. Маска клиента и адрес шлюза зависят от режима адресации.
#
# Режим адресации клиента (settings.addr_mode или session.addr_mode, карты
# S2-ДОП и S13):
#   net30 (по умолчанию, карта S13) — клиент получает IP сессии с маской /30, а
#   устройство занимает ВТОРОЙ работоспособный адрес того же /30-блока: клиент и
#   шлюз — соседи внутри /30 (блок содержит адрес сети, два рабочих адреса и
#   широковещательный). Всё остальное, включая соседей по провайдерской /24, для
#   клиента ЗА шлюзом, поэтому он не ARP-ит их напрямую — дефект net24 (ARP
#   соседей провайдерского сегмента молчит при proxy_arp=0, связь с ними мертва,
#   хотя через туннель они достижимы) не воспроизводится. Понимает любой
#   DHCP-клиент, включая macOS. Цена: адрес клиента делится с соседом по /30 —
#   две сессии в ОДНОМ /30-блоке несовместимы (первая занимает адрес, вторая не
#   адресуется: её шлюз совпал бы с адресом клиента первой), а адрес вида …​.0
#   или …​.3 по модулю 4 (адрес сети / широковещательный адрес своего /30) в /30
#   не раскладывается — такая сессия обслуживается как net24 (деградация с
#   записью в лог, а не отказ: иначе четверть провайдерских адресов осталась бы
#   без связи);
#   net24 — клиент получает IP сессии с маской /24, шлюз <IP/24>.1 (прежнее
#   поведение; клиент считает on-link всю провайдерскую /24 и ARP-ит соседей —
#   при proxy_arp=0 их связь мертва). Оставлен для совместимости;
#   strict32 — клиенту выдаётся ровно /32 (опция 1 = 255.255.255.255), а маршрут
#   по умолчанию — через опции 121 (RFC 3442) и 249 (MS) на шлюз <IP/24>.1,
#   который устройство продолжает занимать на клиентском мосту; опция 3 остаётся
#   для клиентов, игнорирующих 121. macOS разбирает 121/249 криво — для Mac не
#   годится.
# Режим задаётся на устройство (settings) и переопределяется на сессию
# (session.addr_mode): L3-конфликта между режимами нет, пока адрес шлюза одной
# сессии не совпал с адресом клиента другой (проверка pb_addr_conflict).
#
# Переподключение сессий (settings.redial_*, карта S2-ДОП): после обрыва netifd
# сам немедленно перезапускает pppd (interface_handle_config_change →
# interface_set_up, autostart=1), а при неверном пароле это поток PAP/CHAP-попыток
# к BRAS — за него провайдеры банят линию. Движок подавляет немедленный повтор
# (`ifdown` сессии → autostart=false в netifd) и сам поднимает сессию по таймеру:
# обычный обрыв — redial_holdoff × 2^(n−1) с пределом redial_max_holdoff, отказ
# аутентификации — redial_auth_holdoff (пп. «Переподключение» в docs/pppoe-engine.md).
#
# Про применение конфигурации dnsmasq: SIGHUP dnsmasq НЕ перечитывает
# конфигурационные файлы (man dnsmasq: «SIGHUP does NOT re-read the configuration
# file»); SIGHUP перечитывает только /etc/hosts, /etc/ethers, --addn-hosts и
# --dhcp-hostsfile/-dir, --dhcp-optsfile/-dir. Диапазоны dhcp-range (нужны для
# режима «static»: без диапазона DHCP-сервис выключается целиком) в
# hostsdir/optsdir не помещаются, поэтому изменённую конфигурацию клиентского
# сегмента применяем перезапуском ЭТОГО инстанса dnsmasq
# (/etc/init.d/dnsmasq stop|start clients) — и только когда содержимое изменилось.

PATH="${PATH:-/usr/sbin:/usr/bin:/sbin:/bin}"
export PATH

# --- параметры и пути (в тестах переопределяются) ---------------------------
# Внутренний разделитель полей («<тип><TAB><имя><TAB><ключ>=<знач>»). Именно TAB,
# а не «|»: логин/пароль провайдера могут содержать «|», и старый разбор молча
# резал значение по нему (находка Ф1 ревью t_f110959e). TAB в значениях UCI
# практически недостижим (в реквизитах PPPoE не встречается).
PB_TAB="$(printf '\t')"
: "${PB_CONFIG:=/etc/config/pppoe-bridge}"
: "${PB_FILE_NETWORK:=/etc/config/network}"
: "${PB_FILE_FIREWALL:=/etc/config/firewall}"
: "${PB_STATE_DIR:=/tmp/pppoe-bridge}"
: "${PB_DNSMASQ_FILE:=/tmp/dnsmasq.clients.d/pppoe-bridge.conf}"
: "${PB_DNSMASQ_LEASES:=/tmp/dhcp.clients.leases}"
: "${PB_DNSMASQ_INSTANCE:=clients}"
: "${PB_IFACE_DIR:=/sys/class/net}"
: "${PB_PROC_DIR:=/proc}"

PB_TABLE_BASE=100		# policy-routing: таблица 100+N
PB_RULE_PREF_BASE=2000		# приоритет правил 2000+N (fw4/netifd не занимают)
PB_SECTION_MARK=pbridge		# маркер своих секций в /etc/config/network
PB_TAG_PREFIX=pb_		# тег сессии в dnsmasq (set:/tag:)
PB_NFT_TABLE=pppoe_bridge	# своя таблица nftables (MSS-clamp, без NAT)
PB_DEF_WAN_DEV=eth0
PB_DEF_LAN_DEV=br-lan
PB_DEF_MTU=1492
PB_DEF_LEASE=2m
PB_DEF_PROXY_ARP=0
# Режим адресации клиента по умолчанию (карта S13): /30. Прежний net24
# оставлен для совместимости, strict32 — для клиентов, понимающих 121/249.
PB_DEF_ADDR_MODE=net30
PB_DEF_REDIAL_HOLDOFF=5
PB_DEF_REDIAL_MAX_HOLDOFF=300
PB_DEF_REDIAL_AUTH_HOLDOFF=600
# Сдвиг первого повтора между сессиями (карта S16), с. При флапе eth0 падают
# ВСЕ сессии разом, и без сдвига их PADI уходят в одну секунду — на прижимистом
# BRAS это выглядит как флуд (у нас есть пауза против бана, но одновременный
# старт ею не разнесён). Каждая сессия получает собственный начальный holdoff
# holdoff + (номер_сессии − 1) × redial_stagger — формула и обоснование шага в
# docs/pppoe-engine.md §14 (от §2.1 — ссылка). 0 — сдвига нет (прежнее поведение).
PB_DEF_REDIAL_STAGGER=3
# «Залипшая» сессия BRAS после обрыва канала (карта S18). Если сессия оборвалась
# так, что PADT до BRAS не дошёл, BRAS держит старую сессию до своего таймаута и
# отбивает аутентификацию нового набора. По коду/тексту/таймингу этот отказ НЕ
# отличим от неверного пароля, поэтому поводом служит КОНТЕКСТ (сессия только что
# работала с этими же кредами и оборвалась без нашего запроса): тогда пауза
# начинается с redial_stale_holdoff и удваивается до redial_auth_holdoff.
# redial_stale_window — насколько свежим должен быть разрыв, чтобы подозрение
# считалось (окно жизни залипшей сессии на BRAS). Механика — docs/pppoe-engine.md §16.
PB_DEF_REDIAL_STALE_HOLDOFF=60
PB_DEF_REDIAL_STALE_WINDOW=600
PB_DEF_LCP_ECHO_INTERVAL=20
PB_DEF_LCP_ECHO_FAILURE=5
PB_RESERVED_NAMES='wan lan mgmt loopback globals'

# --- входящий форвардинг WAN→LAN по привязкам (карты S12, S15) --------------
# Дефект живой приёмки 17.10.2026: транзит был только lan→wan, и входящие
# соединения к публичному IP клиента (VNC/SSH/ping) резались политикой зоны
# wan. Карта S12 сделала транзит настройкой, но ГЛОБАЛЬНОЙ (settings) — при
# нескольких клиентах с разными политиками это неверно (поправка Александра
# при живой приёмке S12). Карта S15 переносит настройку в КАЖДУЮ привязку:
#   config binding
#       option inbound_mode 'all|none|ports'   (нет опции = all)
#       list inbound_port '5900'                (только для ports)
# Движок ставит в /etc/config/firewall правило на привязку с dest_ip = IP
# клиента этой привязки, поэтому клиенты друг другу не мешают, политика
# следует за сменой IP (ifupdate) и снимается вместе с привязкой.
# Статического транзита wan→lan в образе НЕТ: зонный forwarding wan→lan
# разрешал бы любой входящий трафик ВСЕМ клиентам сразу и перекрыл бы
# per-binding политику (docs/decisions.md, запись S15).
PB_DEF_INBOUND_MODE=all
# Имена правил движка в /etc/config/firewall: inb_<номер сессии>_<номер правила>.
# Префикс — пространство имён движка: секции с такими именами он считает
# своими и снимает, когда привязка исчезла, сессия опустилась или список
# портов сократился. Номер сессии — её место среди включённых (как table/pref
# policy-routing), поэтому имена стабильны между перегенерациями.
PB_INBOUND_RULE_PREFIX=inb_
# Правила старой схемы S12 (settings.inbound_mode → inbound_1..N): движок
# снимает их при любой генерации — настройка переехала в привязки (карта S15).
PB_INBOUND_LEGACY_PREFIX=inbound_

# --- MAC клиента на WAN: macvlan-spoof (карта S10) --------------------------
# Сессия с option client_mac_mode '1' (по умолчанию '0') поднимается не на
# порту провайдера, а на macvlan-интерфейсе pvmacN с MAC привязанного клиента:
# BRAS видит и discovery, и сессию от самого клиентского устройства. macvlan
# создаёт сам netifd по декларативной секции `config device` (свой `ip link
# add` не используем) — движок только раскладывает секции и снимает их, когда
# режим выключили (docs/pppoe-engine.md §12).
PB_DEF_CLIENT_MAC_MODE=0
# Имя macvlan-устройства: pvmac + номер включённой сессии (как table/pref —
# стабильно между перегенерациями, 10 символов максимум при ≤4 сессиях).
PB_MACVLAN_PREFIX=pvmac
# Интерфейсы самого устройства: их MAC нельзя ставить на WAN (иначе сессия
# поднялась бы от имени порта и его MAC «пропал» бы у штатных сессий).
PB_SELF_MAC_DEVS='eth0 eth1 br-lan usb0 br-mgmt'

# --- релей PPPoE LAN↔WAN (карта S6) -----------------------------------------
# Релей — штатный демон pppoe-relay (пакет rp-pppoe-relay, feeds/packages).
# Движок не запускает его сам: конфигурацию релея (/etc/config/pppoe, схема
# пакета) генерирует pb_relay_gen_conf, а сервисом (procd: respawn + триггеры
# по интерфейсам) управляет /etc/init.d/pppoe-relay из пакета.
# По умолчанию релей ВЫКЛЮЧЕН (карта S9). Поводом стала живая приёмка
# 15.10.2026: при включённом релее соседний PPPoE-клиент на общем WAN-сегменте
# не подключился, а после выключения релея помогла только перезагрузка клиента
# (похоже на залипшую на BRAS сессию без PADT — причину тогда доказать не
# удалось, и вину демона мы не приписываем). Требование карты S9 —
# безопасность сосуществования на общем сегменте: релей обслуживает ТОЛЬКО
# сессии, инициированные с LAN, и структурно не может принять чужой PPPoE.
# Это и обеспечивает сторож pb_relay_wan_guard_apply — обязательное условие
# запуска. Умолчание держим выключенным и здесь, а не только в поставляемом
# конфиге: оператор, удаливший опцию, не должен получить релей включённым.
PB_DEF_RELAY_ENABLED=0
PB_DEF_RELAY_MAXSESSIONS=64
PB_DEF_RELAY_TIMEOUT=600
# Префикс «:» — как у остальных путей файла: значения можно переопределить из
# окружения (тесты на хосте подменяют их своими путями).
: "${PB_RELAY_CONF:=pppoe}"		# uci-конфиг пакета: config pppoe_relay
: "${PB_RELAY_SECTION:=relay}"
: "${PB_RELAY_NFT_TABLE:=pppoe_relay_acl}"	# таблица bridge-семейства (ACL)
: "${PB_RELAY_GUARD_TABLE:=pppoe_relay_wan}"	# таблица netdev-семейства (сторож WAN)
: "${PB_RELAY_GUARD_CHAIN:=ingress}"	# цепочка-хук ingress на порту провайдера
: "${PB_RELAY_SVC:=/etc/init.d/pppoe-relay}"	# сервис пакета rp-pppoe-relay
PB_RELAY_ETH_DISC=0x8863	# PPPoE discovery
PB_RELAY_ETH_SESS=0x8864	# PPPoE session

# --- журнал ----------------------------------------------------------------
pb_log() {
	[ -n "${PB_LOG_FILE:-}" ] && printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$PB_LOG_FILE"
	if command -v logger >/dev/null 2>&1; then
		logger -t pppoe-bridge -p daemon.notice "$*" 2>/dev/null || true
	else
		printf 'pppoe-bridge: %s\n' "$*" >&2
	fi
}

# --- обёртки внешних команд (точки подмены в тестах) ------------------------
pb_run_ip() { ip "$@"; }
pb_run_uci() { uci "$@"; }
pb_run_nft() { nft "$@"; }
pb_run_ubus() { ubus "$@"; }
pb_jsonfilter() { jsonfilter "$@"; }
# Подъём/опускание сессии силами netifd. Именно эти вызовы подавляют немедленный
# повтор после обрыва (down → autostart=false) и запускают набор (up).
pb_run_ifup() { pb_run_ubus call "network.interface.$1" up >/dev/null 2>&1; }
pb_run_ifdown() { pb_run_ubus call "network.interface.$1" down >/dev/null 2>&1; }
pb_svc_dnsmasq() { /etc/init.d/dnsmasq "$@"; }
pb_svc_network_reload() { /etc/init.d/network reload; }
pb_svc_firewall_reload() { /etc/init.d/firewall reload; }
# Сервис релея PPPoE (карта S6) — штатный init-скрипт пакета rp-pppoe-relay.
pb_svc_relay() { "$PB_RELAY_SVC" "$@"; }
pb_iface_exists() { [ -e "$PB_IFACE_DIR/$1" ]; }
pb_sysctl_set() { printf '%s\n' "$2" >"/proc/sys/$1"; }
# Журнал (logread) — источник диагностики отказов (карта S8). Точка подмены, как
# остальные pb_run_*: хостовые тесты подставляют образец лога (tests/procd-doctor-test.sh).
# shellcheck disable=SC2120  # аргументы logread пробрасываются вызывающим; тесты зовут без них
pb_run_logread() { logread "$@"; }

# --- проверки значений ------------------------------------------------------
# Имя сессии → имя устройства «pppoe-<имя>» (ppp.sh: ifname "${proto}-${config}").
# IFNAMSIZ = 16 (15 значащих), а pppd 2.5.2 молча обрезает ifname через strlcpy
# (options.c: req_ifname[IFNAMSIZ]) — обрезанное устройство движок потом не найдёт
# («pppoe-$s»), а две длинные сессии схлопнутся в одно имя. Поэтому предел имени —
# 9 символов: 6 («pppoe-») + 9 = 15 (находка Ф5 ревью t_f110959e).
PB_NAME_MAX=9
pb_valid_name() {
	case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
	[ ${#1} -le "$PB_NAME_MAX" ]
}

pb_valid_dev() {
	case "$1" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac
	[ ${#1} -le 20 ]
}

pb_valid_mac() {
	case "$1" in ''|*[!0-9a-f:]*) return 1 ;; esac
	printf '%s' "$1" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
}

# pb_mac_unicast <mac> — 0, если MAC unicast (бит 0 первого октета = 0).
# Групповые адреса (01:00:5e:…, 33:33:…) и широковещательный ff:… сюда не
# проходят: интерфейс с таким MAC не может быть источником PPPoE-сессии.
pb_mac_unicast() {
	local first="${1%%:*}"
	[ "${#first}" = 2 ] || return 1
	[ $((0x$first & 1)) -eq 0 ]
}

# pb_mac_zero <mac> — 0, если это 00:00:00:00:00:00 (формально unicast, но
# назначать его интерфейсу нельзя: кадры с таким source не принимает BRAS).
pb_mac_zero() {
	[ "$1" = 00:00:00:00:00:00 ]
}

# pb_iface_mac <устройство> → MAC из sysfs (нижний регистр); пусто — нет
# устройства или MAC не разбирается. Одна реализация на сторож релея (S9) и
# проверку spoof-MAC (S10).
pb_iface_mac() {
	local f="$PB_IFACE_DIR/$1/address" m
	[ -f "$f" ] || return 1
	m="$(tr 'A-F' 'a-f' <"$f" 2>/dev/null | tr -d ' 	\r\n')"
	pb_valid_mac "$m" || return 1
	printf '%s\n' "$m"
}

# pb_self_macs — MAC самого R2S (порты и мосты), по одному в строке.
# PB_WAN_DEV/PB_LAN_DEV берём с умолчанием: функцию зовут и до pb_load_settings
# (под set -u несвязанная переменная уронила бы вызов).
pb_self_macs() {
	local d m
	for d in $PB_SELF_MAC_DEVS ${PB_WAN_DEV:-$PB_DEF_WAN_DEV} ${PB_LAN_DEV:-$PB_DEF_LAN_DEV}; do
		m="$(pb_iface_mac "$d")" && printf '%s\n' "$m"
	done
}

# pb_mac_is_self <mac> — 0, если MAC принадлежит интерфейсу самого устройства
pb_mac_is_self() {
	local m
	for m in $(pb_self_macs); do
		[ "$m" = "$1" ] && return 0
	done
	return 1
}

pb_valid_ip() {
	local a b c d oifs x
	oifs="$IFS"
	IFS=.
# shellcheck disable=SC2046,SC2086  # намеренный split по IFS=.: разбор октетов адреса
	set -- $1
	IFS="$oifs"
	[ $# -eq 4 ] || return 1
	a="$1"; b="$2"; c="$3"; d="$4"
	case "$a$b$c$d" in ''|*[!0-9]*) return 1 ;; esac
	for x in "$a" "$b" "$c" "$d"; do
		[ "$x" -le 255 ] || return 1
	done
	return 0
}

pb_reserved_name() {
	local n
	for n in $PB_RESERVED_NAMES; do
		[ "$n" = "$1" ] && return 0
	done
	return 1
}

# pb_valid_uint <значение> <мин> <макс> — целое число в диапазоне
pb_valid_uint() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	[ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# pb_valid_port_spec <порт>|<A-B> — запись списка settings.inbound_port:
# порт 1..65535 или диапазон A-B с 1 <= A <= B <= 65535 (карта S12).
# Пробелы по КРАЯМ срезаются (значение UCI могло прийти из формы), внутренний
# пробел — отказ: '22 23' это не два порта и не порт 2223, а опечатка.
pb_valid_port_spec() {
	local p a b rest
	p="$(printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
	case "$p" in
	*-*)
		# Лишний дефис — отказ, а не «взять крайние числа»: иначе
		# '10-20-30' молча стал бы диапазоном 10-30 (середина терялась,
		# и правило открывало порты, которых админ не называл).
		rest="${p#*-}"
		case "$rest" in *-*) return 1 ;; esac
		a="${p%%-*}"
		b="${p##*-}"
		# a и b проверяются по отдельности, до арифметики: на пустом
		# операнде ('-80', '8080-') [ x -ge 1 ] писала в stderr
		# «integer expression expected» — мусор в procd-логе при каждом
		# boot/reload/status/doctor с битой настройкой.
		case "$a" in ''|*[!0-9]*) return 1 ;; esac
		case "$b" in ''|*[!0-9]*) return 1 ;; esac
		[ "$a" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ]
		;;
	*) pb_valid_uint "$p" 1 65535 ;;
	esac
}

# --- разбор /etc/config/pppoe-bridge ----------------------------------------
# Свой минимальный разбор UCI (не тянем /lib/functions.sh): на выходе строки
#   <тип><TAB><имя><TAB>            — заголовок секции
#   <тип><TAB><имя><TAB><ключ>=<знач>
# Разделитель полей — TAB (PB_TAB), а не «|»: логин/пароль провайдера могут
# содержать «|», и прежний разбор молча резал значение по нему, из-за чего
# PPPoE-аутентификация падала без внятной причины (Ф1 ревью t_f110959e).
# Значения разбираются по правилам libuci: значение в одинарных кавычках, а
# кавычка внутри значения записана как кавычка+обратный слэш+две кавычки —
# ровно так её пишет uci commit (проверено round-trip'ом через тест-мок uci).
pb_cfg_dump() {
	[ -r "$PB_CONFIG" ] || return 0
	awk '
		function unq(s,   i, n, out, esc) {
			# esc — эскейп libuci: кавычка, обратный слэш, две кавычки
			esc = q "\\" q q
			if (substr(s, 1, 1) != q) return s
			out = ""
			n = length(s)
			for (i = 2; i <= n; i++) {
				if (substr(s, i, 4) == esc) { out = out q; i = i + 3; continue }
				if (substr(s, i, 1) == q) break
				out = out substr(s, i, 1)
			}
			return out
		}
		function emit(   i) {
			if (type == "") return
			print type OFS name OFS
			for (i = 1; i <= nopt; i++) print type OFS name OFS opt[i]
			nopt = 0
		}
		BEGIN { q = sprintf("%c", 39); OFS = sprintf("%c", 9); type = ""; name = "" }
		/^[[:blank:]]*(#|$)/ { next }
		/^[[:blank:]]*config[[:blank:]]/ {
			emit()
			type = $2
			name = ""
			if (NF >= 3) {
				sub(/^[[:blank:]]*config[[:blank:]]+[^[:blank:]]+[[:blank:]]*/, "", $0)
				name = unq($0)
			}
			next
		}
		/^[[:blank:]]*(option|list)[[:blank:]]/ {
			line = $0
			key = $2
			sub(/^[[:blank:]]*(option|list)[[:blank:]]+[^[:blank:]]+[[:blank:]]*/, "", line)
			sub(/[[:blank:]]+$/, "", line)
			opt[++nopt] = key "=" unq(line)
			next
		}
		END { emit() }
	' "$PB_CONFIG"
}

# pb_sessions → "<имя><TAB><username><TAB><password>" включённых сессий, в порядке
# файла. Разделитель — TAB: логин/пароль могут содержать «|» и кавычку.
# Имя сессии: option name, если задан, иначе имя секции.
pb_sessions() {
	pb_cfg_dump | awk -F"$PB_TAB" '
		function flush() {
			if (!have || en == 0) return
			print (nm != "" ? nm : sec) OFS usr OFS pwd
		}
		BEGIN { OFS = sprintf("%c", 9) }
		$1 == "session" {
			if ($3 == "") { flush(); have = 1; sec = $2; nm = ""; usr = ""; pwd = ""; en = 1 }
			else if ($3 ~ /^username=/) usr = substr($3, 10)
			else if ($3 ~ /^password=/) pwd = substr($3, 10)
			else if ($3 ~ /^name=/) nm = substr($3, 6)
			else if ($3 ~ /^enabled=/) en = (substr($3, 9) ~ /^(0|no|false|off)$/) ? 0 : 1
			next
		}
		{ flush(); have = 0; sec = ""; nm = ""; en = 0 }
		END { flush() }
	' | pb_filter_sessions
}

pb_session_names() {
	pb_sessions | cut -f1 | grep -v '^$'
}

# Отбраковка имён сессий: защита от инъекций в uci/nft/dnsmasq и от затирания
# штатных секций /etc/config/network.
pb_filter_sessions() {
	local name user pass
	while IFS="$PB_TAB" read -r name user pass; do
		[ -n "$name" ] || continue
		if ! pb_valid_name "$name"; then
			pb_log "сессия '$name': недопустимое имя ([A-Za-z0-9_-], до $PB_NAME_MAX символов) — пропущена"
			continue
		fi
		if pb_reserved_name "$name"; then
			pb_log "сессия '$name': имя занято штатным интерфейсом — пропущена"
			continue
		fi
		# Имена pvmacN заняты macvlan-устройствами spoof-режима (карта S10):
		# секция сети с тем же именем перекрыла бы устройство, и сессия
		# молча поднялась бы не на том интерфейсе.
		case "$name" in
		"$PB_MACVLAN_PREFIX"*)
			pb_log "сессия '$name': имя занято macvlan-устройством (${PB_MACVLAN_PREFIX}N) — пропущена"
			continue
			;;
		esac
		printf '%s\t%s\t%s\n' "$name" "$user" "$pass"
	done
}

# pb_bindings → "<mac><TAB><сессия>" (MAC в нижнем регистре; привязки к невключённым
# сессиям и повторные привязки к одной сессии отброшены).
pb_bindings() {
	pb_cfg_dump | awk -F"$PB_TAB" '
		function flush() {
			if (!have) return
			print mac OFS sess
		}
		BEGIN { OFS = sprintf("%c", 9) }
		$1 == "binding" {
			if ($3 == "") { flush(); have = 1; mac = ""; sess = "" }
			else if ($3 ~ /^mac=/) mac = tolower(substr($3, 5))
			else if ($3 ~ /^session=/) sess = substr($3, 9)
			next
		}
		{ flush(); have = 0 }
		END { flush() }
	' | pb_filter_bindings
}

pb_filter_bindings() {
	local mac session used='' u
	while IFS="$PB_TAB" read -r mac session; do
		if ! pb_valid_mac "$mac"; then
			[ -n "$mac" ] && pb_log "binding: '$mac' — не MAC-адрес, пропущен"
			continue
		fi
		if ! pb_is_session "$session"; then
			pb_log "binding $mac: сессия '$session' не включена или не существует — пропущен"
			continue
		fi
		for u in $used; do
			if [ "$u" = "$session" ]; then
				pb_log "binding $mac: у сессии '$session' уже есть привязка (IP выдаётся одному устройству) — пропущен"
				mac=""
				break
			fi
		done
		[ -n "$mac" ] || continue
		used="$used $session"
		printf '%s\t%s\n' "$mac" "$session"
	done
}

pb_is_session() {		# $1 — имя: включённая сессия?
	pb_sessions | cut -f1 | grep -qxF -e "$1"
}

pb_binding_mac() {		# $1 — сессия → MAC клиента (пусто, если привязки нет)
	pb_bindings | awk -F"$PB_TAB" -v s="$1" '$2 == s { print $1; exit }'
}

# pb_binding_count <сессия> → сколько секций binding нацелено на сессию (СЫРОЙ
# конфиг, без отбраковки pb_filter_bindings). Нужен spoof-режиму: «ровно одна
# привязка» — жёсткое требование карты S10, а pb_bindings вторую привязку молча
# отбрасывает (для обычного режима это осознанное умолчание).
pb_binding_count() {
	pb_cfg_dump | awk -F"$PB_TAB" -v want="$1" '
		function flush() {
			if (!have) return
			eff = (nm != "") ? nm : sess
			if (eff == want) n++
		}
		BEGIN { n = 0 }
		$1 == "binding" {
			if ($3 == "") { flush(); have = 1; sess = ""; nm = "" }
			else if ($3 ~ /^session=/) sess = substr($3, 9)
			else if ($3 ~ /^name=/) nm = substr($3, 6)
			next
		}
		{ flush(); have = 0; sess = ""; nm = "" }
		END { flush(); print n + 0 }
	'
}

pb_session_index() {		# $1 — имя → номер среди включённых сессий (с 1)
	local i=0 line idx=''
	while IFS= read -r line; do
		i=$((i + 1))
		if [ "$line" = "$1" ]; then
			idx="$i"
			break
		fi
	done <<EOF
$(pb_session_names)
EOF
	[ -n "$idx" ] || return 1
	printf '%s\n' "$idx"
}

pb_session_by_index() {		# $1 — номер → имя сессии (обратное pb_session_index)
	pb_session_names | sed -n "${1}p"
}

# --- MAC клиента на WAN: macvlan-spoof (карта S10) --------------------------
# Режим включается на СЕССИЮ (option client_mac_mode '1', умолчание '0' —
# существующие конфигурации не меняются). План режима считает pb_spoof_plan,
# он же — единственный источник истины для генераторов: по нему раскладываются
# секции `config device` (macvlan) и `config interface` (proto pppoe на
# pvmacN), по нему же строится список MAC для сторожа релея (S9) и строки
# «Статус»/«Диагностика»/doctor.
#
# Состояния сессии в режиме:
#   ok       — привязка ровно одна и MAC пригоден: сессия идёт с MAC клиента;
#   waiting  — привязки нет: сессия НЕ поднимается, это штатное состояние
#              «ждёт привязки», а не ошибка (карта S10 п.3);
#   invalid  — привязка есть, но режим с ней невозможен: >1 привязки, MAC не
#              unicast/нулевой/широковещательный, MAC самого R2S или MAC уже
#              занят другой spoof-сессией. Сессия НЕ поднимается (валидация
#              отказывает), причина — в лог и в состояние;
#   off      — обычная сессия: macvlan нет, PPPoE на порту провайдера.
# Формат строки плана: "<сессия>\t<состояние>\t<MAC>\t<устройство>\t<причина>".

# pb_session_client_mac_mode <сессия> → 1|0 (семантика опций движка: явное
# 0/no/false/off — выключено, отсутствие опции — умолчание)
pb_session_client_mac_mode() {
	local v
	v="$(pb_session_option "$1" client_mac_mode)"
	case "$v" in
	'') printf '%s\n' "$PB_DEF_CLIENT_MAC_MODE" ;;
	0 | no | false | off) printf '0\n' ;;
	*) printf '1\n' ;;
	esac
}

# pb_spoof_reason_text <токен причины> → строка для лога и doctor
pb_spoof_reason_text() {
	case "$1" in
	nobinding) printf '%s\n' "привязки нет — сессия ждёт привязки" ;;
	multibinding) printf '%s\n' "у сессии больше одной привязки (режим 1:N не поддержан)" ;;
	badmac) printf '%s\n' "MAC привязки не разбирается" ;;
	zeromac) printf '%s\n' "MAC привязки нулевой (00:00:00:00:00:00)" ;;
	bcast) printf '%s\n' "MAC привязки широковещательный (ff:ff:ff:ff:ff:ff)" ;;
	notunicast) printf '%s\n' "MAC привязки не unicast (групповой адрес)" ;;
	selfmac) printf '%s\n' "MAC привязки совпадает с MAC самого устройства" ;;
	dupmac) printf '%s\n' "MAC привязки занят другой spoof-сессией" ;;
	*) printf '%s\n' "$1" ;;
	esac
}

# pb_spoof_dedup — план на stdin: MAC, попавший в две spoof-сессии, однозначно
# не «чей-то» — отказываем обеим (fail-closed), а не выбираем первую по файлу.
pb_spoof_dedup() {
	awk -F"$PB_TAB" '
		BEGIN { OFS = "	" }
		{ line[NR] = $0; st[NR] = $2; mac[NR] = $3; if ($2 == "ok") cnt[$3]++ }
		END {
			for (i = 1; i <= NR; i++) {
				split(line[i], f, "\t")
				if (f[2] == "ok" && cnt[f[3]] > 1) { f[2] = "invalid"; f[5] = "dupmac" }
				print f[1], f[2], f[3], f[4], f[5]
			}
		}'
}

# pb_spoof_plan — план spoof-режима по включённым сессиям (см. формат выше).
# Пустое поле печатается как «-»: awk-разбор (mawk/busybox) не обязан сохранять
# пустые поля между разделителями, а план читают и awk, и shell.
pb_spoof_plan() {
	local s mode idx nb mac dev state reason
	for s in $(pb_session_names); do
		mode="$(pb_session_client_mac_mode "$s")"
		idx="$(pb_session_index "$s")" || idx=''
		dev=''
		[ -n "$idx" ] && dev="$PB_MACVLAN_PREFIX$idx"
		if [ "$mode" != 1 ]; then
			printf '%s	%s	%s	%s	%s\n' "$s" off - - -
			continue
		fi
		nb="$(pb_binding_count "$s")"
		mac="$(pb_binding_mac "$s")"
		state=ok
		reason=''
		if [ "$nb" -eq 0 ]; then
			state=waiting; reason=nobinding; mac=''
		elif [ "$nb" -gt 1 ]; then
			state=invalid; reason=multibinding
		elif [ -z "$mac" ]; then
			state=invalid; reason=badmac
		elif pb_mac_zero "$mac"; then
			state=invalid; reason=zeromac
		elif [ "$mac" = ff:ff:ff:ff:ff:ff ]; then
			state=invalid; reason=bcast
		elif ! pb_mac_unicast "$mac"; then
			state=invalid; reason=notunicast
		elif pb_mac_is_self "$mac"; then
			state=invalid; reason=selfmac
		fi
		printf '%s	%s	%s	%s	%s\n' "$s" "$state" "${mac:--}" "${dev:--}" "${reason:--}"
	done | pb_spoof_dedup
}

# pb_spoof_state <сессия> → off|waiting|invalid|ok
pb_spoof_state() {
	pb_spoof_plan | awk -F"$PB_TAB" -v s="$1" '$1 == s { print $2; exit }'
}

# pb_spoof_macs — MAC spoof-сессий в состоянии ok (для сторожа релея, S9/S10)
pb_spoof_macs() {
	pb_spoof_plan | awk -F"$PB_TAB" '$2 == "ok" { print $3 }'
}

# pb_want_interfaces — сессии, которым положена секция proto pppoe (включённые
# вне spoof-режима + spoof-сессии с пригодной привязкой). «Ждёт привязки» и
# отказ валидации секции не получают: поднимать нечего.
pb_want_interfaces() {
	pb_spoof_plan | awk -F"$PB_TAB" '$2 == "ok" || $2 == "off" { print $1 }'
}

# pb_session_wanted <сессия> — 0, если сессия должна быть поднята
pb_session_wanted() {
	pb_want_interfaces | grep -qxF -e "$1"
}

# pb_spoof_file <сессия> — состояние режима (живёт в /tmp, как остальное)
pb_spoof_file() { printf '%s/spoof.%s\n' "$PB_STATE_DIR" "$1"; }

pb_spoof_state_clear() { rm -f "$(pb_spoof_file "$1")"; }

# pb_spoof_states_write — сохранить план (stdin) в $PB_STATE_DIR/spoof.<сессия>:
# его читают «Статус» и «Диагностика» через rpcd (один источник истины —
# движок, а не вторая копия валидации в ucode). Файлы сессий, которых больше
# нет в плане, снимаются.
pb_spoof_states_write() {
	local s state mac dev reason keep=''
	mkdir -p "$PB_STATE_DIR"
	while IFS="$PB_TAB" read -r s state mac dev reason; do
		[ -n "$s" ] || continue
		case "$state" in
		off)
			pb_spoof_state_clear "$s"
			continue
			;;
		esac
		# «-» — пустое поле плана: в состоянии пишем пустую строку
		case "$mac" in -) mac='' ;; esac
		case "$dev" in -) dev='' ;; esac
		case "$reason" in -) reason='' ;; esac
		pb_kv_write "$(pb_spoof_file "$s")" SPOOF_STATE "$state" SPOOF_MAC "$mac" \
			SPOOF_DEV "$dev" SPOOF_REASON "$reason"
		keep="$keep $s"
	done
	for s in $(pb_spoof_files); do
		case " $keep " in *" $s "*) ;; *) pb_spoof_state_clear "$s" ;; esac
	done
}

# pb_spoof_files — сессии, у которых есть файл состояния spoof-режима
pb_spoof_files() {
	local f
	for f in "$PB_STATE_DIR"/spoof.*; do
		[ -f "$f" ] || continue
		printf '%s\n' "${f##*/spoof.}"
	done
}

# pb_spoof_reset_plan — сессии, которым нужен перезапуск из-за macvlan (по
# одной в строке): у сессии уже есть секция сети, а устройство или MAC
# macvlan в ней разойдутся с планом (сменилась привязка, режим включили/
# выключили, состав сессий сдвинул номер pvmacN). MAC macvlan на живом
# ppp-линке не меняется: сессию надо опустить ДО перегенерации и поднять
# ПОСЛЕ (pb_reload_config).
pb_spoof_reset_plan() {
	local s state mac dev cur_dev cur_mac want_dev want_mac
	pb_spoof_plan | while IFS="$PB_TAB" read -r s state mac dev _reason; do
		case "$state" in
		ok) want_dev="$dev"; want_mac="$mac" ;;
		off) want_dev="${PB_WAN_DEV:-$PB_DEF_WAN_DEV}"; want_mac='' ;;
		*) want_dev=''; want_mac='' ;;
		esac
		cur_dev="$(pb_uci_get "network.$s.device")"
		[ -n "$cur_dev" ] || continue	# секции ещё нет — поднимать нечего
		if [ "$cur_dev" != "$want_dev" ]; then
			printf '%s\n' "$s"
			continue
		fi
		case "$cur_dev" in
		"$PB_MACVLAN_PREFIX"*)
			cur_mac="$(pb_uci_get "network.$cur_dev.macaddr")"
			[ "$cur_mac" = "$want_mac" ] || printf '%s\n' "$s"
			;;
		esac
	done
}

# pb_spoof_status_line <сессия> → строка для status/doctor
# (пусто — сессия не в spoof-режиме)
pb_spoof_status_line() {
	local s="$1" state line mac dev reason t
	state="$(pb_spoof_state "$s")"
	case "$state" in
	'' | off) return 0 ;;
	esac
	line="$(pb_spoof_plan | awk -F"$PB_TAB" -v x="$s" '$1 == x { print; exit }')"
	mac="$(printf '%s' "$line" | cut -f3)"
	dev="$(printf '%s' "$line" | cut -f4)"
	reason="$(printf '%s' "$line" | cut -f5)"
	case "$state" in
	ok) printf 'WAN-MAC %s (macvlan %s)\n' "$mac" "$dev" ;;
	waiting) printf '%s: client_mac_mode=1 — ждёт привязки (сессия не поднимается)\n' "$s" ;;
	invalid)
		t="$(pb_spoof_reason_text "$reason")"
		printf '%s: client_mac_mode=1, отказ валидации (%s) — сессия не поднимается\n' "$s" "$t"
		;;
	esac
}

# --- значения настроек ------------------------------------------------------
pb_setting() {			# $1 — ключ, $2 — значение по умолчанию
	local v
	v="$(pb_cfg_dump | awk -F"$PB_TAB" -v k="$1" '
		$1 == "settings" && $3 ~ ("^" k "=") { sub("^" k "=", "", $3); print $3; exit }')"
	if [ -n "$v" ]; then printf '%s\n' "$v"; else printf '%s\n' "$2"; fi
}

# pb_setting_list <ключ> — все значения list/option из секции settings, по
# строке на запись (порядок файла). Нужен для settings.inbound_port (карта S12):
# `list` в UCI может повторяться, а pb_setting берёт только первое значение.
# Строки печатаются как есть: запись с пробелом внутри ('22 23') — одна строка
# и для валидатора, иначе опечатка молча превратилась бы в два порта.
pb_setting_list() {
	pb_cfg_dump | awk -F"$PB_TAB" -v k="$1" '
		$1 == "settings" && $3 ~ ("^" k "=") { sub("^" k "=", "", $3); print $3 }'
}

# --- входящий форвардинг WAN→LAN: политика привязки (карты S12, S15) --------
# Политика живёт в секции binding: option inbound_mode (all|none|ports, нет
# опции = all) + list inbound_port (только для ports). Старая схема S12
# (settings.inbound_mode/inbound_port) читается как УСТАРЕВШЕЕ умолчание для
# привязок без своей опции — конфиг, правленный до S15, продолжает работать без
# правки, а миграция сводится к появлению опции у привязки. Список настроек
# читается pb_setting_list: `list` в UCI может повторяться, а pb_setting берёт
# только первое значение. Записи печатаются как есть: строка с пробелом внутри
# ('22 23') — одна запись и для валидатора, иначе опечатка молча стала бы двумя
# портами.

# pb_binding_policies — политика входящих КАЖДОЙ действующей привязки, одной
# проходкой по конфигу: «<mac>|<сессия>|<режим>|<порты>|<причина>». Разделитель —
# «|», а не TAB: пустые поля между TAB read схлопывает (TAB — IFS-пробел), и
# причина отказа уехала бы в поле портов. Причина последняя и берётся как
# остаток строки, поэтому «|» внутри текста причины (all|none|ports) безопасен.
# Причина пуста — политика валидна. Порты — только для режима 'ports', через
# пробел, нормализованы (пробелы по краям срезаны, ведущие нули убраны, повторы
# отброшены). Режим: опция привязки → устаревшая settings.inbound_mode →
# умолчание (all). Действующая привязка — та же, что у pb_bindings (MAC-формат,
# включённая сессия, одна привязка на сессию): список пар передаётся в разбор,
# чтобы «что обслуживается» считалось в одном месте.
# Одна awk-проходка вместо десятка вызовов: генерация правил идёт на каждом
# ifup/ifupdate, и подпроцесс на каждую опцию каждой привязки был бы заметен на
# R2S (busybox-fork дорог).
pb_binding_policies() {
	local pairs lm lp
	pairs="$(pb_bindings | tr '	' '|' | tr '\n' ' ')"
	lm="$(pb_setting inbound_mode '')"
	lp="$(pb_setting_list inbound_port | tr '\n' '	')"
	pb_cfg_dump | awk -F"$PB_TAB" -v pairs="$pairs" -v lm="$lm" -v lp="$lp" -v def="$PB_DEF_INBOUND_MODE" '
		function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
		function zeros(s) {
			while (length(s) > 1 && substr(s, 1, 1) == "0") s = substr(s, 2)
			return s
		}
		function norm_port(p,   x) {
			p = trim(p)
			if (p ~ /^[0-9]+-[0-9]+$/) {
				split(p, x, "-")
				return zeros(x[1]) "-" zeros(x[2])
			}
			if (p ~ /^[0-9]+$/) return zeros(p)
			return p
		}
		function bad_port(p,   x, a, b, n) {
			p = trim(p)
			if (p ~ /^[0-9]+$/) {
				n = p + 0
				return (n < 1 || n > 65535)
			}
			if (p ~ /^[0-9]+-[0-9]+$/) {
				split(p, x, "-")
				a = x[1] + 0; b = x[2] + 0
				return (a < 1 || b > 65535 || a > b)
			}
			return 1
		}
		function flush(   mode, plist, arr, i, np, bad, n) {
			if (!have) return
			if (seen[sess]) return
			if (index(" " pairs " ", " " mac "|" sess " ") == 0) return
			seen[sess] = 1
			if (emode != "") mode = emode
			else if (lm != "") mode = lm
			else mode = def
			printf "%s|%s|%s", mac, sess, mode
			if (mode == "ports") {
				# свои порты важнее устаревшей настройки целиком
				if (emode != "") n = split(eports, arr, "	")
				else n = split(lp, arr, "	")
				np = ""
				bad = ""
				for (i = 1; i <= n; i++) {
					if (!length(trim(arr[i]))) continue
					if (bad_port(arr[i])) {
						if (bad == "") bad = trim(arr[i])
						continue
					}
					if (index(" " np " ", " " norm_port(arr[i]) " ")) continue
					np = (np == "") ? norm_port(arr[i]) : np " " norm_port(arr[i])
				}
			}
			printf "|%s|", (mode == "ports") ? np : ""
			if (mode != "all" && mode != "none" && mode != "ports") {
				if (emode != "")
					printf "inbound_mode %c%s%c некорректен (all|none|ports) — привязка %s (сессия %s)", q, mode, q, mac, sess
				else
					printf "settings.inbound_mode %c%s%c некорректен (all|none|ports) — задайте inbound_mode у привязки %s", q, mode, q, mac
			}
			else if (mode == "ports" && bad != "") {
				if (emode != "")
					printf "inbound_port %c%s%c некорректен (порт 1..65535 или диапазон A-B) — привязка %s (сессия %s)", q, bad, q, mac, sess
				else
					printf "settings.inbound_port %c%s%c некорректен (порт 1..65535 или диапазон A-B) — задайте список у привязки %s", q, bad, q, mac
			}
			printf "\n"
		}
		BEGIN { q = sprintf("%c", 39) }
		$1 == "binding" {
			if ($3 == "") {
				flush()
				have = 1; mac = ""; sess = ""; emode = ""; eports = ""
			}
			else if ($3 ~ /^mac=/) mac = tolower(substr($3, 5))
			else if ($3 ~ /^session=/) sess = substr($3, 9)
			else if ($3 ~ /^inbound_mode=/) { if (emode == "") emode = substr($3, 14) }
			else if ($3 ~ /^inbound_port=/) eports = (eports == "") ? substr($3, 14) : eports "	" substr($3, 14)
			next
		}
		{ flush(); have = 0; mac = ""; sess = ""; emode = ""; eports = "" }
		END { flush() }
	'
}

# pb_binding_policy_field <mac> <сессия> <3|4|5> — поле политики привязки
# (3 — режим, 4 — порты, 5 — причина отказа). Пусто — привязка не действует
# (нет в pb_bindings).
pb_binding_policy_field() {
	pb_binding_policies | awk -F'|' -v m="$1" -v s="$2" -v f="$3" '
		$1 == m && $2 == s {
			if (f < 5) { print $f; exit }
			# причина (поле 5) сама содержит «|» (all|none|ports) — склеиваем
			# остаток строки обратно
			out = $f
			for (i = f + 1; i <= NF; i++) out = out "|" $i
			print out
			exit
		}'
}

# pb_binding_inbound_mode <mac> <сессия> — действующий режим привязки (сырое
# значение: валидность проверяет pb_binding_inbound_error). Не действующая
# привязка — пустой вывод.
pb_binding_inbound_mode() {
	pb_binding_policy_field "$1" "$2" 3
}

# pb_binding_inbound_ports <mac> <сессия> — нормализованный список портов
# привязки, по строке на запись (режим all/none — пусто).
pb_binding_inbound_ports() {
	pb_binding_policy_field "$1" "$2" 4 | tr ' ' '\n' | sed '/^$/d'
}

# pb_binding_inbound_error <mac> <сессия> — причина отказа политики привязки
# (пустой вывод = политика валидна). Отказ — это не «взять умолчание»: движок
# не трогает правила этой привязки, чтобы опечатка не меняла политику входящих
# молча. Причина печатается одной строкой и попадает в лог, doctor и status.
pb_binding_inbound_error() {
	pb_binding_policy_field "$1" "$2" 5
}

# pb_inbound_legacy_note — строка-предупреждение, если в settings осталась
# настройка входящих старой схемы S12; пусто, если её нет.
pb_inbound_legacy_note() {
	local m
	m="$(pb_setting inbound_mode '')"
	if [ -z "$m" ] && [ -z "$(pb_setting_list inbound_port)" ]; then
		return 0
	fi
	printf "settings.inbound_mode '%s' устарел (карта S15): режим задаётся у привязки; старая настройка действует только на привязки без своей опции\n" \
		"${m:-all}"
}

# pb_inbound_sections [снимок uci show firewall] — имена per-binding правил
# движка (inb_<N>_<K>) в /etc/config/firewall. Снимок передаётся, когда
# вызывающий уже прочитал firewall (генерация — один вызов uci на всю работу).
pb_inbound_sections() {
	local dump
	dump="${1:-$(pb_run_uci -q show firewall 2>/dev/null)}"
	printf '%s\n' "$dump" | awk -F. '
		NF == 2 && $1 == "firewall" {
			sub(/=.*/, "", $2)
			if ($2 ~ /^inb_[0-9]+_[0-9]+$/) print $2
		}'
}

# pb_inbound_legacy_sections [снимок] — правила старой схемы S12 (inbound_1..N).
pb_inbound_legacy_sections() {
	local dump
	dump="${1:-$(pb_run_uci -q show firewall 2>/dev/null)}"
	printf '%s\n' "$dump" | awk -F. -v p="$PB_INBOUND_LEGACY_PREFIX" '
		NF == 2 && $1 == "firewall" {
			sub(/=.*/, "", $2)
			if ($2 ~ ("^" p "[0-9]+$")) print $2
		}'
}

# pb_inbound_rule_lines <номер сессии> — фактические правила этой сессии:
# «<секция>: dest_ip <ip>, порт <p|все порты>, proto <…>».
pb_inbound_rule_lines() {
	local idx="$1" sec ip port proto
	for sec in $(pb_inbound_sections); do
		case "$sec" in
		"$PB_INBOUND_RULE_PREFIX$idx"_*) ;;
		*) continue ;;
		esac
		ip="$(pb_uci_get "firewall.$sec.dest_ip")"
		port="$(pb_uci_get "firewall.$sec.dest_port")"
		proto="$(pb_uci_get "firewall.$sec.proto")"
		if [ -n "$port" ]; then port="порт $port"; else port='все порты'; fi
		printf '%s: dest_ip %s, %s, proto %s\n' "$sec" "${ip:-—}" "$port" \
			"${proto:-tcp+udp (по умолчанию fw4)}"
	done
}

# pb_inbound_status_lines — строки о входящем форвардинге для status и doctor:
# по строке на привязку (режим и порты из её настройки), плюс предупреждение об
# устаревшей настройке settings и явная строка, если привязок нет вовсе.
pb_inbound_status_lines() {
	local mac sess mode ports err note have=0
	note="$(pb_inbound_legacy_note)"
	if [ -n "$note" ]; then printf '%s\n' "$note"; fi
	while IFS='|' read -r mac sess mode ports err; do
		[ -n "$sess" ] || continue
		have=1
		if [ -n "$err" ]; then
			printf "%s (%s): ОШИБКА: %s — правила привязки не перезаписываются (исправьте настройку)\n" \
				"$sess" "$mac" "$err"
			continue
		fi
		case "$mode" in
		all)
			printf "%s (%s): режим 'all' — транзит WAN→LAN разрешён целиком (все порты и протоколы)\n" \
				"$sess" "$mac"
			;;
		none)
			printf "%s (%s): режим 'none' — входящие запрещены, проходят только ответы на исходящие\n" \
				"$sess" "$mac"
			;;
		ports)
			if [ -z "$ports" ]; then
				printf "%s (%s): режим 'ports' — список inbound_port пуст: входящие запрещены (как 'none')\n" \
					"$sess" "$mac"
			else
				printf "%s (%s): режим 'ports' — разрешены порты: %s\n" "$sess" "$mac" "$ports"
			fi
			;;
		esac
	done <<EOF
$(pb_binding_policies)
EOF
	[ "$have" = 1 ] || printf 'привязок нет — входящие к клиентам не проходят (правил нет)\n'
}

# pb_inbound_doctor_block — раздел «входящие WAN→LAN» для doctor: политика
# каждой привязки и ФАКТИЧЕСКИЕ правила движка в /etc/config/firewall.
pb_inbound_doctor_block() {
	local mac sess mode ports err idx n
	pb_inbound_status_lines
	printf 'правил движка в firewall: %s (устаревших inbound_N: %s)\n' \
		"$(pb_inbound_sections | awk 'END { print NR }')" \
		"$(pb_inbound_legacy_sections | awk 'END { print NR }')"
	while IFS='|' read -r mac sess mode ports err; do
		[ -n "$sess" ] || continue
		idx="$(pb_session_index "$sess" 2>/dev/null)" || idx=''
		if [ -z "$idx" ]; then
			printf '%s (%s): нет среди включённых сессий — правил нет\n' "$sess" "$mac"
			continue
		fi
		n="$(pb_inbound_rule_lines "$idx" | awk 'END { print NR }')"
		if [ "$n" = 0 ]; then
			printf '%s (%s): правил нет — сессия не поднята (правило ставится при ifup)\n' \
				"$sess" "$mac"
		else
			printf '%s (%s): правила (%s):\n' "$sess" "$mac" "$n"
			pb_inbound_rule_lines "$idx" | sed 's/^/  /'
		fi
	done <<EOF
$(pb_binding_policies)
EOF
}

# pb_uint_setting <ключ> <по умолчанию> <мин> <макс> — целое из настроек; вне
# диапазона или не число — значение по умолчанию (с сообщением в syslog).
# Диапазоны нужны как защита от опечатки: holdoff 60000 заблокировал бы сессии
# на сутки, а lcp_echo_interval 0 выключил бы контроль живости канала.
pb_uint_setting() {
	local v
	v="$(pb_setting "$1" "$2")"
	if pb_valid_uint "$v" "$3" "$4"; then
		printf '%s\n' "$v"
	else
		pb_log "$1 '$v' вне $3..$4 — беру $2"
		printf '%s\n' "$2"
	fi
}

# pb_session_option <имя сессии> <ключ> → значение опции её секции session
# (пусто, если опции нет или секция другого типа). Имя секции может не совпадать
# с именем сессии (`option name`), поэтому ищем по эффективному имени.
pb_session_option() {
	pb_cfg_dump | awk -F"$PB_TAB" -v want="$1" -v key="$2" '
		function flush() {
			if (done) return
			eff = (nm != "") ? nm : sec
			if (eff == want) { print val; done = 1 }
		}
		$1 == "session" {
			if ($3 == "") { flush(); sec = $2; nm = ""; val = "" }
			else if ($3 ~ /^name=/) nm = substr($3, 6)
			else if (index($3, key "=") == 1) val = substr($3, length(key) + 2)
			next
		}
		{ flush(); sec = ""; nm = ""; val = "" }
		END { flush() }
	'
}

# pb_session_addr_mode <сессия> → net24|net30|strict32. Приоритет:
# session.addr_mode → settings.addr_mode → умолчание.
# Требует вызванного pb_load_settings (PB_ADDR_MODE).
pb_session_addr_mode() {
	local v
	v="$(pb_session_option "$1" addr_mode)"
	case "$v" in
	'') printf '%s\n' "${PB_ADDR_MODE:-$PB_DEF_ADDR_MODE}" ;;
	net24 | net30 | strict32) printf '%s\n' "$v" ;;
	*)
		pb_log "сессия $1: addr_mode '$v' некорректен (net24|net30|strict32) — беру ${PB_ADDR_MODE:-$PB_DEF_ADDR_MODE}"
		printf '%s\n' "${PB_ADDR_MODE:-$PB_DEF_ADDR_MODE}"
		;;
	esac
}

pb_load_settings() {
	local v
	v="$(pb_setting wan_device "$PB_DEF_WAN_DEV")"
	if pb_valid_dev "$v"; then PB_WAN_DEV="$v"; else
		pb_log "wan_device '$v' некорректен — беру $PB_DEF_WAN_DEV"; PB_WAN_DEV="$PB_DEF_WAN_DEV"
	fi
	v="$(pb_setting lan_device "$PB_DEF_LAN_DEV")"
	if pb_valid_dev "$v"; then PB_LAN_DEV="$v"; else
		pb_log "lan_device '$v' некорректен — беру $PB_DEF_LAN_DEV"; PB_LAN_DEV="$PB_DEF_LAN_DEV"
	fi
	v="$(pb_setting mtu "$PB_DEF_MTU")"
	case "$v" in
	''|*[!0-9]*) PB_MTU="$PB_DEF_MTU" ;;
	*)
		if [ "$v" -ge 576 ] && [ "$v" -le 1500 ]; then PB_MTU="$v"; else
			pb_log "mtu '$v' вне 576..1500 — беру $PB_DEF_MTU"; PB_MTU="$PB_DEF_MTU"
		fi
		;;
	esac
	v="$(pb_setting dhcp_lease "$PB_DEF_LEASE")"
	case "$v" in
	''|*[!0-9smhdw]*) pb_log "dhcp_lease '$v' некорректен — беру $PB_DEF_LEASE"; PB_LEASE="$PB_DEF_LEASE" ;;
	*) PB_LEASE="$v" ;;
	esac
	v="$(pb_setting proxy_arp "$PB_DEF_PROXY_ARP")"
	case "$v" in
	0|no|false|off) PB_PROXY_ARP=0 ;;
	*) PB_PROXY_ARP=1 ;;
	esac
	# Режим адресации клиента (карта S13: по умолчанию /30 — клиент не ARP-ит
	# соседей провайдерской сети; net24 оставлен для совместимости, strict32
	# понимают не все, см. docs/pppoe-engine.md §5.1)
	v="$(pb_setting addr_mode "$PB_DEF_ADDR_MODE")"
	case "$v" in
	net24 | net30 | strict32) PB_ADDR_MODE="$v" ;;
	*)
		pb_log "addr_mode '$v' некорректен (net24|net30|strict32) — беру $PB_DEF_ADDR_MODE"
		PB_ADDR_MODE="$PB_DEF_ADDR_MODE"
		;;
	esac
	# Переподключение: паузы перед повтором (защита от бана BRAS)
	PB_REDIAL_HOLDOFF="$(pb_uint_setting redial_holdoff "$PB_DEF_REDIAL_HOLDOFF" 1 3600)"
	PB_REDIAL_MAX_HOLDOFF="$(pb_uint_setting redial_max_holdoff "$PB_DEF_REDIAL_MAX_HOLDOFF" 1 86400)"
	PB_REDIAL_AUTH_HOLDOFF="$(pb_uint_setting redial_auth_holdoff "$PB_DEF_REDIAL_AUTH_HOLDOFF" 1 86400)"
	PB_REDIAL_STAGGER="$(pb_uint_setting redial_stagger "$PB_DEF_REDIAL_STAGGER" 0 60)"
	# Карта S18: короткая пауза при подозрении на залипшую сессию BRAS и окно,
	# в котором разрыв считается свежим (docs/pppoe-engine.md §16)
	PB_REDIAL_STALE_HOLDOFF="$(pb_uint_setting redial_stale_holdoff "$PB_DEF_REDIAL_STALE_HOLDOFF" 1 86400)"
	PB_REDIAL_STALE_WINDOW="$(pb_uint_setting redial_stale_window "$PB_DEF_REDIAL_STALE_WINDOW" 1 3600)"
	if [ "$PB_REDIAL_MAX_HOLDOFF" -lt "$PB_REDIAL_HOLDOFF" ]; then
		pb_log "redial_max_holdoff $PB_REDIAL_MAX_HOLDOFF < redial_holdoff $PB_REDIAL_HOLDOFF — беру $PB_REDIAL_HOLDOFF"
		PB_REDIAL_MAX_HOLDOFF="$PB_REDIAL_HOLDOFF"
	fi
	# LCP-эхо (pppd lcp-echo-interval/lcp-echo-failure через option keepalive,
	# порядок в keepalive — «порог интервал», см. ppp.sh и LuCI-форму S3)
	PB_LCP_ECHO_INTERVAL="$(pb_uint_setting lcp_echo_interval "$PB_DEF_LCP_ECHO_INTERVAL" 1 3600)"
	PB_LCP_ECHO_FAILURE="$(pb_uint_setting lcp_echo_failure "$PB_DEF_LCP_ECHO_FAILURE" 1 100)"
}

# --- работа с uci -----------------------------------------------------------
pb_uci_get() { pb_run_uci -q get "$1" 2>/dev/null; }

# Установить значение; печатает 1, если что-то реально изменилось (иначе 0).
pb_uci_set_diff() {		# $1 = sec.opt, $2 = значение
	[ "$(pb_uci_get "$1")" = "$2" ] && { echo 0; return 0; }
	pb_run_uci set "$1=$2" || return 1
	echo 1
}

# --- расчёт /24 -------------------------------------------------------------
# Модель half-bridge: клиент получает IP сессии, его подсеть — <IP>/24,
# шлюз — первый адрес подсети. pb_net24 → "сеть шлюз маска".
# Особый случай: провайдер выдал клиенту первый адрес /24 (X.Y.Z.1) — тогда
# адрес устройства совпал бы с адресом клиента (ARP-конфликт: клиент не отвечает
# сам себе, сессия мертва молча). Шлюзом берём последний адрес — X.Y.Z.254
# (Ф6 ревью t_f110959e); он не может совпасть с адресом клиента.
pb_net24() {
	local a b c d oifs x gw
	oifs="$IFS"
	IFS=.
# shellcheck disable=SC2046,SC2086  # намеренный split по IFS=.: разбор октетов адреса
	set -- $1
	IFS="$oifs"
	[ $# -eq 4 ] || return 1
	a="$1"; b="$2"; c="$3"; d="$4"
	case "$a$b$c$d" in ''|*[!0-9]*) return 1 ;; esac
	for x in "$a" "$b" "$c" "$d"; do
		[ "$x" -le 255 ] || return 1
	done
	[ "$d" -ge 1 ] || return 1
	# …​.255 — широковещательный адрес /24: клиент с ним работать не сможет
	# (как и с адресом сети …​.0, отбракованным строкой выше). Провайдер такой
	# адрес не выдаёт, но если выдал — сессия не поднимается с внятным логом у
	# вызывающего, а не «клиент получает broadcast» молча (заметка ре-ревью
	# t_b6ce6e7a).
	[ "$d" -le 254 ] || return 1
	gw="$a.$b.$c.1"
	[ "$d" = 1 ] && gw="$a.$b.$c.254"
	printf '%s.%s.%s.0 %s 255.255.255.0\n' "$a" "$b" "$c" "$gw"
}

# --- расчёт /30 (режим net30, карта S13) ------------------------------------
# /30-блок — четыре адреса: сеть (…​.0), два рабочих (…​.1, …​.2) и
# широковещательный (…​.3). Клиент занимает свой IP сессии (он обязан быть одним
# из двух рабочих), устройство — ВТОРОЙ рабочий адрес того же блока: он и шлюз
# клиента, и адрес устройства на br-lan. Клиент и шлюз оказываются соседями
# внутри /30, поэтому клиент ARP-ит только шлюз, а соседи по провайдерской /24
# для него за шлюзом (дефект net24 не воспроизводится).
# pb_net30 → "сеть шлюз маска"; пусто, если IP в /30 не раскладывается: …​.0 по
# модулю 4 — адрес сети, …​.3 — широковещательный адрес блока, такой адрес
# клиенту с маской /30 не выдать (вызывающий откатывается на net24).
pb_net30() {
	local a b c d oifs x last base dev
	oifs="$IFS"
	IFS=.
# shellcheck disable=SC2046,SC2086  # намеренный split по IFS=.: разбор октетов адреса
	set -- $1
	IFS="$oifs"
	[ $# -eq 4 ] || return 1
	a="$1"; b="$2"; c="$3"; d="$4"
	case "$a$b$c$d" in ''|*[!0-9]*) return 1 ;; esac
	for x in "$a" "$b" "$c" "$d"; do
		[ "$x" -le 255 ] || return 1
	done
	last=$((d % 4))
	case "$last" in
	1 | 2) ;;
	*) return 1 ;;		# адрес сети / широковещательный адрес своего /30
	esac
	base=$((d - last))
	dev=$((base + 1))
	[ "$last" = 1 ] && dev=$((base + 2))
	printf '%s.%s.%s.%s %s.%s.%s.%s 255.255.255.252\n' \
		"$a" "$b" "$c" "$base" "$a" "$b" "$c" "$dev"
}

# pb_addr_plan <ip> <режим> → "<сеть> <шлюз> <маска> <префикс> <эффективный режим>".
# Единая точка расчёта адресации: ею пользуются и подъём сессии (адрес на
# br-lan), и генератор dnsmasq (сеть/маска/шлюз выдачи), поэтому выдача клиенту
# не может разойтись с адресом устройства.
#  * net30 и IP не раскладывается в /30 → откат на net24 (эффективный режим в
#    пятом поле net24): клиент остаётся на связи, дефект соседей возвращается
#    только для такого адреса;
#  * strict32 → сеть/шлюз/маска считаются как net24 (устройство занимает
#    <IP/24>.1), маску /32 и маршрут клиенту несёт dnsmasq;
#  * неизвестный режим — как net24.
pb_addr_plan() {
	local mode="${2:-net24}" net
	case "$mode" in
	net30)
		if net="$(pb_net30 "$1")" && [ -n "$net" ]; then
			printf '%s 30 net30\n' "$net"
			return 0
		fi
		net="$(pb_net24 "$1")" || return 1
		printf '%s 24 net24\n' "$net"
		;;
	strict32)
		net="$(pb_net24 "$1")" || return 1
		printf '%s 24 strict32\n' "$net"
		;;
	*)
		net="$(pb_net24 "$1")" || return 1
		printf '%s 24 net24\n' "$net"
		;;
	esac
}

# --- параметры поднятой сессии (netifd) -------------------------------------
# $1 — имя сессии → "IP|dns1,dns2" (пусто, если IPv4 ещё нет).
# DNS провайдера уходят клиентам как dhcp-option 6, поэтому пропускаем только
# корректные IPv4, остальное отбрасываем с логом (Ф9 ревью t_f110959e).
pb_session_net() {
	local st ip dns raw out='' v
	st="$(pb_run_ubus call network.interface."$1" status 2>/dev/null)" || return 1
	[ -n "$st" ] || return 1
	ip="$(printf '%s' "$st" | pb_jsonfilter -e '@["ipv4-address"][0]["address"]' 2>/dev/null | head -n1)"
	[ -n "$ip" ] || return 1
	raw="$(printf '%s' "$st" | pb_jsonfilter -e '@["dns-server"][*]' 2>/dev/null | tr '\n' ' ')"
# shellcheck disable=SC2086  # намеренный split: список DNS-адресов через пробел
	for v in $raw; do
		if pb_valid_ip "$v"; then
			if [ -z "$out" ]; then out="$v"; else out="$out,$v"; fi
		else
			pb_log "сессия $1: DNS '$v' от netifd — не IPv4-адрес, отброшен"
		fi
	done
	dns="$out"
	printf '%s|%s\n' "$ip" "$dns"
}

# --- состояние сессий (/tmp, живёт до перезагрузки) -------------------------
pb_state_file() { printf '%s/session.%s\n' "$PB_STATE_DIR" "$1"; }

pb_kv_get() {			# $1 — файл, $2 — ключ → значение (без source!)
	[ -f "$1" ] || return 1
	awk -v k="$2" -F= '$1 == k { sub("^" k "=", ""); print; exit }' "$1"
}

pb_state_write() {		# $1 — сессия, далее пары KEY VALUE
	local s="$1"
	shift
	mkdir -p "$PB_STATE_DIR"
	pb_kv_write "$(pb_state_file "$s")" "$@"
}

# Запись пар KEY=VALUE в файл атомарно: уникальный для процесса временный файл
# (f.tmp.$$), затем mv. Иначе reload и hotplug-событие могут транкать один и тот
# же "$f.tmp" и файл останется побитым/пустым (Ф7 ревью t_f110959e).
pb_kv_write() {			# $1 — файл, далее пары KEY VALUE
	local f="$1" tmp k v
	shift
	mkdir -p "$(dirname "$f")"
	tmp="$f.tmp.$$"
	: >"$tmp"
	while [ $# -ge 2 ]; do
		k="$1"; v="$2"; shift 2
		printf '%s=%s\n' "$k" "$v" >>"$tmp"
	done
	mv "$tmp" "$f"
}

pb_state_read() {		# $1 — сессия; выставляет PB_ST_* (или обнуляет их)
	local f
	# Сброс ПЕРЕД проверкой файла: PB_ST_* — результат функции, и при
	# отсутствии state-файла в них не должно оставаться значений ПРОШЛОГО
	# успешного чтения. Иначе шаг 0 pb_session_up («снятие остатков») в цикле
	# pb_apply_all снимал бы правило и маршрут ЧУЖОЙ живой сессии по адресу из
	# прошлого чтения (R1 ре-ревью t_b6ce6e7a; проверка — T21). Единственная
	# точка инварианта: «PB_ST_* пусты ⟺ состояния у сессии нет».
	# PB_ST_DNS сюда не входит: как переменную его никто не читает (DNS идёт
	# из состояния прямо в pb_state_list → генераторы). PB_ST_NET в shell тоже
	# не читается (сеть считается pb_addr_plan из IP и режима), но в файле
	# состояния остаётся: её отдаёт вкладке «Статус» rpcd-плагин (network).
	PB_ST_IP=''
	PB_ST_GW=''
	PB_ST_PLEN=''
	PB_ST_DEV=''
	PB_ST_MAC=''
	PB_ST_TABLE=''
	PB_ST_PREF=''
	f="$(pb_state_file "$1")"
	[ -f "$f" ] || return 1
	PB_ST_IP="$(pb_kv_get "$f" PB_ST_IP)"
	PB_ST_GW="$(pb_kv_get "$f" PB_ST_GW)"
	PB_ST_PLEN="$(pb_kv_get "$f" PB_ST_PLEN)"
	PB_ST_DEV="$(pb_kv_get "$f" PB_ST_DEV)"
	PB_ST_MAC="$(pb_kv_get "$f" PB_ST_MAC)"
	PB_ST_TABLE="$(pb_kv_get "$f" PB_ST_TABLE)"
	PB_ST_PREF="$(pb_kv_get "$f" PB_ST_PREF)"
	return 0
}

pb_state_clear() { rm -f "$(pb_state_file "$1")"; }

# Состояния всех сессий: "сессия|ip|шлюз|устройство|dns" (по одной строке).
pb_state_list() {
	local f s
	for f in "$PB_STATE_DIR"/session.*; do
		[ -f "$f" ] || continue
		s="${f##*/session.}"
		printf '%s|%s|%s|%s|%s\n' "$s" \
			"$(pb_kv_get "$f" PB_ST_IP)" "$(pb_kv_get "$f" PB_ST_GW)" \
			"$(pb_kv_get "$f" PB_ST_DEV)" "$(pb_kv_get "$f" PB_ST_DNS)"
	done
}

# --- деградация и отказ адресации (карта S13) -------------------------------
# Файл addr.<сессия> — почему сессия обслужена не тем режимом, что задан в
# конфиге (net30 → /24 для адреса, не раскладывающегося в /30), или не
# обслужена вовсе (адрес конфликтует с другой живой сессией). Пишет движок,
# читают «Статус» и «Диагностика» — как spoof.<сессия> карты S10.
pb_addr_file() { printf '%s/addr.%s\n' "$PB_STATE_DIR" "$1"; }

pb_addr_state_clear() { rm -f "$(pb_addr_file "$1")"; }

pb_addr_state_write() {		# $1 — сессия, $2 — состояние, $3 — причина
	mkdir -p "$PB_STATE_DIR"
	pb_kv_write "$(pb_addr_file "$1")" ADDR_STATE "$2" ADDR_REASON "$3"
}

pb_addr_state_get() {		# $1 — сессия, $2 — ключ → значение
	pb_kv_get "$(pb_addr_file "$1")" "$2"
}

# pb_addr_conflict <сессия> <ip> <шлюз> → текст конфликта (пусто — конфликта нет).
# Сверяет планируемый адрес устройства и адрес клиента с состоянием ДРУГИХ живых
# сессий: адрес шлюза не должен совпасть ни с чьим адресом клиента, а адрес
# клиента — ни с чьим адресом шлюза. Иначе на один адрес в сегменте отвечали бы
# двое (ARP-конфликт) и сессия была бы мертва молча. Этой же проверкой ловится
# случай двух сессий в ОДНОМ /30-блоке: клиент …​.25 и клиент …​.26 → шлюз первой
# (…​.26) совпадает с адресом клиента второй.
pb_addr_conflict() {
	local s="$1" ip="$2" gw="$3" other oip ogw _rest out=''
	pb_state_list >"$PB_STATE_DIR/.states.$$"
	while IFS='|' read -r other oip ogw _rest; do
		[ -n "$other" ] || continue
		[ "$other" = "$s" ] && continue
		if [ "$oip" = "$gw" ]; then
			out="адрес шлюза $gw занят клиентом сессии $other"
			break
		fi
		if [ -n "$ogw" ] && [ "$ogw" = "$ip" ]; then
			out="адрес клиента $ip занят шлюзом сессии $other"
			break
		fi
	done <"$PB_STATE_DIR/.states.$$"
	rm -f "$PB_STATE_DIR/.states.$$"
	printf '%s\n' "$out"
}

# pb_addr_status_line <сессия> — строка для status/doctor (пусто — всё штатно):
# откат на /24 вместо /30 или отказ адресации с причиной.
pb_addr_status_line() {
	local s="$1" st reason
	st="$(pb_addr_state_get "$s" ADDR_STATE)"
	[ -n "$st" ] || return 0
	reason="$(pb_addr_state_get "$s" ADDR_REASON)"
	case "$st" in
	fallback) printf '%s: %s — сессия обслужена в режиме net24\n' "$s" "$reason" ;;
	conflict) printf '%s: %s — адрес не выдан (устраните конфликт и сделайте reload)\n' "$s" "$reason" ;;
	*) printf '%s: %s\n' "$s" "$reason" ;;
	esac
}

# --- генерация /etc/config/network: секции proto pppoe ----------------------
# Раскладка идёт по плану spoof-режима (pb_spoof_plan): обычная сессия получает
# proto pppoe на порту провайдера, spoof-сессия — на macvlan-устройстве pvmacN
# (`config device` type macvlan с MAC клиента), «ждёт привязки» и отказ
# валидации секций не получают вовсе (карта S10).
pb_gen_network() {
	local changed=0 sec s u p type plan planfile macvlan_file want_if dev state reason
	mkdir -p "$PB_STATE_DIR"
	pb_load_settings
	planfile="$PB_STATE_DIR/.spoof.gen.$$"
	macvlan_file="$PB_STATE_DIR/.macvlan.gen.$$"
	pb_spoof_plan >"$planfile"
	pb_spoof_states_write <"$planfile"
	want_if="$(awk -F"$PB_TAB" '$2 == "ok" || $2 == "off" { print $1 }' "$planfile" | tr '\n' ' ')"
	awk -F"$PB_TAB" '$2 == "ok" { print $4 "	" $3 }' "$planfile" >"$macvlan_file"
	# 1) убрать свои секции (interface и device), которых больше нет в плане
	for sec in $(pb_run_uci -q show network 2>/dev/null |
		awk -F. -v m="$PB_SECTION_MARK" '$3 ~ ("^" m "=") { print $2 }'); do
		case " $want_if " in *" $sec "*) continue ;; esac
		# macvlan-устройства смотрим отдельно: их имена (pvmacN) лежат в
		# плане и с именами сессий не совпадают
		if cut -f1 "$macvlan_file" | grep -qxF -e "$sec"; then
			continue
		fi
		changed=1
		pb_run_uci -q delete "network.$sec"
	done
	# 2) создать/дописать секции включённых сессий
	# промежуточный файл — с суффиксом .$$: reload и hotplug пишут его параллельно
	pb_sessions >"$PB_STATE_DIR/.sessions.gen.$$"
	while IFS="$PB_TAB" read -r s u p; do
		[ -n "$s" ] || continue
		plan="$(awk -F"$PB_TAB" -v x="$s" '$1 == x { print; exit }' "$planfile")"
		state="$(printf '%s' "$plan" | cut -f2)"
		dev="$PB_WAN_DEV"
		case "$state" in
		off) ;;
		ok) dev="$(printf '%s' "$plan" | cut -f4)" ;;
		*)
			# «ждёт привязки» — штатное состояние (не ошибка), отказ
			# валидации — с причиной: секции нет, сессия не поднимается
			reason="$(printf '%s' "$plan" | cut -f5)"
			if [ "$state" = waiting ]; then
				pb_log "сессия $s: client_mac_mode=1, привязки нет — сессия не поднимается (ждёт привязки)"
			else
				pb_log "сессия $s: client_mac_mode=1, отказ валидации: $(pb_spoof_reason_text "$reason") — сессия не поднимается"
			fi
			continue
			;;
		esac
		type="$(pb_uci_get "network.$s")"
		if [ -n "$type" ] && [ "$(pb_uci_get "network.$s.$PB_SECTION_MARK")" != "1" ]; then
			pb_log "network.$s уже существует и не помечена как наша — не трогаю"
			continue
		fi
		if [ -z "$type" ]; then
			pb_run_uci set "network.$s=interface" || continue
			changed=1
		fi
		[ "$(pb_uci_set_diff "network.$s.$PB_SECTION_MARK" 1)" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.proto" pppoe)" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.device" "$dev")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.username" "$u")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.password" "$p")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.mtu" "$PB_MTU")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$s.peerdns" 1)" = 1 ] && changed=1
		# keepalive — это «<порог отказов> <интервал>»: ppp.sh разбирает
		# keepalive на lcp_failure=${keepalive%%[, ]*} и lcp_interval=${keepalive##*[, ]}
		# и передаёт pppd «lcp-echo-interval $lcp_interval lcp-echo-failure $lcp_failure»
		# (та же раскладка в LuCI-форме luci-proto-ppp: keepalive = «failure interval»).
		[ "$(pb_uci_set_diff "network.$s.keepalive" "$PB_LCP_ECHO_FAILURE $PB_LCP_ECHO_INTERVAL")" = 1 ] && changed=1
		# authfail — на отказ аутентификации (pppd exit 11/19) ppp.sh зовёт
		# proto_block_restart, и netifd снимает autostart: без этого он набирал бы
		# номер заново немедленно, потоком PAP/CHAP к BRAS (бан линии).
		[ "$(pb_uci_set_diff "network.$s.authfail" 1)" = 1 ] && changed=1
		# holdoff доезжает до pppd (ppp.sh: ${holdoff:+holdoff "$holdoff"}); сам
		# повтор движок делает по таймеру (redial_*), а pppd-holdoff действует,
		# если сессию когда-нибудь переключат на persist — см. docs §7.
		# Значение — начальный holdoff ЭТОЙ сессии (карта S16: сдвиг между
		# сессиями, чтобы одновременный обрыв eth0 не давал всплеск PADI).
		[ "$(pb_uci_set_diff "network.$s.holdoff" "$(pb_redial_base "$s" fail)")" = 1 ] && changed=1
	done <"$PB_STATE_DIR/.sessions.gen.$$"
	rm -f "$PB_STATE_DIR/.sessions.gen.$$"
	# 3) macvlan-устройства spoof-сессий: config device type macvlan.
	# netifd создаёт macvlan сам (declarative), по MAC привязанного клиента;
	# имя pvmacN — это же имя стоит в option device секции pppoe (ppp.sh
	# передаёт pppd «nic-pvmacN»).
	while IFS="$PB_TAB" read -r dev mac; do
		[ -n "$dev" ] || continue
		type="$(pb_uci_get "network.$dev")"
		if [ -n "$type" ] && [ "$type" != device ]; then
			# имя занято чужой (или устаревшей) секцией другого типа —
			# перезаписывать её нельзя, а pppoe будет ссылаться на устройство,
			# которого нет; говорим об этом в лог
			pb_log "network.$dev уже существует как '$type', а не device — macvlan не настроен"
			continue
		fi
		if [ -z "$type" ]; then
			pb_run_uci set "network.$dev=device" || continue
			changed=1
		fi
		[ "$(pb_uci_set_diff "network.$dev.$PB_SECTION_MARK" 1)" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$dev.type" macvlan)" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$dev.name" "$dev")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$dev.ifname" "$PB_WAN_DEV")" = 1 ] && changed=1
		[ "$(pb_uci_set_diff "network.$dev.macaddr" "$mac")" = 1 ] && changed=1
	done <"$macvlan_file"
	rm -f "$macvlan_file" "$planfile"
	[ "$changed" = 1 ] || return 1
	pb_run_uci commit network || return 1
	pb_log "network: секции сессий обновлены ($changed)"
	return 0
}

# --- генерация firewall: зона wan + входящий форвардинг по привязкам --------
# Зона wan получает list network с именами сессий: сессии PPPoE — сетевые
# интерфейсы, которые fw4 иначе не отнёс бы ни к одной зоне.
#
# Входящий форвардинг (карты S12, S15) — правило НА КАЖДУЮ ПРИВЯЗКУ, с
# dest_ip = IP клиента этой привязки. Поэтому клиенты с разными политиками не
# мешают друг другу, правило следует за сменой IP (ifupdate) и снимается вместе
# с привязкой. Режимы:
#   all   (умолчание) — одно правило, proto 'all': клиент доступен снаружи
#         целиком (прозрачный мост; дефект живой приёмки 17.10.2026 — входящие
#         VNC/SSH/ping резались политикой зоны wan). proto задаётся явно: без
#         него fw4 раскрывает правило в tcp+udp и ICMP (ping) не проходит;
#   none  — правила у привязки нет: новые входящие к клиенту запрещены,
#         проходят только ответы на его исходящие потоки (conntrack);
#   ports — config rule на каждый порт из list inbound_port привязки
#         (dest_ip = IP клиента, dest_port X, target ACCEPT). proto не
#         задаётся: fw4 по умолчанию раскрывает такое правило в tcp+udp
#         (parse_rule: proto 'tcpudp'), то есть порт открыт и для TCP-, и для
#         UDP-сервиса.
# Статического транзита wan→lan движок НЕ держит: зонный forwarding разрешил бы
# входящие ВСЕМ клиентам сразу и перекрыл бы per-binding политику. Секция
# wan_lan, оставшаяся от прежней схемы или из старого образа, снимается здесь же.
# Невалидная политика привязки (режим не из трёх значений; порт вне 1..65535
# или кривой диапазон) — ОТКАЗ для ЭТОЙ привязки: новых правил по ней не
# ставим и действующие не перезаписываем, причина уходит в лог (её показывают
# status и doctor). Заморозка при этом НЕ безусловна: правило, которого уже
# нет в живых (сессия опущена или её IP сменился), снимается и у такой
# привязки — иначе в firewall остался бы ACCEPT на мёртвый dest_ip, а после
# передачи адреса провайдером другому клиенту это правило обходило бы ЕГО
# политику (фикс К1 ревью S15, pb_inbound_frozen_keep). Подставлять умолчание
# при опечатке нельзя: 'portz' молча открыл бы все входящие, а '0' — закрыл бы
# клиента без единого слова в интерфейсе.
# Возврат: 0 — что-то изменено; 1 — конфигурация уже соответствует.

# pb_inbound_plan — план правил: «<секция>|<сессия>|<№>|<dest_ip>|<порт>|<proto>»
# (пустой порт у режима all, пустой proto у ports). Разделитель — «|», а не TAB:
# пустые поля между TAB read схлопывает (TAB — IFS-пробел), и 'all' из поля proto
# уехал бы в поле порта. Привязки с невалидной политикой в план не попадают (их
# правила не перезаписываем, а неживое правило снимает генерация —
# pb_inbound_frozen/pb_inbound_frozen_keep); привязка без поднятой сессии правил
# не имеет (нет IP). Готовый список политик можно передать аргументом —
# генерация считает его один раз на всю работу.
pb_inbound_plan() {
	local mac sess mode ports err idx ip p k pol
	pol="${1:-$(pb_binding_policies)}"
	while IFS='|' read -r mac sess mode ports err; do
		[ -n "$sess" ] || continue
		if [ -n "$err" ]; then
			pb_log "входящий форвардинг (WAN→LAN): $err — правила привязки не меняю"
			continue
		fi
		[ "$mode" = none ] && continue
		idx="$(pb_session_index "$sess")" || continue
		ip="$(pb_kv_get "$(pb_state_file "$sess")" PB_ST_IP)"
		pb_valid_ip "$ip" || continue	# сессия не поднята — правила не нужны
		if [ "$mode" = all ]; then
			printf '%s|%s|%s|%s|%s|%s\n' "${PB_INBOUND_RULE_PREFIX}${idx}_1" \
				"$sess" 1 "$ip" '' all
			continue
		fi
		k=0
		for p in $ports; do
			k=$((k + 1))
			printf '%s|%s|%s|%s|%s|%s\n' "${PB_INBOUND_RULE_PREFIX}${idx}_${k}" \
				"$sess" "$k" "$ip" "$p" ''
		done
		if [ "$k" = 0 ]; then
			pb_log "входящий форвардинг (WAN→LAN): сессия $sess ($mac) — режим 'ports', список inbound_port пуст: входящие запрещены (как 'none')"
		fi
	done <<EOF
$pol
EOF
}

# pb_inbound_frozen [список политик] — номера сессий, у которых политика
# привязки невалидна: их существующие правила генерация не перезаписывает
# (иначе опечатка молча закрыла бы клиента). Заморозка действует только на
# ЖИВЫЕ правила — см. pb_inbound_frozen_keep.
pb_inbound_frozen() {
	local mac sess mode ports err pol
	pol="${1:-$(pb_binding_policies)}"
	while IFS='|' read -r mac sess mode ports err; do
		[ -n "$sess" ] || continue
		[ -n "$err" ] || continue
		pb_session_index "$sess" || true
	done <<EOF
$pol
EOF
}

# pb_inbound_frozen_keep <номер сессии> <dest_ip правила> — можно ли оставить
# правило привязки с невалидной политикой. Заморозка защищает правило, только
# пока оно ЖИВОЕ: сессия поднята и правило смотрит на её ТЕКУЩИЙ адрес
# (state-файл PB_ST_IP). Опущенная сессия или сменившийся IP — правило
# снимается и у frozen-привязки: держать ACCEPT на мёртвый dest_ip нельзя, а
# после передачи адреса провайдером другому клиенту такое правило обходило бы
# его политику (фикс К1 ревью S15). Новых правил по невалидной политике
# по-прежнему не ставим: ставить по опечатке нечего.
pb_inbound_frozen_keep() {
	local s ip
	s="$(pb_session_by_index "$1")"
	[ -n "$s" ] || return 1
	ip="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_IP)"
	pb_valid_ip "$ip" || return 1
	[ "$ip" = "$2" ]
}

# pb_fw_snapshot — снимок /etc/config/firewall одной командой uci: генерация
# правил идёт на каждом ifup/ifupdate и сверяет десяток опций, а каждый вызов
# uci — отдельный процесс (на R2S это заметно, в хостовых тестах — старт мока).
pb_fw_snapshot() { pb_run_uci -q show firewall 2>/dev/null; }

# pb_fw_value <снимок> <sec[.опция]> — значение из снимка (без кавычек uci;
# список uci печатает как «'a' 'b'» — приводим к «a b»). Пусто — нет секции/опции.
pb_fw_value() {
	printf '%s\n' "$1" | awk -v p="firewall.$2=" -v q="'" '
		index($0, p) == 1 {
			v = substr($0, length(p) + 1)
			gsub(q, "", v)
			gsub(/[[:space:]]+/, " ", v)
			sub(/^ /, "", v)
			sub(/ $/, "", v)
			print v
			exit
		}'
}

# pb_fw_set_diff <снимок> <sec.опция> <значение> — как pb_uci_set_diff, но
# текущее значение берётся из снимка (без вызова uci на чтение). Печатает 1,
# если значение изменилось.
pb_fw_set_diff() {
	local cur
	cur="$(pb_fw_value "$1" "$2")"
	[ "$cur" = "$3" ] && { echo 0; return 0; }
	pb_run_uci set "firewall.$2=$3" || return 1
	echo 1
}

pb_gen_firewall() {
	local want='wan' s cur n changed=0 zone_changed=0 in_changed=0 note
	local snap plan planned frozen sec idx ftype sess num ip port proto pol
	for s in $(pb_session_names); do want="$want $s"; done
	snap="$(pb_fw_snapshot)"
	cur="$(pb_fw_value "$snap" wan.network)"
	if [ "$cur" != "$want" ]; then
		pb_run_uci -q delete firewall.wan.network
		for n in $want; do
			pb_run_uci add_list "firewall.wan.network=$n" || return 1
		done
		changed=1
		zone_changed=1
	fi
	# 0) старая схема S12: сказать, что настройка устарела и кого касается
	note="$(pb_inbound_legacy_note)"
	[ -n "$note" ] && pb_log "входящий форвардинг (WAN→LAN): $note"
	# 1) статический транзит wan→lan снимаем: зонный forwarding разрешил бы
	#    входящие всем клиентам сразу (карта S15).
	ftype="$(pb_fw_value "$snap" wan_lan)"
	case "$ftype" in
	'') ;;
	forwarding)
		pb_run_uci -q delete firewall.wan_lan || return 1
		changed=1
		in_changed=1
		pb_log "firewall: статический транзит wan_lan снят — входящие задаются политикой привязок (карта S15)"
		;;
	*)
		pb_log "firewall.wan_lan уже существует как '$ftype', а не forwarding — не трогаю"
		;;
	esac
	# 2) правила по привязкам: dest_ip = IP клиента, поэтому правила разных
	#    клиентов не пересекаются.
	pol="$(pb_binding_policies)"
	plan="$(pb_inbound_plan "$pol")"
	frozen="$(pb_inbound_frozen "$pol" | tr '\n' ' ')"
	planned="$(printf '%s\n' "$plan" | cut -d'|' -f1 | tr '\n' ' ')"
	while IFS='|' read -r sec sess num ip port proto; do
		[ -n "$sec" ] || continue
		ftype="$(pb_fw_value "$snap" "$sec")"
		if [ -z "$ftype" ]; then
			pb_run_uci set "firewall.$sec=rule" || return 1
			changed=1
			in_changed=1
		elif [ "$ftype" != rule ]; then
			pb_log "firewall.$sec уже существует как '$ftype', а не rule — правило привязки сессии $sess не настроено"
			continue
		fi
		[ "$(pb_fw_set_diff "$snap" "$sec.name" "inbound-$sess-$num")" = 1 ] && changed=1 && in_changed=1
		[ "$(pb_fw_set_diff "$snap" "$sec.src" wan)" = 1 ] && changed=1 && in_changed=1
		[ "$(pb_fw_set_diff "$snap" "$sec.dest" lan)" = 1 ] && changed=1 && in_changed=1
		[ "$(pb_fw_set_diff "$snap" "$sec.dest_ip" "$ip")" = 1 ] && changed=1 && in_changed=1
		[ "$(pb_fw_set_diff "$snap" "$sec.target" ACCEPT)" = 1 ] && changed=1 && in_changed=1
		if [ -n "$port" ]; then
			[ "$(pb_fw_set_diff "$snap" "$sec.dest_port" "$port")" = 1 ] && changed=1 && in_changed=1
			# режим ports: proto не задаётся (fw4 → tcp+udp); остаток от
			# прежнего режима all у того же имени секции снимаем
			if [ -n "$(pb_fw_value "$snap" "$sec.proto")" ]; then
				pb_run_uci -q delete "firewall.$sec.proto" || return 1
				changed=1
				in_changed=1
			fi
		else
			[ "$(pb_fw_set_diff "$snap" "$sec.proto" all)" = 1 ] && changed=1 && in_changed=1
			if [ -n "$(pb_fw_value "$snap" "$sec.dest_port")" ]; then
				pb_run_uci -q delete "firewall.$sec.dest_port" || return 1
				changed=1
				in_changed=1
			fi
		fi
	done <<EOF
$plan
EOF
	# 3) снять лишнее: правила старой схемы S12 (inbound_N), правила привязок,
	#    которых больше нет, сессия опустилась или список портов сократился.
	#    Привязку с невалидной политикой (frozen) не перезаписываем, но её
	#    правило снимаем, если оно уже не живое — сессия опущена или правило
	#    смотрит на прежний IP (фикс К1: заморозка не переживает сессию).
	for sec in $(pb_inbound_sections "$snap") $(pb_inbound_legacy_sections "$snap"); do
		case "$sec" in
		"$PB_INBOUND_LEGACY_PREFIX"*)
			pb_run_uci -q delete "firewall.$sec" || return 1
			changed=1
			in_changed=1
			continue
			;;
		esac
		case " $planned " in *" $sec "*) continue ;; esac
		idx="${sec#"$PB_INBOUND_RULE_PREFIX"}"
		idx="${idx%%_*}"
		case " $frozen " in
		*" $idx "*)
			# невалидная политика: правило не перезаписываем, но и не
			# держим, если оно уже не живое — сессия опущена или её IP
			# сменился (фикс К1 ревью S15)
			pb_inbound_frozen_keep "$idx" "$(pb_fw_value "$snap" "$sec.dest_ip")" && continue
			;;
		esac
		pb_run_uci -q delete "firewall.$sec" || return 1
		changed=1
		in_changed=1
	done
	[ "$changed" = 1 ] || return 1
	pb_run_uci commit firewall || return 1
	if [ "$zone_changed" = 1 ]; then
		pb_log "firewall: зона wan = '$want'"
	fi
	if [ "$in_changed" = 1 ]; then
		pb_log "firewall: входящие WAN→LAN — $(pb_inbound_status_lines | tr '\n' '; ' | sed 's/; $//')"
	fi
	return 0
}

# --- конфигурация dnsmasq клиентского сегмента ------------------------------
# Файл читает инстанс dnsmasq 'clients' (--conf-dir=/tmp/dnsmasq.clients.d).
# Возвращает 0, если содержимое изменилось (нужен перезапуск инстанса).
# MTU клиентов (опция 26) берётся из settings.mtu — в статической части
# /etc/dnsmasq.clients.conf зашитый 1492 ломался при другом MTU (Ф8 ревью).
# Сеть, маска и шлюз выдачи считаются тем же pb_addr_plan, что и адрес на
# br-lan (карта S13): в net30 клиент получает диапазон /30 и шлюз-соседа, в
# net24 — диапазон /24 и <IP/24>.1, в strict32 — диапазон /24, а /32 и маршрут
# клиенту несёт опциями 1/121/249.
pb_gen_dnsmasq() {
	local tmp s ip gw dev dns mac tag mode nets='' plan net mask eff mask_net
	pb_load_settings		# PB_MTU для опции 26 (генератор зовут и без поднятых сессий)
	mkdir -p "$PB_STATE_DIR"
	tmp="$PB_STATE_DIR/.dnsmasq.conf.$$"
	pb_state_list >"$PB_STATE_DIR/.states.$$"
	{
		echo "# Генерируется /etc/init.d/pppoe-bridge (R2S PPPoE Bridge, карта S2)."
		echo "# Клиентский сегмент br-lan, инстанс dnsmasq 'clients'; правки будут потеряны."
		echo "# Статическая часть — /etc/dnsmasq.clients.conf (dhcp-ignore=#known)."
		echo "dhcp-option=26,$PB_MTU"
	} >"$tmp"
	while IFS='|' read -r s ip gw dev dns; do
		[ -n "$s" ] || continue
		mac="$(pb_binding_mac "$s")"
		[ -n "$mac" ] || continue
		pb_valid_ip "$ip" || continue
		mode="$(pb_session_addr_mode "$s")"
		plan="$(pb_addr_plan "$ip" "$mode")"
		if [ -z "$plan" ]; then
			# адрес, не раскладывающийся даже в /24 (…​.0 — адрес сети, …​.255 —
			# broadcast): пропускаем запись, иначе в файл ушёл бы пустой
			# dhcp-range и сломал бы DHCP всем клиентам сегмента
			pb_log "dnsmasq: сессия $s: IP $ip не раскладывается (режим $mode) — выдача пропущена"
			continue
		fi
# shellcheck disable=SC2086  # намеренный split: сеть/шлюз/маска/префикс/режим одной строкой
		set -- $plan
		net="$1"; gw="$2"; mask="$3"; eff="$5"
		tag="$PB_TAG_PREFIX$s"
		# Маска диапазона: /30 в net30 и /24 в net24/strict32. В strict32 маска
		# диапазона остаётся /24 намеренно — dnsmasq не обслуживает диапазон с
		# маской /32 (проверено на 2.93: синтаксис принимается, аренды нет), а
		# клиенту нужную маску всё равно несёт опция 1.
		mask_net="$net,$mask"
		case " $nets " in
		*" $mask_net "*) ;;
		*) echo "dhcp-range=$net,static,$mask,$PB_LEASE" >>"$tmp"; nets="$nets $mask_net" ;;
		esac
		{
			echo "dhcp-host=$mac,$ip,set:$tag"
			echo "dhcp-option=tag:$tag,3,$gw"
			if [ "$eff" = strict32 ]; then
				# strict32: клиенту — ровно /32 (опция 1) и маршрут по умолчанию
				# через 121 (RFC 3442) и 249 (MS) на шлюз <IP/24>.1, который
				# устройство продолжает занимать на мосту (ARP шлюза и обратный
				# connected-маршрут X.0/24 dev br-lan). Опции 1/121/249 выдаются
				# force: клиент, не спросивший их в PRL, иначе остался бы без
				# маршрута (проверено на 2.93 с пустым PRL). Опция 3 остаётся
				# для клиентов, игнорирующих 121/249 (RFC 3442 велит им верить
				# 121, но спец-случаи бывают).
				echo "dhcp-option-force=tag:$tag,1,255.255.255.255"
				echo "dhcp-option-force=tag:$tag,121,0.0.0.0/0,$gw"
				echo "dhcp-option-force=tag:$tag,249,0.0.0.0/0,$gw"
			fi
			if [ -n "$dns" ]; then
				echo "dhcp-option=tag:$tag,6,$dns"
			else
				pb_log "dnsmasq: у сессии $s нет DNS провайдера (usepeerdns) — опция 6 не выдаётся"
			fi
		} >>"$tmp"
	done <"$PB_STATE_DIR/.states.$$"
	rm -f "$PB_STATE_DIR/.states.$$"
	if [ -f "$PB_DNSMASQ_FILE" ] && cmp -s "$tmp" "$PB_DNSMASQ_FILE"; then
		rm -f "$tmp"
		return 1
	fi
	mkdir -p "$(dirname "$PB_DNSMASQ_FILE")"
	mv "$tmp" "$PB_DNSMASQ_FILE"
	pb_log "dnsmasq: конфигурация клиентского сегмента обновлена"
	return 0
}

# Перезапуск инстанса dnsmasq 'clients' с конфигурацией из pb_gen_dnsmasq.
# $@ — MAC, у которых надо сбросить аренду (смена IP сессии). Аренду убираем
# ПОСЛЕ остановки инстанса: на остановке dnsmasq дописывает файл аренд сам.
pb_apply_dnsmasq() {
	local mac
	pb_gen_dnsmasq || return 0
	pb_svc_dnsmasq stop "$PB_DNSMASQ_INSTANCE" >/dev/null 2>&1
	for mac in "$@"; do
		pb_lease_drop "$mac"
	done
	pb_svc_dnsmasq start "$PB_DNSMASQ_INSTANCE" >/dev/null 2>&1
	return 0
}

pb_lease_drop() {		# $1 — MAC: убрать его аренду из файла аренд
	[ -n "$1" ] || return 0
	[ -f "$PB_DNSMASQ_LEASES" ] || return 0
	awk -v mac="$1" '$2 != mac' "$PB_DNSMASQ_LEASES" >"$PB_DNSMASQ_LEASES.tmp.$$" &&
		mv "$PB_DNSMASQ_LEASES.tmp.$$" "$PB_DNSMASQ_LEASES"
}

# --- nftables: MSS-clamp для туннелей --------------------------------------
# Своя таблица (fw4 не трогаем), NAT в ней нет. MSS — это полезная нагрузка
# БЕЗ заголовков IP (20 байт) и TCP (20 байт), поэтому предел = MTU туннеля − 40:
# при MTU 1492 это 1452, и типовой клиентский MSS 1460 (MTU 1500) под правило
# попадает. Прежняя редакция «gt 1492 / set 1492» для него не срабатывала вовсе,
# а сработав — давала сегменты 1532 > MTU (Ф4 ревью t_f110959e). Порог gt
# сохраняем: поднимать MSS выше заявленного пиром нельзя. У зоны wan в fw4 есть
# ещё и mtu_fix=1 (zone-mssfix = «maxseg size set rt mtu»); своя таблица —
# гарантия для устройств движка (oifname = pppoe-*) и не зависит от fw4.
pb_nft_apply() {
	local devs='' s ip gw dev dns mss
	pb_load_settings
	mss=$((PB_MTU - 40))
	pb_state_list >"$PB_STATE_DIR/.states.$$"
	while IFS='|' read -r s ip gw dev dns; do
		[ -n "$dev" ] || continue
		pb_valid_dev "$dev" || continue
		if [ -z "$devs" ]; then devs="\"$dev\""; else devs="$devs, \"$dev\""; fi
	done <"$PB_STATE_DIR/.states.$$"
	rm -f "$PB_STATE_DIR/.states.$$"
	pb_run_nft delete table inet "$PB_NFT_TABLE" 2>/dev/null
	[ -n "$devs" ] || return 0
	{
		printf 'table inet %s {\n' "$PB_NFT_TABLE"
		printf '%schain mss {\n' "$PB_TAB"
		printf '%s%stype filter hook postrouting priority mangle + 5; policy accept;\n' "$PB_TAB" "$PB_TAB"
		printf '%s%soifname { %s } tcp flags syn tcp option maxseg size gt %s tcp option maxseg size set %s\n' \
			"$PB_TAB" "$PB_TAB" "$devs" "$mss" "$mss"
		printf '%s}\n}\n' "$PB_TAB"
	} | pb_run_nft -f - || pb_log "nft: не удалось применить MSS-clamp"
	return 0
}

# --- подъём одной сессии ----------------------------------------------------
pb_session_up() {		# $1 — имя сессии, $2 — устройство (pppoe-<имя>)
	local s="$1" dev="${2:-}" info ip dns net gw mask plen mode eff mac idx table pref plan
	local old_ip='' old_mac='' old_gw='' old_plen='' keep=0 other oip ogw oplen conflict
	pb_is_session "$s" || { pb_log "ifup $s: сессии нет среди включённых — не трогаю"; return 0; }
	# Spoof-сессия без пригодной привязки не поднимается (карта S10): секции
	# сети у неё нет, но событие могло прийти от прежней конфигурации
	# (событие netifd уже в очереди) — правила и адрес ставить нечему.
	if ! pb_session_wanted "$s"; then
		pb_log "ifup $s: client_mac_mode=1 без пригодной привязки — сессия не поднимается"
		return 0
	fi
	# Ф2 ревью t_f110959e: работаем только со СВОИМ интерфейсом. hotplug зовётся
	# на ifup ЛЮБОГО интерфейса netifd, поэтому чужой интерфейс с именем сессии
	# (например, админский static на br-admin) иначе получил бы flush своих
	# адресов, наш адрес шлюза на br-lan и правила маршрутизации. Считаем своей
	# секцию, созданную движком (маркер = 1) или имеющую proto pppoe.
	if [ "$(pb_uci_get "network.$s.$PB_SECTION_MARK")" != 1 ] &&
		[ "$(pb_uci_get "network.$s.proto")" != pppoe ]; then
		pb_log "ifup $s: network.$s не размечена движком (нет $PB_SECTION_MARK=1 и proto не pppoe) — не трогаю"
		return 0
	fi
	pb_load_settings
	[ -n "$dev" ] || dev="pppoe-$s"
	pb_valid_dev "$dev" || { pb_log "ifup $s: некорректное имя устройства '$dev'"; return 1; }
	info="$(pb_session_net "$s")" || {
		pb_log "ifup $s: IPv4 не получен (сессия ещё не поднята) — ждём следующего события"
		return 0
	}
	ip="${info%%|*}"
	dns="${info#*|}"
	pb_valid_ip "$ip" || { pb_log "ifup $s: '$ip' не IPv4-адрес"; return 1; }
	# Режим адресации и расчёт сети/шлюза — единой функцией pb_addr_plan:
	# net30 раскладывает IP клиента в /30 (устройство — второй рабочий адрес
	# блока), net24/strict32 — в /24 (устройство — <IP/24>.1 или …​.254 при IP …​.1).
	# Адрес, не раскладывающийся в /30, обслуживается как net24 (откат с логом
	# и записью в состояние addr.<сессия>): оставить клиента без связи из-за
	# такого адреса нельзя.
	pb_addr_state_clear "$s"
	mode="$(pb_session_addr_mode "$s")"
	plan="$(pb_addr_plan "$ip" "$mode")"
	[ -n "$plan" ] || { pb_log "ifup $s: не посчитать адрес для $ip (режим $mode)"; return 1; }
# shellcheck disable=SC2086  # намеренный split: сеть/шлюз/маска/префикс/режим одной строкой
	set -- $plan
	net="$1"; gw="$2"; mask="$3"; plen="$4"; eff="$5"
	[ -n "$net" ] || { pb_log "ifup $s: не посчитать адрес для $ip (режим $mode)"; return 1; }
	if [ "$eff" != "$mode" ]; then
		pb_log "ifup $s: IP $ip не раскладывается в /30 (адрес сети или широковещательный адрес /30-блока) — выдаю /24, режим net24"
		pb_addr_state_write "$s" fallback \
			"IP $ip не раскладывается в /30 (адрес сети или широковещательный адрес /30-блока)"
	fi
	case "$ip" in
	*.1) [ "$eff" = net24 ] && pb_log "ifup $s: IP $ip — первый адрес /24; шлюз клиента $gw, иначе адрес устройства совпал бы с адресом клиента" ;;
	esac
	mac="$(pb_binding_mac "$s")"
	idx="$(pb_session_index "$s")" || { pb_log "ifup $s: нет в списке включённых сессий"; return 1; }
	table=$((PB_TABLE_BASE + idx))
	pref=$((PB_RULE_PREF_BASE + idx))
	pb_state_read "$s" && { old_ip="$PB_ST_IP"; old_mac="$PB_ST_MAC"; old_gw="$PB_ST_GW"; old_plen="$PB_ST_PLEN"; }
	[ -n "$old_plen" ] || old_plen=24	# состояние старого формата писалось под /24

	# Адрес устройства не должен совпадать с адресом клиента ДРУГОЙ живой сессии
	# (и наоборот): на один адрес в сегменте отвечали бы двое — ARP-конфликт, и
	# сессия мертва молча. Так выглядит и случай двух сессий в ОДНОМ /30-блоке:
	# шлюз первой (…​.26) — адрес клиента второй. Адрес остаётся за той сессией,
	# что поднялась раньше; эта не адресуется (остатки прошлого применения
	# снимаются, причина — в лог и в состояние addr.<сессия>).
	conflict="$(pb_addr_conflict "$s" "$ip" "$gw")"
	if [ -n "$conflict" ]; then
		pb_log "ifup $s: $conflict — адрес не выдан (на один адрес отвечали бы двое)"
		pb_session_down "$s"
		pb_addr_state_write "$s" conflict "$conflict"
		pb_apply_dnsmasq
		return 0
	fi

	pb_log "ifup $s: $ip/$plen (режим $eff, шлюз $gw, устройство $dev, таблица $table, MAC ${mac:-нет})"

	# 0) снять остатки прошлого применения ЭТОЙ сессии: сдвиг индексов (сессия
	#    уехала в списке включённых) или смена адреса. Удаляем строго по полному
	#    набору селекторов (from + table + pref): освободившиеся pref/table могли
	#    достаться другой сессии, и удаление «по pref» снесло бы её правило (Ф3).
	if [ -n "${PB_ST_PREF:-}" ]; then
		if [ "${PB_ST_PREF}" != "$pref" ] || [ "${PB_ST_TABLE:-}" != "$table" ]; then
			pb_log "ifup $s: индексы сместились (pref ${PB_ST_PREF}→$pref, таблица ${PB_ST_TABLE:-}→$table) — снимаю старые правило и маршрут"
		fi
		if [ -n "${PB_ST_IP:-}" ] && [ -n "${PB_ST_TABLE:-}" ]; then
			pb_run_ip -4 rule del from "$PB_ST_IP/32" table "$PB_ST_TABLE" pref "$PB_ST_PREF" 2>/dev/null
		fi
		if [ -n "${PB_ST_TABLE:-}" ] && [ "${PB_ST_TABLE}" != "$table" ]; then
			# только свой маршрут: в общей таблице (после переезда сессии) чужой
			# не трогаем — селектор dev обязателен
			pb_run_ip -4 route del default dev "${PB_ST_DEV:-}" table "$PB_ST_TABLE" 2>/dev/null
		fi
	fi

	# 1) публичный адрес снимаем с ppp-интерфейса: иначе ядро доставит трафик,
	#    адресованный клиенту (dst = IP сессии), локально
	pb_run_ip -4 addr flush dev "$dev"

	# 2) устройство занимает адрес шлюза на клиентском мосту — шлюз клиента:
	#    в net30 это второй рабочий адрес /30-блока клиента (маска /30), в
	#    net24/strict32 — <IP/24>.1 (маска /24)
	pb_run_ip addr replace "$gw/$plen" dev "$PB_LAN_DEV" || return 1

	# 3) policy-routing: трафик клиента (source = IP сессии) → в свой туннель
	pb_run_ip -4 route replace default dev "$dev" table "$table" || return 1
	pb_run_ip -4 rule del from "$ip/32" table "$table" pref "$pref" 2>/dev/null
	pb_run_ip -4 rule add from "$ip/32" table "$table" pref "$pref" || return 1

	# 4) состояние сессии (нужно генераторам dnsmasq/nft) + выдачи DHCP
	pb_state_write "$s" PB_ST_IP "$ip" PB_ST_GW "$gw" PB_ST_NET "$net" \
		PB_ST_PLEN "$plen" PB_ST_DEV "$dev" PB_ST_MAC "$mac" \
		PB_ST_TABLE "$table" PB_ST_PREF "$pref" PB_ST_DNS "$dns"
	if [ -n "$mac" ] && { [ "$old_ip" != "$ip" ] || [ "$old_mac" != "$mac" ] ||
		[ "$old_gw" != "$gw" ] || [ "$old_plen" != "$plen" ]; }; then
		# IP или адрес/маска шлюза сменились (в т.ч. смена режима на живой
		# сессии, карта S13): серверную аренду клиента сбрасываем — следующий
		# DISCOVER/REQUEST получит новые маску и шлюз. Уже выданную аренду клиент
		# перевыпустит не позже срока dhcp_lease (по умолчанию 2m).
		pb_apply_dnsmasq "$mac"
	else
		pb_apply_dnsmasq
	fi

	# 5) статический ARP на клиента: часть клиентских устройств не отвечает на
	#    unicast ARP-пробы, статическая запись исключает обрывы
	[ -n "$mac" ] && pb_run_ip neigh replace "$ip" lladdr "$mac" dev "$PB_LAN_DEV" nud permanent
	if [ -n "$old_ip" ] && [ "$old_ip" != "$ip" ]; then
		pb_run_ip neigh del "$old_ip" dev "$PB_LAN_DEV" 2>/dev/null
		pb_log "ifup $s: IP сменился $old_ip → $ip, аренда клиента сброшена"
	fi

	# 6) MSS-clamp и параметры ядра для асимметричной маршрутизации
	pb_nft_apply
	pb_sysctl_set "net/ipv4/conf/$PB_LAN_DEV/rp_filter" 2
	pb_sysctl_set "net/ipv4/conf/$dev/rp_filter" 2
	if [ "$PB_PROXY_ARP" = 1 ]; then
		pb_sysctl_set "net/ipv4/conf/$PB_LAN_DEV/proxy_arp" 1
	fi
	# 7) прежний адрес шлюза этой же сессии больше не нужен, когда сменился
	#    шлюз или его маска. Случаи:
	#      * сменился IP и вместе с ним /24 (или /30) — старый адрес снимаем;
	#      * IP сменился ВНУТРИ той же /24 (…​.1 → …​.7): шлюз уезжает
	#        …​.254 → …​.1, и прежний …​.254 иначе остаётся на мосту сиротой
	#        (М1 ре-ревью t_b6ce6e7a) — а это адрес, который DHCP может выдать
	#        другому клиенту: ARP-конфликт и мёртвая сессия;
	#      * сменился РЕЖИМ при том же IP (карта S13): net24 …​.1/24 → net30
	#        …​.1/30 — адрес тот же, маска другая, и прежняя запись иначе
	#        осталась бы на мосту рядом с новой.
	#    Снимаем только если этот адрес не служит шлюзом (адресом устройства)
	#    ни одной ДРУГОЙ живой сессии: сосед по той же /24 или по тому же /30,
	#    работающий через тот же адрес, свой шлюз терять не должен.
	if [ -z "$old_gw" ] && [ -n "$old_ip" ]; then
		# состояние старого формата (PB_ST_GW не записан): шлюз прошлого IP
		# считаем сами — при IP …​.1 он был …​.254
		old_gw="${old_ip%.*}.1"
		old_plen=24
	fi
	[ -n "$old_plen" ] || old_plen=24	# состояние старого формата писалось под /24
	if [ -n "$old_gw" ] && { [ "$old_gw" != "$gw" ] || [ "$old_plen" != "$plen" ]; }; then
		keep=0
		pb_state_list >"$PB_STATE_DIR/.states.$$"
		while IFS='|' read -r other oip ogw _rest; do
			[ "$other" = "$s" ] && continue
			# чужой адрес устройства нужен сессии ровно тогда, когда он же её
			# шлюз — С ТОЙ ЖЕ маской: .1/24 и .1/30 — две разные записи адреса,
			# и снимать чужую нельзя (карта S13, смешанные режимы)
			if [ -z "$ogw" ] || [ "$ogw" != "$old_gw" ]; then
				continue
			fi
			oplen="$(pb_kv_get "$(pb_state_file "$other")" PB_ST_PLEN)"
			[ -n "$oplen" ] || oplen=24
			[ "$oplen" = "$old_plen" ] && keep=1
		done <"$PB_STATE_DIR/.states.$$"
		rm -f "$PB_STATE_DIR/.states.$$"
		if [ "$keep" = 0 ]; then
			pb_run_ip addr del "$old_gw/$old_plen" dev "$PB_LAN_DEV" 2>/dev/null
			pb_log "ifup $s: прежний адрес шлюза $old_gw/$old_plen освобождён на $PB_LAN_DEV"
		fi
	fi
	# 8) входящий форвардинг привязки (карта S15): правило с dest_ip = IP этой
	#    сессии. Генерация идёт на каждом ifup/ifupdate, поэтому правило
	#    следует за сменой IP, а сессия без привязки правил не имеет. Firewall
	#    перезагружаем только когда конфигурация действительно изменилась.
	pb_gen_firewall && pb_svc_firewall_reload
	# сессия поднялась: назначенный повтор больше не нужен, счётчик неудач
	# обнуляется (он живёт в том же файле назначения)
	pb_redial_reset "$s"
	# карта S18: креды этой сессии прошли аутентификацию — подозрение на
	# залипшую сессию BRAS снимается (подробности — блок pb_stale_*)
	pb_stale_note_up "$s"
	return 0
}

# --- опускание одной сессии -------------------------------------------------
pb_session_down() {		# $1 — имя сессии
	local s="$1" ip dev gw mac table pref plen keep=0 other oip ogw oplen
	# сессию выключили или убрали из конфига — назначенный повтор снимаем сразу:
	# поднимать её больше нечем (проверяется до состояния — у никогда не
	# поднимавшейся сессии state-файла нет, и раньше функция выходила тут)
	pb_is_session "$s" || pb_redial_cancel "$s"
	pb_state_read "$s" || return 0
	ip="$PB_ST_IP"; dev="$PB_ST_DEV"; gw="$PB_ST_GW"
	# карта S18: сессия РАБОТАЛА (был адрес) и упала. Если падение не по нашей
	# просьбе — это обрыв канала: запоминаем момент. Понадобится, если следующий
	# набор отобьёт аутентификация (BRAS мог сохранить старую сессию — PADT при
	# флапе не доходит). Условия и границы — pb_stale_note_break.
	[ -n "$ip" ] && pb_stale_note_break "$s"
	mac="$PB_ST_MAC"; table="$PB_ST_TABLE"; pref="$PB_ST_PREF"
	plen="${PB_ST_PLEN:-24}"	# состояние старого формата писалось под /24
	pb_load_settings

	if [ -n "$ip" ] && [ -n "$table" ]; then
		# строго по селекторам (from + table + pref): освободившиеся pref/table
		# могли уже достаться другой сессии — «rule del pref» снёс бы её правило
		pb_run_ip -4 rule del from "$ip/32" table "$table" pref "$pref" 2>/dev/null
		pb_run_ip -4 route del default dev "$dev" table "$table" 2>/dev/null
		pb_run_ip neigh del "$ip" dev "$PB_LAN_DEV" 2>/dev/null
	fi
	pb_state_clear "$s"

	# адрес шлюза снимаем, только если через него не ходит ДРУГАЯ живая сессия:
	# в net24 соседи по /24 могут делить один адрес устройства, в net30 — нет,
	# но проверка общая (адрес шлюза и ЕГО МАСКА сравниваются как есть: .1/24 и
	# .1/30 — две разные записи адреса, карта S13). Маска — из состояния: адрес,
	# поставленный в net30, снимать как /24 нельзя — на мосту осталась бы запись
	# /24.
	if [ -n "$gw" ]; then
		keep=0
		pb_state_list >"$PB_STATE_DIR/.states.$$"
		while IFS='|' read -r other oip ogw _rest; do
			[ "$other" = "$s" ] && continue
			if [ -z "$ogw" ] || [ "$ogw" != "$gw" ]; then
				continue
			fi
			oplen="$(pb_kv_get "$(pb_state_file "$other")" PB_ST_PLEN)"
			[ -n "$oplen" ] || oplen=24
			[ "$oplen" = "$plen" ] && keep=1
		done <"$PB_STATE_DIR/.states.$$"
		rm -f "$PB_STATE_DIR/.states.$$"
		[ "$keep" = 0 ] && pb_run_ip addr del "$gw/$plen" dev "$PB_LAN_DEV" 2>/dev/null
	fi

	pb_addr_state_clear "$s"
	pb_apply_dnsmasq "$mac"
	pb_nft_apply
	# входящие правила привязки живут, пока у сессии есть IP: состояния нет —
	# правило с этим dest_ip снимается (карта S15)
	pb_gen_firewall && pb_svc_firewall_reload
	pb_log "ifdown $s: правила сняты (ip $ip, таблица $table)"
	return 0
}

# --- живучесть клиентского моста: флап LAN-порта (карта S17) ---------------
# Флап LAN-порта — переткнули кабель, коммутатор передёрнул питание, USB-адаптер
# eth1 (RTL8153) пере-энумерировался — штатная ситуация, а не отказ. Терять при
# ней нечего: аренды клиентов лежат в $PB_DNSMASQ_LEASES, конфигурация выдачи — в
# $PB_DNSMASQ_FILE, состояние сессий — в $PB_STATE_DIR.
# Но br-lan — устройство netifd, и если порт исчезал, мост пересоздаётся: адреса
# шлюзов, которые движок ставит на br-lan при подъёме сессии, и статические
# ARP-записи клиентов ИСЧЕЗАЮТ — в UCI их нет, netifd восстановить их не может.
# Без адреса шлюза dnsmasq не обслуживает диапазон (у него нет адреса в этой
# сети), без ARP обратный трафик не находит клиента: выдача «мертва» до
# перезагрузки. Поэтому на событие интерфейса клиентского моста движок
# возвращает свою LAN-сторону из состояния сессий (pb_lan_reconcile).
#
# Инстанс dnsmasq 'clients' при этом перезапускать не нужно: он живёт отдельным
# процессом под procd (respawn), а --bind-dynamic сам отслеживает адреса
# интерфейса — адрес вернулся, и выдача снова работает. Перезапуск делается
# только когда изменилась конфигурация (pb_gen_dnsmasq) — как и раньше.
# Сторож pb_dnsmasq_ensure поднимает инстанс, если процесс всё-таки умер (убит,
# OOM, остановлен прерванным применением): procd возвращает только упавший
# процесс, а остановленный командой сам не вернётся.

# Файл pid инстанса dnsmasq: так его называет dnsmasq.init (-x
# /var/run/dnsmasq/dnsmasq.<секция>.pid). Переопределяется в тестах.
pb_dnsmasq_pidfile() {
	printf '%s' "${PB_DNSMASQ_PIDFILE:-/var/run/dnsmasq/dnsmasq.$PB_DNSMASQ_INSTANCE.pid}"
}

# 0 — процесс инстанса 'clients' жив. Сверяем не только pid, но и имя процесса:
# после перезагрузки pid из файла мог достаться совсем другому процессу.
pb_dnsmasq_alive() {
	local pf pid comm
	pf="$(pb_dnsmasq_pidfile)"
	pid="$(cat "$pf" 2>/dev/null)" || return 1
	case "$pid" in '' | *[!0-9]*) return 1 ;; esac
	kill -0 "$pid" 2>/dev/null || return 1
	comm="$(cat "$PB_PROC_DIR/$pid/comm" 2>/dev/null)"
	[ -z "$comm" ] || [ "$comm" = dnsmasq ] || return 1
	return 0
}

pb_dnsmasq_ensure() {
	pb_dnsmasq_alive && return 0
	pb_svc_dnsmasq start "$PB_DNSMASQ_INSTANCE" >/dev/null 2>&1 || {
		pb_log "dnsmasq: инстанс '$PB_DNSMASQ_INSTANCE' не работает и не поднялся — выдача DHCP клиентам стоит"
		return 1
	}
	pb_log "dnsmasq: инстанс '$PB_DNSMASQ_INSTANCE' не работал — поднят заново (аренды в $PB_DNSMASQ_LEASES сохранены)"
	return 0
}

# Имя интерфейса netifd, которому принадлежит клиентский мост (в образе — lan).
# Настройки читаем из конфига, если pb_load_settings ещё не звали.
pb_lan_iface() {
	local dev="${PB_LAN_DEV:-}"
	[ -n "$dev" ] || dev="$(pb_setting lan_device "$PB_DEF_LAN_DEV")"
	pb_iface_for_dev "$dev"
}

# pb_lan_iface_event <имя интерфейса netifd> — 0, если это интерфейс клиентского
# моста: сеть пересоздала br-lan, и LAN-сторону движка надо вернуть.
pb_lan_iface_event() {		# $1 — имя интерфейса netifd
	local ifc
	[ -n "${1:-}" ] || return 1
	ifc="$(pb_lan_iface)" || return 1
	[ -n "$ifc" ] || return 1
	[ "$1" = "$ifc" ]
}

pb_lan_addr_present() {		# $1 = адрес/маска
	pb_run_ip addr show dev "$PB_LAN_DEV" 2>/dev/null | grep -Fq -- "$1"
}

pb_lan_rule_present() {		# $1 = IP клиента, $2 = таблица
	local out
	out="$(pb_run_ip -4 rule show 2>/dev/null)" || return 1
	# Формат iproute2 зависит от версии: одиночный адрес печатается и как
	# «from 198.51.100.5 lookup 101», и как «from 198.51.100.5/32 lookup 101».
	# Сверяем токены, а не подстроку: «from 198.51.100.5» — префикс чужого
	# «198.51.100.50» (в netns-тесте это ловилось как ложное «правило есть»).
	printf '%s\n' "$out" | awk -v ip="$1" -v tbl="$2" '
		{
			src = 0; look = 0
			for (i = 1; i < NF; i++) {
				if ($i == "from" && ($(i + 1) == ip || $(i + 1) == ip "/32")) src = 1
				if ($i == "lookup" && $(i + 1) == tbl) look = 1
			}
			if (src && look) found = 1
		}
		END { exit(found ? 0 : 1) }'
}

pb_lan_route_present() {	# $1 = устройство туннеля, $2 = таблица
	pb_run_ip -4 route show table "$2" 2>/dev/null | grep -Fq -- "default dev $1"
}

pb_lan_neigh_present() {	# $1 = IP клиента, $2 = MAC
	# Нужна именно ПОСТОЯННАЯ запись: динамическая (её мог создать обмен с
	# клиентом) не защищает от unicast-ARP-проб, ради которых запись и ставится.
	pb_run_ip neigh show dev "$PB_LAN_DEV" 2>/dev/null | awk -v ip="$1" -v mac="$2" '
		$1 == ip {
			macok = 0; perm = 0
			for (i = 2; i < NF; i++) {
				if ($i == "lladdr" && $(i + 1) == mac) macok = 1
				if ($i == "PERMANENT") perm = 1
			}
			if (macok && perm) found = 1
		}
		END { exit(found ? 0 : 1) }'
}

# pb_lan_reconcile — вернуть LAN-сторону движка по состоянию живых сессий:
# адрес шлюза на клиентском мосту, статический ARP клиента, правило и маршрут
# policy-routing, sysctl асимметричной маршрутизации. Идемпотентна и ничего не
# перезапускает, если конфигурация не менялась: повторный вызов не дублирует
# адреса/ARP и не трогает инстанс dnsmasq (а его аренды — тем более).
# Возврат: 1 — устройства моста ещё нет (восстановление отложено до его
# появления), иначе 0.
pb_lan_reconcile() {
	local s ip gw plen mac dev table pref n_sess=0 n_addr=0 n_neigh=0 n_pol=0
	pb_load_settings
	if ! pb_iface_exists "$PB_LAN_DEV"; then
		pb_log "lan: устройства $PB_LAN_DEV ещё нет — восстановление LAN-стороны отложено"
		return 1
	fi
	mkdir -p "$PB_STATE_DIR"
	pb_state_list >"$PB_STATE_DIR/.lan.$$"
	while IFS='|' read -r s ip gw dev _dns; do
		[ -n "$s" ] || continue
		pb_valid_ip "$ip" || continue
		pb_valid_ip "$gw" || continue
		pb_valid_dev "$dev" || continue
		plen="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_PLEN)"
		[ -n "$plen" ] || plen=24
		case "$plen" in 24 | 30 | 32) ;; *) plen=24 ;; esac	# мусор в состоянии — как старый формат
		mac="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_MAC)"
		table="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_TABLE)"
		pref="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_PREF)"
		case "$table" in '' | *[!0-9]*) table='' ;; esac
		case "$pref" in '' | *[!0-9]*) pref='' ;; esac
		n_sess=$((n_sess + 1))
		# 1) адрес устройства (шлюз клиента) на мосту: его ставит только движок
		if ! pb_lan_addr_present "$gw/$plen"; then
			if pb_run_ip addr replace "$gw/$plen" dev "$PB_LAN_DEV"; then
				n_addr=$((n_addr + 1))
			else
				pb_log "lan: не удалось вернуть адрес $gw/$plen на $PB_LAN_DEV (сессия $s)"
			fi
		fi
		# 2) статический ARP: без него обратный трафик клиенту не доставить
		if [ -n "$mac" ] && ! pb_lan_neigh_present "$ip" "$mac"; then
			pb_run_ip neigh replace "$ip" lladdr "$mac" dev "$PB_LAN_DEV" nud permanent &&
				n_neigh=$((n_neigh + 1))
		fi
		# 3) policy-routing: правила и таблицы живут в ядре и флап переживают,
		#    но если правило пропало — клиент остался бы без выхода в туннель
		if [ -n "$table" ] && [ -n "$pref" ]; then
			pb_lan_route_present "$dev" "$table" ||
				pb_run_ip -4 route replace default dev "$dev" table "$table" ||
				pb_log "lan: не удалось вернуть маршрут таблицы $table на $dev"
			if ! pb_lan_rule_present "$ip" "$table"; then
				pb_run_ip -4 rule add from "$ip/32" table "$table" pref "$pref" ||
					pb_log "lan: не удалось вернуть правило $ip → таблица $table"
				n_pol=$((n_pol + 1))
			fi
		fi
	done <"$PB_STATE_DIR/.lan.$$"
	rm -f "$PB_STATE_DIR/.lan.$$"
	# 4) выдачи DHCP: конфигурация не менялась — инстанс не перезапускается;
	#    сторож процесса поднимает его, если тот умер
	pb_apply_dnsmasq
	pb_dnsmasq_ensure
	# 5) параметры ядра: у пересозданного br-lan они сброшены в умолчания
	pb_sysctl_set "net/ipv4/conf/$PB_LAN_DEV/rp_filter" 2
	[ "$PB_PROXY_ARP" = 1 ] && pb_sysctl_set "net/ipv4/conf/$PB_LAN_DEV/proxy_arp" 1
	pb_nft_apply
	[ "$n_addr$n_neigh$n_pol" = 000 ] || pb_log \
		"lan: LAN-сторона восстановлена по состоянию сессий (адресов $n_addr, ARP $n_neigh, правил $n_pol; сессий $n_sess)"
	return 0
}

# --- переподключение сессий (защита от бана BRAS) ---------------------------
# Номер набирает netifd. После обрыва он перезапускает pppd немедленно
# (interface_handle_config_change → interface_set_up), поэтому неверный пароль
# превратился бы в поток PAP/CHAP-попыток к BRAS — за такое провайдеры банят
# линию. Движок ставит между попытками паузу. Механика (поведение netifd и
# ppp.sh проверено по исходникам версий из образа):
#   * hotplug-событие «сессия упала» (ifdown/ifup-failed) → pb_redial_event;
#     причина берётся из статуса netifd (`errors[].code`):
#     AUTH_TOPEER_FAILED/PEER_AUTH_FAILED — отказ аутентификации (pppd exit
#     11/19), USER_REQUEST — сессию остановили по запросу;
#   * до срока повтора автоподъём подавляется `ifdown` сессии (autostart=false
#     в netifd: proto-shell.c interface_set_down). После отказа аутентификации
#     netifd снимает autostart и сам — ppp.sh зовёт proto_block_restart, когда
#     в секции стоит `option authfail 1`;
#   * пауза: обычный обрыв — redial_holdoff × 2^(n−1) с пределом
#     redial_max_holdoff; отказ аутентификации — redial_auth_holdoff;
#   * по истечении паузы движок сам поднимает сессию (pb_run_ifup), а успешный
#     подъём (hotplug ifup) снимает назначение и обнуляет счётчик неудач.
# Назначение живёт в /tmp/pppoe-bridge/redial.<сессия> и, как остальное
# состояние движка, не переживает перезагрузку.
pb_redial_file() { printf '%s/redial.%s\n' "$PB_STATE_DIR" "$1"; }

pb_redial_get() {		# $1 — сессия, $2 — ключ → значение (пусто, если нет)
	pb_kv_get "$(pb_redial_file "$1")" "$2"
}

# pb_session_field <сессия> <путь jsonfilter> → значение из статуса netifd
# (jsonfilter печатает булевы значения как 0/1, строки — как есть).
pb_session_field() {
	local st
	st="$(pb_run_ubus call network.interface."$1" status 2>/dev/null)" || return 1
	[ -n "$st" ] || return 1
	printf '%s' "$st" | pb_jsonfilter -e "@$2" 2>/dev/null | head -n1
}

# pb_redial_reason <сессия> → auth | fail | stop | up
#   auth — отказ аутентификации (pppd exit 11/19 в errors[].code);
#   fail — обрыв или неудачная попытка набора;
#   stop — остановлено по запросу (ifdown) либо сессия снята с автоподъёма;
#   up   — сессия уже поднялась снова (netifd успел переподключиться сам).
pb_redial_reason() {
	local code up auto
	code="$(pb_session_field "$1" '["errors"][0]["code"]')"
	case "$code" in
	AUTH_TOPEER_FAILED | PEER_AUTH_FAILED | CNID_AUTH_FAILED) echo auth; return 0 ;;
	USER_REQUEST) echo stop; return 0 ;;
	'') ;;
	*) echo fail; return 0 ;;
	esac
	# errors[] пуст: либо netifd уже начал новую попытку и стёр прошлую ошибку
	# (interface_set_up → interface_clear_errors), либо интерфейс вообще не
	# поднимался. Различаем по состоянию: autostart=1 — netifd набирает сам.
	up="$(pb_session_field "$1" '["up"]')"
	[ "$up" = 1 ] && { echo up; return 0; }
	auto="$(pb_session_field "$1" '["autostart"]')"
	[ "$auto" = 1 ] && { echo fail; return 0; }
	echo stop
}

# pb_redial_delay <причина> <номер попытки> [базовая пауза] → пауза в секундах.
# Базовая пауза — начальный holdoff сессии (pb_redial_base); без неё берётся
# общая настройка (так функция ведёт себя в проверках и диагностике).
pb_redial_delay() {
	local n="$2" d="${3:-}"
	if [ "$1" = auth ]; then
		printf '%s\n' "${d:-$PB_REDIAL_AUTH_HOLDOFF}"
		return 0
	fi
	[ -n "$d" ] || d="$PB_REDIAL_HOLDOFF"
	while [ "$n" -gt 1 ] && [ "$d" -lt "$PB_REDIAL_MAX_HOLDOFF" ]; do
		d=$((d * 2))
		n=$((n - 1))
	done
	[ "$d" -le "$PB_REDIAL_MAX_HOLDOFF" ] || d="$PB_REDIAL_MAX_HOLDOFF"
	printf '%s\n' "$d"
}

# pb_redial_base <сессия> <причина: auth|fail> → начальная пауза этой сессии, с.
# Флап WAN (карта S16): обрыв eth0 роняет все сессии одновременно, и без сдвига
# их PADI уходят одним всплеском — на прижимистом BRAS это выглядит как флуд.
# Сдвиг по номеру включённой сессии i (1..N — тот же номер, что у таблицы
# policy-routing и правила входящих, поэтому порядок стабилен между
# перегенерациями):
#   обычный обрыв:  base_i = min(redial_holdoff     + (i−1)×redial_stagger, redial_max_holdoff)
#   отказ auth:     base_i =      redial_auth_holdoff + (i−1)×redial_stagger
# Дальше пауза растёт ×2 от СВОЕГО base_i (pb_redial_delay), предел
# redial_max_holdoff сохраняется. Шаг по умолчанию 3 с — меньше пятисекундного
# ожидания PADO в pppd (ppp-2.5.2 pppd/plugins/pppoe/pppoe.h: PADI_TIMEOUT 5) и
# больше секунды, чтобы кадры не слипались в одну очередь BRAS; четыре сессии
# разносятся на 9 с при общей паузе 5 с. 0 — сдвига нет (прежнее поведение).
pb_redial_base() {
	local s="$1" reason="$2" idx base
	case "$reason" in
	auth | fail) ;;
	*) reason=fail ;;
	esac
	idx="$(pb_session_index "$s" 2>/dev/null)" || idx=1
	case "$idx" in '' | *[!0-9]*) idx=1 ;; esac
	if [ "$reason" = auth ]; then
		base="$PB_REDIAL_AUTH_HOLDOFF"
	else
		base="$PB_REDIAL_HOLDOFF"
	fi
	base=$((base + (idx - 1) * PB_REDIAL_STAGGER))
	if [ "$reason" != auth ] && [ "$base" -gt "$PB_REDIAL_MAX_HOLDOFF" ]; then
		base="$PB_REDIAL_MAX_HOLDOFF"
	fi
	printf '%s\n' "$base"
}

# pb_redial_event <сессия> — сессия упала (hotplug ifdown/ifup-failed)
pb_redial_event() {
	local s="$1" reason
	pb_is_session "$s" || return 0
	# «Ждёт привязки» и отказ валидации (карта S10) — сессию не поднимаем
	# намеренно: повторный набор был бы потоком PADI к BRAS вхолостую.
	pb_session_wanted "$s" || return 0
	pb_load_settings
	reason="$(pb_redial_reason "$s")"
	case "$reason" in
	auth | fail) pb_redial_schedule "$s" "$reason" ;;
	*) : ;;
	esac
	return 0
}

# pb_redial_schedule <сессия> <причина: auth|fail> — назначить повторный набор:
# записать срок, подавить автоподъём netifd и запустить таймер паузы.
pb_redial_schedule() {
	local s="$1" reason="$2" fails delay until token pid old_pid old_reason stale=0 n
	case "$reason" in auth | fail) ;; *) return 0 ;; esac
	pb_is_session "$s" || return 0
	old_pid="$(pb_redial_get "$s" REDIAL_PID)"
	old_reason="$(pb_redial_get "$s" REDIAL_REASON)"
	if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
		# таймер уже идёт: повторный hotplug-всплеск той же аварии (ifdown +
		# ifup-failed) срок не сдвигает, но отказ аутентификации продлевает
		# паузу до redial_auth_holdoff — тогда прежний таймер снимаем
		if [ "$reason" = auth ] && [ "$old_reason" != auth ]; then
			kill "$old_pid" 2>/dev/null
		else
			return 0
		fi
	fi
	fails="$(pb_redial_get "$s" REDIAL_FAILS)"
	case "$fails" in ''|*[!0-9]*) fails=0 ;; esac
	fails=$((fails + 1))
	# пауза считается от начального holdoff СЕССИИ (карта S16: сдвиг между
	# сессиями при одновременном обрыве), а не от общей настройки
	if [ "$reason" = auth ] && pb_stale_suspect "$s"; then
		# Карта S18: отказ сразу после обрыва канала, а креды — те же, с
		# которыми сессия только что работала. Скорее всего BRAS ещё держит
		# старую сессию (PADT при флапе не дошёл): обычные 600 с растянули бы
		# простой, начинаем с redial_stale_holdoff и удваиваем до auth-паузы.
		n="$(pb_stale_get "$s" STALE_N)"
		case "$n" in '' | *[!0-9]*) n=0 ;; esac
		n=$((n + 1))
		delay="$(pb_stale_delay "$s" "$n")"
		stale=1
		pb_stale_write "$s" "$(pb_stale_get "$s" STALE_BROKE_AT)" \
			"$(pb_stale_get "$s" STALE_CREDS)" "$n"
	else
		delay="$(pb_redial_delay "$reason" "$fails" "$(pb_redial_base "$s" "$reason")")"
	fi
	until=$(( $(date +%s) + delay ))
	token="$(date +%s)-$$"
	mkdir -p "$PB_STATE_DIR"
	pb_kv_write "$(pb_redial_file "$s")" REDIAL_FAILS "$fails" REDIAL_REASON "$reason" \
		REDIAL_DELAY "$delay" REDIAL_UNTIL "$until" REDIAL_TOKEN "$token"
	# до срока повтор не набираем: иначе netifd (autostart=1) наберёт немедленно
	pb_run_ifdown "$s"
	(
		sleep "$delay"
		pb_redial_fire "$s" "$token"
	) >/dev/null 2>&1 &
	pid=$!
	pb_kv_write "$(pb_redial_file "$s")" REDIAL_FAILS "$fails" REDIAL_REASON "$reason" \
		REDIAL_DELAY "$delay" REDIAL_UNTIL "$until" REDIAL_TOKEN "$token" REDIAL_PID "$pid"
	if [ "$stale" = 1 ]; then
		pb_log "сессия $s: отказ аутентификации после обрыва канала — короткая пауза $delay с (подозрение на залипшую сессию BRAS, попытка $n)"
	else
		pb_log "сессия $s: пауза $delay с перед повтором ($reason, попытка $fails)"
	fi
	return 0
}

# pb_redial_fire <сессия> <токен> — пауза истекла: поднять сессию заново.
# Запускается таймером-подоболочкой из pb_redial_schedule (та наследует
# определения функций и окружение движка).
pb_redial_fire() {
	local s="$1" token="$2" now until fails reason
	# назначение могло быть снято или заменено (сессию выключили, подняли вручную)
	[ "$(pb_redial_get "$s" REDIAL_TOKEN)" = "$token" ] || return 0
	now="$(date +%s)"
	until="$(pb_redial_get "$s" REDIAL_UNTIL)"
	[ -n "$until" ] && [ "$now" -ge "$until" ] || return 0
	if ! pb_is_session "$s"; then
		pb_redial_cancel "$s"
		return 0
	fi
	# счётчик неудач сохраняем: если и эта попытка провалится, пауза удвоится,
	# а обнулит его только успешный подъём (pb_session_up → pb_redial_reset)
	fails="$(pb_redial_get "$s" REDIAL_FAILS)"
	reason="$(pb_redial_get "$s" REDIAL_REASON)"
	pb_kv_write "$(pb_redial_file "$s")" REDIAL_FAILS "$fails" REDIAL_REASON "$reason"
	pb_log "сессия $s: пауза истекла — набор"
	if ! pb_run_ifup "$s"; then
		# вызов netifd не прошёл (например, сеть ещё не поднята или netifd занят):
		# без повтора сессия осталась бы опущенной навсегда
		pb_log "сессия $s: набор не запущен (netifd не принял вызов) — повтор по паузе"
		pb_redial_schedule "$s" fail
	fi
	return 0
}

# pb_redial_cancel <сессия> — снять назначенный повтор (сессию выключили или
# убрали из конфига, движок останавливают, сессия поднялась вручную)
pb_redial_cancel() {
	local f pid until now
	f="$(pb_redial_file "$1")"
	[ -f "$f" ] || return 0
	pid="$(pb_kv_get "$f" REDIAL_PID)"
	until="$(pb_kv_get "$f" REDIAL_UNTIL)"
	now="$(date +%s)"
	# таймер живой только пока срок не наступил: по сроку его процесс уже
	# кончился, и kill по тому же PID мог бы задеть чужой процесс
	if [ -n "$pid" ] && [ -n "$until" ] && [ "$now" -lt "$until" ]; then
		kill "$pid" 2>/dev/null
	fi
	rm -f "$f"
	return 0
}

# pb_redial_reset <сессия> — сессия поднялась: назначение снимается, счётчик
# неудач обнуляется (он живёт в том же файле)
pb_redial_reset() {
	pb_redial_cancel "$1"
}

# --- «залипшая» сессия BRAS после обрыва канала (карта S18) ------------------
# Наблюдение 18.10.2026: после флапа линка (и после перезапуска сессии, когда
# устройство провайдера успело уйти вниз) PADT до BRAS не доходит, BRAS держит
# СТАРУЮ сессию до своего таймаута, а свежую аутентификацию того же логина
# отбивает («уже авторизован»). Движок видел отказ аутентификации и держал
# redial_auth_holdoff (600 с) — простой растягивался с минуты до десяти.
#
# Почему PADT не доходит (ppp-2.5.2):
#   * PADT — ОДИН кадр без повторов: pppd/plugins/pppoe/common.c sendPADT →
#     sendPacket (send(2) без ретрансмиссий; ошибка только пишется в лог
#     «error sending pppoe packet», а строка «Sent PADT» печатается в любом
#     случае — по журналу нельзя судить, ушёл ли кадр);
#   * при мёртвом линке кадр не покидает устройство (нет carrier'а — нечего
#     передавать), а в link_terminated PADT вообще не отправляется, если линия
#     уже повисла: pppd/auth.c:753 «XXX we may not be able to do this if the
#     line has hung up!» (devfd < 0 → channel->disconnect не вызывается).
#
# Почему отказ не отличим от неверного пароля:
#   * код: и «уже авторизован», и неверный пароль приходят как PAP/CHAP-Nak —
#     pppd/upap.c:519 error("PAP authentication failed") → auth_withpeer_fail →
#     EXIT_AUTH_TOPEER_FAILED (19, pppd/pppd.h:112), ppp.sh образа отдаёт в
#     netifd «AUTH_TOPEER_FAILED»; других кодов у этого случая нет;
#   * текст: сообщение BRAS печатается лишь как «Remote message: ...»
#     (pppd-private.h:533 PRINTMSG), оно произвольное (часто пустое) и
#     зависит от вендора — триггером быть не может;
#   * тайминг: Auth-Nak приходит сразу после LCP в обоих случаях.
# Поэтому различаем не отказ, а КОНТЕКСТ: сессия, которая только что работала с
# ЭТИМИ ЖЕ логином/паролем, оборвалась БЕЗ нашего запроса, и повтор отбит по
# аутентификации — значит BRAS, скорее всего, ещё держит старую сессию.
#
# Состояние — /tmp/pppoe-bridge/stale.<сессия>, и оно появляется ТОЛЬКО когда
# работавшая сессия оборвалась не по нашей просьбе:
#   STALE_BROKE_AT — когда это случилось (признак «свежего флапа»);
#   STALE_CREDS    — отпечаток логина/пароля на момент обрыва (md5; сам пароль
#                    в /tmp не пишется): креды, которыми сессия только что
#                    авторизовалась, не могли внезапно стать неверными;
#   STALE_N        — сколько коротких пауз уже выдано по этому разрыву.
# Пауза: base = redial_stale_holdoff + (i−1)×stagger, дальше ×2 до обычной
# auth-паузы сессии (redial_auth_holdoff + (i−1)×stagger) — 60, 120, 240, 480,
# 600, 600…: число дополнительных попыток ограничено, после выхода на
# redial_auth_holdoff поведение прежнее (флуда PAP/CHAP к BRAS не добавляется).
# Успешный подъём (pb_session_up) удаляет файл — подозрение снимается.
pb_stale_file() { printf '%s/stale.%s\n' "$PB_STATE_DIR" "$1"; }

pb_stale_get() {		# $1 — сессия, $2 — ключ → значение (пусто, если нет)
	pb_kv_get "$(pb_stale_file "$1")" "$2"
}

# pb_stale_creds <сессия> → md5 логина и пароля (по одному в строке).
# Нет сессии/кредов — отказ (подозрение тогда не сработает: это безопасная
# сторона, прежние 600 с). Нет md5sum в системе — тоже отказ.
pb_stale_creds() {
	local u='' p='' sum
	{
		IFS="$PB_TAB" read -r _ u p
	} <<EOF
$(pb_sessions | awk -F"$PB_TAB" -v s="$1" '$1 == s { print; exit }')
EOF
	[ -n "$u" ] || [ -n "$p" ] || return 1
	sum="$(printf '%s\n%s\n' "$u" "$p" | md5sum 2>/dev/null | cut -d' ' -f1)"
	[ -n "$sum" ] || return 1
	printf '%s\n' "$sum"
}

# pb_stale_write <сессия> <broke_at> <creds> <n> — переписать файл
pb_stale_write() {
	pb_kv_write "$(pb_stale_file "$1")" STALE_BROKE_AT "$2" STALE_CREDS "$3" STALE_N "$4"
}

# pb_stale_note_up <сессия> — сессия поднялась с адресом: креды прошли
# аутентификацию, подозрений больше нет.
pb_stale_note_up() {
	pb_is_session "$1" || return 0
	rm -f "$(pb_stale_file "$1")"
	return 0
}

# pb_stale_note_break <сессия> — сессия РАБОТАЛА (был адрес) и упала. Поводом
# считаем только НЕнаш разрыв: USER_REQUEST (админ/apply/наш собственный ifdown)
# и отказ аутентификации сами по себе обрывом канала не являются.
pb_stale_note_break() {
	local s="$1" creds
	pb_is_session "$s" || return 0
	case "$(pb_redial_reason "$s")" in
	fail) ;;
	*) return 0 ;;
	esac
	# отпечаток кредов — те, с которыми сессия только что работала
	creds="$(pb_stale_creds "$s")" || return 0
	pb_stale_write "$s" "$(date +%s)" "$creds" 0
	return 0
}

# pb_stale_suspect <сессия> → 0, если отказ аутентификации похож на залипшую
# сессию BRAS: обрыв свежий (не старше redial_stale_window), а креды с момента
# обрыва не менялись.
pb_stale_suspect() {
	local s="$1" f broke creds now window
	f="$(pb_stale_file "$s")"
	[ -f "$f" ] || return 1
	broke="$(pb_kv_get "$f" STALE_BROKE_AT)"
	creds="$(pb_kv_get "$f" STALE_CREDS)"
	[ -n "$broke" ] && [ -n "$creds" ] || return 1
	case "$broke" in *[!0-9]*) return 1 ;; esac
	window="${PB_REDIAL_STALE_WINDOW:-$PB_DEF_REDIAL_STALE_WINDOW}"
	now="$(date +%s)"
	[ "$now" -ge "$broke" ] || return 1
	[ $((now - broke)) -le "$window" ] || return 1
	[ "$(pb_stale_creds "$s")" = "$creds" ] || return 1
	return 0
}

# pb_stale_delay <сессия> <номер короткой паузы> → пауза, с.
# base = redial_stale_holdoff + (i−1)×stagger; рост ×2, но не больше обычной
# auth-паузы этой сессии — на ней лестница заканчивается (прежнее поведение).
pb_stale_delay() {
	local s="$1" n="$2" idx base cap d
	idx="$(pb_session_index "$s" 2>/dev/null)" || idx=1
	case "$idx" in '' | *[!0-9]*) idx=1 ;; esac
	base=$((${PB_REDIAL_STALE_HOLDOFF:-$PB_DEF_REDIAL_STALE_HOLDOFF} + (idx - 1) * PB_REDIAL_STAGGER))
	cap=$((${PB_REDIAL_AUTH_HOLDOFF:-$PB_DEF_REDIAL_AUTH_HOLDOFF} + (idx - 1) * PB_REDIAL_STAGGER))
	d="$base"
	while [ "$n" -gt 1 ] && [ "$d" -lt "$cap" ]; do
		d=$((d * 2))
		n=$((n - 1))
	done
	[ "$d" -le "$cap" ] || d="$cap"
	printf '%s\n' "$d"
}

# pb_pause_note <сессия> → пометка к паузе для status/doctor: пауза выдана по
# подозрению на залипшую сессию BRAS, а не по неверному паролю (пусто, если
# повод обычный).
pb_pause_note() {
	local n
	n="$(pb_stale_get "$1" STALE_N)"
	case "$n" in '' | 0 | *[!0-9]*) return 0 ;; esac
	printf ' [отказ после обрыва канала: возможна залипшая сессия BRAS, короткая пауза]'
}

# --- релей PPPoE LAN↔WAN (карта S6) -----------------------------------------
# Клиенты за клиентским мостом поднимают СВОИ PPPoE-сессии с оператором
# (параллельно с сессиями устройства, S2). Механизм — штатный демон pppoe-relay
# пакета rp-pppoe-relay (RFC 2516 relay agent): он принимает discovery-кадры
# клиентов на клиентском мосту (они адресованы MAC моста) и пересылает их на
# порт провайдера, добавив тег Relay-Session-Id со MAC клиента, а ответы AC
# (PADO/PADS) возвращает нужному клиенту. Разбор исходников rp-pppoe 4.0
# (src/relay.c) — почему соседство с нашими pppd безопасно:
#   * кадры, пришедшие со стороны провайдера (наш eth0 = «серверная» сторона),
#     обрабатываются только для интерфейсов с clientOK: наш PADI/PADR, уйдя в
#     эфир широковещательно, попадает и в сокет релея, но релей отвечает
#     «PADI packet ... not permitted» и роняет кадр — в сеть ничего не уходит;
#   * PADO/PADS без тега Relay-Session-Id (ответы нашему pppd) отбрасываются;
#   * session-кадры (0x8864) ищутся в хэше релея по (MAC, session-id) и при
#     промахе молча роняются — в исходнике это отмечено комментарием «Someone
#     could be running the client and the relay on the same box»;
#   * релей ведёт СВОЙ диапазон session-id и подменяет MAC: для BRAS клиентские
#     сессии выглядят как сессии MAC устройства, для клиента AC — MAC моста
#     (ограничение механизма, не прозрачного моста; см. docs/pppoe-relay.md §6).
# Устройства релею передаются ИМЕНАМИ интерфейсов netifd: штатный
# /etc/init.d/pppoe-relay (procd) разрешает их через network_get_physdev.

# pb_relay_section_value <ключ> → значение опции секции relay (пусто, если нет)
pb_relay_section_value() {
	pb_cfg_dump | awk -F"$PB_TAB" -v k="$1" '
		$1 == "relay" && $3 ~ ("^" k "=") { sub("^" k "=", "", $3); print $3; exit }'
}

# pb_uint_relay <ключ> <по умолчанию> <мин> <макс> — целое из секции relay.
# Отсутствующая опция — молча умолчание; в лог идёт только некорректное значение
# (иначе каждая правка конфига писала бы в syslog строку про каждую умолчание).
pb_uint_relay() {
	local v
	v="$(pb_relay_section_value "$1")"
	if pb_valid_uint "$v" "$3" "$4"; then
		printf '%s\n' "$v"
	else
		[ -n "$v" ] && pb_log "relay.$1 '$v' вне $3..$4 — беру $2"
		printf '%s\n' "$2"
	fi
}

# pb_relay_macs → разрешённые MAC клиентов релея (по одному в строке, нижний
# регистр, без повторов и мусора). Пусто = релей обслуживает всех клиентов LAN.
pb_relay_macs() {
	pb_cfg_dump | awk -F"$PB_TAB" \
		'$1 == "relay" && $3 ~ /^mac=/ { sub(/^mac=/, "", $3); print tolower($3) }' |
	pb_filter_relay_macs
}

pb_filter_relay_macs() {
	local mac used='' u
	while IFS= read -r mac; do
		[ -n "$mac" ] || continue
		if ! pb_valid_mac "$mac"; then
			pb_log "relay: '$mac' — не MAC-адрес, пропущен"
			continue
		fi
		for u in $used; do
			[ "$u" = "$mac" ] && { mac=''; break; }
		done
		[ -n "$mac" ] || continue
		used="$used $mac"
		printf '%s\n' "$mac"
	done
}

# pb_relay_load — параметры релея из config relay (+ умолчания settings)
pb_relay_load() {
	local v
	pb_load_settings
	# Семантика как у pb_setting/config_get_bool: явное значение важнее умолчания
	# (0/no/false/off — выключено, всё прочее — включено), умолчание движка
	# применяется только к ОТСУТСТВУЮЩЕЙ опции. Различать «нет опции» и «опция
	# есть» здесь обязательно: раньше ветка «всё прочее» отдавала умолчание, и
	# при PB_DEF_RELAY_ENABLED=0 (карта S9) явное enabled='1' перестало включать
	# релей — сторож его не заметил бы, тесты движка это и поймали.
	v="$(pb_relay_section_value enabled)"
	case "$v" in
	'') PB_RELAY_ENABLED="$PB_DEF_RELAY_ENABLED" ;;
	0 | no | false | off) PB_RELAY_ENABLED=0 ;;
	*) PB_RELAY_ENABLED=1 ;;
	esac
	# wan_if/lan_if по умолчанию берутся из settings.wan_device/lan_device:
	# админ, сменивший порт провайдера, не должен править ещё одну опцию
	v="$(pb_relay_section_value wan_if)"
	if [ -z "$v" ]; then
		PB_RELAY_WAN="$PB_WAN_DEV"
	elif pb_valid_dev "$v"; then
		PB_RELAY_WAN="$v"
	else
		pb_log "relay.wan_if '$v' некорректен — беру $PB_WAN_DEV"
		PB_RELAY_WAN="$PB_WAN_DEV"
	fi
	v="$(pb_relay_section_value lan_if)"
	if [ -z "$v" ]; then
		PB_RELAY_LAN="$PB_LAN_DEV"
	elif pb_valid_dev "$v"; then
		PB_RELAY_LAN="$v"
	else
		pb_log "relay.lan_if '$v' некорректен — беру $PB_LAN_DEV"
		PB_RELAY_LAN="$PB_LAN_DEV"
	fi
	PB_RELAY_MAXSESSIONS="$(pb_uint_relay maxsessions "$PB_DEF_RELAY_MAXSESSIONS" 1 65534)"
	# 0 у pppoe-relay — это НАСТОЯЩЕЕ «нет таймаута»: при IdleTimeout=0 не
	# заводится будильник (`if (IdleTimeout) alarm(1)`, relay.c:337), Epoch не
	# идёт и чистильщик не зовётся (`if (IdleTimeout) cleanSessions()`,
	# relay.c:787) — таблица сессий не чистится вовсе. Сессии клиентов,
	# исчезнувших без PADT (выдернутый кабель), копятся до maxsessions, после
	# чего релей отвечает новым клиентам PADS с ошибкой (само-DoS), а память
	# съедается. Поэтому нуль заменяем умолчанием: минимум 30 с,
	# см. docs/pppoe-relay.md §3
	PB_RELAY_TIMEOUT="$(pb_uint_relay timeout "$PB_DEF_RELAY_TIMEOUT" 30 86400)"
	PB_RELAY_MACS="$(pb_relay_macs | tr '\n' ' ')"
	# Интерфейсы netifd, которым принадлежат устройства: их имена нужны
	# штатному init-скрипту пакета, а сами имена — для реакции на события сети
	PB_RELAY_IF_WAN="$(pb_iface_for_dev "$PB_RELAY_WAN")"
	PB_RELAY_IF_LAN="$(pb_iface_for_dev "$PB_RELAY_LAN")"
}

# pb_relay_iface_event <имя интерфейса netifd> — 0, если это интерфейс порта
# релея: сеть пересоздала устройство, к которому привязаны сокеты pppoe-relay,
# и релей надо вернуть к конфигурации (сервис перезапустит procd).
pb_relay_iface_event() {
	[ -n "$1" ] || return 1
	pb_relay_load
	[ "$1" = "${PB_RELAY_IF_WAN:-}" ] || [ "$1" = "${PB_RELAY_IF_LAN:-}" ]
}

# pb_iface_for_dev <устройство> → имя интерфейса netifd, владеющего устройством.
# Нужно потому, что штатный /etc/init.d/pppoe-relay получает устройства через
# network_get_physdev device <интерфейс>: сырое 'eth0' он не понимает.
pb_iface_for_dev() {
	pb_run_uci -q show network 2>/dev/null | awk -F= -v d="$1" -v q="'" '
		$1 ~ /\.(device|ifname)$/ {
			n = $1
			sub(/^network\./, "", n)
			sub(/\.(device|ifname)$/, "", n)
			v = $2
			gsub(q, "", v)
			if (v == d) { print n; exit }
		}'
}

# pb_relay_gen_conf — разложить config relay из /etc/config/pppoe-bridge в
# /etc/config/pppoe (схема пакета rp-pppoe-relay: config pppoe_relay). Возвращает
# 0, если конфигурация изменилась (вызывающий перезапускает сервис), иначе 1.
# Свою секцию помечаем $PB_SECTION_MARK: чужую (созданную руками) не трогаем.
pb_relay_gen_conf() {
	local sec="$PB_RELAY_SECTION" changed=0 have cur if_wan if_lan
	pb_relay_load
	have="$(pb_uci_get "$PB_RELAY_CONF.$sec")"
	if [ -n "$have" ] && [ "$(pb_uci_get "$PB_RELAY_CONF.$sec.$PB_SECTION_MARK")" != 1 ]; then
		pb_log "$PB_RELAY_CONF.$sec существует и не помечена движком ($PB_SECTION_MARK) — не трогаю"
		return 1
	fi
	if [ "$PB_RELAY_ENABLED" != 1 ]; then
		[ -n "$have" ] || return 1
		pb_run_uci -q delete "$PB_RELAY_CONF.$sec" || return 1
		pb_run_uci commit "$PB_RELAY_CONF" || return 1
		pb_log "relay: выключен (relay.enabled=0) — секция снята из /etc/config/$PB_RELAY_CONF"
		return 0
	fi
	# Разрешение устройств: без пары интерфейсов netifd релей не поднимется —
	# говорим об этом в лог сами (штатный init-скрипт молча пропускает секцию)
	if_wan="${PB_RELAY_IF_WAN:-}"
	if_lan="${PB_RELAY_IF_LAN:-}"
	if [ -z "$if_wan" ] || [ -z "$if_lan" ]; then
		pb_log "relay: нет интерфейса netifd для $PB_RELAY_WAN/$PB_RELAY_LAN — релей не настраиваю (docs/pppoe-relay.md §2)"
		return 1
	fi
	if [ -z "$have" ]; then
		pb_run_uci set "$PB_RELAY_CONF.$sec=pppoe_relay" || return 1
		changed=1
	fi
	[ "$(pb_uci_set_diff "$PB_RELAY_CONF.$sec.$PB_SECTION_MARK" 1)" = 1 ] && changed=1
	[ "$(pb_uci_set_diff "$PB_RELAY_CONF.$sec.enabled" 1)" = 1 ] && changed=1
	[ "$(pb_uci_set_diff "$PB_RELAY_CONF.$sec.maxsessions" "$PB_RELAY_MAXSESSIONS")" = 1 ] && changed=1
	[ "$(pb_uci_set_diff "$PB_RELAY_CONF.$sec.timeout" "$PB_RELAY_TIMEOUT")" = 1 ] && changed=1
	cur="$(pb_uci_get "$PB_RELAY_CONF.$sec.server_interface")"
	if [ "$cur" != "$if_wan" ]; then
		pb_run_uci -q delete "$PB_RELAY_CONF.$sec.server_interface"
		pb_run_uci add_list "$PB_RELAY_CONF.$sec.server_interface=$if_wan" || return 1
		changed=1
	fi
	cur="$(pb_uci_get "$PB_RELAY_CONF.$sec.client_interface")"
	if [ "$cur" != "$if_lan" ]; then
		pb_run_uci -q delete "$PB_RELAY_CONF.$sec.client_interface"
		pb_run_uci add_list "$PB_RELAY_CONF.$sec.client_interface=$if_lan" || return 1
		changed=1
	fi
	[ "$changed" = 1 ] || return 1
	pb_run_uci commit "$PB_RELAY_CONF" || return 1
	pb_log "relay: конфигурация обновлена ($PB_RELAY_WAN→$if_wan, $PB_RELAY_LAN→$if_lan, сессий до $PB_RELAY_MAXSESSIONS, простой ${PB_RELAY_TIMEOUT}s)"
	return 0
}

# --- ACL релея (список разрешённых MAC) -------------------------------------
# Кадры клиента (discovery 0x8863 и session 0x8864) адресованы MAC клиентского
# моста, то есть доставляются ядром ЛОКАЛЬНО — их и читает AF_PACKET-сокет
# pppoe-relay. Цепочка input bridge-семейства исполняется до этой доставки
# (net/bridge/br_input.c: br_pass_frame_up → NF_BR_LOCAL_IN), поэтому drop по
# source MAC отсекает чужие кадры до релея и не трогает ни пересылку кадров
# между портами моста (forward), ни прочие ethertype. Проверено на ядре 6.12 в
# netns — tests/relay-netns-test.sh. Таблица живёт только при непустом
# relay.mac; при пустом списке (все клиенты) снимается.

# pb_relay_acl_clear — снять таблицу ACL. Отдельное удаление уместно только
# для состояний «релей выключен», «список MAC пуст» и полной остановки
# движка: в рабочем пути таблица не удаляется, иначе между удалением и
# созданием релей на мгновение остался бы совсем без фильтра (находка М2
# ревью t_4c79a06f).
pb_relay_acl_clear() {
	# delete может вернуть ошибку «таблицы нет» — это и есть нужное состояние
	pb_run_nft delete table bridge "$PB_RELAY_NFT_TABLE" 2>/dev/null
	return 0
}

# pb_relay_acl_apply — поставить ACL по текущему списку relay.mac.
# Переприменение — ОДНА транзакция `nft -f`: объявление таблицы и цепочки,
# flush chain и правило. Окна «таблица уже снята, правило ещё не вставлено»
# нет, дублей правил нет, а неудавшийся батч не меняет состояние ядра —
# прежний ACL продолжает работать (проверено на живом nft,
# tests/relay-netns-test.sh, шаг 6).
pb_relay_acl_apply() {
	local mac macs='' rc=0
	pb_relay_load
	if [ "$PB_RELAY_ENABLED" != 1 ]; then
		pb_relay_acl_clear
		return 0
	fi
	for mac in $PB_RELAY_MACS; do
		if [ -z "$macs" ]; then macs="$mac"; else macs="$macs, $mac"; fi
	done
	if [ -z "$macs" ]; then
		pb_relay_acl_clear
		return 0
	fi
	{
		printf 'table bridge %s\n' "$PB_RELAY_NFT_TABLE"
		printf 'chain bridge %s input {\n' "$PB_RELAY_NFT_TABLE"
		printf '%stype filter hook input priority filter; policy accept;\n' "$PB_TAB"
		printf '}\n'
		printf 'flush chain bridge %s input\n' "$PB_RELAY_NFT_TABLE"
		printf 'add rule bridge %s input ether type { %s, %s } ether saddr != { %s } drop\n' \
			"$PB_RELAY_NFT_TABLE" "$PB_RELAY_ETH_DISC" "$PB_RELAY_ETH_SESS" "$macs"
	} | pb_run_nft -f - || rc=1
	if [ "$rc" = 1 ]; then
		pb_log "relay: ACL не применён (nft или bridge-семейство недоступны) — релей обслуживать клиентов не будет"
		return 1
	fi
	pb_log "relay: разрешены только MAC $macs"
	return 0
}

# --- сторож односторонности релея на WAN-порту (карта S9) -------------------
# Требование карты: релей обслуживает ТОЛЬКО сессии, инициированные с LAN, и не
# трогает чужой PPPoE на общем WAN-сегменте (безопасность сосуществования;
# живая приёмка 15.10.2026, причина тогдашней поломки чужого клиента НЕ
# доказана — см. комментарий к PB_DEF_RELAY_ENABLED).
# Штатный rp-pppoe-relay кадры чужого MAC со стороны провайдера не пересылает —
# их роняют ролевые проверки (clientOK/acOK) и проверка адресата (relay.c:986,
# 1079, 1109, 1195, 1313, 1341). Но ВИДИТ он их все: AF_PACKET-сокет получает
# копию любого кадра порта, независимо от адресата. Значит «чужой PPPoE не
# тронут» держится на логике библиотеки, а не на ядре, и ломается от любой
# ошибки в ней. Пример пути, который в лаборатории пришлось закрывать
# специально: чужой PADO с тегом Relay-Session-Id, где ifIndex указывает на наш
# клиентский интерфейс, проходит проверку relay.c:1145-1158 и переадресуется в
# LAN (проверка тега не знает, чей это тег). Сторож убирает сам класс: чужой
# кадр до сокета демона не доходит, значит никакая проверка внутри него уже не
# важна.
#
# Сторож делает свойство структурным: таблица netdev-семейства с хуком ingress
# на порту провайдера. К локальному стеку (сокеты релея и pppd движка) проходят
# только discovery/session-кадры, адресованные MAC самого порта, — то есть
# ответы AC нашим сессиям (релей подменяет MAC источника на MAC порта,
# relay.c:1052/1168/1284, поэтому ответы BRAS приходят на MAC порта). Всё
# остальное — чужие PADI/PADO/PADR/PADS и session-кадры чужого MAC — до сокета
# релея не доходит вовсе.
#
# Почему пропуск по MAC порта ничего не отсекает у нас: ни pppd движка
# (ppp-2.5.2 pppd/plugins/pppoe/discovery.c:116 — «h_dest != myEth → игнор»),
# ни сам релей (relay.c:882, 944, 1109, 1225, 1341) кадры с чужим адресатом не
# принимают. Ответы AC всегда адресованы этому MAC.
#
# Почему хук ingress (и почему его достаточно), а не output/egress: хук ingress
# ядро исполняет до доставки кадра сокетам с конкретным ethertype
# (net/core/dev.c: `nf_ingress()` вызывается до разбора ptype_base; AF_PACKET с
# ETH_P_ALL видит кадр раньше и сторожем не отсекается — это осознанно, дамп
# сегмента должен оставаться возможным). Проверено на живом ядре 6.12 —
# tests/relay-wan-netns-test.sh. Кольца egress в образе нет вовсе: ядра собраны
# без CONFIG_NETFILTER_EGRESS (nf_register_net_hook вернул бы -EOPNOTSUPP), и
# оно не нужно — исходящий поток релея всегда наш: source = MAC порта.
#
# MAC берётся из sysfs в момент применения; устройство ещё не появилось или MAC
# иной, чем у правила, — сторож не считается поставленным (fail-closed), а
# смену MAC порта ловит hotplug lan/wan (pb_relay_iface_event → pb_relay_apply)
# и переставляет правило. Отказ любого из фильтров — не релеить никого.
#
# Spoof-сессии (карта S10): PPPoE-кадры такой сессии адресованы НЕ порту, а
# MAC клиента (macvlan pvmacN), и хук ingress на порту исполняется для них
# раньше доставки сокетам. Поэтому MAC всех spoof-сессий входят в набор
# «пропускать»: `ether daddr != { <порт>, <spoof1>, … } drop`. Набор строится
# по тому же плану (pb_spoof_macs), что и macvlan-устройства, и переставляется
# при каждом применении релея — то есть при reload движка (правка привязок)
# и на событиях сети. Без этого включённый релей рвал бы spoof-сессии.

# pb_relay_wan_mac — MAC порта провайдера (нижний регистр). Пусто/не MAC —
# «устройства нет»: сторож поставить нельзя, вызывающий из этого делает вывод.
pb_relay_wan_mac() {
	pb_iface_mac "$PB_RELAY_WAN"
}

# pb_relay_wan_guard_clear — снять таблицу сторожа. Отдельное удаление уместно
# только для состояний «релей выключен» и полной остановки движка: в рабочем
# пути таблица не удаляется (нет окна «сторож снят, правило ещё не встало»).
pb_relay_wan_guard_clear() {
	# delete может вернуть ошибку «таблицы нет» — это и есть нужное состояние
	pb_run_nft delete table netdev "$PB_RELAY_GUARD_TABLE" 2>/dev/null
	return 0
}

# pb_relay_wan_guard_apply — поставить сторож на порт провайдера.
# Переприменение — ОДНА транзакция `nft -f` (объявление таблицы и цепочки,
# flush chain и правило): нет ни окна «таблица снята, правило не встало», ни
# дублей правил, а неудавшийся батч не меняет состояние ядра.
# Возвращает 0, если сторож стоит (или релей выключен и таблица снята), 1 —
# если сторож поставить не удалось: вызывающий обязан не пускать релей в работу.
pb_relay_wan_guard_apply() {
	local mac rc=0 sm macs=''
	pb_relay_load
	if [ "$PB_RELAY_ENABLED" != 1 ]; then
		pb_relay_wan_guard_clear
		return 0
	fi
	mac="$(pb_relay_wan_mac)" || mac=''
	if [ -z "$mac" ]; then
		pb_log "relay: у $PB_RELAY_WAN нет MAC ($PB_IFACE_DIR/$PB_RELAY_WAN/address) — сторож односторонности не поставлен, релей обслуживать клиентов не будет"
		return 1
	fi
	# MAC spoof-сессий (карта S10): их PPPoE-кадры адресованы MAC клиента, а не
	# порту — ответы BRAS должны доходить до macvlan. Набор строится по тому же
	# плану, что и устройства, поэтому сторож и macvlan не расходятся.
	for sm in $(pb_spoof_macs); do
		[ "$sm" = "$mac" ] && continue
		[ -z "$macs" ] && macs="$mac, $sm" || macs="$macs, $sm"
	done
	{
		printf 'table netdev %s\n' "$PB_RELAY_GUARD_TABLE"
		printf 'chain netdev %s %s {\n' "$PB_RELAY_GUARD_TABLE" "$PB_RELAY_GUARD_CHAIN"
		printf '%stype filter hook ingress device "%s" priority filter; policy accept;\n' \
			"$PB_TAB" "$PB_RELAY_WAN"
		printf '}\n'
		printf 'flush chain netdev %s %s\n' "$PB_RELAY_GUARD_TABLE" "$PB_RELAY_GUARD_CHAIN"
		if [ -n "$macs" ]; then
			printf 'add rule netdev %s %s ether type { %s, %s } ether daddr != { %s } drop\n' \
				"$PB_RELAY_GUARD_TABLE" "$PB_RELAY_GUARD_CHAIN" \
				"$PB_RELAY_ETH_DISC" "$PB_RELAY_ETH_SESS" "$macs"
		else
			printf 'add rule netdev %s %s ether type { %s, %s } ether daddr != %s drop\n' \
				"$PB_RELAY_GUARD_TABLE" "$PB_RELAY_GUARD_CHAIN" \
				"$PB_RELAY_ETH_DISC" "$PB_RELAY_ETH_SESS" "$mac"
		fi
	} | pb_run_nft -f - || rc=1
	if [ "$rc" = 1 ]; then
		pb_log "relay: сторож односторонности не применён (nft или netdev-семейство недоступны) — релей обслуживать клиентов не будет"
		return 1
	fi
	pb_log "relay: чужой PPPoE на $PB_RELAY_WAN отсекается (netdev ingress: проходят только кадры на MAC ${macs:-$mac})"
	return 0
}

# pb_relay_disarm — снять свою (помеченную движком) секцию релея из
# /etc/config/pppoe. Пока секции нет, штатный /etc/init.d/pppoe-relay (S50) не
# поднимет демон — это и есть нужное состояние при отказе ACL или сторожа WAN.
# Чужую секцию (без метки движка) не трогаем и оставляем как есть.
pb_relay_disarm() {
	local sec="$PB_RELAY_SECTION"
	[ "$(pb_uci_get "$PB_RELAY_CONF.$sec.$PB_SECTION_MARK")" = 1 ] || return 0
	pb_run_uci -q delete "$PB_RELAY_CONF.$sec" || return 1
	pb_run_uci commit "$PB_RELAY_CONF" || return 1
	pb_log "relay: фильтр не встал — секция снята из /etc/config/$PB_RELAY_CONF (штатный init релей не поднимет), см. docs/pppoe-relay.md §4"
	return 0
}

# pb_relay_boot — boot-путь релея (S18): разложить config relay в
# /etc/config/pppoe И поставить фильтры (сторож односторонности на порту
# провайдера и ACL клиентского моста) до того, как штатный init пакета (S50)
# поднимет демон. Раньше ACL ставился только в pb_relay_apply (первое
# lan/wan-событие), а «ifup lan» против «S50» не упорядочен: на каждой
# загрузке оставалось окно, в котором демон при непустом relay.mac обслуживал
# ВСЕХ клиентов (находка Ф1 ревью t_4c79a06f). Сервис отсюда не запускаем:
# устройства (eth0/br-lan) появятся только после network (S20) — старт дело
# S50 и hotplug.
pb_relay_boot() {
	pb_relay_load
	pb_relay_gen_conf
	# порядок как в pb_relay_apply: сначала сторож WAN, потом ACL — релей ни
	# мгновения не должен работать без обоих фильтров
	if pb_relay_wan_guard_apply && pb_relay_acl_apply; then
		return 0
	fi
	# фильтр не встал: fail-closed обязан срабатывать уже на загрузке, а не
	# постфактум на первом событии сети — секции нет, значит S50 демон не
	# поднимает вовсе
	pb_relay_disarm || pb_log "relay: не удалось снять секцию из /etc/config/$PB_RELAY_CONF — до первого apply релей может подняться без фильтров"
	return 0
}

# pb_relay_apply — привести релей к конфигурации: переложить config relay в
# /etc/config/pppoe, поставить фильтры (сначала — чтобы релей ни мгновения не
# работал без ограничений: сторож WAN, затем ACL клиентского моста) и применить
# это сервисом (procd сам перезапускает инстанс, если командная строка
# изменилась, и не трогает неизменившийся).
# Отказ любого фильтра (fail-closed) виден по коду возврата: 1 — релей не
# обслуживает никого, секция из /etc/config/pppoe снята (находка М3 ревью
# t_4c79a06f; сторож WAN добавлен картой S9).
pb_relay_apply() {
	local changed=0 aclfail=0
	pb_relay_load
	pb_relay_gen_conf && changed=1
	pb_relay_wan_guard_apply || aclfail=1
	pb_relay_acl_apply || aclfail=1
	if [ "$PB_RELAY_ENABLED" != 1 ]; then
		pb_svc_relay stop >/dev/null 2>&1
		return 0
	fi
	if [ "$aclfail" = 1 ]; then
		# фильтр не встал: не обслуживаем никого (fail-closed). Мало погасить
		# сервис — снимаем ещё и секцию: иначе её поднимет штатный init пакета
		# (S50), если он ещё впереди, и релей работал бы без ограничений до
		# следующего события сети.
		pb_svc_relay stop >/dev/null 2>&1
		pb_relay_disarm
		return 1
	fi
	if [ ! -x "$PB_RELAY_SVC" ]; then
		# пакет rp-pppoe-relay не установлен: без этой строки релей «молча нет»
		pb_log "relay: нет сервиса $PB_RELAY_SVC (пакет rp-pppoe-relay не в образе) — релей не запущен"
		return 0
	fi
	if [ "$changed" = 1 ]; then
		pb_svc_relay reload >/dev/null 2>&1 || pb_svc_relay start >/dev/null 2>&1
	else
		# конфигурация не менялась: сервис поднимает загрузка (S50) или он
		# уже работает; лишний reload холостой (procd сверяет инстанс)
		pb_svc_relay running >/dev/null 2>&1 || pb_svc_relay start >/dev/null 2>&1
	fi
	return 0
}

pb_relay_status() {
	local st gmac sm gmacs=''
	pb_relay_load
	if [ "$PB_RELAY_ENABLED" = 1 ]; then
		st="включён"
	else
		st="выключен"
	fi
	echo "релей PPPoE (S6): $st  порт провайдера: $PB_RELAY_WAN  клиентский мост: $PB_RELAY_LAN"
	echo "  интерфейсы netifd: server='${PB_RELAY_IF_WAN:-нет}' client='${PB_RELAY_IF_LAN:-нет}'  сервис: $PB_RELAY_SVC"
	echo "  maxsessions: $PB_RELAY_MAXSESSIONS  timeout: ${PB_RELAY_TIMEOUT}s  ACL: ${PB_RELAY_MACS:-нет (все клиенты LAN)}"
	gmac="$(pb_relay_wan_mac)" || gmac=''
	if [ -n "$gmac" ]; then
		# spoof-MAC (карта S10) тоже проходят сторож: их PPPoE-кадры адресованы
		# MAC клиента, а не порту
		for sm in $(pb_spoof_macs); do
			[ "$sm" = "$gmac" ] && continue
			[ -z "$gmacs" ] && gmacs="$gmac, $sm" || gmacs="$gmacs, $sm"
		done
		echo "  сторож WAN (односторонность): netdev ingress на $PB_RELAY_WAN, проходят только кадры на MAC ${gmacs:-$gmac}"
	else
		echo "  сторож WAN (односторонность): нет MAC $PB_IFACE_DIR/$PB_RELAY_WAN/address — с таким устройством релей обслуживать никого не будет"
	fi
	if [ "$PB_RELAY_ENABLED" = 1 ]; then
		echo "  состояние сервиса: $(pb_svc_relay running 2>&1 | head -n1)"
	fi
	return 0
}

# --- применение всех сессий (boot/reload) -----------------------------------
# Порядок важен: сначала снимаем состояние сессий, которых больше нет в конфиге
# (они освобождают свои pref/table), и только потом переподнимаем выживших —
# иначе cleanup снёс бы их НОВЫЕ правила/маршруты по старым pref/table (Ф3).
pb_apply_all() {
	local s
	pb_cleanup_stale
	for s in $(pb_session_names); do
		if pb_iface_exists "pppoe-$s"; then
			pb_session_up "$s" "pppoe-$s"
		elif [ -f "$(pb_redial_file "$s")" ]; then
			# сессия ждёт своей паузы, а админ применил конфигурацию: считаем
			# это просьбой «набирай сейчас» (пароль исправлен, спайк прошёл)
			pb_redial_reset "$s"
			pb_log "сессия $s: пауза снята — набор по apply/reload"
			pb_run_ifup "$s"
		fi
	done
	pb_apply_dnsmasq
	pb_nft_apply
	return 0
}

# Снять состояние сессий, которых больше нет среди включённых (и spoof-сессий,
# которые перестали подниматься: привязку сняли — «ждёт привязки», или
# валидация отказала: секции сети у них уже нет, правила и адрес надо убрать).
pb_cleanup_stale() {
	local f s
	for f in "$PB_STATE_DIR"/session.*; do
		[ -f "$f" ] || continue
		s="${f##*/session.}"
		pb_session_wanted "$s" || pb_session_down "$s"
	done
}

# --- генерация конфигурации (init.d boot/reload) ----------------------------
# Загрузка (init.d boot, S18) — ТОЛЬКО раскладка конфигурации: netifd (S20) и
# firewall ещё не подняты, перезагружать их нечего (и вредно — reload несуществующего
# сервиса), а сессии netifd поднимет по свежему /etc/config/network сам. Релей —
# pb_relay_boot: секция /etc/config/pppoe и ACL встают до S50, демон пакета
# стартует уже с фильтром. Тот же порядок у /etc/uci-defaults/80-pppoe-bridge.
pb_boot_config() {
	pb_load_settings
	pb_gen_network
	pb_gen_firewall
	pb_relay_boot
	return 0
}

pb_reload_config() {
	local s reset_list want_if
	pb_load_settings
	mkdir -p "$PB_STATE_DIR"
	# MAC клиента на WAN (карта S10): MAC macvlan на живом ppp-линке не
	# меняется, а netifd пересоздаёт устройство уже после перезагрузки сети.
	# Поэтому сессии, у которых устройство или MAC разойдутся с планом,
	# опускаем ДО перегенерации и поднимаем ПОСЛЕ. Оба пути правки (LuCI
	# «Save & Apply» через procd-триггер и vim+reload) идут сюда — код один.
	reset_list="$(pb_spoof_reset_plan | tr '\n' ' ')"
	for s in $reset_list; do
		pb_log "сессия $s: macvlan пересоздаётся (MAC/устройство сессии изменились) — опускаю перед перегенерацией"
		pb_run_ifdown "$s"
	done
	if pb_gen_network; then
		pb_svc_network_reload
	fi
	pb_gen_firewall && pb_svc_firewall_reload
	if [ -n "$reset_list" ]; then
		want_if="$(pb_want_interfaces | tr '\n' ' ')"
		for s in $reset_list; do
			case " $want_if " in
			*" $s "*)
				pb_log "сессия $s: macvlan применён — набор заново"
				pb_run_ifup "$s" || pb_log "сессия $s: netifd не принял набор после пересоздания macvlan"
				;;
			esac
		done
	fi
	return 0
}

pb_teardown() {
	local f s inb_removed=''
	for f in "$PB_STATE_DIR"/redial.*; do
		[ -f "$f" ] || continue
		pb_redial_cancel "${f##*/redial.}"
	done
	for f in "$PB_STATE_DIR"/session.*; do
		[ -f "$f" ] || continue
		s="${f##*/session.}"
		pb_session_down "$s"
	done
	pb_run_nft delete table inet "$PB_NFT_TABLE" 2>/dev/null
	# входящие правила привязок (карта S15): движок остановлен — открытых
	# правил в firewall остаться не должно (их dest_ip больше никто не держит)
	for s in $(pb_inbound_sections) $(pb_inbound_legacy_sections); do
		pb_run_uci -q delete "firewall.$s" && inb_removed=1
	done
	if [ "$inb_removed" = 1 ]; then
		pb_run_uci commit firewall 2>/dev/null
		pb_svc_firewall_reload
	fi
	# релей (S6): гасим сервис и снимаем оба фильтра — сторож WAN (S9) и ACL
	pb_svc_relay stop >/dev/null 2>&1
	pb_run_nft delete table bridge "$PB_RELAY_NFT_TABLE" 2>/dev/null
	pb_run_nft delete table netdev "$PB_RELAY_GUARD_TABLE" 2>/dev/null
	rm -f "$PB_DNSMASQ_FILE"
	pb_svc_dnsmasq stop "$PB_DNSMASQ_INSTANCE" >/dev/null 2>&1
	# состояние spoof-режима (карта S10) — как остальное состояние движка
	for f in "$PB_STATE_DIR"/spoof.*; do
		[ -f "$f" ] || continue
		pb_spoof_state_clear "${f##*/spoof.}"
	done
	# состояние адресации (карта S13): откат на /24 и конфликты адресов
	for f in "$PB_STATE_DIR"/addr.*; do
		[ -f "$f" ] || continue
		pb_addr_state_clear "${f##*/addr.}"
	done
	# состояние «залипшей сессии BRAS» (карта S18) — как остальное состояние
	# движка: движок остановлен, помнить нечего
	rm -f "$PB_STATE_DIR"/stale.*
	pb_log "движок остановлен: правила, адреса, паузы повтора, релей и конфигурация клиентского сегмента сняты"
}

pb_status() {
	local s ip gw dev f until now mode left line plen
	pb_load_settings
	echo "wan_device: $PB_WAN_DEV (PPPoE-сессии)   lan_device: $PB_LAN_DEV (клиенты)"
	echo "mtu: $PB_MTU  dhcp_lease: $PB_LEASE  proxy_arp: $PB_PROXY_ARP  addr_mode: $PB_ADDR_MODE (net24|net30|strict32)"
	echo "переподключение: пауза ${PB_REDIAL_HOLDOFF}s ×2 до ${PB_REDIAL_MAX_HOLDOFF}s, сдвиг ${PB_REDIAL_STAGGER}s на сессию, после отказа аутентификации ${PB_REDIAL_AUTH_HOLDOFF}s (после обрыва канала — короткая ${PB_REDIAL_STALE_HOLDOFF}s ×2 до неё, окно ${PB_REDIAL_STALE_WINDOW}s)"
	echo "LCP-эхо: interval ${PB_LCP_ECHO_INTERVAL}s, failure ${PB_LCP_ECHO_FAILURE} (option keepalive '$PB_LCP_ECHO_FAILURE $PB_LCP_ECHO_INTERVAL')"
	echo "входящие WAN→LAN (по привязкам):"
	pb_inbound_status_lines | sed 's/^/  /'
	echo "dnsmasq: инстанс '$PB_DNSMASQ_INSTANCE', конфигурация $PB_DNSMASQ_FILE"
	if [ -n "$(pb_state_list)" ]; then
		echo "поднятые сессии:"
		pb_state_list >"$PB_STATE_DIR/.states.$$"
		while IFS='|' read -r s ip gw dev dns; do
			# маска адреса устройства — из состояния (карта S13): в net30 это /30,
			# в net24/strict32 — /24; состояние старого формата писалось под /24
			plen="$(pb_kv_get "$(pb_state_file "$s")" PB_ST_PLEN)"
			[ -n "$plen" ] || plen=24
			printf '  %-8s ip %-15s шлюз %-20s устройство %-14s MAC %s\n' \
				"$s" "$ip" "$gw/$plen" "$dev" "$(pb_binding_mac "$s")"
		done <"$PB_STATE_DIR/.states.$$"
		rm -f "$PB_STATE_DIR/.states.$$"
	else
		echo "поднятых сессий нет"
	fi
	now="$(date +%s)"
	for f in "$PB_STATE_DIR"/redial.*; do
		[ -f "$f" ] || continue
		s="${f##*/redial.}"
		until="$(pb_kv_get "$f" REDIAL_UNTIL)"
		left=''
		if [ -n "$until" ]; then
			left=$((until - now))
			[ "$left" -lt 0 ] && left=0
		fi
		printf '  пауза: %-8s причина %-4s повтор через %s с (после него %s с)%s\n' \
			"$s" "$(pb_kv_get "$f" REDIAL_REASON)" "${left:-?}" "$(pb_kv_get "$f" REDIAL_DELAY)" "$(pb_pause_note "$s")"
	done
	echo "сессии из конфига:"
	for s in $(pb_session_names); do
		mode="$(pb_session_addr_mode "$s")"
		printf '  %-8s addr_mode: %-8s binding: %s\n' "$s" "$mode" \
			"$(pb_binding_mac "$s" | grep -v '^$' || echo 'нет')"
		line="$(pb_addr_status_line "$s")"
		[ -n "$line" ] && printf '  %-8s %s\n' "$s" "$line"
		line="$(pb_spoof_status_line "$s")"
		[ -n "$line" ] && printf '  %-8s %s\n' "$s" "$line"
	done
	echo "файл аренд клиентов: $PB_DNSMASQ_LEASES"
	pb_relay_status
	return 0
}

# --- диагностика отказов (карта S8) ----------------------------------------
# Причина отказа должна быть видна без SSH-археологии: сводку печатает
# `/etc/init.d/pppoe-bridge doctor`, те же данные (плюс лог, состояние релея,
# usb-гаджета и регистрация сервиса в procd) отдаёт вкладка «Диагностика» LuCI
# (rpcd-плагин luci-app-pppoe-bridge, метод diagnostics). Разбор причин здесь и
# в плагине обязан совпадать — иначе админ читал бы в вебе одну причину, а в
# SSH другую: это стережёт tests/procd-doctor-test.sh (одни образцы лога через
# оба разбора).
PB_DIAG_LOG_LINES=20	# сколько последних строк лога показывать
# Теги участников тракта: pppd (сессия), движок, релей пакета, выдачи клиенту
# (dnsmasq), netifd (интерфейсы), гаджет управления (карта S1: нет UDC / нет
# питания — причина «нет устройства» видна только в его строках).
PB_DIAG_TAGS='pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget'

# Последние строки журнала по тегам движка. Пустой вывод — не ошибка: на хосте
# logread нет, на устройстве журнал обнуляется при перезагрузке (logs в tmpfs).
pb_diag_log() {
	pb_run_logread 2>/dev/null | grep -E "$PB_DIAG_TAGS" | tail -n "$PB_DIAG_LOG_LINES"
}

# pb_diag_token <текст> → токен причины последнего отказа:
#   auth    — отказ аутентификации (BRAS не принял логин/пароль);
#   timeout — BRAS не отвечает (нет ответа на discovery/LCP);
#   peer    — сессию сбросил провайдер (LCP terminated / прекращено);
#   decline — клиент отверг выданный адрес (DHCPDECLINE — в том числе цикл,
#             когда на ARP чужого адреса в сегменте кто-то отвечает);
#   dnsmasq — клиентский сегмент не поднялся (ошибка конфигурации dnsmasq);
#   relay   — релей PPPoE не применился (чаще всего не встал ACL по MAC);
#   device  — нет устройства/интерфейса (usb-гаджет, USB-WiFi, мост);
#   none    — явного отказа в тексте нет.
# Порядок проверок = приоритет: отказ аутентификации важнее таймаута и т.д.
pb_diag_token() {
	local text="$1"
	if printf '%s' "$text" | grep -qEi 'auth fail|authentication failed|peer refused to authenticate|login incorrect'; then
		echo auth; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'timeout|timed out|no response|no pado|no padi'; then
		echo timeout; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'decline'; then
		echo decline; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'lcp terminated|terminating|peer is not responding'; then
		echo peer; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'dnsmasq.*(error|bad|invalid|unable|cannot)'; then
		echo dnsmasq; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'acl не применён|pppoe-relay.*(fail|error|не запустил)'; then
		echo relay; return 0
	fi
	if printf '%s' "$text" | grep -qEi 'no such device|cannot find device|device not found|нет udc'; then
		echo device; return 0
	fi
	echo none
}

# pb_diag_text <токен> → две строки для человека: причина и куда смотреть.
pb_diag_text() {
	case "$1" in
	auth)	printf 'причина: %s\n' "неверный логин/пароль — BRAS отклонил аутентификацию сессии"
		printf 'что делать: %s\n' "сверьте логин/пароль на вкладке «Сессии PPPoE»; после отказа движок держит паузу повтора (redial_auth_holdoff, по умолчанию 600 с) — правка подхватится не сразу";;
	timeout) printf 'причина: %s\n' "BRAS не отвечает — нет ответа на PPPoE-discovery или LCP"
		printf 'что делать: %s\n' "проверьте кабель и порт провайдера, занятость линии другой сессией/устройством, состояние релея (вкладка «Статус»)";;
	peer)	printf 'причина: %s\n' "сессию сбросил провайдер (LCP terminated или прекращение по таймауту)"
		printf 'что делать: %s\n' "это штатный обрыв, движок перенаберёт сам; если обрывы частые — вопрос к оператору (параметры LCP-эхо: lcp_echo_interval/lcp_echo_failure)";;
	decline) printf 'причина: %s\n' "клиент отверг выданный адрес (DHCPDECLINE) — он видит чужой ответ на ARP своего адреса"
		printf 'что делать: %s\n' "проверьте proxy_arp (умолчание 0) и что в клиентском сегменте нет второго DHCP/NAT-устройства: цикл decline↔offer держит клиента без адреса";;
	dnsmasq) printf 'причина: %s\n' "клиентский сегмент не поднялся или dnsmasq отверг конфигурацию"
		printf 'что делать: %s\n' "смотрите строки dnsmasq в логе ниже; файл сегмента — $PB_DNSMASQ_FILE";;
	relay)	printf 'причина: %s\n' "релей PPPoE не применился (чаще всего не встал ACL по MAC)"
		printf 'что делать: %s\n' "смотрите строки pppoe-bridge в логе ниже и /etc/init.d/pppoe-relay status";;
	device)	printf 'причина: %s\n' "нет устройства/интерфейса (usb-гаджет, USB-WiFi, мост)"
		printf 'что делать: %s\n' "проверьте /etc/init.d/usbgadget status и dmesg по USB";;
	*)	printf 'причина: %s\n' "явного отказа в последних строках лога нет"
		printf 'что делать: %s\n' "смотрите лог ниже и «Статус»: сессии, привязки, выдачи клиентам";;
	esac
	return 0
}

# Состояние сервиса в procd. Главное здесь — зарегистрирован ли триггер
# config.change: без него правка конфига в LuCI + «Save & Apply» движок не
# перезапустит (дефект 1 живой приёмки 15.10.2026).
pb_diag_service_state() {
	local out
	out="$(pb_run_ubus call service list '{"name":"pppoe-bridge"}' 2>/dev/null)" || out=''
	if [ -z "$out" ]; then
		echo "неизвестно — нет ответа ubus/procd"
		return 0
	fi
	case "$out" in
	*config.change*) echo "сервис активен, триггер config.change на месте: «Save & Apply» перезапустит движок";;
	*pppoe-bridge*)  echo "сервис активен, но триггера config.change НЕТ: «Save & Apply» движок не перезапустит";;
	*)               echo "сервиса pppoe-bridge в procd нет: движок запускали не через /etc/init.d";;
	esac
	return 0
}

# pb_doctor_lease <MAC> → «IP (осталось N с)» по файлу аренд клиентского сегмента
# (формат dnsmasq: '<срок> <mac> <ip> <hostname> <client-id>'); пусто — аренды нет.
pb_doctor_lease() {
	local mac="$1" out
	[ -n "$mac" ] || return 1
	out="$(awk -v m="$mac" -v now="$(date +%s)" '
		tolower($2) == tolower(m) {
			left = $1 - now
			if (left < 0) left = 0
			printf "%s (осталось %d с)", $3, left
			exit
		}' "$PB_DNSMASQ_LEASES" 2>/dev/null)"
	[ -n "$out" ] || return 1
	printf '%s\n' "$out"
}

# Сводка для SSH: сессии, привязки с арендами, релей, причина последнего отказа
# и последние строки лога. Печатает человеку, ничего не меняет.
pb_doctor() {
	local s f log token mac line reason until left now spoof state smac dev dm
	pb_load_settings
	echo "=== диагностика PPPoE-моста (pppoe-bridge doctor) $(date '+%Y-%m-%d %H:%M:%S') ==="
	echo "движок: провайдер $PB_WAN_DEV, клиенты $PB_LAN_DEV, mtu $PB_MTU, addr_mode $PB_ADDR_MODE, proxy_arp $PB_PROXY_ARP"
	echo "входящие WAN→LAN (по привязкам, карта S15):"
	pb_inbound_doctor_block | sed 's/^/  /'
	echo "procd:  $(pb_diag_service_state)"
	echo
	echo "сессии:"
	for s in $(pb_session_names); do
		mac="$(pb_binding_mac "$s")"
		pb_state_read "$s"
		if [ -n "$PB_ST_IP" ]; then
			line="up: ip $PB_ST_IP шлюз ${PB_ST_GW}/${PB_ST_PLEN:-24} устройство ${PB_ST_DEV:-нет} таблица ${PB_ST_TABLE:-?}"
		else
			reason="$(pb_redial_get "$s" REDIAL_REASON)"
			if [ -n "$reason" ]; then
				until="$(pb_redial_get "$s" REDIAL_UNTIL)"
				left=''
				if [ -n "$until" ]; then
					now="$(date +%s)"
					left=$((until - now))
					[ "$left" -lt 0 ] && left=0
				fi
				line="down: пауза $reason, повтор через ${left:-?} с (попытка $(pb_redial_get "$s" REDIAL_FAILS))$(pb_pause_note "$s")"
			else
				line="down: состояния нет (сессия не поднималась или снята)"
			fi
		fi
		printf '  %-8s MAC %-17s %s\n' "$s" "${mac:-нет}" "$line"
		# деградация/отказ адресации (карта S13): net30 → /24 или конфликт адресов
		line="$(pb_addr_status_line "$s")"
		[ -n "$line" ] && printf '  %-8s %s\n' "$s" "$line"
	done
	echo
	echo "привязки и аренды клиентов:"
	for s in $(pb_session_names); do
		mac="$(pb_binding_mac "$s")"
		if [ -n "$mac" ]; then
			line="MAC $mac — $(pb_doctor_lease "$mac" || echo 'лиз не выдан (клиент ещё не получил адрес)')"
		else
			line='привязки нет — клиент к сессии не привязан'
		fi
		printf '  %-8s %s\n' "$s" "$line"
	done
	echo
	echo "MAC клиента на WAN (client_mac_mode, карта S10):"
	spoof="$(pb_spoof_plan)"
	if printf '%s\n' "$spoof" | awk -F"$PB_TAB" '$2 != "off" { f = 1 } END { exit !f }'; then
		printf '%s\n' "$spoof" | while IFS="$PB_TAB" read -r s state smac dev reason; do
			[ "$state" = off ] && continue
			case "$state" in
			ok)
				line="WAN-MAC $smac (macvlan $dev)"
				if pb_iface_exists "$dev"; then
					dm="$(pb_iface_mac "$dev")" || dm=''
					if [ "$dm" = "$smac" ]; then
						line="$line — устройство есть, MAC совпадает"
					else
						line="$line — ВНИМАНИЕ: MAC устройства '$dm', ожидался '$smac' (macvlan не пересоздан?)"
					fi
				else
					line="$line — устройства нет: сессия ещё не поднималась"
				fi
				if ! pb_doctor_lease "$smac" >/dev/null 2>&1; then
					line="$line; ВНИМАНИЕ: привязанный MAC не виден в арендах (клиент сменил MAC или ещё не получал адрес)"
				fi
				;;
			waiting) line="ждёт привязки — сессия не поднимается (это не ошибка)" ;;
			invalid) line="отказ валидации: $(pb_spoof_reason_text "$reason") — сессия не поднимается" ;;
			esac
			printf '  %-8s %s\n' "$s" "$line"
		done
	else
		echo "  сессий с client_mac_mode нет: PPPoE идёт с MAC порта провайдера ($PB_WAN_DEV)"
	fi
	echo
	echo "релей (S6):"
	pb_relay_status | sed 's/^/  /'
	echo
	# Последний отказ: сперва состояние паузы повтора (движок уже разобрал код
	# ошибки netifd/pppd — pb_redial_reason), затем разбор строк лога.
	log="$(pb_diag_log)"
	token=''
	for f in "$PB_STATE_DIR"/redial.*; do
		[ -f "$f" ] || continue
		[ "$(pb_kv_get "$f" REDIAL_REASON)" = auth ] && { token=auth; break; }
	done
	[ -n "$token" ] || token="$(pb_diag_token "$log")"
	pb_diag_text "$token" | sed 's/^/  /'
	echo
	if [ -n "$log" ]; then
		echo "последние строки лога (теги $PB_DIAG_TAGS):"
		printf '%s\n' "$log" | sed 's/^/  /'
	else
		echo "журнал недоступен (logread пуст / перезагрузка) — на устройстве: logread -f"
	fi
	return 0
}
