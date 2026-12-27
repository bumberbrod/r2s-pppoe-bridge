#!/bin/bash
# tests/usbgadget-test.sh — надзор за USB-гаджетом управления (карта S14).
# Хостовый прогон без устройства.
#
# Что проверяется:
#   U1  статика init.d/usbgadget: цикл надзора постоянный (while :;), в нём
#       есть пауза, умолчания 5 с (период) и 60 с (первичное ожидание),
#       одноразовый attach_watch удалён, stop убивает надзор ДО удаления
#       гаджета, reload сервисов закрыт флагом состояния (SV_RELOAD_DONE);
#   U2  старт: гаджет собран в configfs, usb0 входит в br-mgmt (master),
#       линк поднят, dropbear/uhttpd reload — ровно один раз на событие;
#       на стабильном состоянии reload не повторяется;
#   U2б гаджет/привязка потеряны (каталог configfs исчез, UDC опустел) —
#       надзор пересобирает гаджет и привязывает контроллер заново;
#   U3  пере-энумерация (дефект живой приёмки 18.10.2026: Mac перезагрузился,
#       usb0 вернулся, но в br-mgmt его никто не вернул): usb0 исчез и
#       появился снова → порт возвращается в мост, reload ровно один раз;
#   U3б отрицательный контроль: та же сцена на «одноразовой» версии надзора
#       (мутант — один тик, как старый attach_watch): порт в мост НЕ
#       возвращается, проверка U3 краснеет. Тест не тавтологичен;
#   U4  usb0 есть, carrier пропал (хост ресетнул шину): через CARRIER_GRACE —
#       пере-bind UDC (echo '' > UDC; echo <udc> > UDC), повторная попытка не
#       раньше паузы (backoff), возврат carrier → ровно один reload;
#   U4б «not attached» (на линии нет хоста, питание от зарядки) — пере-bind
#       не дёргаем: шину зря не сбрасываем;
#   U5  консоль ttyGS0: процесса на устройстве нет → login поднимается заново
#       (ровно один раз за паузу); живой держатель консоли или getty (pgrep) —
#       login не дублируется;
#   U6  boot-путь: ожидание ≤60 с сохранено; по истечении надзор НЕ
#       завершается, а подхватывает usb0, появившийся позже; запуск через
#       настоящий rc.common (boot) возвращается быстро — загрузка не ждёт сеть;
#   U7  stop убивает цикл (после stop события фикстуры не обрабатываются),
#       restart поднимает новый; нет busy-loop: за 1.5 с простоя надзор
#       тратит < 0.3 с CPU.
#
# Оговорка об эмуляции (важно для приёмки): procd, configfs и USB-контроллера
# на хосте нет. Скрипт запускается копией, в которой подменены ТОЛЬКО две
# строки подключения /lib/functions.sh и /lib/functions/system.sh (сторож —
# diff из двух строк); /sys/class/{net,udc}, configfs, /dev, /proc и
# /etc/init.d — фикстура, команды ip/brctl/logger/pgrep/login — моки в PATH.
# Проверяется логика надзора, а не поведение ядра/драйвера dwc2: живая
# приёмка (перезагрузка ПК при подключённом R2S) — docs/acceptance.md.
#
# Запуск: tests/usbgadget-test.sh
# Требуется: bash, sh, sed, awk, grep. busybox (необязательно) — проверка
# синтаксиса ash. Дерево сборки (BUILD_ROOT) нужно лишь для U6б (настоящий
# rc.common); без него эта проверка — SKIP.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SRC="$REPO/files/etc/init.d/usbgadget"
export BUILD_ROOT="${BUILD_ROOT:-$HOME/openwrt-r2s-build}"
T="${PB_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/usbgadget-test.XXXXXX")}"
S=""	# каталог текущей фикстуры (scenario)

PASS=0
FAIL=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

assert_eq() {
	if [ "$1" = "$2" ]; then ok "$3"; else
		no "$3 (получено: '$1', ожидалось: '$2')"
	fi
}
assert_has() {
	if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else
		no "$3 (в $1 нет '$2')"
	fi
}
assert_hasnt() {
	if grep -qF -- "$2" "$1" 2>/dev/null; then
		no "$3 (в $1 всё ещё есть '$2')"
	else ok "$3"; fi
}

# --- уборка -----------------------------------------------------------------
cleanup() {
	local f pid pids
	for f in "$T"/*/run/usbgadget-supervisor.pid; do
		[ -f "$f" ] || continue
		pid="$(cat "$f" 2>/dev/null)"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null
	done
	# моки login (держат консоль фикстуры) — по уникальному пути
	pids="$(ps -eo pid=,args= 2>/dev/null | awk -v p="$T/mockbin/login" 'index($0, p) { print $1 }')"
	[ -n "$pids" ] && kill $pids 2>/dev/null
	[ -n "${PB_TEST_DIR:-}" ] || rm -rf "$T"
}
trap cleanup EXIT

rm -rf "$T"
mkdir -p "$T/mockbin" "$T/mocklib" "$T/etc/init.d"

# --- моки внешних команд ----------------------------------------------------
cat >"$T/mockbin/ip" <<'EOF'
#!/bin/sh
# ip link set <dev> master <br> | nomaster | up | down
printf 'ip %s\n' "$*" >>"$_MOCK_LOG/ip.log"
[ "$1" = link ] && [ "$2" = set ] || exit 0
shift 2
dev="$1"; shift
while [ $# -gt 0 ]; do
	case "$1" in
	master)
		mkdir -p "$_SYS_NET/$2"
		ln -sfn "$_SYS_NET/$2" "$_SYS_NET/$dev/master"
		shift 2 ;;
	nomaster)
		rm -f "$_SYS_NET/$dev/master"; shift ;;
	up)
		printf '0x1003\n' >"$_SYS_NET/$dev/flags"; shift ;;
	down)
		printf '0x1002\n' >"$_SYS_NET/$dev/flags"; shift ;;
	*) shift ;;
	esac
done
exit 0
EOF

cat >"$T/mockbin/brctl" <<'EOF'
#!/bin/sh
printf 'brctl %s\n' "$*" >>"$_MOCK_LOG/ip.log"
[ "$1" = addif ] || exit 0
mkdir -p "$_SYS_NET/$2"
ln -sfn "$_SYS_NET/$2" "$_SYS_NET/$3/master"
exit 0
EOF

cat >"$T/mockbin/logger" <<'EOF'
#!/bin/sh
# опции -t/-p пропускаем, текст пишем как строку logread
while [ $# -gt 1 ]; do
	case "$1" in -t|-p) shift 2 ;; *) break ;; esac
done
printf '%s\n' "$*" >>"$_MOCK_LOG/logread.txt"
EOF

cat >"$T/mockbin/pgrep" <<'EOF'
#!/bin/sh
# «getty на консоли есть» задаётся фикстурой
[ "$(cat "$_MOCK_LOG/pgrep" 2>/dev/null)" = "1" ]
EOF

cat >"$T/mockbin/login" <<'EOF'
#!/bin/sh
# мок login на консоли: держит fd0 на устройстве фикстуры
echo started >>"$_MOCK_LOG/login.log"
exec sleep 300
EOF

for svc in dropbear uhttpd; do
	cat >"$T/mockbin/$svc" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$(basename "$0")" "$*" >>"$_MOCK_LOG/services.log"
EOF
done
chmod +x "$T"/mockbin/*

# --- моки /lib/functions*.sh ------------------------------------------------
cat >"$T/mocklib/functions.sh" <<'EOF'
# мок /lib/functions.sh: только то, что нужно usbgadget
config_load() { :; }
_config_fixture() {
	[ -n "${PB_CFG_FILE:-}" ] && [ -f "$PB_CFG_FILE" ] &&
		sed -n "s/^$1=//p" "$PB_CFG_FILE" | head -n1
	return 0
}
config_get() {
	_v="$(_config_fixture "$3")"
	eval "$1=\${_v:-$4}"
}
config_get_bool() {
	_v="$(_config_fixture "$3")"
	eval "$1=\${_v:-$4}"
}
list_contains() {
	local var="$1" str="$2" val
	eval "val=\" \${$var} \""
	[ "${val%% $str *}" != "$val" ]
}
EOF

cat >"$T/mocklib/system.sh" <<'EOF'
# мок /lib/functions/system.sh: MAC-хелперы
macaddr_generate_from_mmc_cid() { echo "02:00:00:00:00:01"; }
macaddr_add() { echo "$1"; }
EOF

# --- копия init.d (подменены только пути к мокам /lib) ----------------------
INITS="$T/etc/init.d/usbgadget"
sed -e "s#^\. /lib/functions\.sh\$#. \"$T/mocklib/functions.sh\"#" \
	-e "s#^\. /lib/functions/system\.sh\$#. \"$T/mocklib/system.sh\"#" \
	"$SRC" >"$INITS"
chmod 755 "$INITS"
export PB_INITS="$INITS"

# Мутант для отрицательного контроля (U3б): тот же скрипт, но цикл надзора
# выполняется РОВНО ОДИН раз — поведение прежнего одноразового attach_watch.
ONCE="$T/etc/init.d/usbgadget-once"
sed 's/^\(	*\)while :; do$/\1for _once in 1; do/' "$INITS" >"$ONCE"
chmod 755 "$ONCE"

# --- фикстура ---------------------------------------------------------------
scenario() {	# scenario <имя>
	S="$T/$1"
	rm -rf "$S"
	mkdir -p "$S/sys/net" "$S/sys/udc/ff580000.usb" "$S/cfgfs/usb_gadget" \
		"$S/dev" "$S/proc" "$S/run" "$S/log" "$S/cfg"
	: >"$S/dev/ttyGS0"
	printf 'usb_mode=rndis\nusb_serial=1\n' >"$S/cfg/pppoe-bridge"
	printf 'configured\n' >"$S/sys/udc/ff580000.usb/state"
	mkdir -p "$S/sys/net/br-mgmt"
	: >"$S/log/logread.txt"
	: >"$S/log/ip.log"
	: >"$S/log/services.log"
	: >"$S/log/login.log"
	: >"$S/log/pgrep"
	export PB_CFG_FILE="$S/cfg/pppoe-bridge"
	export PB_CFGFS="$S/cfgfs" PB_SYS_NET="$S/sys/net" PB_SYS_UDC="$S/sys/udc"
	export PB_RUN_DIR="$S/run" PB_DEV_DIR="$S/dev" PB_PROC_DIR="$S/proc"
	export PB_INITD_DIR="$T/mockbin" PB_LOGIN="$T/mockbin/login"
	export PB_USBGADGET_INTERVAL=0.2 PB_USBGADGET_BOOT_WAIT=1
	export PB_USBGADGET_CARRIER_GRACE=0 PB_USBGADGET_REBIND_COOLDOWN=3
	export PB_USBGADGET_REBIND_MAX=6 PB_USBGADGET_CONSOLE_COOLDOWN=5
	export PB_USBGADGET_GADGET_RETRY=1
	export _SYS_NET="$S/sys/net" _MOCK_LOG="$S/log"
	export PATH="$T/mockbin:$PATH"
}

# usb0 в фикстуре: mk_usb0 <carrier 0|1> <up 0|1> <master 0|1>
mk_usb0() {
	mkdir -p "$S/sys/net/usb0"
	printf '%s\n' "$1" >"$S/sys/net/usb0/carrier"
	if [ "$2" = "1" ]; then
		printf '0x1003\n' >"$S/sys/net/usb0/flags"
	else
		printf '0x1002\n' >"$S/sys/net/usb0/flags"
	fi
	printf '02:00:00:00:00:05\n' >"$S/sys/net/usb0/address"
	rm -f "$S/sys/net/usb0/master"
	[ "${3:-0}" = "1" ] && ln -sfn "$S/sys/net/br-mgmt" "$S/sys/net/usb0/master"
	return 0
}

# сервис: svc start|stop (как rc.common: source + вызов)
svc() { ( . "$INITS"; "$@" ); }

# мутант «одноразовый надзор» (копия с циклом на одну итерацию): проверяем,
# что сценарий U3 на нём краснеет
svc_mutant() {
	( PB_INITS="$ONCE"; export PB_INITS; . "$INITS"; "$@" )
}

# --- предикаты для wait_for -------------------------------------------------
have_master() {
	[ "$(readlink "$S/sys/net/usb0/master" 2>/dev/null | sed 's#.*/##')" = "br-mgmt" ]
}
link_up() {
	case "$(cat "$S/sys/net/usb0/flags" 2>/dev/null)" in
		*[13579bBdDfF]) return 0 ;;
	esac
	return 1
}
log_has() { grep -qF -- "$1" "$S/log/logread.txt" 2>/dev/null; }
reload_is() { [ "$(reload_count)" = "$1" ]; }
login_is() { [ "$(login_count)" = "$1" ]; }
reload_count() { grep -c '^dropbear reload$' "$S/log/services.log" 2>/dev/null || true; }
reload_uhttpd_count() { grep -c '^uhttpd reload$' "$S/log/services.log" 2>/dev/null || true; }
login_count() { grep -c 'started' "$S/log/login.log" 2>/dev/null || true; }
rebind_count() { grep -c 'пере-bind UDC' "$S/log/logread.txt" 2>/dev/null || true; }
gadget_bound_is() {
	[ "$(cat "$S/cfgfs/usb_gadget/pppoe-bridge/UDC" 2>/dev/null)" = "$1" ]
}

wait_for() {	# wait_for <предикат> [аргумент] — до 6 с (тик 0.1 с)
	local i=0
	while [ "$i" -lt 60 ]; do
		if "$@"; then return 0; fi
		i=$((i + 1))
		sleep 0.1
	done
	return 1
}

cpu_ticks() {
	[ -n "$1" ] && [ -r "/proc/$1/stat" ] || { echo 0; return 0; }
	sed 's/.*) //' "/proc/$1/stat" | awk '{print $12 + $13}'
}

# ============================================================================
step "U1 статика init.d: постоянный цикл, пауза, умолчания, порядок stop"

diff "$SRC" "$INITS" >"$T/initd.diff" 2>&1 || true
assert_eq "$(grep -c '^[<>]' "$T/initd.diff")" "4" \
	"копия init.d отличается ровно двумя строками (2 удалены + 2 добавлены: пути к мокам /lib)"

assert_has "$SRC" 'while :; do' "цикл надзора постоянный (while :;)"
assert_has "$SRC" 'sleep "$INTERVAL"' "в цикле есть пауза sleep"
assert_has "$SRC" 'INTERVAL="${PB_USBGADGET_INTERVAL:-5}"' \
	"период цикла по умолчанию 5 с"
assert_has "$SRC" 'BOOT_WAIT="${PB_USBGADGET_BOOT_WAIT:-60}"' \
	"первичное ожидание при загрузке 60 с (boot-путь сохранён)"
assert_hasnt "$SRC" '( attach_watch )' "одноразовый запуск attach_watch удалён"
assert_hasnt "$SRC" 'attach_watch()' "одноразовая функция attach_watch удалена"
assert_has "$SRC" 'SV_RELOAD_DONE' "reload сервисов закрыт флагом состояния"
assert_has "$SRC" 'if [ "$SV_RELOAD_DONE" = "0" ]; then' \
	"reload выполняется только на изменении состояния"

STOP_LINE="$(grep -n '^stop() {' "$SRC" | cut -d: -f1)"
read -r A D <<EOF
$(awk -v s="$STOP_LINE" 'NR > s { if ($0 ~ /^}/) exit;
	if (/supervisor_stop/) a = NR; if (/destroy_gadget/) d = NR }
	END { printf "%s %s", a, d }' "$SRC")
EOF
if [ -n "$A" ] && [ -n "$D" ] && [ "$A" -lt "$D" ]; then
	ok "stop: надзор убивается ДО удаления гаджета (строка $A < $D)"
else
	no "stop: порядок неверный (supervisor_stop='$A', destroy_gadget='$D')"
fi

diff "$INITS" "$ONCE" >"$T/once.diff" 2>&1 || true
assert_eq "$(grep -c '^[<>]' "$T/once.diff")" "2" \
	"мутант для U3б отличается от боевой копии ровно одной строкой (цикл на один проход)"

if command -v busybox >/dev/null 2>&1; then
	if busybox ash -n "$SRC" 2>"$T/ash.err"; then
		ok "busybox ash -n: на устройстве скрипт разберётся (ash из busybox)"
	else
		no "busybox ash -n отвергает скрипт: $(head -3 "$T/ash.err")"
	fi
else
	skip "busybox на хосте нет — синтаксис ash не проверен"
fi

# ============================================================================
step "U2 старт: гаджет собран, usb0 в мосте, один reload"

scenario u2
mk_usb0 1 0 0
svc start

if [ -f "$S/cfgfs/usb_gadget/pppoe-bridge/UDC" ]; then
	ok "гаджет собран в configfs и привязан к UDC"
else
	no "гаджет не собран в configfs"
fi
if wait_for have_master; then ok "usb0 вошёл в br-mgmt (master)"; else
	no "usb0 не в br-mgmt"; fi
if wait_for link_up; then ok "линк usb0 поднят"; else no "линк usb0 не поднят"; fi
if wait_for reload_is 1; then ok "dropbear/uhttpd reload — ровно один раз"; else
	no "reload не выполнен (dropbear='$(reload_count)')"; fi
assert_eq "$(reload_uhttpd_count)" "1" "uhttpd перечитал конфигурацию вместе с dropbear"
assert_has "$S/log/logread.txt" "usb0 появился" "появление usb0 записано в журнал"
assert_has "$S/log/logread.txt" "сервисы управления перечитали конфигурацию" \
	"reload записан в журнал"

sleep 1
assert_eq "$(reload_count)" "1" "на стабильном состоянии повторных reload нет"
assert_eq "$(rebind_count)" "0" "на стабильном состоянии пере-bind UDC нет"
svc stop

# ============================================================================
step "U2б гаджет/привязка потеряны: configfs-каталог и UDC — надзор восстанавливает"

scenario u2b
mk_usb0 1 1 1
svc start
if wait_for reload_is 1; then ok "надзор работает"; else no "надзор не отработал старт"; fi

rm -rf "$S/cfgfs/usb_gadget/pppoe-bridge"	# configfs потерял гаджет
if wait_for gadget_bound_is ff580000.usb; then
	ok "гаджет пересобран и снова привязан к UDC"
else
	no "гаджет не пересобран после исчезновения каталога configfs"
fi
assert_has "$S/log/logread.txt" "гаджет пересобран" "пересборка записана в журнал"

: >"$S/cfgfs/usb_gadget/pppoe-bridge/UDC"	# привязка UDC слетела
if wait_for log_has "UDC ff580000.usb привязан заново"; then
	ok "UDC привязан заново после потери привязки"
else
	no "UDC не привязан заново"
fi
svc stop

# ============================================================================
step "U3 пере-энумерация: usb0 исчез и вернулся (дефект 18.10.2026)"

scenario u3
mk_usb0 1 0 0
svc start
if wait_for reload_is 1; then ok "старт: usb0 в мосте, reload выполнен"; else
	no "старт: attach/reload не выполнены"; fi
rm -rf "$S/sys/net/usb0"
if wait_for log_has "usb0 исчез"; then ok "исчезновение usb0 замечено"; else
	no "исчезновение usb0 не замечено"; fi
mk_usb0 1 0 0
if wait_for have_master; then ok "usb0 возвращён в br-mgmt после пере-энумерации"; else
	no "usb0 НЕ возвращён в br-mgmt (дефект не исправлен)"; fi
if wait_for link_up; then ok "линк восстановленного usb0 поднят"; else
	no "линк восстановленного usb0 не поднят"; fi
if wait_for reload_is 2; then ok "reload ровно один раз на событие"; else
	no "после восстановления reload не тот (dropbear='$(reload_count)')"; fi
sleep 1
assert_eq "$(reload_count)" "2" "после события новых reload без изменений нет"
assert_has "$S/log/logread.txt" "вернулся после пере-энумерации" \
	"восстановление записано в журнал"
svc stop

# ============================================================================
step "U3б отрицательный контроль: одноразовая версия не возвращает usb0"

scenario u3b
mk_usb0 1 0 0
svc_mutant start
if wait_for have_master; then ok "мутант: первый attach выполнил"; else
	no "мутант: даже первый attach не выполнен (фикстура)"; fi
rm -rf "$S/sys/net/usb0"
sleep 0.6
mk_usb0 1 0 0
sleep 1		# живой надзор (тик 0.2 с) за это время вернул бы порт
if have_master; then
	no "мутант вернул usb0 в мост — проверка U3 тавтологична"
else
	ok "мутант (одноразовый надзор) порт не вернул — U3 умеет краснеть"
fi
svc stop

# ============================================================================
step "U4 usb0 есть, carrier пропал (хост ресетнул шину) — пере-bind UDC"

scenario u4
mk_usb0 1 1 1
svc start
if wait_for reload_is 1; then ok "старт с carrier=1: reload выполнен"; else
	no "старт с carrier=1: reload не выполнен"; fi
assert_eq "$(rebind_count)" "0" "пока carrier есть, пере-bind не дёргается"

printf '0\n' >"$S/sys/net/usb0/carrier"
if wait_for log_has "пере-bind UDC ff580000.usb"; then
	ok "carrier пропал → пере-bind UDC"
else
	no "пере-bind UDC не выполнен при carrier=0"
fi
if wait_for log_has "привязан после пере-bind"; then ok "UDC привязан заново"; else
	no "UDC не привязан после пере-bind"; fi
assert_eq "$(cat "$S/cfgfs/usb_gadget/pppoe-bridge/UDC" 2>/dev/null)" "ff580000.usb" \
	"UDC гаджета снова указывает на контроллер"
sleep 1
assert_eq "$(rebind_count)" "1" "повторный пере-bind не раньше паузы (backoff)"

printf '1\n' >"$S/sys/net/usb0/carrier"
if wait_for reload_is 2; then ok "carrier вернулся → ровно один reload"; else
	no "после возврата carrier reload не тот (dropbear='$(reload_count)')"; fi
svc stop

# ============================================================================
step "U4б нет хоста на линии (UDC «not attached») — пере-bind не дёргаем"

scenario u4b
mk_usb0 0 1 1
printf 'not attached\n' >"$S/sys/udc/ff580000.usb/state"
svc start
sleep 1.2
assert_eq "$(rebind_count)" "0" "carrier=0 при «not attached» — пере-bind нет"
svc stop

# ============================================================================
step "U5 консоль ttyGS0: пропал процесс → login поднимается заново"

scenario u5
mk_usb0 1 1 1
svc start
if wait_for login_is 1; then ok "login на ttyGS0 поднят заново"; else
	no "login на ttyGS0 не поднят (логин-лог пуст)"; fi
sleep 1
assert_eq "$(login_count)" "1" "повторных login в пределах паузы нет"
assert_has "$S/log/logread.txt" "консоль ttyGS0 без процесса" \
	"перезапуск консоли записан в журнал"
svc stop

scenario u5b
mk_usb0 1 1 1
mkdir -p "$S/proc/4242/fd"
ln -sfn "$S/dev/ttyGS0" "$S/proc/4242/fd/0"
svc start
sleep 1
assert_eq "$(login_count)" "0" "живой процесс на консоли — login не дублируется"
svc stop

scenario u5c
mk_usb0 1 1 1
echo 1 >"$S/log/pgrep"
svc start
sleep 1
assert_eq "$(login_count)" "0" "getty найден через pgrep — login не дублируется"
svc stop

# ============================================================================
step "U6 boot-путь: первичное ожидание и продолжение надзора после него"

scenario u6
svc start		# usb0 в фикстуре ещё нет
if wait_for log_has "usb0 не появился за 1 с"; then
	ok "неудача первичного ожидания записана в журнал"
else
	no "нет записи о неудаче первичного ожидания"
fi
mk_usb0 1 0 0		# хост подключился позже
if wait_for have_master; then ok "usb0, появившийся позже, подхвачен надзором"; else
	no "надзор завершился после boot-ожидания (usb0 не подхвачен)"; fi
svc stop

RC_COMMON="$BUILD_ROOT/openwrt/package/base-files/files/etc/rc.common"
if [ -f "$RC_COMMON" ]; then
	mkdir -p "$T/root/lib/functions" "$T/root/etc"
	cp "$T/mocklib/functions.sh" "$T/root/lib/functions.sh"
	: >"$T/root/lib/functions/service.sh"
	cp "$RC_COMMON" "$T/root/etc/rc.common"
	scenario u6b
	mk_usb0 1 0 0
	t0="$(date +%s%N)"
	IPKG_INSTROOT="$T/root" sh "$T/root/etc/rc.common" "$INITS" boot >/dev/null 2>&1
	t1="$(date +%s%N)"
	dt=$(( (t1 - t0) / 1000000 ))
	if [ "$dt" -lt 2000 ]; then
		ok "rc.common boot вернулся за ${dt} мс (загрузка не ждёт сеть)"
	else
		no "rc.common boot занял ${dt} мс — start() блокирует загрузку"
	fi
	if wait_for have_master; then ok "после rc.common boot usb0 в мосте"; else
		no "после rc.common boot usb0 не в мосте"; fi
	IPKG_INSTROOT="$T/root" sh "$T/root/etc/rc.common" "$INITS" stop >/dev/null 2>&1
	if [ -f "$S/run/usbgadget-supervisor.pid" ]; then
		no "rc.common stop не снял pidfile надзора"
	else
		ok "rc.common stop снял надзор (pidfile удалён)"
	fi
else
	skip "дерева сборки нет — запуск через настоящий rc.common не проверен"
fi

# ============================================================================
step "U7 stop убивает цикл; busy-loop нет"

scenario u7
mk_usb0 1 1 1
mkdir -p "$S/proc/4242/fd"
ln -sfn "$S/dev/ttyGS0" "$S/proc/4242/fd/0"
svc start
if wait_for reload_is 1; then ok "надзор запущен и отработал событие"; else
	no "надзор не отработал старт"; fi
SUP_PID="$(cat "$S/run/usbgadget-supervisor.pid" 2>/dev/null)"
u0="$(cpu_ticks "$SUP_PID")"
sleep 1.5
u1="$(cpu_ticks "$SUP_PID")"
load_cpu=$((u1 - u0))
if [ -n "$SUP_PID" ] && [ "$load_cpu" -lt 30 ]; then
	ok "за 1.5 с простоя израсходовано ${load_cpu} тиков CPU (< 30) — busy-loop нет"
else
	no "надзор жжёт CPU: ${load_cpu} тиков за 1.5 с (pid='$SUP_PID')"
fi

svc stop
sleep 0.3
if [ -n "$SUP_PID" ] && kill -0 "$SUP_PID" 2>/dev/null; then
	no "цикл надзора жив после stop (pid $SUP_PID)"
else
	ok "stop убил цикл надзора"
fi
# На configfs rmdir удаляет каталог с атрибутами; в фикстуре (tmpfs) rmdir
# непустого каталога не срабатывает, поэтому проверяем смысл: гаджет снят с
# контроллера (UDC пуст) и функций в конфигурации больше нет.
assert_eq "$(cat "$S/cfgfs/usb_gadget/pppoe-bridge/UDC" 2>/dev/null)" "" \
	"stop снял гаджет с контроллера (UDC пуст)"
if [ -e "$S/cfgfs/usb_gadget/pppoe-bridge/configs/c.1/rndis.usb0" ]; then
	no "stop не отсоединил Ethernet-функцию от конфигурации"
else
	ok "stop отсоединил функции от конфигурации гаджета"
fi
BEFORE="$(wc -l <"$S/log/logread.txt")"
mk_usb0 1 0 0		# событие, которое живой цикл обработал бы
sleep 0.8
AFTER="$(wc -l <"$S/log/logread.txt")"
assert_eq "$AFTER" "$BEFORE" "после stop события фикстуры не обрабатываются"

# restart: новый цикл, новый pid
svc start
if wait_for have_master; then ok "restart поднял новый надзор (usb0 в мосте)"; else
	no "restart не поднял надзор"; fi
NEW_PID="$(cat "$S/run/usbgadget-supervisor.pid" 2>/dev/null)"
if [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$SUP_PID" ] && kill -0 "$NEW_PID" 2>/dev/null; then
	ok "новый цикл живой (pid $NEW_PID)"
else
	no "новый цикл не запустился (pid='$NEW_PID', старый='$SUP_PID')"
fi
svc stop

# ============================================================================
printf '\n== Итог: %d OK, %d FAIL, %d SKIP\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
