#!/usr/bin/env python3
"""PPPoE-эмулятор для стенда односторонности релея (tests/relay-wan-netns-test.sh).

Работает на AF_PACKET — теми же сокетами, что и pppoe-relay (discovery 0x8863,
session 0x8864), поэтому поведение фильтров проверяется на живом ядре, а не на
моках. pppd не нужен: «сессия поднимается» = обмен discovery-кадрами
PADI→PADO→PADR→PADS плюс проверка доставки session-кадров в обе стороны (BRAS
эхо-ит полезную нагрузку).

Режимы:
  bras    <dev> [--seconds N]              — эмулятор BRAS (AC) на сегменте
  client  <dev> --label L [--seconds N]    — эмулятор PPPoE-клиента
  monitor <dev> [--seconds N] [--tag T]    — пассивный лог PPPoE-кадров
  inject  <dev> --dst MAC [--src MAC] --code PADO|PADS [--rsid-ifindex N]
          [--rsid-mac MAC] [--payload HEX]  — кадр «чужого» AC (для проверки,
          что релей не тащит чужое в LAN: тег Relay-Session-Id с нашим ifIndex)

Вывод: строки 'RESULT <label> <метрика> <значение>' и 'MON ...' — их читает
вызывающий скрипт.
"""
import argparse
import os
import socket
import struct
import sys
import time

ETH_PPPOE_DISC = 0x8863
ETH_PPPOE_SESS = 0x8864
BCAST = b"\xff" * 6

CODE_PADI = 0x09
CODE_PADO = 0x07
CODE_PADR = 0x19
CODE_PADS = 0x65
CODE_PADT = 0xA7
CODE_SESS = 0x00

TAG_EOL = 0x0000
TAG_SVC = 0x0101
TAG_ACNAME = 0x0102
TAG_HOSTUNIQ = 0x0103
TAG_RSID = 0x0110
TAG_GENERR = 0x0203

CODENAME = {CODE_PADI: "PADI", CODE_PADO: "PADO", CODE_PADR: "PADR",
            CODE_PADS: "PADS", CODE_PADT: "PADT", CODE_SESS: "SESS"}
CODES = {"PADI": CODE_PADI, "PADO": CODE_PADO, "PADR": CODE_PADR,
         "PADS": CODE_PADS, "PADT": CODE_PADT, "SESS": CODE_SESS}
MY_RELAY_TAG_LEN = 10  # sizeof(int) + ETH_ALEN — как в rp-pppoe relay.c:72


def mac_bytes(text):
    return bytes.fromhex(text.replace(":", "").replace("-", ""))


def mac_of(dev):
    with open("/sys/class/net/%s/address" % dev, encoding="ascii") as fh:
        return mac_bytes(fh.read().strip())


def fmt(mac):
    return ":".join("%02x" % b for b in mac)


def sock_open(dev, ethertype, timeout=0.2):
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ethertype))
    sock.bind((dev, 0))
    sock.settimeout(timeout)
    return sock


def build(dst, src, ethertype, code, session, body):
    return (dst + src + struct.pack("!H", ethertype) + bytes([0x11, code]) +
            struct.pack("!HH", session, len(body)) + body)


def tags_body(*tags):
    return b"".join(struct.pack("!HH", t, len(v)) + v for t, v in tags)


def parse(frame):
    if len(frame) < 20:
        return None
    out = {
        "dst": frame[:6], "src": frame[6:12],
        "ethertype": struct.unpack("!H", frame[12:14])[0],
        "ver": frame[14], "code": frame[15],
        "session": struct.unpack("!H", frame[16:18])[0],
        "tags": {}, "payload": b"",
    }
    length = struct.unpack("!H", frame[18:20])[0]
    pos, end = 20, min(len(frame), 20 + length)
    if out["ethertype"] == ETH_PPPOE_SESS:
        out["payload"] = frame[20:end]
        return out
    while pos + 4 <= end:
        tag_type, tag_len = struct.unpack("!HH", frame[pos:pos + 4])
        val = frame[pos + 4:pos + 4 + tag_len]
        if tag_type not in out["tags"]:
            out["tags"][tag_type] = val
        pos += 4 + tag_len
        if tag_type == TAG_EOL:
            break
    return out


def brief(fr):
    name = CODENAME.get(fr["code"], "code0x%02x" % fr["code"])
    extra = ""
    if fr["payload"]:
        extra = " payload=%r" % fr["payload"][:24]
    if TAG_RSID in fr["tags"]:
        extra += " rsid=%s" % fmt(fr["tags"][TAG_RSID])
    return "%s src=%s dst=%s sid=%d%s" % (
        name, fmt(fr["src"]), fmt(fr["dst"]), fr["session"], extra)


# ---------------------------------------------------------------- BRAS (AC)
def mode_bras(dev, seconds):
    mymac = mac_of(dev)
    disc = sock_open(dev, ETH_PPPOE_DISC)
    sess = sock_open(dev, ETH_PPPOE_SESS)
    sessions = {}
    next_sid = 0x100
    print("BRAS up dev=%s mac=%s" % (dev, fmt(mymac)), flush=True)
    deadline = time.time() + seconds
    while time.time() < deadline:
        for sock, ethertype in ((disc, ETH_PPPOE_DISC), (sess, ETH_PPPOE_SESS)):
            try:
                frame = sock.recv(2048)
            except socket.timeout:
                continue
            fr = parse(frame)
            if fr is None or fr["ver"] != 0x11:
                continue
            if ethertype == ETH_PPPOE_SESS:
                # эхо session-кадров: сессия должна быть уже поднята (PADS)
                if fr["dst"] != mymac or (fr["src"], fr["session"]) not in sessions:
                    continue
                sock.send(build(fr["src"], mymac, ETH_PPPOE_SESS, CODE_SESS,
                                fr["session"], b"PONG:" + fr["payload"]))
                print("BRAS echo %s" % brief(fr), flush=True)
                continue
            if fr["code"] == CODE_PADI:
                tags = [(TAG_SVC, fr["tags"].get(TAG_SVC, b"")), (TAG_ACNAME, b"sim-bras")]
                if TAG_HOSTUNIQ in fr["tags"]:
                    tags.append((TAG_HOSTUNIQ, fr["tags"][TAG_HOSTUNIQ]))
                # тег релея AC эхо-ит (так делает и pppoe-server, pppoe-server.c:760)
                if TAG_RSID in fr["tags"]:
                    tags.append((TAG_RSID, fr["tags"][TAG_RSID]))
                sock.send(build(fr["src"], mymac, ETH_PPPOE_DISC, CODE_PADO, 0,
                                tags_body(*tags)))
                print("BRAS PADO->%s %s" % (fmt(fr["src"]), brief(fr)), flush=True)
            elif fr["code"] == CODE_PADR:
                sid = next_sid
                next_sid += 1
                sessions[(fr["src"], sid)] = True
                tags = [(TAG_SVC, fr["tags"].get(TAG_SVC, b"")), (TAG_ACNAME, b"sim-bras")]
                if TAG_HOSTUNIQ in fr["tags"]:
                    tags.append((TAG_HOSTUNIQ, fr["tags"][TAG_HOSTUNIQ]))
                if TAG_RSID in fr["tags"]:
                    tags.append((TAG_RSID, fr["tags"][TAG_RSID]))
                sock.send(build(fr["src"], mymac, ETH_PPPOE_DISC, CODE_PADS, sid,
                                tags_body(*tags)))
                print("BRAS PADS sid=%d ->%s" % (sid, fmt(fr["src"])), flush=True)
            elif fr["code"] == CODE_PADT:
                sessions.pop((fr["src"], fr["session"]), None)
                print("BRAS PADT %s" % brief(fr), flush=True)
    print("BRAS stop", flush=True)


# ------------------------------------------------------------------- клиент
def mode_client(dev, label, seconds):
    mymac = mac_of(dev)
    disc = sock_open(dev, ETH_PPPOE_DISC)
    sess = sock_open(dev, ETH_PPPOE_SESS)
    hostuniq = os.urandom(4)
    deadline = time.time() + seconds

    def wait_disc(pred):
        while time.time() < deadline:
            try:
                frame = disc.recv(2048)
            except socket.timeout:
                continue
            fr = parse(frame)
            if fr and fr["dst"] == mymac and pred(fr):
                return fr
        return None

    padi = build(BCAST, mymac, ETH_PPPOE_DISC, CODE_PADI, 0,
                 tags_body((TAG_SVC, b""), (TAG_HOSTUNIQ, hostuniq)))
    pado = None
    for _ in range(3):
        disc.send(padi)
        print("%s PADI sent" % label, flush=True)
        pado = wait_disc(lambda fr: fr["code"] == CODE_PADO)
        if pado:
            break
    if not pado:
        print("RESULT %s session no-pado" % label, flush=True)
        return
    print("%s PADO %s" % (label, brief(pado)), flush=True)
    tags = [(TAG_SVC, pado["tags"].get(TAG_SVC, b"")), (TAG_HOSTUNIQ, hostuniq)]
    if TAG_RSID in pado["tags"]:
        tags.append((TAG_RSID, pado["tags"][TAG_RSID]))
    pads = None
    for _ in range(3):
        disc.send(build(pado["src"], mymac, ETH_PPPOE_DISC, CODE_PADR, 0, tags_body(*tags)))
        print("%s PADR sent" % label, flush=True)
        pads = wait_disc(lambda fr: fr["code"] == CODE_PADS)
        if pads:
            break
    if not pads:
        print("RESULT %s session no-pads" % label, flush=True)
        return
    if pads["session"] == 0:
        print("RESULT %s session error-pads err=%r" % (
            label, pads["tags"].get(TAG_GENERR, b"")), flush=True)
        return
    sid = pads["session"]
    print("RESULT %s session up sid=%d ac=%s" % (label, sid, fmt(pads["src"])), flush=True)

    payload = ("PING:%s" % label).encode()
    for _ in range(3):
        sess.send(build(pads["src"], mymac, ETH_PPPOE_SESS, CODE_SESS, sid, payload))
        print("%s SESS sent %r" % (label, payload), flush=True)
        end = time.time() + 1.0
        while time.time() < end:
            try:
                frame = sess.recv(2048)
            except socket.timeout:
                continue
            fr = parse(frame)
            if fr and fr["dst"] == mymac and fr["code"] == CODE_SESS:
                if fr["src"] == pads["src"] and fr["payload"].startswith(b"PONG:"):
                    print("RESULT %s data %s" % (label, fr["payload"].decode(errors="replace")), flush=True)
                    return
        # эхо не пришло — повтор
    print("RESULT %s data no-reply" % label, flush=True)


# ------------------------------------------------------------------ монитор
def mode_monitor(dev, seconds, tag):
    disc = sock_open(dev, ETH_PPPOE_DISC)
    sess = sock_open(dev, ETH_PPPOE_SESS)
    print("MON start dev=%s tag=%s" % (dev, tag), flush=True)
    deadline = time.time() + seconds
    while time.time() < deadline:
        for sock in (disc, sess):
            try:
                frame = sock.recv(2048)
            except socket.timeout:
                continue
            fr = parse(frame)
            if fr:
                print("MON %.3f %s %s" % (time.time(), tag, brief(fr)), flush=True)


# ------------------------------------------- «чужой» AC: кадр с тегом релея
def mode_inject(dev, dst, src, code, rsid_ifindex, rsid_mac, payload_hex):
    mymac = mac_of(dev) if src is None else mac_bytes(src)
    tx = sock_open(dev, 0x0003)
    tags = [(TAG_SVC, b""), (TAG_ACNAME, b"foreign-ac")]
    if rsid_ifindex is not None and rsid_mac is not None:
        # payload тега Relay-Session-Id: ifIndex (int, как в relay.c) + MAC
        tags.append((TAG_RSID, struct.pack("<i", rsid_ifindex) + mac_bytes(rsid_mac)))
    frame = build(mac_bytes(dst), mymac, ETH_PPPOE_DISC, CODES[code], 0, tags_body(*tags))
    if payload_hex:
        frame = (mac_bytes(dst) + mymac + struct.pack("!H", ETH_PPPOE_DISC) +
                 bytes([0x11, CODES[code]]) + struct.pack("!HH", 0, 0) +
                 bytes.fromhex(payload_hex))
    tx.send(frame)
    print("INJECT %s -> dst=%s src=%s (тег RSID ifindex=%s mac=%s, %d байт)" % (
        code, dst, fmt(mymac), rsid_ifindex, rsid_mac, len(frame)), flush=True)


# ------------------------------------- проба «слепоты» сокета, как у релея
def mode_probe(dev, peer, wan_mac, seconds):
    """Сокет на dev связан так же, как у pppoe-relay: только свои ethertype.
    Шлём кадры с peer (сторона сегмента) и печатаем, что дошло до сокета."""
    mymac = mac_bytes(wan_mac) if wan_mac else mac_of(dev)
    alien = mac_bytes("02:00:00:00:be:ef")
    alien2 = mac_bytes("02:00:00:00:be:f0")
    disc = sock_open(dev, ETH_PPPOE_DISC)
    sess = sock_open(dev, ETH_PPPOE_SESS)
    ip = sock_open(dev, 0x0800)
    tx = sock_open(peer, 0x0003)
    for sock in (disc, sess, ip):
        try:
            while True:
                sock.recv(2048)
        except socket.timeout:
            pass
    cases = (
        ("alien-padi-broadcast", disc, alien, BCAST, ETH_PPPOE_DISC),
        ("alien-pado-unicast", disc, alien, alien2, ETH_PPPOE_DISC),
        ("alien-sess-to-alien", sess, alien, alien2, ETH_PPPOE_SESS),
        ("to-us-pado", disc, alien, mymac, ETH_PPPOE_DISC),
        ("to-us-sess", sess, alien, mymac, ETH_PPPOE_SESS),
        ("ipv4-broadcast", ip, alien, BCAST, 0x0800),
    )
    deadline = time.time() + seconds
    for name, sock, src, dst, ethertype in cases:
        if ethertype == 0x0800:
            frame = dst + src + struct.pack("!H", 0x0800) + b"\x45\x00\x00\x14" + b"\x00" * 16
        else:
            frame = build(dst, src, ethertype, CODE_PADI, 0, tags_body((TAG_SVC, b"")))
        tx.send(frame)
        got = False
        end = time.time() + 0.5
        while time.time() < end and time.time() < deadline:
            try:
                sock.recv(2048)
                got = True
            except socket.timeout:
                break
        print("RESULT probe %s %s" % (name, "recv" if got else "drop"), flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", choices=("bras", "client", "monitor", "inject", "probe"))
    ap.add_argument("dev")
    ap.add_argument("--label", default="?")
    ap.add_argument("--seconds", type=float, default=20.0)
    ap.add_argument("--tag", default="-")
    ap.add_argument("--dst", default=None)
    ap.add_argument("--src", default=None)
    ap.add_argument("--wan-mac", default=None)
    ap.add_argument("--code", default="PADO")
    ap.add_argument("--rsid-ifindex", type=int, default=None)
    ap.add_argument("--rsid-mac", default=None)
    ap.add_argument("--payload", default=None)
    args = ap.parse_args()
    if args.mode == "bras":
        mode_bras(args.dev, args.seconds)
    elif args.mode == "client":
        mode_client(args.dev, args.label, args.seconds)
    elif args.mode == "monitor":
        mode_monitor(args.dev, args.seconds, args.tag)
    elif args.mode == "probe":
        mode_probe(args.dev, args.src, args.wan_mac, args.seconds)
    else:
        mode_inject(args.dev, args.dst, args.src, args.code,
                    args.rsid_ifindex, args.rsid_mac, args.payload)


if __name__ == "__main__":
    main()
