#!/usr/bin/env python3
"""Build an XPRS wire packet and broadcast it on the LAN (UDP 4242).

Mirrors what the Flutter app does, for testing the wire against your XPRS
stations without the GUI.

    python3 tool/xprs_send.py "Someone at the front door"      # print only
    python3 tool/xprs_send.py "Someone at the front door" --send
    python3 tool/xprs_send.py "hi" --send --from X4DOOR --no-scope
    python3 tool/xprs_send.py "hi" --http 192.168.178.133      # HTTP fallback

Delivery note: a station acknowledges reception in its own beacon as
`hears:<callsign>`; the /api/xprs/history endpoint is an unreliable mirror on
SD-cardless dongles, so watch the station's chat screen to confirm rendering.
"""
import argparse
import datetime
import socket
import sys
import urllib.request

XPRSLAN_PORT = 4242
MAX_WIRE = 250


def timestamp():
    return datetime.datetime.now(datetime.timezone.utc).strftime(
        "%Y-%m-%d_%H:%M:%S")


def build(message, sender="X4DOOR", scope_local=True, to=None):
    head = ["t:message", f"f:{sender.strip().replace(' ', '')}"]
    if to:
        head.append(f"d:{to.strip().replace(' ', '')}")
    head.append(f"ts:{timestamp()}")
    if scope_local:
        head.append("scope:local")
    prefix = " ".join(head) + " m:"
    body = "".join(c if ord(c) >= 0x20 else " " for c in message)
    budget = MAX_WIRE - len(prefix.encode())
    if budget < 0:
        raise SystemExit("header alone exceeds 250 bytes")
    body_bytes = body.encode()[:budget]
    # Do not split a multi-byte char.
    while body_bytes:
        try:
            body = body_bytes.decode()
            break
        except UnicodeDecodeError:
            body_bytes = body_bytes[:-1]
    return prefix + body


def broadcast(wire):
    payload = wire.encode()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sent = 0
    for addr in ("255.255.255.255", _directed_broadcast()):
        if not addr:
            continue
        try:
            s.sendto(payload, (addr, XPRSLAN_PORT))
            sent += 1
        except OSError:
            pass
    s.close()
    return sent > 0


def _directed_broadcast():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.168.178.1", 1))  # no packet sent; just picks the iface
        ip = s.getsockname()[0]
        s.close()
        a, b, c, _ = ip.split(".")
        return f"{a}.{b}.{c}.255"
    except Exception:
        return None


def send_http(host, wire):
    req = urllib.request.Request(
        f"http://{host}/api/xprs/send", data=wire.encode(),
        headers={"Content-Type": "text/plain"})
    return urllib.request.urlopen(req, timeout=6).read().decode()


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("message", help="the m: body")
    ap.add_argument("--from", dest="sender", default="X4DOOR")
    ap.add_argument("--to", default=None, help="recipient callsign (DM)")
    ap.add_argument("--no-scope", action="store_true",
                    help="drop scope:local (allow relay off-LAN)")
    ap.add_argument("--send", action="store_true", help="UDP broadcast it")
    ap.add_argument("--http", metavar="HOST",
                    help="POST to one station instead of broadcasting")
    args = ap.parse_args()

    wire = build(args.message, sender=args.sender,
                 scope_local=not args.no_scope, to=args.to)
    print(f"wire ({len(wire.encode())} bytes): {wire}")

    if args.http:
        print("http response:", send_http(args.http, wire))
    elif args.send:
        print("broadcast:", "sent" if broadcast(wire) else "failed")
    else:
        print("(dry run — pass --send to broadcast, or --http HOST)")


if __name__ == "__main__":
    main()
