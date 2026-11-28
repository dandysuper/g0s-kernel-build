#!/bin/sh
# Flash the rebuilt g0s kernel into fastbootd, with a rollback backup taken first.
#
# The four images must be flashed together. A kernel paired with modules from a
# different build boots with no Wi-Fi and usually no touch, because every module
# is checked against the running kernel's release and ABI flags.
#
# vendor_dlkm is a dynamic partition inside `super`, so it cannot be written by
# dd from a booted Android and cannot be flashed by a recovery sideload of a
# plain image - fastbootd is the only path that reaches it.
#
# Usage:
#   ./flash_kernel_fastboot.sh                    # flash out/*.img
#   ./flash_kernel_fastboot.sh --dir dist         # explicit image directory
#   ./flash_kernel_fastboot.sh --backup-dir DIR   # where the pre-flash dump goes
#   ./flash_kernel_fastboot.sh --dry-run          # verify everything, flash nothing
#
# Requires: adb (with root available on the device), fastboot.
set -eu

DIR=out
BACKUP_DIR="backups/pre-flash-$(date +%Y%m%d-%H%M)"
DRY_RUN=0

# Partition ceilings from the device's own partition table. writing past them
# truncates the image or fails midway; catch that before touching the device.
BOOT_MAX=67108864
VBOOT_MAX=33554432
DTBO_MAX=8388608
DLKM_EXACT=19685376

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir)        DIR="${2:?--dir needs a value}"; shift 2 ;;
    --backup-dir) BACKUP_DIR="${2:?--backup-dir needs a value}"; shift 2 ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    sed -n '2,22p' "$0"; exit 0 ;;
    *)            echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
die() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }

size_of() {
  # macOS stat first; GNU stat as a fallback for Linux hosts.
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1"
}

for tool in adb fastboot; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found in PATH"
done

say "== 1. check images in $DIR =="
for image in boot vendor_boot dtbo vendor_dlkm; do
  file="$DIR/$image.img"
  # repack.py writes boot/vendor_boot/vendor_dlkm; dtbo is the ROM's own image
  # (the kernel does not provide one) and is only staged into $DIR, so fall back
  # to the copy the repack used.
  if [ ! -f "$file" ] && [ "$image" = "dtbo" ] && [ -f "work/ek/files/dtbo.img" ]; then
    file="work/ek/files/dtbo.img"
  fi
  [ -f "$file" ] || die "missing $file - repack first (repack.py)"
  size=$(size_of "$file")
  case "$image" in
    boot)        [ "$size" -le "$BOOT_MAX" ]  || die "$file is $size bytes, boot holds $BOOT_MAX" ;;
    vendor_boot) [ "$size" -le "$VBOOT_MAX" ] || die "$file is $size bytes, vendor_boot holds $VBOOT_MAX" ;;
    dtbo)        [ "$size" -le "$DTBO_MAX" ]  || die "$file is $size bytes, dtbo holds $DTBO_MAX" ;;
    vendor_dlkm) [ "$size" -eq "$DLKM_EXACT" ] || die "$file is $size bytes, vendor_dlkm is exactly $DLKM_EXACT" ;;
  esac
  say "  $file  $size bytes"
done

say "== 2. kernel release carried by $DIR/boot.img =="
python3 - "$DIR/boot.img" <<'PY'
import re, sys
data = open(sys.argv[1], "rb").read()
match = re.search(rb"Linux version (\d+\.\d+\.\d+[^\x00\s]*)", data)
if not match:
    sys.exit("FATAL: no kernel release string in the boot image")
print("  " + match.group(1).decode())
PY

say "== 3. back up the running partitions to $BACKUP_DIR =="
adb wait-for-device
adb root >/dev/null 2>&1 || true
adb wait-for-device
[ "$(adb shell id -u | tr -d '\r')" = "0" ] || die "adbd is not root - the backup cannot read the partitions"

mkdir -p "$BACKUP_DIR"
for part in boot vendor_boot dtbo; do
  dev=$(adb shell "readlink -f /dev/block/by-name/$part" | tr -d '\r')
  [ -n "$dev" ] || die "cannot resolve /dev/block/by-name/$part"
  adb shell "dd if=$dev of=/data/local/tmp/$part.img bs=1048576 2>/dev/null"
  adb pull "/data/local/tmp/$part.img" "$BACKUP_DIR/$part.img" >/dev/null
  adb shell "rm -f /data/local/tmp/$part.img"
  say "  $part  <- $dev"
done

# vendor_dlkm lives in super; its mapper device is the only stable name.
adb shell "dd if=/dev/block/mapper/vendor_dlkm of=/data/local/tmp/vendor_dlkm.img bs=1048576 2>/dev/null"
adb pull /data/local/tmp/vendor_dlkm.img "$BACKUP_DIR/vendor_dlkm.img" >/dev/null
adb shell "rm -f /data/local/tmp/vendor_dlkm.img"
say "  vendor_dlkm  <- /dev/block/mapper/vendor_dlkm"

( cd "$BACKUP_DIR" && sha256sum *.img > SHA256SUMS && cat SHA256SUMS )
say "  rollback: fastboot flash boot $BACKUP_DIR/boot.img   (and the other three)"

if [ "$DRY_RUN" -eq 1 ]; then
  say "== dry run: nothing flashed =="
  exit 0
fi

say "== 4. reboot into fastbootd =="
adb reboot fastboot
tries=0
until fastboot devices 2>/dev/null | grep -q .; do
  tries=$((tries + 1))
  [ "$tries" -le 60 ] || die "fastbootd did not appear within 120 s - device is in recovery/fastboot?"
  sleep 2
done
fastboot devices

say "== 5. flash all four partitions =="
fastboot flash boot        "$DIR/boot.img"
fastboot flash vendor_boot "$DIR/vendor_boot.img"
fastboot flash dtbo        "$DIR/dtbo.img"
fastboot flash vendor_dlkm "$DIR/vendor_dlkm.img"

say "== 6. reboot =="
fastboot reboot
adb wait-for-device
tries=0
until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; do
  tries=$((tries + 1))
  [ "$tries" -le 150 ] || die "device did not finish booting within 5 minutes - check recovery/dmesg"
  sleep 2
done

say "== 7. verify =="
say "  kernel : $(adb shell uname -r | tr -d '\r')"
say "  rom    : $(adb shell getprop ro.lineage.version | tr -d '\r')"
say "  wifi   : $(adb shell cmd wifi status 2>/dev/null | head -2 | tr -d '\r' | tr '\n' ' ')"
say "  ksud   : $(adb shell 'su -c /data/adb/ksud --version' 2>/dev/null | tr -d '\r' || echo 'not reachable yet - install the manager APK')"
