#!/usr/bin/env python3
"""Мок внешних команд для прогона логики движка pppoe-bridge на хосте.

Реализует минимально нужную часть семантики uci / ip / nft / jsonfilter,
чтобы tests/pppoe-engine-test.sh мог проверять НАСТОЯЩУЮ логику библиотеки
(/usr/lib/pppoe-bridge/common.sh) без железа: состояния (правила, адреса,
маршруты, соседи, UCI-файлы) живут в файлах и сохраняются между вызовами,
поэтому повторные вызовы скриптов проверяются на дубли и идемпотентность.

Окружение:
  PB_MOCK_ROOT   — каталог фикстуры (в нём etc/config/network и т.п.)
  PB_MOCK_STATE  — файл состояния ip/nft (JSON)

Использование: mockctl.py uci|ip|nft|jsonfilter <аргументы...>
"""
import json
import os
import re
import sys

ROOT = os.environ.get("PB_MOCK_ROOT", ".")
STATE = os.environ.get("PB_MOCK_STATE", os.path.join(ROOT, "state.json"))


# ---------------------------------------------------------------- uci -------
# Экранирование значений — как в libuci: значение пишется в одинарных кавычках,
# а кавычка ВНУТРИ значения — последовательностью ' \ ' ' (четыре символа).
Q = "'"
ESC = "'\\''"


def uci_unquote(raw):
    """Разбор значения UCI (правила libuci).

    Значение либо обрамлено одинарными кавычками (внутри них кавычка записана
    как '\\''), либо не обрамлено — тогда берётся как есть.
    """
    raw = raw.strip()
    if not raw.startswith(Q):
        return raw
    out = []
    i = 1
    n = len(raw)
    while i < n:
        if raw.startswith(ESC, i):
            out.append(Q)
            i += len(ESC)
            continue
        if raw[i] == Q:
            break
        out.append(raw[i])
        i += 1
    return "".join(out)


def uci_quote(value):
    """Значение в том виде, в каком его пишет `uci commit` (одна строка файла)."""
    return Q + value.replace(Q, ESC) + Q


def uci_parse(text):
    """UCI → [{'type','name','opts':[[key, value, 'option'|'list']]}]. """
    sections = []
    cur = None
    anon = 0
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        m = re.match(r"^\s*config\s+([A-Za-z0-9_-]+)\s*(.*)$", line)
        if m:
            anon += 1
            rest = m.group(2).strip()
            name = uci_unquote(rest) if rest else "cfg%04x" % anon
            cur = {"type": m.group(1), "name": name, "opts": []}
            sections.append(cur)
            continue
        m = re.match(r"^\s*(option|list)\s+([A-Za-z0-9_]+)\s+(.*)$", line)
        if m and cur is not None:
            cur["opts"].append([m.group(2), uci_unquote(m.group(3)), m.group(1)])
    return sections


def uci_dump(sections):
    out = []
    for s in sections:
        out.append("config %s %s" % (s["type"], uci_quote(s["name"])))
        for key, value, kind in s["opts"]:
            out.append("\t%s %s %s" % (kind, key, uci_quote(value)))
    return "\n".join(out) + ("\n" if out else "")


def uci_path(name):
    return os.path.join(ROOT, "etc", "config", name)


def uci_load(name):
    path = uci_path(name)
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as fh:
        return uci_parse(fh.read())


def uci_save(name, sections):
    with open(uci_path(name), "w", encoding="utf-8") as fh:
        fh.write(uci_dump(sections))


def uci_find(sections, sec):
    for s in sections:
        if s["name"] == sec:
            return s
    return None


def uci_get_value(section, opt):
    for key, value, _kind in section["opts"]:
        if key == opt:
            return value
    return None


def cmd_uci(args):
    quiet = False
    while args and args[0] == "-q":
        quiet = True
        args.pop(0)
    if not args:
        return 1
    op = args[0]
    arg = args[1] if len(args) > 1 else ""

    if op == "get":
        if "." not in arg:
            return 1
        cfg, rest = arg.split(".", 1)
        sections = uci_load(cfg)
        if "." in rest:
            sec, opt = rest.split(".", 1)
            s = uci_find(sections, sec)
            if s is None:
                return 1
            value = uci_get_value(s, opt)
            if value is None:
                return 1
            print(value)
            return 0
        s = uci_find(sections, rest)
        if s is None:
            return 1
        print(s["type"])
        return 0

    if op == "show":
        cfg = arg
        sections = uci_load(cfg)
        for s in sections:
            print("%s.%s=%s" % (cfg, s["name"], uci_quote(s["type"])))
            for key, value, kind in s["opts"]:
                if kind == "list":
                    # как реальный uci: каждый элемент списка — своей кавычкой
                    shown = " ".join(uci_quote(v) for v in value.split(" "))
                else:
                    shown = uci_quote(value)
                print("%s.%s.%s=%s" % (cfg, s["name"], key, shown))
        return 0

    if op == "set":
        if "=" not in arg:
            return 1
        key, value = arg.split("=", 1)
        if "." not in key:
            return 1
        cfg, rest = key.split(".", 1)
        sections = uci_load(cfg)
        if "." in rest:
            sec, opt = rest.split(".", 1)
            s = uci_find(sections, sec)
            if s is None:
                return 1
            for entry in s["opts"]:
                if entry[0] == opt:
                    entry[1] = value
                    entry[2] = "option"
                    break
            else:
                s["opts"].append([opt, value, "option"])
        else:
            if uci_find(sections, rest) is not None:
                return 1
            sections.append({"type": value, "name": rest, "opts": []})
        uci_save(cfg, sections)
        return 0

    if op == "delete":
        if "." not in arg:
            return 1
        cfg, rest = arg.split(".", 1)
        sections = uci_load(cfg)
        if "." in rest:
            sec, opt = rest.split(".", 1)
            s = uci_find(sections, sec)
            if s is None:
                return 1
            before = len(s["opts"])
            s["opts"] = [e for e in s["opts"] if e[0] != opt]
            if len(s["opts"]) == before:
                return 1
        else:
            if uci_find(sections, rest) is None:
                return 1
            sections = [s for s in sections if s["name"] != rest]
        uci_save(cfg, sections)
        return 0

    if op == "add_list":
        if "=" not in arg:
            return 1
        key, value = arg.split("=", 1)
        cfg, rest = key.split(".", 1)
        sec, opt = rest.split(".", 1)
        sections = uci_load(cfg)
        s = uci_find(sections, sec)
        if s is None:
            return 1
        for entry in s["opts"]:
            if entry[0] == opt:
                if entry[2] == "list":
                    entry[1] = entry[1] + " " + value
                else:
                    entry[1] = entry[1] + " " + value
                    entry[2] = "list"
                uci_save(cfg, sections)
                return 0
        s["opts"].append([opt, value, "list"])
        uci_save(cfg, sections)
        return 0

    if op == "commit":
        return 0

    if op == "changes":
        return 0

    if not quiet:
        sys.stderr.write("mock-uci: неизвестная операция %s\n" % op)
    return 1


# ----------------------------------------------------------------- ip -------
def state_load():
    if os.path.exists(STATE):
        with open(STATE, encoding="utf-8") as fh:
            return json.load(fh)
    return {"addr": {}, "rules": [], "routes": {}, "neigh": {}, "calls": []}


def state_save(st):
    with open(STATE, "w", encoding="utf-8") as fh:
        json.dump(st, fh, indent=1, sort_keys=True)


def cmd_ip(args):
    st = state_load()
    args = [a for a in args if a not in ("-4", "-6", "-o", "-br", "-brief")]
    if not args:
        return 1
    if args[0] == "addr":
        if len(args) >= 3 and args[1] == "flush" and args[2] == "dev":
            st["addr"].pop(args[3], None)
            state_save(st)
            return 0
        if len(args) >= 4 and args[1] in ("replace", "add"):
            addr, dev = args[2], args[4]
            lst = st["addr"].setdefault(dev, [])
            if addr not in lst:
                lst.append(addr)
            state_save(st)
            return 0
        if len(args) >= 4 and args[1] == "del":
            addr, dev = args[2], args[4]
            lst = st["addr"].get(dev, [])
            if addr in lst:
                lst.remove(addr)
                state_save(st)
                return 0
            return 1
        if len(args) >= 3 and args[1] == "show":
            dev = args[3] if len(args) > 3 else None
            for d, addrs in st["addr"].items():
                if dev and d != dev:
                    continue
                for a in addrs:
                    print("%s    inet %s" % (d, a))
            return 0
        return 1
    if args[0] == "rule":
        if len(args) >= 2 and args[1] == "del":
            # как реальный `ip rule del`: удаляются правила, подходящие под ВСЕ
            # заданные селекторы (from/table/pref). Раньше здесь сравнивалось
            # r["src"] != args[2] (args[2] == "from"), поэтому удаление по from
            # было no-op (Ф11 ревью t_f110959e).
            sel = {}
            rest = args[2:]
            for i, a in enumerate(rest):
                if a == "from":
                    sel["src"] = rest[i + 1]
                elif a == "table":
                    sel["table"] = int(rest[i + 1])
                elif a == "pref":
                    sel["pref"] = int(rest[i + 1])
            if not sel:
                return 1
            before = len(st["rules"])
            st["rules"] = [r for r in st["rules"]
                           if not all(r.get(k) == v for k, v in sel.items())]
            if len(st["rules"]) == before:
                return 1        # как настоящий ip: «RTNETLINK answers: No such process»
            state_save(st)
            return 0
        if len(args) >= 2 and args[1] == "add":
            rule = {}
            rest = args[2:]
            for i, a in enumerate(rest):
                if a == "from":
                    rule["src"] = rest[i + 1]
                elif a == "table":
                    rule["table"] = int(rest[i + 1])
                elif a == "pref":
                    rule["pref"] = int(rest[i + 1])
            rule = {"pref": rule.get("pref"), "src": rule.get("src"),
                    "table": rule.get("table")}
            if rule in st["rules"]:
                return 0
            st["rules"].append(rule)
            state_save(st)
            return 0
        if len(args) >= 2 and args[1] == "show":
            for r in st["rules"]:
                print("%s:\tfrom %s lookup %s" % (r["pref"], r["src"], r["table"]))
            return 0
        return 1
    if args[0] == "route":
        if len(args) >= 3 and args[1] in ("replace", "add"):
            entry = {"dst": args[2], "dev": None, "table": None}
            rest = args[3:]
            for i, a in enumerate(rest):
                if a == "dev":
                    entry["dev"] = rest[i + 1]
                elif a == "table":
                    entry["table"] = str(rest[i + 1])
            table = entry.pop("table")
            lst = st["routes"].setdefault(table, [])
            lst[:] = [e for e in lst if e["dst"] != entry["dst"]]
            lst.append(entry)
            state_save(st)
            return 0
        if len(args) >= 3 and args[1] == "del":
            dst = args[2]
            table = None
            dev = None
            rest = args[3:]
            for i, a in enumerate(rest):
                if a == "table":
                    table = str(rest[i + 1])
                elif a == "dev":
                    dev = rest[i + 1]
            if table is None:
                return 1        # как реальный ip: без таблицы маршрут не ищем
            lst = st["routes"].get(table, [])
            new = [e for e in lst
                   if not (e["dst"] == dst and (dev is None or e["dev"] == dev))]
            if len(new) == len(lst):
                return 1
            st["routes"][table] = new
            state_save(st)
            return 0
        if len(args) >= 3 and args[1] == "show":
            table = str(args[3]) if len(args) > 3 else None
            for t, lst in st["routes"].items():
                if table and t != table:
                    continue
                for e in lst:
                    print("%s dev %s table %s" % (e["dst"], e["dev"], t))
            return 0
        return 1
    if args[0] == "neigh" or args[0] == "neighbor":
        if len(args) >= 4 and args[1] == "replace":
            ip, dev, mac = args[2], None, None
            rest = args[3:]
            for i, a in enumerate(rest):
                if a == "dev":
                    dev = rest[i + 1]
                elif a == "lladdr":
                    mac = rest[i + 1]
            st["neigh"][ip] = {"dev": dev, "lladdr": mac}
            state_save(st)
            return 0
        if len(args) >= 2 and args[1] == "del":
            ip = args[2]
            if st["neigh"].pop(ip, None) is None:
                return 1
            state_save(st)
            return 0
        if len(args) >= 2 and args[1] == "show":
            for ip, e in st["neigh"].items():
                print("%s dev %s lladdr %s PERMANENT" % (ip, e["dev"], e["lladdr"]))
            return 0
        return 1
    return 1


# ---------------------------------------------------------------- nft -------
# Журнал вызовов nft (append-only): состояние ниже хранит ТОЛЬКО последний
# скрипт (упрощение мока), поэтому «таблица не была снята / правило
# переставлено» проверяется по этому журналу. Лежит рядом с файлом состояния.
NFT_LOG = os.path.join(os.path.dirname(os.path.abspath(STATE)), "nft.log")


def nft_log(args, script=None):
    try:
        with open(NFT_LOG, "a", encoding="utf-8") as fh:
            fh.write("nft %s\n" % " ".join(args))
            if script is not None:
                fh.write(script if script.endswith("\n") else script + "\n")
            fh.write("---\n")
    except OSError:
        pass


def cmd_nft(args):
    st = state_load()
    if args[:2] == ["delete", "table"]:
        nft_log(args)
        st["nft"] = ""
        state_save(st)
        return 0
    if args and args[0] == "-f":
        if args[1] == "-":
            script = sys.stdin.read()
        else:
            with open(args[1], encoding="utf-8") as fh:
                script = fh.read()
        nft_log(args, script)
        st["nft"] = script
        state_save(st)
        return 0
    if args[:2] == ["list", "ruleset"]:
        sys.stdout.write(st.get("nft") or "")
        return 0
    return 1


# ---------------------------------------------------------- jsonfilter ------
def cmd_jsonfilter(args):
    expr = None
    for i, a in enumerate(args):
        if a == "-e":
            expr = args[i + 1]
    data = json.load(sys.stdin)
    if expr is None:
        print(json.dumps(data))
        return 0
    m = re.match(r'^@\["([^"]+)"\]\[\*\]$', expr)
    if m:
        values = data.get(m.group(1), [])
        if not isinstance(values, list):
            values = [values]
        for value in values:
            print(value)
        return 0
    m = re.match(r'^@\["([^"]+)"\]\[(\d+)\]\["([^"]+)"\]$', expr)
    if m:
        try:
            print(data[m.group(1)][int(m.group(2))][m.group(3)])
            return 0
        except (KeyError, IndexError, TypeError):
            return 1
    # Одиночный ключ: @["up"], @["autostart"]. Булевы значения настоящий
    # jsonfilter печатает как %d (0/1), не как true/false — повторяем это.
    m = re.match(r'^@\["([^"]+)"\]$', expr)
    if m:
        if m.group(1) not in data:
            return 1
        value = data[m.group(1)]
        if isinstance(value, bool):
            print(1 if value else 0)
        elif isinstance(value, (dict, list)):
            print(json.dumps(value))
        else:
            print(value)
        return 0
    return 1


def main():
    if len(sys.argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    what = sys.argv[1]
    args = sys.argv[2:]
    if what == "uci":
        return cmd_uci(args)
    if what == "ip":
        return cmd_ip(args)
    if what == "nft":
        return cmd_nft(args)
    if what == "jsonfilter":
        return cmd_jsonfilter(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
