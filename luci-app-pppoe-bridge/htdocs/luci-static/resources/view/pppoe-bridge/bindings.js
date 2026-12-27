'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Привязки» (карты S3, S15).
 *
 * Список секций `config binding` (mac → session) файла /etc/config/pppoe-bridge:
 * клиент с этим MAC получает по DHCP ровно публичный IP выбранной сессии
 * (движок, карта S2). Сессия выбирается из списка включённых сессий, поэтому
 * «привязка только к живой сессии» проверяется и на выборке (ListValue содержит
 * только включённые сессии), и на сохранении (PB.sessionError — на случай, если
 * сессию выключили после того, как форма была открыта).
 *
 * У КАЖДОЙ привязки — своя политика входящих соединений WAN→LAN (карта S15;
 * до неё настройка была общей в settings и не могла обслужить клиентов с
 * разными требованиями): режим inbound_mode ('all' без опции / 'none' /
 * 'ports') и список портов list inbound_port. Движок ставит в firewall правило
 * с dest_ip = IP клиента этой привязки, поэтому политики не пересекаются.
 */

return view.extend({
	load: function() {
		return uci.load('pppoe-bridge');
	},

	render: function() {
		let m, s, o;

		const live = PB.liveSessions();
		const sessions = live.map(function(sess) {
			return sess.username ? _('%s (%s)').format(sess.name, sess.username) : sess.name;
		});

		m = new form.Map('pppoe-bridge', _('Client bindings'),
			_('Client MAC → session binding: a client with this MAC receives the public IP of the selected session via DHCP and reaches the provider network without NAT. Other MACs are not served.'));

		if (live.length === 0)
			m.description += ' ' + _('No enabled sessions — add a session on the PPPoE sessions tab first.');

		s = m.section(form.TypedSection, 'binding', _('Bindings'),
			_('A session has one binding and a MAC is unique. With an empty MAC or session the section is not applied: the engine skips it and logs a message to syslog.'));

		/* У секций binding в схеме S2 нет имени (config binding без имени). */
		s.anonymous = true;
		s.addremove = true;
		s.addbtntitle = _('Add binding');
		s.delbtntitle = _('Delete binding');

		s.renderSectionAdd = function(extra_class) {
			if (live.length === 0) {
				const el = E('div', { 'class': 'cbi-section-create' });

				if (extra_class != null)
					el.classList.add(extra_class);

				el.appendChild(E('em', {}, _('No enabled sessions — there is nothing to bind to')));

				return el;
			}

			return form.TypedSection.prototype.renderSectionAdd.call(this, extra_class);
		};

		o = s.option(form.Value, 'mac', _('Client MAC'),
			_('Format aa:bb:cc:dd:ee:ff (stored in lower case). One MAC — one session.'));
		o.rmempty = false;
		o.datatype = 'macaddr';
		o.validate = function(section_id, value) {
			return PB.macError(value, section_id) || true;
		};
		/* Движок сравнивает MAC как есть (pb_valid_mac — только нижний регистр),
		 * поэтому нормализуем значение перед записью в uci. */
		o.write = function(section_id, formvalue) {
			return this.map.data.set(
				this.uciconfig || this.section.uciconfig || this.map.config,
				this.ucisection || section_id,
				this.ucioption || this.option,
				PB.normalizeMac(formvalue));
		};

		o = s.option(form.ListValue, 'session', _('Session'),
			_('Enabled session whose public IP this client will receive.'));
		o.rmempty = false;

		for (let i = 0; i < live.length; i++)
			o.value(live[i].name, sessions[i]);

		/* Сессия могла быть удалена/выключена уже после открытия формы, а с
		 * сервера приходит только текущее состояние — проверяем на сохранении. */
		o.validate = function(section_id, value) {
			return PB.sessionError(value, section_id) || true;
		};

		/* --- входящие соединения этого клиента (карта S15) ---------------- *
		 * Политика живёт в самой секции binding; движок ставит правило
		 * firewall с dest_ip = IP клиента (inb_<сессия>_<N>) и приводит его к
		 * этим значениям при ifup/ifupdate. Форма ничего не знает про nft:
		 * имена правил и reload firewall — дело движка (pb_gen_firewall). */
		o = s.option(form.ListValue, 'inbound_mode', _('Inbound connections (WAN→LAN)'),
			_('all (default) — the client is reachable from the provider network on any port and protocol: the device is a transparent bridge for this client. none — new inbound connections are denied, only replies to connections the client initiates pass. ports — only the destination ports of the list below are open (tcp and udp); ICMP is not covered.'));
		o.value('all', _('all — all inbound connections (default)'));
		o.value('none', _('none — no inbound connections'));
		o.value('ports', _('ports — only the listed ports'));
		o.default = 'all';
		o.rmempty = false;

		/* Показать ДЕЙСТВУЮЩИЙ режим привязки (фикс К1 ревью S15). Без своей
		 * опции движок берёт устаревшее settings.inbound_mode (pb_binding_policies),
		 * а ListValue с default='all' показывал 'all' и на ЛЮБОМ Save & Apply
		 * материализовал его в привязку (form.js parse(): cfgvalue=null,
		 * formvalue=default → write) — входящие молча открывались целиком.
		 * cfgvalue-фолбэк убирает оба следствия: форма показывает то же, что
		 * применит движок, а parse() видит fval==cval и НЕ пишет опцию вовсе, так
		 * что политика остаётся какой была (миграция — только осознанным выбором). */
		o.cfgvalue = function(section_id) {
			return PB.inboundMode(uci.get(PB.CONFIG, section_id));
		};

		o = s.option(form.DynamicList, 'inbound_port', _('Allowed destination ports'),
			_('A port (5900) or a range (8080-8090), one rule per entry. The engine trims spaces, drops leading zeros and duplicates; a malformed entry rejects the policy of this binding and its rules are left unchanged — the reason is shown on the Diagnostics tab and by /etc/init.d/pppoe-bridge doctor. An empty list allows nothing, the same as none.'));
		o.placeholder = _('5900 or 8080-8090');
		o.rmempty = true;
		o.depends('inbound_mode', 'ports');

		/* Источник портов — как у движка (pb_binding_policies, выбор по emode):
		 * своя опция режима у привязки → её список, режим из settings → список
		 * settings. Без фолбэка форма показала бы пустой список там, где движок
		 * открывает legacy-порты; зависит от режима (depends) при этом смотрит на
		 * значение виджета, а оно теперь действующее — строка не спрячется. */
		o.cfgvalue = function(section_id) {
			return PB.inboundPortsEffective(uci.get(PB.CONFIG, section_id));
		};

		/* Движок принимает порт/диапазон по строгому шаблону и отвергает всю
		 * политику привязки при опечатке — форма обязана отвергать то же. */
		o.validate = function(section_id, value) {
			return PB.inboundPortError(value) || true;
		};

		return Promise.all([ m.render() ]).then(function(nodes) {
			const note = renderLegacyNote();

			return (note != null) ? E('div', {}, [ note, nodes[0] ]) : nodes[0];
		});
	}
});

/*
 * Устаревшая настройка схемы S12 (settings.inbound_mode/list inbound_port).
 * Движок читает её только как умолчание для привязок без своей опции, поэтому
 * админ должен видеть: политика теперь задаётся у каждой привязки, а старая
 * настройка молча перекрывает только те привязки, где режим не выбран.
 */
function renderLegacyNote() {
	const legacy = PB.legacyInbound();

	if (legacy == null)
		return null;

	return E('div', { 'class': 'cbi-map' }, [
		E('div', { 'class': 'alert-message warning' }, [
			E('p', {}, _('The deprecated global setting settings.inbound_mode=%s is still in /etc/config/pppoe-bridge. The engine applies it only to bindings that have no mode of their own. Set the mode on every binding here and delete the old setting — otherwise the policy is easy to misread.').format(legacy.mode))
		])
	]);
}
