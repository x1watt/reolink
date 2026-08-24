# Modifying the D340W firmware (reobell SD-boot hook)

Reproducible pipeline to add a one-time boot hook so the camera runs an editable
XPRS daemon from the SD card — then all logic lives on the SD, no more reflashes.

## What the modification does

A single hook (`../firmware-hook.sh`) is appended to rootfs
`/etc/init.d/start_app`. At boot it waits for the SD card and runs
`<sd>/reobell/boot.sh` if present — otherwise nothing changes. Everything else
in the firmware is byte-identical to stock (verified).

## Build the patched .pak (no device, no host root)

    tool/fw_repack.sh        # uses Docker (mtd-utils) + pakler + ubi_reader

Output: `cameras/D340W/firmware/modified/<name>_reobell.pak`. The script:
1. Splits the stock pak (pakler).
2. Extracts the rootfs UBIFS **as root inside Docker** (preserves perms, owners,
   device nodes, symlinks — a non-root extract would corrupt the rootfs).
3. Appends the hook to `start_app`.
4. Rebuilds **only** the rootfs UBIFS + UBI with the D340W-proven params
   (`mkfs.ubifs -m 2048 -e 126976 -c 239`, lzo; `ubinize -m 2048 -p 131072`),
   leaving the `app`, kernel, uboot, etc. sections untouched.
5. `pakler -r` re-inserts the section and fixes the header CRC.
6. Verifies: patched pak passes CRC, and a re-extract shows the tree differs
   from stock **only** in `start_app`.

Params confirmed against the community repacker `gabest11/reolink_firmware_patcher`
(which carries D340W boot logs) and this unit's own UBI/UBIFS headers and the
D340W boot log: PEB 131072, LEB 126976, min-I/O 2048, VID offset 2048, lzo.

## Prepare the SD card

Copy `cameras/D340W/sdcard/reobell/` to the SD root and edit `reobell/config`
(admin password, callsign). See `../sdcard/reobell/README.md`.

## Flash (the risky step — do deliberately)

- **Keep the stock `.pak`** (`../DB_566128M5MP_W.*.pak`) for reflash.
- Flash the patched pak the normal way: Reolink app / web UI → device upgrade →
  choose the local `_reobell.pak`, or the api.cgi upgrade path. The D340W accepts
  it despite the changed image (CVE-2025-60855 — no signature enforcement).
- The camera reboots into the patched rootfs; behaviour is identical to stock
  plus the SD hook.

## Recovery if a flash goes wrong

The rootfs mounts read-only from `ubi0:rootfs` on `mtd6`; a bad UBIFS = no boot.
- UART pads are near the image sensor. 3V3 TTL serial, 115200 8N1 on `ttyS0`.
- Interrupt U-Boot at power-on, then TFTP the stock sections back (loader/uboot
  are untouched by this mod, so U-Boot itself remains intact and recoverable).
- Simplest: re-flash the stock `.pak` from U-Boot / the app if it still boots.

## Reverting

Flash the stock `.pak`. The SD `reobell/` folder is inert without the hook.
