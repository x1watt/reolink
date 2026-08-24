#!/usr/bin/env python3
"""Poll GetEvents and print every state transition. Ctrl-C to stop.

Usage: python3 tool/watch_events.py [seconds]
"""
import json, sys, time
sys.path.insert(0, __file__.rsplit("/", 1)[0])
from probe_camera import creds, login, post

def flatten(v):
    out = {"md": v["md"]["alarm_state"], "visitor": v["visitor"]["alarm_state"]}
    for k, s in v.get("ai", {}).items():
        if s.get("support"):
            out["ai." + k] = s["alarm_state"]
    return out

def main():
    dur = float(sys.argv[1]) if len(sys.argv) > 1 else 120
    c = creds(); host = c["host"]
    token = login(host, c["username"], c["password"])
    prev, t0, n = None, time.time(), 0
    while time.time() - t0 < dur:
        try:
            r = post(host, f"cmd=GetEvents&token={token}",
                     [{"cmd": "GetEvents", "action": 0, "param": {"channel": 0}}], timeout=5)
            if r[0].get("code") != 0:
                token = login(host, c["username"], c["password"]); continue
            cur = flatten(r[0]["value"]); n += 1
            if prev is None:
                print(f"[{time.time()-t0:6.1f}s] baseline {cur}", flush=True)
            elif cur != prev:
                changed = {k: (prev.get(k), cur[k]) for k in cur if cur[k] != prev.get(k)}
                print(f"[{time.time()-t0:6.1f}s] CHANGE {changed}", flush=True)
            prev = cur
        except Exception as e:
            print(f"[{time.time()-t0:6.1f}s] err {type(e).__name__}: {e}", flush=True)
        time.sleep(0.4)
    print(f"done, {n} polls in {dur}s", flush=True)

if __name__ == "__main__":
    main()
