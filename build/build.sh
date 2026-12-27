#!/bin/bash
#
# build.sh — сборка образа OpenWrt 25.12.5 (rockchip/armv8, FriendlyARM NanoPi
# R2S) с патчем DTS (OTG в режиме device) и overlay'ем управления.
#
# Собирается sysupgrade-образ squashfs:
#   bin/targets/rockchip/armv8/openwrt-25.12.5-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz
# Результат копируется в OUT_DIR (по умолчанию build/out/) вместе с sha256.
#
# Использование:
#   build/build.sh              подготовка дерева + полная сборка
#   build/build.sh prepare      только подготовка (клон, патчи, files/, фиды, .config)
#   build/build.sh build        только make (после prepare) — сборка + артефакты
#   build/build.sh daemon       то же, что «prepare + build», но в фоне
#                               (setsid), лог — build/last-build.log
#   build/build.sh clean        снести build_dir/ исходников (следующая сборка
#                               пересоберёт ядро и пакеты с нуля)
#
# Переменные окружения:
#   BUILD_ROOT   каталог сборки (дефолт: $HOME/openwrt-r2s-build)
#   OPENWRT_TAG  тег исходников (дефолт: v25.12.5)
#   OPENWRT_REPO git-URL исходников (дефолт: https://git.openwrt.org/openwrt/openwrt.git)
#   JOBS         параллелизм make (дефолт: nproc)
#   OUT_DIR      каталог для готовых артефактов (дефолт: <repo>/build/out)
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_ROOT="${BUILD_ROOT:-$HOME/openwrt-r2s-build}"
OPENWRT_TAG="${OPENWRT_TAG:-v25.12.5}"
OPENWRT_REPO="${OPENWRT_REPO:-https://git.openwrt.org/openwrt/openwrt.git}"
JOBS="${JOBS:-$(nproc)}"
OUT_DIR="${OUT_DIR:-$REPO_DIR/build/out}"

SRC="$BUILD_ROOT/openwrt"
LOG="$REPO_DIR/build/last-build.log"
TARGET_DIR="target/linux/rockchip"
PATCH_DIR="$SRC/$TARGET_DIR/patches-6.12"
DEVICE=friendlyarm_nanopi-r2s

log() { printf '[build.sh] %s\n' "$*"; }
die() { printf '[build.sh] ОШИБКА: %s\n' "$*" >&2; exit 1; }

# --- предварительные требования хост-системы --------------------------------
check_prereq() {
	local missing="" c
	for c in git make gcc g++ gawk patch diff unzip gzip tar rsync wget \
		cc curl python3 file install swig; do
		command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
	done
	# проверки, которые делает и сам buildroot (make prereq)
	python3 -c "import elftools" >/dev/null 2>&1 ||
		missing="$missing python3-pyelftools"
	[ -z "$missing" ] || die "нет обязательных программ:$missing (apt-get install ...)"
	case "$BUILD_ROOT$REPO_DIR" in
		*\ *|*$'\t'*) die "путь содержит пробел/табуляцию — OpenWrt так не собирается: $BUILD_ROOT" ;;
	esac
}

# --- 1. исходники -----------------------------------------------------------
fetch_sources() {
	if [ -d "$SRC/.git" ]; then
		log "исходники уже есть: $SRC — переключаю на $OPENWRT_TAG"
		git -C "$SRC" fetch --depth 1 origin "refs/tags/$OPENWRT_TAG:refs/tags/$OPENWRT_TAG" ||
			git -C "$SRC" fetch --tags origin
		git -C "$SRC" checkout -f "$OPENWRT_TAG"
		# NB: git clean здесь намеренно не вызывается — он снёс бы feeds/,
		# dl/, staging_dir/ (гигабайты уже скачанного). Трекнутые файлы
		# возвращает checkout -f, наш патч перезаписывается поверх.
	else
		log "клон $OPENWRT_REPO ($OPENWRT_TAG) → $SRC"
		mkdir -p "$BUILD_ROOT"
		git clone --branch "$OPENWRT_TAG" --depth 1 "$OPENWRT_REPO" "$SRC"
	fi
	git -C "$SRC" describe --tags --always
}

# --- 2. наш DTS-патч и overlay ----------------------------------------------
apply_local_changes() {
	log "патчи DTS → $PATCH_DIR"
	[ -d "$PATCH_DIR" ] || die "нет каталога патчей $PATCH_DIR"
	local p
	for p in "$REPO_DIR"/build/patches/*.patch; do
		[ -e "$p" ] || die "нет ни одного патча в build/patches/"
		# 900-* — наши локальные патчи; снимаем копию, чтобы патч применялся
		# ровно один раз и повторный запуск скрипта не накапливал дубликаты
		install -m 0644 "$p" "$PATCH_DIR/$(basename "$p")"
		log "  + $(basename "$p")"
	done

	log "overlay files/ → $SRC/files/"
	command -v rsync >/dev/null || die "нужен rsync"
	mkdir -p "$SRC/files"
	rsync -a --delete "$REPO_DIR/files/" "$SRC/files/"

	# Пакет LuCI-приложения (карта S3). Ложим его локальным пакетом дерева
	# ($SRC/package/<имя>): сканер сборки обходит package/ с разыменованием
	# симлинков (include/scan.mk: find -L), поэтому отдельный фид не нужен, а
	# сам пакет luci.mk берёт из фида LuCI (feeds/luci). rsync --delete убирает
	# штампы .prepared/.built — иначе правка вкладок не попала бы в пересборку.
	local app
	# shellcheck disable=SC2043  # список локальных пакетов: сейчас один, будет больше
	for app in luci-app-pppoe-bridge; do
		[ -d "$REPO_DIR/$app" ] || die "нет каталога пакета $REPO_DIR/$app"
		log "пакет $app → $SRC/package/$app/"
		mkdir -p "$SRC/package/$app"
		rsync -a --delete "$REPO_DIR/$app/" "$SRC/package/$app/"
	done
}

# --- 3. фиды и .config ------------------------------------------------------
prepare_config() {
	log "фиды: update + install"
	(cd "$SRC" && ./scripts/feeds update -a && ./scripts/feeds install -a)

	log "конфиг: build/config.seed → $SRC/.config"
	cp "$REPO_DIR/build/config.seed" "$SRC/.config"
	(cd "$SRC" && make defconfig)

	# defconfig молча выбрасывает неизвестные символы — сверяем, что все
	# критичные для управления пакеты реально попали в конфиг
	local sym
	for sym in \
		CONFIG_TARGET_rockchip_armv8_DEVICE_${DEVICE} \
		CONFIG_PACKAGE_kmod-usb-gadget-eth \
		CONFIG_PACKAGE_kmod-usb-gadget-ncm \
		CONFIG_PACKAGE_kmod-usb-gadget-serial \
		CONFIG_PACKAGE_kmod-usb-lib-composite \
		CONFIG_PACKAGE_kmod-usb-dwc2 \
		CONFIG_PACKAGE_uhttpd \
		CONFIG_PACKAGE_luci \
		CONFIG_PACKAGE_luci-ssl \
		CONFIG_PACKAGE_luci-app-pppoe-bridge \
		CONFIG_LUCI_LANG_ru \
		CONFIG_LUCI_LANG_zh_Hans \
		CONFIG_PACKAGE_luci-i18n-pppoe-bridge-ru \
		CONFIG_PACKAGE_luci-i18n-pppoe-bridge-zh-cn \
		CONFIG_PACKAGE_luci-i18n-base-ru \
		CONFIG_PACKAGE_luci-i18n-base-zh-cn \
		CONFIG_PACKAGE_ip-full \
		CONFIG_PACKAGE_rp-pppoe-common \
		CONFIG_PACKAGE_rp-pppoe-relay \
		CONFIG_PACKAGE_kmod-macvlan \
		CONFIG_PACKAGE_kmod-mt7601u \
		CONFIG_PACKAGE_mt7601u-firmware \
		CONFIG_PACKAGE_kmod-rtl8xxxu \
		CONFIG_PACKAGE_rtl8188eu-firmware \
		CONFIG_PACKAGE_rtl8188fu-firmware \
		CONFIG_PACKAGE_rtl8192eu-firmware \
		CONFIG_PACKAGE_kmod-ath9k-htc \
		CONFIG_PACKAGE_ath9k-htc-firmware \
		CONFIG_PACKAGE_wifi-scripts \
		CONFIG_PACKAGE_wpad-mini \
		CONFIG_PACKAGE_kmod-usb-storage \
		CONFIG_PACKAGE_usb-modeswitch \
		CONFIG_PACKAGE_kmod-fs-vfat \
		CONFIG_PACKAGE_block-mount; do
		grep -q "^${sym}=y" "$SRC/.config" || die "в .config отсутствует ${sym}=y"
	done
	log "конфиг готов, все обязательные пакеты на месте"
}

# --- 4. сборка --------------------------------------------------------------
build_image() {
	log "make -j$JOBS download"
	(cd "$SRC" && make -j"$JOBS" download)
	log "make -j$JOBS (сборка образа; это долго — часы)"
	(cd "$SRC" && make -j"$JOBS")
	collect_artifacts
}

collect_artifacts() {
	local bdir="$SRC/bin/targets/rockchip/armv8" img rel
	mkdir -p "$OUT_DIR"
	img="$(ls -1 "$bdir"/openwrt-*-${DEVICE}-squashfs-sysupgrade.img.gz 2>/dev/null | head -1 || true)"
	[ -n "$img" ] || die "не найден sysupgrade-образ в $bdir"
	cp -f "$img" "$OUT_DIR/"
	# контрольные суммы на все файлы устройства (kernel/rootfs/sysupgrade)
	(cd "$bdir" && sha256sum openwrt-*-"$DEVICE"*.img* 2>/dev/null) > "$OUT_DIR/sha256sums.txt"
	# Релизное имя (карта S5): штатное имя OpenWrt версии в себе не несёт —
	# кладём ту же сборку второй копией под стабильным именем с версией и
	# назначением, чтобы артефакт на приёмке не путался с чужими сборками.
	# Расширение .gz обязано остаться последним: на него смотрят sysupgrade/gunzip.
	rel="$OUT_DIR/openwrt-${OPENWRT_TAG#v}-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz"
	cp -f "$img" "$rel"
	(cd "$OUT_DIR" && sha256sum "$(basename "$rel")" >> sha256sums.txt)
	log "готово: $OUT_DIR/$(basename "$img")"
	log "релизная копия: $rel"
	cat "$OUT_DIR/sha256sums.txt"
}

# --- режимы -----------------------------------------------------------------
case "${1:-all}" in
	prepare)
		check_prereq; fetch_sources; apply_local_changes; prepare_config
		log "подготовка завершена: $SRC"
		;;
	build)
		[ -d "$SRC" ] || die "нет дерева исходников $SRC — сначала: build.sh prepare"
		check_prereq; build_image
		;;
	clean)
		[ -d "$SRC" ] || die "нет дерева исходников $SRC"
		log "make clean в $SRC (build_dir/ удалён)"
		(cd "$SRC" && make clean)
		;;
	daemon)
		# Фоновый запуск: полный цикл, лог — build/last-build.log
		: > "$LOG"
		setsid bash "$0" all >>"$LOG" 2>&1 < /dev/null &
		log "сборка запущена в фоне, лог: $LOG"
		exit 0
		;;
	all)
		check_prereq; fetch_sources; apply_local_changes; prepare_config; build_image
		;;
	*)
		sed -n '2,30p' "$0"; exit 1
		;;
esac
