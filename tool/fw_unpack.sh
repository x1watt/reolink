#!/usr/bin/env bash
# Decompress a Reolink D340W .pak: split sections, then extract the rootfs and
# app filesystems. Read-only w.r.t. the camera — operates only on the local
# firmware file. Output goes to cameras/D340W/firmware/unpacked/ (git-ignored).
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PAK="${1:-$(ls "$REPO"/cameras/D340W/firmware/DB_566128M5MP_W.*.pak | head -1)}"
OUT="$REPO/cameras/D340W/firmware/unpacked"
SEC="$OUT/sections"

echo "pak: $PAK"
mkdir -p "$SEC"

echo "== split sections =="
python3 -m pakler -e -d "$SEC" "$PAK"
ls -la "$SEC"

# rootfs/app are UBI images wrapping a UBIFS volume -> use ubi_reader.
extract_fs() {
  local sect="$1" dest="$2"
  [ -s "$sect" ] || { echo "  (no $sect)"; return; }
  echo "== $sect: magic=$(xxd -p -l4 "$sect") =="
  command -v ubireader_extract_files >/dev/null 2>&1 || {
    echo "  ubi_reader missing: pip install ubi_reader"; return; }
  rm -rf "$dest"; mkdir -p "$dest"
  ubireader_extract_files -k -o "$dest" "$sect" 2>&1 | grep -v 'Operation not permitted' | tail -1 || true
  echo "  -> extracted $(find "$dest" -type f 2>/dev/null | wc -l) files to $dest"
}

# section files are named by pakler: look for rootfs / app
ROOTFS=$(ls "$SEC"/*rootfs* 2>/dev/null | head -1 || true)
APP=$(ls "$SEC"/*app* 2>/dev/null | head -1 || true)
[ -n "$ROOTFS" ] && extract_fs "$ROOTFS" "$OUT/rootfs"
[ -n "$APP" ]    && extract_fs "$APP"    "$OUT/app"

echo "== done. tree: $OUT =="
