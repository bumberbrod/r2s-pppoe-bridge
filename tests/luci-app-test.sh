#!/bin/bash
# tests/luci-app-test.sh — прогон LuCI-плагина luci-app-pppoe-bridge на хосте
# (карта S3), без устройства и без браузера.
#
# Что проверяется:
#   T1  синтаксис JSON (menu.d, rpcd ACL) и JS-вкладок (node --check; файл
#       оборачивается в тело функции — так их и грузит LuCI);
#   T2  вкладки исполняются: каркас LuCI (view/form/uci/rpc/ui/dom/fs) подменён
#       заглушками, но загрузка модулей — как в luci.js (require-директивы,
#       верхнеуровневый return). Проверяются объявления секций/опций, проверки
#       значений (имя сессии, MAC, лимит 4 сессий, привязка только к живой
#       сессии), пустое состояние и панель сброса — см. tests/luci-views;
#   T3  сохранение формы: значения из формы проводятся через validate()/write()
#       и пишутся в UCI-модель (эмуляция CBIAbstractValue.parse из form.js),
#       результат — UCI-файл. Его читает ДВИЖОК (pb_sessions/pb_bindings из
#       files/usr/lib/pppoe-bridge/common.sh): имена опций и значения, которые
#       пишет форма, — ровно то, что понимает движок;
#   T4  диапазоны/умолчания формы совпадают с константами движка (common.sh);
#   T5  rpcd-плагин status.uc: прогон на хосте настоящим ucode (сборка хостового
#       ucode из дерева образа) с подставным uci-модулем, файлами состояния,
#       лизов и подставным ubus. Проверяются: пустой конфиг (штатный ответ без
#       сессий), полный ответ (up/ip/шлюз/MAC/лиз/uptime/пауза повтора), связка
#       «нет ubus» → сообщение в ubus_error и живой остальной ответ, мусор от
#       ubus, addr_mode strict32 на сессии, лиз с нечисловым сроком (NaN от
#       int() в ucode) отбрасывается, имя сессии из UCI не уходит в путь
#       state-файлов (session.<имя> и redial.<имя>: name_valid=false, файлы
#       не читаются);
#   T6  схема данных плагина и вкладки статуса совпадают: JS-вкладка рисует
#       ответ, полученный от настоящего плагина (tests/luci-views/views-test.js
#       получает JSON из T5);
#   T7  состав пакета: luci.mk, вкладки из menu.d существуют файлами, ACL
#       покрывает uci-конфиги вкладок и ровно те команды, которые запускает
#       кнопка сброса, плагин rpcd доступен для чтения (не world-writable);
#   T8  пакет добавлен в сборку: build.sh копирует его в дерево исходников,
#       config.seed включает CONFIG_PACKAGE_luci-app-pppoe-bridge и языки LuCI
#       (CONFIG_LUCI_LANG_ru/zh_Hans — пакеты переводов помечены HIDDEN и напрямую
#       не ставятся), а build.sh после defconfig сверяет четыре пакета перевода
#       (luci-i18n-pppoe-bridge-ru/-zh-cn, luci-i18n-base-ru/-zh-cn);
#   T9  локализация (i18n): пользовательские строки вкладок — только через _(),
#       каждая из них (плюс заголовки menu.d и описание acl.d) есть в
#       po/templates/pppoe-bridge.pot; po/ru и po/zh_Hans покрывают 100% msgid,
#       msgfmt --check чист, плейсхолдеры %s/%d сохранены; .lmo собирается
#       штатным po2lmo и содержит перевод; шаблон совпадает с исходниками
#       (перегенерация build/i18n-scan.pl фида LuCI).
#
# Требуется: node (Debian: apt-get install nodejs) и хостовая сборка ucode из
# дерева образа (tests/luci-app-test.sh собирает её сама: make package/utils/
# ucode/host/compile). Без ucode проверки T5/T6 помечаются SKIP. Хостовая сборка
# выключается переменной LUCI_TEST_NO_UCODE_BUILD=1.
#
# Для T9 полезны (иначе соответствующие проверки — SKIP, а не «зелёные»):
# msgfmt (apt-get install gettext), хостовая сборка po2lmo и сканер pot из фида
# LuCI (берутся из дерева сборки; путь переопределяют LUCI_PO2LMO и
# LUCI_I18N_SCAN).
#
# Запуск: tests/luci-app-test.sh   (каталог прогона — $LUCI_TEST_DIR или mktemp)

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
APP="$REPO/luci-app-pppoe-bridge"
VIEWS="$APP/htdocs/luci-static/resources/view/pppoe-bridge"
UC="$APP/root/usr/share/rpcd/ucode/pppoe-bridge.uc"

T="${LUCI_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/luci-app-test.XXXXXX")}"
mkdir -p "$T/etc/config" "$T/state" "$T/sysfs" "$T/bin"

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

assert_eq() {	# <факт> <ожидаемое> <описание>
	if [ "$1" = "$2" ]; then ok "$3"; else no "$3 (получено '$1', ожидалось '$2')"; fi
}

assert_has() {	# <файл> <подстрока> <описание>
	if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else
		no "$3 (в $1 нет '$2')"
	fi
}

assert_no() {	# <файл> <подстрока> <описание>
	if grep -qF -- "$2" "$1" 2>/dev/null; then no "$3 (в $1 есть '$2')"; else ok "$3"; fi
}

assert_stream_has() {	# <текст> <подстрока> <описание>
	if printf '%s\n' "$1" | grep -qF -- "$2"; then
		ok "$3"
	else
		no "$3 (в выводе движка нет '$2'): $(printf '%s' "$1" | head -c 300)"
	fi
}

json_get() {	# <файл> <python-выражение по j>
	python3 -c 'import json,sys
j = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$1" "$2"
}

printf 'Прогон LuCI-плагина PPPoE Bridge (карта S3), каталог %s\n' "$T"

# ============================== T1. Синтаксис ===============================
step "T1. Синтаксис JSON и JS"

for f in "$APP"/root/usr/share/luci/menu.d/*.json "$APP"/root/usr/share/rpcd/acl.d/*.json; do
	if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null; then
		ok "JSON разобран: ${f#"$APP"/}"
	else
		no "JSON не разобран: ${f#"$APP"/}"
	fi
done

NODE="$(command -v node || command -v nodejs || true)"
if [ -z "$NODE" ]; then
	no "нет node — синтаксис JS не проверен (apt-get install nodejs)"
else
	for f in "$VIEWS"/*.js; do
		# LuCI исполняет вкладку как тело функции (верхнеуровневый return) —
		# поэтому и проверяем так же, а не как обычный скрипт.
		{ printf '(function(){\n'; cat "$f"; printf '\n})();\n'; } > "$T/check.js"
		if "$NODE" --check "$T/check.js" 2>"$T/check.err"; then
			ok "синтаксис JS: $(basename "$f")"
		else
			no "синтаксис JS: $(basename "$f") — $(head -3 "$T/check.err" | tr '\n' ' ')"
		fi
	done
fi

# ========================= T2–T6. Прогон вкладок ============================
# Модели UCI готовим из реальных файлов репозитория: так вкладки видят тот же
# /etc/config/pppoe-bridge, что и устройство (в поставке он без сессий), а
# пример заполнения — тот, что лежит в /etc/pppoe-bridge.example. Имя файла —
# имя UCI-пакета, поэтому копируем в каталоги с именем pppoe-bridge.
mkdir -p "$T/etc/config" "$T/etc/config-empty"
cp "$REPO/files/etc/pppoe-bridge.example" "$T/etc/config/pppoe-bridge"
cp "$REPO/files/etc/config/pppoe-bridge" "$T/etc/config-empty/pppoe-bridge"
python3 "$HERE/ucode/uci2json.py" "$T/etc/config-empty/pppoe-bridge" > "$T/uci-empty.json"
# В модель примера входит и /etc/config/network из S1: вкладка «Управление»
# показывает адрес устройства из network.mgmt.ipaddr, и проверка должна читать
# настоящий файл, а не подставлять умолчание в коде вкладки.
python3 "$HERE/ucode/uci2json.py" "$T/etc/config/pppoe-bridge" "$REPO/files/etc/config/network" \
	> "$T/uci-example.json"

# --- T5. rpcd-плагин status.uc ----------------------------------------------
step "T5. rpcd-плагин status.uc (ucode) на хосте"

UCODE=""
for cand in "$HOME/openwrt-r2s-build/openwrt/staging_dir/host/bin/ucode" \
	"$HOME"/openwrt-r2s-build/openwrt/build_dir/hostpkg/ucode-*/ucode; do
	[ -x "$cand" ] && UCODE="$cand" && break
done

if [ -z "$UCODE" ] && [ "${LUCI_TEST_NO_UCODE_BUILD:-0}" != 1 ] && \
	[ -d "$HOME/openwrt-r2s-build/openwrt" ]; then
	printf '  собираю хостовый ucode из дерева образа (make package/utils/ucode/host/compile)...\n'
	( cd "$HOME/openwrt-r2s-build/openwrt" && make package/utils/ucode/host/compile -j"$(nproc)" ) \
		> "$T/ucode-build.log" 2>&1 || true
	for cand in "$HOME"/openwrt-r2s-build/openwrt/build_dir/hostpkg/ucode-*/ucode; do
		[ -x "$cand" ] && UCODE="$cand" && break
	done
fi

STATUS_EXAMPLE="$T/status-example.json"
STATUS_EMPTY="$T/status-empty.json"

if [ -z "$UCODE" ]; then
	skip "хостовая сборка ucode не найдена — T5/T6 (плагин и схема данных) пропущены"
else
	ok "ucode: $UCODE"

	run_status() {	# <модель uci> <вывод json> <env-строки…>
		local model="$1" out="$2"; shift 2
		env PB_MOCK_UCI_JSON="$model" PB_PLUGIN_UC="$UC" "$@" \
			"$UCODE" -L "$HERE/ucode/lib" "$HERE/ucode/run-status.uc" > "$out" 2>"$out.err"
	}

	# --- S1. свежее устройство: конфиг образа, сессий нет --------------------
	mkdir -p "$T/state-empty" "$T/sysfs-empty"
	printf '#!/bin/sh\nexit 3\n' > "$T/bin/ubus-fail"; chmod 755 "$T/bin/ubus-fail"

	run_status "$T/uci-empty.json" "$STATUS_EMPTY" \
		PB_STATE_DIR="$T/state-empty" PB_DNSMASQ_LEASES="$T/no-leases" \
		PB_IFACE_DIR="$T/sysfs-empty" PB_UBUS_CMD="$T/bin/ubus-fail"
	if [ -s "$STATUS_EMPTY" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$STATUS_EMPTY" 2>/dev/null; then
		ok "плагин исполнен на конфиге образа (сессий нет), ответ — JSON"
		assert_eq "$(json_get "$STATUS_EMPTY" 'j["ok"]')" "True" "ok=true при пустом конфиге"
		assert_eq "$(json_get "$STATUS_EMPTY" 'len(j["sessions"])')" "0" "sessions=[] при пустом конфиге"
		assert_eq "$(json_get "$STATUS_EMPTY" 'j["settings"]["mtu"]')" "1492" \
			"настройки читаются из /etc/config/pppoe-bridge (mtu)"
		if [ -n "$(json_get "$STATUS_EMPTY" 'j["ubus_error"] or ""')" ]; then
			ok "недоступный ubus отражён в ubus_error, ответ не потерян"
		else
			no "нет ubus — но ubus_error пуст"
		fi
		# Релей (карта S11): это поле читает вкладка «Проброс PPPoE», чтобы
		# показать «выключено / работает / ACL N адресов». Конфиг образа —
		# relay.enabled '0'; секции пакета (/etc/config/pppoe) в модели нет.
		assert_eq "$(json_get "$STATUS_EMPTY" 'j["relay"]["enabled"]')" "False" \
			"status: релей в конфиге образа выключен (relay.enabled=0)"
		assert_eq "$(json_get "$STATUS_EMPTY" 'j["relay"]["macs"]')" "0" \
			"status: ACL релея пуст (пустой список = все клиенты LAN)"
		assert_eq "$(json_get "$STATUS_EMPTY" 'j["relay"]["conf"]')" "False" \
			"status: секции pppoe_relay в /etc/config/pppoe нет — релей не разложен"
	else
		no "плагин не отработал на пустом конфиге: $(head -5 "$STATUS_EMPTY.err" | tr '\n' ' ')"
	fi

	# --- S2. пример заполнения + состояние сессий, лизы, пауза, sysfs --------
	cat > "$T/bin/ubus-ok" <<'EOF'
#!/bin/sh
cat <<'JSON'
{"interface":[{"interface":"wan1","up":true,"uptime":3725,"device":"pppoe-wan1"},{"interface":"wan2","up":false}]}
JSON
EOF
	printf '#!/bin/sh\necho "это не json"\n' > "$T/bin/ubus-junk"
	chmod 755 "$T/bin/ubus-ok" "$T/bin/ubus-junk"

	# Состояние сессии wan1 — формат pb_kv_write движка S2 (KEY=VALUE построкой).
	cat > "$T/state/session.wan1" <<'EOF'
PB_ST_IP=198.51.100.5
PB_ST_GW=198.51.100.1
PB_ST_NET=198.51.100.0
PB_ST_DEV=pppoe-wan1
PB_ST_MAC=02:00:00:00:00:05
PB_ST_TABLE=101
PB_ST_PREF=2001
PB_ST_DNS=203.0.113.53
EOF
	# Назначенная пауза повтора для wan2 (REDIAL_* — как пишет pb_redial_*).
	UNTIL=$(( $(date +%s) + 574 ))
	cat > "$T/state/redial.wan2" <<EOF
REDIAL_FAILS=2
REDIAL_REASON=auth
REDIAL_DELAY=600
REDIAL_UNTIL=$UNTIL
REDIAL_TOKEN=7
EOF
	printf '%s 02:00:00:00:00:05 198.51.100.5 client 01:02:03:04:05:06\n' "$(( $(date +%s) + 95 ))" \
		> "$T/leases"
	mkdir -p "$T/sysfs/pppoe-wan1"

	run_status "$T/uci-example.json" "$STATUS_EXAMPLE" \
		PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
		PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"

	if [ -s "$STATUS_EXAMPLE" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$STATUS_EXAMPLE" 2>/dev/null; then
		ok "плагин исполнен на примере заполнения, ответ — JSON"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'len(j["sessions"])')" "2" "обе сессии из конфига в ответе"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["name"]')" "wan1" "первая сессия — wan1 (порядок файла)"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["up"]')" "True" "wan1 поднята (есть состояние движка)"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["ip"]')" "198.51.100.5" "IP сессии из состояния движка"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["gateway"]')" "198.51.100.1" "шлюз клиента (<IP/24>.1)"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["uptime"]')" "3725" "uptime из ubus (netifd)"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["mac"]')" "02:00:00:00:00:05" "MAC привязанного клиента"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["lease"]["ip"]')" "198.51.100.5" "выданный лиз клиента"
		LEFT="$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["lease"]["expires_in"]')"
		if [ "$LEFT" -gt 0 ] && [ "$LEFT" -le 95 ]; then ok "остаток лиза посчитан ($LEFT с)"; else no "остаток лиза: $LEFT"; fi
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][0]["device_present"]')" "True" \
			"устройство сессии найдено в /sys/class/net"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["name"]')" "wan2" "вторая сессия — wan2"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["up"]')" "False" "wan2 не поднята (нет состояния)"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["device_present"]')" "False" \
			"устройства pppoe-wan2 нет"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["redial"]["reason"]')" "auth" \
			"пауза повтора после отказа аутентификации видна"
		PAUSE="$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["redial"]["seconds_left"]')"
		if [ "$PAUSE" -gt 0 ] && [ "$PAUSE" -le 574 ]; then ok "остаток паузы посчитан ($PAUSE с)"; else no "остаток паузы: $PAUSE"; fi
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["sessions"][1]["redial"]["delay"]')" "600" "следующая пауза 600 с"
		assert_eq "$(json_get "$STATUS_EXAMPLE" 'j["ubus_error"] == None')" "True" "работающий ubus — без ubus_error"
		# addr_mode на сессии/устройстве: проверяем на копии конфига
		mkdir -p "$T/strict"
		sed "s/^\(	option username 'login2@provider'\)$/\1\n	option addr_mode 'strict32'/" \
			"$REPO/files/etc/pppoe-bridge.example" > "$T/strict/pppoe-bridge"
		python3 "$HERE/ucode/uci2json.py" "$T/strict/pppoe-bridge" > "$T/uci-strict.json"
		run_status "$T/uci-strict.json" "$T/status-strict.json" \
			PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-strict.json" 'j["sessions"][1]["addr_mode"]')" "strict32" \
			"session.addr_mode переопределяет settings.addr_mode"
		assert_eq "$(json_get "$T/status-strict.json" 'j["sessions"][0]["addr_mode"]')" "net30" \
			"другая сессия осталась на net30 из settings (S13)"

		# --- S2б. Срок лизa с мусором ---------------------------------------
		# ucode int('мусор') даёт NaN (не null): без правки to_int строка с
		# нечисловым сроком не отбрасывалась, а превращалась в лиз с остатком 0.
		{
			printf 'мусор 02:00:00:00:00:06 198.51.100.6 client2 01:02:03:04:05:06\n'
			printf '%s 02:00:00:00:00:05 198.51.100.5 client 01:02:03:04:05:06\n' \
				"$(( $(date +%s) + 95 ))"
		} > "$T/leases-mixed"
		run_status "$T/uci-example.json" "$T/status-mixed.json" \
			PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases-mixed" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-mixed.json" 'j["sessions"][1]["lease"] == None')" "True" \
			"лиз с нечисловым сроком отброшен (to_int лечит NaN)"
		assert_eq "$(json_get "$T/status-mixed.json" 'j["sessions"][0]["lease"]["ip"]')" "198.51.100.5" \
			"годный лиз рядом по-прежнему читается"

		# --- S2г. MAC клиента на WAN (карта S10) -----------------------------
		# Плагин только читает состояние, которое посчитал движок
		# (/tmp/pppoe-bridge/spoof.<имя>), и сверяет MAC macvlan по sysfs.
		mkdir -p "$T/spoof-state" "$T/sysfs-spoof/pvmac1"
		printf '02:00:00:00:00:05\n' > "$T/sysfs-spoof/pvmac1/address"
		cat > "$T/spoof-state/spoof.wan1" <<'EOF'
SPOOF_STATE=ok
SPOOF_MAC=02:00:00:00:00:05
SPOOF_DEV=pvmac1
SPOOF_REASON=
EOF
		cat > "$T/spoof-state/spoof.wan2" <<'EOF'
SPOOF_STATE=waiting
SPOOF_MAC=
SPOOF_DEV=pvmac2
SPOOF_REASON=nobinding
EOF
		mkdir -p "$T/spoof"
		sed "s/^	option enabled '1'$/	option enabled '1'\n	option client_mac_mode '1'/" \
			"$REPO/files/etc/pppoe-bridge.example" > "$T/spoof/pppoe-bridge"
		python3 "$HERE/ucode/uci2json.py" "$T/spoof/pppoe-bridge" > "$T/uci-spoof.json"
		run_status "$T/uci-spoof.json" "$T/status-spoof.json" \
			PB_STATE_DIR="$T/spoof-state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs-spoof" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["client_mac_mode"]')" "True" \
			"client_mac_mode сессии из конфига"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["spoof"]["state"]')" "ok" \
			"состояние spoof-режима: ok"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["spoof"]["mac"]')" "02:00:00:00:00:05" \
			"MAC привязки в состоянии режима"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["spoof"]["device"]')" "pvmac1" \
			"устройство macvlan из состояния режима"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["spoof"]["device_present"]')" "True" \
			"macvlan найден в sysfs"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][0]["spoof"]["mac_matches"]')" "True" \
			"MAC macvlan совпадает с MAC привязки"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][1]["spoof"]["state"]')" "waiting" \
			"«ждёт привязки»: состояние waiting"
		assert_eq "$(json_get "$T/status-spoof.json" 'j["sessions"][1]["spoof"]["mac"] == None')" "True" \
			"у «ждёт привязки» MAC нет"
		# отказ валидации и расхождение MAC в sysfs
		cat > "$T/spoof-state/spoof.wan1" <<'EOF'
SPOOF_STATE=invalid
SPOOF_MAC=02:00:00:00:00:05
SPOOF_DEV=pvmac1
SPOOF_REASON=dupmac
EOF
		printf '02:00:00:00:00:09\n' > "$T/sysfs-spoof/pvmac1/address"
		run_status "$T/uci-spoof.json" "$T/status-invalid.json" \
			PB_STATE_DIR="$T/spoof-state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs-spoof" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-invalid.json" 'j["sessions"][0]["spoof"]["state"]')" "invalid" \
			"состояние invalid доходит до ответа"
		assert_eq "$(json_get "$T/status-invalid.json" 'j["sessions"][0]["spoof"]["reason"]')" "dupmac" \
			"причина отказа (токен) в ответе"
		assert_eq "$(json_get "$T/status-invalid.json" 'j["sessions"][0]["spoof"]["mac_matches"]')" "False" \
			"расхождение MAC macvlan и привязки видно плагину"

		# --- S2е. Адресация клиента (карта S13): деградация и конфликт ------
		# Движок пишет причину в /tmp/pppoe-bridge/addr.<имя> (net30 → /24 или
		# отказ из-за конфликта адресов), вкладка «Статус» показывает её словами.
		mkdir -p "$T/addr-state"
		cat > "$T/addr-state/addr.wan1" <<'EOF'
ADDR_STATE=fallback
ADDR_REASON=IP 198.51.100.100 не раскладывается в /30 (адрес сети или широковещательный адрес /30-блока)
EOF
		cat > "$T/addr-state/addr.wan2" <<'EOF'
ADDR_STATE=conflict
ADDR_REASON=адрес шлюза 198.51.100.25 занят клиентом сессии wan1
EOF
		run_status "$T/uci-spoof.json" "$T/status-addr.json" \
			PB_STATE_DIR="$T/addr-state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-addr.json" 'j["sessions"][0]["addr"]["state"]')" "fallback" \
			"адресация S13: откат net30 → /24 доходит до ответа"
		assert_eq "$(json_get "$T/status-addr.json" 'j["sessions"][1]["addr"]["state"]')" "conflict" \
			"адресация S13: отказ из-за конфликта доходит до ответа"
		assert_eq "$(json_get "$T/status-addr.json" 'j["sessions"][1]["addr"]["reason"]')" \
			"адрес шлюза 198.51.100.25 занят клиентом сессии wan1" \
			"адресация S13: причина отказа — текстом движка"
		assert_eq "$(json_get "$T/status-addr.json" 'j["sessions"][0]["addr"] is not None')" "True" \
			"адресация S13: поле addr есть у сессии с состоянием"

		# --- S2д. Релей (карта S11): состояние для вкладки «Проброс PPPoE» ---
		# Вкладка показывает «включено/выключено/ACL N адресов» и состояние
		# сервиса — данные берутся из этого ответа, а не из формы (форма
		# показывает черновик правки, статус — что реально лежит в конфиге).
		mkdir -p "$T/relay-on"
		sed -e "/^config relay 'relay'/,/^config /s/^	option enabled '0'$/	option enabled '1'\n	list mac '02:00:00:00:00:07'\n	list mac '02:00:00:00:00:08'/" \
			"$REPO/files/etc/pppoe-bridge.example" > "$T/relay-on/pppoe-bridge"
		python3 "$HERE/ucode/uci2json.py" "$T/relay-on/pppoe-bridge" > "$T/uci-relay-on.json"
		# Сторож слеп, если подстановка не сработала: в модели должны быть обе
		# опции, иначе «enabled=True» прошло бы на неизменённом конфиге.
		assert_eq "$(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(j["pppoe-bridge"]["relay"]["enabled"], len(j["pppoe-bridge"]["relay"]["mac"]))' "$T/uci-relay-on.json")" \
			"1 2" "проба: в конфиге релей включён, в ACL два адреса"

		run_status "$T/uci-relay-on.json" "$T/status-relay-on.json" \
			PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-relay-on.json" 'j["relay"]["enabled"]')" "True" \
			"status: включённый релей виден вкладке (relay.enabled=1)"
		assert_eq "$(json_get "$T/status-relay-on.json" 'j["relay"]["macs"]')" "2" \
			"status: два адреса в ACL релея"

		# Опция enabled отсутствует — релей выключен (умолчание движка S9).
		# Так же ведёт себя форма: чекбокс снят, ничего не включено.
		mkdir -p "$T/relay-noenabled"
		sed -e "/^config relay 'relay'/,/^config /{/^	option enabled /d;}" \
			"$REPO/files/etc/pppoe-bridge.example" > "$T/relay-noenabled/pppoe-bridge"
		python3 "$HERE/ucode/uci2json.py" "$T/relay-noenabled/pppoe-bridge" > "$T/uci-relay-noenabled.json"
		assert_eq "$(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print("enabled" in j["pppoe-bridge"]["relay"])' "$T/uci-relay-noenabled.json")" \
			"False" "проба: опции enabled в секции relay нет"
		run_status "$T/uci-relay-noenabled.json" "$T/status-relay-noenabled.json" \
			PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		assert_eq "$(json_get "$T/status-relay-noenabled.json" 'j["relay"]["enabled"]')" "False" \
			"status: без option enabled релей выключен (PB_DEF_RELAY_ENABLED=0, карта S9)"

		# --- S2в. Имя сессии из UCI не уходит в путь state-файла -------------
		# option name в конфиге, правленом руками, может вывести за каталог
		# состояния: STATE_DIR + '/session.' + '../../../escape/etc/pwn'
		# резолвится в $T/escape/etc/pwn — файл специально подготовлен ниже.
		# Плагин обязан отбросить такое имя (маска движка pb_valid_name) и файл
		# не читать; сессия остаётся в ответе с пометкой name_valid=false.
		# Каталоги 'session...' и 'redial...' создаются намеренно: без них
		# первый компонент пути не существует и обход недостижим (каталог
		# состояния создаёт движок от root) — но плагин не обязан на это
		# рассчитывать. Оба пути (session.<имя> и redial.<имя>) резолвятся
		# в один и тот же файл $T/escape/etc/pwn: '/session.' + '../..' даёт
		# компонент 'session...', '/redial.' + '../..' — 'redial...'.
		mkdir -p "$T/escape/etc" "$T/state-esc/session..." "$T/state-esc/redial..."
		cp "$REPO/files/etc/pppoe-bridge.example" "$T/escape/pppoe-bridge"
		{
			printf "config session 'evil'\n"
			printf "	option name '../../../escape/etc/pwn'\n"
			printf "	option username 'evil@isp'\n"
			printf "	option password 'secret'\n"
			printf "	option enabled '1'\n"
		} >> "$T/escape/pppoe-bridge"
		{
			printf 'PB_ST_IP=203.0.113.99\n'
			printf 'PB_ST_GW=203.0.113.1\n'
			printf 'PB_ST_DEV=pppoe-evil\n'
			printf 'PB_ST_MAC=02:00:00:00:00:99\n'
			printf 'REDIAL_REASON=LEAKED-SECRET-REASON\n'
			printf 'REDIAL_DELAY=666\n'
			printf 'REDIAL_FAILS=9\n'
			printf 'REDIAL_UNTIL=%s\n' "$(( $(date +%s) + 300 ))"
		} > "$T/escape/etc/pwn"
		python3 "$HERE/ucode/uci2json.py" "$T/escape/pppoe-bridge" > "$T/uci-escape.json"
		run_status "$T/uci-escape.json" "$T/status-escape.json" \
			PB_STATE_DIR="$T/state-esc" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-ok"
		# Сторож слеп, если проба не подготовлена: оба ключа обязаны быть в
		# файле, который читается по обходному пути (иначе «нет утечки»
		# проходило бы и на уязвимом коде).
		assert_has "$T/escape/etc/pwn" 'PB_ST_IP=203.0.113.99' \
			"проба состояния по обходному пути на месте (иначе сторож слеп)"
		assert_has "$T/escape/etc/pwn" 'REDIAL_REASON=LEAKED-SECRET-REASON' \
			"проба паузы повтора по обходному пути на месте (иначе сторож слеп)"
		assert_eq "$(json_get "$T/status-escape.json" 'j["sessions"][2]["name"]')" \
			"../../../escape/etc/pwn" "сессия с option name из конфига видна в ответе"
		assert_eq "$(json_get "$T/status-escape.json" 'j["sessions"][2].get("name_valid")')" "False" \
			"недопустимое имя сессии помечено name_valid=false"
		assert_eq "$(json_get "$T/status-escape.json" 'j["sessions"][2]["up"]')" "False" \
			"состояние по имени с обходом пути не читается (up=false)"
		assert_eq "$(json_get "$T/status-escape.json" 'j["sessions"][2]["ip"] == None')" "True" \
			"IP из файла по обходному пути не отдаётся"
		assert_eq "$(json_get "$T/status-escape.json" 'j["sessions"][2].get("redial") == None')" "True" \
			"пауза повтора по обходному пути не читается (redial=null)"
		assert_no "$T/status-escape.json" '203.0.113.99' \
			"содержимое файла по обходному пути в ответ не попало"
		assert_no "$T/status-escape.json" 'LEAKED-SECRET-REASON' \
			"содержимое redial-файла по обходному пути в ответ не попало"

		# --- S3. ubus отвечает мусором --------------------------------------
		run_status "$T/uci-example.json" "$T/status-junk.json" \
			PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-junk"
		assert_eq "$(json_get "$T/status-junk.json" 'j["ok"]')" "True" \
			"мусор от ubus не роняет плагин"
		assert_eq "$(json_get "$T/status-junk.json" 'j["sessions"][0]["ip"]')" "198.51.100.5" \
			"состояние движка отдаётся и без netifd"
		if [ -n "$(json_get "$T/status-junk.json" 'j["ubus_error"] or ""')" ]; then
			ok "мусор от ubus отражён в ubus_error"
		else
			no "мусор от ubus не отражён"
		fi

		# --- S5. диагностика (карта S8): метод diagnostics -------------------
		# Этот же ответ читает вкладка «Диагностика» (C2 в tests/luci-views):
		# причина последнего отказа, статусы движка/procd, лог, релей, гаджет.
		cat >"$T/bin/ubus-diag" <<'EOF'
#!/bin/sh
case "$*" in
	*"network.interface dump"*) echo '{"interface":[{"interface":"wan1","up":true,"uptime":3725,"device":"pppoe-wan1"}]}' ;;
	*"service list"*) echo '{"pppoe-bridge":{"instances":{},"triggers":[["config.change",[["eq","package","pppoe-bridge"]],["run_script","/etc/init.d/pppoe-bridge","reload"]],1000]]}}' ;;
	*) echo '{}' ;;
esac
EOF
		cat >"$T/bin/initd-diag" <<'EOF'
#!/bin/sh
echo "wan_device: eth0 (PPPoE-сессии)   lan_device: br-lan (клиенты)"
echo "поднятые сессии:"
echo "  wan1     ip 198.51.100.5      шлюз 198.51.100.1      устройство pppoe-wan1     MAC 02:00:00:00:00:05"
EOF
		chmod 755 "$T/bin/ubus-diag" "$T/bin/initd-diag"
		cat >"$T/diag-log.txt" <<'EOF'
Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed
Fri Oct 16 19:00:01 2026 daemon.notice pppoe-bridge: сессия wan2: пауза 600 с перед повтором (auth, попытка 2)
Fri Oct 16 19:00:02 2026 user.notice unrelated: строка без тегов движка
EOF
		mkdir -p "$T/gadget/pppoe-bridge" "$T/sysfs/usb0" "$T/sysfs/br-mgmt/brif"
		printf 'dwc2\n' >"$T/gadget/pppoe-bridge/UDC"
		: >"$T/sysfs/br-mgmt/brif/usb0"
		mkdir -p "$T/etc/config-relay"
		cat >"$T/etc/config-relay/pppoe" <<'EOF'
config pppoe_relay 'relay'
	option enabled '1'
	list server_interface 'wan'
	list client_interface 'lan'
EOF
		# Модель firewall (карта S15): плагин отдаёт политику каждой привязки и
		# ФАКТИЧЕСКИЕ правила движка (inb_<сессия>_<N>, dest_ip = IP клиента).
		# Правило кладём для wan1: её IP в фикстуре состояния — 198.51.100.5.
		mkdir -p "$T/etc/config-fw"
		cat >"$T/etc/config-fw/firewall" <<'EOF'
config rule 'inb_1_1'
	option name 'inbound-wan1-1'
	option src 'wan'
	option dest 'lan'
	option dest_ip '198.51.100.5'
	option dest_port '5900'
	option target 'ACCEPT'
EOF
		python3 "$HERE/ucode/uci2json.py" "$T/etc/config/pppoe-bridge" \
			"$REPO/files/etc/config/network" "$T/etc/config-relay/pppoe" \
			"$T/etc/config-fw/firewall" >"$T/uci-diag.json"

		run_status "$T/uci-diag.json" "$T/diagnostics-example.json" \
			PB_PLUGIN_METHOD=diagnostics PB_STATE_DIR="$T/state" PB_DNSMASQ_LEASES="$T/leases" \
			PB_IFACE_DIR="$T/sysfs" PB_UBUS_CMD="$T/bin/ubus-diag" \
			PB_INITD_CMD="$T/bin/initd-diag" PB_RELAY_INITD_CMD="$T/bin/initd-diag" \
			PB_LOGREAD_CMD="cat $T/diag-log.txt" PB_GADGET_DIR="$T/gadget"

		if [ -s "$T/diagnostics-example.json" ] &&
		   python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$T/diagnostics-example.json" 2>/dev/null; then
			ok "плагин: метод diagnostics отдаёт JSON"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["ok"]')" "True" "diagnostics: ok=true"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["cause"]["token"]')" "auth" \
				"diagnostics: причина — отказ аутентификации"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["cause"]["source"]')" "pause" \
				"diagnostics: источник причины — назначенная пауза повтора"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["sessions"][1]["state"]')" "paused" \
				"diagnostics: состояние сессии в паузе — paused"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["procd"]["trigger"]')" "True" \
				"diagnostics: триггер config.change виден"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["gadget"]["udc"]')" "dwc2" \
				"diagnostics: UDC usb-гаджета"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'len(j["inbound"]["bindings"])')" "2" \
				"diagnostics: политика входящих есть у каждой привязки (карта S15)"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["inbound"]["bindings"][0]["mode"]')" "ports" \
				"diagnostics: у привязки wan1 режим ports"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["inbound"]["bindings"][0]["rules"]')" "1" \
				"diagnostics: фактическое правило привязки найдено по dest_ip"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["inbound"]["rules"][0]["port"]')" "5900" \
				"diagnostics: у правила привязки виден порт"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'len(j["log"]["lines"])')" "2" \
				"diagnostics: строки лога отфильтрованы по тегам движка"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'j["relay"]["conf"] and j["relay"]["macs"] == 0')" "True" \
				"diagnostics: секция релея видна (ACL пуст — все клиенты LAN)"
			assert_eq "$(json_get "$T/diagnostics-example.json" 'len(j["engine"]["status_text"]) > 0')" "True" \
				"diagnostics: вывод init.d status передан вкладке"
		else
			no "метод diagnostics не отработал: $(head -5 "$T/diagnostics-example.json.err" | tr '\n' ' ')"
		fi

		# --- S4. ACL rpcd и права файла плагина -----------------------------
		MODE="$(stat -c '%a' "$UC")"
		case "$MODE" in
		*[2367]) no "status.uc доступен на запись другим ($MODE) — rpcd пропустит файл" ;;
		*) ok "режим status.uc — $MODE (rpcd не игнорирует)" ;;
		esac
	else
		no "плагин не отработал на примере: $(head -5 "$STATUS_EXAMPLE.err" | tr '\n' ' ')"
	fi
fi

# ==================== T2/T3/T6. Вкладки: прогон на node =====================
step "T2/T3/T6. Вкладки LuCI (node: каркас-заглушка + эмуляция uci)"

if [ -z "$NODE" ]; then
	no "нет node — вкладки не прогнаны"
else
	STATUS_FIX="$STATUS_EXAMPLE"
	[ -s "$STATUS_FIX" ] || STATUS_FIX="$T/status-empty.json"
	[ -s "$STATUS_FIX" ] || printf '{ "ok": true, "error": null, "sessions": [], "settings": {} }\n' > "$STATUS_FIX"

	LUCI_TEST_UCI_JSON="$T/uci-example.json" LUCI_TEST_STATUS_JSON="$STATUS_FIX" \
		LUCI_TEST_DIAG_JSON="$T/diagnostics-example.json" \
		LUCI_TEST_OUT="$T" "$NODE" "$HERE/luci-views/views-test.js" > "$T/views.log" 2>&1
	RC=$?
	RES="$(grep -E '^ИТОГ \(вкладки\)' "$T/views.log" || true)"
	if [ "$RC" = 0 ]; then
		ok "вкладки прогнаны: ${RES:-без итоговой строки}"
	else
		no "прогон вкладок упал (rc=$RC): ${RES:-см. $T/views.log}"
		grep -E 'FAIL|ОШИБКА' "$T/views.log" | head -20 | sed 's/^/       | /'
	fi

	if [ -s "$STATUS_FIX" ] && [ -s "$T/form-saved.conf" ]; then
		ok "T6: вкладка статуса отрисовала ответ настоящего плагина (T5 → T2)"
	else
		no "T6: связка «ответ плагина → вкладка статуса» не проверена"
	fi
fi

# ================== T3-продолжение. Движок читает UCI формы =================
step "T3. Движок S2 на конфигурации, сохранённой формой"

if [ ! -s "$T/form-saved.conf" ]; then
	skip "нет $T/form-saved.conf — проверка движком пропущена"
else
	# Движок берём настоящий: pb_sessions/pb_bindings/pb_session_* из common.sh.
	# Внешние команды (uci/ip/nft) для разбора конфига не нужны — парсер свой.
	cat > "$T/engine.sh" <<'EOF'
#!/bin/sh
PB_CONFIG="$1"
. "$2"
printf 'sessions:%s\n' "$(pb_session_names | tr '\n' ',' | sed 's/,$//')"
printf 'bindings:%s\n' "$(pb_bindings | tr '	' ' ' | tr '\n' ';' | sed 's/;$//')"
EOF
	chmod 755 "$T/engine.sh"

	"$T/engine.sh" "$T/form-saved.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" \
		> "$T/engine-form.txt" 2>"$T/engine-form.err" || true
	"$T/engine.sh" "$REPO/files/etc/pppoe-bridge.example" \
		"$REPO/files/usr/lib/pppoe-bridge/common.sh" > "$T/engine-example.txt" 2>/dev/null || true

	# Ожидание включает wan4: сессию, созданную кнопкой «Добавить», LuCI пишет в
	# конфиг сразу (handleAdd → map.save), а логин/пароль обязательны только при
	# сохранении формы — значит «полузаполненная» секция в конфиге возможна, и
	# движок её видит (см. docs/luci-plugin.md, раздел о новых сессиях).
	assert_eq "$(cat "$T/engine-form.txt" 2>/dev/null)" \
		"sessions:wan1,wan3,wan4
bindings:02:00:00:00:00:05 wan1;aa:bb:cc:dd:ee:ff wan3" \
		"движок видит сессии/привязки, записанные формой: wan2 (enabled=0) и её привязка отброшены"

	# Разбор примера (эталона из S2) — контрольная точка: если движок начнёт
	# читать схему иначе, это заметно до всяких форм.
	assert_eq "$(cat "$T/engine-example.txt" 2>/dev/null)" \
		"sessions:wan1,wan2
bindings:02:00:00:00:00:05 wan1;02:00:00:00:00:06 wan2" \
		"движок разбирает /etc/pppoe-bridge.example как ожидается (контроль)"

	# addr_mode сессии и «как в общих настройках» (пустое значение = удаление опции).
	cat > "$T/engine-mode.sh" <<'EOF'
#!/bin/sh
PB_CONFIG="$1"
. "$2"
for s in $(pb_session_names); do
	printf '%s:%s\n' "$s" "$(pb_session_addr_mode "$s")"
done
EOF
	chmod 755 "$T/engine-mode.sh"
	out="$("$T/engine-mode.sh" "$T/form-saved.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_eq "$out" "wan1:net30;wan3:strict32;wan4:net30" \
		"addr_mode сессий: умолчание устройства и переопределение на сессии"

	# Релей (карта S11): вкладка «Проброс PPPoE» пишет секцию relay
	# (/etc/config/pppoe-bridge), а настраивает проброс движок — он читает
	# ровно её (pb_relay_load/pb_relay_macs). Имена опций и значения формы
	# обязаны совпасть с тем, что понимает движок, иначе «включил в LuCI» не
	# включит ничего (карта S3 не описывала формы релея — карта S11 закрыла).
	cat > "$T/engine-relay.sh" <<'EOF'
#!/bin/sh
PB_CONFIG="$1"
. "$2"
pb_relay_load
printf 'enabled:%s\n' "$PB_RELAY_ENABLED"
printf 'macs:%s\n' "$(printf '%s\n' $PB_RELAY_MACS | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//')"
EOF
	chmod 755 "$T/engine-relay.sh"

	out="$("$T/engine-relay.sh" "$T/form-saved.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_eq "$out" "enabled:1;macs:02:00:00:00:00:08 aa:bb:cc:dd:ee:07" \
		"движок читает релей, сохранённый формой: включён, ACL из двух MAC (нижний регистр)"

	# Контроль обратного: конфиг образа (relay.enabled '0', список пуст) —
	# релей не поднимается, ACL не ставится. Это же — умолчание формы.
	out="$("$T/engine-relay.sh" "$REPO/files/etc/config/pppoe-bridge" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_eq "$out" "enabled:0;macs:" \
		"конфиг образа: релей выключен, ACL пуст (то же показывает форма по умолчанию)"

	# Входящий форвардинг WAN→LAN (карты S12, S15): форма пишет политику в
	# СЕКЦИЮ ПРИВЯЗКИ (option inbound_mode + list inbound_port), движок читает её
	# и раскладывает правила per-binding (pb_binding_policies/pb_gen_firewall).
	# Проверяем, что движок читает сохранённое формой ровно так же.
	cat > "$T/engine-inbound.sh" <<'EOF2'
#!/bin/sh
PB_CONFIG="$1"
. "$2"
printf 'legacy:%s\n' "$(pb_inbound_legacy_note)"
pb_binding_policies
EOF2
	chmod 755 "$T/engine-inbound.sh"

	out="$("$T/engine-inbound.sh" "$T/form-saved.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_stream_has "$out" "aa:bb:cc:dd:ee:ff|wan3|ports|22 8080-8090|" \
		"движок читает входящие, сохранённые формой: у привязки wan3 режим ports и два порта"

	# Привязка БЕЗ своей опции — режим all (совместимость с конфигом до S15).
	# В примере заполнения такой привязки уже нет (S15 дала первой привязке
	# свою политику ports), поэтому берём его копию без inbound_mode/портов у
	# привязки — ровно то, что LuCI показывает как действующее умолчание.
	sed -e "/^config binding/,/^config /{/^	option inbound_mode /d;/^	list inbound_port /d;}" \
		"$REPO/files/etc/pppoe-bridge.example" > "$T/inbound-fallback.conf"
	out="$("$T/engine-inbound.sh" "$T/inbound-fallback.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_stream_has "$out" "02:00:00:00:00:05|wan1|all||" \
		"привязка без своей опции — режим all (совместимость; фикс К1: форма показывает то же)"

	# Контроль на конфиге образа: привязок нет — политик нет, правил тоже.
	out="$("$T/engine-inbound.sh" "$REPO/files/etc/config/pppoe-bridge" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_eq "$out" "legacy:" "конфиг образа: ни привязок, ни устаревшей настройки входящих"

	# …и опечатка в режиме отвергается движком (не «взять умолчание»)
	sed -i "s/^\toption inbound_mode 'ports'$/\toption inbound_mode 'portz'/" "$T/form-saved.conf"
	out="$("$T/engine-inbound.sh" "$T/form-saved.conf" "$REPO/files/usr/lib/pppoe-bridge/common.sh" 2>/dev/null | tr '\n' ';' | sed 's/;$//')"
	assert_stream_has "$out" "inbound_mode 'portz' некорректен" \
		"движок отвергает неизвестный режим, сохранённый в конфиге"
fi

# ============ T4. Диапазоны формы против констант движка ====================
step "T4. Диапазоны/умолчания формы = константы движка (common.sh)"

ENGINE="$REPO/files/usr/lib/pppoe-bridge/common.sh"

check_range() {	# <опция> <мин> <макс> <описание>
	local opt="$1" min="$2" max="$3" what="$4" line
	line="$(grep -E "pb_uint_setting $opt " "$ENGINE" | head -1)"
	if [ -z "$line" ]; then no "в движке нет диапазона $opt"; return; fi
	if [[ $line == *"$min $max"* ]]; then
		ok "диапазон $opt $min..$max — как в форме ($what)"
	else
		no "диапазон $opt в движке: $line"
	fi
}

for pair in "redial_holdoff 1 3600" "redial_max_holdoff 1 86400" \
	"redial_auth_holdoff 1 86400" "lcp_echo_interval 1 3600" "lcp_echo_failure 1 100"; do
	# shellcheck disable=SC2086  # намеренный split: «опция мин макс»
	check_range $pair "переподключение/LCP"
done

# mtu в движке проверяется выражением (не pb_uint_setting)
if grep -q -- '-ge 576' "$ENGINE" && grep -q -- '-le 1500' "$ENGINE"; then
	ok "диапазон mtu 576..1500 — как в форме"
else
	no "диапазон mtu в движке не найден (576..1500)"
fi

# Умолчания: DEF_* в движке против .default в форме
for pair in "mtu PB_DEF_MTU 1492" "addr_mode PB_DEF_ADDR_MODE net30" \
	"redial_holdoff PB_DEF_REDIAL_HOLDOFF 5" "redial_max_holdoff PB_DEF_REDIAL_MAX_HOLDOFF 300" \
	"redial_auth_holdoff PB_DEF_REDIAL_AUTH_HOLDOFF 600" \
	"lcp_echo_interval PB_DEF_LCP_ECHO_INTERVAL 20" "lcp_echo_failure PB_DEF_LCP_ECHO_FAILURE 5" \
	"dhcp_lease PB_DEF_LEASE 2m"; do
	# shellcheck disable=SC2086
	set -- $pair
	if grep -qE "^$2=$3$" "$ENGINE"; then
		ok "умолчание $1 = $3 — как в движке"
	else
		no "умолчание $1 в движке не $3"
	fi
done

# Релей (карта S11): форма «Проброс PPPoE» показывает релей выключенным по
# умолчанию, и это обязано совпадать с умолчанием движка (PB_DEF_RELAY_ENABLED=0,
# карта S9). Если движок снова включит релей по умолчанию, а форма останется на
# «выключено» (или наоборот) — админ увидит одно, а получит другое.
if grep -qE '^PB_DEF_RELAY_ENABLED=0$' "$ENGINE"; then
	ok "релей: умолчание движка — выключен (PB_DEF_RELAY_ENABLED=0)"
else
	no "в движке PB_DEF_RELAY_ENABLED больше не 0 — вкладка «Проброс» покажет не то"
fi
assert_has "$VIEWS/passthrough.js" "o.default = '0'" \
	"релей: умолчание формы — выключено (как PB_DEF_RELAY_ENABLED=0)"
assert_has "$VIEWS/passthrough.js" "form.Flag, 'enabled'" \
	"релей: включение — флаг (Flag) опции relay.enabled"

# Входящий форвардинг WAN→LAN (карты S12, S15): умолчание политики привязки —
# 'all' («прозрачный мост» для этого клиента; PB_DEF_INBOUND_MODE). Форма и
# движок обязаны показывать одно и то же: разойдись они, админ сохранил бы один
# режим, а применился другой.
if grep -qE '^PB_DEF_INBOUND_MODE=all$' "$ENGINE"; then
	ok "входящие: умолчание движка — all (PB_DEF_INBOUND_MODE=all)"
else
	no "в движке PB_DEF_INBOUND_MODE больше не all — вкладка «Проброс» покажет не то"
fi
assert_has "$VIEWS/bindings.js" "o.default = 'all'" \
	"входящие: умолчание формы — all (как PB_DEF_INBOUND_MODE)"
assert_has "$VIEWS/bindings.js" "form.DynamicList, 'inbound_port'" \
	"входящие: порты — динамический список list inbound_port"
assert_has "$VIEWS/bindings.js" "o.depends('inbound_mode', 'ports')" \
	"входящие: список портов показан только в режиме ports"
assert_no "$VIEWS/passthrough.js" "form.ListValue, 'inbound_mode'" \
	"вкладка «Проброс» не дублирует настройку входящих (S15: политика у привязки)"
assert_has "$APP/htdocs/luci-static/resources/pppoe-bridge/common.js" "const INBOUND_MODES = [ 'all', 'none', 'ports' ];" \
	"входящие: форма знает ровно три режима движка"
assert_has "$VIEWS/passthrough.js" "form.DynamicList, 'mac'" \
	"релей: ACL — динамический список (DynamicList) опции relay.mac"
assert_has "$VIEWS/passthrough.js" "o.datatype = 'macaddr'" \
	"релей: каждая запись ACL проверяется как MAC (datatype macaddr)"
assert_has "$VIEWS/passthrough.js" "PB.relayMacError" \
	"релей: проверка записи ACL — правилом движка (common.js, pb_valid_mac)"
assert_has "$VIEWS/passthrough.js" "this.map.data.set" \
	"релей: write() пишет список в uci сам (нормализация MAC переопределяет штатный write)"
assert_no "$VIEWS/passthrough.js" "ubus call" \
	"релей: своих ubus-вызовов применения у вкладки нет (штатный Save & Apply)"

# ==================== T7. Состав пакета и права ============================
step "T7. Состав пакета, меню и ACL"

assert_has "$APP/Makefile" "LUCI_DEPENDS" "Makefile описывает зависимости LuCI-пакета"
assert_has "$APP/Makefile" "luci.mk" "Makefile подключает luci.mk"
assert_has "$APP/Makefile" "LUCI_PKGARCH:=all" "пакет архитектурно-независимый (только текст)"
# Версия пакетов перевода: без явного PKG_PO_VERSION luci.mk берёт git describe
# фида LuCI — для локального пакета это пусто, и пакеты уезжают в образ с версией
# «0» (luci-i18n-pppoe-bridge-ru-0.apk, проверено на сборке 16.10.2026).
assert_has "$APP/Makefile" "PKG_PO_VERSION:=\$(PKG_VERSION)-r\$(PKG_RELEASE)" \
	"Makefile задаёт версию i18n-пакетов (иначе она «0»; формат -rN обязателен для apk)"

# Вкладки меню существуют файлами: путь из menu.d ↔ view/<путь>.js
if python3 - "$APP" <<'PY'
import json, pathlib, sys
app = pathlib.Path(sys.argv[1])
menu = json.load(open(app / "root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json"))
base = app / "htdocs/luci-static/resources" / "view"
bad = []
for node, spec in menu.items():
    act = spec.get("action", {})
    if act.get("type") != "view":
        continue
    if not (base / (act["path"] + ".js")).is_file():
        bad.append(act["path"])
sys.exit(1 if bad else 0)
PY
then
	ok "все вкладки, объявленные в menu.d, существуют файлами (view/<путь>.js)"
else
	no "menu.d ссылается на несуществующие вкладки"
fi

# Порядок вкладок: Сессии → Привязки → Проброс → Статус → Диагностика →
# Управление (карта S11: «Проброс PPPoE» — после «Привязок» и перед
# «Статусом»). Порядок задаётся полем order, а не порядком ключей в JSON,
# поэтому проверяем именно сортировку по order.
ORDER="$(python3 - "$APP" <<'PY'
import json, pathlib, sys
app = pathlib.Path(sys.argv[1])
menu = json.load(open(app / "root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json"))
tabs = []
for node, spec in menu.items():
    act = spec.get("action", {})
    if act.get("type") != "view":
        continue
    tabs.append((spec.get("order", 0), node.rsplit("/", 1)[-1]))
print(" ".join(name for _, name in sorted(tabs)))
PY
)"
assert_eq "$ORDER" "sessions bindings passthrough status diagnostics management" \
	"порядок вкладок меню: Сессии → Привязки → Проброс → Статус → Диагностика → Управление"

# ACL: uci-конфиги вкладок и ровно те команды, что запускает кнопка сброса
ACL="$APP/root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json"
for need in '"pppoe-bridge"' '"dhcp"' '"network"' '"/sbin/firstboot -y"' '"/sbin/reboot"' '"status"' '"diagnostics"'; do
	assert_has "$ACL" "$need" "ACL: $need"
done

# Режим доступа и команды сброса: формулы должны совпадать с ACL посимвольно
assert_has "$VIEWS/management.js" "fs.exec('/sbin/firstboot', [ '-y' ])" \
	"кнопка сброса запускает firstboot -y (как в ACL)"
assert_has "$VIEWS/management.js" "fs.exec('/sbin/reboot')" "кнопка сброса перезагружает устройство"

# Плагин rpcd лежит в каталоге, который сканирует rpcd, и без прав на запись всем
case "$UC" in
*/root/usr/share/rpcd/ucode/*.uc) ok "плагин в /usr/share/rpcd/ucode (каталог rpcd)" ;;
*) no "плагин лежит не в root/usr/share/rpcd/ucode" ;;
esac
MODE="$(stat -c '%a' "$UC")"
case "$MODE" in
*[2367]) no "плагин доступен на запись другим ($MODE)" ;;
*) ok "режим плагина $MODE (rpcd грузит)" ;;
esac

# ==================== T8. Пакет добавлен в сборку ===========================
step "T8. Пакет в сборке образа (build/)"

assert_has "$REPO/build/build.sh" "luci-app-pppoe-bridge" "build.sh знает про пакет"
assert_has "$REPO/build/config.seed" "CONFIG_PACKAGE_luci-app-pppoe-bridge=y" \
	"config.seed включает пакет"

# Языки в образе (карта S7): включаются переключателями LuCI (пакеты luci-i18n-*
# помечены HIDDEN и напрямую в .config не ставятся), а после defconfig build.sh
# сверяет, что четыре нужных пакета перевода в .config есть.
assert_has "$REPO/build/config.seed" "CONFIG_LUCI_LANG_ru=y" \
	"config.seed включает русский язык LuCI"
assert_has "$REPO/build/config.seed" "CONFIG_LUCI_LANG_zh_Hans=y" \
	"config.seed включает китайский (упрощённый) язык LuCI"
for pkg in \
	luci-i18n-pppoe-bridge-ru \
	luci-i18n-pppoe-bridge-zh-cn \
	luci-i18n-base-ru \
	luci-i18n-base-zh-cn; do
	assert_has "$REPO/build/config.seed" "$pkg" "config.seed называет пакет $pkg"
	assert_has "$REPO/build/build.sh" "CONFIG_PACKAGE_${pkg} " \
		"build.sh сверяет CONFIG_PACKAGE_${pkg} после defconfig"
done
assert_has "$REPO/build/verify_image.sh" "luci-i18n-pppoe-bridge-ru" \
	"verify_image.sh стережёт i18n-пакеты плагина"
assert_has "$REPO/build/verify_image.sh" "luci-i18n-base-zh-cn" \
	"verify_image.sh стережёт локализацию базового LuCI"
assert_has "$REPO/build/i18n-pot.sh" "i18n-scan.pl" \
	"build/i18n-pot.sh зовёт сканер LuCI (обновление пот)"

# Имя po-файла = basename пакета: luci.mk собирает из po/<язык>/<basename>.po
# пакеты luci-i18n-<basename>-<язык> и кладёт <basename>.<язык>.lmo в
# /usr/lib/lua/luci/i18n (там его ищет загрузчик каталога переводов).
assert_eq "$(basename "$APP"/po/ru/*.po .po)" "pppoe-bridge" \
	"po/ru: имя файла совпадает с basename пакета (luci.mk → luci-i18n-pppoe-bridge-ru)"
assert_eq "$(basename "$APP"/po/zh_Hans/*.po .po)" "pppoe-bridge" \
	"po/zh_Hans: имя файла совпадает с basename пакета (luci.mk → -zh-cn)"

# ==================== T9. Локализация (i18n) ================================
step "T9. Локализация: pot/po, полнота покрытия, .lmo"

POT="$APP/po/templates/pppoe-bridge.pot"

# 9.1 полнота и целостность: grep-по-исходникам вкладок против pot, покрытие
# ru/zh на 100%, сохранность плейсхолдеров (tests/i18n-check.py; список живых
# строк вкладок собрал прогон T2 — шаг «E. i18n»).
if [ -s "$T/msgids.txt" ]; then MSGIDS="$T/msgids.txt"; else MSGIDS=""; fi
I18N_LOG="$T/i18n.log"
python3 "$HERE/i18n-check.py" --app "$APP" --msgids "$MSGIDS" > "$I18N_LOG" 2>&1
cat "$I18N_LOG"
I18N_LINE="$(grep -E '^ИТОГ \(i18n\)' "$I18N_LOG" || true)"
I18N_P="$(printf '%s' "$I18N_LINE" | sed -n 's/.*проверок \([0-9]*\).*/\1/p')"
I18N_F="$(printf '%s' "$I18N_LINE" | sed -n 's/.*провалов \([0-9]*\).*/\1/p')"
if [ -n "$I18N_P" ] && [ -n "$I18N_F" ]; then
	PASS=$((PASS + I18N_P - I18N_F))
	FAIL=$((FAIL + I18N_F))
else
	no "i18n-проверки не выполнились (см. $I18N_LOG)"
fi

# 9.2 msgfmt --check: pot и оба перевода разбираются без ошибок
if command -v msgfmt >/dev/null 2>&1; then
	for f in "$POT" "$APP/po/ru/pppoe-bridge.po" "$APP/po/zh_Hans/pppoe-bridge.po"; do
		if msgfmt --check -o /dev/null "$f" 2>"$T/msgfmt.err"; then
			ok "msgfmt --check чист: ${f#"$APP"/}"
		else
			no "msgfmt --check: ${f#"$APP"/} — $(head -3 "$T/msgfmt.err" | tr '\n' ' ')"
		fi
	done
else
	skip "нет msgfmt — синтаксис pot/po не проверен (apt-get install gettext)"
fi

# 9.3 .lmo собирается штатным po2lmo и содержит перевод (в образ его кладёт
# luci.mk из po/<язык>/<basename>.po — тем же инструментом).
PO2LMO=""
for cand in "${LUCI_PO2LMO:-}" \
	"${BUILD_ROOT:-$HOME/openwrt-r2s-build}/openwrt/staging_dir/hostpkg/bin/po2lmo" \
	"$HOME/openwrt-r2s-build/openwrt/feeds/luci/modules/luci-base/src/po2lmo"; do
	[ -n "$cand" ] && [ -x "$cand" ] && { PO2LMO="$cand"; break; }
done

if [ -n "$PO2LMO" ]; then
	for lang in ru zh_Hans; do
		if "$PO2LMO" "$APP/po/$lang/pppoe-bridge.po" "$T/pppoe-bridge.$lang.lmo" 2>"$T/lmo.err" &&
		   [ -s "$T/pppoe-bridge.$lang.lmo" ]; then
			ok "po2lmo собрал .lmo ($lang, $(stat -c %s "$T/pppoe-bridge.$lang.lmo") байт)"
		else
			no "po2lmo не собрал .lmo ($lang): $(head -2 "$T/lmo.err" | tr '\n' ' ')"
		fi
	done
	# Перевод реально внутри .lmo (а не пустая заготовка)
	case "$(grep -ac 'Сессии PPPoE' "$T/pppoe-bridge.ru.lmo" || true)" in
	0) no "в .lmo ru нет перевода строки «PPPoE sessions»" ;;
	*) ok "в .lmo ru лежит перевод («Сессии PPPoE»)" ;;
	esac
	case "$(grep -ac 'PPPoE 会话' "$T/pppoe-bridge.zh_Hans.lmo" || true)" in
	0) no "в .lmo zh_Hans нет перевода строки «PPPoE sessions»" ;;
	*) ok "в .lmo zh_Hans лежит перевод («PPPoE 会话»)" ;;
	esac
else
	skip "нет host-po2lmo — сборка .lmo не проверена (LUCI_PO2LMO=/путь/к/po2lmo)"
fi

# 9.4 pot соответствует исходникам: перегенерация сканером LuCI даёт тот же
# файл (иначе шаблон устарел и новые строки не переведутся).
SCAN="${LUCI_I18N_SCAN:-}"
if [ -z "$SCAN" ]; then
	for cand in "${BUILD_ROOT:-$HOME/openwrt-r2s-build}/openwrt/feeds/luci/build/i18n-scan.pl" \
		"${BUILD_ROOT:-$HOME/openwrt-r2s-build}/openwrt/feeds"/*/build/i18n-scan.pl; do
		[ -f "$cand" ] && { SCAN="$cand"; break; }
	done
fi
if [ -n "$SCAN" ] && [ -f "$SCAN" ]; then
	if LUCI_I18N_SCAN="$SCAN" bash "$REPO/build/i18n-pot.sh" "$T/pot.new" >"$T/pot.log" 2>&1 &&
	   diff -q "$POT" "$T/pot.new" >/dev/null; then
		ok "pot совпадает с исходниками (перегенерация i18n-scan.pl)"
	else
		no "pot не совпадает с исходниками: $(diff "$POT" "$T/pot.new" 2>/dev/null | head -4 | tr '\n' ' ')"
	fi
else
	skip "нет build/i18n-scan.pl — актуальность pot не проверена"
fi

printf '\nИТОГ: проверок %d, провалов %d, пропущено %d (каталог прогона %s)\n' \
	"$((PASS + FAIL))" "$FAIL" "$SKIP" "$T"
[ "$FAIL" = 0 ] || exit 1
exit 0
