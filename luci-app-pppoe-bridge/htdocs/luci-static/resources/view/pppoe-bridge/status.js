'use strict';
'require view';
'require dom';
'require rpc';
'require ui';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Статус» (карта S3).
 *
 * Данные собирает rpcd-плагин /usr/share/rpcd/ucode/pppoe-bridge.uc (метод ubus
 * `pppoe-bridge.status`), в браузер приходит готовый JSON:
 *   - что поднято и сколько живёт — `ubus call network.interface dump` (netifd);
 *   - IP/шлюз/устройство/MAC привязки — состояние движка /tmp/pppoe-bridge/
 *     session.<имя> (движок снимает публичный адрес с ppp, поэтому в netifd его
 *     уже не спросить, docs/pppoe-engine.md §2);
 *   - выданный клиенту лиз — /tmp/dhcp.clients.leases (инстанс dnsmasq `clients`);
 *   - пауза перед повторным набором — /tmp/pppoe-bridge/redial.<имя>.
 * Пустая конфигурация (сессий нет) — штатное состояние свежего устройства, это
 * не ошибка: вкладка показывает пояснение, а не пустую таблицу с прочерками.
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
		return fetchStatus();
	},

	render: function(data) {
		const self = this;

		this.status = (data != null) ? data : { ok: false, error: _('empty reply') };
		this.content = E('div', {});

		dom.content(this.content, this.renderStatus(this.status));

		return E('div', {}, [
			E('div', { 'class': 'cbi-map' }, [ this.content ]),
			E('div', { 'class': 'cbi-page-actions' }, [
				E('button', {
					'class': 'cbi-button cbi-button-action important',
					'click': ui.createHandlerFn(this, function() {
						return fetchStatus().then(function(st) {
							self.status = (st != null) ? st : { ok: false, error: _('empty reply') };
							dom.content(self.content, self.renderStatus(self.status));
						});
					})
				}, [ _('Refresh') ])
			])
		]);
	},

	renderStatus: function(st) {
		if (st == null || st.ok !== true) {
			return E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Status unavailable')),
				E('div', { 'class': 'alert-message error' }, [
					E('p', {}, _('Could not get the session status from rpcd.')),
					E('p', {}, [ E('em', {}, (st && st.error) ? st.error : _('reason not given')) ]),
					E('p', {}, _('Make sure rpcd is running and the rpcd-mod-ucode package is installed: the "pppoe-bridge" ubus object is registered by /usr/share/rpcd/ucode/pppoe-bridge.uc.'))
				])
			]);
		}

		const sessions = st.sessions || [];
		const settings = st.settings || {};
		const nodes = [];

		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Settings')),
			E('div', { 'class': 'cbi-section-descr' }, _('Provider port: %s; client bridge: %s; MTU: %s; addressing mode: %s; client lease: %s.')
				.format(settings.wan_device || '?', settings.lan_device || '?',
					settings.mtu || '?', settings.addr_mode || '?', settings.dhcp_lease || '?'))
		]));

		if (sessions.length === 0) {
			nodes.push(E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('No sessions')),
				E('div', { 'class': 'cbi-section-descr' },
					_('/etc/config/pppoe-bridge has no sessions — the device brings nothing up (no PPPoE traffic). Add sessions on the PPPoE sessions tab, bind clients on the Bindings tab and press "Save & Apply".'))
			]));

			return E('div', {}, nodes);
		}

		const rows = [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('Session')),
				E('th', { 'class': 'th' }, _('State')),
				E('th', { 'class': 'th' }, _('Public IP')),
				E('th', { 'class': 'th' }, _('Client gateway')),
				E('th', { 'class': 'th' }, _('Uptime')),
				E('th', { 'class': 'th' }, _('Client MAC')),
				E('th', { 'class': 'th' }, _('Assigned lease')),
				E('th', { 'class': 'th' }, _('Mode'))
			])
		];

		for (let i = 0; i < sessions.length; i++) {
			const s = sessions[i];
			const up = (s.up === true);

			rows.push(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, [
					E('strong', {}, s.name || '?'),
					s.username ? E('div', { 'class': 'cbi-section-descr' }, s.username) : '',
					(s.enabled === false) ? E('div', { 'class': 'cbi-section-descr' },
						_('session disabled (enabled=0)')) : '',
					/* Плагин помечает сессии, чьё имя движок отбрасывает
					 * (pb_valid_name: [A-Za-z0-9_-], до 9 символов) — состояние
					 * по такому имени не читается, сессия не поднимается. */
					(s.name_valid === false) ? E('div', { 'class': 'cbi-section-descr' },
						_('invalid session name — the engine skips it ([A-Za-z0-9_-], no more than 9 characters)')) : '',
					/* MAC клиента на WAN (карта S10): WAN-MAC из состояния
					 * движка или состояние «ждёт привязки»/отказ валидации. */
					(s.spoof && s.spoof.state === 'ok') ? E('div', { 'class': 'cbi-section-descr' },
						_('WAN-MAC: %s (macvlan %s)').format(s.spoof.mac || '?', s.spoof.device || '?')) : '',
					(s.spoof && s.spoof.state === 'waiting') ? E('div', { 'class': 'cbi-section-descr' },
						_('client MAC mode: waiting for a binding — the session is not brought up')) : '',
					(s.spoof && s.spoof.state === 'invalid') ? E('div', { 'class': 'cbi-section-descr' },
						_('client MAC mode: validation failed (%s) — the session is not brought up').format(PB.spoofReason(s.spoof.reason))) : '',
					/* Адресация клиента (карта S13): движок обслужил сессию
					 * не тем режимом (net30 → /24) или не выдал адрес вовсе
					 * (конфликт с другой живой сессией). Причина — от движка. */
					(s.addr && s.addr.state === 'fallback') ? E('div', { 'class': 'cbi-section-descr' },
						_('addressing: %s — the session is served as net24').format(s.addr.reason || '?')) : '',
					(s.addr && s.addr.state === 'conflict') ? E('div', { 'class': 'cbi-section-descr' },
						_('addressing: %s — no address assigned (fix the conflict and reload)').format(s.addr.reason || '?')) : ''
				]),
				E('td', { 'class': 'td' }, [
					/* Класс собирается из токенов, а не строкой с пробелом: сторож
					 * i18n требует, чтобы любые строки-фразы в исходнике были под _(). */
					E('span', { 'class': [ 'label', up ? 'success' : 'warning' ].join(' ') },
						[ up ? _('up') : _('down') ])
				]),
				E('td', { 'class': 'td' }, s.ip || '—'),
				E('td', { 'class': 'td' }, s.gateway || '—'),
				E('td', { 'class': 'td' }, up ? (PB.formatUptime(s.uptime) || '—') : '—'),
				E('td', { 'class': 'td' },
					s.mac ? s.mac : E('em', {}, _('no binding'))),
				E('td', { 'class': 'td' }, s.lease
					? _('%s (%s)').format(s.lease.ip || '?', PB.formatLeaseLeft(s.lease.expires_in) || '?')
					: E('em', {}, s.mac ? _('no lease') : '—')),
				E('td', { 'class': 'td' }, s.addr_mode || '—')
			]));

			if (s.redial && s.redial.reason) {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': 8 },
						E('em', {}, _('retry pause: reason %s, retry in %s s (next pause %s s)')
							.format(s.redial.reason,
								(s.redial.seconds_left != null) ? s.redial.seconds_left : '?',
								(s.redial.delay != null) ? s.redial.delay : '?')))
				]));
			}
		}

		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Sessions (%d)').format(sessions.length)),
			E('div', { 'class': 'cbi-section-descr' },
				_('"Client gateway" is the address of the device on the client bridge (the client ARPs for it). No lease means the client with the bound MAC has not obtained an address yet (or the lease has expired).')),
			E('div', { 'class': 'table-wrapper' }, [ E('table', { 'class': 'table' }, rows) ]),
			E('div', { 'class': 'cbi-section-descr' },
				_('Engine state: %s; client leases: %s.')
					.format(st.state_dir || '/tmp/pppoe-bridge', st.lease_file || '/tmp/dhcp.clients.leases'))
		]));

		return E('div', {}, nodes);
	}
});
