'use strict';

/*
 * Драйвер хостового прогона плагина /usr/share/rpcd/ucode/pppoe-bridge.uc.
 *
 * Работает как rpcd: компилирует файл плагина в raw-режиме
 * (loadfile(path, { raw_mode: true }) — как uc_vm_execute в rpcd) и вызывает
 * полученную функцию; её возвращаемое значение — словарь объектов ubus.
 * Дальше вызывается метод из PB_PLUGIN_METHOD (по умолчанию status) и его ответ
 * печатается в stdout одним JSON (его разбирают tests/luci-app-test.sh и
 * tests/procd-doctor-test.sh).
 */

const path = getenv('PB_PLUGIN_UC');
const name = getenv('PB_PLUGIN_METHOD') || 'status';
const entryfunc = loadfile(path, { raw_mode: true });

if (type(entryfunc) != 'function') {
	die('плагин не скомпилировался\n');
}

const signature = entryfunc();

if (type(signature) != 'object' || signature['pppoe-bridge'] == null) {
	die('плагин вернул не словарь объектов ubus\n');
}

const method = signature['pppoe-bridge'][name];

if (type(method) != 'object' || method.call == null) {
	die(sprintf('в плагине нет метода %s\n', name));
}

print(sprintf('%.J\n', method.call({ args: {} })));
