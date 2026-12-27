#!/bin/bash
# tests/i18n-image-check.sh — локализация в СОБРАННОМ образе (карта S7), без
# железа и без браузера: проверяем не «файлы на месте», а что строки вкладок
# действительно переводятся кодом самого LuCI.
#
# Что проверяется:
#   1) в rootfs образа есть каталог переводов /usr/lib/lua/luci/i18n и в нём —
#      .lmo плагина (pppoe-bridge.ru.lmo, pppoe-bridge.zh-cn.lmo) и базового
#      интерфейса (base.ru.lmo, base.zh-cn.lmo) — именно ВСЕ *.lmo каталога
#      грузит загрузчик LuCI (ucode dispatcher.uc: load_catalog);
#   2) uci-defaults пакетов перевода прописывают языки в /etc/config/luci
#      (из этой секции строится список выбора языка в веб-интерфейсе);
#   3) ключевое: строки вкладок, выгруженные ИЗ ОБРАЗА, переводятся кодом LuCI
#      (C-модуль luci.core: load_catalog / change_catalog / translate,
#      фид LuCI modules/luci-base/src/lib/luci.c) — ru → русский,
#      zh-cn → китайский (tests/ucode/i18n-live.uc);
#   4) контроль: язык без каталога (de) не «переводит» — msgid остаётся
#      английским (иначе проверка 3 была бы слепой: translate вернул бы вход).
#
# Зависимости: python3 (разбор MBR), unsquashfs (squashfs-tools) и — для
# проверки 3 — gcc, заголовки хостового ucode и исходники фида LuCI в дереве
# сборки (модуль luci.core собирается для хоста). Без них соответствующий шаг
# помечается SKIP, а не «зелёным».
#
# Запуск: tests/i18n-image-check.sh [путь-к-sysupgrade.img.gz] [--keep]
#   без аргумента берётся самый свежий образ из build/out/
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$HERE/.." && pwd)"
BUILD_ROOT="${BUILD_ROOT:-$HOME/openwrt-r2s-build}"
SRC="${SRC:-$BUILD_ROOT/openwrt}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/i18n-image-check.XXXXXX")"
PASS=0
FAIL=0
SKIP=0

ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
note() { printf '       %s\n' "$*"; }

KEEP=0
IMG=""
for a in "$@"; do
	case "$a" in
		--keep) KEEP=1 ;;
		*) IMG="$a" ;;
	esac
done
if [ -z "$IMG" ]; then
	IMG="$(ls -1t "$REPO_DIR"/build/out/*sysupgrade.img.gz 2>/dev/null | head -n1 || true)"
fi
[ -n "$IMG" ] && [ -f "$IMG" ] || { echo "не найден sysupgrade-образ (укажите путь аргументом)"; exit 2; }
note "образ: $IMG"

command -v unsquashfs >/dev/null || { echo "нет unsquashfs (apt-get install squashfs-tools)"; exit 2; }
command -v python3 >/dev/null || { echo "нет python3"; exit 2; }

# --- распаковка и поиск rootfs-раздела -------------------------------------
# Хвост fwimage после gzip-потока («trailing garbage») — штатный для sysupgrade,
# поэтому код возврата gunzip игнорируем и проверяем результат по размеру.
gunzip -c "$IMG" > "$WORK/disk.img" 2>/dev/null || true
[ -s "$WORK/disk.img" ] || { echo "не удалось распаковать образ"; exit 2; }

OFFSET="$(python3 - "$WORK/disk.img" <<'PY'
import struct, sys
f = open(sys.argv[1], 'rb')
f.seek(446)
best = 0
for _ in range(4):
    e = f.read(16)
    if len(e) < 16:
        break
    _, _, _, _, ptype, _, _, _, start, size = struct.unpack('<BBBBBBBBII', e)
    if size and ptype in (0x83, 0x8e):      # Linux / Linux LVM — разделы образа
        best = max(best, start * 512)
print(best)
PY
)"
case "$OFFSET" in
	''|0) no "в MBR образа не найден rootfs-раздел"; OFFSET=0 ;;
	*) ok "rootfs-раздел по MBR: смещение $OFFSET" ;;
esac
[ "$OFFSET" != 0 ] || { echo "ИТОГ (i18n-image): проверок $((PASS + FAIL)), провалов $FAIL, пропущено $SKIP"; exit 1; }

extract() {	# <путь в rootfs> → <файл назначения>
	unsquashfs -q -o "$OFFSET" -cat "$WORK/disk.img" "$1" > "$2" 2>/dev/null && [ -s "$2" ]
}

# --- 1. каталог переводов в образе -----------------------------------------
mkdir -p "$WORK/i18n"
for f in pppoe-bridge.ru.lmo pppoe-bridge.zh-cn.lmo base.ru.lmo base.zh-cn.lmo; do
	if extract "usr/lib/lua/luci/i18n/$f" "$WORK/i18n/$f"; then
		ok "в образе есть каталог перевода: usr/lib/lua/luci/i18n/$f ($(stat -c %s "$WORK/i18n/$f") байт)"
	else
		no "нет в образе: usr/lib/lua/luci/i18n/$f"
	fi
done

# --- 2. регистрация языков через uci-defaults ------------------------------
for pair in "ru:luci-i18n-pppoe-bridge-ru" "zh_cn:luci-i18n-pppoe-bridge-zh-cn" \
	"ru:luci-i18n-base-ru" "zh_cn:luci-i18n-base-zh-cn"; do
	lang="${pair%%:*}"; pkg="${pair##*:}"
	if extract "etc/uci-defaults/$pkg" "$WORK/$pkg" &&
	   grep -q "luci.languages.$lang" "$WORK/$pkg"; then
		ok "uci-defaults $pkg регистрирует язык $lang в /etc/config/luci"
	else
		no "uci-defaults $pkg не найден или не регистрирует язык $lang"
	fi
done

# --- 3. перевод строк вкладок кодом LuCI (luci.core) -----------------------
UCODE=""
for cand in "$SRC/staging_dir/host/bin/ucode" "$SRC"/build_dir/hostpkg/ucode-*/ucode; do
	[ -x "$cand" ] && { UCODE="$cand"; break; }
done
UC_HEADERS=""
for cand in "$SRC"/build_dir/hostpkg/ucode-*/; do
	[ -f "$cand/include/ucode/module.h" ] && { UC_HEADERS="$cand"; break; }
done
LUCI_SRC="${LUCI_SRC:-$SRC/feeds/luci/modules/luci-base/src}"
JSON_C_INC="$SRC/staging_dir/host/include"

MODULE="$WORK/mod/luci/core.so"
if [ -n "$UCODE" ] && [ -n "$UC_HEADERS" ] && [ -f "$LUCI_SRC/lib/luci.c" ] &&
   [ -f "$LUCI_SRC/lib/lmo.c" ] && [ -f "$JSON_C_INC/json-c/json.h" ] &&
   command -v gcc >/dev/null; then
	mkdir -p "$WORK/mod/luci"
	# Модуль luci.core: тот же код, что собирает luci.mk для устройства
	# (src/Makefile: core.so из lib/luci.o, lib/lmo.o, lib/plural_formula.o),
	# но хостовым компилятором — чтобы прогнать его без железа.
	if gcc -shared -fPIC -O2 -I"$UC_HEADERS/include" -I"$JSON_C_INC" \
			-c "$LUCI_SRC/lib/luci.c" -o "$WORK/luci_host.o" 2>"$WORK/gcc.log" &&
	   gcc -shared -o "$MODULE" "$WORK/luci_host.o" "$LUCI_SRC/lib/lmo.o" \
			"$LUCI_SRC/lib/plural_formula.o" -lcrypt -L"$UC_HEADERS" -lucode \
			2>>"$WORK/gcc.log"; then
		ok "модуль luci.core собран для хоста (gcc, заголовки ucode)"

		export LD_LIBRARY_PATH="$UC_HEADERS"
		for lang in ru zh-cn; do
			OUT="$(I18N_LANG="$lang" I18N_DIR="$WORK/i18n" \
				"$UCODE" -L "$WORK/mod" "$HERE/ucode/i18n-live.uc" 2>&1)"
			RC=$?
			if [ "$RC" = 0 ]; then
				ok "строки вкладок из образа переводятся на $lang ($(printf '%s' "$OUT" | grep -c '^  OK'))"
			else
				no "перевод на $lang: строки вкладок не сошлись"
				printf '%s\n' "$OUT" | grep -E 'FAIL|ОШИБКА' | head -5 | while read -r l; do note "$l"; done
			fi
		done

		# Контроль: язык без каталога перевода не должен «переводить» строки.
		OUT="$(I18N_LANG=de I18N_DIR="$WORK/i18n" \
			"$UCODE" -L "$WORK/mod" "$HERE/ucode/i18n-live.uc" 2>&1)"
		if [ $? = 0 ] && printf '%s' "$OUT" | grep -q 'EN-FALLBACK-OK'; then
			ok "контроль: без каталога (de) строка остаётся английской (msgid)"
		else
			no "контроль de: падение отката к msgid — $(printf '%s' "$OUT" | head -2 | tr '\n' ' ')"
		fi
	else
		skip "luci.core не собрался (см. $WORK/gcc.log) — перевод строками вкладок не проверен"
		for l in $(head -3 "$WORK/gcc.log" 2>/dev/null); do note "$l"; done
	fi
else
	skip "нет gcc/хостового ucode или фида LuCI ($SRC) — перевод строками вкладок не проверен"
fi

echo
printf 'ИТОГ (i18n-image): проверок %d, провалов %d, пропущено %d%s\n' \
	"$((PASS + FAIL))" "$FAIL" "$SKIP" "$([ "$KEEP" = 1 ] && echo " (рабочий каталог $WORK)" || echo '')"
if [ "$KEEP" = 1 ]; then
	note "рабочий каталог сохранён: $WORK"
else
	rm -rf "$WORK"
fi
[ "$FAIL" = 0 ] || exit 1
exit 0
