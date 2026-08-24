#!/usr/bin/env python3
"""Probe the Reolink doorbell over the LAN HTTP API.

Reads credentials from ~/.secrets/reolink/credentials.json (never from the repo).
Usage: python3 tool/probe_camera.py [cmd ...]
"""
import json, os, sys, urllib.request, urllib.error

SECRETS = os.path.expanduser("~/.secrets/reolink/credentials.json")

# The doorbell allows only a handful of concurrent logins and then answers
# "max session" (-5), locking out the Reolink app too until the leases expire.
# Cache the token between runs and hand it back on exit.
TOKEN_CACHE = os.path.expanduser("~/.cache/reolink-doorbell/token.json")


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


def _cached_token(host):
    """Reuse a token from an earlier run if it is still alive."""
    try:
        with open(TOKEN_CACHE) as f:
            cache = json.load(f)
    except Exception:
        return None
    if cache.get("host") != host:
        return None
    token = cache.get("token")
    if not token:
        return None
    try:
        r = post(host, f"cmd=GetDevInfo&token={token}",
                 [{"cmd": "GetDevInfo", "action": 0, "param": {}}], timeout=5)
        if r[0].get("code") == 0:
            return token
    except Exception:
        pass
    return None


def _store_token(host, token):
    os.makedirs(os.path.dirname(TOKEN_CACHE), exist_ok=True)
    with open(TOKEN_CACHE, "w") as f:
        json.dump({"host": host, "token": token}, f)
    os.chmod(TOKEN_CACHE, 0o600)


def login(host, user, password, reuse=True):
    if reuse:
        token = _cached_token(host)
        if token:
            return token
    r = post(host, "cmd=Login", [{
        "cmd": "Login", "action": 0,
        "param": {"User": {"Version": "0", "userName": user, "password": password}},
    }])
    if r[0].get("code") != 0:
        detail = r[0].get("error", {}).get("detail", "")
        if "max session" in detail:
            raise SystemExit(
                "login failed: the camera has no free sessions left.\n"
                "Wait for the leases to expire, or log out an existing token:\n"
                "  python3 tool/probe_camera.py --logout <token>")
        raise SystemExit(f"login failed: {json.dumps(r, indent=2)}")
    token = r[0]["value"]["Token"]["name"]
    _store_token(host, token)
    return token


def logout(host, token):
    try:
        post(host, f"cmd=Logout&token={token}",
             [{"cmd": "Logout", "action": 0, "param": {}}], timeout=5)
    except Exception:
        pass
    try:
        os.remove(TOKEN_CACHE)
    except OSError:
        pass


def main():
    c = creds()
    host = c["host"]
    if len(sys.argv) > 1 and sys.argv[1] == "--logout":
        token = sys.argv[2] if len(sys.argv) > 2 else _cached_token(host)
        if not token:
            raise SystemExit("no token to log out")
        logout(host, token)
        print(f"logged out {token}")
        return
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
