'use strict';
/*
 * tests/ucode/i18n-live.uc — «перевод строк вкладок на языке каталога»: берём
 * каталог переводов из СОБРАННОГО ОБРАЗА (usr/lib/lua/luci/i18n/*.lmo) и грузим
 * его ровно тем кодом, которым это делает загрузчик LuCI — C-модуль
 * luci.core (фид LuCI, modules/luci-base/src/lib/luci.c: load_catalog /
 * change_catalog / translate). Так проверяется вся цепочка
 * po → luci.mk (po2lmo) → .lmo в образе → каталог → перевод строки вкладки:
 * то, что в браузере делает dispatcher.uc при выборе языка.
 *
 * Запуск (из tests/i18n-image-check.sh):
 *   I18N_LANG=ru I18N_DIR=<выгруженный i18n> LD_LIBRARY_PATH=<libucode> \
 *     ucode -L <каталог с luci/core.so> tests/ucode/i18n-live.uc
 *
 * Код возврата: 1, если хоть одна пара msgid → перевод не сошлась.
 */
import { load_catalog, change_catalog, translate } from 'luci.core';

const LANG = getenv('I18N_LANG');
const DIR = getenv('I18N_DIR');

/* Ожидания: msgid из po/templates/pppoe-bridge.pot → перевод из po/<язык>. */
const EXPECT = {
	ru: {
		'PPPoE sessions': 'Сессии PPPoE',
		'Refresh': 'Обновить',
		'Username': 'Логин',
		'Password': 'Пароль',
		'Factory reset…': 'Сброс к заводским…',
		'up': 'поднята',
		'down': 'опущена',
		'no lease': 'лиза нет',
		'Client MAC': 'MAC клиента',
		'Status': 'Статус',
		'Bindings': 'Привязки',
		'Management': 'Управление',
		'%dd %dh': '%d д %d ч',
		'Sessions (%d)': 'Сессии (%d)',
		'Session "%s" is disabled or deleted — a binding to it does not work':
			'Сессия «%s» выключена или удалена — привязка на неё не работает'
	},
	'zh-cn': {
		'PPPoE sessions': 'PPPoE 会话',
		'Refresh': '刷新',
		'Username': '用户名',
		'Password': '密码',
		'Factory reset…': '正在恢复出厂设置…',
		'up': '已建立',
		'down': '未建立',
		'no lease': '无租约',
		'Client MAC': '客户端 MAC',
		'Status': '状态',
		'Bindings': '绑定',
		'Management': '管理',
		'%dd %dh': '%d天 %d小时',
		'Sessions (%d)': '会话（%d）',
		'Session "%s" is disabled or deleted — a binding to it does not work':
			'会话 "%s" 已禁用或删除 — 绑定不会生效'
	}
};

if (!load_catalog(LANG, DIR))
	warn(sprintf('каталог %s: файлов *.%s.lmo нет\n', LANG, LANG));
else
	change_catalog(LANG);

const expect = EXPECT[LANG];
if (expect == null) {
	/*
	 * Контроль: каталога перевода для языка нет (язык en или пакет перевода не
	 * установлен). LuCI зовёт перевод так, чтобы строка осталась английской —
	 * ucode dispatcher.uc:912 `_: (...args) => translate(...args) ?? args[0]`
	 * (в браузере тем же занимается клиентский `_()`). Проверяем именно это:
	 * translate() без каталога не даёт перевода, а UI показывает msgid.
	 */
	const key = 'PPPoE sessions';
	const raw = translate(key);
	const ui = raw ?? key;

	if (ui == key) {
		printf('  OK   контроль: без каталога translate() → %s, строка остаётся английской ("%s")\n',
			type(raw), ui);
		printf('EN-FALLBACK-OK\n');
		exit(0);
	}

	printf('  FAIL контроль: без каталога строка стала "%s" (ожидался msgid "%s")\n', ui, key);
	exit(1);
}

let fail = 0;

for (let key, val in expect) {
	const got = translate(key);

	if (got != val) {
		fail++;
		printf('  FAIL %s → %s (ожидалось %s)\n', key, got, val);
	}
	else {
		printf('  OK   %s → %s\n', key, got);
	}
}

printf('ИТОГ (i18n-live, %s): проверок %d, провалов %d\n', LANG, length(expect), fail);
exit(fail ? 1 : 0);
