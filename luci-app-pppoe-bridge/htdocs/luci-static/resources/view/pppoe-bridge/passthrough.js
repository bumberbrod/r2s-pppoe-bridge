'use strict';
'require view';
'require form';
'require rpc';
'require uci';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Проброс PPPoE» (карта S11).
 *
 * Управление релеем (карта S6, односторонность — карта S9): секция
 * `config relay 'relay'` файла /etc/config/pppoe-bridge. До этой вкладки
 * переключателя в LuCI не было — релей правился только UCI/SSH.
 *
 * На вкладке:
 *   1) форма релея — включение (relay.enabled, по умолчанию 0, карта S9) и
 *      список MAC, которым разрешён проброс (list mac, ACL на nft в
 *      bridge-семействе). Пустой список — «разрешены все клиенты LAN-порта»:
 *      таблица ACL в этом случае снимается (pb_relay_acl_apply), поэтому
 *      подсказка формы говорит именно это, а не «никому нельзя»;
 *   2) предупреждение — релей работает на общем сегменте провайдера и
 *      односторонний: обслуживает только сессии, начатые из LAN, кадры чужого
 *      MAC на порту провайдера роняет сторож (S9, docs/pppoe-relay.md §7);
 *   3) строка текущего состояния — из rpcd-метода `pppoe-bridge.status`
 *      (поле relay): включён ли релей по конфигу, работает ли сервис
 *      pppoe-relay и сколько адресов в ACL;
 *   4) Входящие соединения WAN→LAN (карты S12, S15) на этой вкладке больше НЕ
 *      настраиваются: карта S15 перенесла политику в каждую привязку — она
 *      живёт на вкладке «Привязки» (option inbound_mode + list inbound_port
 *      секции binding), потому что клиентов несколько и политики у них разные.
 *
 * Применение — штатный Save & Apply: procd-триггер config.change (карта S8)
 * перезапускает движок, тот раскладывает /etc/config/pppoe, ставит сторож и
 * ACL, приводит firewall к политике привязок и поднимает или гасит сервис.
 * Своих ubus-вызовов применения вкладка не делает.
 */

const callStatus = rpc.declare({
	object: 'pppoe-bridge',
	method: 'status',
	expect: { '': { ok: false, error: _('rpcd returned an unexpected reply') } }
});

function fetchStatus() {
	return callStatus().catch(function(e) {
		return { ok: false, error: (e && e.message) ? e.message : String(e) };
	});
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('pppoe-bridge').then(function() {
				/*
				 * Секцию relay создаёт образ (files/etc/config/pppoe-bridge).
				 * В конфиге, правленом руками, её может не быть: тогда форма
				 * должна куда-то писать. Секция заводится в сессии uci и попадёт
				 * на диск только по Save & Apply — просмотр вкладки конфиг не
				 * меняет. Значения по умолчанию при этом ровно те, что у движка
				 * (релей выключен).
				 */
				if (uci.get('pppoe-bridge', PB.RELAY_SECTION) == null)
					uci.add('pppoe-bridge', 'relay', PB.RELAY_SECTION);
			}),
			fetchStatus()
		]);
	},

	render: function(data) {
		const self = this;
		let m, s, o;

		this.status = (data != null && data[1] != null)
			? data[1]
			: { ok: false, error: _('empty reply') };

		m = new form.Map('pppoe-bridge', _('PPPoE pass-through'),
			_('The device relays PPPoE frames between the client bridge and the provider port, so LAN clients can bring up their own sessions with the provider. The setting lives in /etc/config/pppoe-bridge (section relay) and is applied with \"Save & Apply\": the engine lays out the package config, installs the one-way guard and the per-MAC filter, then starts or stops the pppoe-relay service.'));

		s = m.section(form.NamedSection, PB.RELAY_SECTION, 'relay', _('Pass-through (relay)'),
			_('The relay section is created by the device image. Only the switch and the client list are edited here: the ports inherit settings.wan_device and settings.lan_device, the session limit and the idle timeout keep the engine defaults (64 sessions, 600 s).'));

		o = s.option(form.Flag, 'enabled', _('Enable transparent PPPoE pass-through'),
			_('Off by default (relay.enabled=0). When on, the pppoe-relay daemon passes discovery and session frames of LAN clients to the provider port and back: the client gets the provider address directly, without NAT and without a lease from this device. A session of a client occupies one relay session (maxsessions).'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.DynamicList, 'mac', _('Allowed client MACs (ACL)'),
			_('Only these LAN clients may bring up pass-through sessions. An empty list allows all LAN clients of the client bridge (the per-MAC filter is not installed at all). The engine drops malformed and duplicate entries; the form rejects a malformed MAC at once and stores the address in lower case.'));
		o.datatype = 'macaddr';
		o.placeholder = 'aa:bb:cc:dd:ee:ff';
		o.rmempty = true;

		/* Движок сравнивает MAC как есть и требует нижний регистр
		 * (pb_valid_mac), а валидатор LuCI (macaddr) пропускает и верхний —
		 * без нормализации адрес молча выпал бы из ACL. */
		o.validate = function(section_id, value) {
			return PB.relayMacError(value) || true;
		};

		o.write = function(section_id, formvalue) {
			const list = (Array.isArray(formvalue) ? formvalue : [ formvalue ])
				.map(PB.normalizeMac)
				.filter(function(mac) { return mac !== ''; });

			return this.map.data.set(
				this.uciconfig || this.section.uciconfig || this.map.config,
				this.ucisection || section_id,
				this.ucioption || this.option,
				list.length ? list : null);
		};

		return Promise.all([ m.render() ]).then(function(nodes) {
			const out = [ nodes[0] ];
			const note = self.renderConfigNotes();

			if (note != null)
				out.push(note);

			out.push(self.renderWarning(), self.renderState(self.status));

			return E('div', {}, out);
		});
	},

	/*
	 * Записи ACL, которые движок молча отбрасывает (не MAC / повтор —
	 * pb_filter_relay_macs). Форма показывает список из конфига, а nft-правило
	 * строится по отфильтрованному набору: без этой строки «ACL N адресов» в
	 * состоянии разошёлся бы с тем, что видит админ, и причину пришлось бы
	 * искать в syslog. Нет таких записей — блока нет.
	 */
	renderConfigNotes: function() {
		const raw = PB.relaySection().mac;
		const rawCount = Array.isArray(raw)
			? raw.length
			: ((raw != null && String(raw) !== '') ? 1 : 0);
		const accepted = PB.relayMacList().length;

		if (accepted === rawCount)
			return null;

		return E('div', { 'class': 'cbi-map' }, [
			E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, _('The MAC list in /etc/config/pppoe-bridge has %d entries, of which the engine accepts %d: malformed and duplicate entries are dropped (the nft rule is built from the accepted ones only).')
					.format(rawCount, accepted))
			])
		]);
	},

	/* Предупреждение о цене включения: общий сегмент провайдера, односторонность. */
	renderWarning: function() {
		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, _('Before enabling')),
			E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, _('Pass-through works on the shared provider segment: the device relays frames between the client bridge and the provider port, so the provider sees client sessions next to the sessions of this device.')),
				E('p', {}, _('The relay is one-way: only sessions initiated from the LAN are served, and PPPoE frames addressed to other MACs on the provider port are dropped, so foreign clients on the same segment are not affected. This requires the provider port to be a port of its own (not a shared switch of the provider).')),
				E('p', {}, _('Enable it deliberately: with pass-through on, every allowed client dials the provider on its own, and the traffic of those sessions does not pass through the device (no NAT, no client lease, no accounting).'))
			])
		]);
	},

	/* Строка текущего состояния: конфиг + сервис + ACL (ответ rpcd status). */
	renderState: function(st) {
		const nodes = [ E('h2', {}, _('Current state')) ];
		const relay = (st != null && st.ok === true && st.relay != null) ? st.relay : null;

		if (relay == null) {
			nodes.push(E('div', { 'class': 'alert-message error' }, [
				E('p', {}, _('The relay state is unavailable: rpcd did not return it.')),
				E('p', {}, [ E('em', {}, (st && st.error) ? st.error : _('reason not given')) ]),
				E('p', {}, _('The form still works — its values are read from /etc/config/pppoe-bridge. Make sure rpcd is running and the rpcd-mod-ucode package is installed.'))
			]));

			return E('div', { 'class': 'cbi-map' }, nodes);
		}

		nodes.push(E('div', { 'class': 'cbi-section-descr' },
			(relay.enabled !== true)
				? _('Pass-through is disabled (relay.enabled=0): the relay daemon is not started and the MAC filter is not installed.')
				: _('Pass-through is enabled (relay.enabled=1).')));

		/* Состояние сервиса: команду status отдаёт procd-скрипт пакета.
		 * Недоступна (пакета rp-pppoe-relay нет) — так и говорим, а не «работает». */
		if (relay.enabled === true) {
			if (relay.service_available !== true)
				nodes.push(E('div', { 'class': 'cbi-section-descr' },
					_('The relay service state is unknown: /etc/init.d/pppoe-relay is not available (is the rp-pppoe-relay package installed?).')));
			else if (relay.service_rc === 0)
				nodes.push(E('div', { 'class': 'cbi-section-descr' },
					_('The pppoe-relay service is running.')));
			else
				nodes.push(E('div', { 'class': 'cbi-section-descr' },
					_('The pppoe-relay service is not running (%s): the engine could not apply the configuration. Look at the Diagnostics tab.')
						.format((relay.service_text != null && relay.service_text !== '') ? relay.service_text : _('reason not given'))));
		}

		/* ACL: пустой список — не «никому нельзя», а «все клиенты LAN»
		 * (pb_relay_acl_apply снимает таблицу, docs/pppoe-relay.md §2). */
		nodes.push(E('div', { 'class': 'cbi-section-descr' },
			(relay.macs > 0)
				? _('ACL: %d client MACs are allowed.').format(relay.macs)
				: _('ACL: the MAC list is empty — all LAN clients of the client bridge are allowed.')));

		return E('div', { 'class': 'cbi-map' }, nodes);
	},

});
