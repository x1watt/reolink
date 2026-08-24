#!/usr/bin/env python3
"""Probe the Reolink doorbell over the LAN HTTP API.

Reads credentials from ~/.secrets/reolink/credentials.json (never from the repo).
Usage: python3 tool/probe_camera.py [cmd ...]
"""
import json, os, sys, urllib.request, urllib.error

SECRETS = os.path.expanduser("~/.secrets/reolink/credentials.json")


def creds():
    with open(SECRETS) as f:
        return json.load(f)


def post(host, query, payload, timeout=8):
    url = f"http://{host}/cgi-bin/api.cgi?{query}"
    req = urllib.request.Request(
        url, data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def login(host, user, password):
    r = post(host, "cmd=Login", [{
        "cmd": "Login", "action": 0,
        "param": {"User": {"Version": "0", "userName": user, "password": password}},
    }])
    if r[0].get("code") != 0:
        raise SystemExit(f"login failed: {json.dumps(r, indent=2)}")
    return r[0]["value"]["Token"]["name"]


def main():
    c = creds()
    host = c["host"]
    token = login(host, c["username"], c["password"])
    print(f"# token: {token}\n")
    cmds = sys.argv[1:] or [
        "GetDevInfo", "GetAbility", "GetChannelstatus", "GetLocalLink",
        "GetNetPort", "GetRtspUrl", "GetAiCfg", "GetAudioCfg", "GetEnc",
    ]
    for cmd in cmds:
        try:
            r = post(host, f"cmd={cmd}&token={token}",
                     [{"cmd": cmd, "action": 0, "param": {"channel": 0}}])
            print(f"===== {cmd} =====")
            print(json.dumps(r, indent=2)[:4000])
        except Exception as e:
            print(f"===== {cmd} ===== ERROR {e}")
        print()


if __name__ == "__main__":
    main()
