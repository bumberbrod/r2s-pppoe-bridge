#!/usr/bin/env python3
"""Статическая проверка UCI-файлов overlay без uci-бинарника.

Грамматика UCI: строки-комментарии (#), пустые строки, `config <type> [name]`,
`option <name> '<value>'`, `list <name> '<value>'`. Проверяем также базовую
санитарность значений (netmask/ipaddr/mac/mode) — чтобы поймать опечатки до
сборки образа.

Использование: validate_uci.py <dir с etc/config>
"""
import ipaddress
import re
import sys
from pathlib import Path

OPT_RE = re.compile(r"^\s*(option|list)\s+([A-Za-z0-9_]+)\s+'(.*)'$")
SEC_RE = re.compile(r"^\s*config\s+([A-Za-z0-9_-]+)(?:\s+'([^']*)'|\s+([A-Za-z0-9_-]+))?$")

errors = []
parsed = {}


def validate_value(name, value, where):
    if name in ("ipaddr",):
        ipaddress.ip_address(value)
    elif name in ("netmask",):
        ipaddress.IPv4Network(f"0.0.0.0/{value}")
    elif name in ("macaddr",):
        if not re.fullmatch(r"([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}", value):
            raise ValueError("не MAC-адрес")
    elif name == "usb_mode" and value not in ("rndis", "ecm", "ncm"):
        raise ValueError("допустимо только rndis|ecm|ncm")
    elif name == "start" and not value.isdigit():
        raise ValueError("start должен быть числом (смещение от адреса сети)")
    elif name == "limit" and not value.isdigit():
        raise ValueError("limit должен быть числом (размер пула)")
    elif name == "dest_port" and not re.fullmatch(r"\d+(-\d+)?", value):
        raise ValueError("dest_port должен быть портом или диапазоном")
    elif name == "inbound_mode" and value not in ("all", "none", "ports"):
        raise ValueError("допустимо только all|none|ports")
    elif name == "addr_mode" and value not in ("net24", "net30", "strict32"):
        raise ValueError("допустимо только net24|net30|strict32")
    elif name == "inbound_port":
        m = re.fullmatch(r"(\d{1,5})(?:-(\d{1,5}))?", value)
        if not m:
            raise ValueError("порт 1..65535 или диапазон A-B")
        first = int(m.group(1))
        last = int(m.group(2) or first)
        if not 1 <= first <= last <= 65535:
            raise ValueError("порт/диапазон вне 1..65535 или начало больше конца")


for cfg in sorted(Path(sys.argv[1]).glob("*")):
    if cfg.is_dir():
        continue
    sections = []
    with cfg.open(encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            m = SEC_RE.match(line)
            if m:
                sections.append({"type": m.group(1), "name": m.group(2) or m.group(3),
                                 "opts": {}})
                continue
            m = OPT_RE.match(line)
            if m and sections:
                kind, name, value = m.group(1), m.group(2), m.group(3)
                try:
                    validate_value(name, value, f"{cfg.name}:{lineno}")
                except ValueError as exc:
                    errors.append(f"{cfg.name}:{lineno}: {name}='{value}': {exc}")
                sections[-1]["opts"].setdefault(name, []).append(value)
                continue
            errors.append(f"{cfg.name}:{lineno}: не разобрана строка: {line!r}")
    parsed[cfg.name] = sections
    # Сторож коллизии имён (живая приёмка 15.10.2026): uci падает
    # «section of different type overwrites prior section» — проверяем,
    # что одно имя не используется секциями разных типов.
    seen = {}
    for s in sections:
        if s["name"] is None:
            continue
        if s["name"] in seen and seen[s["name"]] != s["type"]:
            errors.append(f"{cfg.name}: имя '{s['name']}' занято секциями "
                          f"разных типов ({seen[s['name']]} и {s['type']}) — uci не разберёт файл")
        seen[s["name"]] = s["type"]

# --- смысловые проверки по конкретным файлам ---
net = parsed.get("network", [])
mgmt = [s for s in net if s["type"] == "interface" and s["name"] == "mgmt"]
if not mgmt:
    errors.append("network: нет секции config interface 'mgmt'")
else:
    if mgmt[0]["opts"].get("ipaddr") != ["10.67.0.1"]:
        errors.append("network: mgmt должен иметь ipaddr 10.67.0.1")
br = [s for s in net if s["type"] == "device" and s["name"] == "br_mgmt"]
if not br:
    errors.append("network: нет секции config device 'br_mgmt'")
elif "usb0" not in br[0]["opts"].get("ports", []):
    errors.append("network: в br-mgmt не добавлен порт usb0")

dh = parsed.get("dhcp", [])
scope = [s for s in dh if s["type"] == "dhcp" and s["name"] == "mgmt"]
if not scope:
    errors.append("dhcp: нет секции config dhcp 'mgmt'")
else:
    o = scope[0]["opts"]
    if o.get("start") != ["2"] or o.get("limit") != ["49"]:
        errors.append("dhcp: пул mgmt должен быть start=2 limit=49 (10.67.0.2-50)")
    if o.get("dhcp_option", []) != ["3", "6"]:
        errors.append("dhcp: на mgmt опции 3/6 должны быть пустыми (без шлюза и DNS — сегмент управления)")
for name in ("wan", "lan"):
    s = [x for x in dh if x["type"] == "dhcp" and x["name"] == name]
    if not s or s[0]["opts"].get("ignore") != ["1"]:
        errors.append(f"dhcp: DHCP-сервер на {name} должен быть выключен (ignore 1)")

fw = parsed.get("firewall", [])
ports = {v for s in fw if s["type"] == "rule"
         for v in s["opts"].get("dest_port", [])}
for need in ("22", "80", "443"):
    if need not in ports:
        errors.append(f"firewall: нет разрешения для порта {need} в зоне mgmt")
zones = {s["name"]: s for s in fw if s["type"] == "zone"}
for name in ("mgmt", "wan", "lan"):
    if name not in zones:
        errors.append(f"firewall: нет зоны {name}")
    elif zones[name]["opts"].get("forward") != ["REJECT"]:
        errors.append(f"firewall: зона {name}: forward должен быть REJECT")

# Входящие соединения к клиентам (WAN→LAN) — карта S15: движок ставит правило
# НА КАЖДУЮ ПРИВЯЗКУ с dest_ip = IP клиента (политика живёт в секции binding
# /etc/config/pppoe-bridge). Статического транзита wan→lan в образе быть не
# должно: зонный forwarding разрешал бы ЛЮБОЙ входящий трафик всем клиентам
# сразу и перекрыл бы per-binding политику (у одного 'ports 5900', у другого
# 'none'). Транзит lan→wan остаётся обязательным — без него клиент не выйдет
# наружу.
fwd = {(s["opts"].get("src", [None])[0], s["opts"].get("dest", [None])[0])
       for s in fw if s["type"] == "forwarding"}
if ("wan", "lan") in fwd:
    errors.append("firewall: статический транзит wan→lan запрещён — входящие "
                  "задаются правилами привязок (карта S15)")
if ("lan", "wan") not in fwd:
    errors.append("firewall: нет транзита lan→wan (клиент не выйдет наружу)")

db = parsed.get("dropbear", [])
if not db or db[0]["opts"].get("Interface") != ["mgmt"]:
    errors.append("dropbear: SSH должен слушать mgmt-интерфейс (option Interface 'mgmt')")

pb = parsed.get("pppoe-bridge", [])
st = [s for s in pb if s["type"] == "settings"]
if not st:
    errors.append("pppoe-bridge: нет config settings")
else:
    if st[0]["opts"].get("usb_mode") != ["ecm"]:
        errors.append("pppoe-bridge: usb_mode по умолчанию должен быть ecm (macOS не поддерживает RNDIS)")
    # Дефолт режима адресации (карта S13): net30 — клиент и шлюз соседи внутри
    # /30, соседи провайдерской /24 для клиента за шлюзом (дефект net24: ARP
    # молчит при proxy_arp=0). Сторож ловит откат дефолта к net24 в одном файле
    # из связки (конфиг/validate/views-test/JS-форма) — расхождение видно сразу.
    if st[0]["opts"].get("addr_mode") != ["net30"]:
        errors.append("pppoe-bridge: addr_mode по умолчанию должен быть net30 (карта S13)")
    # Входящие WAN→LAN — политика КАЖДОЙ привязки (карта S15): глобальной
    # настройки в поставке быть не должно, иначе образ при первом boot пишет в
    # лог предупреждение об устаревшей схеме.
    for opt in ("inbound_mode", "inbound_port"):
        if opt in st[0]["opts"]:
            errors.append(f"pppoe-bridge: settings.{opt} устарел (карта S15) — "
                          f"режим входящих задаётся у привязки")
    others = [s for s in pb if s["type"] in ("session", "binding")]
    errors.append("pppoe-bridge: session[]/binding[] должны быть пусты (только шаблоны в комментариях)"
                  ) if others else None

if errors:
    print("НАЙДЕНЫ ОШИБКИ:")
    for e in errors:
        print("  -", e)
    sys.exit(1)

print("UCI статическая проверка: OK")
for name, sections in parsed.items():
    types = {}
    for s in sections:
        types[s["type"]] = types.get(s["type"], 0) + 1
    print(f"  {name}.conf: " + ", ".join(f"{t}×{n}" for t, n in sorted(types.items())))
