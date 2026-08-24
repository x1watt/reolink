# Front-door camera firmware

The exact firmware currently running on the doorbell, downloaded from Reolink's
official CDN and verified by hash.

## Device (from `api.cgi GetDevInfo` on 192.168.178.142)

| Field | Value |
|-------|-------|
| model | Reolink Video Doorbell WiFi |
| itemNo | D340W |
| hardVer | DB_566128M5MP_W |
| firmVer | v3.0.0.4662_2508071282 |
| detail | S36E1W7T4C0E010A |

`CheckFirmware` reports `newFirmware: 0` — this is the latest build for this
hardware, so the running version and this file are the same.

## Files

- `D340W_v3.0.0.4662_2508071282.zip` — the original download from Reolink
  (firmware `.pak` + Reolink's generic upgrade guide).
- `DB_566128M5MP_W.4662_2508071282.Reolink-Video-Doorbell-WiFi.OV05A10.5MP.WIFI8812.REOLINK.pak`
  — the firmware image, extracted from the zip.

## Provenance / integrity

- Reolink download API: product **181** ("Reolink Video Doorbell WiFi",
  hardware `DB_566128M5MP_W`, hwVer id 301), firmware id **833**.
- Direct URL:
  `https://home-cdn.reolink.us/wp-content/uploads/2025/08/201046281755686788.162.zip`
- Cross-checked against the community archive
  [`AT0myks/reolink-fw-archive`](https://github.com/AT0myks/reolink-fw-archive)
  (`firmwares_live.json`, firmware id 833).
- **SHA256 of the `.pak`:**
  `f1cd81db04fc71f7e3b71908b2d04529bec9b4b25c39bfe907c7f7d3ae60bc52`
  — matches the archive's recorded `sha256_pak`. Verify with:

      sha256sum DB_566128M5MP_W.4662_2508071282.*.pak

## Changelog for this build (from Reolink)

1. Fixed the image overexposure issue.
2. App two-way audio interrupt smart home two-way audio.
3. Updated the photosensitive model.
4. Supplemented and fixed some general bugs.

## Note

The camera would accept a modified/unsigned `.pak` (CVE-2025-60855), but this
repository does not flash the device — see `doc/device-capabilities.md`. This
file is kept only as a reference/backup of the stock firmware.
