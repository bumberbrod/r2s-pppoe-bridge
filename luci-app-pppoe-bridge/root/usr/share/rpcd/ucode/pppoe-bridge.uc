#!/usr/bin/env ucode
'use strict';

/*
 * /usr/share/rpcd/ucode/pppoe-bridge.uc — rpcd-плагин luci-app-pppoe-bridge
 * (карта S3). Отдаёт две ubus-функции:
 *   `pppoe-bridge.status`      — данные для вкладки «Статус» (status.js);
 *   `pppoe-bridge.diagnostics` — данные для вкладки «Диагностика» (карта S8,
 *                                diagnostics.js): статус движка, регистрация
 *                                сервиса в procd (триггер config.change),
 *                                сессии с причиной отказа, релей, usb-гаджет,
 *                                хвост лога по тегам движка.
 *
 * rpcd грузит ВСЕ обычные файлы этого каталога при старте и молча пропускает
 * world-writable (s.st_mode & S_IWOTH) — файл обязан быть 0644.
 *
 * Источники данных (только чтение):
 *   /tmp/pppoe-bridge/session.<имя> — состояние сессии (движок S2, pb_kv_write):
 *     PB_ST_IP, PB_ST_GW (адрес устройства на клиентском мосту), PB_ST_PLEN
 *     (маска этого адреса: 30 в net30, 24 в net24/strict32), PB_ST_NET,
 *     PB_ST_DEV, PB_ST_TABLE, PB_ST_MAC (MAC привязанного клиента), PB_ST_DNS.
 *     Публичный адрес снят с ppp-интерфейса (`ip addr flush`) — у netifd его
 *     уже не спросить, состояние сессии только здесь (docs/pppoe-engine.md §2);
 *   /tmp/pppoe-bridge/redial.<имя> — назначенная пауза перед повтором набора
 *     (REDIAL_REASON/DELAY/UNTIL/FAILS);
 *   /tmp/dhcp.clients.leases — аренды клиентского сегмента (инстанс dnsmasq
 *     `clients`): '<время истечения> <mac> <ip> <hostname> <client-id>';
 *   `ubus call network.interface dump` — что netifd считает поднятым, uptime и
 *     имя устройства. Вызывается внешним `ubus` (CLI), а не одноимённым
 *     ucode-модулем: плагин остаётся синхронным (никакого uloop) и его логика
 *     проверяется на хосте подставным ubus (PB_UBUS_CMD). Список сессий всё
 *     равно берётся из конфига, так что прямая зависимость от ubus не критична:
 *     недоступен — в ответе ubus_error, остальные поля на месте;
 *   /sys/class/net/<pppoe-имя> — существует ли устройство сессии.
 *   /tmp/pppoe-bridge/spoof.<имя> — состояние режима «MAC клиента на WAN»
 *     (карта S10): SPOOF_STATE (ok|waiting|invalid), SPOOF_MAC, SPOOF_DEV
 *     (macvlan pvmacN), SPOOF_REASON. План режима и валидацию считает движок
 *     (pb_spoof_plan); плагин только читает его результат и сверяет MAC
 *     macvlan с MAC привязки по sysfs — второй копии валидации здесь нет.
 *   Секция relay /etc/config/pppoe-bridge и сгенерированная секция пакета
 *   /etc/config/pppoe (config pppoe_relay) + `/etc/init.d/pppoe-relay status` —
 *   состояние релея для вкладки «Проброс PPPoE» (карта S11, метод status) и
 *   раздела «PPPoE relay» диагностики (карта S8): одна функция relay_info().
 *   Диагностика дополнительно (карта S8): `logread` (хвост по шести тегам —
 *   pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget), статус движка
 *   (`/etc/init.d/pppoe-bridge status`), `ubus call service list` (встал ли
 *   триггер), `/etc/init.d/pppoe-relay status`, configfs usb-гаджета и его netdev.
 *
 * Имя сессии приходит из UCI как есть и уходит в имена state-файлов
 * (session.<имя>, redial.<имя>): до конкатенации оно проверяется маской
 * движка (pb_valid_name — [A-Za-z0-9_-], до 9 символов). Сессия с недопустимым
 * именем остаётся в ответе с пометкой name_valid=false, но состояние и пауза
 * повтора для неё не читаются (движок такую сессию пропускает —
 * pb_filter_sessions).
 *
 * Пустой конфиг (сессий нет) — штатный ответ: sessions = [] (вкладка покажет
 * пояснение, а не ошибку).
 *
 * Тексты (причина отказа, подсказка, подписи) плагин НЕ переводит: он отдаёт
 * машинные токены (cause.token, session.state, procd.*), а подписи делает
 * вкладка через _() — иначе строки не попадали бы в pot/po (карта S7).
 * Разбор причины отказа здесь повторяет pb_diag_token из common.sh (для
 * `doctor` по SSH): совпадение обоих разборов стережёт
 * tests/procd-doctor-test.sh — одни образцы лога через оба входа.
 *
 * PB_STATE_DIR / PB_DNSMASQ_LEASES / PB_UBUS_CMD / PB_IFACE_DIR / PB_INITD_CMD /
 * PB_RELAY_INITD_CMD / PB_LOGREAD_CMD / PB_GADGET_DIR / PB_GADGET_NAME
 * переопределяют пути и команды — это нужно только хостовым тестам
 * (tests/luci-app-test.sh, tests/procd-doctor-test.sh), в образе переменные не
 * заданы и берутся дефолты ниже.
 */

import { cursor } from 'uci';
import * as fs from 'fs';

const CONFIG = 'pppoe-bridge';
const STATE_DIR = getenv('PB_STATE_DIR') || '/tmp/pppoe-bridge';
const LEASE_FILE = getenv('PB_DNSMASQ_LEASES') || '/tmp/dhcp.clients.leases';
const IFACE_DIR = getenv('PB_IFACE_DIR') || '/sys/class/net';
const UBUS = getenv('PB_UBUS_CMD') || 'ubus';
const INITD = getenv('PB_INITD_CMD') || '/etc/init.d/pppoe-bridge';
const RELAY_INITD = getenv('PB_RELAY_INITD_CMD') || '/etc/init.d/pppoe-relay';
const LOGREAD = getenv('PB_LOGREAD_CMD') || 'logread';
const GADGET_DIR = getenv('PB_GADGET_DIR') || '/sys/kernel/config/usb_gadget';
const GADGET_NAME = getenv('PB_GADGET_NAME') || 'pppoe-bridge';
const RELAY_CONF = getenv('PB_RELAY_CONF') || 'pppoe';
const RELAY_SECTION = getenv('PB_RELAY_SECTION') || 'relay';
/* Сколько последних строк лога отдавать (PB_DIAG_LOG_LINES движка = то же число). */
const DIAG_LOG_LINES = 20;
/* Теги участников тракта — как PB_DIAG_TAGS в common.sh: pppd (сессия), движок,
 * релей пакета, выдачи клиенту (dnsmasq), netifd (интерфейсы), гаджет управления. */
const LOG_TAGS = [ 'pppd', 'pppoe-bridge', 'pppoe-relay', 'dnsmasq', 'netifd', 'usbgadget' ];

/* Умолчания движка (pb_load_settings): пустая опция = это значение. */
const DEF = {
	wan_device: 'eth0',
	lan_device: 'br-lan',
	mtu: '1492',
	dhcp_lease: '2m',
	addr_mode: 'net30',
	proxy_arp: '0'
};

const ADDR_MODES = [ 'net24', 'net30', 'strict32' ];
const FALSE_VALS = [ '0', 'no', 'false', 'off' ];
/* pb_valid_name движка (common.sh): имя сессии → имя state-файла,
 * session.<имя>, поэтому до конкатенации имени с путём — та же маска. */
const NAME_RE = /^[A-Za-z0-9_-]{1,9}$/;
/* Имя macvlan-устройства spoof-режима (pvmacN) и MAC из файла состояния:
 * оба уходят в путь /sys/class/net/<dev>/address — проверяем форму. */
const DEV_RE = /^[A-Za-z0-9_-]{1,15}$/;
const MAC_RE = /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/;


/* --- чтение файлов состояния ------------------------------------------------ */

/* int('мусор') в ucode даёт NaN (а не null), поэтому проверка «n == null» мертва:
 * NaN в качестве срока лизa/остатка паузы уезжает в ответ как «NaN». */
function to_int(v) {
	let n = int(v);

	return (n != n) ? null : n;
}

function valid_name(name) {
	return (type(name) == 'string' && match(name, NAME_RE) != null);
}

/* 'KEY=VALUE' построчно (pb_kv_write). null — файла нет. */
function read_kv(path) {
	let data = fs.readfile(path);
	let rv = {};

	if (data == null)
		return null;

	let lines = split(data, '\n');

	for (let i = 0; i < length(lines); i++) {
		let eq = index(lines[i], '=');

		if (eq <= 0)
			continue;

		rv[substr(lines[i], 0, eq)] = substr(lines[i], eq + 1, length(lines[i]) - eq - 1);
	}

	return rv;
}

/* Аренды клиентского сегмента: mac (в нижнем регистре) → { ip, expires_in, hostname } */
function read_leases() {
	let rv = {};
	let data = fs.readfile(LEASE_FILE);

	if (data == null)
		return rv;

	let now = time();
	let lines = split(data, '\n');

	for (let i = 0; i < length(lines); i++) {
		let fields = filter(split(trim(lines[i]), ' '), (f) => length(f) > 0);

		if (length(fields) < 3)
			continue;

		let expiry = to_int(fields[0]);

		if (expiry == null)
			continue;

		rv[lc(fields[1])] = {
			ip: fields[2],
			expires_in: (expiry > now) ? (expiry - now) : 0,
			hostname: (length(fields) > 3 && fields[3] != '*') ? fields[3] : null
		};
	}

	return rv;
}

/* name → { up, uptime, device } по `ubus call network.interface dump`; null — ubus недоступен. */
function read_netifd() {
	let rv = {};
	let proc = null;
	let out = null;
	let rc = null;
	let dump = null;

	try {
		proc = fs.popen(UBUS + ' call network.interface dump', 'r');
	}
	catch (e) {
		return null;
	}

	if (proc == null)
		return null;

	out = proc.read('all');
	rc = proc.close();

	if (rc != 0 || out == null || trim(out) == '')
		return null;

	try {
		dump = json(out);
	}
	catch (e) {
		return null;
	}

	if (type(dump) != 'object' || type(dump.interface) != 'array')
		return null;

	for (let i = 0; i < length(dump.interface); i++) {
		let itf = dump.interface[i];

		if (type(itf) != 'object' || type(itf.interface) != 'string')
			continue;

		rv[itf.interface] = {
			up: (itf.up === true),
			uptime: to_int(itf.uptime),
			device: (type(itf.device) == 'string') ? itf.device : null
		};
	}

	return rv;
}

function read_setting(cu, key) {
	let v = cu.get(CONFIG, 'settings', key);

	if (type(v) != 'string' || v == '')
		return DEF[key];

	/* addr_mode вне net24|net30|strict32 движок отбрасывает с логом (pb_load_settings) */
	if (key == 'addr_mode' && index(ADDR_MODES, v) < 0)
		return DEF[key];

	return v;
}

function session_addr_mode(sec, def_mode) {
	if (type(sec.addr_mode) == 'string' && index(ADDR_MODES, sec.addr_mode) >= 0)
		return sec.addr_mode;

	return def_mode;
}

function device_present(dev) {
	if (type(dev) != 'string' || dev == '')
		return false;

	return fs.stat(IFACE_DIR + '/' + dev) != null;
}

function redial_info(name) {
	let rv = read_kv(STATE_DIR + '/redial.' + name);
	let until, left;

	if (rv == null || type(rv.REDIAL_REASON) != 'string' || rv.REDIAL_REASON == '')
		return null;

	until = to_int(rv.REDIAL_UNTIL);
	left = null;

	if (until != null) {
		left = until - time();

		if (left < 0)
			left = 0;
	}

	return {
		reason: rv.REDIAL_REASON,
		delay: to_int(rv.REDIAL_DELAY),
		fails: to_int(rv.REDIAL_FAILS),
		seconds_left: left
	};
}

/* Состояния spoof-режима (карта S10): пишет движок
 * (pb_spoof_states_write → /tmp/pppoe-bridge/spoof.<имя>). */
const SPOOF_STATES = [ 'ok', 'waiting', 'invalid' ];

/* Состояние режима «MAC клиента на WAN» сессии: план считает движок, плагин
 * только читает его результат — вторая копия валидации разошлась бы с ним.
 * null — сессия в обычном режиме (macvlan нет).
 *   state=ok       — сессия идёт с MAC клиента через macvlan device;
 *   state=waiting  — режим включён, привязки нет: сессия не поднимается;
 *   state=invalid  — валидация отказала (reason), сессия не поднимается. */
function spoof_info(name) {
	let kv = read_kv(STATE_DIR + '/spoof.' + name);
	let st, dev, mac, devmac = null, raw;

	if (kv == null || type(kv.SPOOF_STATE) != 'string' || index(SPOOF_STATES, kv.SPOOF_STATE) < 0)
		return null;

	st = kv.SPOOF_STATE;
	dev = (type(kv.SPOOF_DEV) == 'string' && kv.SPOOF_DEV != '') ? kv.SPOOF_DEV : null;
	mac = (type(kv.SPOOF_MAC) == 'string' && kv.SPOOF_MAC != '') ? lc(kv.SPOOF_MAC) : null;

	if (dev != null && match(dev, DEV_RE) == null)
		dev = null;
	if (mac != null && match(mac, MAC_RE) == null)
		mac = null;

	if (dev != null) {
		raw = fs.readfile(IFACE_DIR + '/' + dev + '/address');

		if (type(raw) == 'string' && trim(raw) != '')
			devmac = lc(trim(raw));
	}

	return {
		state: st,
		mac: mac,
		device: dev,
		reason: (type(kv.SPOOF_REASON) == 'string' && kv.SPOOF_REASON != '') ? kv.SPOOF_REASON : null,
		device_present: (dev != null && fs.stat(IFACE_DIR + '/' + dev) != null),
		device_mac: devmac,
		mac_matches: (mac != null && devmac != null) ? (mac == devmac) : null
	};
}

/* option client_mac_mode: отсутствует = выключено (PB_DEF_CLIENT_MAC_MODE=0) */
function client_mac_mode(sec) {
	if (type(sec.client_mac_mode) != 'string' || sec.client_mac_mode == '')
		return false;

	return index(FALSE_VALS, sec.client_mac_mode) < 0;
}

/* Деградация и отказ адресации (карта S13): пишет движок
 * (pb_addr_state_write → /tmp/pppoe-bridge/addr.<имя>).
 *   state=fallback — IP сессии не раскладывается в /30 (адрес сети или
 *                    широковещательный адрес блока), сессия обслужена как net24;
 *   state=conflict — адрес не выдан: он совпал с адресом клиента/шлюза другой
 *                    живой сессии (ARP-конфликт; в том числе две сессии в одном
 *                    /30-блоке).
 * null — всё штатно (или сессия не поднималась). */
const ADDR_STATES = [ 'fallback', 'conflict' ];

function addr_info(name) {
	let kv = read_kv(STATE_DIR + '/addr.' + name);

	if (kv == null || type(kv.ADDR_STATE) != 'string' || index(ADDR_STATES, kv.ADDR_STATE) < 0)
		return null;

	return {
		state: kv.ADDR_STATE,
		reason: (type(kv.ADDR_REASON) == 'string' && kv.ADDR_REASON != '') ? kv.ADDR_REASON : null
	};
}


/* --- сборка ответа ---------------------------------------------------------- */

/*
 * Релей (карта S11) читается той же функцией, что и в диагностике —
 * relay_info(). ucode не поднимает объявления функций (обращение к ещё не
 * объявленному имени — ошибка компиляции), а relay_info() объявлена ниже,
 * рядом с остальными читателями сервисов; поэтому здесь только объявление
 * переменной, а сама функция присваивается ниже, до первого вызова status().
 */
let relay_info;

function status() {
	const cu = cursor();
	const settings = {};
	const sessions = [];
	const binding_macs = {};
	const netifd = read_netifd();
	const leases = read_leases();

	let key;

	for (key in DEF)
		settings[key] = read_setting(cu, key);

	/* Привязка: движок обслуживает только первую привязку сессии (вторая — с
	 * записью в syslog), поэтому и в статусе показываем первую. */
	cu.foreach(CONFIG, 'binding', (b) => {
		let mac = (type(b.mac) == 'string') ? lc(trim(b.mac)) : null;
		let sess = (type(b.session) == 'string') ? b.session : null;

		if (mac == null || sess == null || mac == '' || sess == '')
			return;
		if (exists(binding_macs, sess))
			return;

		binding_macs[sess] = mac;
	});

	cu.foreach(CONFIG, 'session', (sec) => {
		let sid = sec['.name'];
		let name = (type(sec.name) == 'string' && sec.name != '') ? sec.name : sid;
		let enabled = (type(sec.enabled) == 'string') ? (index(FALSE_VALS, sec.enabled) < 0) : true;
		/* Имя уходит в путь state-файла (session.<имя>) и берётся из UCI как
		 * есть: в конфиге, правленом руками, там может быть «..» или «/».
		 * Проверяем той же маской, что движок (pb_valid_name) — сессия с
		 * недопустимым именем остаётся в ответе с пометкой name_valid=false,
		 * но state/redial для неё не читаются (движок такую сессию пропускает). */
		let name_ok = valid_name(name);
		let state = name_ok ? read_kv(STATE_DIR + '/session.' + name) : null;
		let itf = exists(netifd, name) ? netifd[name] : null;
		let mac = (state != null && type(state.PB_ST_MAC) == 'string' && state.PB_ST_MAC != '')
			? lc(state.PB_ST_MAC) : null;
		let dev = null;
		let lease = null;

		if (mac == null && exists(binding_macs, name))
			mac = binding_macs[name];

		if (state != null && type(state.PB_ST_DEV) == 'string' && state.PB_ST_DEV != '')
			dev = state.PB_ST_DEV;
		else if (itf != null)
			dev = itf.device;

		if (mac != null && exists(leases, mac))
			lease = leases[mac];

		push(sessions, {
			name: name,
			section: sid,
			name_valid: name_ok,
			username: (type(sec.username) == 'string') ? sec.username : '',
			enabled: enabled,
			addr_mode: session_addr_mode(sec, settings.addr_mode),
			/* MAC клиента на WAN (карта S10): режим и его состояние. */
			client_mac_mode: client_mac_mode(sec),
			spoof: name_ok ? spoof_info(name) : null,
			/* Деградация/отказ адресации (карта S13): net30 → /24 или конфликт. */
			addr: name_ok ? addr_info(name) : null,
			up: (state != null),
			netifd_up: (itf != null) ? itf.up : null,
			device_present: device_present(dev),
			ip: (state != null) ? state.PB_ST_IP : null,
			gateway: (state != null) ? state.PB_ST_GW : null,
			network: (state != null) ? state.PB_ST_NET : null,
			device: dev,
			table: (state != null) ? state.PB_ST_TABLE : null,
			uptime: (itf != null) ? itf.uptime : null,
			mac: mac,
			lease: lease,
			/* Имя уходит в путь и здесь (redial.<имя>): без проверки сессия
			 * с именем из конфига читала бы файл за каталогом состояния
			 * (см. комментарий выше у state). */
			redial: name_ok ? redial_info(name) : null
		});
	});

	return {
		ok: true,
		error: null,
		ubus_error: (netifd == null)
			? 'ubus call network.interface dump недоступен — состояние и uptime сессий неизвестны'
			: null,
		state_dir: STATE_DIR,
		lease_file: LEASE_FILE,
		settings: settings,
		sessions: sessions,
		/* Релей PPPoE (карта S11): состояние для вкладки «Проброс PPPoE».
		 * Та же функция, что отдаёт диагностика — одна копия чтения секции. */
		relay: relay_info()
	};
}


/* --- диагностика отказов (карта S8) ---------------------------------------- */

/* Команда → { out, rc }; null — команда не запустилась вовсе (нет файла, отказ). */
function run_cmd(cmd) {
	let proc = null;
	let out = null;
	let rc = null;

	try {
		proc = fs.popen(cmd, 'r');
	}
	catch (e) {
		return null;
	}

	if (proc == null)
		return null;

	out = proc.read('all');
	rc = proc.close();

	return { out: (out == null) ? '' : out, rc: rc };
}

function log_tagged(line) {
	for (let i = 0; i < length(LOG_TAGS); i++)
		if (index(line, LOG_TAGS[i]) >= 0)
			return true;

	return false;
}

/* Последние DIAG_LOG_LINES строк журнала по тегам движка.
 * error=true — журнал недоступен (logread нет / отказал): вкладка скажет об этом
 * словами; пустой список строк сам по себе не ошибка (журнал обнуляется ребутом). */
function read_log() {
	const r = run_cmd(LOGREAD);
	const lines = [];
	const want = [];

	if (r == null)
		return { lines: lines, error: true };

	let all = split(r.out, '\n');

	for (let i = 0; i < length(all); i++) {
		let l = trim(all[i]);

		if (l != '' && log_tagged(l))
			push(want, l);
	}

	let n = length(want);
	let from = (n > DIAG_LOG_LINES) ? (n - DIAG_LOG_LINES) : 0;

	for (let i = from; i < n; i++)
		push(lines, want[i]);

	return { lines: lines, error: false };
}

/* Причина последнего отказа по строкам лога. Токены и порядок правил — как у
 * pb_diag_token в /usr/lib/pppoe-bridge/common.sh (там awk): правило срабатывает,
 * если В КАКОЙ-ТО строке встречаются все ключи группы (без учёта регистра).
 * Совпадение обоих разборов стережёт tests/procd-doctor-test.sh. */
function diag_token(lines) {
	const RULES = [
		[ 'auth',    [ [ 'auth fail' ], [ 'authentication failed' ],
		               [ 'peer refused to authenticate' ], [ 'login incorrect' ] ] ],
		[ 'timeout', [ [ 'timeout' ], [ 'timed out' ], [ 'no response' ],
		               [ 'no pado' ], [ 'no padi' ] ] ],
		[ 'decline', [ [ 'decline' ] ] ],
		[ 'peer',    [ [ 'lcp terminated' ], [ 'terminating' ], [ 'peer is not responding' ] ] ],
		[ 'dnsmasq', [ [ 'dnsmasq', 'error' ], [ 'dnsmasq', 'bad' ], [ 'dnsmasq', 'invalid' ],
		               [ 'dnsmasq', 'unable' ], [ 'dnsmasq', 'cannot' ] ] ],
		[ 'relay',   [ [ 'acl не применён' ], [ 'pppoe-relay', 'fail' ], [ 'pppoe-relay', 'error' ],
		               [ 'pppoe-relay', 'не запустил' ] ] ],
		[ 'device',  [ [ 'no such device' ], [ 'cannot find device' ], [ 'device not found' ],
		               [ 'нет udc' ] ] ]
	];

	function group_match(line, group) {
		for (let i = 0; i < length(group); i++)
			if (index(line, group[i]) < 0)
				return false;

		return true;
	}

	for (let r = 0; r < length(RULES); r++) {
		let groups = RULES[r][1];

		for (let i = 0; i < length(lines); i++) {
			let l = lc(lines[i]);

			for (let g = 0; g < length(groups); g++)
				if (group_match(l, groups[g]))
					return RULES[r][0];
		}
	}

	return 'none';
}

/* Сервис в procd: зарегистрирован ли и встал ли триггер config.change (от него
 * зависит, перезапустит ли движок кнопка «Save & Apply» в LuCI). */
function service_state() {
	const r = run_cmd(UBUS + " call service list '{\"name\":\"pppoe-bridge\"}'");
	const out = { available: false, registered: false, trigger: false };

	if (r == null || trim(r.out) == '')
		return out;

	out.available = true;
	out.registered = (index(r.out, 'pppoe-bridge') >= 0);
	out.trigger = (index(r.out, 'config.change') >= 0);

	return out;
}

/* Значение list-опции UCI как массив строк (одиночное значение тоже принимаем). */
function iface_list(sec, key) {
	const out = [];

	if (type(sec) != 'object')
		return out;

	if (type(sec[key]) == 'array') {
		for (let i = 0; i < length(sec[key]); i++)
			if (type(sec[key][i]) == 'string' && sec[key][i] != '')
				push(out, sec[key][i]);
	}
	else if (type(sec[key]) == 'string' && sec[key] != '') {
		push(out, sec[key]);
	}

	return out;
}

/* Релей PPPoE (карта S6): секция relay движка (/etc/config/pppoe-bridge) и
 * сгенерированная секция пакета (/etc/config/pppoe: config pppoe_relay —
 * server_interface/client_interface, их пишет pb_relay_gen_conf) плюс состояние
 * сервиса rp-pppoe-relay. Секции пакета нет — релей не разложен. */
relay_info = function() {
	const cu = cursor();
	const eng = cu.get(CONFIG, 'relay');
	const sec = cu.get(RELAY_CONF, RELAY_SECTION);
	const svc = run_cmd(RELAY_INITD + ' status');
	/* Нет опции — релей ВЫКЛЮЧЕН: PB_DEF_RELAY_ENABLED=0 (карта S9). Раньше
	 * здесь стояло «пусто = включён» по умолчанию S6; после S9 это делало
	 * состояние обратным настоящему на конфиге без option enabled. */
	let enabled = false;
	let macs = 0;

	if (type(eng) == 'object') {
		/* Семантика как у pb_relay_load: отсутствующая/пустая опция — умолчание
		 * движка (ВЫКЛЮЧЕН, PB_DEF_RELAY_ENABLED=0); 0/no/false/off — выключен;
		 * любое другое значение — включён. */
		if (type(eng.enabled) == 'string' && trim(eng.enabled) != '')
			enabled = (index(FALSE_VALS, trim(eng.enabled)) < 0);

		/* список mac — ACL релея (nft, bridge-семейство): непусто = только эти клиенты */
		if (type(eng.mac) == 'array')
			macs = length(eng.mac);
		else if (type(eng.mac) == 'string' && trim(eng.mac) != '')
			macs = 1;
	}

	return {
		conf: (type(sec) == 'object'),
		enabled: enabled,
		macs: macs,
		server_interface: iface_list(sec, 'server_interface'),
		client_interface: iface_list(sec, 'client_interface'),
		service_available: (svc != null),
		service_rc: (svc != null) ? svc.rc : null,
		service_text: (svc != null) ? trim(svc.out) : null
	};
};

/* Входящий форвардинг WAN→LAN по привязкам (карты S12, S15): политика каждой
 * привязки из /etc/config/pppoe-bridge (inbound_mode + list inbound_port) и
 * ФАКТИЧЕСКИЕ правила движка в /etc/config/firewall (inb_<номер сессии>_<N>,
 * dest_ip = IP клиента). Правила сопоставляются с привязкой по адресу сессии —
 * движок ставит dest_ip ровно в IP клиента, поэтому индексы сессий здесь не
 * нужны. Валидацию портов/режима плагин не повторяет: причины отказа называет
 * движок (status/doctor), здесь — что задано и что стоит в firewall. */
function inbound_info(sessions) {
	const cu = cursor();
	const fw = cursor('/etc/config/firewall');
	const rules = [];
	const bindings = [];
	const unbound = [];
	const by_session = {};
	const by_ip = {};
	let legacy = null;

	for (let i = 0; i < length(sessions); i++)
		by_session[sessions[i].name] = sessions[i];

	cu.foreach(CONFIG, 'settings', (s) => {
		let mode = (type(s.inbound_mode) == 'string' && trim(s.inbound_mode) != '')
			? trim(s.inbound_mode) : null;
		let ports = iface_list(s, 'inbound_port');

		if (mode != null || length(ports) > 0)
			legacy = { mode: mode || 'all', ports: ports };
	});

	cu.foreach(CONFIG, 'binding', (b) => {
		let mac = (type(b.mac) == 'string') ? lc(trim(b.mac)) : null;
		let sess = (type(b.session) == 'string') ? b.session : null;

		if (mac == null || sess == null || mac == '' || sess == '')
			return;

		let st = exists(by_session, sess) ? by_session[sess] : null;
		let ip = (st != null && type(st.ip) == 'string' && st.ip != '') ? st.ip : null;

		if (ip != null)
			by_ip[ip] = true;

		push(bindings, {
			mac: mac,
			session: sess,
			mode: (type(b.inbound_mode) == 'string' && trim(b.inbound_mode) != '')
				? trim(b.inbound_mode) : null,
			ports: iface_list(b, 'inbound_port'),
			ip: ip,
			rules: 0
		});
	});

	fw.foreach('firewall', 'rule', (r) => {
		let name = r['.name'];

		if (type(name) != 'string' || !match(name, /^inb_[0-9]+_[0-9]+$/))
			return;

		let rule = {
			section: name,
			name: (type(r.name) == 'string') ? r.name : null,
			ip: (type(r.dest_ip) == 'string' && r.dest_ip != '') ? r.dest_ip : null,
			port: (type(r.dest_port) == 'string' && r.dest_port != '') ? r.dest_port : null,
			proto: (type(r.proto) == 'string' && r.proto != '') ? r.proto : null,
			target: (type(r.target) == 'string') ? r.target : null
		};

		push(rules, rule);

		if (rule.ip != null && exists(by_ip, rule.ip)) {
			for (let i = 0; i < length(bindings); i++)
				if (bindings[i].ip == rule.ip)
					bindings[i].rules++;
		}
		else {
			push(unbound, rule);
		}
	});

	return { legacy: legacy, bindings: bindings, rules: rules, unbound: unbound };
}

/* USB-гаджет управления (карта S1): контроллер (UDC), netdev usb0 и его порт в
 * мосту br-mgmt. Пустое состояние — гаджет не собран (нет питания/драйвера). */
function gadget_info() {
	const udc = fs.readfile(GADGET_DIR + '/' + GADGET_NAME + '/UDC');

	return {
		udc: (type(udc) == 'string' && trim(udc) != '') ? trim(udc) : null,
		netdev: fs.stat(IFACE_DIR + '/usb0') != null,
		bridge_port: fs.stat(IFACE_DIR + '/br-mgmt/brif/usb0') != null
	};
}

/* Ответ вкладки «Диагностика» (карта S8). */
function diagnostics() {
	const st = status();
	const log = read_log();
	const eng = run_cmd(INITD + ' status');
	const sessions = st.sessions;
	let token = null;
	let source = 'none';

	for (let i = 0; i < length(sessions); i++) {
		const s = sessions[i];

		if (s.up === true)
			s.state = 'up';
		else if (s.redial != null)
			s.state = 'paused';
		else
			s.state = 'down';
	}

	/* Причина последнего отказа: сперва назначенная пауза повтора (движок уже
	 * разобрал код ошибки netifd/pppd — pb_redial_reason), затем разбор лога. */
	for (let i = 0; i < length(sessions); i++) {
		const r = sessions[i].redial;

		if (r != null && r.reason == 'auth') {
			token = 'auth';
			source = 'pause';
			break;
		}
	}

	if (token == null && length(log.lines) > 0) {
		token = diag_token(log.lines);
		source = 'log';
	}

	if (token == null)
		token = 'none';

	return {
		ok: true,
		error: null,
		ts: time(),
		ubus_error: st.ubus_error,
		engine: {
			available: (eng != null),
			status_rc: (eng != null) ? eng.rc : null,
			status_text: (eng != null) ? trim(eng.out) : null,
			state_dir: st.state_dir,
			lease_file: st.lease_file
		},
		procd: service_state(),
		sessions: sessions,
		cause: { token: token, source: source },
		log: { lines: log.lines, error: log.error, limit: DIAG_LOG_LINES, tags: LOG_TAGS },
		relay: relay_info(),
		/* Карты S12/S15: политика входящих по привязкам + фактические правила */
		inbound: inbound_info(sessions),
		gadget: gadget_info()
	};
}


return {
	'pppoe-bridge': {
		status: {
			/* Аргументов нет: вызывается из LuCI как rpc.declare({method: 'status'}). */
			call: function() {
				return status();
			}
		},
		diagnostics: {
			/* Данные вкладки «Диагностика» (карта S8): статус движка, procd,
			 * сессии с причиной отказа, лог, релей, usb-гаджет. */
			call: function() {
				return diagnostics();
			}
		}
	}
};
