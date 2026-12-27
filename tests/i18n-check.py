#!/usr/bin/env python3
# tests/i18n-check.py — проверки локализации плагина (карта S7) для T9 в
# tests/luci-app-test.sh: шаблон перевода (pot) против исходников, полнота
# переводов (ru, zh_Hans), сохранность плейсхолдеров.
#
# Запуск:
#   tests/i18n-check.py --app <каталог пакета> [--msgids <файл>]
# --msgids — список msgid, реально прошедших через _() в браузерных вкладках
# (его пишет tests/luci-views/views-test.js, шаг E): фиксирует, что каждая
# живая строка вкладок есть в шаблоне (строка не в pot = никогда не переведётся).
#
# Выход: строки "  OK  "/"  FAIL" как в остальных прогонах, последняя строка —
# "ИТОГ (i18n): проверок N, провалов M"; код возврата 1 при провалах.

import argparse
import json
import pathlib
import re
import sys


def parse_po(path):
    """{msgid: (msgstr, fuzzy)} — простые (не plural) записи po/pot."""
    entries, cur_id, cur_str, field = {}, '', '', ''
    fuzzy, obsolete, have = False, False, False

    for line in pathlib.Path(path).read_text(encoding='utf-8').split('\n'):
        if line.startswith('#,') and 'fuzzy' in line:
            fuzzy = True
            continue
        if line.startswith('#~'):
            obsolete = True
            continue

        m = re.match(r'^(msgid|msgstr)\s+"(.*)"$', line)
        if m:
            if m.group(1) == 'msgid':
                if have:
                    entries.setdefault(cur_id, (cur_str, fuzzy))
                cur_id, cur_str, field, fuzzy, have = '', '', 'id', False, True
            else:
                field = 'str'
            if field == 'id':
                cur_id += m.group(2)
            else:
                cur_str += m.group(2)
            continue

        if field and line.startswith('"') and line.rstrip().endswith('"'):
            chunk = line.strip()[1:-1]
            if field == 'id':
                cur_id += chunk
            else:
                cur_str += chunk

    if have:
        entries.setdefault(cur_id, (cur_str, fuzzy))
    if obsolete:
        entries.setdefault('#~obsolete', ('', False))

    return entries


def unescape(s):
    out, i = [], 0
    while i < len(s):
        if s[i] == '\\' and i + 1 < len(s):
            c = s[i + 1]
            out.append({'n': '\n', 't': '\t', '"': '"', '\\': '\\'}.get(c, '\\' + c))
            i += 2
        else:
            out.append(s[i]); i += 1
    return ''.join(out)


def placeholders(s):
    return sorted(re.findall(r'%[sdifJu]|%%', s))



JS_STR = r"'(?:[^'\\]|\\.)*'"
JS_CALL = re.compile(r"(?<![A-Za-z0-9_$])_\(\s*((?:" + JS_STR + r")(?:\s*\+\s*" + JS_STR + r")*)\s*\)")


def unescape_js(s):
    out, i = [], 0
    while i < len(s):
        if s[i] == '\\' and i + 1 < len(s):
            c = s[i + 1]
            out.append({'n': '\n', 't': '\t', "'": "'", '"': '"', '\\': '\\'}.get(c, '\\' + c))
            i += 2
        else:
            out.append(s[i]); i += 1
    return ''.join(out)


def js_msgids(app):
    """Все msgid из _('…') в исходниках вкладок — как их увидит прогон в браузере.

    Строка берётся целиком (конкатенация '…' + '…' склеивается), а \n и \t
    схлопываются в пробел — ровно как делает build/i18n-scan.pl
    (postprocess_pot), иначе msgid в pot и в исполняемой вкладке разошлись бы.
    """
    ids = set()
    files = [app / 'htdocs/luci-static/resources/pppoe-bridge/common.js']
    files += sorted((app / 'htdocs/luci-static/resources/view/pppoe-bridge').glob('*.js'))

    for path in files:
        src = path.read_text(encoding='utf-8')
        for m in JS_CALL.finditer(src):
            parts = re.findall(JS_STR, m.group(1))
            raw = ''.join(part[1:-1] for part in parts)
            raw = re.sub(r'\\[nt]', ' ', raw)
            raw = re.sub(r' {2,}', ' ', raw).strip()
            ids.add(unescape_js(raw))

    return ids


PASS = 0
FAIL = 0


def ok(msg):
    global PASS
    PASS += 1
    print('  \033[32mOK\033[0m   %s' % msg)


def no(msg):
    global FAIL
    FAIL += 1
    print('  \033[31mFAIL\033[0m %s' % msg)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--app', required=True)
    ap.add_argument('--msgids', default='')
    args = ap.parse_args()

    app = pathlib.Path(args.app)
    pot_path = app / 'po/templates/pppoe-bridge.pot'
    pos = {'ru': app / 'po/ru/pppoe-bridge.po',
           'zh_Hans': app / 'po/zh_Hans/pppoe-bridge.po'}

    # --- 1. файлы на месте ---------------------------------------------------
    missing = [str(p.relative_to(app)) for p in [pot_path] + list(pos.values()) if not p.is_file()]
    if missing:
        no('нет файлов перевода: %s' % ', '.join(missing))
        print('\nИТОГ (i18n): проверок %d, провалов %d' % (PASS + FAIL, FAIL))
        return 1
    ok('шаблон и переводы на месте: po/templates/pppoe-bridge.pot, po/ru, po/zh_Hans')

    pot = parse_po(pot_path)
    pot_ids = {unescape(k) for k, (v, _) in pot.items() if k and v == ''}
    if not pot_ids:
        no('pot пуст — сканер ничего не нашёл')
        print('\nИТОГ (i18n): проверок %d, провалов %d' % (PASS + FAIL, FAIL))
        return 1
    if '#~obsolete' in pot:
        no('в pot есть устаревшие (#~) записи')
    ok('pot разобран: %d строк для перевода' % len(pot_ids))

    # --- 2. пот против исходников: ни одного msgid мимо pot -----------------
    menu = json.loads((app / 'root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json').read_text(encoding='utf-8'))
    menu_titles = {spec['title'] for spec in menu.values() if 'title' in spec}
    acl = json.loads((app / 'root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json').read_text(encoding='utf-8'))
    acl_desc = {spec['description'] for spec in acl.values() if 'description' in spec}

    static = js_msgids(app)
    expected = static | menu_titles | acl_desc

    not_in_pot = sorted(expected - pot_ids)
    stale = sorted(pot_ids - expected)

    if not_in_pot:
        no('строк нет в pot (не переведутся): %d' % len(not_in_pot))
        for s in not_in_pot[:6]:
            print('       | %r' % s)
    else:
        ok('все пользовательские строки исходников (%d: вкладки + menu.d + acl.d) есть в pot' % len(expected))
    if stale:
        no('в pot есть строки, которых нет в исходниках (пот устарел): %d' % len(stale))
        for s in stale[:6]:
            print('       | %r' % s)
    else:
        ok('в pot нет лишних строк (шаблон актуален)')

    # Живые строки прогона вкладок (то, что реально прошло через _()) — не
    # больше статического набора: проверка ловит строки, собранные в рантайме.
    if args.msgids and pathlib.Path(args.msgids).is_file():
        runtime = {unescape(l) for l in pathlib.Path(args.msgids).read_text(encoding='utf-8').split('\n') if l != ''}
        extra_runtime = sorted(runtime - static)
        if extra_runtime:
            no('в прогоне вкладок строки вне статического набора _(): %d' % len(extra_runtime))
            for s in extra_runtime[:6]:
                print('       | %r' % s)
        else:
            ok('прогон вкладок прошёл через _() %d строк — все есть в исходниках и в pot' % len(runtime))
    else:
        no('нет файла msgids вкладок — сверка «строка ↔ pot» по прогону не выполнена')

    # --- 3. полнота и плейсхолдеры переводов ---------------------------------
    for lang, path in pos.items():
        tr = parse_po(path)
        ids = {unescape(k) for k, (v, _) in tr.items() if k and unescape(v) != ''}
        fuzzy = {k for k, (v, f) in tr.items() if f}
        untranslated = sorted(pot_ids - ids)
        extra = sorted(ids - pot_ids)

        if untranslated:
            no('%s: без перевода %d msgid' % (lang, len(untranslated)))
            for s in untranslated[:6]:
                print('       | %r' % s)
        else:
            ok('%s: перевод покрывает 100%% msgid (%d)' % (lang, len(pot_ids)))
        if fuzzy:
            no('%s: %d записей помечены fuzzy' % (lang, len(fuzzy)))
        else:
            ok('%s: без fuzzy-записей' % lang)
        if extra:
            no('%s: %d переводов без msgid в pot (устарел)' % (lang, len(extra)))
            for s in extra[:6]:
                print('       | %r' % s)
        else:
            ok('%s: лишних переводов нет' % lang)

        bad_ph = []
        for k, (v, _) in tr.items():
            mid, msgstr = unescape(k), unescape(v)
            if mid and msgstr and placeholders(mid) != placeholders(msgstr):
                bad_ph.append((mid, msgstr))
        if bad_ph:
            no('%s: плейсхолдеры %s не совпадают с msgid: %d' % (lang, '%s/%d', len(bad_ph)))
            for mid, msgstr in bad_ph[:4]:
                print('       | %r → %r' % (mid, msgstr))
        else:
            ok('%s: плейсхолдеры %%s/%%d во всех переводах сохранены' % lang)

    print('\nИТОГ (i18n): проверок %d, провалов %d' % (PASS + FAIL, FAIL))
    return 1 if FAIL else 0


if __name__ == '__main__':
    sys.exit(main())
