# reobell — camera-side XPRS bridge (runs on the doorbell, 24/7)

Files that live on the **SD card** at `<sdcard>/reobell/`. The one-time firmware
hook (`../firmware-hook.sh`, baked into `start_app`) runs `boot.sh` from here at
every boot — so everything below is editable **without reflashing**.

| File | Role |
|------|------|
| `boot.sh` | launched by the firmware hook; supervises the daemon |
| `xprsbell.sh` | polls local `api.cgi` for the button, broadcasts on a ring |
| `xprsbcast` | static ARMv7 hard-float binary; UDP-broadcasts a wire to :4242 |
| `config` | your callsign, admin password, message, broadcast addrs |

## Install

1. Edit `config`: set `PASSWORD` to the camera's admin password, adjust
   `CALLSIGN`/`MESSAGE`, and (optionally) `BCAST` to your LAN's directed
   broadcast (e.g. `192.168.178.255`).
2. Copy the whole `reobell/` folder to the root of the camera's microSD card.
3. Reboot the camera (once the hooked firmware is flashed). On a button press,
   every XPRS station on the LAN receives
   `t:message f:X4DOOR … scope:local m:Someone at the front door`.

## Notes

- `xprsbcast` is ARMv7 EABI5 hard-float, statically linked — matches the
  camera's busybox ABI, no libraries needed. Rebuild: `arm-linux-gnueabihf-gcc
  -O2 -static -o xprsbcast xprsbcast.c`.
- The admin password sits in plaintext in `config` on the SD card (the daemon
  logs in to `127.0.0.1`). It never leaves the camera.
- Logs: `/mnt/tmp/reobell.log` and `/mnt/tmp/reobell_boot.log` on the camera.
