#!/bin/bash
# AUTHORITATIVE pre-flash check: run the camera's OWN static ARM flasher,
# `update 0 <pak> all`, against the built pak inside qemu-system-arm, and assert
# it reports "update rootfs success" and "update app success" with no
# crc/magic/board/version error. If this passes, the camera accepts the pak.
# Nothing here touches the real camera.
#
# Why full-system qemu (not qemu-user): `update` does MTD ioctls that qemu-user
# cannot emulate ("ioctl(): Function not implemented"). We boot a real Debian
# armhf 6.1 kernel with nandsim as the flash, and run `update` from an initramfs.
#
# Build the qemu image (adds qemu-system-arm + qemu-user to reobell-mtd):
#   printf 'FROM reobell-mtd\nRUN apt-get update -qq && apt-get install -y -qq \
#     qemu-system-arm qemu-user-static\n' | docker build -t reobell-qemu -
#   docker run --rm --cap-add MKNOD \
#     -v "$PWD":/repo -v "$PWD/cameras/D340W/firmware/tool/work":/work \
#     reobell-qemu /repo/cameras/D340W/firmware/tool/validate_update_qemu.sh /work/reobell_baked.pak
set -e
PAK="${1:?usage: validate_update_qemu.sh <pak>}"
W=/work; Q="$W/qemu"; mkdir -p "$Q"
KVER=6.1.0-47-armmp

# 1. The camera's `update` binary: extract it from the pak's app UBIFS (once).
if [ ! -f "$Q/update" ]; then
  rm -rf "$Q/app_ex"
  APP="$W/_val_app.ubi"
  PAK="$PAK" OUT="$APP" python3 - <<'PY'
import os, pakler
pak=pakler.PAK.from_file(os.environ["PAK"]); d=open(os.environ["PAK"],"rb").read()
s=next(s for s in pak.sections if s.name=="app")
open(os.environ["OUT"],"wb").write(d[s.start:s.start+s.len])
PY
  ubireader_extract_files -k -o "$Q/app_ex" "$APP" >/dev/null 2>&1
  cp "$(find "$Q/app_ex" -name update -type f | head -1)" "$Q/update"
  chmod +x "$Q/update"
fi

# 2. Debian armhf kernel + its matching nandsim.ko (once). Uses apt on armhf.
if [ ! -f "$Q/vmlinuz" ]; then
  dpkg --add-architecture armhf; apt-get update -qq
  apt-get download "linux-image-$KVER:armhf"
  dpkg-deb -x linux-image-$KVER*_armhf.deb "$Q/kdeb"
  cp "$Q/kdeb/boot/vmlinuz-$KVER" "$Q/vmlinuz"
  cp "$Q/kdeb/lib/modules/$KVER/kernel/drivers/mtd/nand/raw/nandsim.ko" "$Q/nandsim.ko"
fi

# 3. Static busybox for the initramfs (once).
if [ ! -f "$Q/busybox" ]; then
  apt-get download busybox-static
  dpkg-deb -x busybox-static_*.deb "$Q/bbdeb"
  cp "$Q/bbdeb/bin/busybox" "$Q/busybox"
fi

# 4. Build the initramfs: busybox + update + nandsim.ko + the pak + init.
IR="$Q/ir"; rm -rf "$IR"; mkdir -p "$IR/bin"
cp "$Q/busybox" "$IR/bin/busybox"; ln -sf busybox "$IR/bin/sh"
cp "$Q/update" "$IR/update"; cp "$Q/nandsim.ko" "$IR/nandsim.ko"; cp "$PAK" "$IR/p.pak"
cat > "$IR/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sys /sys
/bin/busybox mount -t devtmpfs dev /dev 2>/dev/null
echo "=BOOT= loading nandsim"
/bin/busybox insmod /nandsim.ko id_bytes=0x2c,0xda,0x90,0x95 access_delay=0 programm_delay=0 erase_delay=0
echo "=MTD="; /bin/busybox cat /proc/mtd
/bin/busybox mknod /dev/mtd12 c 90 0
/bin/busybox mknod /dev/mtd12ro c 90 1
echo "=RUN update 0 /p.pak all="
/update 0 /p.pak all
echo "=UPDATE_EXIT=$?="
/bin/busybox sync; /bin/busybox poweroff -f
INIT
chmod +x "$IR/init"
( cd "$IR" && find . | cpio -o -H newc 2>/dev/null | gzip > "$Q/initramfs.cpio.gz" )

# 5. Boot qemu-system-arm -M virt, capture the console.
LOG="$Q/run.log"
timeout 240 qemu-system-arm -M virt -m 2048 -smp 2 -nographic \
  -kernel "$Q/vmlinuz" -initrd "$Q/initramfs.cpio.gz" \
  -append "console=ttyAMA0 rdinit=/init panic=1" > "$LOG" 2>&1 || true

echo "===== update result ====="
grep -iE 'update (loader|fdt|uboot|kernel|rootfs|app) (success|err)' "$LOG" || true
echo "========================="
# Pass = rootfs AND app success, and no crc/magic/board/version reject.
if grep -q 'update rootfs success' "$LOG" && grep -q 'update app success' "$LOG" \
   && ! grep -qiE 'crc.*(err|not correct)|magic.*err|board.*err|version.*err' "$LOG"; then
  echo ">>> PASS: the camera's update flasher accepts this pak."
  exit 0
else
  echo ">>> FAIL: inspect $LOG (rootfs/app not both success, or a reject appeared)."
  echo "    (fdt/uenv/sp/ep/NOUSE 'not found in img' lines are absent partitions on the"
  echo "     single nandsim device and are EXPECTED; only rootfs+app matter.)"
  exit 1
fi
