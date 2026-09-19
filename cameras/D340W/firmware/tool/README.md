# D340W firmware build tooling

Reproducible tooling for the modified D340W firmware. Full procedure and the
validated CRC/offset details are in `../flashing.md`.

- `Dockerfile` -- the `reobell-mtd` build image: mtd-utils 2.0.2 (source-built,
  matches the camera's Linux 4.19 era), pakler, ubi_reader, python-lzo.
  Build once: `docker build -t reobell-mtd cameras/D340W/firmware/tool`.
- `build_reobell_pak.sh` -- builds the reobell-BAKED pak (firmVer 4664): bakes
  `../../sdcard/reobell/` into the rootfs at `/reobell/`, launches it from
  `start_app`, and REPACKS the pak with a larger rootfs section (app shifted,
  section table + header CRC rewritten). See `../flashing.md` section 7.
- `validate_mount.sh <pak>` -- fast pre-flash gate: mounts the pak's rootfs on
  nandsim and checks the reobell launch line. `--privileged`, host modules.
- `validate_update_qemu.sh <pak>` -- authoritative pre-flash gate: runs the
  camera's own `update` flasher on the pak under `qemu-system-arm` and asserts
  `update rootfs success` + `update app success`. See `../flashing.md` section 4.

Always run both validators before flashing a new pak.

The SD-boot **hook** variant (firmVer 4663, no repack) is described in
`../MODIFYING.md` and `../flashing.md` sections 1-6.

Outputs land in `work/` (gitignored). Built paks carry the real admin password
when built with a staged `PAYLOAD`, so they are kept local, never committed; the
repo `../../sdcard/reobell/config` stays `PASSWORD=CHANGE_ME`.
