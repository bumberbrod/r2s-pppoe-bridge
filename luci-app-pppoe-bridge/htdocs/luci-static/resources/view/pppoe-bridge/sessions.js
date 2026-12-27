'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Сессии PPPoE» (карта S3).
 *
 * form.Map поверх /etc/config/pppoe-bridge: секции `config session`, каждая —
 * один логин провайдера (движок раскладывает включённые сессии в /etc/config/
 * network секциями proto pppoe, см. docs/pppoe-engine.md §4).
 *
 * Имя сессии — имя секции (движок: «Имя сессии = имя секции»); после создания
 * оно не меняется: переименование сломало бы привязки MAC→сессия. Предел
 * MAX_SESSIONS проверяется при добавлении, занятые и зарезервированные имена —
 * тоже (PB.nameError повторяет правила движка).
 */

return view.extend({
	load: function() {
		return uci.load('pppoe-bridge');
	},

	render: function() {
		let m, s, o;

		m = new form.Map('pppoe-bridge', _('PPPoE sessions'),
			_('Each session is one provider login. Enabled sessions are brought up on the provider port (settings.wan_device); clients get the public IP of the session via a MAC binding (see the Bindings tab).'));

		s = m.section(form.TypedSection, 'session', _('Sessions'),
			_('Up to %d sessions; the name is up to %d characters (letters, digits, "-", "_"). Built-in names (wan, lan, mgmt) are taken.').format(PB.MAX_SESSIONS, PB.NAME_MAX));

		/* Имя секции = имя сессии: спрашиваем его при создании и проверяем сами. */
		s.anonymous = false;
		s.addremove = true;
		s.addbtntitle = _('Add session');
		s.delbtntitle = _('Delete session');

		s.renderSectionAdd = function(extra_class) {
			return PB.renderSessionAdd(this, extra_class);
		};

		/* Секция добавляется сразу в uci (map.save(null, true)) — не пускаем
		 * мимо правил движка даже при обходе валидатора ввода. */
		s.handleAdd = function(ev, name) {
			const err = PB.nameError(name, null);

			if (err != null) {
				ui.addNotification(null, E('p', {}, err), 'error');
				return;
			}

			return form.TypedSection.prototype.handleAdd.call(this, ev, name);
		};

		/* Удаление сессии с привязкой оставило бы «висячую» привязку: движок её
		 * молча игнорирует (pb_filter_bindings), клиент останется без адреса,
		 * а причина будет видна только в syslog. Поэтому — стоп с указанием MAC. */
		s.handleRemove = function(section_id, ev) {
			/* Привязка хранит эффективное имя сессии (option name приоритетнее
			 * sid — common.sh pb_sessions): искать её надо по нему, иначе
			 * секция с option name удаляется мимо защиты. */
			const sec = uci.get('pppoe-bridge', section_id);
			const name = (sec != null) ? PB.effName(sec) : section_id;
			const mac = PB.bindingFor(name, null);

			if (mac != null) {
				ui.addNotification(null, E('p', {},
					_('Session "%s" cannot be deleted: MAC %s is bound to it. Delete the binding on the Bindings tab first.').format(name, mac)),
					'error');
				return;
			}

			return form.TypedSection.prototype.handleRemove.call(this, section_id, ev);
		};

		o = s.option(form.Value, 'username', _('Username'),
			_('Provider login (username) for this session.'));
		o.rmempty = false;
		o.validate = function(section_id, value) {
			if (value == null || String(value).trim() === '')
				return _('Username is required');

			return true;
		};

		o = s.option(form.Value, 'password', _('Password'),
			_('Provider password. It is stored in /etc/config/pppoe-bridge in plain text (as in any OpenWrt UCI config).'));
		o.password = true;
		o.rmempty = false;
		o.validate = function(section_id, value) {
			if (value == null || String(value) === '')
				return _('Password is required');

			return true;
		};

		o = s.option(form.Flag, 'enabled', _('Session enabled'),
			_('A disabled session is not brought up: its rules, addresses and DHCP assignments are removed on save (the engine reads this option on reload).'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.ListValue, 'addr_mode', _('Session addressing mode'),
			_('Overrides settings.addr_mode for this session. "As in general settings" writes no option — the value from the Management tab is used (net30 by default).'));
		o.value('', _('as in general settings'));
		o.value('net30', _('net30 — /30, gateway is the other address of the block (fixes provider neighbours)'));
		o.value('net24', _('net24 — the client sees the provider /24 (compatible with everything)'));
		o.value('strict32', _('strict32 — the client gets exactly /32 (options 121/249 required)'));
		o.rmempty = true;

		/* MAC клиента на WAN (карта S10): сессия поднимается на macvlan pvmacN
		 * с MAC привязанного клиента — BRAS видит её как устройство клиента. */
		o = s.option(form.Flag, 'client_mac_mode', _('Client MAC on WAN'),
			_('The PPPoE session goes out with the MAC of the bound client (macvlan pvmacN): the BRAS sees the session as the client device itself. Exactly one binding is required; a session with this option but without a binding is not brought up and waits for a binding.'));
		o.default = '0';
		o.rmempty = true;

		return m.render();
	}
});
