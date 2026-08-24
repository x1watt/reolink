#!/usr/bin/env bash
# Produce a D340W .pak with the SD-boot hook, using mtd-utils inside Docker
# (no host root needed). Output: cameras/D340W/firmware/modified/<name>_reobell.pak
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PAK="${1:-$(ls "$REPO"/cameras/D340W/firmware/DB_566128M5MP_W.*.pak | head -1)}"
HOOK="$REPO/cameras/D340W/firmware-hook.sh"
OUTDIR="$REPO/cameras/D340W/firmware/modified"; mkdir -p "$OUTDIR"
OUT="$OUTDIR/$(basename "${PAK%.pak}")_reobell.pak"
echo "pak:  $PAK"
echo "out:  $OUT"
docker run --rm -v "$REPO:/repo" -w /repo debian:12 \
  bash tool/_fw_repack_inner.sh \
  "/repo/${PAK#$REPO/}" "/repo/${HOOK#$REPO/}" "/repo/${OUT#$REPO/}"
echo; echo "patched pak: $OUT"
ls -la "$OUT" 2>/dev/null
