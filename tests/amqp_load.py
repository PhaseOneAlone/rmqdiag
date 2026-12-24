#!/usr/bin/env python3
"""Publish or consume over AMQP 0-9-1 in the ways that cause trouble (plain sockets, no libraries).

    amqp_load.py HOST PORT USER PASSWORD NAME publish QUEUE [--count N] [--size BYTES] [--rate PER_S] [--confirm]
    amqp_load.py HOST PORT USER PASSWORD NAME consume QUEUE [--prefetch N] [--auto-ack] [--hold N] [--answer ack|reject|requeue|none]
    amqp_load.py HOST PORT USER PASSWORD NAME queues - [--rate PER_S]
    amqp_load.py HOST PORT USER PASSWORD NAME channels - [--rate PER_S]

publish sends to the default exchange; consume answers every delivery the same way, but never answers the first
--hold of them; queues declares and deletes a queue, channels opens and closes a channel, over and over.
Prints "ready" once it runs, and stops after --seconds (publish also after --count).
"""
import argparse
import os
import socket
import struct
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from amqp_idle import expect, frame, longstr, method, read_frame, shortstr, table  # noqa: E402


def connect(a):
    sock = socket.create_connection((a.host, a.port), timeout=30)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.sendall(b"AMQP\x00\x00\x09\x01")
    expect(sock, 10, 10)
    props = table({"product": "rmqdiag-e2e", "connection_name": a.name})
    response = b"\x00" + a.user.encode() + b"\x00" + a.password.encode()
    sock.sendall(method(0, 10, 11, props + shortstr("PLAIN") + longstr(response) + shortstr("en_US")))
    channel_max, frame_max, _ = struct.unpack(">HIH", expect(sock, 10, 30)[:8])
    # A long heartbeat: the runs are short, and nothing here sends one.
    sock.sendall(method(0, 10, 31, struct.pack(">HIH", channel_max, frame_max, 600)))
    sock.sendall(method(0, 10, 40, shortstr("/") + shortstr("") + b"\x00"))
    expect(sock, 10, 41)
    open_channel(sock, 1)
    return sock, frame_max


def open_channel(sock, number):
    sock.sendall(method(number, 20, 10, shortstr("")))
    expect(sock, 20, 11)


def ready():
    print("ready", flush=True)


def pace(start, done, rate):
    if rate:
        ahead = start + done / rate - time.monotonic()
        if ahead > 0:
            time.sleep(ahead)


def publish(a, sock, frame_max):
    if a.confirm:
        sock.sendall(method(1, 85, 10, b"\x00"))
        expect(sock, 85, 11)
    body = b"x" * a.size
    room = frame_max - 8
    # delivery-mode 2: persistent.
    message = method(1, 60, 40, struct.pack(">H", 0) + shortstr("") + shortstr(a.queue) + b"\x00")
    message += frame(2, 1, struct.pack(">HHQHB", 60, 0, len(body), 0x1000, 2))
    message += b"".join(frame(3, 1, body[i:i + room]) for i in range(0, len(body), room))
    ready()
    start, sent, confirmed = time.monotonic(), 0, 0
    batch = 1 if a.rate and a.rate < 100 else 50
    while (not a.count or sent < a.count) and time.monotonic() - start < a.seconds:
        n = min(batch, a.count - sent) if a.count else batch
        sock.sendall(message * n)
        sent += n
        while a.confirm and confirmed < sent:
            confirmed = max(confirmed, struct.unpack(">Q", expect(sock, 60, 80)[:8])[0])
        pace(start, sent, a.rate)
    # A synchronous call: the broker has read everything before it answers.
    sock.sendall(method(1, 20, 40, struct.pack(">H", 200) + shortstr("bye") + struct.pack(">HH", 0, 0)))
    expect(sock, 20, 41)
    print("sent %d" % sent, flush=True)


def consume(a, sock):
    sock.sendall(method(1, 60, 10, struct.pack(">IHB", 0, a.prefetch, 0)))
    expect(sock, 60, 11)
    flags = b"\x02" if a.auto_ack else b"\x00"
    sock.sendall(method(1, 60, 20, struct.pack(">H", 0) + shortstr(a.queue) + shortstr("") + flags + struct.pack(">I", 0)))
    expect(sock, 60, 21)
    ready()
    end, seen = time.monotonic() + a.seconds, 0
    while time.monotonic() < end:
        sock.settimeout(max(0.05, end - time.monotonic()))
        try:
            kind, _, payload = read_frame(sock)
        except (socket.timeout, TimeoutError):
            break
        if kind != 1 or struct.unpack(">HH", payload[:4]) != (60, 60):
            continue
        tag_at = 5 + payload[4]
        tag = payload[tag_at:tag_at + 8]
        seen += 1
        if a.auto_ack or seen <= a.hold or a.answer == "none":
            continue
        if a.answer == "ack":
            sock.sendall(method(1, 60, 80, tag + b"\x00"))
        else:
            sock.sendall(method(1, 60, 90, tag + (b"\x01" if a.answer == "requeue" else b"\x00")))
        if a.rate:
            time.sleep(1 / a.rate)


def queues(a, sock):
    ready()
    start, n = time.monotonic(), 0
    while time.monotonic() - start < a.seconds:
        # Exclusive, with a name from the broker.
        sock.sendall(method(1, 50, 10, struct.pack(">H", 0) + shortstr("") + b"\x04" + struct.pack(">I", 0)))
        declared = expect(sock, 50, 11)
        sock.sendall(method(1, 50, 40, struct.pack(">H", 0) + declared[:1 + declared[0]] + b"\x00"))
        expect(sock, 50, 41)
        n += 1
        pace(start, n, a.rate)


def channels(a, sock):
    ready()
    start, n = time.monotonic(), 0
    while time.monotonic() - start < a.seconds:
        open_channel(sock, 2)
        sock.sendall(method(2, 20, 40, struct.pack(">H", 200) + shortstr("") + struct.pack(">HH", 0, 0)))
        expect(sock, 20, 41)
        n += 1
        pace(start, n, a.rate)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("host")
    p.add_argument("port", type=int)
    p.add_argument("user")
    p.add_argument("password")
    p.add_argument("name")
    p.add_argument("mode", choices=["publish", "consume", "queues", "channels"])
    p.add_argument("queue")
    p.add_argument("--seconds", type=float, default=60)
    p.add_argument("--count", type=int, default=0)
    p.add_argument("--size", type=int, default=100)
    p.add_argument("--rate", type=float, default=0)
    p.add_argument("--confirm", action="store_true")
    p.add_argument("--prefetch", type=int, default=10)
    p.add_argument("--auto-ack", action="store_true")
    p.add_argument("--hold", type=int, default=0)
    p.add_argument("--answer", choices=["ack", "reject", "requeue", "none"], default="ack")
    a = p.parse_args()
    sock, frame_max = connect(a)
    if a.mode == "publish":
        publish(a, sock, frame_max)
    elif a.mode == "consume":
        consume(a, sock)
    elif a.mode == "queues":
        queues(a, sock)
    else:
        channels(a, sock)
    sock.close()


if __name__ == "__main__":
    main()
