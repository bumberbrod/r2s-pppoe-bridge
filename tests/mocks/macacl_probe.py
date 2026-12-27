#!/usr/bin/env python3
"""Проба поведения ACL релея (тест tests/relay-netns-test.sh).

Моделирует стороны pppoe-relay на живом ядре: слушатель — AF_PACKET-сокеты,
привязанные к мосту (так релей читает кадры, доставленные мосту локально:
адресованные его MAC, то есть клиенту, и широковещательные PADI); отправитель —
сокет на порту моста (клиент за клиентским мостом).

Фазы:
  base — кадры чужого MAC доходят до локальных сокетов (до правил);
  acl  — с правилом bridge/input: чужой MAC отсечён, разрешённые проходят,
         прочие ethertype не задеты.

Использование: python3 macacl_probe.py <мост> <порт> <base|acl>
Вывод: строки 'RESULT <имя> <recv|drop>' (их проверяет вызывающий скрипт).
"""
import socket
import struct
import sys
import time

BR, PORT, PHASE = sys.argv[1], sys.argv[2], sys.argv[3]

MAC_ALLOWED_1 = bytes.fromhex("020000000005")
MAC_ALLOWED_2 = bytes.fromhex("020000000006")
MAC_ALIEN = bytes.fromhex("0200000000aa")
ETH_PPPOE_DISC = 0x8863
ETH_PPPOE_SESS = 0x8864
ETH_IP = 0x0800


def ifindex(name):
    return socket.if_nametoindex(name)


def mac_of(name):
    with open("/sys/class/net/%s/address" % name, encoding="ascii") as fh:
        return bytes.fromhex(fh.read().strip().replace(":", ""))


def listen(dev, ethertype):
    """Сокет, как у pppoe-relay: AF_PACKET на мосту, только свой ethertype."""
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ethertype))
    sock.bind((dev, 0))
    sock.settimeout(1.0)
    return sock


def sender(dev):
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003))
    sock.bind((dev, 0))
    sock.settimeout(1.0)
    return sock


def frame(dst, src, ethertype, payload=b"\x11\x09\x00\x00\x00\x00"):
    return dst + src + struct.pack("!H", ethertype) + payload


def got(sock):
    """True, если кадр дошёл до локального сокета (иначе таймаут)."""
    try:
        sock.recv(2048)
        return True
    except socket.timeout:
        return False


def drain(sock):
    while True:
        try:
            sock.recv(2048)
        except socket.timeout:
            return


def report(name, received):
    print("RESULT %s %s" % (name, "recv" if received else "drop"), flush=True)


def main():
    brmac = mac_of(BR)
    rx_disc = listen(BR, ETH_PPPOE_DISC)
    rx_sess = listen(BR, ETH_PPPOE_SESS)
    rx_ip = listen(BR, ETH_IP)
    tx = sender(PORT)
    for sock in (rx_disc, rx_sess, rx_ip):
        drain(sock)
    time.sleep(0.3)

    if PHASE == "base":
        tx.send(frame(brmac, MAC_ALIEN, ETH_PPPOE_DISC))
        report("base-unicast-to-bridge", got(rx_disc))
        tx.send(frame(b"\xff" * 6, MAC_ALIEN, ETH_PPPOE_DISC))
        report("base-broadcast", got(rx_disc))
        return

    tx.send(frame(brmac, MAC_ALIEN, ETH_PPPOE_DISC))
    report("acl-alien-unicast-0x8863", got(rx_disc))
    tx.send(frame(b"\xff" * 6, MAC_ALIEN, ETH_PPPOE_DISC))
    report("acl-alien-broadcast-0x8863", got(rx_disc))
    tx.send(frame(brmac, MAC_ALIEN, ETH_PPPOE_SESS))
    report("acl-alien-0x8864", got(rx_sess))
    tx.send(frame(brmac, MAC_ALLOWED_1, ETH_PPPOE_DISC))
    report("acl-allowed1-0x8863", got(rx_disc))
    tx.send(frame(brmac, MAC_ALLOWED_2, ETH_PPPOE_SESS))
    report("acl-allowed2-0x8864", got(rx_sess))
    tx.send(frame(brmac, MAC_ALIEN, ETH_IP))
    report("acl-ipv4-not-touched", got(rx_ip))


main()
