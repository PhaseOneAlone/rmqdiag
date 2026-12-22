#!/usr/bin/env python3
"""Hold an AMQP 0-9-1 connection open: a plain-socket client for the release checks (no libraries).

    amqp_idle.py HOST PORT USER PASSWORD NAME HEARTBEAT CHANNELS SECONDS [QUEUE]

Opens one connection with the given heartbeat (seconds, 0 turns it off) and CHANNELS channels,
prints "ready" when they are open, keeps the connection alive for SECONDS and closes it cleanly.
With QUEUE the first channel consumes from it, one unacknowledged message at a time.
"""
import socket
import struct
import sys
import threading
import time

FRAME_END = b"\xce"


def shortstr(s):
    b = s.encode()
    return struct.pack("B", len(b)) + b


def longstr(b):
    if isinstance(b, str):
        b = b.encode()
    return struct.pack(">I", len(b)) + b


def table(items):
    body = b"".join(shortstr(k) + b"S" + longstr(v) for k, v in items.items())
    return struct.pack(">I", len(body)) + body


def frame(kind, channel, payload):
    return struct.pack(">BHI", kind, channel, len(payload)) + payload + FRAME_END


def method(channel, cls, mth, args=b""):
    return frame(1, channel, struct.pack(">HH", cls, mth) + args)


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("the broker closed the connection")
        buf += chunk
    return buf


def read_frame(sock):
    kind, channel, size = struct.unpack(">BHI", read_exact(sock, 7))
    payload = read_exact(sock, size)
    if read_exact(sock, 1) != FRAME_END:
        raise ConnectionError("bad frame end")
    return kind, channel, payload


def expect(sock, cls, mth):
    while True:
        kind, channel, payload = read_frame(sock)
        if kind == 8:
            continue
        got = struct.unpack(">HH", payload[:4])
        if got != (cls, mth):
            raise ConnectionError("expected method %s, got %s" % ((cls, mth), got))
        return payload[4:]


def main():
    host, port, user, password, name, heartbeat, channels, seconds = sys.argv[1:9]
    queue = sys.argv[9] if len(sys.argv) > 9 else ""
    port, heartbeat, channels, seconds = int(port), int(heartbeat), int(channels), float(seconds)
    sock = socket.create_connection((host, port), timeout=30)
    sock.sendall(b"AMQP\x00\x00\x09\x01")
    expect(sock, 10, 10)
    response = b"\x00" + user.encode() + b"\x00" + password.encode()
    props = table({"product": "rmqdiag-e2e", "connection_name": name})
    sock.sendall(method(0, 10, 11, props + shortstr("PLAIN") + longstr(response) + shortstr("en_US")))
    tune = expect(sock, 10, 30)
    channel_max, frame_max, _server_heartbeat = struct.unpack(">HIH", tune[:8])
    sock.sendall(method(0, 10, 31, struct.pack(">HIH", channel_max, frame_max, heartbeat)))
    sock.sendall(method(0, 10, 40, shortstr("/") + shortstr("") + b"\x00"))
    expect(sock, 10, 41)
    for number in range(1, channels + 1):
        sock.sendall(method(number, 20, 10, shortstr("")))
        expect(sock, 20, 11)
    if queue:
        sock.sendall(method(1, 60, 10, struct.pack(">IHB", 0, 1, 0)))
        expect(sock, 60, 11)
        sock.sendall(method(1, 60, 20, struct.pack(">H", 0) + shortstr(queue) + shortstr("") + b"\x00" + struct.pack(">I", 0)))
        expect(sock, 60, 21)

    stop = threading.Event()

    def beat():
        # The broker closes a connection that is silent for twice the heartbeat.
        while not stop.wait(heartbeat / 2 if heartbeat else 1):
            if heartbeat:
                sock.sendall(frame(8, 0, b""))

    def drain():
        sock.settimeout(None)
        try:
            while not stop.is_set():
                read_frame(sock)
        except Exception:
            pass

    threading.Thread(target=beat, daemon=True).start()
    threading.Thread(target=drain, daemon=True).start()
    print("ready", flush=True)
    time.sleep(seconds)
    stop.set()
    try:
        sock.sendall(method(0, 10, 50, struct.pack(">H", 200) + shortstr("bye") + struct.pack(">HH", 0, 0)))
    except OSError:
        pass
    sock.close()


if __name__ == "__main__":
    main()
