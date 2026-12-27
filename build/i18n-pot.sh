#!/bin/bash
# build/i18n-pot.sh [выходной файл] — обновить шаблон перевода вкладок
# (po/templates/pppoe-bridge.pot) штатным сканером LuCI: build/i18n-scan.pl
# из фида LuCI. Сканер берёт из исходников всё, что обёрнуто в _() — JS-вкладки,
# .uc-плагин, а также заголовки menu.d и описания acl.d, — и складывает
# отсортированный (msguniq) pot.
#
# Именно этот файл — источник истины для po/ru и po/zh_Hans: полноту переводов
# стережёт tests/luci-app-test.sh (T9), он же сверяет pot с текущими
# исходниками, поэтому запускать скрипт нужно после правки пользовательских
# строк.
#
# Поиск сканера: $LUCI_I18N_SCAN, затем дерево сборки образа
# ($BUILD_ROOT/openwrt или ~/openwrt-r2s-build/openwrt) — там фид LuCI уже
# склонирован. Без сканера скрипт не выдумывает pot, а падает с подсказкой.
#
# Запуск (из любого каталога):
#   build/i18n-pot.sh                       # обновить pot в репозитории
#   build/i18n-pot.sh /tmp/pppoe-bridge.pot # положить результат в файл
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO_DIR/luci-app-pppoe-bridge/po/templates/pppoe-bridge.pot}"
BUILD_ROOT="${BUILD_ROOT:-$HOME/openwrt-r2s-build}"

die() { printf '[i18n-pot] ОШИБКА: %s\n' "$*" >&2; exit 1; }

SCAN="${LUCI_I18N_SCAN:-}"
if [ -z "$SCAN" ]; then
	for cand in \
		"$BUILD_ROOT/openwrt/feeds/luci/build/i18n-scan.pl" \
		"$BUILD_ROOT/openwrt/feeds"/*/build/i18n-scan.pl; do
		[ -f "$cand" ] && { SCAN="$cand"; break; }
	done
fi

[ -n "$SCAN" ] && [ -f "$SCAN" ] ||
	die "не найден build/i18n-scan.pl фида LuCI — укажите LUCI_I18N_SCAN=/путь/к/luci/build/i18n-scan.pl"

command -v perl >/dev/null || die "нужен perl"
command -v msguniq >/dev/null || die "нужен msguniq (apt-get install gettext)"

# Каталог пакета — аргумент сканера: он ищет в нём *.js/*.uc/*.ut и JSON
# menu.d/acl.d, а пути в комментариях pot получаются относительно $REPO_DIR.
cd "$REPO_DIR"
perl "$SCAN" luci-app-pppoe-bridge > "$OUT.tmp"
mv "$OUT.tmp" "$OUT"

printf '[i18n-pot] сканер: %s\n' "$SCAN"
printf '[i18n-pot] шаблон: %s (msgid: %s)\n' "$OUT" "$(grep -c '^msgid ' "$OUT")"
