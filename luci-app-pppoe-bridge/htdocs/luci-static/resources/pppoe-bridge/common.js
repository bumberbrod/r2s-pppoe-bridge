'use strict';
'require baseclass';
'require ui';
'require uci';

/*
 * Общие правила и помощники вкладок luci-app-pppoe-bridge (карта S3).
 *
 * Правила повторяют движок S2 (/usr/lib/pppoe-bridge/common.sh): форма обязана
 * отвергать ровно то, что движок молча пропустит, иначе админ «сохранит»
 * конфигурацию, которая не применится (движок пишет причину в syslog с тегом
 * pppoe-bridge, а в LuCI об этом никто не узнает):
 *   - имя сессии: [A-Za-z0-9_-], не длиннее PB_NAME_MAX=9 (устройство сессии —
 *     pppoe-<имя> — обязано уложиться в IFNAMSIZ−1=15) и не из PB_RESERVED_NAMES
 *     (pb_valid_name/pb_reserved_name);
 *   - MAC клиента: строго 'aa:bb:cc:dd:ee:ff' (pb_valid_mac), регистр в форме
 *     нормализуется к нижнему (движок сравнивает MAC как есть);
 *   - привязка: одна на сессию, MAC уникален (pb_filter_bindings);
 *   - enabled: отсутствует = включено, /^(0|no|false|off)$/ = выключено
 *     (pb_sessions);
 *   - релей (карта S11): relay.enabled отсутствует = ВЫКЛЮЧЕН
 *     (PB_DEF_RELAY_ENABLED=0, карта S9), список relay.mac — MAC как есть,
 *     мусор и повторы отброшены (pb_relay_macs/pb_filter_relay_macs).
 *
 * Значения опций формы — из таблицы docs/pppoe-engine.md §4.1 (там же диапазоны
 * и умолчания движка), поэтому в формах они не дублируются константами.
 *
 * Список сессий/привязок читается через uci (тот же источник, что у form.Map),
 * чтобы подписи в форме и содержимое /etc/config/pppoe-bridge не расходились.
 */

const CONFIG = 'pppoe-bridge';
const RELAY_SECTION = 'relay';		/* config relay 'relay' — секция релея (S6) */
const MAX_SESSIONS = 4;			/* решение 13.10.2026: 2–4 сессии на устройство */
const NAME_MAX = 9;			/* PB_NAME_MAX: pppoe-<имя> ≤ 15 (IFNAMSIZ−1) */
const RESERVED_NAMES = [ 'wan', 'lan', 'mgmt', 'loopback', 'globals' ];
const MACVLAN_PREFIX = 'pvmac';		/* PB_MACVLAN_PREFIX: устройства spoof-режима */
const INBOUND_MODES = [ 'all', 'none', 'ports' ];	/* PB_DEF_INBOUND_MODE=all (S12) */
const NAME_RE = /^[A-Za-z0-9_-]+$/;
const MAC_RE = /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/;
const PORT_RE = /^([0-9]{1,5})(?:-([0-9]{1,5}))?$/;
const FALSE_RE = /^(0|no|false|off)$/;

/*
 * Причины отказа spoof-режима (карта S10): машинные токены движка
 * (SPOOF_REASON в /tmp/pppoe-bridge/spoof.<сессия>, common.sh
 * pb_spoof_reason_text) → подписи через _().
 */
const SPOOF_REASON = {
	nobinding: _('no binding'),
	multibinding: _('more than one binding'),
	badmac: _('the bound MAC is malformed'),
	zeromac: _('the bound MAC is zero'),
	bcast: _('the bound MAC is broadcast'),
	notunicast: _('the bound MAC is not unicast'),
	selfmac: _('the bound MAC belongs to the device itself'),
	dupmac: _('the bound MAC is already used by another client MAC session')
};


/* --- чтение конфигурации ---------------------------------------------------- */

function sections(type) {
	return uci.sections(CONFIG, type) || [];
}

function isEnabled(section) {
	const v = (section.enabled != null) ? String(section.enabled) : '';
	return !FALSE_RE.test(v);
}

/*
 * Эффективное имя сессии. Движок берёт `option name`, если он задан (в конфиге,
 * правленом руками, секция может быть анонимной), иначе — имя секции. Форма
 * добавляет только именованные секции, но читать обязана так же, как движок:
 * иначе подпись сессии в UI разошлась бы с именем интерфейса pppoe-<имя>.
 */
function effName(section) {
	const n = (section.name != null) ? String(section.name) : '';
	return (n !== '') ? n : section['.name'];
}

function sessionList() {
	return sections('session').map(function(sec) {
		return {
			sid: sec['.name'],
			name: effName(sec),
			username: (sec.username != null) ? String(sec.username) : '',
			enabled: isEnabled(sec)
		};
	});
}

function liveSessions() {
	return sessionList().filter(function(s) { return s.enabled; });
}

function bindingList() {
	return sections('binding').map(function(sec) {
		return {
			sid: sec['.name'],
			mac: normalizeMac(sec.mac),
			session: (sec.session != null) ? String(sec.session) : ''
		};
	});
}

/* MAC, привязанный к сессии (или null), кроме секции-исключения. */
function bindingFor(sessionName, except_sid) {
	const hit = bindingList().filter(function(b) {
		return b.session === sessionName && b.sid !== except_sid;
	})[0];

	return hit ? hit.mac : null;
}


/* --- релей PPPoE (карта S11) ------------------------------------------------ */

/*
 * Секция relay (карта S6) — единственный источник настроек проброса. Опции
 * читаются ровно так, как их читает движок (pb_relay_load/pb_relay_macs):
 *   - enabled отсутствует → ВЫКЛЮЧЕН (PB_DEF_RELAY_ENABLED=0, карта S9);
 *     0/no/false/off → выключен, всё прочее — включён;
 *   - mac — список клиентов, которым разрешён проброс. Движок отбрасывает
 *     записи не по формату и повторы (pb_filter_relay_macs) и сравнивает MAC в
 *     нижнем регистре, поэтому форма показывает то же, что попадёт в правило.
 * Во вкладке «Проброс PPPoE» правятся только enabled и список mac; wan_if/lan_if
 * наследуют settings.wan_device/lan_device, maxsessions/timeout — умолчания
 * движка (docs/pppoe-relay.md §2–§3).
 */
function relaySection() {
	return uci.get(CONFIG, RELAY_SECTION) || {};
}

function relayEnabled() {
	const v = relaySection().enabled;

	/* Нет опции — релей выключен (умолчание образа и движка, карта S9). */
	return (v != null) ? !FALSE_RE.test(String(v)) : false;
}

function relayMacList() {
	const raw = relaySection().mac;
	const arr = Array.isArray(raw) ? raw : ((raw != null && String(raw) !== '') ? [ raw ] : []);
	const out = [], seen = {};

	for (let i = 0; i < arr.length; i++) {
		const mac = normalizeMac(arr[i]);

		/* Мусор и повторы движок молча пропускает — форма показывает ровно
		 * действующий набор, иначе «ACL N адресов» разошёлся бы с nft-правилом. */
		if (!MAC_RE.test(mac) || seen[mac])
			continue;

		seen[mac] = true;
		out.push(mac);
	}

	return out;
}


/* --- входящий форвардинг WAN→LAN (карты S12, S15) --------------------------- */

/*
 * Политика входящих — у КАЖДОЙ привязки (карта S15): option inbound_mode
 * (all|none|ports, нет опции = all) + list inbound_port. Правила повторяют
 * движок (pb_binding_policies/pb_valid_port_spec):
 *   - режим не из трёх значений — движок ОТКЛОНЯЕТ политику этой привязки (её
 *     правила не меняются), а не подставляет умолчание: опечатка не должна
 *     молча открыть или закрыть входящие. Поэтому форма показывает значение
 *     как есть;
 *   - запись порта — число 1..65535 или диапазон A-B (A ≤ B), пробелы по краям
 *     движок срезает, ведущие нули убирает, повторы схлопывает; запись с
 *     пробелом внутри ('22 23') или лишним дефисом — отказ всей политики.
 * Старая схема S12 (settings.inbound_mode/inbound_port) в форме не правится:
 * движок читает её только как УСТАРЕВШЕЕ умолчание для привязок без своей
 * опции, поэтому вкладка «Привязки» показывает предупреждение с текущим
 * значением и просит задать режим у привязки. Пока режим не задан, форма
 * показывает ДЕЙСТВУЮЩЕЕ значение (фикс К1 ревью S15): «all» в форме рядом с
 * legacy-'none' в конфиге — это расхождение с движком, а Save & Apply писал бы
 * это «all» в привязку (form.js parse: cfgvalue=null, formvalue=default).
 */
function bindingInboundMode(section) {
	const v = (section != null) ? section.inbound_mode : null;

	if (v != null && String(v) !== '')
		return String(v);

	const legacy = legacyInbound();

	return (legacy != null) ? legacy.mode : 'all';
}

/* Записи list inbound_port привязки как они лежат в конфиге (без разбора). */
function bindingInboundPortRaw(section) {
	const raw = (section != null) ? section.inbound_port : null;

	if (Array.isArray(raw))
		return raw.map(function(v) { return String(v); });

	return (raw != null && String(raw) !== '') ? [ String(raw) ] : [];
}

/* Нормализованный набор записей портов: как у движка — пробелы по краям
 * срезаны, ведущие нули убраны, повторы и негодные записи отброшены. */
function normalizePortList(raw) {
	const out = [], seen = {};

	(Array.isArray(raw) ? raw : []).forEach(function(v) {
		const p = normalizePort(v);

		if (p === '' || inboundPortError(p) != null || seen[p])
			return;

		seen[p] = true;
		out.push(p);
	});

	return out;
}

/* Действующий набор портов привязки: нормализован, повторы отброшены. */
function bindingInboundPortList(section) {
	return normalizePortList(bindingInboundPortRaw(section));
}

/*
 * Действующий список портов привязки (фикс К1 ревью S15). Источник выбирается
 * так же, как в pb_binding_policies (common.sh, выбор по emode):
 *   - у привязки есть СВОЯ опция inbound_mode → её же list inbound_port;
 *   - режим пришёл из устаревшей settings.inbound_mode → settings.inbound_port
 *     (иначе форма показала бы пустой список там, где движок открывает порты).
 * Записи нормализованы и дедуплицированы, как их видит движок; негодные
 * отброшены — их причина видна на вкладке «Диагностика».
 */
function bindingInboundPortsEffective(section) {
	const own = bindingInboundPortList(section);
	const own_mode = (section != null && section.inbound_mode != null &&
		String(section.inbound_mode) !== '') ? String(section.inbound_mode) : '';

	if (own_mode !== '')
		return own;

	const legacy = legacyInbound();

	if (legacy != null && legacy.mode === 'ports')
		return normalizePortList(legacy.ports);

	return own;
}

/* Устаревшая настройка S12 в секции settings: { mode, ports } или null. */
function legacyInbound() {
	const sec = uci.get(CONFIG, 'settings') || {};
	const mode = (sec.inbound_mode != null && String(sec.inbound_mode) !== '')
		? String(sec.inbound_mode)
		: null;
	const raw = sec.inbound_port;
	const ports = Array.isArray(raw)
		? raw.map(function(v) { return String(v); })
		: ((raw != null && String(raw) !== '') ? [ String(raw) ] : []);

	if (mode == null && ports.length === 0)
		return null;

	return { mode: mode || 'all', ports: ports };
}

function normalizePort(value) {
	let p = String(value == null ? '' : value).trim();

	/* Ведущие нули движок снимает (pb_trim_zeros): '022' и '22' — один порт,
	 * иначе форма показала бы два правила там, где движок сделает одно. */
	if (/^[0-9]+$/.test(p))
		p = String(parseInt(p, 10));
	else if (/^[0-9]+-[0-9]+$/.test(p))
		p = p.split('-').map(function(x) { return String(parseInt(x, 10)); }).join('-');

	return p;
}


/* --- проверки --------------------------------------------------------------- */

function normalizeMac(value) {
	return String(value == null ? '' : value).trim().toLowerCase();
}

/* Возвращает текст ошибки для имени сессии или null, если имя допустимо. */
function nameError(name, sid) {
	name = String(name == null ? '' : name).trim();

	if (name === '')
		return _('Session name is required');
	if (!NAME_RE.test(name))
		return _('Allowed: letters, digits, "-" and "_"');
	if (name.length > NAME_MAX)
		return _('No more than %d characters: the session device is named pppoe-<name>').format(NAME_MAX);
	if (RESERVED_NAMES.indexOf(name) >= 0)
		return _('Name is taken by a built-in interface (%s)').format(RESERVED_NAMES.join(', '));
	/* Имена pvmacN заняты macvlan-устройствами spoof-режима (карта S10):
	 * секция сети с тем же именем перекрыла бы устройство. */
	if (name.indexOf(MACVLAN_PREFIX) === 0)
		return _('Names starting with \"%s\" are reserved for the macvlan devices of the client MAC mode').format(MACVLAN_PREFIX);
	if (sections('session').filter(function(sec) {
		/* Движок ключует сессии по эффективному имени (option name приоритетнее
		 * sid — common.sh pb_sessions), поэтому «имя занято» — про него, иначе
		 * две секции схлопнулись бы в одну pppoe-<имя>. */
		return effName(sec) === name && sec['.name'] !== sid;
	}).length > 0)
		return _('A session with this name already exists');

	return null;
}

/* Возвращает текст ошибки для MAC или null, если MAC допустим. */
function macError(mac, sid) {
	const m = normalizeMac(mac);

	if (m === '')
		return _('Client MAC is required');
	if (!MAC_RE.test(m))
		return _('MAC format: aa:bb:cc:dd:ee:ff');

	const dup = bindingList().filter(function(b) {
		return b.mac === m && b.sid !== sid;
	})[0];

	if (dup)
		return _('This MAC is already bound to session "%s"').format(dup.session || '?');

	return null;
}

/* Возвращает текст ошибки для одной записи ACL релея (карта S11) или null.
 * Пустая строка ошибкой не считается: DynamicList не добавляет пустых записей,
 * а пустой список — это штатное «все клиенты LAN» (docs/pppoe-relay.md §2). */
function relayMacError(value) {
	const m = normalizeMac(value);

	if (m === '')
		return null;
	if (!MAC_RE.test(m))
		return _('MAC format: aa:bb:cc:dd:ee:ff');

	return null;
}

/* Возвращает текст ошибки для одной записи inbound_port (карта S12) или null.
 * Пустая строка ошибкой не считается: DynamicList не добавляет пустых записей. */
function inboundPortError(value) {
	const v = normalizePort(value);

	if (v === '')
		return null;

	const m = PORT_RE.exec(v);

	if (!m)
		return _('Port or range: a number 1..65535 or A-B (for example 5900 or 8080-8090)');

	const first = parseInt(m[1], 10);
	const last = (m[2] != null) ? parseInt(m[2], 10) : first;

	if (first < 1 || first > 65535 || last < 1 || last > 65535)
		return _('Port must be within 1..65535');
	if (first > last)
		return _('The range start is greater than its end');

	return null;
}

/* Возвращает текст ошибки для выбора сессии в привязке или null. */
function sessionError(sessionName, sid) {
	if (sessionName == null || sessionName === '')
		return _('No session selected');

	const live = liveSessions().filter(function(s) { return s.name === sessionName; });

	if (live.length === 0)
		return _('Session "%s" is disabled or deleted — a binding to it does not work').format(sessionName);

	const mac = bindingFor(sessionName, sid);

	if (mac)
		return _('Session "%s" already has MAC %s bound (a session has one binding)').format(sessionName, mac);

	return null;
}

/* Сессий в конфиге не меньше предела — добавлять нельзя. */
function atSessionLimit() {
	return sections('session').length >= MAX_SESSIONS;
}


/* --- вывод ------------------------------------------------------------------ */

function formatUptime(seconds) {
	let s = parseInt(seconds, 10);

	if (!isFinite(s) || s < 0)
		return null;

	const d = Math.floor(s / 86400);
	const h = Math.floor((s % 86400) / 3600);
	const m = Math.floor((s % 3600) / 60);

	s = s % 60;

	if (d > 0)
		return _('%dd %dh').format(d, h);
	if (h > 0)
		return _('%dh %dm %ds').format(h, m, s);
	if (m > 0)
		return _('%dm %ds').format(m, s);

	return _('%ds').format(s);
}

function formatLeaseLeft(seconds) {
	const s = parseInt(seconds, 10);

	if (!isFinite(s) || s < 0)
		return null;
	if (s >= 3600)
		return _('%dm').format(Math.round(s / 60));

	return _('%ds').format(s);
}

/* Токен причины отказа spoof-режима (карта S10) → подпись. */
function spoofReason(token) {
	return SPOOF_REASON[token] || String(token == null ? '' : token);
}


/*
 * Строка «добавить» для TypedSection с именованными секциями (сессии).
 * Штатная form.TypedSection.renderSectionAdd здесь не годится: она проверяет имя
 * валидатором 'uciname' (/^[a-zA-Z0-9_]+$/ — без «-», который движок разрешает)
 * и не знает ни про занятые/зарезервированные имена, ни про предел сессий.
 */
function renderSessionAdd(section, extra_class) {
	const createEl = E('div', { 'class': 'cbi-section-create' });

	if (extra_class != null)
		createEl.classList.add(extra_class);

	if (atSessionLimit()) {
		createEl.appendChild(E('em', {},
			_('Limit reached: no more than %d sessions per device').format(MAX_SESSIONS)));
		return createEl;
	}

	if (section.map.readonly)
		return createEl;

	const nameEl = E('input', {
		'type': 'text',
		'class': 'cbi-section-create-name',
		'placeholder': _('session name, up to %d characters').format(NAME_MAX)
	});

	const addBtn = E('button', {
		'class': 'cbi-button cbi-button-add',
		'disabled': true,
		'click': ui.createHandlerFn(section, function(ev) {
			if (nameEl.classList.contains('cbi-input-invalid'))
				return;

			return section.handleAdd(ev, nameEl.value);
		})
	}, [ _('Add session') ]);

	createEl.appendChild(E('div', {}, [ nameEl, addBtn ]));

	ui.addValidator(nameEl, 'string', true, function(v) {
		const err = nameError(v, null);

		addBtn.disabled = (err != null);

		return (err != null) ? err : true;
	}, 'blur', 'keyup');

	return createEl;
}


return baseclass.extend({
	CONFIG: CONFIG,
	RELAY_SECTION: RELAY_SECTION,
	MAX_SESSIONS: MAX_SESSIONS,
	NAME_MAX: NAME_MAX,
	RESERVED_NAMES: RESERVED_NAMES,

	sections: sections,
	isEnabled: isEnabled,
	effName: effName,
	sessionList: sessionList,
	liveSessions: liveSessions,
	bindingList: bindingList,
	bindingFor: bindingFor,

	relaySection: relaySection,
	relayEnabled: relayEnabled,
	relayMacList: relayMacList,
	relayMacError: relayMacError,

	inboundMode: bindingInboundMode,
	inboundPortRaw: bindingInboundPortRaw,
	inboundPortList: bindingInboundPortList,
	inboundPortsEffective: bindingInboundPortsEffective,
	inboundPortError: inboundPortError,
	legacyInbound: legacyInbound,
	INBOUND_MODES: INBOUND_MODES,

	normalizeMac: normalizeMac,
	nameError: nameError,
	macError: macError,
	sessionError: sessionError,
	atSessionLimit: atSessionLimit,
	MACVLAN_PREFIX: MACVLAN_PREFIX,

	formatUptime: formatUptime,
	formatLeaseLeft: formatLeaseLeft,
	spoofReason: spoofReason,

	renderSessionAdd: renderSessionAdd
});
