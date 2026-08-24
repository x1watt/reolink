# Debug / control HTTP API

The running app exposes a small local HTTP API so it can be inspected and
driven without the GUI — no screenshots needed.

- **On by default in debug builds** (`flutter run`), port 8787, bound to
  loopback.
- Release builds must opt in: `reolink_doorbell --debug-api` (or
  `--debug-api=<port>`).
- `--debug-api-public` binds all interfaces instead of loopback. Every endpoint
  is unauthenticated, so use that only on a trusted LAN.

## Endpoints

| Method | Path | Does |
|--------|------|------|
| GET  | `/health` | liveness |
| GET  | `/status` | connection state, device info, live detector states, XPRS config |
| GET  | `/log?n=50` | recent activity log |
| GET  | `/events` | current GetEvents snapshot (visitor/motion/AI booleans) |
| GET  | `/captures` | saved snapshots/clips |
| POST | `/ring` | fire the full ring path (snapshot, notification, popup) |
| POST | `/xprs/test` | broadcast a test XPRS message on the LAN |
| POST | `/reconnect` | re-run discovery |
| POST | `/live/open` | open the live view |
| POST | `/live/close` | close the live view |

## Examples

    curl -s localhost:8787/status | jq
    curl -s "localhost:8787/log?n=10" | jq -r '.log[].text'
    curl -X POST localhost:8787/ring
    curl -X POST localhost:8787/xprs/test
    curl -X POST localhost:8787/reconnect
