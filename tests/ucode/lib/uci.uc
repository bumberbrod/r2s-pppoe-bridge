'use strict';

/*
 * Хостовая заглушка ucode-модуля `uci` для tests/luci-app-test.sh.
 *
 * В образе `import { cursor } from 'uci'` разрешается в нативный модуль
 * /usr/lib/ucode/uci.so (пакет ucode-mod-uci); на хосте его нет, поэтому тест
 * подкладывает этот файл через `ucode -L tests/ucode/lib` — набор функций,
 * который использует плагин, повторён здесь поверх JSON-модели конфигурации
 * (файл из PB_MOCK_UCI_JSON, готовит тест: tests/ucode/uci2json.py).
 *
 * Модуль ucode экспортирует функции через `export function …;` — завершающая
 * точка с запятой после export-объявления обязательна (без неё парсер этой
 * версии ucode выдаёт «Unexpected token, Expecting ';'» на закрывающей скобке),
 * а верхнеуровневый return в модуле — синтаксическая ошибка.
 *
 * Модель: { "<config>": { "<section>": { ".type": "...", ".name": "...",
 *           ".anonymous": bool, "<option>": <строка|массив> } } }
 */

import * as fs from 'fs';

function load_model() {
	let path = getenv('PB_MOCK_UCI_JSON');
	let data = path ? fs.readfile(path) : null;

	return data ? json(data) : {};
}

export function cursor() {
	const model = load_model();

	return {
		get: function(conf, section, option) {
			let pkg = model[conf];
			let sec = (pkg != null) ? pkg[section] : null;

			if (sec == null)
				return null;

			if (option == null)
				return sec;

			return (sec[option] != null) ? sec[option] : null;
		},

		foreach: function(conf, type, fn) {
			let pkg = model[conf];

			if (pkg == null)
				return false;

			let found = false;

			for (let name in pkg) {
				let sec = pkg[name];

				if (type != null && sec['.type'] != type)
					continue;

				found = true;

				if (fn(sec) === false)
					break;
			}

			return found;
		},

		load: function() {
			return true;
		}
	};
};
