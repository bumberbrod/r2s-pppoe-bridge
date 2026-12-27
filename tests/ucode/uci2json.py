#!/usr/bin/env python3
"""UCI-файл → JSON-модель конфигурации для хостовых тестов плагина.

Модель повторяет то, что отдаёт ucode-модуль `uci` (cursor.get/foreach):

    { "<config>": { "<section>": { ".type": ..., ".name": ..., ".anonymous": bool,
                                   "<option>": "<значение>" | ["<значение>", ...] } } }

Значения разбираются по правилам libuci: значение в одинарных кавычках, кавычка
внутри значения записана как кавычка+обратный слэш+две кавычки (ровно так пишет
uci commit; тот же разбор делает движок S2 — pb_cfg_dump в common.sh).

Использование: uci2json.py <файл UCI> [<файл UCI> ...] > model.json
"""
import json
import re
import sys

SEC_RE = re.compile(r"^\s*config\s+([A-Za-z0-9_-]+)(?:\s+'([^']*)'|\s+([A-Za-z0-9_-]+))?\s*$")
OPT_RE = re.compile(r"^\s*(option|list)\s+([A-Za-z0-9_]+)(?:\s+(.*))?\s*$")


def unquote(text):
    """Снять одинарные кавычки libuci ('' внутри значения — экранированная кавычка)."""
    text = text.strip()
    if len(text) >= 2 and text[0] == "'" and text[-1] == "'":
        return text[1:-1].replace("'\\''", "'")
    return text


def parse(path, model):
    cfg_name = path.rsplit("/", 1)[-1]
    pkg = model.setdefault(cfg_name, {})
    section = None
    anon = 0

    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue

            m = SEC_RE.match(line)
            if m:
                stype = m.group(1)
                name = m.group(2) or m.group(3)
                anonymous = name is None
                if name is None:
                    name = "cfg%06x" % anon
                    anon += 1
                section = {".type": stype, ".name": name, ".anonymous": anonymous}
                pkg[name] = section
                continue

            m = OPT_RE.match(line)
            if not m or section is None:
                raise SystemExit(f"{cfg_name}: не разобрана строка: {line!r}")

            kind, key, value = m.group(1), m.group(2), unquote(m.group(3) or "")
            if kind == "list":
                section.setdefault(key, [])
                if isinstance(section[key], list):
                    section[key].append(value)
                else:
                    section[key] = [section[key], value]
            else:
                section[key] = value


def main(argv):
    model = {}
    for path in argv[1:]:
        parse(path, model)
    json.dump(model, sys.stdout, ensure_ascii=False, indent=1)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
