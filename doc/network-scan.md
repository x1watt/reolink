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

## Confirmed: .142 is the doorbell

Initially only TCP 9000 (Reolink's proprietary "Baichuan" port) was open, because
recent Reolink firmware ships with HTTP, RTSP, RTMP and ONVIF disabled. After
enabling them in the Reolink app the port set is:

| Port | Service |
|------|---------|
| 80   | HTTP, Reolink `api.cgi` JSON API |
| 554  | RTSP |
| 1935 | RTMP |
| 8000 | ONVIF (gSOAP) |
| 9000 | Baichuan proprietary |

Identity proof, unauthenticated:

    curl -s -X POST -H 'Content-Type: application/json' \
      -d '[{"cmd":"GetDevInfo","action":0,"param":{}}]' \
      'http://192.168.178.142/cgi-bin/api.cgi?cmd=GetDevInfo'

    [{"cmd":"GetDevInfo","code":1,
      "error":{"detail":"please login first","rspCode":-6}}]

`rspCode -6 / "please login first"` is the Reolink api.cgi signature. ONVIF on
8000 answers `GetDeviceInformation` with a gSOAP envelope.

- DHCP hostname: `Front`
- MAC: `94:b3:f7:6c:d9:c9` (not in the local IEEE db; Reolink's registered
  MA-L block EC:71:DB is absent from this LAN, so this is an OEM/unregistered
  block. Identification rests on the api.cgi and ONVIF responses, not the MAC.)

## Re-finding the doorbell when DHCP moves it

The app must not hardcode .142. Discovery order:
1. Try the last known IP, `GetDevInfo` with a short timeout.
2. If that fails, ONVIF WS-Discovery multicast on UDP 3702 (now that ONVIF is
   enabled the doorbell should answer; it did not while ONVIF was off).
3. Fall back to a subnet sweep of TCP 9000 + 80, then confirm each hit with
   the unauthenticated `GetDevInfo` probe above. MAC match via ARP as a
   secondary confirmation.
