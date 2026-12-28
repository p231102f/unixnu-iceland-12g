#!/usr/bin/env bash
# Read-only hardware / slot / UFS GPT collector for OnePlus Pad 3 Pro (OPD2513 12GB+256GB).
# Runs on the PC (Linux / macOS / Windows Git Bash) with adb in PATH.
# SAFETY: never writes to any block device, never modifies GPT, never switches slots, never flashes.
set -euo pipefail

# Git Bash (MSYS2) on Windows must not rewrite Android paths like /dev/block into C:/Program Files/Git/...
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

OUT_DIR=""
USE_ROOT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    --no-root) USE_ROOT=0; shift ;;
    -h|--help)
      echo "Usage: $0 [--out DIR] [--no-root]"
      echo "Collects read-only model, slot, UFS size and GPT information over adb."
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

command -v adb >/dev/null 2>&1 || { echo "ERROR: adb not found in PATH. Install Android platform-tools first." >&2; exit 1; }
state=$(adb get-state 2>/dev/null || true)
[ "$state" = "device" ] || { echo "ERROR: no authorized adb device in 'device' state (got: ${state:-none})." >&2; exit 1; }

TS="$(date -u +%Y%m%dT%H%M%SZ)"
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="device-info-$TS"
fi
mkdir -p "$OUT_DIR"

ROOT_OK=0
if [ "$USE_ROOT" -eq 1 ]; then
  echo "Checking root via 'adb shell su -c id' (if Magisk pops up on the tablet, tap Allow within 15s; use --no-root to skip)..."
  if adb shell "su -c id" 2>/dev/null | grep -q "uid=0"; then
    ROOT_OK=1
  else
    echo "NOTE: root shell (su -c id) is not available. Falling back to unprivileged read-only info."
  fi
fi

rsh() {
  if [ "$ROOT_OK" -eq 1 ]; then
    # $1 must not contain single quotes; it is wrapped in single quotes for the device shell.
    adb shell "su -c '$1'" 2>/dev/null || true
  else
    adb shell "$1" 2>/dev/null || true
  fi
}

LOG="$OUT_DIR/device-info.txt"
{
  echo "Collected (UTC): $TS"
  echo "Collector: scripts/12g/collect-device-info.sh (READ-ONLY)"
  echo "Root shell used: $ROOT_OK"
  echo
  echo "================ getprop identity / boot / lock ================"
  for p in \
    ro.product.model ro.product.device ro.product.name ro.product.brand ro.product.manufacturer \
    ro.product.board ro.board.platform ro.hardware ro.boot.hardware \
    ro.boot.slot_suffix ro.boot.slot ro.boot.slot_retry_count ro.boot.bootsuccess \
    ro.boot.flash.locked ro.boot.verifiedbootstate ro.boot.vbmeta.device_state ro.boot.veritymode \
    ro.build.version.release ro.build.version.sdk ro.build.version.ota ro.build.fingerprint \
    ro.build.display.id ro.oplus.version.ro.product.name; do
    printf '%-36s = %s\n' "$p" "$(adb shell getprop "$p" 2>/dev/null | tr -d '\r')"
  done

  echo
  echo "================ block device model / revision ================"
  rsh 'cat /sys/class/block/sda/device/model /sys/class/block/sda/device/rev /sys/class/block/sda/device/vendor 2>/dev/null'

  echo
  echo "================ sda capacity and sector sizes ================"
  for f in size queue/logical_block_size queue/physical_block_size queue/hw_sector_size; do
    printf '/sys/class/block/sda/%s = %s\n' "$f" "$(rsh "cat /sys/class/block/sda/$f" | tr -d ' \r\n')"
  done

  echo
  echo "================ /proc/meminfo (first 5 lines) ================"
  rsh 'head -n 5 /proc/meminfo'

  echo
  echo "================ partition sizes in sysfs (sda*) ================"
  # start and size reported by kernel are in units of logical_block_size.
  rsh 'for d in /sys/class/block/sda*; do [ -f $d/size ] || continue; n=$(basename $d); st=$(cat $d/start 2>/dev/null || echo 0); sz=$(cat $d/size); echo $n start=$st size=$sz; done' | tr -d '\r' | sort -t= -k2,2n > "$OUT_DIR/sda-sysfs.txt" || true
  cat "$OUT_DIR/sda-sysfs.txt"

  echo
  echo "================ /dev/block/by-name symlinks ================"
  rsh 'ls -l /dev/block/by-name/ 2>/dev/null'
  rsh 'for p in /dev/block/platform/*/by-name; do echo "[$p]"; ls -l "$p" 2>/dev/null; done' > "$OUT_DIR/by-name-links.txt"
  head -n 60 "$OUT_DIR/by-name-links.txt"
} | tee "$LOG"

# Capture raw GPT headers + partition entry arrays straight to PC over exec-out (no on-device file writes).
if [ "$ROOT_OK" -eq 1 ]; then
  LB="$(rsh 'cat /sys/class/block/sda/queue/logical_block_size' | tr -dc '0-9')"
  SECS_512="$(rsh 'cat /sys/class/block/sda/size' | tr -dc '0-9')"
  LB="${LB:-4096}"
  # Linux sysfs /sys/class/block/sda/size is ALWAYS expressed in 512-byte sectors; convert to logical blocks.
  BLKS=$(( ${SECS_512:-0} * 512 / LB ))
  if [ "$BLKS" -gt 100 ] 2>/dev/null && [ "$LB" -ge 512 ] 2>/dev/null; then
    echo
    echo "Dumping primary GPT (first 33 blocks) and backup GPT (last 33 blocks) read-only to PC..."
    adb exec-out "su -c 'dd if=/dev/block/sda bs=$LB count=33 2>/dev/null'" > "$OUT_DIR/gpt-primary.bin" || true
    skip=$((BLKS - 33))
    adb exec-out "su -c 'dd if=/dev/block/sda bs=$LB skip=$skip count=33 2>/dev/null'" > "$OUT_DIR/gpt-backup.bin" || true

    if command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
      PYBIN="$(command -v python3 || command -v python)"
      "$PYBIN" - "$OUT_DIR" "$LB" "$skip" <<'PY' | tee "$OUT_DIR/gpt-parsed.txt"
import struct, sys
from pathlib import Path
out = Path(sys.argv[1]); lb = int(sys.argv[2]); backup_base = int(sys.argv[3])
def parse(path, label, base_lba):
    p = out / path
    if not p.is_file() or p.stat().st_size < lb:
        print(f'{label}: not available or too small ({p.stat().st_size if p.exists() else 0} bytes)')
        return
    data = p.read_bytes()
    hdr_off = None
    for i in range(len(data) // lb):
        if data[i * lb:i * lb + 8] == b'EFI PART':
            hdr_off = i * lb
            break
    if hdr_off is None:
        print(f'{label}: no EFI PART signature in captured blocks (check logical_block_size={lb})')
        return
    hdr = data[hdr_off:hdr_off + 92]
    cur_lba, alt_lba, first_usable, last_usable = struct.unpack_from('<QQQQ', hdr, 24)
    part_lba = struct.unpack_from('<Q', hdr, 72)[0]
    num_parts, ent_sz, _ = struct.unpack_from('<III', hdr, 80)
    print(f'{label}: current_lba={cur_lba} backup_lba={alt_lba} first_usable={first_usable} last_usable={last_usable} '
          f'total_sectors_from_hdr={alt_lba + 1} usable_bytes={(last_usable + 1) * lb}')
    print(f'  entries: part_lba={part_lba} num={num_parts} entry_size={ent_sz}')
    entries_base = (part_lba - base_lba) * lb
    if entries_base < 0 or entries_base + 128 > len(data):
        print('  (partition entries outside captured 33 blocks)')
        return
    for i in range(min(num_parts, 256)):
        ent = data[entries_base + i * ent_sz : entries_base + (i + 1) * ent_sz]
        if len(ent) < 128:
            break
        if ent[:16] == b'\0' * 16:
            continue
        first, last = struct.unpack_from('<QQ', ent, 32)
        name = ent[56:128].decode('utf-16-le', 'ignore').rstrip('\x00')
        gib = (last - first + 1) * lb / (1024 ** 3)
        flag = ''
        if name == 'userdata':
            flag = '  <-- Android userdata'
        if name == 'unixnu':
            flag = '  <-- UniXNU target partition'
        print(f'  {name:24s} LBA {first:>10d}..{last:<10d} ({gib:8.2f} GiB){flag}')
parse('gpt-primary.bin', 'PRIMARY GPT', 0)
parse('gpt-backup.bin', 'BACKUP GPT', backup_base)
PY
    fi
  fi
fi

cat <<EOF

Done. Output directory: $OUT_DIR
What to check before any plan-B or boot test:
  1. ro.product.model should be OPD2513 (or confirm OPD2514; this port targets OPD2513).
  2. ro.boot.slot_suffix is usually _b (active Android slot). Do NOT overwrite that slot's boot/vendor_boot
     without permission; prefer 'fastboot boot' test images first.
  3. Check whether a GPT partition labeled "unixnu" exists, and whether "userdata" was already shrunk
     to ~135 GiB. Plan-B constants in this repo: unixnu first_lba=39833595, last_lba=61853690.
     These LBA numbers are ONLY valid for a 61,853,696-sector 4K UFS with plan-B geometry.
  4. Send device-info.txt and gpt-parsed.txt (if present) back for confirmation before flashing anything.
EOF
