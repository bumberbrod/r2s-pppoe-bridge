'use strict';
'require view';
'require dom';
'require rpc';
'require ui';
'require pppoe-bridge.common as PB';

/*
 * Вкладка «Диагностика» (карта S8): причина отказа видна без SSH-археологии.
 *
 * Данные собирает rpcd-плагин (метод ubus `pppoe-bridge.diagnostics`,
 * /usr/share/rpcd/ucode/pppoe-bridge.uc):
 *   - `engine` — вывод `/etc/init.d/pppoe-bridge status` (сессии, привязки,
 *     туннели, релей) и код возврата;
 *   - `procd`  — зарегистрирован ли сервис и встал ли триггер config.change:
 *     от этого зависит, перезапустит ли движок кнопка «Save & Apply»;
 *   - `sessions` — те же данные, что у вкладки «Статус» (состояние движка,
 *     netifd, лиз клиента, пауза повтора) плюс `state`:
 *     up | down | paused;
 *   - `cause` — машинный токен причины последнего отказа (auth, timeout, peer,
 *     decline, dnsmasq, relay, device, none) и источник (pause — назначенная
 *     пауза повтора, log — разбор строк лога, none — ни того, ни другого);
 *   - `log` — последние строки logread по тегам движка;
 *   - `relay` — релей PPPoE (карта S6): секция, ACL по MAC, сервис;
 *   - `gadget` — USB-гаджет управления (карта U1): UDC, netdev, порт моста.
 *
 * Плагин отдаёт токены, а не тексты: переводы живут здесь, через _() — иначе
 * строки не попадали бы в pot/po (карта S7). Те же токены считает `doctor`
 * движка (pb_diag_token в common.sh), а совпадение разборов стережёт
 * tests/procd-doctor-test.sh.
 *
 * Пустое состояние (сессий нет, лог пуст) — штатный ответ: вкладка показывает
 * пояснения, а не ошибку.
 */

const callDiagnostics = rpc.declare({
	object: 'pppoe-bridge',
	method: 'diagnostics',
	expect: { '': { ok: false, error: _('rpcd returned an unexpected reply') } }
});

function fetchDiagnostics() {
	return callDiagnostics().catch(function(e) {
		return { ok: false, error: (e && e.message) ? e.message : String(e) };
	});
}

/* Состояние сессии (плагин: up | down | paused). */
const STATE_TEXT = {
	up: _('up'),
	down: _('down'),
	paused: _('retry pause')
};

/* Причина отказа: токен → [что случилось, куда смотреть]. */
const CAUSE_TEXT = {
	auth: [ _('Wrong login or password: the BRAS rejected authentication'),
		_('Check the login and password on the PPPoE sessions tab. After a failure the engine keeps a long retry pause (redial_auth_holdoff, 600 s by default), so a fix is picked up with a delay — press «Save & Apply» to dial at once.') ],
	timeout: [ _('The BRAS does not answer: no reply to PPPoE discovery or LCP'),
		_('Check the provider cable and port, whether the line is already busy with another session or device, and the relay state on the Status tab.') ],
	peer: [ _('The provider dropped the session (LCP terminated or termination on timeout)'),
		_('This is a normal disconnect and the engine redials by itself; if drops are frequent, ask the operator (LCP echo interval and failure count).') ],
	decline: [ _('The client rejected the assigned address (DHCPDECLINE): it sees a foreign reply to the ARP of its address'),
		_('Check proxy_arp (default 0: option proxy_arp \'0\') and make sure there is no second DHCP/NAT device in the client segment: the decline and offer cycle leaves the client without an address.') ],
	dnsmasq: [ _('The client segment did not come up or dnsmasq rejected the configuration'),
		_('Look at the dnsmasq lines below: the segment file is /tmp/dnsmasq.clients.d/pppoe-bridge.conf, the instance is clients.') ],
	relay: [ _('The PPPoE relay was not applied: most often the per-MAC ACL did not install'),
		_('Look at the pppoe-bridge lines below and check the rp-pppoe-relay service on the device (/etc/init.d/pppoe-relay status).') ],
	device: [ _('A device or interface is missing (USB gadget, USB WiFi, bridge)'),
		_('Check the USB gadget state below and the USB lines of dmesg on the device.') ],
	none: [ _('No explicit failure in the last log lines'),
		_('Look at the log below and at the Status tab: sessions, bindings, client leases.') ]
};

/* Пауза повтора сессии: причина из состояния движка (pb_redial_reason). */
const REDIAL_TEXT = {
	auth: _('wrong login or password'),
	fail: _('link or dial failure'),
	stop: _('stopped'),
	up: _('back up')
};

function causeText(d) {
	const token = (d && d.cause && d.cause.token) ? d.cause.token : 'none';

	return CAUSE_TEXT[token] || CAUSE_TEXT.none;
}

function stateText(s) {
	return STATE_TEXT[s.state] || STATE_TEXT.down;
}

function redialText(redial) {
	const what = REDIAL_TEXT[redial.reason] || _('unknown reason');
	const left = (redial.seconds_left != null) ? redial.seconds_left : '?';

	return _('%s; retry in %s s (attempt %s)').format(what, left, redial.fails);
}

return view.extend({
	load: function() {
		return fetchDiagnostics();
	},

	render: function(data) {
		const self = this;

		this.diag = (data != null) ? data : { ok: false, error: _('empty reply') };
		this.content = E('div', {});

		dom.content(this.content, this.renderDiag(this.diag));

		return E('div', {}, [
			E('div', { 'class': 'cbi-map' }, [ this.content ]),
			E('div', { 'class': 'cbi-page-actions' }, [
				E('button', {
					'class': 'cbi-button cbi-button-action important',
					'click': ui.createHandlerFn(this, function() {
						return fetchDiagnostics().then(function(dg) {
							self.diag = (dg != null) ? dg : { ok: false, error: _('empty reply') };
							dom.content(self.content, self.renderDiag(self.diag));
						});
					})
				}, [ _('Refresh') ])
			])
		]);
	},

	renderDiag: function(d) {
		if (d == null || d.ok !== true) {
			return E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Diagnostics unavailable')),
				E('div', { 'class': 'alert-message error' }, [
					E('p', {}, _('Could not get diagnostics from rpcd.')),
					E('p', {}, [ E('em', {}, (d && d.error) ? d.error : _('reason not given')) ]),
					E('p', {}, _('Make sure rpcd is running and the rpcd-mod-ucode package is installed: the "pppoe-bridge" ubus object is registered by /usr/share/rpcd/ucode/pppoe-bridge.uc.'))
				])
			]);
		}

		const nodes = [];
		const cause = causeText(d);
		const engine = d.engine || {};
		const procd = d.procd || {};
		const log = d.log || { lines: [] };
		const relay = d.relay || {};
		const gadget = d.gadget || {};
		const sessions = d.sessions || [];

		/* 1. Причина последнего отказа. */
		const source = (d.cause && d.cause.source == 'pause')
			? _('Reason source: the retry pause assigned by the engine')
			: ((d.cause && d.cause.source == 'log')
				? _('Reason source: the log lines below')
				: _('Reason source: no failure found'));

		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Last failure')),
			E('div', { 'class': 'alert-message error' }, [
				E('p', {}, [ E('strong', {}, cause[0]) ]),
				E('p', {}, cause[1])
			]),
			E('div', { 'class': 'cbi-section-descr' }, source)
		]));

		/* 2. Движок и регистрация сервиса в procd: без триггера config.change
		 * правка конфигурации в LuCI + «Save & Apply» движок не перезапустит. */
		const procdText = procd.available !== true
			? _('procd did not answer: the service state is unknown')
			: (procd.trigger === true
				? _('procd service is active, the config.change trigger is registered: «Save & Apply» restarts the engine')
				: (procd.registered === true
					? _('procd service is active but has no config.change trigger: «Save & Apply» does NOT restart the engine — run /etc/init.d/pppoe-bridge reload')
					: _('The engine service is not registered in procd: it was started outside /etc/init.d')));

		const engineNodes = [
			E('h3', {}, _('Engine status')),
			E('div', { 'class': 'cbi-section-descr' }, procdText)
		];

		if (engine.available === true && engine.status_text)
			engineNodes.push(E('pre', {}, engine.status_text));
		else
			engineNodes.push(E('div', { 'class': 'cbi-section-descr' },
				_('The engine did not answer /etc/init.d/pppoe-bridge status: the service is stopped or the script is missing.')));

		engineNodes.push(E('div', { 'class': 'cbi-section-descr' },
			_('Engine state: %s; client leases: %s.').format(engine.state_dir || '/tmp/pppoe-bridge', engine.lease_file || '/tmp/dhcp.clients.leases')));

		nodes.push(E('div', { 'class': 'cbi-section' }, engineNodes));

		/* 3. Сессии: состояние и причина (пауза повтора — из состояния движка). */
		const rows = [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('Session')),
				E('th', { 'class': 'th' }, _('State')),
				E('th', { 'class': 'th' }, _('Public IP')),
				E('th', { 'class': 'th' }, _('Client MAC')),
				E('th', { 'class': 'th' }, _('Reason'))
			])
		];

		for (let i = 0; i < sessions.length; i++) {
			const s = sessions[i];
			const up = (s.state === 'up');

			rows.push(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, [
					E('strong', {}, s.name || '?'),
					s.username ? E('div', { 'class': 'cbi-section-descr' }, s.username) : ''
				]),
				E('td', { 'class': 'td' }, [
					E('span', { 'class': [ 'label', up ? 'success' : 'warning' ].join(' ') },
						[ stateText(s) ]),
					(s.enabled === false) ? E('div', { 'class': 'cbi-section-descr' },
						_('session disabled (enabled=0)')) : '',
					(s.name_valid === false) ? E('div', { 'class': 'cbi-section-descr' },
						_('invalid session name — the engine skips it ([A-Za-z0-9_-], no more than 9 characters)')) : ''
				]),
				E('td', { 'class': 'td' }, s.ip || '—'),
				E('td', { 'class': 'td' }, s.mac ? s.mac : E('em', {}, _('no binding'))),
				E('td', { 'class': 'td' }, s.redial ? redialText(s.redial) : '—')
			]));

			if (s.device_present === false && s.device)
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': 5 },
						E('em', {}, _('device %s is missing: the session is not up yet').format(s.device)))
				]));

			/* MAC клиента на WAN (карта S10): состояние macvlan, совпадение
			 * MAC с привязкой и предупреждение о неизвестном MAC (клиент мог
			 * сменить MAC — аренды нет, сессия при этом живёт со старым MAC). */
			if (s.spoof && s.spoof.state === 'ok') {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': 5 },
						E('em', {}, _('WAN-MAC: %s (macvlan %s) — the session goes out with the client MAC').format(
							s.spoof.mac || '?', s.spoof.device || '?')))
				]));

				if (s.spoof.device_present === false)
					rows.push(E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td', 'colspan': 5 },
							E('em', {}, _('the macvlan device %s is missing: it is created by netifd when the session is brought up').format(s.spoof.device || '?')))
					]));
				else if (s.spoof.mac_matches === false)
					rows.push(E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td', 'colspan': 5 },
							E('em', {}, _('macvlan MAC %s differs from the bound MAC %s: reload the engine (the session is restarted and the device is recreated)').format(
								s.spoof.device_mac || '?', s.spoof.mac || '?')))
					]));

				if (s.mac && !s.lease)
					rows.push(E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td', 'colspan': 5 },
							E('em', {}, _('the bound MAC has no lease: the client may have changed its MAC or has not requested an address yet (the session keeps the bound MAC)')))
					]));
			}
			else if (s.spoof && s.spoof.state === 'waiting') {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': 5 },
						E('em', {}, _('client MAC mode is on, but the session has no binding: it waits for a binding and is not brought up')))
				]));
			}
			else if (s.spoof && s.spoof.state === 'invalid') {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': 5 },
						E('em', {}, _('client MAC mode is on, but validation failed (%s): the session is not brought up').format(PB.spoofReason(s.spoof.reason))))
				]));
			}
		}

		if (sessions.length === 0) {
			nodes.push(E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('No sessions')),
				E('div', { 'class': 'cbi-section-descr' },
					_('/etc/config/pppoe-bridge has no sessions — the device brings nothing up. Add sessions on the PPPoE sessions tab and press «Save & Apply».'))
			]));
		}
		else {
			nodes.push(E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Sessions (%d)').format(sessions.length)),
				E('div', { 'class': 'table-wrapper' }, [ E('table', { 'class': 'table' }, rows) ])
			]));
		}

		/* 4. Входящие соединения WAN→LAN (карты S12, S15): политика КАЖДОЙ
		 * привязки и фактические правила движка в /etc/config/firewall
		 * (inb_<номер сессии>_<N>, dest_ip = IP клиента). Политику задаёт
		 * вкладка «Привязки»; здесь видно, что задано и что стоит в firewall —
		 * расхождение означает, что сессия не поднята (правило ставится на
		 * ifup) или политика привязки отвергнута (причина — в doctor). */
		const inbound = d.inbound || {};
		const inBindings = inbound.bindings || [];
		const inUnbound = inbound.unbound || [];
		const inNodes = [ E('h3', {}, _('Inbound connections (WAN→LAN)')) ];

		if (inbound.legacy != null) {
			inNodes.push(E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, _('The deprecated global setting settings.inbound_mode=%s is still in the configuration: the engine applies it only to bindings that have no mode of their own. Set the mode on every binding.').format(inbound.legacy.mode))
			]));
		}

		if (inBindings.length === 0) {
			inNodes.push(E('div', { 'class': 'cbi-section-descr' },
				_('No bindings: no inbound rules are installed — clients are not served.')));
		}
		else {
			const inRows = [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, _('Session')),
					E('th', { 'class': 'th' }, _('Client MAC')),
					E('th', { 'class': 'th' }, _('Policy')),
					E('th', { 'class': 'th' }, _('Client IP')),
					E('th', { 'class': 'th' }, _('Rules in firewall'))
				])
			];

			for (let i = 0; i < inBindings.length; i++) {
				const b = inBindings[i];
				const mode = (b.mode != null) ? String(b.mode) : 'all';
				const ports = b.ports || [];
				let policy;

				if (mode === 'ports')
					policy = (ports.length > 0)
						? _('ports: %s').format(ports.join(', '))
						: _('ports: the list is empty — inbound connections are denied');
				else if (mode === 'none')
					policy = _('none — inbound connections are denied');
				else if (mode === 'all')
					policy = _('all — any port and protocol');
				else
					policy = _('unrecognised mode: %s').format(mode);

				inRows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, b.session),
					E('td', { 'class': 'td' }, b.mac),
					E('td', { 'class': 'td' }, policy),
					E('td', { 'class': 'td' }, b.ip || '—'),
					E('td', { 'class': 'td' }, String(b.rules || 0))
				]));
			}

			inNodes.push(E('div', { 'class': 'table-wrapper' }, [ E('table', { 'class': 'table' }, inRows) ]));
		}

		if (inUnbound.length > 0) {
			inNodes.push(E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, _('Rules without a matching binding: %s. The next ifup or reload removes them.').format(
					inUnbound.map(function(r) { return r.section; }).join(', ')))
			]));
		}

		nodes.push(E('div', { 'class': 'cbi-section' }, inNodes));

		/* 5. Релей PPPoE (карта S6). */
		const relayService = (relay.service_available === true)
			? (relay.service_text || '—')
			: _('the relay service did not answer');

		const relayNodes = [
			E('h3', {}, _('PPPoE relay')),
			E('div', { 'class': 'cbi-section-descr' },
				relay.conf === true
					? _('The relay section is in /etc/config/pppoe: server %s, client %s.').format(
						(relay.server_interface || []).join(', ') || '?', (relay.client_interface || []).join(', ') || '?')
					: _('The relay section is not in /etc/config/pppoe: the engine did not lay it out (the relay cannot pass frames to the package daemon).')),
			E('div', { 'class': 'cbi-section-descr' },
				_('Settings: enabled %s; clients allowed by MAC: %s.').format(
					relay.enabled === true ? _('yes') : _('no'),
					relay.macs > 0 ? String(relay.macs) : _('all LAN clients')))
		];

		if (relay.service_available === true)
			relayNodes.push(E('pre', {}, relayService));

		nodes.push(E('div', { 'class': 'cbi-section' }, relayNodes));

		/* 6. USB-гаджет управления (карта S1). */
		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('USB gadget')),
			E('div', { 'class': 'cbi-section-descr' },
				gadget.udc
					? _('USB controller (UDC): %s.').format(gadget.udc)
					: _('No USB controller (UDC): the gadget is not assembled — no driver, no power from the PC, or the port is not in device mode.')),
			E('div', { 'class': 'cbi-section-descr' },
				_('Control interfaces (usb0 / br-mgmt port): %s / %s, back end (Ethernet port).').format(
					gadget.netdev === true ? _('present') : _('missing'),
					gadget.bridge_port === true ? _('present') : _('missing')))
		]));

		/* 7. Хвост лога. */
		const logNodes = [
			E('h3', {}, _('Log (tags %s)').format((log.tags || []).join(', ')))
		];

		if (log.error === true)
			logNodes.push(E('div', { 'class': 'cbi-section-descr' },
				_('logread did not answer: the log is unavailable (the journal lives in RAM and is cleared on reboot).')));
		else if ((log.lines || []).length === 0)
			logNodes.push(E('div', { 'class': 'cbi-section-descr' },
				_('No log lines for these tags yet: nothing has failed since the last reboot.')));
		else
			logNodes.push(E('pre', {}, log.lines.join('\n')));

		logNodes.push(E('div', { 'class': 'cbi-section-descr' }, _('Last %d lines.').format(log.limit || 20)));
		nodes.push(E('div', { 'class': 'cbi-section' }, logNodes));

		return E('div', {}, nodes);
	}
});
