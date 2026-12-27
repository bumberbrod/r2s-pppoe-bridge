#!/usr/bin/env node
'use strict';

/*
 * tests/luci-views/views-test.js — хостовый прогон вкладок luci-app-pppoe-bridge
 * (карта S3) без устройства и без браузера.
 *
 * Что здесь проверяется и как именно:
 *
 *  1. Загрузка вкладок повторяет загрузчик LuCI (luci.js, require()):
 *     у файла считываются ведущие строковые директивы ('use strict'; 'require
 *     form'; …), зависимости подставляются аргументами, тело исполняется как
 *     тело функции — поэтому верхнеуровневый return view.extend({…}) работает
 *     так же, как в браузере. Опечатка в директиве или синтаксисе = падение
 *     здесь же.
 *  2. Каркас подменён заглушками `view`/`form`/`uci`/`rpc`/`ui`/`dom`/`fs`,
 *     которые ведут себя как реальные в той части, которую используют вкладки:
 *     form.Map/TypedSection/NamedSection/Value/ListValue/Flag/DummyValue
 *     записывают объявления, ui.addValidator применяет функцию проверки ввода,
 *     ui.createHandlerFn вызывает обработчик с ctx, а глобальный `E` повторяет
 *     `L.dom.create` (массив → DocumentFragment через create() поэлементно,
 *     Promise внутри → TypeError). Это не украшение: ветка Ф1 ревью S3
 *     (`E([m.render(), …])`) при такой заглушке падает так же, как в браузере,
 *     а сторож `thenablesIn()` не даёт вернуть из `render()` дерево с промисами.
 *  3. `uci` — настоящая эмуляция поверх UCI-файла (JSON-модель готовит
 *     tests/ucode/uci2json.py из реального /etc/config/pppoe-bridge или из
 *     /etc/pppoe-bridge.example), с set/add/remove/save. Сохранение формы
 *     повторяет CBIAbstractValue.parse() из form.js: невалидное значение —
 *     ошибка, пустое — удаление опции (rmempty) либо ошибка «must not be
 *     empty», изменившееся — write() (включая переопределённый write для MAC).
 *     Результат сериализуется в UCI-текст, и его дальше разбирает ДВИЖОК
 *     (tests/luci-app-test.sh вызывает pb_sessions/pb_bindings из common.sh):
 *     так проверяется, что имена опций и значения, которые пишет форма, —
 *     ровно то, что читает движок.
 *  4. Проверки значений (имя сессии, MAC, лимит сессий, привязка только к живой
 *     сессии) выполняются вызовами самих функций вкладок с таблицей случаев.
 *  5. Пустое состояние: вкладка статуса рендерится с ответом rpcd без сессий и
 *     с ответом об ошибке — исключений быть не должно.
 *
 * Запуск (из tests/luci-app-test.sh):
 *   LUCI_TEST_UCI_JSON=... LUCI_TEST_STATUS_JSON=... LUCI_TEST_OUT=... \
 *     node tests/luci-views/views-test.js
 */

const fs = require('fs');
const path = require('path');

const REPO = path.resolve(__dirname, '..', '..');
const APP = path.join(REPO, 'luci-app-pppoe-bridge');
const VIEWDIR = path.join(APP, 'htdocs', 'luci-static', 'resources');

const UCI_JSON = process.env.LUCI_TEST_UCI_JSON || '';
const STATUS_JSON = process.env.LUCI_TEST_STATUS_JSON || '';
const DIAG_JSON = process.env.LUCI_TEST_DIAG_JSON || '';
const OUT_DIR = process.env.LUCI_TEST_OUT || '';

let PASS = 0, FAIL = 0;
const ok = (m) => { PASS++; console.log('  \x1b[32mOK\x1b[0m   ' + m); };
const no = (m) => { FAIL++; console.log('  \x1b[31mFAIL\x1b[0m ' + m); };
const step = (m) => { console.log('\n== ' + m); };

function check(cond, msg, extra) {
	if (cond) ok(msg); else no(msg + (extra !== undefined ? ' (' + extra + ')' : ''));
}

function eq(actual, expected, msg) {
	check(actual === expected, msg, 'получено ' + JSON.stringify(actual) +
		', ожидалось ' + JSON.stringify(expected));
}


/* ======================= минимальный DOM ================================== */

const SQ = String.fromCharCode(39);

class El {
	constructor(tag) {
		this.tagName = tag;
		this.nodeType = 1;		/* L.dom.elem(): проверка 'nodeType' in e */
		this.attributes = {};
		this.children = [];
		this.value = '';
		this.disabled = false;
		this._classes = new Set();

		this.classList = {
			add: (...cs) => cs.forEach((c) => this._classes.add(c)),
			remove: (...cs) => cs.forEach((c) => this._classes.delete(c)),
			contains: (c) => this._classes.has(c)
		};
	}

	appendChild(child) {
		if (child != null)
			this.children.push(child);
		return child;
	}

	setAttribute(k, v) { this.attributes[k] = v; }
	getAttribute(k) { return (k in this.attributes) ? this.attributes[k] : null; }
	removeAttribute(k) { delete this.attributes[k]; }
	addEventListener() {}
	dispatchEvent() { return true; }
	blur() {}
	querySelector() { return null; }
	querySelectorAll() { return []; }
}

/*
 * E(tag|node|array, attrs, children) — семантика L.dom.create() из luci.js
 * (cbi.js:916 `function E() { return L.dom.create.apply(L.dom, arguments) }`):
 *
 *   - массив разворачивается в DocumentFragment, и КАЖДЫЙ элемент проходит через
 *     create() — то есть Promise в массиве падает на html.charCodeAt(0)
 *     (TypeError: html.charCodeAt is not a function), как в браузере;
 *   - узел (nodeType) возвращается как есть;
 *   - строка с '<' в начале — HTML-разметка (заглушка её не разбирает и падает
 *     громко: тихо вернуть «что-нибудь» значило бы простить ошибку);
 *   - всё остальное (Promise, число, null) — та же TypeError, что у настоящего
 *     create(), а не «умное» поведение.
 *
 * Единственное намеренное расхождение — атрибут `class`: заглушка кладёт его в
 * classList (так его ищут проверки через findByClass), а не в setAttribute
 * ('class'), как L.dom.attr. К семантике create() это не относится.
 *
 * Держать эту семантику обязательно: прежняя заглушка возвращала массив как есть
 * и пропускала промисы внутрь дерева, из-за чего прогон был структурно слеп к
 * E([m.render(), …]) — вкладка «Управление» была мёртвой в браузере при зелёных
 * 132/0 (находки Ф1/Ф3 ревью S3).
 */
function elem(e) {
	return (e != null && typeof(e) == 'object' && 'nodeType' in e);
}

function E(html, attr, data) {
	let el;

	if (!(attr instanceof Object) || Array.isArray(attr))
		data = attr, attr = null;

	if (Array.isArray(html)) {
		el = new El('#document-fragment');

		for (let i = 0; i < html.length; i++)
			el.appendChild(E(html[i]));
	}
	else if (elem(html)) {
		el = html;
	}
	else if (html.charCodeAt(0) === 60) {
		throw new Error('заглушка L.dom.create не разбирает HTML-разметку: ' + html);
	}
	else {
		el = new El(String(html));
	}

	if (!el)
		return null;

	if (attr) {
		for (const k in attr) {
			if (k == 'class')
				String(attr[k] || '').split(/\s+/).filter((c) => c).forEach((c) => el.classList.add(c));
			else if (k == 'disabled')
				el.disabled = !!attr[k];
			else
				el.attributes[k] = attr[k];
		}
	}

	(Array.isArray(data) ? data : [ data ]).forEach((c) => el.appendChild(c));

	return el;
}

/*
 * Сторож Ф3: в дереве, которое вкладка вернула из render(), Promise быть не
 * должно. L.dom.create() промисы не ждёт (падает), а если вкладка положит промис
 * внутрь уже готового узла — LuCI вставит в DOM не узел, а объект обещания.
 */
function thenablesIn(node, acc) {
	acc = acc || [];

	if (node == null)
		return acc;

	if (typeof(node.then) == 'function') {
		acc.push(node);
		return acc;
	}

	if (Array.isArray(node)) {
		node.forEach((n) => thenablesIn(n, acc));
		return acc;
	}

	if (node instanceof El)
		node.children.forEach((c) => thenablesIn(c, acc));

	return acc;
}

function checkNoThenables(node, what) {
	const bad = thenablesIn(node);

	check(bad.length === 0, what + ': в дереве нет Promise (вкладка дождалась карт)',
		bad.length + ' промис(ов)');
}

/* Обход дерева — для проверок «что отрисовано». */
function textOf(node) {
	if (node == null) return '';
	if (Array.isArray(node)) return node.map(textOf).join(' ');
	if (typeof(node) == 'string') return node;
	if (typeof(node) == 'number') return String(node);
	if (node instanceof El)
		return node.children.map(textOf).join(' ') + ' ' + Object.values(node.attributes).join(' ');
	return '';
}

function findByClass(node, cls, acc) {
	acc = acc || [];
	if (Array.isArray(node)) { node.forEach((n) => findByClass(n, cls, acc)); return acc; }
	if (node instanceof El) {
		if (node._classes.has(cls)) acc.push(node);
		node.children.forEach((c) => findByClass(c, cls, acc));
	}
	return acc;
}


/* ========================= журнал вызовов ================================= */

const calls = { notifications: [], modal: null, reconnect: [], exec: [], added: [], removed: [] };

/*
 * Сторож i18n (карта S7): все пользовательские строки вкладок обязаны проходить
 * через _(). Сюда попадает каждый аргумент _() — потом tests/luci-app-test.sh
 * сверяет этот набор с po/templates/pppoe-bridge.pot (строка, которой нет в
 * шаблоне, не переведётся никогда).
 */
const msgids = new Set();

function notificationText() {
	return calls.notifications.map((n) => textOf(n.children)).join(' | ');
}


/* ======================= заглушка LuCI (view/form/…) ====================== */

/* baseclass из luci.js: класс с extend()/singleton() — вкладкам нужен минимум. */
const baseclass = {
	extend(proto) {
		function Klass() { Object.assign(this, proto); }
		Klass.prototype = proto;
		Klass.extend = baseclass.extend;
		Klass.singleton = baseclass.singleton;
		return Klass;
	},
	singleton(proto) { return Object.assign({}, proto); }
};

/* view из luci.js: вкладка — класс, LuCI инстанцирует его и зовёт load()/render(). */
const view = {
	extend(proto) {
		function Klass() { Object.assign(this, proto); }
		Klass.prototype = proto;
		return Klass;
	}
};

/* --- запись объявлений формы --------------------------------------------- */

const maps = [];

function ValueBase(map, section, option, title, description) {
	this.map = map;
	this.section = section;
	this.option = option;
	this.title = title;
	this.description = description || '';
	this.rmempty = true;
	this.optional = false;
	this.default = null;
	this.values = [];
	this.declared = { datatype: null, password: false, readonly: null };
}

ValueBase.prototype.value = function (val, label) {
	this.values.push([ val, label ]);
	return this;
};

/* form.js: o.depends('опция', 'значение') — строка видна только при этом
 * значении опции (вкладка «Проброс» прячет список портов вне режима ports). */
ValueBase.prototype.depends = function (...args) {
	this.dependsOn = (this.dependsOn || []).concat([ args ]);
	return this;
};

/*
 * CBIAbstractValue.cfgvalue()/formvalue() из form.js:
 *   - cfgvalue — значение опции из uci (вкладка может переопределить, как
 *     management.js для адреса устройства или bindings.js для действующего
 *     режима входящих);
 *   - formvalue — значение виджета ПОСЛЕ render(): renderWidget() берёт
 *     `(cfgvalue != null) ? cfgvalue : this.default`. Виджетов в прогоне нет,
 *     поэтому formvalue повторяет именно это правило — иначе Save & Apply
 *     эмулировался бы не так, как в браузере (дефект К1 ревью S15: при
 *     cfgvalue=null parse() писал в конфиг default 'all').
 */
ValueBase.prototype.cfgvalue = function (section_id) {
	return uci.get(this.map.config, section_id, this.option);
};

ValueBase.prototype.formvalue = function (section_id) {
	const cval = this.cfgvalue(section_id);

	return (cval != null) ? cval : this.default;
};

function TypedSectionStub(map, sectiontype, title, description) {
	this.map = map;
	this.sectiontype = sectiontype;
	this.title = title;
	this.description = description || '';
	this.addremove = false;
	this.anonymous = false;
	this.options = [];
	this.addbtntitle = null;
	this.delbtntitle = null;
	if (map) map.sections.push(this);
}

TypedSectionStub.prototype.option = function (cls, name, title, description) {
	const o = new cls(this.map, this, name, title, description);
	this.options.push(o);
	return o;
};

TypedSectionStub.prototype.cfgsections = function () {
	return uci.sections(this.map.config, this.sectiontype).map((s) => s['.name']);
};

/* Штатные точки расширения: вкладки вызывают их через .call(this, …) */
TypedSectionStub.prototype.handleAdd = function (ev, name) {
	calls.added.push(name);
	return Promise.resolve();
};

TypedSectionStub.prototype.handleRemove = function (section_id, ev) {
	calls.removed.push(section_id);
	return Promise.resolve();
};

TypedSectionStub.prototype.renderSectionAdd = function () {
	return E('div', { 'class': 'cbi-section-create' });
};

/*
 * DynamicList (карта S11): виджет «список значений» (ui.DynamicList) поверх
 * CBIValue. От Value отличается только тем, как LuCI читает/пишет значение:
 * массив строк (UCI list), а datatype/validate проверяют КАЖДУЮ запись.
 * Для прогона достаточно помечать класс: проверки смотрят полосу `kind`.
 */
function DynamicListStub(map, section, option, title, description) {
	ValueBase.call(this, map, section, option, title, description);
	this.kind = 'dynamiclist';
}

DynamicListStub.prototype = Object.create(ValueBase.prototype);
DynamicListStub.prototype.constructor = DynamicListStub;

function NamedSectionStub(map, section, sectiontype, title, description) {
	this.map = map;
	this.section = section;
	this.sectiontype = sectiontype;
	this.title = title;
	this.description = description || '';
	this.options = [];
	this.addremove = false;
	if (map) map.sections.push(this);
}

NamedSectionStub.prototype.option = TypedSectionStub.prototype.option;
NamedSectionStub.prototype.cfgsections = function () { return [ this.section ]; };

function MapStub(config, title, description) {
	this.config = config;
	this.title = title;
	this.description = description || '';
	this.parsechain = [ config ];
	this.sections = [];
	this.data = uci;
	this.readonly = null;
	maps.push(this);
}

MapStub.prototype.chain = function (config) {
	if (this.parsechain.indexOf(config) < 0)
		this.parsechain.push(config);
	return this;
};

MapStub.prototype.section = function (cls, ...args) {
	return new cls(this, ...args);
};

MapStub.prototype.render = function () {
	return Promise.resolve(E('div', { 'class': 'cbi-map' }));
};

MapStub.prototype.save = function () { return Promise.resolve(); };
MapStub.prototype.findElement = function () { return null; };

const form = {
	Map: MapStub,
	TypedSection: TypedSectionStub,
	NamedSection: NamedSectionStub,
	Value: ValueBase,
	ListValue: ValueBase,
	Flag: ValueBase,
	DummyValue: ValueBase,
	Button: ValueBase,
	SectionValue: ValueBase,
	DynamicList: DynamicListStub
};

/* --- ui ------------------------------------------------------------------ */

const ui = {
	addValidator(field, type, optional, vfunc) {
		const run = function () {
			const res = vfunc(field.value);

			if (res === true)
				field.classList.remove('cbi-input-invalid');
			else
				field.classList.add('cbi-input-invalid');

			return res;
		};

		run();
		return run;
	},

	createHandlerFn(ctx, fn, ...args) {
		if (typeof(fn) == 'string')
			fn = ctx[fn];

		return function () {
			const ev = { currentTarget: Object.assign(new El('button'), { classList: new El('b').classList }) };
			return fn.apply(ctx, args.concat([ ev ]));
		};
	},

	addNotification(title, children, ...classes) {
		calls.notifications.push({ title, children, classes });
	},

	showModal(title) { calls.modal = title; },
	hideModal() { calls.modal = null; },
	awaitReconnect(...hosts) { calls.reconnect.push(hosts); },
	changes: { apply() {} },
	tabs: { initTabGroup() {} }
};

/* --- dom ----------------------------------------------------------------- */

const dom = {
	append(node, children) {
		(Array.isArray(children) ? children : [ children ]).forEach((c) => node.appendChild(c));
		return node;
	},
	content(node, children) {
		node.children = [];
		dom.append(node, children);
		return node;
	}
};

/* --- rpc ----------------------------------------------------------------- */

let statusPayload = STATUS_JSON ? JSON.parse(fs.readFileSync(STATUS_JSON, 'utf8')) : null;
let diagPayload = DIAG_JSON ? JSON.parse(fs.readFileSync(DIAG_JSON, 'utf8')) : null;

const rpc = {
	declare(spec) {
		return function () {
			if (spec.object == 'pppoe-bridge' && spec.method == 'status') {
				if (statusPayload && statusPayload.__error)
					return Promise.reject(new Error(statusPayload.__error));

				return Promise.resolve(statusPayload);
			}

			if (spec.object == 'pppoe-bridge' && spec.method == 'diagnostics') {
				if (diagPayload && diagPayload.__error)
					return Promise.reject(new Error(diagPayload.__error));

				return Promise.resolve(diagPayload);
			}

			return Promise.resolve(null);
		};
	}
};

/* --- fs ------------------------------------------------------------------ */

/* Ответ на команды сброса задаёт проверка Ф2 (по умолчанию — успех).
 * Значение — объект с ключами по командам: { firstboot: <ответ>,
 * reboot: <ответ> }, где <ответ> — { code: N } (код возврата),
 * { reject: Error } (Promise.reject) или { resolve: <значение> }. */
let resetReply = null;

function resetAnswer(command) {
	if (resetReply == null)
		return null;

	const r = resetReply[command == '/sbin/reboot' ? 'reboot' : 'firstboot'];

	return (r === undefined) ? null : r;
}

const fsModule = {
	exec(command, params) {
		calls.exec.push([ command ].concat(params || []));

		const r = resetAnswer(command);

		if (r != null) {
			if (r.reject != null)
				return Promise.reject(r.reject);

			if (r.resolve !== undefined)
				return Promise.resolve(r.resolve);

			return Promise.resolve({ code: r.code, stdout: '', stderr: '' });
		}

		return Promise.resolve({ code: 0, stdout: '', stderr: '' });
	}
};


/* ======================= эмуляция uci ==================================== */

const model = JSON.parse(fs.readFileSync(UCI_JSON, 'utf8'));

function sectionList(config, type) {
	const pkg = model[config] || {};
	const names = Object.keys(pkg).filter((n) => !type || pkg[n]['.type'] === type);
	return names.map((n) => Object.assign({}, pkg[n], { '.name': n }));
}

const uci = {
	load() { return Promise.resolve(); },
	loadPackage() { return Promise.resolve(); },

	sections: sectionList,

	get(config, section, option) {
		const pkg = model[config] || {};
		const sec = pkg[section];

		if (!sec) return null;
		if (option == null) return sec;

		return (sec[option] !== undefined) ? sec[option] : null;
	},

	set(config, section, option, value) {
		const pkg = model[config] || (model[config] = {});
		const sec = pkg[section] || (pkg[section] = { '.type': 'session', '.name': section, '.anonymous': false });

		if (value == null || value === '')
			delete sec[option];
		else
			sec[option] = value;
	},

	add(config, type, name) {
		const pkg = model[config] || (model[config] = {});

		let sid = name;

		if (!sid) {
			let i = 0;
			do { sid = 'cfg' + (100000 + i).toString(16); i++; } while (pkg[sid]);
		}

		if (pkg[sid]) {
			pkg[sid]['.type'] = type;
			return sid;
		}

		pkg[sid] = { '.type': type, '.name': sid, '.anonymous': !name, '.index': Object.keys(pkg).length };
		return sid;
	},

	remove(config, section) {
		if (model[config]) delete model[config][section];
	},

	/* uci.js unset(config, section, option) — form.js зовёт его из parse(),
	 * когда опция скрыта (depends) или очищена: удаляется только опция. */
	unset(config, section, option) {
		const pkg = model[config] || {};
		const sec = pkg[section];

		if (sec != null && option != null)
			delete sec[option];
	},

	/* Сериализация в UCI-текст — та же схема кавычек, что у libuci (uci commit).
	 * only — список пакетов (для формы luci-app-pppoe-bridge это pppoe-bridge:
	 * карта «Управление» читает ещё и network, но не пишет в него). */
	save(only) {
		const pick = only ? (Array.isArray(only) ? only : [ only ]) : Object.keys(model);
		const out = [];

		for (const config of pick) {
			if (!model[config])
				continue;

			out.push('# /etc/config/' + config + ' — как это выглядит после правки формой LuCI');
			for (const name of Object.keys(model[config])) {
				const sec = model[config][name];

				out.push('config ' + sec['.type'] + ' ' + uciQuote(name));
				for (const key of Object.keys(sec)) {
					if (key.charAt(0) == '.')
						continue;
					const val = sec[key];
					if (Array.isArray(val))
						val.forEach((v) => out.push('\tlist ' + key + ' ' + uciQuote(v)));
					else
						out.push('\toption ' + key + ' ' + uciQuote(val));
				}
			}
		}

		return out.join('\n') + '\n';
	}
};

function uciQuote(value) {
	return SQ + String(value).split(SQ).join(SQ + '\\' + SQ + SQ) + SQ;
}


/* ======================= загрузчик вкладок =============================== */

const REQ_RE = /^require[ \t]+(\S+)(?:[ \t]+as[ \t]+([a-zA-Z_]\S*))?$/;
const STRICT_RE = /^use[ \t]+strict$/;

const modules = {
	baseclass,
	view,
	form,
	uci,
	rpc,
	ui,
	dom,
	fs: fsModule,
	'pppoe-bridge.common': null	/* заполняется при первом require */
};

/* Директивы читаются как в luci.js: ведущие строковые литералы-инструкции. */
function scanDirectives(source) {
	const deps = [], args = [];
	const lines = source.split('\n');

	for (let i = 0; i < lines.length; i++) {
		const line = lines[i].trim();

		if (!line)
			continue;
		if (!/^'.*';?$/.test(line))
			break;

		const content = line.replace(/^'/, '').replace(/';?$/, '');

		if (STRICT_RE.test(content))
			continue;

		const m = REQ_RE.exec(content);

		if (!m)
			break;

		deps.push(m[1]);
		args.push(m[2] || m[1].replace(/[^a-zA-Z0-9_]/g, '_'));
	}

	return { deps, args };
}

/* path модуля → файл: 'pppoe-bridge.common' → view/pppoe-bridge/common.js */
function fileFor(name) {
	return path.join(VIEWDIR, name.replace(/\./g, '/') + '.js');
}

function loadModule(name) {
	if (modules[name] != null)
		return modules[name];

	const file = fileFor(name);

	if (!fs.existsSync(file))
		throw new Error('нет модуля ' + name + ' (' + file + ')');

	const source = fs.readFileSync(file, 'utf8');
	const { deps, args } = scanDirectives(source);
	const instances = deps.map(loadModule);

	const factory = new Function('window', 'document', 'L', ...args, source);
	const klass = factory(global.window, global.document, global.L, ...instances);

	/* Класс (view.extend) LuCI инстанцирует; модуль-синглтон (baseclass.singleton)
	 * уже является готовым объектом — его берём как есть. */
	const instance = (typeof(klass) == 'function') ? new klass() : klass;

	modules[name] = instance;
	return instance;
}


/* ======================= глобальные окружения ============================ */

String.prototype.format = function (...args) {
	let i = 0;

	return this.replace(/%%|%[sdiJ%]/g, (m) => {
		if (m === '%%') return '%';
		const v = args[i++];
		if (m === '%J') return JSON.stringify(v);
		/* Как в cbi.js (case 'd'): Math.floor(+param || 0) — нечисловой
		 * аргумент (например '?') печатается как 0, а не NaN. */
		if (m === '%d') return String(Math.floor(+v || 0));
		if (m === '%i') return String(parseInt(v, 10));
		return (v == null) ? '' : String(v);
	});
};

function _(s) {
	msgids.add(String(s));
	if (arguments.length > 1) {
		const args = Array.prototype.slice.call(arguments, 1);
		return String(s).replace(/%[sdJ]/g, () => String(args.shift()));
	}
	return s;
}

function N_(n, s, p) { return (n === 1) ? s : p; }

const window = global;
const document = { getElementById: () => new El('div'), body: new El('body'), querySelector: () => null };
const L = { env: {}, bind: (fn, ctx, ...args) => fn.bind(ctx, ...args), raise() {}, error() {}, isObject: (v) => v != null && typeof(v) == 'object' };

global.window = window;
global.document = document;
global.L = L;
global.E = E;
global._ = _;
global.N_ = N_;
global.confirm = () => false;

let PB = null;


/* ======================= проверки ======================================== */

async function viewSessions() {
	step('A. Вкладка «Сессии PPPoE» (sessions.js)');

	maps.length = 0;
	const inst = loadModule('view.pppoe-bridge.sessions');

	await inst.load();
	const node = await inst.render();

	check(!(node instanceof Promise), 'вкладка рендерится синхронно (возвращён узел)');
	checkNoThenables(node, 'вкладка «Сессии PPPoE»');

	const m = maps[0];
	eq(m && m.config, 'pppoe-bridge', 'карта читает /etc/config/pppoe-bridge');

	const s = m.sections[0];
	eq(s.sectiontype, 'session', 'секция — список session[]');
	eq(s.anonymous, false, 'секция именованная: имя сессии = имя секции');
	eq(s.addremove, true, 'секции можно добавлять/удалять');

	const names = s.options.map((o) => o.option);
	['username', 'password', 'enabled', 'addr_mode', 'client_mac_mode'].forEach((n) =>
		check(names.indexOf(n) >= 0, 'объявлена опция ' + n));

	const user = s.options.find((o) => o.option == 'username');
	const pass = s.options.find((o) => o.option == 'password');
	const en = s.options.find((o) => o.option == 'enabled');
	const mode = s.options.find((o) => o.option == 'addr_mode');

	eq(!!user.password, false, 'логин — обычное поле');
	eq(pass.declared.password || pass.password, true, 'пароль — поле password (скрытый ввод)');
	eq(user.rmempty, false, 'логин не может быть пустым (rmempty=false)');
	eq(pass.rmempty, false, 'пароль не может быть пустым');
	eq(en.default, '1', 'новая сессия по умолчанию включена');
	eq(en.rmempty, false, 'enabled всегда записывается явно');
	eq(mode.values.map((v) => v[0]).join(','), ',net30,net24,strict32',
		'addr_mode: пусто (как в общих настройках) | net30 | net24 | strict32');

	/* S10: чекбокс «MAC клиента на WAN» — флаг с подсказкой про одну привязку. */
	const cmm = s.options.find((o) => o.option == 'client_mac_mode');
	check(cmm != null, 'client_mac_mode объявлен в секции сессии');
	eq(cmm.default, '0', 'client_mac_mode по умолчанию выключен (обратная совместимость)');
	check(String(cmm.description || '').indexOf('Exactly one binding') >= 0,
		'подсказка client_mac_mode требует ровно одну привязку');

	eq(user.validate('wan1', 'login@isp'), true, 'логин принимается');
	check(user.validate('wan1', '') !== true, 'пустой логин отвергается');
	check(user.validate('wan1', '   ') !== true, 'логин из пробелов отвергается');
	check(pass.validate('wan1', '') !== true, 'пустой пароль отвергается');

	/* Строка «добавить сессию»: своя проверка имени и предел MAX_SESSIONS. */
	const addEl = s.renderSectionAdd(null);
	const nameInput = addEl.children[0].children[0];
	const addBtn = addEl.children[0].children[1];

	check(nameInput instanceof El && addBtn instanceof El, 'строка добавления: поле имени и кнопка');

	nameInput.value = '';
	nameInput.classList.add('cbi-input-invalid');
	check(!!addBtn.disabled, 'пустое имя — кнопка «Добавить» заблокирована');

	nameInput.value = 'wan3';
	nameInput.classList.remove('cbi-input-invalid');
	addBtn.disabled = false;
	check(!addBtn.disabled, 'годное имя — кнопка доступна (локальная проверка не мешает)');

	/* Проверка имени идёт через ui.addValidator → функция внутри renderSessionAdd. */
	const cases = [
		[ 'wan3', null, 'новое имя' ],
		[ 'wan1', 'already exists', 'занятое имя' ],
		[ 'wan', 'name is taken', 'зарезервированное имя' ],
		[ 'abcdefghij', 'no more than 9', 'имя длиннее 9 символов' ],
		[ 'wan 1', 'letters, digits', 'пробел в имени' ],
		[ 'wan.1', 'letters, digits', 'точка в имени' ],
		[ '', 'is required', 'пустое имя' ],
		[ 'wan_2', null, 'второе годное имя' ]
	];

	for (const [ name, expectSubstr, what ] of cases) {
		const err = PB.nameError(name, null);
		const verdict = (err === null) ? null : String(err);

		if (expectSubstr === null)
			check(verdict === null, 'имя «' + what + '» принимается', verdict);
		else
			check(verdict !== null && verdict.toLowerCase().indexOf(expectSubstr) >= 0,
				'имя «' + what + '» отвергается', verdict);
	}

	/* М3: движок ключует сессии по option name (pb_sessions: option name
	 * приоритетнее sid), поэтому «имя занято» проверяется по эффективному имени. */
	uci.add('pppoe-bridge', 'session', 'cfg00fff0');
	uci.set('pppoe-bridge', 'cfg00fff0', 'name', 'wan9');
	check(PB.nameError('wan9', null) !== null,
		'имя «wan9» занято секцией, у которой option name = wan9 (sid другой)');
	eq(PB.nameError('wan9', 'cfg00fff0'), null, 'та же секция себя не блокирует (sid исключён)');
	uci.remove('pppoe-bridge', 'cfg00fff0');

	/* Предел: 4 сессии — кнопки добавления нет, вместо неё пояснение. */
	const before = sectionList('pppoe-bridge', 'session').length;
	['wan3', 'wan4'].forEach((n) => uci.add('pppoe-bridge', 'session', n));
	eq(sectionList('pppoe-bridge', 'session').length, 4, 'в модели 4 сессии (предел)');

	const limitEl = s.renderSectionAdd(null);
	check(findByClass(limitEl, 'cbi-button-add').length === 0,
		'при 4 сессиях кнопки «Добавить» нет');
	check(textOf(limitEl).indexOf('Limit reached') >= 0, 'вместо кнопки — пояснение о пределе');

	/* Прямой обход проверки ввода кнопкой не проходит: handleAdd отвергает. */
	calls.notifications.length = 0;
	await s.handleAdd({ currentTarget: new El('button') }, 'wan');
	check(calls.notifications.length === 1 && calls.added.length === 0,
		'handleAdd с зарезервированным именем: сообщение, секция не создана',
		notificationText());

	/* Удаление сессии с привязкой запрещено, без привязки — разрешено. */
	calls.notifications.length = 0;
	calls.removed.length = 0;
	await s.handleRemove('wan1', { currentTarget: new El('button') });
	check(calls.notifications.length === 1 && calls.removed.length === 0,
		'сессию с привязкой MAC удалить нельзя — сообщение с MAC',
		notificationText());

	/* М3: привязка хранит эффективное имя сессии (движок ключует её так же),
	 * поэтому и защита ищет привязку по нему, а не по sid секции. */
	const sidEff = uci.add('pppoe-bridge', 'session', 'cfg00fff1');
	uci.set('pppoe-bridge', sidEff, 'name', 'wan8');
	const bsidEff = uci.add('pppoe-bridge', 'binding', '');
	uci.set('pppoe-bridge', bsidEff, 'mac', '02:00:00:00:00:09');
	uci.set('pppoe-bridge', bsidEff, 'session', 'wan8');

	calls.notifications.length = 0;
	calls.removed.length = 0;
	await s.handleRemove(sidEff, { currentTarget: new El('button') });
	check(calls.notifications.length === 1 && calls.removed.length === 0,
		'сессия с option name ≠ sid: привязка найдена по эффективному имени',
		notificationText());
	check(notificationText().indexOf('wan8') >= 0,
		'в сообщении — эффективное имя сессии (как у движка)', notificationText());

	uci.remove('pppoe-bridge', sidEff);
	uci.remove('pppoe-bridge', bsidEff);

	await s.handleRemove('wan3', { currentTarget: new El('button') });
	check(calls.removed.length === 1 && calls.removed[0] === 'wan3',
		'сессия без привязки удаляется штатно');

	uci.remove('pppoe-bridge', 'wan3');
	uci.remove('pppoe-bridge', 'wan4');
}

async function viewBindings() {
	step('B. Вкладка «Привязки» (bindings.js)');

	maps.length = 0;
	const inst = loadModule('view.pppoe-bridge.bindings');
	await inst.load();
	const bnode = await inst.render();

	checkNoThenables(bnode, 'вкладка «Привязки»');

	const m = maps[0];
	const s = m.sections[0];

	eq(s.sectiontype, 'binding', 'секция — список binding[]');
	eq(s.anonymous, true, 'у привязок нет имени секции (схема S2)');
	eq(s.addremove, true, 'привязки можно добавлять/удалять');

	const mac = s.options.find((o) => o.option == 'mac');
	const sess = s.options.find((o) => o.option == 'session');

	eq(mac.rmempty, false, 'MAC обязателен');
	eq(mac.datatype, 'macaddr', 'MAC проверяется типом macaddr (формат aa:bb:cc:dd:ee:ff)');

	const macCases = [
		[ '02:00:00:00:00:07', null, 'свободный MAC' ],
		[ '02:00:00:00:00:05', 'already bound', 'MAC занят другой привязкой' ],
		[ '', 'is required', 'пустой MAC' ],
		[ '02:00:00:00:00', 'mac format', 'короткий MAC' ],
		[ 'zz:00:00:00:00:07', 'mac format', 'не hex' ],
		[ '02-00-00-00-00-07', 'mac format', 'дефисы вместо двоеточий' ]
	];

	for (const [ value, expectSubstr, what ] of macCases) {
		const err = PB.macError(value, 'cfg000001');
		const verdict = (err === null) ? null : String(err);

		if (expectSubstr === null)
			check(verdict === null, 'MAC «' + what + '» принимается', verdict);
		else
			check(verdict !== null && verdict.toLowerCase().indexOf(expectSubstr) >= 0,
				'MAC «' + what + '» отвергается', verdict);
	}

	/* Проверка нормализации: write() пишет MAC в нижнем регистре (движок сверяет
	 * MAC как есть, pb_valid_mac — только нижний регистр). */
	const normSid = uci.add('pppoe-bridge', 'binding', '');
	mac.write(normSid, 'AA:BB:CC:DD:EE:07');
	eq(uci.get('pppoe-bridge', normSid, 'mac'), 'aa:bb:cc:dd:ee:07',
		'MAC нормализуется к нижнему регистру при записи в uci');
	uci.remove('pppoe-bridge', normSid);

	/* Список сессий — только включённые. */
	const vals = sess.values.map((v) => v[0]);
	check(vals.indexOf('wan1') >= 0, 'в списке сессий есть wan1');
	check(vals.indexOf('wan2') >= 0, 'в списке сессий есть wan2 (включена)');

	eq(sess.validate('cfg999999', 'wan1'), PB.sessionError('wan1', 'cfg999999'),
		'проверка выбора сессии совпадает с правилом движка');
	check(sess.validate('cfg999999', 'nosuch') !== true, 'несуществующая сессия отвергается');
	check(sess.validate('cfg999999', 'wan2') !== true,
		'сессия с чужой привязкой отвергается (у сессии одна привязка)');

	/* Выключенная сессия не попадает в список и не выбирается. */
	uci.set('pppoe-bridge', 'wan2', 'enabled', '0');
	maps.length = 0;
	modules['view.pppoe-bridge.bindings'] = null;
	const inst2 = loadModule('view.pppoe-bridge.bindings');
	await inst2.load();
	await inst2.render();

	const sess2 = maps[0].sections[0].options.find((o) => o.option == 'session');
	eq(sess2.values.map((v) => v[0]).join(','), 'wan1', 'выключенная сессия не предлагается');
	check(sess2.validate('cfg999999', 'wan2') !== true, 'привязка к выключенной сессии отвергается');

	/* Нет включённых сессий — строки добавления нет. */
	uci.set('pppoe-bridge', 'wan1', 'enabled', '0');
	maps.length = 0;
	modules['view.pppoe-bridge.bindings'] = null;
	const inst3 = loadModule('view.pppoe-bridge.bindings');
	await inst3.load();
	await inst3.render();

	const addEl = maps[0].sections[0].renderSectionAdd(null);
	check(findByClass(addEl, 'cbi-button-add').length === 0,
		'без включённых сессий добавлять привязку нечего');
	check(textOf(addEl).indexOf('No enabled sessions') >= 0, 'пояснение вместо кнопки');

	/* Фикстуру возвращаем как была: дальше её проверяет движок. */
	uci.set('pppoe-bridge', 'wan1', 'enabled', '1');
	uci.set('pppoe-bridge', 'wan2', 'enabled', '1');

	/* --- карта S15: политика входящих у КАЖДОЙ привязки -------------------- *
	 * Опции секции binding: inbound_mode (all/none/ports, умолчание 'all', как
	 * PB_DEF_INBOUND_MODE) и list inbound_port, видимый только в режиме
	 * 'ports' (o.depends). Проверки повторяют движок
	 * (pb_binding_policies/pb_valid_port_spec): формат порта/диапазона
	 * 1..65535, отказ на '22 23' и перевёрнутом диапазоне, нормализация
	 * ведущих нулей. */
	const iMode = s.options.find((o) => o.option == 'inbound_mode');
	const iPort = s.options.find((o) => o.option == 'inbound_port');

	check(iMode != null && iPort != null, 'у привязки объявлены inbound_mode и список inbound_port');
	eq(iMode && iMode.default, 'all', 'режим по умолчанию — all (как PB_DEF_INBOUND_MODE)');
	eq(iMode && iMode.rmempty, false, 'режим пишется в uci явно (all/none/ports)');
	eq(iMode && iMode.values.map((v) => v[0]).join(','), 'all,none,ports',
		'в списке режимов ровно три значения движка');
	eq(iPort && iPort.kind, 'dynamiclist', 'порты — динамический список (list inbound_port)');
	eq(iPort && iPort.rmempty, true, 'пустой список удаляет опцию (входящие запрещены)');
	check(((iPort && iPort.dependsOn) || []).some((a) => a[0] == 'inbound_mode' && a[1] == 'ports'),
		'список портов виден только в режиме ports (o.depends)');

	const portCases = [
		[ '5900', null, 'порт' ],
		[ '8080-8090', null, 'диапазон' ],
		[ '022', null, 'ведущие нули (движок нормализует)' ],
		[ '', null, 'пустая запись — не ошибка (список просто пуст)' ],
		[ '0', '1..65535', 'порт 0' ],
		[ '65536', '1..65535', 'порт 65536' ],
		[ '8090-8080', 'greater', 'перевёрнутый диапазон' ],
		[ '22 23', 'Port or range', 'два порта в одной записи' ],
		[ '8080-', 'Port or range', 'обрыв диапазона' ],
		[ '8080-8090-1200', 'Port or range', 'лишний дефис' ],
		[ 'abc', 'Port or range', 'не число' ]
	];

	for (const [ value, expectSubstr, what ] of portCases) {
		const err = iPort.validate('cfg000001', value);
		const verdict = (err === true) ? null : String(err);

		if (expectSubstr === null)
			check(verdict === null, 'порты: «' + what + '» принимается', verdict);
		else
			check(verdict !== null && verdict.indexOf(expectSubstr) >= 0,
				'порты: «' + what + '» отвергается', verdict);
	}

	/* Политика читается из самой секции (PB.inboundMode(section)): нет опции —
	 * 'all' (совместимость с конфигом до S15). */
	const polSid = uci.add('pppoe-bridge', 'binding', '');
	uci.set('pppoe-bridge', polSid, 'inbound_mode', 'ports');
	uci.set('pppoe-bridge', polSid, 'inbound_port', [ ' 022 ', '22', '8080-8090' ]);
	eq(PB.inboundMode(uci.get('pppoe-bridge', polSid)), 'ports', 'политика привязки: режим из секции');
	eq(PB.inboundPortList(uci.get('pppoe-bridge', polSid)).join(','), '22,8080-8090',
		'политика привязки: нормализация и дедупликация портов');
	uci.remove('pppoe-bridge', polSid);
	eq(PB.inboundMode({}), 'all', 'нет опции inbound_mode — умолчание all (совместимость)');
	eq(PB.inboundMode(null), 'all', 'пустая секция — умолчание all');

	/* Устаревшая настройка S12 (settings.inbound_mode) — вкладка показывает
	 * предупреждение, форма её не правит. */
	eq(PB.legacyInbound(), null, 'в примере конфига устаревшей настройки нет');
	uci.set('pppoe-bridge', 'settings', 'inbound_mode', 'none');
	check(PB.legacyInbound() != null && PB.legacyInbound().mode === 'none',
		'устаревшая настройка S12 видна форме (legacyInbound)');
	uci.set('pppoe-bridge', 'settings', 'inbound_mode', null);

	check(PB.sessionError('', 'x') !== null, 'пустой выбор сессии отвергается');
}

/* ==================== B3. действующий режим входящих (К1) ================= */

/*
 * Сторожа фикса К1 ревью S15.
 *
 * Дефект: ListValue inbound_mode с default='all' и rmempty=false на привязке
 * БЕЗ своей опции показывал 'all' (движок в этом случае берёт устаревшую
 * settings.inbound_mode — pb_binding_policies: emode → lm → def) и на ЛЮБОМ
 * Save & Apply материализовал 'all' в привязку: form.js parse() видел
 * cfgvalue=null, formvalue='all' (значение виджета по умолчанию) и вызывал
 * write(). На устройстве, мигрированном с S12, входящие молча открывались
 * целиком.
 *
 * Эмуляция Save & Apply здесь — по form.js, а не «вызвать write()»:
 * parseOpt() повторяет CBIAbstractValue.parse() (скрытая опция → unset,
 * пустое значение → unset или ошибка, изменившееся относительно cfgvalue →
 * write), активность опции — isDependencySatisfied() по значению виджета
 * (formvalue) зависимой опции.
 */

/* isEqual() из form.js: массивы сравниваются поэлементно, null ≠ значение. */
function formIsEqual(x, y) {
	if ((x == null) !== (y == null))
		return false;
	if (x == null)
		return true;
	if (Array.isArray(x)) {
		if (!Array.isArray(y) || x.length !== y.length)
			return false;
		for (let i = 0; i < x.length; i++)
			if (!formIsEqual(x[i], y[i]))
				return false;
		return true;
	}
	if (Array.isArray(y))
		return false;
	return x === y;
}

/* isDependencySatisfied() из form.js для 'o.depends(<опция>, <значение>)':
 * сравнивается formvalue() зависимой опции — то, что стоит в виджете.
 * Заглушка хранит пары как ['<опция>', '<значение>'] (см. ValueBase.depends),
 * вкладки используют только такую форму зависимости. */
function dependsSatisfied(sec, opt, sid) {
	const groups = opt.dependsOn || [];

	if (groups.length === 0)
		return true;

	for (const group of groups) {
		const other = sec.options.filter((o) => o.option == group[0])[0];
		const val = other ? other.formvalue(sid) : null;

		if (formIsEqual(val, group[1]))
			return true;
	}

	return false;
}

/* Опция видима: deps выполнены. Скрытая опция при сохранении удаляется
 * (form.js parse: `else if (!this.retain) remove()`). */
function optionActive(sec, opt, sid) {
	return dependsSatisfied(sec, opt, sid);
}

/*
 * CBIAbstractValue.parse() без DOM: возвращает текст ошибки или null.
 * Проверка виджета (isValid) не эмулируется — тесты подают годные значения.
 */
function parseOpt(sec, opt, sid) {
	if (!optionActive(sec, opt, sid)) {
		if (!opt.retain)
			uci.unset(opt.map.config, sid, opt.option);
		return null;
	}

	const cval = opt.cfgvalue(sid);
	const fval = opt.formvalue(sid);

	if (fval == null || fval == '' || (Array.isArray(fval) && fval.length === 0)) {
		if (opt.rmempty || opt.optional) {
			uci.unset(opt.map.config, sid, opt.option);
			return null;
		}
		return opt.option + ': must not be empty';
	}

	if (!formIsEqual(cval, fval)) {
		if (typeof(opt.write) == 'function')
			opt.write.call(opt, sid, fval);
		else
			uci.set(opt.map.config, sid, opt.option, fval);
	}

	return null;
}

/* Полный Save & Apply вкладки: parse() каждой опции каждой привязки. */
function parseBindingSection(sec) {
	const problems = [];

	sec.cfgsections().forEach((sid) => {
		sec.options.forEach((opt) => {
			const err = parseOpt(sec, opt, sid);

			if (err != null)
				problems.push(sid + '.' + err);
		});
	});

	return problems;
}

async function viewBindingsLegacy() {
	step('B3. Вкладка «Привязки»: legacy settings.inbound_mode (фикс К1 ревью S15)');

	const renderBindings = async () => {
		maps.length = 0;
		modules['view.pppoe-bridge.bindings'] = null;
		const inst = loadModule('view.pppoe-bridge.bindings');
		await inst.load();
		const node = await inst.render();
		const sec = maps[0].sections[0];

		return {
			node: node,
			sec: sec,
			mode: sec.options.find((o) => o.option == 'inbound_mode'),
			port: sec.options.find((o) => o.option == 'inbound_port')
		};
	};

	/* Привязки фикстуры (examples): wan1 — со СВОИМ режимом ports и портом
	 * 5900, wan2 — без своей опции (как после переноса настройки из S12). */
	const sidOwn = sectionList('pppoe-bridge', 'binding')
		.filter((b) => b.session == 'wan1')[0];
	const sidPlain = sectionList('pppoe-bridge', 'binding')
		.filter((b) => b.session == 'wan2')[0];

	if (!sidOwn || !sidPlain) {
		no('в фикстуре нет двух привязок (wan1/wan2) — проверка К1 не выполнена');
		return;
	}

	const OWN = sidOwn['.name'];
	const PLAIN = sidPlain['.name'];

	/* --- 1. Устаревший режим 'none' ------------------------------------- */
	uci.set('pppoe-bridge', 'settings', 'inbound_mode', 'none');

	let v = await renderBindings();

	check(textOf(v.node).indexOf('settings.inbound_mode=none is still') >= 0,
		'баннер устаревшей настройки сохранён и показывает её текущее значение',
		textOf(v.node).slice(0, 200));

	eq(v.mode.cfgvalue(OWN), 'ports', 'своя опция привязки важнее устаревшей настройки');
	eq(v.mode.cfgvalue(PLAIN), 'none',
		'привязка без своей опции показывает ДЕЙСТВУЮЩИЙ (legacy) режим, а не all');
	eq(v.mode.formvalue(PLAIN), 'none', 'виджет режима отрисован действующим значением');
	check(!optionActive(v.sec, v.port, PLAIN),
		'режим none: список портов скрыт (depends) — как и правила движка');

	/* (б) Save & Apply без правки режима: в привязку не должно попасть НИ
	 * 'all', НИ любое другое значение — политика остаётся прежней. */
	let problems = parseBindingSection(v.sec);

	eq(problems.join('; '), '', 'полный parse() вкладки проходит без ошибок');
	eq(uci.get('pppoe-bridge', PLAIN, 'inbound_mode'), null,
		'привязка без своей опции НЕ получила inbound_mode при сохранении (тем более all)');
	eq(uci.get('pppoe-bridge', OWN, 'inbound_mode'), 'ports',
		'свой режим привязки не переписан (ports, а не all)');
	eq((uci.get('pppoe-bridge', OWN, 'inbound_port') || []).join(','), '5900',
		'свой список портов привязки не тронут');

	/* --- 2. Устаревший режим 'ports' + список --------------------------- */
	uci.set('pppoe-bridge', 'settings', 'inbound_mode', 'ports');
	uci.set('pppoe-bridge', 'settings', 'inbound_port', [ ' 5900 ', '05900', '8080-8090' ]);

	v = await renderBindings();

	eq(v.mode.cfgvalue(PLAIN), 'ports', 'legacy ports: режим привязки — ports (не all)');
	eq((v.port.cfgvalue(PLAIN) || []).join(','), '5900,8080-8090',
		'legacy ports: список показывает действующие порты из settings (нормализованы, повтор убран)');
	check(optionActive(v.sec, v.port, PLAIN),
		'legacy ports: список портов видим (depends по действующему режиму выполнен)');
	eq((v.port.cfgvalue(OWN) || []).join(','), '5900',
		'у привязки со своим режимом — свой список портов, а не legacy');

	problems = parseBindingSection(v.sec);

	eq(problems.join('; '), '', 'legacy ports: полный parse() без ошибок');
	eq(uci.get('pppoe-bridge', PLAIN, 'inbound_mode'), null,
		'legacy ports: режим не материализован в привязку (политика не изменилась)');
	eq(uci.get('pppoe-bridge', PLAIN, 'inbound_port'), null,
		'legacy ports: список не материализован в привязку');
	eq((uci.get('pppoe-bridge', 'settings', 'inbound_port') || []).join(','),
		' 5900 ,05900,8080-8090', 'legacy ports: устаревшая настройка осталась как была');

	/* --- 3. Без устаревшей настройки — прежнее поведение ----------------- */
	uci.set('pppoe-bridge', 'settings', 'inbound_mode', null);
	uci.set('pppoe-bridge', 'settings', 'inbound_port', null);

	v = await renderBindings();

	eq(v.mode.cfgvalue(PLAIN), 'all',
		'без legacy привязка без своей опции показывает умолчание all (прежнее поведение)');
	eq(v.mode.default, 'all', 'умолчание формы остаётся all (как PB_DEF_INBOUND_MODE)');
	check(textOf(v.node).indexOf('deprecated global setting') < 0,
		'баннер устаревшей настройки исчез вместе с ней');

	problems = parseBindingSection(v.sec);

	eq(problems.join('; '), '', 'без legacy: полный parse() без ошибок');
	eq(uci.get('pppoe-bridge', PLAIN, 'inbound_mode'), null,
		'без legacy и без правки опция не появляется (прежнее поведение: default all — не запись)');
}

/*
 * B2. Вкладка «Проброс PPPoE» (passthrough.js, карта S11).
 *
 * Проверяем не «файл существует», а поведение формы:
 *   - карта/секция те же, что у движка (`config relay 'relay'`);
 *   - чекбокс по умолчанию ВЫКЛЮЧЕН (PB_DEF_RELAY_ENABLED=0, карта S9);
 *   - MAC — динамический список: datatype macaddr, проверка каждой записи,
 *     запись нормализуется к нижнему регистру (движок сравнивает MAC как есть)
 *     и уходит в UCI списком (list mac); пустой список опцию удаляет — это
 *     «разрешены все клиенты LAN», а не «никому нельзя» (pb_relay_acl_apply);
 *   - предупреждение об общем сегменте провайдера и односторонности — на
 *     вкладке текстом (иначе «включил и не понял» — ровно то, что случилось на
 *     живой приёмке 15.10.2026, docs/pppoe-relay.md §1);
 *   - строка состояния из ответа rpcd: выключено / работает / сервис не поднялся
 *     / состояния нет.
 */
async function viewPassthrough() {
	step('B2. Вкладка «Проброс PPPoE» (passthrough.js)');

	maps.length = 0;
	modules['view.pppoe-bridge.passthrough'] = null;
	const inst = loadModule('view.pppoe-bridge.passthrough');

	const loaded = await inst.load();
	const node = await inst.render(loaded);

	checkNoThenables(node, 'вкладка «Проброс PPPoE»');

	const m = maps[0];
	eq(m && m.config, 'pppoe-bridge', 'карта пишет в /etc/config/pppoe-bridge');

	const s = m.sections[0];
	eq(s.section, 'relay', 'секция relay найдена по имени');
	eq(s.sectiontype, 'relay', 'тип секции — relay (config relay \'relay\')');

	const en = s.options.find((o) => o.option == 'enabled');
	const mac = s.options.find((o) => o.option == 'mac');

	check(en != null, 'объявлен чекбокс включения релея');
	eq(en.default, '0', 'релей по умолчанию выключен (как PB_DEF_RELAY_ENABLED=0)');
	eq(en.rmempty, false, 'enabled пишется в uci явно (0 или 1)');

	check(mac != null && mac.kind == 'dynamiclist', 'MAC — динамический список (form.DynamicList)');
	eq(mac.datatype, 'macaddr', 'MAC проверяется типом macaddr');
	eq(mac.rmempty, true, 'пустой список удаляет опцию (все клиенты LAN, а не «никому»)');

	const macCases = [
		[ '02:00:00:00:00:07', null, 'свободный MAC' ],
		[ 'AA:BB:CC:DD:EE:07', null, 'верхний регистр принимается (форма приведёт к нижнему)' ],
		[ '', null, 'пустая запись — не ошибка (список просто пуст)' ],
		[ '02-00-00-00-00-07', 'mac format', 'дефисы вместо двоеточий' ],
		[ 'zz:00:00:00:00:07', 'mac format', 'не hex' ],
		[ '02:00:00:00:00', 'mac format', 'короткий MAC' ]
	];

	for (const [ value, expectSubstr, what ] of macCases) {
		const err = mac.validate('relay', value);
		const verdict = (err === true) ? null : String(err);

		if (expectSubstr === null)
			check(verdict === null, 'ACL: MAC «' + what + '» принимается', verdict);
		else
			check(verdict !== null && verdict.toLowerCase().indexOf(expectSubstr) >= 0,
				'ACL: MAC «' + what + '» отвергается', verdict);
	}

	/* Запись списка: как DynamicList — массив; форма приводит регистр и
	 * сохраняет его UCI-списком (list mac), пустой список опцию удаляет. */
	mac.write('relay', [ 'AA:BB:CC:DD:EE:07', '02:00:00:00:00:08' ]);
	eq((uci.get('pppoe-bridge', 'relay', 'mac') || []).join(','),
		'aa:bb:cc:dd:ee:07,02:00:00:00:00:08',
		'список MAC записан списком и в нижнем регистре');

	mac.write('relay', []);
	eq(uci.get('pppoe-bridge', 'relay', 'mac'), null,
		'пустой список удаляет list mac (ACL снимается — разрешены все клиенты LAN)');

	/* Помощники common.js читают секцию так же, как движок. */
	eq(PB.relayEnabled(), false, 'relayEnabled(): enabled=0 — выключен');
	uci.set('pppoe-bridge', 'relay', 'enabled', '1');
	eq(PB.relayEnabled(), true, 'relayEnabled(): enabled=1 — включён');
	uci.set('pppoe-bridge', 'relay', 'enabled', '0');

	uci.set('pppoe-bridge', 'relay', 'mac', [ 'AA:BB:CC:DD:EE:07', 'aa:bb:cc:dd:ee:07', 'мусор' ]);
	eq(PB.relayMacList().join(','), 'aa:bb:cc:dd:ee:07',
		'relayMacList(): регистр приведён, повтор и мусор отброшены (pb_filter_relay_macs)');

	/* Такие записи видны вкладке отдельной строкой (иначе «ACL N адресов» в
	 * состоянии разойдётся с тем, что показывает форма). */
	modules['view.pppoe-bridge.passthrough'] = null;
	let inst4 = loadModule('view.pppoe-bridge.passthrough');
	let node4 = await inst4.render(await inst4.load());
	check(textOf(node4).indexOf('of which the engine accepts') >= 0,
		'ACL: записи, которые движок отбросит, показаны отдельной строкой',
		textOf(node4).slice(0, 120));

	uci.set('pppoe-bridge', 'relay', 'mac', '');
	modules['view.pppoe-bridge.passthrough'] = null;
	inst4 = loadModule('view.pppoe-bridge.passthrough');
	node4 = await inst4.render(await inst4.load());
	check(textOf(node4).indexOf('of which the engine accepts') < 0,
		'ACL: чистый список — лишней строки нет');

	/* Предупреждение на вкладке: общий сегмент провайдера и односторонность. */
	const warn = textOf(node);
	check(warn.indexOf('Before enabling') >= 0, 'блок предупреждения отрисован');
	check(warn.indexOf('shared provider segment') >= 0 &&
		warn.indexOf('one-way') >= 0,
		'предупреждение: общий сегмент провайдера и односторонний релей');

	/* Строка состояния — из ответа rpcd (поле relay). */
	const statusOf = async (relay, error) => {
		statusPayload = (relay == null)
			? { ok: false, error: error || 'ubus недоступен' }
			: { ok: true, error: null, relay: relay, sessions: [], settings: {} };

		modules['view.pppoe-bridge.passthrough'] = null;
		const i2 = loadModule('view.pppoe-bridge.passthrough');
		const d = await i2.load();
		const n = await i2.render(d);

		checkNoThenables(n, 'вкладка «Проброс PPPoE» (состояние)');

		return textOf(n);
	};

	let st = await statusOf({ conf: false, enabled: false, macs: 0, service_available: true, service_rc: 3 });
	check(st.indexOf('Pass-through is disabled') >= 0, 'состояние: «выключено» из ответа rpcd');
	check(st.indexOf('all LAN clients') >= 0, 'состояние: пустой ACL объяснён (все клиенты LAN)');

	st = await statusOf({ conf: true, enabled: true, macs: 2, service_available: true, service_rc: 0 });
	check(st.indexOf('Pass-through is enabled') >= 0, 'состояние: «включено» из ответа rpcd');
	check(st.indexOf('2 client MACs are allowed') >= 0, 'состояние: ACL — 2 адреса из ответа');
	check(st.indexOf('pppoe-relay service is running') >= 0, 'состояние: сервис работает (rc=0)');

	st = await statusOf({ conf: true, enabled: true, macs: 0, service_available: true, service_rc: 1,
		service_text: 'ACL не применён' });
	check(st.indexOf('is not running') >= 0 && st.indexOf('ACL не применён') >= 0,
		'состояние: сервис не поднялся — причина из ответа показана');

	st = await statusOf({ conf: false, enabled: true, macs: 0, service_available: false });
	check(st.indexOf('state is unknown') >= 0,
		'состояние: сервис недоступен — так и сказано, а не «работает»');

	st = await statusOf(null, 'Access denied');
	check(st.indexOf('Access denied') >= 0, 'нет ответа rpcd: причина показана текстом');
	check(maps.length > 0, 'нет ответа rpcd: форма всё равно отрисована');

	/* Конфиг без секции relay (правлен руками): форма заводит её в сессии uci,
	 * на диск секция попадёт только по Save & Apply. */
	const relayOrig = JSON.parse(JSON.stringify(model['pppoe-bridge'].relay || {}));
	delete model['pppoe-bridge'].relay;

	maps.length = 0;
	modules['view.pppoe-bridge.passthrough'] = null;
	const i3 = loadModule('view.pppoe-bridge.passthrough');
	const d3 = await i3.load();
	check(uci.get('pppoe-bridge', 'relay') != null,
		'нет секции relay — форма создаёт её в сессии uci (конфиг не меняется до Save & Apply)');
	await i3.render(d3);
	eq(maps[0].sections[0].options.find((o) => o.option == 'enabled').default, '0',
		'без секции relay умолчание то же — выключено');

	model['pppoe-bridge'].relay = relayOrig;
	uci.set('pppoe-bridge', 'relay', 'enabled', '0');

	/* --- карты S12/S15: входящие WAN→LAN на этой вкладке не настраиваются --- *
	 * Карта S15 перенесла политику в каждую привязку (вкладка «Привязки»):
	 * общая секция settings с inbound_mode/list inbound_port из формы убрана,
	 * чтобы не было двух источников истины. Проверяем, что вкладка не
	 * объявляет секцию settings и не рисует блок входящих. */
	check(maps[0].sections.filter((sec) => sec.section == 'settings').length === 0,
		'вкладка «Проброс PPPoE» не объявляет секцию settings (входящие — у привязки, S15)');

	maps.length = 0;
	modules['view.pppoe-bridge.passthrough'] = null;
	const ptInst = loadModule('view.pppoe-bridge.passthrough');
	const ptNode = await ptInst.render(await ptInst.load());

	checkNoThenables(ptNode, 'вкладка «Проброс PPPoE» (без блока входящих)');
	check(textOf(ptNode).indexOf('Inbound connections') < 0,
		'вкладка не показывает блок входящих WAN→LAN (переехал к привязкам)');

	statusPayload = JSON.parse(fs.readFileSync(STATUS_JSON, 'utf8'));
}

async function viewStatus() {
	step('C. Вкладка «Статус» (status.js)');

	/* C1. Полный ответ rpcd (то, что реально отдаёт плагин — фикстура из теста). */
	maps.length = 0;
	modules['view.pppoe-bridge.status'] = null;
	let inst = loadModule('view.pppoe-bridge.status');
	let data = await inst.load();
	let node = await inst.render(data);
	let text = textOf(node);

	checkNoThenables(node, 'вкладка «Статус»');

	check(text.length > 0, 'вкладка статуса отрисована');
	check(text.indexOf('wan1') >= 0, 'в таблице есть сессия wan1 (из ответа rpcd)');
	check(text.indexOf('198.51.100.5') >= 0 && text.indexOf('02:00:00:00:00:05') >= 0,
		'в таблице есть публичный IP и MAC клиента из ответа rpcd');
	check(text.indexOf(statusPayload.state_dir) >= 0, 'в подписи — каталог состояния движка из ответа');
	check(text.indexOf(statusPayload.lease_file) >= 0, 'в подписи — файл лизов клиентов из ответа');

	/* Остаток паузы — из ответа, а не константой: T5 считает его от текущего
	 * времени, поэтому число в фикстуре зависит от секунды генерации. */
	const paused = statusPayload.sessions.filter((s) => s.redial)[0];
	const pauseLeft = paused && paused.redial.seconds_left;

	check(pauseLeft != null && text.indexOf(String(pauseLeft)) >= 0,
		'пауза повтора из ответа показана (остаток секунд)', pauseLeft);

	/* C2. Пустой ответ: сессий нет — пояснение, без таблицы. */
	statusPayload = { ok: true, error: null, sessions: [], settings: { wan_device: 'eth0' } };
	modules['view.pppoe-bridge.status'] = null;
	inst = loadModule('view.pppoe-bridge.status');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('No sessions') >= 0, 'пустое состояние: «No sessions» с пояснением');
	check(text.indexOf('wan1') < 0, 'пустое состояние: таблицы сессий нет');

	/* C3. Ошибка rpcd: показываем причину, а не падаем. */
	statusPayload = { ok: false, error: 'ubus недоступен' };
	modules['view.pppoe-bridge.status'] = null;
	inst = loadModule('view.pppoe-bridge.status');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('ubus недоступен') >= 0, 'ошибка rpcd отображается текстом');
	check(text.indexOf('pppoe-bridge.uc') >= 0, 'в подсказке — файл плагина rpcd');

	/* C4. Исключение в RPC (ubus/ACL) — тоже показывается, вкладка не падает. */
	statusPayload = { __error: 'RPC call to pppoe-bridge/status failed with error 2: Access denied' };
	modules['view.pppoe-bridge.status'] = null;
	inst = loadModule('view.pppoe-bridge.status');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('Access denied') >= 0, 'отказ ACL виден пользователю');

	/* C5. М2: сессия с недопустимым именем (плагин помечает её name_valid=false
	 * и не читает состояние) — в таблице это должно быть видно словами. */
	statusPayload = {
		ok: true,
		error: null,
		sessions: [ { name: '../../../escape', section: 'evil', username: 'x@y',
			name_valid: false, enabled: true, up: false, addr_mode: 'net24' } ],
		settings: {}
	};
	modules['view.pppoe-bridge.status'] = null;
	inst = loadModule('view.pppoe-bridge.status');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('invalid session name') >= 0,
		'М2: недопустимое имя сессии помечено в таблице статуса');

	/* C6. S10: spoof-режим — WAN-MAC, «ждёт привязки» и отказ валидации
	 * рисуются словами (токены причин — от движка, перевод — в common.js). */
	statusPayload = {
		ok: true,
		error: null,
		sessions: [
			{ name: 'wan1', section: 'wan1', username: 'x@y', name_valid: true,
			  enabled: true, up: true, addr_mode: 'net30', mac: '02:00:00:00:00:05',
			  client_mac_mode: true,
			  spoof: { state: 'ok', mac: '02:00:00:00:00:05', device: 'pvmac1' },
			  addr: { state: 'fallback', reason: 'IP 198.51.100.100 is not a /30 host address' } },
			{ name: 'wan2', section: 'wan2', name_valid: true, enabled: true,
			  up: false, client_mac_mode: true,
			  spoof: { state: 'waiting', device: 'pvmac2', reason: 'nobinding' },
			  addr: { state: 'conflict', reason: 'gateway address 198.51.100.25 is used by session wan1' } },
			{ name: 'wan3', section: 'wan3', name_valid: true, enabled: true,
			  up: false, client_mac_mode: true,
			  spoof: { state: 'invalid', device: 'pvmac3', reason: 'selfmac' } }
		],
		settings: {}
	};
	modules['view.pppoe-bridge.status'] = null;
	inst = loadModule('view.pppoe-bridge.status');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('WAN-MAC: 02:00:00:00:00:05 (macvlan pvmac1)') >= 0,
		'S10: в статусе строка WAN-MAC (macvlan pvmacN)');
	check(text.indexOf('waiting for a binding') >= 0, 'S10: «ждёт привязки» в статусе');
	check(text.indexOf('the bound MAC belongs to the device itself') >= 0,
		'S10: отказ валидации объяснён словами (токен selfmac)');
	/* S13: деградация net30 → /24 и отказ адресации рисуются словами. */
	check(text.indexOf('addressing: IP 198.51.100.100 is not a /30 host address — the session is served as net24') >= 0,
		'S13: в статусе причина отката на net24');
	check(text.indexOf('addressing: gateway address 198.51.100.25 is used by session wan1 — no address assigned') >= 0,
		'S13: в статусе причина отказа адресации');

	statusPayload = JSON.parse(fs.readFileSync(STATUS_JSON, 'utf8'));
}

/*
 * C2. Вкладка «Диагностика» (diagnostics.js, карта S8): полный ответ rpcd
 * (фикстура — ответ настоящего плагина из T5), пустое состояние, ошибка rpcd и
 * исключение RPC. Проверяем не «текст вообще», а что вкладка показывает
 * данные ответа: причину отказа словами, статус движка, регистрацию триггера
 * config.change, сессии, релей, гаджет и строки лога.
 */
async function viewDiagnostics() {
	step('C2. Вкладка «Диагностика» (diagnostics.js)');

	if (!diagPayload) {
		no('нет фикстуры LUCI_TEST_DIAG_JSON — вкладка «Диагностика» не проверена');
		return;
	}

	/* Токен причины → начало текста причины в вкладке (msgid английский,
	 * перевод — в po/ru, po/zh_Hans; здесь проверяется отрисовка). */
	const CAUSE_NEEDLE = {
		auth: 'Wrong login or password',
		timeout: 'The BRAS does not answer',
		peer: 'The provider dropped the session',
		decline: 'The client rejected the assigned address',
		dnsmasq: 'The client segment did not come up',
		relay: 'The PPPoE relay was not applied',
		device: 'A device or interface is missing',
		none: 'No explicit failure'
	};

	modules['view.pppoe-bridge.diagnostics'] = null;
	let inst = loadModule('view.pppoe-bridge.diagnostics');
	let data = await inst.load();
	let node = await inst.render(data);
	let text = textOf(node);

	checkNoThenables(node, 'вкладка «Диагностика»');

	const token = (diagPayload.cause || {}).token;

	check(text.indexOf('Last failure') >= 0, 'раздел «причина последнего отказа» отрисован');
	check(token != null && text.indexOf(CAUSE_NEEDLE[token] || '\u0000') >= 0,
		'причина отказа объяснена словами (токен ' + token + ')', text.slice(0, 200));
	check(text.indexOf('Reason source:') >= 0, 'источник причины показан (пауза повтора или лог)');

	check(text.indexOf('Engine status') >= 0, 'раздел статуса движка отрисован');
	const stLine = ((diagPayload.engine || {}).status_text || '').split('\n')[0];
	check(stLine !== '' && text.indexOf(stLine) >= 0,
		'вывод /etc/init.d/pppoe-bridge status показан вкладкой', stLine);
	if ((diagPayload.procd || {}).trigger === true)
		check(text.indexOf('config.change trigger is registered') >= 0,
			'регистрация триггера config.change объяснена словами');

	for (const s of (diagPayload.sessions || []))
		check(text.indexOf(s.name) >= 0, 'сессия ' + s.name + ' в таблице диагностики');

	/* Карта S15: раздел входящих — политика каждой привязки и число правил в
	 * firewall (ответ rpcd: inbound.bindings/rules). */
	check(text.indexOf('Inbound connections (WAN→LAN)') >= 0, 'раздел входящих WAN→LAN отрисован');
	const inB = ((diagPayload.inbound || {}).bindings || [])[0];
	if (inB != null) {
		check(text.indexOf(inB.mac) >= 0, 'политика входящих привязки ' + inB.session + ' показана');
		if (inB.mode === 'ports')
			check(text.indexOf('ports:') >= 0, 'режим ports назван действующими портами');
	}
	if (((diagPayload.inbound || {}).rules || []).length > 0)
		check(text.indexOf('Rules in firewall') >= 0, 'столбец фактических правил показан');

	check(text.indexOf('PPPoE relay') >= 0, 'раздел релея отрисован');
	check(text.indexOf('USB gadget') >= 0, 'раздел usb-гаджета отрисован');
	if ((diagPayload.gadget || {}).udc)
		check(text.indexOf(diagPayload.gadget.udc) >= 0, 'UDC гаджета показан');

	const logLine = ((diagPayload.log || {}).lines || [])[0];
	if (logLine)
		check(text.indexOf(logLine) >= 0, 'первая строка лога показана');

	/* C2.2 Пустое состояние: сессий нет, лог пуст — пояснения, без исключений. */
	diagPayload = {
		ok: true, cause: { token: 'none', source: 'none' }, sessions: [],
		log: { lines: [], limit: 20, tags: [ 'pppd' ] },
		engine: { available: false }, procd: { available: false }, relay: {}, gadget: {}
	};
	modules['view.pppoe-bridge.diagnostics'] = null;
	inst = loadModule('view.pppoe-bridge.diagnostics');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	checkNoThenables(node, 'вкладка «Диагностика» (пустое состояние)');
	check(text.indexOf('No sessions') >= 0, 'пустое состояние: пояснение вместо таблицы сессий');
	check(text.indexOf('No log lines') >= 0, 'пустое состояние: пояснение про пустой журнал');

	/* C2.3 Ошибка rpcd: причина текстом, вкладка не падает. */
	diagPayload = { ok: false, error: 'ubus недоступен' };
	modules['view.pppoe-bridge.diagnostics'] = null;
	inst = loadModule('view.pppoe-bridge.diagnostics');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('ubus недоступен') >= 0, 'ошибка rpcd отображается текстом');
	check(text.indexOf('pppoe-bridge.uc') >= 0, 'в подсказке — файл плагина rpcd');

	/* C2.4 Исключение в RPC (ubus/ACL) — тоже показывается. */
	diagPayload = { __error: 'RPC call to pppoe-bridge/diagnostics failed with error 2: Access denied' };
	modules['view.pppoe-bridge.diagnostics'] = null;
	inst = loadModule('view.pppoe-bridge.diagnostics');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('Access denied') >= 0, 'отказ ACL виден пользователю (диагностика)');

	/* C2.5 S10: состояние macvlan в диагностике — совпадение MAC, отсутствие
	 * аренды у привязанного MAC и «ждёт привязки» без ошибки. */
	diagPayload = {
		ok: true, cause: { token: 'none', source: 'none' },
		sessions: [
			{ name: 'wan1', section: 'wan1', name_valid: true, enabled: true, state: 'up',
			  mac: '02:00:00:00:00:05', lease: null, client_mac_mode: true,
			  spoof: { state: 'ok', mac: '02:00:00:00:00:05', device: 'pvmac1',
			           device_present: true, device_mac: '02:00:00:00:00:09',
			           mac_matches: false } },
			{ name: 'wan2', section: 'wan2', name_valid: true, enabled: true, state: 'down',
			  mac: null, client_mac_mode: true,
			  spoof: { state: 'waiting', device: 'pvmac2', reason: 'nobinding' } }
		],
		log: { lines: [], limit: 20, tags: [ 'pppd' ] },
		engine: { available: false }, procd: { available: false }, relay: {}, gadget: {}
	};
	modules['view.pppoe-bridge.diagnostics'] = null;
	inst = loadModule('view.pppoe-bridge.diagnostics');
	data = await inst.load();
	node = await inst.render(data);
	text = textOf(node);

	check(text.indexOf('WAN-MAC: 02:00:00:00:00:05 (macvlan pvmac1)') >= 0,
		'S10: диагностика показывает WAN-MAC и macvlan');
	check(text.indexOf('differs from the bound MAC') >= 0,
		'S10: расхождение MAC macvlan и привязки видно в диагностике');
	check(text.indexOf('has no lease') >= 0,
		'S10: предупреждение «у привязанного MAC нет аренды»');
	check(text.indexOf('waits for a binding') >= 0,
		'S10: «ждёт привязки» в диагностике — без ошибки');

	diagPayload = JSON.parse(fs.readFileSync(DIAG_JSON, 'utf8'));
}

async function viewManagement() {
	step('D. Вкладка «Управление» (management.js)');

	maps.length = 0;
	modules['view.pppoe-bridge.management'] = null;
	const inst = loadModule('view.pppoe-bridge.management');
	await inst.load();

	/* Ф1/Ф3: E-заглушка повторяет L.dom.create() — Promise в дереве это
	 * исключение (как в браузере), а не «массив как есть». */
	let node = null, renderErr = null;

	try { node = await inst.render(); }
	catch (e) { renderErr = e; }

	check(renderErr == null, 'вкладка «Управление» отрисована без исключения',
		renderErr && renderErr.message);
	check(renderErr == null && thenablesIn(node).length === 0,
		'в дереве вкладки «Управление» нет Promise',
		renderErr ? String(renderErr.message) : thenablesIn(node).length + ' промис(ов)');

	const m = maps[0], m2 = maps[1];

	eq(m.config, 'pppoe-bridge', 'первая карта — /etc/config/pppoe-bridge (settings)');
	eq(m2.config, 'dhcp', 'вторая карта — /etc/config/dhcp (пул mgmt)');
	check(m2.parsechain.indexOf('network') >= 0, 'карта пула mgmt читает ещё и /etc/config/network');

	const settings = m.sections[0];
	eq(settings.section, 'settings', 'секция settings найдена по имени');
	eq(settings.sectiontype, 'settings', 'тип секции — settings');
	eq(m.sections.length, 2, 'две группы одной секции settings (общие параметры + переподключение)');

	/* docs/pppoe-engine.md §4.1: redial_* и lcp_echo_* админ настраивает вместе,
	 * поэтому во второй группе; объявления собираем по всем группам карты. */
	const declared = {};
	m.sections.forEach((sec) => sec.options.forEach((o) => { declared[o.option] = o; }));

	/* Диапазоны и умолчания — из таблицы docs/pppoe-engine.md §4.1 (они же —
	 * константы движка; совпадение с common.sh проверяет tests/luci-app-test.sh). */
	const expect = {
		usb_mode: { kind: 'list', values: 'rndis,ecm,ncm', dflt: 'ecm' },
		usb_serial: { kind: 'flag', dflt: '1' },
		wan_device: { kind: 'value', dflt: 'eth0' },
		lan_device: { kind: 'value', dflt: 'br-lan' },
		mtu: { kind: 'value', dflt: '1492', datatype: 'range(576,1500)' },
		dhcp_lease: { kind: 'value', dflt: '2m' },
		proxy_arp: { kind: 'flag', dflt: '0' },
		addr_mode: { kind: 'list', values: 'net30,net24,strict32', dflt: 'net30' },
		redial_holdoff: { kind: 'value', dflt: '5', datatype: 'range(1,3600)' },
		redial_max_holdoff: { kind: 'value', dflt: '300', datatype: 'range(1,86400)' },
		redial_auth_holdoff: { kind: 'value', dflt: '600', datatype: 'range(1,86400)' },
		lcp_echo_interval: { kind: 'value', dflt: '20', datatype: 'range(1,3600)' },
		lcp_echo_failure: { kind: 'value', dflt: '5', datatype: 'range(1,100)' }
	};

	for (const name of Object.keys(expect)) {
		const o = declared[name];
		const want = expect[name];

		if (!o) { no('опция ' + name + ' не объявлена'); continue; }

		eq(o.default, want.dflt, 'умолчание ' + name);
		if (want.datatype)
			eq(o.datatype, want.datatype, 'диапазон ' + name);
		if (want.values)
			eq(o.values.map((v) => v[0]).join(','), want.values, 'варианты ' + name);
	}

	eq(declared.redial_holdoff.rmempty, false, 'числовые настройки пишутся в uci явно');

	/* Проверки значений. */
	check(declared.wan_device.validate('s', 'eth0') === true, 'wan_device: eth0 принимается');
	check(declared.wan_device.validate('s', 'eth0.10') === true, 'wan_device: eth0.10 (VLAN) принимается');
	check(declared.wan_device.validate('s', 'eth 0') !== true, 'wan_device: пробел отвергается');
	check(declared.wan_device.validate('s', 'a'.repeat(21)) !== true, 'wan_device: длиннее 20 символов отвергается');
	check(declared.dhcp_lease.validate('s', '2m') === true, 'dhcp_lease: 2m принимается');
	check(declared.dhcp_lease.validate('s', '120') === true, 'dhcp_lease: 120 принимается');
	check(declared.dhcp_lease.validate('s', '2x') !== true, 'dhcp_lease: мусорный суффикс отвергается');

	/* Пул mgmt. */
	const pool = m2.sections[0];
	eq(pool.section, 'mgmt', 'секция mgmt найдена');
	eq(pool.sectiontype, 'dhcp', 'тип секции — dhcp');
	const poolOpts = {};
	pool.options.forEach((o) => { poolOpts[o.option] = o; });
	eq(poolOpts.start.default, '2', 'пул mgmt: start=2 (первый адрес после устройства)');
	eq(poolOpts.limit.default, '49', 'пул mgmt: limit=49');
	eq(poolOpts.start.datatype, 'uinteger', 'start — целое');
	/* Адрес устройства читается из /etc/config/network (карта S1), а не из
	 * константы в вкладке: подменяем значение в конфиге и смотрим, что подпись
	 * следует за ним. */
	const addr0 = uci.get('network', 'mgmt', 'ipaddr');
	eq(addr0, '10.67.0.1', 'в /etc/config/network адрес mgmt = 10.67.0.1');
	eq(poolOpts.ipaddr.cfgvalue('mgmt'), addr0, 'адрес устройства — из network.mgmt.ipaddr');
	uci.set('network', 'mgmt', 'ipaddr', '10.99.0.1');
	eq(poolOpts.ipaddr.cfgvalue('mgmt'), '10.99.0.1', 'подпись следует за конфигом (не константа)');
	uci.set('network', 'mgmt', 'ipaddr', addr0);

	/* Кнопка сброса: без подтверждения ничего не делается, с подтверждением —
	 * ровно firstboot -y и reboot (эти строки должны быть в ACL пакета). */
	calls.exec.length = 0;
	global.confirm = () => false;
	await inst.handleFactoryReset({});
	eq(calls.exec.length, 0, 'отказ в подтверждении: команды не запускаются');

	global.confirm = () => true;
	await inst.handleFactoryReset({});
	eq(calls.exec.map((c) => c.join(' ')).join(' | '), '/sbin/firstboot -y | /sbin/reboot',
		'подтверждённый сброс: firstboot -y, затем reboot');
	eq(calls.reconnect.length > 0, true, 'после сброса браузер ждёт возврат устройства');

	/* Ф2: сброс запускается не всегда — ни «не стёрто», ни отказ rpcd не должны
	 * выглядеть как успешный сброс с принудительным переходом на 10.67.0.1. */
	calls.exec.length = 0;
	calls.notifications.length = 0;
	calls.reconnect.length = 0;
	resetReply = { firstboot: { code: 1 } };
	await inst.handleFactoryReset({});
	eq(calls.exec.map((c) => c.join(' ')).join(' | '), '/sbin/firstboot -y',
		'firstboot code!=0: перезагрузка не запускается');
	eq(calls.reconnect.length, 0, 'firstboot code!=0: браузер не отправляется на 10.67.0.1');
	eq(calls.modal, null, 'firstboot code!=0: модальное окно закрыто');
	check(notificationText().indexOf('NOT erased') >= 0,
		'firstboot code!=0: уведомление «конфигурация НЕ стёрта»', notificationText());

	/* Н2: ответа firstboot нет вовсе (res == null). Код в уведомлении не должен
	 * подменяться нулём: '%d'.format('?') печатает 0 (cbi.js: case 'd' —
	 * Math.floor(+param || 0)), а «код 0» читается как штатный выход. */
	calls.exec.length = 0;
	calls.notifications.length = 0;
	calls.reconnect.length = 0;
	resetReply = { firstboot: { resolve: null } };
	await inst.handleFactoryReset({});
	eq(calls.exec.map((c) => c.join(' ')).join(' | '), '/sbin/firstboot -y',
		'firstboot без ответа: перезагрузка не запускается');
	eq(calls.reconnect.length, 0, 'firstboot без ответа: браузер не отправляется на 10.67.0.1');
	eq(calls.modal, null, 'firstboot без ответа: модальное окно закрыто');
	check(notificationText().indexOf('code ?') >= 0,
		'firstboot без ответа: код показан как «?», а не 0', notificationText());

	calls.exec.length = 0;
	calls.notifications.length = 0;
	calls.reconnect.length = 0;
	resetReply = { firstboot: { reject: new Error('Access denied') } };
	await inst.handleFactoryReset({});
	eq(calls.exec.map((c) => c.join(' ')).join(' | '), '/sbin/firstboot -y',
		'отказ rpcd на firstboot: команды сброса не продолжаются');
	eq(calls.reconnect.length, 0, 'отказ rpcd: браузер не отправляется на 10.67.0.1');
	eq(calls.modal, null, 'отказ rpcd: модальное окно закрыто');
	check(notificationText().indexOf('Access denied') >= 0,
		'отказ rpcd: уведомление с причиной', notificationText());

	/* Н4: overlay стёрт, но перезагрузку запустить не удалось — устройство само
	 * не вернётся, поэтому ждать его (awaitReconnect → 10.67.0.1) нельзя: это
	 * выглядело бы как успешный сброс. Модалка закрывается, админ получает
	 * уведомление с причиной и просьбой перезагрузить устройство вручную. */
	calls.exec.length = 0;
	calls.notifications.length = 0;
	calls.reconnect.length = 0;
	resetReply = { reboot: { reject: new Error('Access denied') } };
	await inst.handleFactoryReset({});
	eq(calls.exec.map((c) => c.join(' ')).join(' | '), '/sbin/firstboot -y | /sbin/reboot',
		'отказ на reboot: обе команды запускались (конфигурация уже стёрта)');
	eq(calls.reconnect.length, 0, 'отказ на reboot: браузер не отправляется на 10.67.0.1');
	eq(calls.modal, null, 'отказ на reboot: модальное окно закрыто');
	check(notificationText().indexOf('reboot the device manually') >= 0,
		'отказ на reboot: уведомление про ручную перезагрузку', notificationText());
	check(notificationText().indexOf('Access denied') >= 0,
		'отказ на reboot: уведомление с причиной', notificationText());

	resetReply = null;

	check(node != null && textOf(node).indexOf('Factory reset') >= 0, 'панель сброса отрисована');
}

/* Сохранение формы: повторяет CBIAbstractValue.parse() из form.js. */
async function emulateSave() {
	step('E. Сохранение формы → UCI (эмуляция parse()/write() формы)');

	const edits = {
		session: {
			wan1: { password: 'newpass1' },
			wan2: { enabled: '0' },
			wan3: { username: 'login3@isp', password: 'pass3', enabled: '1', addr_mode: 'strict32' }
		},
		binding: { }
	};

	/* Новые сессии добавляются так же, как это делает кнопка «Добавить»:
	 * uci.add(config, type, name) + save. wan4 остаётся без реквизитов — так
	 * выглядит конфиг сразу после нажатия «Добавить» (см. проверку ниже). */
	uci.add('pppoe-bridge', 'session', 'wan3');
	uci.add('pppoe-bridge', 'session', 'wan4');

	/* Новая привязка на wan3 — MAC в верхнем регистре (проверяем нормализацию),
	 * плюс привязка к wan4 с невалидным MAC (должна быть отброшена формой). */
	maps.length = 0;
	modules['view.pppoe-bridge.bindings'] = null;
	const bindInst = loadModule('view.pppoe-bridge.bindings');
	await bindInst.load();
	await bindInst.render();
	const bsect = maps[0].sections[0];
	const bmac = bsect.options.find((o) => o.option == 'mac');
	const bsession = bsect.options.find((o) => o.option == 'session');

	const newSid = uci.add('pppoe-bridge', 'binding', '');
	/* Как parse() формы: write() опции, если переопределён, иначе uci.set() */
	const writeOpt = (o, sid, val) => {
		if (typeof(o.write) == 'function')
			o.write.call(o, sid, val);
		else
			uci.set('pppoe-bridge', sid, o.option, val);
	};

	writeOpt(bmac, newSid, 'AA:BB:CC:DD:EE:FF');
	writeOpt(bsession, newSid, 'wan3');

	const badSid = uci.add('pppoe-bridge', 'binding', '');
	const badErr = bmac.validate(badSid, '02-00-00-00-00-11');

	check(badErr !== true, 'привязка с невалидным MAC не сохраняется (validate)');

	/* Сессии: применяем правку значений через validate + write, как parse(). */
	maps.length = 0;
	modules['view.pppoe-bridge.sessions'] = null;
	const sessInst = loadModule('view.pppoe-bridge.sessions');
	await sessInst.load();
	await sessInst.render();
	const ssect = maps[0].sections[0];
	const byName = {};
	ssect.options.forEach((o) => { byName[o.option] = o; });

	const problems = [];

	for (const sid of Object.keys(edits.session)) {
		const values = edits.session[sid];

		for (const opt of Object.keys(values)) {
			const o = byName[opt];
			const val = values[opt];

			if (!o) {
				problems.push('вкладка не объявляет опцию ' + opt +
					' (есть: ' + Object.keys(byName).join(', ') + ')');
				continue;
			}

			/* Как form.js: у опции без своей проверки validate() возвращает true */
			const vres = (typeof(o.validate) == 'function') ? o.validate.call(o, sid, val) : true;

			if (vres !== true) {
				problems.push('опция ' + opt + ' сессии ' + sid + ' не прошла проверку');
				continue;
			}

			if (val === '') {
				if (o.rmempty || o.optional)
					uci.set('pppoe-bridge', sid, opt, '');
				else
					problems.push('пустое значение ' + opt + ' в ' + sid + ' отвергнуто (rmempty=false)');
				continue;
			}

			if (typeof(o.write) == 'function')
				o.write.call(o, sid, val);
			else
				uci.set('pppoe-bridge', sid, opt, val);
		}
	}

	check(problems.length === 0, 'правки формы проходят проверки', problems.join('; '));

	/* Пустая сессия wan4 (без логина/пароля) — так сохранять нельзя: проверяем,
	 * что форма это видит (иначе движок получит сессию без реквизитов). */
	check(byName.username.validate('wan4', '') !== true, 'сессия без логина не сохранится');

	/* Чужой MAC не привязывается к занятой сессии. */
	check(bsession.validate(newSid, 'wan2') === false || bsession.validate(newSid, 'wan2') !== true,
		'привязка к wan2 отвергается, если у неё уже есть MAC');

	/*
	 * Карта S11: включение релея и список MAC — те же validate()/write(), что
	 * делает parse() формы. Значения дежурного сценария из docs/pppoe-relay.md:
	 * релей включается осознанно, ACL — два клиента. Верхний регистр MAC
	 * проверяет нормализацию перед записью в uci.
	 */
	maps.length = 0;
	modules['view.pppoe-bridge.passthrough'] = null;
	const passInst = loadModule('view.pppoe-bridge.passthrough');
	await passInst.load();
	await passInst.render([ null, { ok: true, relay: { conf: false, enabled: false, macs: 0 } } ]);

	const rsect = maps[0].sections[0];
	const rEnabled = rsect.options.find((o) => o.option == 'enabled');
	const rMac = rsect.options.find((o) => o.option == 'mac');

	check(rMac.validate('relay', '02-00-00-00-00-09') !== true,
		'проброс: мусорный MAC в список не сохраняется (validate)');

	writeOpt(rEnabled, 'relay', '1');
	writeOpt(rMac, 'relay', [ 'AA:BB:CC:DD:EE:07', '02:00:00:00:00:08' ]);

	/*
	 * Карты S12/S15: входящие WAN→LAN — политика у ПРИВЯЗКИ (режим 'ports' и
	 * два порта). Значения проходят те же validate()/write(), что и в parse()
	 * формы; файл ниже читает движок (tests/luci-app-test.sh, шаг T3): имена
	 * опций и значения обязаны совпасть с pb_binding_policies/pb_valid_port_spec.
	 */
	const iMode = bsect.options.find((o) => o.option == 'inbound_mode');
	const iPort = bsect.options.find((o) => o.option == 'inbound_port');

	check(iPort != null && iPort.validate(newSid, '8090-8080') !== true,
		'входящие: перевёрнутый диапазон не сохраняется (validate)');

	writeOpt(iMode, newSid, 'ports');
	writeOpt(iPort, newSid, [ '22', '8080-8090' ]);

	const text = uci.save('pppoe-bridge');

	if (OUT_DIR) {
		fs.writeFileSync(path.join(OUT_DIR, 'form-saved.conf'), text);
		fs.writeFileSync(path.join(OUT_DIR, 'uci-model.json'), JSON.stringify(model, null, 1));
		ok('сохранённый формой UCI-файл записан: ' + path.join(OUT_DIR, 'form-saved.conf'));
	}

	return text;
}

/*
 * F. Пустое состояние — конфигурация образа (files/etc/config/pppoe-bridge):
 * секция settings без сессий и привязок. Именно так выглядит свежее устройство,
 * и все четыре вкладки обязаны рисоваться без исключений (критерий карты:
 * «статус работает без активных сессий»).
 */
async function emptyState() {
	step('F. Пустой конфиг (как в образе): все вкладки рендерятся');

	const pkg = model['pppoe-bridge'] || {};

	for (const name of Object.keys(pkg)) {
		if (pkg[name]['.type'] !== 'settings')
			delete pkg[name];
	}

	for (const name of [ 'sessions', 'bindings', 'passthrough', 'status', 'diagnostics', 'management' ]) {
		maps.length = 0;
		modules['view.pppoe-bridge.' + name] = null;
		statusPayload = { ok: true, error: null, sessions: [], settings: {} };

		let inst = null, node = null, err = null;

		try {
			inst = loadModule('view.pppoe-bridge.' + name);
			await inst.load();
			node = await inst.render(statusPayload);
		}
		catch (e) {
			err = e;
		}

		check(err == null && node != null, 'вкладка «' + name + '» при пустом конфиге отрисована',
			err && err.message);
		check(err == null && thenablesIn(node).length === 0,
			'вкладка «' + name + '» (пустой конфиг): в дереве нет Promise',
			err ? String(err.message) : thenablesIn(node).length + ' промис(ов)');

		if (name == 'sessions') {
			const s = maps[0].sections[0];
			const addEl = s.renderSectionAdd(null);
			check(findByClass(addEl, 'cbi-button-add').length === 1,
				'пустой конфиг: кнопка «Добавить сессию» доступна');
			eq(PB.nameError('wan1', null), null, 'пустой конфиг: имя wan1 свободно');
		}

		if (name == 'bindings') {
			const sess = maps[0].sections[0].options.find((o) => o.option == 'session');
			eq(sess.values.length, 0, 'пустой конфиг: список сессий для привязки пуст');
			check(textOf(maps[0].description).indexOf('No enabled sessions') >= 0,
				'пустой конфиг: подсказка, что сначала нужна сессия');
		}

		if (name == 'passthrough') {
			const opts = maps[0].sections[0].options.map((o) => o.option);
			check(opts.indexOf('enabled') >= 0 && opts.indexOf('mac') >= 0,
				'пустой конфиг: вкладка проброса правит enabled и список MAC');
			check(textOf(node).indexOf('Current state') >= 0,
				'пустой конфиг: блок текущего состояния отрисован');
		}

		if (name == 'status')
			check(textOf(node).indexOf('No sessions') >= 0, 'пустой конфиг: статус показывает пояснение');

		if (name == 'diagnostics')
			check(textOf(node).indexOf('No sessions') >= 0,
				'пустой конфиг: диагностика показывает пояснение вместо таблицы сессий');

		if (name == 'management') {
			const declared = {};
			maps[0].sections.forEach((sec) => sec.options.forEach((o) => { declared[o.option] = o; }));
			check(declared.mtu != null && declared.lcp_echo_failure != null,
				'пустой конфиг: параметры устройства доступны без сессий');
		}
	}
}

/* ===================== сторож i18n: сырые строки ========================== */

/*
 * Токенизатор исходника вкладки: строковые литералы, комментарии, скобки.
 * Нужен, чтобы отличить «строка внутри _()» от «сырая строка в коде»: grep по
 * файлу их не различает, а конкатенация вида 'фраза ' + 'продолжение' вообще
 * ускользает от любой построчной проверки.
 */
function tokens(src) {
	const out = [];
	let i = 0;

	while (i < src.length) {
		const c = src[i];

		if (c == '/' && src[i + 1] == '/') {
			while (i < src.length && src[i] != '\n') i++;
			continue;
		}
		if (c == '/' && src[i + 1] == '*') {
			i += 2;
			while (i < src.length && !(src[i] == '*' && src[i + 1] == '/')) i++;
			i += 2;
			continue;
		}
		if (c == '"' || c == "'" || c == '`') {
			const start = i, quote = c;
			i++;
			while (i < src.length) {
				if (src[i] == '\\') { i += 2; continue; }
				if (src[i] == quote) { i++; break; }
				i++;
			}
			out.push({ s: start, e: i, str: src.slice(start + 1, i - 1) });
			continue;
		}
		out.push({ s: i, e: i + 1, ch: c });
		i++;
	}

	return out;
}

/* Спан вызова _('…'): от имени _ до его закрывающей скобки (вложенные учтены). */
function translatedSpans(toks) {
	const spans = [];
	let i = 0;

	while (i < toks.length) {
		const t = toks[i];

		if (t.ch == '_' && !/[A-Za-z0-9_$.]/.test((toks[i - 1] || {}).ch || '') &&
		    toks[i + 1] != null && toks[i + 1].ch == '(') {
			let depth = 0, j = i + 1;

			for (; j < toks.length; j++) {
				const u = toks[j];
				if (u.str !== undefined) continue;
				if (u.ch == '(') depth++;
				else if (u.ch == ')' && --depth == 0) break;
			}

			spans.push([ t.s, (toks[j] || t).e ]);
			i = j + 1;
			continue;
		}
		i++;
	}

	return spans;
}

/*
 * Ни одной сырой пользовательской строки: любой литерал вне _(), в котором есть
 * кириллица (значит, текст для человека) или признак фразы (пробел + буквы) —
 * ошибка. Технические токены ('td', 'cbi-button', 'click', 'eth0') проходят
 * сами: в них нет пробела. Многословные технические литералы — только из этого
 * списка (загрузочные директивы LuCI и CSS-классы); новая строка для человека
 * обязана быть под _() и попасть в pot, иначе проверка ниже покраснеет.
 */
const RAW_OK = new Set([
	'use strict',
	'cbi-button cbi-button-add',
	'cbi-button cbi-button-reset',
	'cbi-button cbi-button-action important',
	'alert-message error',
	'alert-message warning',
	'tr table-titles'
]);

async function viewRawStrings() {
	step('E. i18n: пользовательские строки вкладок');

	const files = [ 'pppoe-bridge/common.js' ];
	fs.readdirSync(path.join(VIEWDIR, 'view/pppoe-bridge')).sort().forEach((f) => {
		if (f.endsWith('.js'))
			files.push('view/pppoe-bridge/' + f);
	});

	const bad = [];

	for (const rel of files) {
		const src = fs.readFileSync(path.join(VIEWDIR, rel), 'utf8');
		const toks = tokens(src);
		const spans = translatedSpans(toks);

		for (const t of toks) {
			if (t.str === undefined)
				continue;
			if (spans.some(([ a, b ]) => t.s >= a && t.e <= b))
				continue;
			if (RAW_OK.has(t.str) || /^require [a-z0-9._-]+( as [A-Za-z0-9_]+)?$/.test(t.str))
				continue;

			const cyr = /[\u0400-\u04FF]/.test(t.str);
			const phrase = /\s/.test(t.str) && /[A-Za-z\u0400-\u04FF]/.test(t.str);

			if (cyr || phrase)
				bad.push(rel + ':' + (src.slice(0, t.s).split('\n').length) + ' ' + JSON.stringify(t.str));
		}
	}

	check(bad.length == 0,
		files.length + ' файлов вкладок: ни одной пользовательской строки вне _()',
		bad.slice(0, 6).join(' | ') + (bad.length > 6 ? ' …' : ''));

	check(msgids.size >= 100,
		'через _() прошло ' + msgids.size + ' строк (сбор для сверки с pot)');
}


async function main() {
	console.log('Хостовый прогон вкладок luci-app-pppoe-bridge (карта S3)');
	console.log('модель UCI: ' + UCI_JSON);

	PB = loadModule('pppoe-bridge.common');

	await viewSessions();
	await viewBindings();
	await viewBindingsLegacy();
	await viewPassthrough();
	await viewStatus();
	await viewDiagnostics();
	await viewManagement();
	await emulateSave();
	await emptyState();
	await viewRawStrings();

	/* Собранные msgid — для сверки с pot (T9 в tests/luci-app-test.sh). */
	if (OUT_DIR)
		fs.writeFileSync(path.join(OUT_DIR, 'msgids.txt'),
			Array.from(msgids).sort().join('\n') + '\n');

	console.log('\nИТОГ (вкладки): проверок ' + (PASS + FAIL) + ', провалов ' + FAIL);
	process.exit(FAIL ? 1 : 0);
}

main().catch((e) => {
	console.error('ОШИБКА ПРОГОНА: ' + (e && e.stack ? e.stack : e));
	process.exit(2);
});
