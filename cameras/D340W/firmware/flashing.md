# D340W: building and flashing a modified firmware (the reobell hook)

Reproducible, validated procedure to build a modified D340W `.pak` (adds the
reobell SD-boot hook to rootfs) and flash it through the camera's own web UI.
This was validated end to end: the image is accepted by the camera's own
flasher (qemu), and the camera boots it (verified: `firmVer` becomes the bumped
version and streaming keeps working).

Stock (recovery) image: `DB_566128M5MP_W.4662_2508071282.....REOLINK.pak` in this
directory. Keep it. To revert, flash it back (give it a filename with a version
number higher than whatever is currently installed, see step 4).

## 0. The three things that make a modified pak flash

1. **A rebuilt rootfs UBIFS the camera's Linux 4.19 kernel can mount** -- built
   with `mkfs.ubifs` from mtd-utils 2.0.2 (contemporary with the kernel) and the
   exact stock UBI/UBIFS geometry. Newer mkfs.ubifs from the host also works in
   practice (both produce UBIFS media format w4, same as stock), but 2.0.2 is
   what we validated.
2. **A bumped firmware version, in BOTH places** the camera reads it:
   the uncompressed `version_file` and the lzo-compressed `version.json`
   (`main_ver`, the `app` component `ver`), inside the app UBIFS. The camera's
   local-update version check does `atoi()` on the part before `_`, so the
   PREFIX must increase (4662 -> 4663). We also bump the build-date part.
3. **The correct pak header CRC**, recomputed after every content change (the
   camera's check is a non-standard crc32, see below).

The camera does NOT verify a cryptographic signature. It validates: pak magic
(`0x32725913`), a header type byte, the header CRC, board type, version, and it
must be a mountable UBIFS. All reproducible.

## 1. Build tooling (Docker image `reobell-mtd`)

```
FROM debian:12
RUN apt-get update && apt-get install -y build-essential autoconf automake \
    libtool pkg-config liblzo2-dev zlib1g-dev uuid-dev libssl-dev wget bzip2 \
    ca-certificates python3 python3-pip
RUN pip install --break-system-packages pakler ubi_reader python-lzo
# mtd-utils 2.0.2 from source (matches the camera's kernel era)
RUN cd /tmp && wget -O mtd.tar.bz2 https://infraroot.at/pub/mtd/mtd-utils-2.0.2.tar.bz2 \
    && mkdir mtd && tar xf mtd.tar.bz2 -C mtd --strip-components=1 && cd mtd \
    && (./autogen.sh || autoreconf -fi) && ./configure --without-tests --disable-tests \
    && make -j4 && cp mkfs.ubifs ubinize /usr/local/bin/
```

Run all build steps in this image with `--cap-add MKNOD` (ubireader needs it)
and the repo mounted read-only.

## 2. Pak layout (stock, verified with pakler)

- 13 sections; the two filesystem ones: **rootfs** at byte 2159592, length
  20054016 (153 PEBs); **app** at 22213608, length 19529728 (149 PEBs).
  Sections are contiguous.
- Header CRC = `zlib.crc32(data[1832:] + b"\x02\x00\x00\x00" + section_table[12:844], 0xFFFFFFFF) ^ 0xFFFFFFFF`,
  stored little-endian at offset 4. (Note the double init/xor -- plain
  `zlib.crc32(x)` does NOT reproduce stock's `0xc3febb23`; this variant does.)
- `version_file`: uncompressed UBIFS data node, payload at pak offset 26499728,
  16 bytes ("4662_2508071282\n"); its node starts at -48, node length 64, node
  crc = `crc32(node[8:len]) ^ 0xFFFFFFFF` at node+4.
- `version.json`: lzo-compressed UBIFS data node at app-offset 2346520
  (pak 24560128), node length 285, 237 compressed bytes, uncompressed 781.

## 3. Build steps

1. Split the stock pak (pakler) and extract the rootfs UBIFS **as root** with
   `ubireader_extract_files -k` (keeps the real perms -- the vendor rootfs is
   genuinely 0777/uid-1003, that is correct, not a bug).
2. Append `../firmware-hook.sh` to `etc/init.d/start_app` in the extracted tree.
   The hook is boot-loop-safe: it backgrounds, waits up to ~5 min for
   `<sd>/reobell/boot.sh`, execs it if present, else exits. With an empty SD it
   does nothing.
3. Rebuild the rootfs UBIFS + UBI:
   `mkfs.ubifs -m 2048 -e 126976 -c 239 -x lzo -f 8 -k r5 -p 1 -l 4 -r <root> -o r.ubifs`
   then `ubinize -p 131072 -m 2048 -O 2048 -s 2048 -x 1 -Q 153830686 -o rootfs.ubi ini`
   (ini: `[rootfs] mode=ubi image=r.ubifs vol_type=dynamic vol_id=0 vol_name=rootfs vol_alignment=1`;
   ubinize 2.0.2 rejects a `vol_flags` line). Output is exactly 20054016 bytes.
4. Assemble a copy of the stock pak:
   - overwrite the rootfs region (2159592 .. +20054016) with `rootfs.ubi`;
   - bump `version_file` in place: write "4663_2509161282\n", fix its node crc;
   - bump `version.json` in place: lzo-decompress the 237-byte node, replace
     `4662_2508071282` -> `4663_2509161282` (main_ver and the app ver string),
     re-compress with python-lzo level 9, PAD with trailing whitespace so the
     compressed size is exactly 237 bytes again (keeps the node length 285 and
     the UBIFS index intact), update the node's data_size and node crc;
   - recompute the pak header CRC (formula above) and write it at offset 4.

`cameras/D340W/firmware/modified/` is gitignored; build outputs land there.

## 4. Validate the image (no camera needed)

- **Mounts on a kernel?** In a `--privileged` docker with the host modules
  mounted (`-v /lib/modules:/lib/modules:ro`): `modprobe nandsim id_bytes=0x2c,0xda,0x90,0x95`,
  write the rootfs UBI with `ubiformat -O 2048`, `ubiattach -O 2048`,
  `mount -t ubifs`. Expect a clean mount, media format w4, and the hook present
  in `etc/init.d/start_app`.
- **Accepted by the camera's real flasher?** Run `/mnt/app/update` (the static
  ARM flasher, extracted from the app fs) in qemu-system-arm with nandsim as
  `/dev/mtd12`: boot a Debian armhf 6.1 kernel + an initramfs (static busybox +
  `update` + the pak + nandsim.ko) whose init does
  `insmod nandsim id_bytes=0x2c,0xda,0x90,0x95 access_delay=0 programm_delay=0 erase_delay=0`,
  `mknod /dev/mtd12 c 90 0`, `update 0 /p.pak all`. Expect
  `update rootfs success` and `update app success` with NO crc/magic/board
  errors. (fdt.restore/uenv/sp/ep "err" are just absent partitions on one
  nandsim device -- ignore them.)

## 5. Flash via the web UI

**Critical gotcha (this cost a lot of time): the browser must be able to READ
the .pak file.** If the file sits somewhere the browser can't read (e.g. under
`/tmp` for a snap/flatpak-confined Chromium), the JS reads 0 bytes and uploads
an empty file; the camera then "Fails" the upgrade with no useful error and
stays on the old firmware. Put the pak under the user's HOME (or any path the
browser can actually open) before selecting it. Verify by reading a slice: the
first bytes must be `13 59 72 32` (the pak magic `0x32725913`).

Steps:
1. Rename the pak to the official pattern with a NEWER version than installed:
   `DB_566128M5MP_W.<VER>.Reolink-Video-Doorbell-WiFi.OV05A10.5MP.WIFI8812.REOLINK.pak`
   (e.g. `<VER>` = `4663_2509161282`). The web UI's `UpgradePrepare` parses the
   filename; a non-matching name -> "Failed to recognize the file format"
   (rspCode -3), the same version -> "identical with the current version" (-30).
2. Camera web UI -> gear -> System -> Maintenance -> Firmware Update -> Browse,
   pick the pak (from a readable location), leave "Reset Configuration"
   UNCHECKED, Update -> Next. It uploads (~1-4 min), writes, and reboots (~60 s).
3. Confirm: `GetDevInfo` `firmVer` becomes `v3.0.0.<VER>` and streaming/snapshot
   still work.

## 6. Prepare the SD card

Copy `../../sdcard/reobell/` to the SD root and edit `reobell/config` (admin
password, nick, broadcast address). On the next boot the flashed hook runs
`<sd>/reobell/boot.sh`: it generates the device key once and starts the signed
XPRS presence beacon + ring poller. See `../../sdcard/reobell/README.md`.

## 7. Recovery

The rootfs mounts read-only from `ubi0:rootfs`; a bad UBIFS = no boot. The
loader/uboot/kernel are untouched by this mod, so U-Boot stays recoverable over
UART (pads near the sensor, 3V3 TTL, 115200 8N1 on ttyS0; interrupt U-Boot,
TFTP the stock sections). Simplest: re-flash the stock `.pak` from the web UI
(give it a filename version higher than what is installed).
