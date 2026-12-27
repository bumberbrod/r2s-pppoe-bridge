'use strict';
'require view';
'require form';
'require fs';
'require uci';
'require ui';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Управление» (карта S3).
 *
 * Три блока:
 *   1) общие параметры движка (/etc/config/pppoe-bridge, секция settings) —
 *      usb_mode/usb_serial (карта S1), порты, MTU, лиз, proxy_arp, режим адресации;
 *   2) «Переподключение и контроль канала» — redial_* и lcp_echo_*: админ
 *      настраивает их вместе (docs/pppoe-engine.md §4.1), значения уходят в
 *      network как `keepalive '<failure> <interval>'` и `holdoff`;
 *   3) DHCP-пул управляющего сегмента (секция `config dhcp mgmt`) и адрес
 *      устройства (network.mgmt.ipaddr) — только показ: адрес зашит и в опцию 3
 *      выдачи DHCP, и в раздачу mgmt, менять его из формы нельзя;
 *   4) кнопка «сброс к заводским» — firstboot -y + reboot (как сброс флешкой,
 *      карта S4), с подтверждением; ожидание возврата устройства — только после
 *      реально запущенной перезагрузки, отказы firstboot/rpcd показываются
 *      причиной (иначе «не стёрта» выглядела бы как состоявшийся сброс).
 */

/* Движок (pb_valid_dev): имя устройства — до 20 символов из [A-Za-z0-9._:-]. */
const DEV_RE = /^[A-Za-z0-9._:-]{1,20}$/;
/* Движок принимает цифры и суффикс s/m/h/d/w (pb_load_settings). */
const LEASE_RE = /^[0-9]+[smhdw]?$/;

/* Причина отказа rpcd/fs (ACL, ubus, обрыв связи) для уведомления. */
function errorText(err) {
	if (err == null)
		return _('reason not given');
	if (typeof(err) == 'string')
		return err;

	return String(err.message || err);
}

return view.extend({
	load: function() {
		return uci.load('pppoe-bridge');
	},

	render: function() {
		let m, s, o;

		/* --- 1. общие параметры движка --------------------------------------- */
		m = new form.Map('pppoe-bridge', _('Management'),
			_('Parameters of the PPPoE→IP/DHCP engine and of the management segment. Changes are applied with the "Save & Apply" button (the engine re-reads /etc/config/pppoe-bridge).'));

		s = m.section(form.NamedSection, 'settings', 'settings', _('General settings'),
			_('The settings section is created by the device image; all options are optional — an empty option means the engine default.'));

		o = s.option(form.ListValue, 'usb_mode', _('USB emulation mode (management port)'),
			_('USB Ethernet emulation class of the management port. RNDIS is for Windows, ECM/NCM for Linux/macOS. A mode change takes effect after a device reboot.'));
		o.value('rndis', _('RNDIS (Windows)'));
		o.value('ecm', _('CDC-ECM (Linux/macOS)'));
		o.value('ncm', _('CDC-NCM (Linux/macOS)'));
		o.default = 'ecm';
		o.rmempty = false;

		o = s.option(form.Flag, 'usb_serial', _('ACM console (/dev/ttyGS0)'),
			_('Extra USB serial port function: a root console on the attached PC. It occupies an endpoint and can be disabled if the gadget runs out of resources.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'wan_device', _('Provider port'),
			_('Physical interface on which PPPoE sessions are brought up.'));
		o.default = 'eth0';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return DEV_RE.test(String(value || '')) ? true
				: _('Device name: up to 20 characters, letters, digits and "._:-"');
		};

		o = s.option(form.Value, 'lan_device', _('Client bridge'),
			_('Client segment interface: it gets the address <session IP/24>.1 and hands out addresses to clients by MAC binding.'));
		o.default = 'br-lan';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return DEV_RE.test(String(value || '')) ? true
				: _('Device name: up to 20 characters, letters, digits and "._:-"');
		};

		o = s.option(form.Value, 'mtu', _('Session MTU'),
			_('MTU/MRU of the PPPoE session and DHCP option 26 for clients (MSS clamp value = MTU − 40).'));
		o.default = '1492';
		o.rmempty = false;
		o.datatype = 'range(576,1500)';

		o = s.option(form.Value, 'dhcp_lease', _('Client lease'),
			_('Lease time in dnsmasq (s/m/h/d/w). dnsmasq keeps a minimum of 2m: a shorter value is raised to 2 minutes. The shorter the lease, the sooner a client gets a new IP after a redial.'));
		o.default = '2m';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return LEASE_RE.test(String(value || '')) ? true
				: _('Format: a number and the suffix s/m/h/d/w (for example 2m)');
		};

		o = s.option(form.Flag, 'proxy_arp', _('Answer ARP for provider /24 neighbours'),
			_('The client sees the whole provider /24 as its own network: the device answers ARP requests for neighbour addresses on behalf of the client. Keep it off: with it on, clients (macOS) reject the assigned IP after an ARP conflict (DHCPDECLINE) — live acceptance 15.10.2026. Not needed in strict32 mode.'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.ListValue, 'addr_mode', _('Client addressing mode'),
			_('net30 — the client gets the session IP with a /30 mask, and the device takes the other usable address of the same /30 block: the client and its gateway are neighbours, so the client never ARPs provider /24 neighbours (the net24 defect). Works with every DHCP client, macOS included. net24 — the client sees the whole provider /24 (compatibility). strict32 — exactly /32 plus a default route via options 121/249 (Linux, recent Windows; macOS parses 121/249 incorrectly). A single session can override the mode on the PPPoE sessions tab.'));
		o.value('net30', _('net30 — /30, gateway is the other address of the block (default)'));
		o.value('net24', _('net24 — /24, gateway <IP>.1 (compatibility)'));
		o.value('strict32', _('strict32 — /32 + route via options 121/249'));
		o.default = 'net30';
		o.rmempty = false;

		/* --- 2. переподключение и контроль канала ---------------------------- */
		s = m.section(form.NamedSection, 'settings', 'settings', _('Redial and link monitoring'),
			_('Protection against BRAS bans on a wrong password and fast link failure detection. Pauses are scheduled by the engine: after each failure the pause doubles but does not exceed the maximum; an authentication failure gives a separate long pause. While a pause is active the session is not dialled — after fixing the password press "Save & Apply" (or run /etc/init.d/pppoe-bridge reload on the device).'));

		o = s.option(form.Value, 'redial_holdoff', _('Pause before retry'), _('Seconds, 1..3600.'));
		o.default = '5';
		o.rmempty = false;
		o.datatype = 'range(1,3600)';

		o = s.option(form.Value, 'redial_max_holdoff', _('Pause growth limit'), _('Seconds, 1..86400.'));
		o.default = '300';
		o.rmempty = false;
		o.datatype = 'range(1,86400)';

		o = s.option(form.Value, 'redial_auth_holdoff', _('Pause after authentication failure'),
			_('Seconds, 1..86400. Applied when pppd rejected the username/password.'));
		o.default = '600';
		o.rmempty = false;
		o.datatype = 'range(1,86400)';

		o = s.option(form.Value, 'lcp_echo_interval', _('LCP echo interval'),
			_('Seconds, 1..3600: how often pppd checks that the provider link is alive.'));
		o.default = '20';
		o.rmempty = false;
		o.datatype = 'range(1,3600)';

		o = s.option(form.Value, 'lcp_echo_failure', _('Missed LCP echoes before disconnect'),
			_('1..100: how many unanswered echoes in a row count as a disconnect. The keepalive option sent to the network is \'<failures> <interval>\' — netifd parses it in that order.'));
		o.default = '5';
		o.rmempty = false;
		o.datatype = 'range(1,100)';

		/* --- 3. управляющий сегмент (mgmt) ----------------------------------- */
		const m2 = new form.Map('dhcp', _('Management segment (mgmt)'),
			_('Address pool for management PCs and WiFi clients: the device is 10.67.0.1 and a PC gets the first address of the pool. Management (web/SSH) is reachable only in this segment; client PPPoE sessions are not routed into it.'));

		m2.chain('network');

		const s2 = m2.section(form.NamedSection, 'mgmt', 'dhcp', _('mgmt DHCP pool'),
			_('The section is created by the image. The pool starts at an offset from the network address: start=2 is the first address after the device.'));

		o = s2.option(form.DummyValue, 'ipaddr', _('Device address'),
			_('Set in /etc/config/network (interface mgmt section) and duplicated in DHCP option 3; it cannot be changed from this form.'));
		o.cfgvalue = function() {
			return uci.get('network', 'mgmt', 'ipaddr') || '10.67.0.1';
		};
		o.default = '10.67.0.1';

		o = s2.option(form.Value, 'start', _('First pool address (offset)'),
			_('Offset from the network address: 2 is the first address after the device (a PC gets exactly that one).'));
		o.default = '2';
		o.rmempty = false;
		o.datatype = 'uinteger';

		o = s2.option(form.Value, 'limit', _('Pool size'),
			_('How many addresses after start dnsmasq hands out.'));
		o.default = '49';
		o.rmempty = false;
		o.datatype = 'uinteger';

		/* CBIMap.render() возвращает Promise (form.js: load().then(renderContents)),
		 * а L.dom.create() (E) промисы не понимает: прогон массива через create()
		 * падает на html.charCodeAt. Поэтому сначала дожидаемся карт, затем
		 * собираем дерево; возврат Promise из view.render() LuCI разрешает (так
		 * же работают sessions.js/bindings.js). */
		const self = this;

		return Promise.all([ m.render(), m2.render() ]).then(function(nodes) {
			return E('div', {}, [ nodes[0], nodes[1], self.renderResetPanel() ]);
		});
	},

	/*
	 * Сброс к заводским: стирание overlay (firstboot → /sbin/factoryreset) и
	 * перезагрузка. Права rpcd — file exec для «/sbin/firstboot -y» и
	 * «/sbin/reboot» (acl.d пакета); сама команда повторяет сброс флешкой
	 * (карта S4), но с подтверждением в браузере.
	 */
	renderResetPanel: function() {
		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, _('Factory reset')),
			E('div', { 'class': 'cbi-map-descr' },
				_('Erases the whole device configuration (sessions, bindings, root password, management settings) and reboots it. The image (squashfs) is not touched: the device returns to the state right after flashing — management on 10.67.0.1, no PPPoE sessions.')),
			E('button', {
				'class': 'cbi-button cbi-button-reset',
				'click': ui.createHandlerFn(this, 'handleFactoryReset')
			}, [ _('Reset to factory defaults') ])
		]);
	},

	handleFactoryReset: function(ev) {
		if (!confirm(_('Erase the whole device configuration and reboot it? This cannot be undone.'))) {
			return Promise.resolve();
		}

		ui.showModal(_('Factory reset…'), [
			E('p', { 'class': 'spinning' },
				_('Erasing the configuration and rebooting the device. The page will come back at 10.67.0.1 in 1–2 minutes.'))
		]);

		/* Сброс — две команды: firstboot -y (стирание overlay) и reboot. Ждать
		 * возврат устройства (ui.awaitReconnect) можно только после реально
		 * запущенной перезагрузки: при code != 0 или отказе rpcd (ACL/ubus)
		 * сброс не состоялся, и принудительный переход на 10.67.0.1 выглядел бы
		 * как успешный сброс. Ошибка не проглатывается: причина — в уведомлении. */
		return fs.exec('/sbin/firstboot', [ '-y' ]).then(function(res) {
			if (res == null || res.code != 0) {
				ui.hideModal();
				ui.addNotification(null, E('p', {},
					/* Код печатается как есть: у %d неизвестный код ('?',
					 * когда ответа нет) превращался в 0 — «с кодом 0»
					 * выглядит как штатный выход firstboot. */
					_('firstboot exited with code %s — the configuration was NOT erased.')
						.format(res != null ? res.code : '?')),
					'error');
				return false;
			}

			return fs.exec('/sbin/reboot').then(function() {
				return true;
			}, function(err) {
				/* Конфигурация уже стёрта, но перезагрузку запускает админ. */
				ui.hideModal();
				ui.addNotification(null, E('p', {},
					_('Could not start the reboot (%s). The configuration was erased — reboot the device manually.').format(errorText(err))),
					'error');
				return false;
			});
		}, function(err) {
			/* Отказ rpcd/ubus на firstboot: стирание не начиналось. */
			ui.hideModal();
			ui.addNotification(null, E('p', {},
				_('Reset failed (%s). The configuration is unchanged.').format(errorText(err))),
				'error');
			return false;
		}).then(function(rebooted) {
			if (rebooted === true)
				ui.awaitReconnect('10.67.0.1', 'openwrt.lan');
		});
	}
});
