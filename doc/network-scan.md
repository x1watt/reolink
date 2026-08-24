# LAN scan — finding the Reolink doorbell

Date: 2026-08-24
Host: 192.168.178.37 (wlo1), LAN 192.168.178.0/24, router FRITZ!Box 6690.

## Method
1. ICMP sweep of all 254 addresses, then `ip neigh` (ARP) dump.
2. Parallel TCP connect scan of every address on 80, 443, 554, 8000, 8080,
   9000, 1935, 8554, 2000.
3. ONVIF WS-Discovery probe (UDP 3702 multicast) — no replies at all.
4. SSDP/UPnP M-SEARCH — only the FRITZ!Box and a Hue bridge replied.
5. Reverse DNS of every address against the FRITZ!Box resolver, which
   returns the DHCP hostnames.

## Hosts with open ports
| IP | Ports | Identified as |
|----|-------|---------------|
| .1   | 80,443,554 | FRITZ!Box 6690 |
| .20  | 80,443,8080 | Philips Hue bridge |
| .25  | 80 | Shelly Plug S ("shelly-tv") |
| .34  | 80 | Shelly Plug S ("shelly-water") |
| .102 | 80 | ESP32, minimal HTTP server |
| .133 | 80 | ESP32, XPRS hotspot chat |
| .140 | 80 | ESP32, XPRS hotspot chat |
| **.142** | **9000 only** | **Doorbell candidate, DHCP name "Front"** |

## Why .142 is the doorbell
- Full 65535-port scan of .142: **only TCP 9000 is open**.
- 9000 is Reolink's proprietary "Baichuan" control/media port — the one the
  Reolink app uses. Recent Reolink firmware ships with HTTP, HTTPS, RTSP and
  ONVIF **disabled by default**, which explains why 80/443/554/8000 are shut
  and why WS-Discovery found nothing.
- Sending a 24-byte Baichuan-style header makes the device accept the bytes
  and then close the connection (parsed and rejected). Sending a 20-byte
  header leaves the connection hanging. So something is parsing a
  length-prefixed binary protocol there, not HTTP.
- DHCP hostname is "Front".
- MAC is 94:b3:f7:6c:d9:c9. Not in the local IEEE database (which is stale).
  Reolink's registered MA-L block is EC:71:DB, which is **not** present
  anywhere on this LAN, so the doorbell either uses an unregistered/OEM
  block or .142 is not it.

## Open question
Confirm in the Reolink app that the doorbell is named "Front" and its IP is
192.168.178.142. If it is a different device, the doorbell is likely on the
FRITZ!Box guest network or is a battery model that deep-sleeps.

## Re-run the scan
    python3 tool/scan_lan.py
