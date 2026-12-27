#
# luci-app-pppoe-bridge — веб-интерфейс R2S PPPoE Bridge (карта S3).
#
# Все файлы пакета — текстовые (JS/JSON/ucode) и одинаковы для любой
# архитектуры, поэтому PKGARCH=all и нет src/ (компилировать нечего).
#
# Пакет кладётся в дерево исходников OpenWrt как локальный (build/build.sh →
# package/luci-app-pppoe-bridge), поэтому luci.mk берётся из фида LuCI:
# он не зависит от места пакета (использует ${CURDIR}), а поиск ниже терпит
# другой путь к фиду или SDK, где фид лежит в feeds/<имя>/luci.
#
include $(TOPDIR)/rules.mk

PKG_VERSION:=1.0.0
PKG_RELEASE:=1

LUCI_TITLE:=LuCI app for the R2S PPPoE bridge (sessions, MAC bindings, status)
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-uci +ucode-mod-fs

LUCI_PKGARCH:=all

# Версия пакетов перевода (luci-i18n-pppoe-bridge-*): luci.mk берёт её из
# PKG_PO_VERSION, а его умолчание — git describe фида LuCI. Наш пакет лежит в
# дереве сборки локально (build/build.sh: package/luci-app-pppoe-bridge), git-
# тегов LuCI у него нет, поэтому умолчание даёт пустую версию и пакеты переводов
# собираются как «0» (проверено: luci-i18n-pppoe-bridge-ru-0.apk). Ставим версию
# как у самого пакета. Формат «-r<ревизия>» обязателен: apk не принимает
# PKG_PO_VERSION=$(PKG_VERSION)-$(PKG_RELEASE) (то есть «1.0.0-1») — сборка
# падает на проверке версии (`apk version -c 1.0.0-1` → rc=1, «1.0.0-r1» → 0).
PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# Лицензия исходного кода проекта — GNU GPL v2; полный текст в корне LICENSE.
PKG_LICENSE:=GPL-2.0
PKG_MAINTAINER:=bumberbrod <bumberbrod@users.noreply.github.com>

LUCI_MK:=$(firstword $(wildcard $(TOPDIR)/feeds/luci/luci.mk) \
	$(wildcard $(TOPDIR)/feeds/*/luci.mk))

ifeq ($(LUCI_MK),)
  $(error не найден luci.mk: нужен фид LuCI (feeds.conf.default: src-git luci ...), \
          выполните ./scripts/feeds update luci && ./scripts/feeds install -a)
endif

include $(LUCI_MK)

# BuildPackage вызывается внутри luci.mk. Строка ниже — не украшение: сканер
# сборки (include/scan.mk) именно текстом грепает Makefile'ы пакетов на
# «call BuildPackage» (GREP_STRING), и без неё пакет просто не попадает в
# .config (make defconfig его не увидит). Так же заканчиваются штатные
# приложения фида LuCI.
# call BuildPackage - OpenWrt buildroot signature
