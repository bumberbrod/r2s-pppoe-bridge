# LuCI-плагин PPPoE Bridge (карта S3)

[English](../luci-plugin.md) | **Русский** | [简体中文](../zh-CN/luci-plugin.md)

Пакет `luci-app-pppoe-bridge` — веб-интерфейс устройства: сессии PPPoE,
MAC-привязки клиентов, статус, управление (параметры движка, пул mgmt, сброс
к заводским). Пакет **полностью текстовый** (JS/JSON/ucode), без Lua и без
компилируемых артефактов: `PKGARCH=all`, `htdocs/ru/` + `root/`.

Каркас — client-side JS-views LuCI (`view.extend` + `form.Map` поверх UCI) и
rpcd-плагин на **ucode**; Lua-контроллеры не используются (docs/ru/research/
landscape.md п.4).

## 1. Состав пакета

| Файл | Роль |
|---|---|
| `Makefile` | `luci.mk` из фида LuCI, `PKGARCH=all`, зависимости `luci-base`, `rpcd-mod-ucode`, `ucode-mod-uci`, `ucode-mod-fs` |
| `htdocs/ru/luci-static/resources/view/pppoe-bridge/common.js` | общие правила и помощники вкладок (имя сессии, MAC, лимит сессий, формат вывода) |
| `.../view/pppoe-bridge/sessions.js` | вкладка «Сессии PPPoE» |
| `.../view/pppoe-bridge/bindings.js` | вкладка «Привязки» |
| `.../view/pppoe-bridge/passthrough.js` | вкладка «Проброс PPPoE» (карта S11): включение релея и ACL по MAC |
| `.../view/pppoe-bridge/status.js` | вкладка «Статус» (данные rpcd) |
| `.../view/pppoe-bridge/diagnostics.js` | вкладка «Диагностика» (карта S8): причина отказа, статус движка и procd, лог, релей, usb-гаджет |
| `.../view/pppoe-bridge/management.js` | вкладка «Управление» |
| `root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json` | меню: Services → PPPoE Bridge, шесть дочерних пунктов |
| `root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json` | права rpcd (uci, ubus-объект, file exec для кнопки сброса) |
| `root/usr/share/rpcd/ucode/pppoe-bridge.uc` | rpcd-плагин: методы ubus `pppoe-bridge.status` и `pppoe-bridge.diagnostics` |
| `po/templates/pppoe-bridge.pot` | шаблон перевода: все msgid вкладок, меню и ACL (сканируется `build/i18n-scan.pl`) |
| `po/ru/pppoe-bridge.po`, `po/zh_Hans/pppoe-bridge.po` | переводы (100% покрытие): `luci.mk` собирает из них `luci-i18n-pppoe-bridge-ru` и `-zh-cn` |

В образе JS минифицируется (`luci.mk`: `jsmin`, `LUCI_MINIFY_JS=1`) — имена и
пути файлов не меняются, поэтому в rootfs они те же.

## 2. Структура экранов

Меню: **Services → PPPoE Bridge** (порядок 55), пункты — «Сессии PPPoE»,
«Привязки», «Проброс PPPoE» (карта S11), «Статус», «Диагностика» (карта S8),
«Управление».

### 2.1. Сессии PPPoE (`sessions.js`)

`form.Map('pppoe-bridge')` + `form.TypedSection 'session'` (именованные секции:
имя секции = имя сессии = имя интерфейса `pppoe-<имя>`).

* поля: `username` (Value, обязательное), `password` (Value, `password=true`,
  обязательное), `enabled` (Flag, по умолчанию `1`), `addr_mode`
  (`ListValue`: «как в общих настройках» | `net30` | `net24` | `strict32` —
  пустое значение опцию не пишет, движок берёт `settings.addr_mode`, по
  умолчанию `net30`, карта S13);
* кнопка «Добавить сессию» спрашивает имя и проверяет его теми же правилами,
  что движок (`pb_valid_name`/`pb_reserved_name`): `[A-Za-z0-9_-]`, не длиннее
  9 символов (`pppoe-<имя>` ≤ IFNAMSIZ−1), не занято, не из
  `wan lan mgmt loopback globals`; при 4 сессиях кнопки нет — вместо неё
  пояснение о пределе (решение 13.10.2026: 2–4 сессии);
* удаление сессии, к которой привязан MAC, запрещено с сообщением (иначе
  привязка осталась бы «висячей»: движок молча её игнорирует, а клиент остаётся
  без адреса — причина была бы видна только в syslog устройства).

### 2.2. Привязки (`bindings.js`)

`form.TypedSection 'binding'` (анонимные секции — как в схеме S2).

* `mac` — `Value` с типом `macaddr` и дополнительной проверкой: MAC обязателен,
  уникален среди привязок; при записи в uci нормализуется к нижнему регистру
  (движок сверяет MAC как есть, `pb_valid_mac` знает только нижний регистр);
* `session` — `ListValue`, значения — **включённые** сессии (имя + логин);
  проверка на сохранении: сессия должна быть включена и не иметь другой
  привязки (у сессии одна привязка — `pb_filter_bindings`);
* `inbound_mode` — `ListValue` «Входящие соединения (WAN→LAN)» с тремя
  значениями движка (`all`, `none`, `ports`; `o.default = 'all'`, как
  `PB_DEF_INBOUND_MODE`), `inbound_port` — `DynamicList` «Разрешённые порты
  назначения», видна только в режиме `ports` (`o.depends`), каждая запись
  проверяется `PB.inboundPortError` по правилам движка (`pb_valid_port_spec`).
  Политика действует на ЭТУ привязку: движок ставит правило с `dest_ip` = IP
  клиента (docs/ru/pppoe-engine.md §13);
* у привязки БЕЗ своей опции форма показывает **действующий** режим и порты:
  устаревшую `settings.inbound_mode`/`list inbound_port`, иначе `all`
  (`PB.inboundMode`/`PB.inboundPortsEffective` — тот же выбор источника, что в
  `pb_binding_policies`). Это не косметика: `ListValue` с `default='all'`
  показывал `all` при legacy-`none` и на ЛЮБОМ «Save & Apply» записывал `all`
  в привязку (`form.js parse()` пишет, когда `formvalue != cfgvalue`), молча
  открывая входящие целиком. Фикс К1 ревью S15: `cfgvalue`-фолбэк делает
  `formvalue == cfgvalue`, поэтому сохранение ничего не пишет, а политику
  задают осознанным выбором режима (баннер над формой про устаревшую
  настройку остался);
* без включённых сессий кнопка добавления заменена пояснением, а в описании
  карты подсказка «сначала добавьте сессию».

### 2.3. Проброс PPPoE (`passthrough.js`, карты S11, S12)

Управление релеем (карта S6): до этой вкладки переключателя в LuCI не было —
секция `relay` правилась только через UCI/SSH. Вкладка — `form.NamedSection`
над секцией `relay` файла `/etc/config/pppoe-bridge`, поэтому правит ровно те
опции, которые читает движок (`pb_relay_load`/`pb_relay_macs`), а применяет
штатный «Save & Apply» (procd-триггер `config.change`, карта S8): своих
ubus-вызовов применения вкладка не делает.

* `enabled` — флаг «Включить прозрачный проброс PPPoE», по умолчанию **выключен**
  (`relay.enabled=0`, карты S9). Нет опции — тоже выключено: так же считает
  движок (`PB_DEF_RELAY_ENABLED=0`). Если секции `relay` в конфиге нет (файл
  правили руками), форма заводит её в сессии uci — на диск секция попадёт
  только по «Save & Apply»;
* `mac` — `form.DynamicList` «Разрешённые MAC клиентов (ACL)»: каждая запись
  проверяется как MAC (`datatype 'macaddr'` плюс `PB.relayMacError`), при записи
  приводится к нижнему регистру и уходит в UCI списком (`list mac …`) — движок
  сравнивает MAC как есть и знает только нижний регистр (`pb_valid_mac`).
  **Пустой список — это «разрешены все клиенты LAN-порта», а не «никому
  нельзя»**: движок в этом случае ACL не ставит вовсе
  (`pb_relay_acl_apply` снимает таблицу, docs/ru/pppoe-relay.md §2). Подсказка
  формы говорит именно это, иначе админ считал бы проброс закрытым, а он был
  бы открыт всем;
* предупреждение — релей работает на общем сегменте провайдера и односторонний
  (карта S9): обслуживаются только сессии, начатые из LAN, кадры чужого MAC на
  порту провайдера роняет сторож; включать осознанно;
* строка текущего состояния — из `pppoe-bridge.status` (поле `relay`): включён
  ли релей по конфигу, работает ли сервис `pppoe-relay` (по
  `/etc/init.d/pppoe-relay status`) и сколько адресов в ACL. Форма показывает
  черновик правки, эта строка — то, что лежит в конфиге и работает сейчас.

Входящие соединения WAN→LAN (карты S12, S15) на этой вкладке **не
настраиваются**: карта S15 перенесла политику в каждую привязку (см. §2.2,
вкладка «Привязки»), потому что клиентов несколько и политики у них разные.
Общей секции `settings` с `inbound_mode`/`inbound_port` в форме больше нет —
два источника истины разошлись бы.

### 2.4. Статус (`status.js`)

Данные — rpc-метод `pppoe-bridge.status` (см. §4), кнопка «Обновить»
перезапрашивает без перезагрузки страницы.

Таблица по сессиям: имя (и логин), состояние (поднята/опущена), публичный IP,
шлюз клиента (`PB_ST_GW`), аптайм (netifd), MAC привязанного клиента, выданный
лиз (IP + остаток), режим адресации. Сессия с недопустимым именем
(`name_valid:false` — движок её пропускает) помечена в таблице словами.
Если движок обслужил сессию не тем режимом, что задан (карта S13: адрес не
раскладывается в /30 → выдан /24 — `addr.state=fallback`), или не выдал адрес
вовсе (конфликт с адресом другой живой сессии — `addr.state=conflict`), под
именем сессии выводится причина словами движка (`addr.reason`).
Под таблицей — строка с паузой повтора
(причина, остаток, следующая пауза), если она назначена; в служебной подписи —
каталог состояния движка и файл лизов.

Пустое состояние: если сессий нет (свежее устройство), показывается пояснение
«Сессий нет» — это не ошибка. Ошибка rpcd (или отказ ACL) показывается
отдельным блоком с причиной и подсказкой про `rpcd-mod-ucode`.

### 2.5. Диагностика (`diagnostics.js`, карта S8)

Данные — rpc-метод `pppoe-bridge.diagnostics` (см. §4). Вкладка отвечает на
вопрос «почему не работает», не требуя SSH:

* **последний отказ** — назван словами (токен из ответа → текст перевода:
  неверный логин/пароль, BRAS не отвечает, сброс провайдером, DHCPDECLINE,
  ошибка dnsmasq, отказ релея, нет устройства) и подсказка, куда смотреть;
  рядом — источник причины: назначенная движком пауза повтора (код ошибки
  netifd/pppd движок разобрал сам) или разбор строк лога;
* **состояние движка** — вывод `/etc/init.d/pppoe-bridge status` как есть плюс
  строка о регистрации сервиса в procd: «сервис активен, триггер
  `config.change` на месте — «Save & Apply» перезапустит движок» / «триггера
  нет» / «сервиса в procd нет». Это прямая проверка дефекта 1 живой приёмки
  15.10.2026 (правка конфига в LuCI не перезапускала движок);
* **сессии** — имя, состояние (`up` / `down` / `пауза повтора`), публичный IP,
  MAC клиента и причина (пауза повтора словами); отсутствующее устройство
  сессии помечено отдельной строкой;
* **входящие соединения WAN→LAN** (карты S12, S15) — политика КАЖДОЙ
  привязки (режим, порты, IP клиента) и столбец «правил в firewall»: сколько
  правил движка `inb_<сессия>_<N>` реально стоит в `/etc/config/firewall`.
  Расхождение «политика `ports`, правил 0» означает, что сессия не поднята
  (правило ставится на `ifup`) или политика привязки отвергнута — причина в
  `doctor`. Правила без совпадающей привязки показываются отдельным
  предупреждением: их снимает ближайший `ifup`/`reload`. Устаревшая настройка
  `settings.inbound_mode` отмечается предупреждением;
* **релей PPPoE** — секция в `/etc/config/pppoe` с интерфейсами сервера и
  клиента, предел по MAC (ACL), состояние сервиса rp-pppoe-relay;
* **USB-гаджет** — контроллер (UDC), интерфейс `usb0` и его порт в `br-mgmt`;
* **лог** — последние строки `logread` по тегам движка (`pppd`,
  `pppoe-bridge`, `pppoe-relay`, `dnsmasq`, `netifd`, `usbgadget`).

Пустое состояние (сессий нет, журнал пуст после перезагрузки) — пояснения, а не
ошибка; недоступный rpcd или отказ ACL показываются блоком с причиной и
подсказкой про `rpcd-mod-ucode`. Разбор причины в плагине и в `doctor` обязан
совпадать — это стережёт `tests/procd-doctor-test.sh` (одни образцы лога через
оба входа).

### 2.6. Управление (`management.js`)

* `form.Map('pppoe-bridge')`, секция `settings` в двух группах: «Общие
  параметры» (`usb_mode`, `usb_serial`, `wan_device`, `lan_device`, `mtu`,
  `dhcp_lease`, `proxy_arp`, `addr_mode` — три варианта, `net30` первым и по
  умолчанию) и «Переподключение и контроль
  канала» (`redial_holdoff`, `redial_max_holdoff`, `redial_auth_holdoff`,
  `lcp_echo_interval`, `lcp_echo_failure` — docs/ru/pppoe-engine.md §4.1 требует
  настраивать их вместе);
* `dhcp_lease` проверяется строго, как движок (`pb_load_settings`: цифры и
  суффикс `s/m/h/d/w`), поэтому `infinite`, которое принимает сам dnsmasq,
  форма не пропускает — движок всё равно заменил бы его на `2m`;
* `form.Map('dhcp')`, секция `mgmt`: `start`/`limit` пула управляющего сегмента
  и **только показ** адреса устройства (`10.67.0.1` из `network.mgmt.ipaddr` —
  он продублирован опцией 3 выдачи DHCP и из формы не меняется);
* панель «Сброс к заводским настройкам»: подтверждение → `fs.exec('/sbin/firstboot', ['-y'])`
  → `fs.exec('/sbin/reboot')` → ожидание возврата устройства по `10.67.0.1`.
  Команды совпадают с ACL пакета посимвольно (rpcd сверяет строку вызова
  вместе с аргументами).

## 3. Как ставится пакет

В нашей сборке (build/build.sh) пакет лежит **локальным пакетом дерева
исходников**: `build.sh` копирует `luci-app-pppoe-bridge/` из репозитория в
`$SRC/package/luci-app-pppoe-bridge/` (сканер сборки обходит `package/`,
раскрывая симлинки, — отдельный фид не нужен), а `build/config.seed` включает
`CONFIG_PACKAGE_luci-app-pppoe-bridge=y`. Дальше `make` собирает его как
обычный пакет фида LuCI и кладёт файлы в образ (в образе JS минифицируется).

Требование к Makefile, которое легко пропустить: **строка `# call BuildPackage`**
(в файле есть, с пояснением) — `include/scan.mk` грепает именно текст
Makefile'ов, и без неё пакет не попадает в `.config` (`make defconfig` молча
выбрасывает `CONFIG_PACKAGE_luci-app-pppoe-bridge=y`).

`luci.mk` собирает из каталогов `po/` ещё и пакеты переводов (см. §7):
`po/ru/pppoe-bridge.po` → `luci-i18n-pppoe-bridge-ru`, `po/zh_Hans/…` →
`luci-i18n-pppoe-bridge-zh-cn` (язык `zh_Hans` идёт под алиасом `zh-cn` —
`LUCI_LC_ALIAS.zh_Hans` в luci.mk), а `config.seed` включает их в образ вместе
с переводами базового интерфейса `luci-i18n-base-ru` / `luci-i18n-base-zh-cn`.

Проверено на дереве сборки (14.10.2026):

```
make package/luci-app-pppoe-bridge/compile
  → bin/packages/aarch64_generic/base/luci-app-pppoe-bridge-1.0.0-r1.apk
    arch noarch, depends: luci-base rpcd-mod-ucode ucode-mod-uci ucode-mod-fs
```

Установка в работающую систему (если понадобится отдельно): скопировать .apk в
устройство и `apk add --allow-untrusted luci-app-pppoe-bridge-1.0.0-r1.apk`
(OpenWrt 25.12 — менеджер пакетов apk). Пакет содержит только текстовые файлы,
перезагрузка не нужна: `postinst` из `luci.mk` чистит кеш модулей LuCI и делает
`/etc/init.d/rpcd reload`, после чего rpcd подхватывает
`/usr/share/rpcd/ucode/pppoe-bridge.uc`. Важно: rpcd игнорирует скрипты,
доступные на запись всем, — файл плагина должен остаться `0644`.

Отдельное устройство без движка S2 (пакет на сторонней OpenWrt): вкладки будут
работать, но конфигурации `/etc/config/pppoe-bridge` там нет — форма её читает
как пустую («секции settings нет»); чтобы завести схему, скопируйте
`/etc/config/pppoe-bridge` из нашего образа (файл лежит в overlay S2).

## 4. rpcd-плагин статуса и ACL

`/usr/share/rpcd/ucode/pppoe-bridge.uc` отдаёт два метода ubus:

```
ubus call pppoe-bridge status
{
  "ok": true, "error": null, "ubus_error": null,
  "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases",
  "settings": { "wan_device": "eth0", "lan_device": "br-lan", "mtu": "1492",
                "dhcp_lease": "2m", "addr_mode": "net30", "proxy_arp": "0" },
  "sessions": [ { "name": "wan1", "section": "wan1", "name_valid": true,
                  "username": "login@isp",
                  "enabled": true, "addr_mode": "net30",
                  "up": true, "netifd_up": true, "device_present": true,
                  "ip": "198.51.100.5", "gateway": "198.51.100.6",
                  "network": "198.51.100.4", "device": "pppoe-wan1",
                  "table": "101", "uptime": 3725,
                  "mac": "02:00:00:00:00:05",
                  "lease": { "ip": "198.51.100.5", "expires_in": 95, "hostname": null },
                  "addr": null,
                  "redial": { "reason": "auth", "delay": 600, "fails": 2,
                              "seconds_left": 574 } } ],
  "relay": { "conf": true, "enabled": false, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 1,
             "service_text": "inactive" }
}
```

Поле `relay` (карта S11) отдаёт та же функция `relay_info()`, что и
`pppoe-bridge.diagnostics`; вкладка «Проброс PPPoE» показывает по нему строку
текущего состояния: `enabled` — значение `relay.enabled` из конфига (нет
опции — `false`, как у движка), `macs` — число записей `list mac` (`0` — ACL не
ставится, разрешены все клиенты LAN), `service_rc`/`service_text` — ответ
`/etc/init.d/pppoe-relay status`.

Сессия с именем, которое не проходит `pb_valid_name` (например, `option name`
с «../» — имя уходит в имя state-файла), остаётся в ответе с
`name_valid:false`, но состояние и пауза повтора для неё не читаются; вкладка
статуса помечает такую сессию словами (движок её пропускает).

Второй метод — диагностика отказов (карта S8, вкладка «Диагностика»):

```
ubus call pppoe-bridge diagnostics
{
  "ok": true, "error": null, "ts": 1792170000, "ubus_error": null,
  "engine": { "available": true, "status_rc": 0,
              "status_text": "wan_device: eth0 …  релей PPPoE (S6): включён …",
              "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases" },
  "procd": { "available": true, "registered": true, "trigger": true },
  "sessions": [ { "name": "wan2", "state": "paused", "up": false, "ip": null,
                  "mac": "02:00:00:00:00:06",
                  "redial": { "reason": "auth", "delay": 600, "fails": 2, "seconds_left": 574 } } ],
  "cause": { "token": "auth", "source": "pause" },
  "log": { "lines": [ "Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed" ],
           "error": false, "limit": 20,
           "tags": [ "pppd", "pppoe-bridge", "pppoe-relay", "dnsmasq", "netifd", "usbgadget" ] },
  "relay": { "conf": true, "enabled": true, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 0, "service_text": "running" },
  "inbound": {
    "legacy": null,
    "bindings": [ { "mac": "02:00:00:00:00:05", "session": "wan1",
                    "mode": "ports", "ports": [ "5900" ],
                    "ip": "198.51.100.5", "rules": 1 } ],
    "rules": [ { "section": "inb_1_1", "name": "inbound-wan1-1",
                 "ip": "198.51.100.5", "port": "5900", "proto": null,
                 "target": "ACCEPT" } ],
    "unbound": []
  },
  "gadget": { "udc": "ff580000.usb", "netdev": true, "bridge_port": true }
}
```

Поле `inbound` (карты S12, S15) — политика входящих **по привязкам** и
фактические правила движка: `bindings[]` — секции `config binding` с
`mode`/`ports` (нет опции — `mode: null`, вкладка показывает `all`), IP сессии
(`ip`) и числом правил, совпавших по `dest_ip` (`rules`); `rules[]` — правила
`inb_<сессия>_<N>` из `/etc/config/firewall`; `unbound[]` — правила, для которых
нет привязки с таким IP (их снимает ближайший `ifup`/`reload`); `legacy` —
оставшаяся устаревшая настройка `settings.inbound_mode` (`null`, если её нет).
Вкладка «Диагностика» рисует по этому полю раздел «Входящие соединения
(WAN→LAN)».

Поля-токены (`cause.token`: `auth|timeout|peer|decline|dnsmasq|relay|device|none`,
`sessions[].state`: `up|down|paused`, `cause.source`: `pause|log|none`) плагин
намеренно не переводит — подписи делает вкладка через `_()`, иначе строки не
попадали бы в pot/po (карта S7). Разбор причины здесь повторяет
`pb_diag_token` из `common.sh` (`doctor` по SSH) — совпадение стережёт
`tests/procd-doctor-test.sh`.

ACL читает оба метода (`"pppoe-bridge": [ "status", "diagnostics" ]` в
`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`): без строки
`diagnostics` вкладка получала бы «Access denied» от rpcd.

Источники данных (только чтение):

| Что | Откуда |
|---|---|
| состав сессий/привязок, `settings` | `/etc/config/pppoe-bridge` через нативный модуль `uci` (`cursor()`) |
| публичный IP, шлюз клиента, устройство, таблица, MAC привязки | состояние движка `/tmp/pppoe-bridge/session.<имя>` (`PB_ST_*`, движок снимает адрес с ppp — у netifd его не спросить) |
| назначенная пауза повтора | `/tmp/pppoe-bridge/redial.<имя>` |
| выданный клиенту лиз | `/tmp/dhcp.clients.leases` (инстанс dnsmasq `clients`) |
| `up`/uptime | `ubus call network.interface dump` (netifd) |
| наличие устройства сессии | `/sys/class/net/pppoe-<имя>` |

ubus вызывается **внешней командой** (`fs.popen`), а не одноимённым ucode-модулем:
плагин остаётся синхронным, не тянет uloop, а логика проверяется на хосте
подставным `ubus` (`PB_UBUS_CMD`). Недоступный или отвечающий мусором ubus не
роняет ответ: поле `ubus_error` заполняется, остальные данные (включая IP из
состояния движка) остаются.

Переменные `PB_STATE_DIR`, `PB_DNSMASQ_LEASES`, `PB_IFACE_DIR`, `PB_UBUS_CMD`
переопределяют пути и команду — только для хостовых тестов, в образе не заданы.

ACL (`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`):

* `read`: ubus `pppoe-bridge.status`; uci `pppoe-bridge`, `dhcp`, `network`
  (карты читают эти конфиги);
* `write`: uci `pppoe-bridge`, `dhcp`; `file` — ровно `/sbin/firstboot -y` и
  `/sbin/reboot` (кнопка сброса) плюс ubus `file exec`.

Доступ к пунктам меню и вкладкам gated по ACL-группе `luci-app-pppoe-bridge`
(поле `depends.acl` в menu.d).

## 5. Хостовые проверки

```
tests/luci-app-test.sh                # T1–T9, без железа и браузера
tests/procd-doctor-test.sh            # P1–P4/D1–D2/A1 (карта S8): procd-триггер, doctor, proxy_arp
tests/i18n-image-check.sh <образ>     # переводы в собранном образе (карта S7)
```

Что проверяется (полный список — в шапке скрипта):

* **T1** синтаксис JSON (menu.d, acl.d) и JS (node --check по каждому файлу
  вкладки, обёрнутому в тело функции — так их грузит LuCI);
* **T2** вкладки исполняются на заглушках каркаса LuCI, загрузка модулей — как в
  `luci.js` (require-директивы + верхнеуровневый `return`), а глобальный `E`
  повторяет `L.dom.create` (Promise в дереве — исключение, как в браузере):
  проверяются объявления секций/опций, проверки значений (имя сессии, MAC, лимит
  4 сессий, привязка только к живой сессии), пустой конфиг и панель сброса
  (без подтверждения команд нет; отказы firstboot/rpcd/reboot не выглядят как
  успешный сброс — браузер не отправляется на 10.67.0.1)
  (`tests/luci-views/views-test.js`, 300 проверок; там же вкладка
  «Диагностика»: полный ответ rpcd, пустое состояние, ошибка rpcd и отказ ACL;
  вкладка «Проброс PPPoE» карты S11: форма, дефолт «выключено», проверка и
  нормализация MAC, запись `list mac`, строка состояния из `status.relay`, и
  отсутствие блока входящих (S15 перенесла его к привязкам); вкладка
  «Привязки»: политика входящих у привязки (три режима, умолчание `all`,
  видимость списка портов по `depends`, проверки порта/диапазона) и
  **фикс К1 ревью S15** — на конфиге с устаревшей `settings.inbound_mode`
  (`none` и `ports`+список) форма показывает действующий режим и порты, а
  эмуляция полного `parse()` по `form.js` не пишет в привязку ни `all`, ни
  что-либо ещё);
* **T3** сохранение формы: значения из формы проводятся через `validate()`/
  `write()` и попадают в UCI-модель (эмуляция `CBIAbstractValue.parse` из
  `form.js`), полученный UCI-файл читает **настоящий движок S2**
  (`pb_sessions`/`pb_bindings`/`pb_session_addr_mode` из `common.sh`): выключенная
  сессия и её привязка отбрасываются, `addr_mode` сессии переопределяет
  устройство, `inbound_mode`/`inbound_port` доходят до `pb_inbound_*`
  (карта S12) и опечатка режима отвергается;
* **T4** диапазоны и умолчания формы сверяются с константами движка
  (`common.sh`: `pb_uint_setting …`, `PB_DEF_*`, 576..1500 для MTU); для релея
  (S11) — умолчание «выключено» (`PB_DEF_RELAY_ENABLED=0`) и поля формы
  (`Flag relay.enabled`, `DynamicList relay.mac`, `macaddr`,
  `PB.relayMacError`, свой `write()` со списком в uci) против того, что
  объявляет вкладка, плюс отсутствие своих ubus-вызовов применения; для
  входящих (S12) — умолчание `all` (`PB_DEF_INBOUND_MODE`) против `o.default`
  формы, `DynamicList inbound_port`, `o.depends('inbound_mode', 'ports')` и
  список режимов `INBOUND_MODES` в `common.js`;
* **T5** rpcd-плагин исполняется настоящим **ucode** (хостовая сборка из дерева
  образа) с подставным модулем `uci` (`tests/ucode/lib/uci.uc`), файлами
  состояния/лизов, подставным `ubus` и деревом `/sys/class/net`: пустой конфиг →
  `ok:true, sessions:[]`; пример заполнения → IP/шлюз/MAC/лиз/uptime/пауза;
  мусор от ubus и отсутствие ubus → `ubus_error` без потери ответа;
  `session.addr_mode` переопределяет `settings.addr_mode`; лиз с нечисловым
  сроком отбрасывается (`int()` в ucode даёт NaN, а не null); имя сессии из UCI
  не уходит в путь state-файлов (`session.<имя>` и `redial.<имя>`:
  `name_valid:false`, чужой файл не читается ни как состояние, ни как пауза
  повтора);
* **T6** связка «ответ плагина → вкладка статуса»: JS-вкладка рисует JSON,
  полученный от настоящего плагина (схема данных проверяется целиком);
* **T7** состав пакета: вкладки из menu.d существуют файлами, порядок вкладок
  в меню — Сессии → Привязки → Проброс → Статус → Диагностика → Управление
  (сортировка по `order`), ACL покрывает uci-конфиги и ровно те команды, что
  запускает кнопка сброса, плагин rpcd лежит в `/usr/share/rpcd/ucode` и не
  world-writable;
* **T8** пакет добавлен в сборку (`build/build.sh`, `build/config.seed`):
  включены языки LuCI (`CONFIG_LUCI_LANG_ru`, `CONFIG_LUCI_LANG_zh_Hans`), а
  `build.sh` после `make defconfig` сверяет четыре пакета перевода
  (`luci-i18n-pppoe-bridge-ru`/`-zh-cn`, `luci-i18n-base-ru`/`-zh-cn`) —
  `defconfig` молча теряет прямые символы HIDDEN-пакетов;
* **T9** локализация (`tests/i18n-check.py` + `msgfmt` + `po2lmo` + сканер LuCI):
  ни одной пользовательской строки вне `_()` (токенизатор в
  `tests/luci-views/views-test.js`, технические литералы — из списка `RAW_OK`),
  набор msgid из исходников совпадает с `po/templates/pppoe-bridge.pot` (ни
  строки мимо шаблона, ни устаревших записей), `po/ru` и `po/zh_Hans` покрывают
  100% msgid без fuzzy, плейсхолдеры `%s`/`%d` не потеряны, `.lmo` собирается
  штатным `po2lmo` и содержит перевод, а перегенерация шаблона сканером даёт
  тот же файл.

Отдельно — карта S8 (`tests/procd-doctor-test.sh`, шапка скрипта): эмуляция
procd-окружения на моках `rc.common`/`procd.sh` (мок сверяется с исходниками
образа: имена хуков, вызов `service_triggers` при закрытии сервиса, формула
команды триггера) — регистрация сервиса `pppoe-bridge`, триггер `config.change`
с командой `/etc/init.d/pppoe-bridge reload`, отсутствие подписки на `network`
(петли нет), boot-фаза без перезагрузки сети, прогон команды триггера
(«Save & Apply» применяет правку конфигурации), мутант без `service_triggers`
(сторож краснеет), команды `stop`/`apply`/`status`, сценарии `doctor`
(нет сессий / auth-fail / timeout), совпадение разбора причины в `doctor` и в
rpcd-плагине на одних образцах лога и умолчание `proxy_arp=0` (движок, форма,
плагин, пример) с проверкой, что при `0` sysctl не пишется, а при `1` — пишется.

Отдельная проверка образа (нужен собранный sysupgrade, `tests/i18n-image-check.sh`):
из rootfs выгружаются `.lmo` каталога `/usr/lib/lua/luci/i18n`, собирается
хостовый модуль `luci.core` (тот же `lib/luci.c` + `lib/lmo.c`, что ставит
`luci.mk` в устройство) и **строки вкладок переводятся кодом самого LuCI**:
`ru` → русский, `zh-cn` → китайский; контроль — язык без каталога (`de`)
оставляет строку английской (`translate()` → null, а UI подставляет msgid:
ucode `dispatcher.uc`, `_: (...args) => translate(...args) ?? args[0]`). Этим
закрывается пункт приёмки «выбор языка RU/ZH переводит и плагин, и базовый
интерфейс» в той части, которую можно проверить без браузера и железа.

Зависимости прогона: `node` (Debian: `apt-get install nodejs`) и хостовая
сборка ucode (`make package/utils/ucode/host/compile` в дереве образа — скрипт
делает это сам; выключается `LUCI_TEST_NO_UCODE_BUILD=1`). Без них проверки
T2/T5/T6 помечаются SKIP, а не «зелёными».

Прогон 14.10.2026 (S3 + фиксы ревью t_8917cdb5 и t_b35e9d8d): **83 проверки, 0
провалов, 0 SKIP** в `luci-app-test.sh` плюс **163 проверки, 0 провалов** во
вкладках (`tests/luci-views`).

Прогон 16.10.2026 (карта S7 — локализация): **119 проверок, 0 провалов, 0 SKIP** в
`luci-app-test.sh` (из них T9/i18n — 13 проверок, вкладки — **165 проверок, 0
провалов**); в образе `luci-i18n-pppoe-bridge-ru`/`-zh-cn` (1.0.0-r1) и
`luci-i18n-base-ru`/`-zh-cn`, sha256 образа
`7ad0e8bbc59cc6ffe4153999d0753058913c417e6395314886287b32f815aa19` (шаг 2б/5
`build/verify_image.sh` — 121 проверка, 0 провалов; `tests/validate_image.sh` —
180/0; негативный контроль `validate_image-negative.sh` — 17/0, четыре мутанта,
включая образ без `pppoe-bridge.ru.lmo`; `tests/i18n-image-check.sh` — 13/0
(перевод строк вкладок кодом LuCI из каталогов самого образа: ru 15/15, zh-cn
15/15, контроль — язык без каталога остаётся английским).

## 6. Локализация (EN / RU / ZH)

Правило LuCI: **исходный текст в коде — английский**, он же `msgid`; переводы
лежат отдельными файлами и подставляются каталогом переводов. Русский текст,
который был в вкладках до карты S7, целиком переехал в `po/ru` — при выборе
русского языка админ видит те же формулировки, что и раньше.

| Что | Где | Кто собирает |
|---|---|---|
| шаблон перевода (msgid) | `po/templates/pppoe-bridge.pot` | `build/i18n-pot.sh` → `build/i18n-scan.pl` фида LuCI (xgettext + msguniq) |
| перевод RU | `po/ru/pppoe-bridge.po` | `luci.mk` → пакет `luci-i18n-pppoe-bridge-ru`, файл `/usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo` |
| перевод ZH (упрощённый) | `po/zh_Hans/pppoe-bridge.po` | `luci.mk` → `luci-i18n-pppoe-bridge-zh-cn`, файл `pppoe-bridge.zh-cn.lmo` |
| базовый интерфейс LuCI | пакеты фида `luci-i18n-base-ru`, `luci-i18n-base-zh-cn` | `build/config.seed` включает их в образ (`base.ru.lmo`, `base.zh-cn.lmo`) |

Что попадает в шаблон: строки вкладок внутри `_('…')`, заголовки `menu.d`
(пункты меню переводятся из того же пакета) и описание ACL из `acl.d`.

Как это работает в LuCI: язык запроса определяет загрузчик
(`determine_request_language` по `/etc/config/luci`, иначе `HTTP_ACCEPT_LANGUAGE`),
а каталог переводов (ucode `dispatcher.uc`) подгружает **все** `*.<язык>.lmo` из
`/usr/lib/lua/luci/i18n`. Поэтому одного пакета перевода достаточно и
регистрировать ничего в вкладках не нужно. Список языков в веб-интерфейсе
строится из секции `languages` файла `/etc/config/luci`: её наполняют
`uci-defaults` из пакетов переводов (`etc/uci-defaults/luci-i18n-<имя>-<язык>`) —
без них язык не появится в выпадающем списке.

Правила для строк в коде (стерегутся прогоном, §5):

* любые пользовательские строки — только через `_('…')`; конкатенации вида
  `'часть ' + 'продолжение'` не используются: строка пишется одним литералом,
  подстановки — `.format()` (`%s`, `%d`), иначе часть фразы уходит в отдельный
  `msgid` и перевод разъезжается;
* многословные литералы вне `_()` допустимы только технические (загрузочные
  директивы LuCI, CSS-классы) и только из явного списка `RAW_OK` в
  `tests/luci-views/views-test.js`;
* rpcd-плагин текста для интерфейса не отдаёт: `_()` в rpcd-контексте
  недоступен (каталог переводов живёт в веб-загрузчике LuCI), поэтому
  `pppoe-bridge.uc` возвращает данные и коды (`redial.reason`:
  `auth|fail|stop|up`, `name_valid`, `enabled`), а подписи строит вкладка.
  Единственная строка в плагине — диагностическое поле `ubus_error`
  (для `ubus call pppoe-bridge status` и syslog, в UI не выводится).

### Как добавить язык

1. Скопировать шаблон в каталог языка:
   `mkdir -p po/<lang> && cp po/templates/pppoe-bridge.pot po/<lang>/pppoe-bridge.po`.
   Каталог — код языка из `LUCI_LANGUAGES` в luci.mk (`ru`, `de`, `zh_Hans`, …),
   имя файла — имя пакета без `luci-app-` (`pppoe-bridge`): из этой пары luci.mk
   строит и имя пакета, и имя `.lmo`.
2. Заполнить `msgstr` для **всех** msgid, сохранив плейсхолдеры `%s`/`%d`
   (иначе `tests/i18n-check.py` и `msgfmt --check` покраснеют).
3. Включить перевод в образ: `CONFIG_PACKAGE_luci-i18n-pppoe-bridge-<alias>=y`
   в `build/config.seed` (алиас — `LUCI_LC_ALIAS.<lang>`, для `zh_Hans` это
   `zh-cn`), символ в список сверки в `build/build.sh` (после `make defconfig`
   он падает, если символа нет в `.config`), файлы `<basename>.<alias>.lmo` и
   `etc/uci-defaults/luci-i18n-pppoe-bridge-<alias>` — в списки
   `build/verify_image.sh` (шаг 2б) и `tests/validate_image.sh` (шаг 2б).
4. Прогнать `tests/luci-app-test.sh`: T9 проверяет покрытие 100% для каждого
   языка, `msgfmt --check`, сборку `.lmo` штатным `po2lmo` и актуальность шаблона.

Переводы базового интерфейса — отдельные пакеты фида (`luci-i18n-base-<alias>`):
без них выбор RU/ZH переведёт плагин, но не сам LuCI, поэтому в образе есть оба
вида (см. таблицу выше).

## 7. Границы и что осталось на живой приёмке

* Браузерной приёмки в этой карте нет (на хосте сборки нет ни устройства, ни
  стенда LuCI): каркас LuCI подменён заглушками, а JS проверен `node`. Клик-путь
  «Сохранить и применить» на живом устройстве — в QA/S5.
* Сессия, созданная кнопкой «Добавить», попадает в конфиг сразу (`handleAdd` →
  `map.save`), а логин/пароль обязательны при сохранении формы — то есть
  «полузаполненная» секция в конфиге возможна (движок её увидит и попытается
  набрать номер; повтор защищён паузами `redial_*`). Пока такая секция есть,
  LuCI не даст сохранить форму, пока в неё не вписаны логин и пароль.
* Переименования сессии в UI нет намеренно: имя — это имя секции UCI, от него
  зависят `binding.session` и имя устройства `pppoe-<имя>`; переименование
  делается руками в `/etc/config/pppoe-bridge` + `reload` движка.
* Смена `wan_device`/`lan_device`/`mtu` и `usb_mode` из формы не перезагружает
  устройство: параметры применяются движком на `reload` (кнопка «Сохранить и
  применить»), а `usb_mode` — при следующей перезагрузке (карта S1).
* Форма не правит `/etc/config/network` (кроме показа адреса mgmt): адреса
  клиентских шлюзов, правила маршрутизации и MSS-clamp — целиком движок S2.
* Проверка живых клиентов (Windows/Linux/роутер) в `net24` и `strict32`, живой
  BRAS, реальный сброс кнопкой — на железе (QA/S5, docs/ru/pppoe-engine.md §9).
* Вкладка «Проброс PPPoE» (карта S11): на хосте проверены форма (что именно
  пишется в uci), разбор сохранённого конфига движком (`pb_relay_load`,
  `pb_relay_macs`), ответ `status` с полем `relay` и три языка. Живой клик
  «Сохранить и применить» с подъёмом и гашением сервиса `pppoe-relay` — на
  устройстве (QA): сам путь применения — штатный procd-триггер `config.change`
  (карта S8) и `pb_relay_apply` (карты S6/S9), отдельных вызовов у вкладки нет.
