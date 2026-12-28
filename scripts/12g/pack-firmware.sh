#!/usr/bin/env bash
# Pull the 5 closed-source build firmware blobs from a rooted OPD2513 and pack opd2513-firmware.tar.gz.
# Works in Linux / macOS / Windows Git Bash with adb and root (Magisk) on the tablet.
# SAFETY: read-only extraction via `su -c cat` and `su -c find` (never modifies anything on the tablet).
set -euo pipefail

export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

OUT_TAR="opd2513-firmware.tar.gz"
USE_ROOT_CMD=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_TAR="${2:-}"; shift 2 ;;
    --adb-root) USE_ROOT_CMD=0; shift ;;
    -h|--help)
      echo "Usage: $0 [--out opd2513-firmware.tar.gz] [--adb-root]"
      echo "  default root method: adb shell su -c ... (Magisk)"
      echo "  --adb-root         : use 'adb root' (eng/userdebug builds or adbd already root)"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

command -v adb >/dev/null 2>&1 || { echo "ERROR: adb not found in PATH." >&2; exit 1; }
[ "$(adb get-state 2>/dev/null || true)" = "device" ] || { echo "ERROR: adb device not in 'device' state." >&2; exit 1; }

if [ "$USE_ROOT_CMD" -eq 0 ]; then
  echo "Running 'adb root'..."
  adb root || true
  sleep 2
  adb wait-for-device
  ADB_CAT_PREFIX="exec-out"
  root_cat() { adb exec-out "cat $1" 2>/dev/null; }
  root_test_f() { [ "$(adb shell "[ -f $1 ] && echo yes || echo no" 2>/dev/null | tr -d '\r\n')" = "yes" ]; }
else
  echo "Checking root (if Magisk pops up on the tablet, tap Allow):"
  adb shell "su -c id" 2>/dev/null | grep -q "uid=0" || {
    echo "ERROR: root shell via 'adb shell su -c id' is not available. Need Magisk/root to read /vendor and /odm firmware." >&2
    exit 1
  }
  root_cat() { adb exec-out "su -c 'cat $1'" 2>/dev/null; }
  root_test_f() { [ "$(adb shell "su -c '[ -f $1 ] && echo yes || echo no'" 2>/dev/null | tr -d '\r\n')" = "yes" ]; }
fi

WORK="$(mktemp -d 2>/dev/null || mktemp -d -t fwpack)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/inputs/gpu-fw" "$WORK/inputs/touch-fw"

pull_one() {
  local label="$1" dst="$2"
  shift 2
  local found=""
  for cand in "$@"; do
    if root_test_f "$cand"; then
      found="$cand"
      break
    fi
  done
  if [ -z "$found" ]; then
    echo "  [$label] Not at standard candidate paths; running bounded find (read-only)..."
    base_name="$(basename "$1")"
    local hits
    if [ "$USE_ROOT_CMD" -eq 0 ]; then
      hits="$(adb shell "find /odm /vendor -name $base_name 2>/dev/null" 2>/dev/null | tr -d '\r' || true)"
    else
      hits="$(adb shell "su -c 'find /odm /vendor -name $base_name 2>/dev/null'" 2>/dev/null | tr -d '\r' || true)"
    fi
    for h in $hits; do
      if root_test_f "$h"; then found="$h"; break; fi
    done
  fi
  [ -n "$found" ] || { echo "ERROR: could not find $label (tried: $*) on the connected device." >&2; exit 1; }

  echo "  [$label] Pulling $found"
  root_cat "$found" > "$dst"
  local size
  size=$(wc -c < "$dst" | tr -d ' ')
  # Reject accidental error strings or tiny stubs.
  local head_hex
  head_hex="$(head -c 64 "$dst" | od -An -tx1 | tr -d ' \n')"
  if [ "$size" -lt 256 ]; then
    echo "ERROR: $dst is only $size bytes (expected a real firmware blob). Root/mount issue?" >&2
    exit 1
  fi
  case "$(printf '%s' "$head_hex" | cut -c1-10)" in
    6361743a|5065726d69) # "cat:" or "Permi"
      echo "ERROR: $dst contains a text error message instead of firmware bytes. Check root access." >&2
      exit 1 ;;
  esac
  echo "$size  $found" >> "$WORK/SHA256SUMS-device-src.txt"
  printf '%s\t%s\n' "$(basename "$dst")" "$found" >> "$WORK/paths.tsv"
}

echo "Extracting 4 Adreno 840 (gen80200) GPU firmware files..."
pull_one gen80200_gmu.bin "$WORK/inputs/gpu-fw/gen80200_gmu.bin" /vendor/firmware/gen80200_gmu.bin /odm/firmware/gen80200_gmu.bin
pull_one gen80200_sqe.fw  "$WORK/inputs/gpu-fw/gen80200_sqe.fw"  /vendor/firmware/gen80200_sqe.fw  /odm/firmware/gen80200_sqe.fw
pull_one gen80200_aqe.fw  "$WORK/inputs/gpu-fw/gen80200_aqe.fw"  /vendor/firmware/gen80200_aqe.fw  /odm/firmware/gen80200_aqe.fw
pull_one gen80200_zap.mbn "$WORK/inputs/gpu-fw/gen80200_zap.mbn" /vendor/firmware/gen80200_zap.mbn /odm/firmware/gen80200_zap.mbn

echo "Extracting Novatek NT36536 touch firmware (vendor or odm)..."
pull_one FW_NT36536_HUAXING.img "$WORK/inputs/touch-fw/FW_NT36536_HUAXING.img" \
  /vendor/firmware/FW_NT36536_HUAXING.img /odm/firmware/FW_NT36536_HUAXING.img /vendor/odm/firmware/FW_NT36536_HUAXING.img /odm/firmware/tp/25926/FW_NT36536_HUAXING.img

# Compute sha256 manifest and compare against repo default pins.
MODEL="$(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
OTA="$(adb shell getprop ro.build.version.ota 2>/dev/null | tr -d '\r')"
FP="$(adb shell getprop ro.build.fingerprint 2>/dev/null | tr -d '\r')"

sha_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

python3_bin="$(command -v python3 || command -v python || true)"
if [ -n "$python3_bin" ]; then
  "$python3_bin" - "$WORK" "$MODEL" "$OTA" "$FP" <<'PY'
import hashlib, json, sys
from pathlib import Path
root, model, ota, fp = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
defaults = {
    'gen80200_gmu.bin': '259c6a9f3b59333da4d99a966dc313853b571989b35022464ceb38e9aaef4e8c',
    'gen80200_sqe.fw':  'cc4d416207c3a3553d5def208c77abcd50d7cf7948a12045247160a6600e65a9',
    'gen80200_aqe.fw':  'e5c3ac2a5e2faf3a240479caf17c4c8d41a33a52786022d2cba0e4de411003a1',
    'gen80200_zap.mbn': '6b2a536c005678d8acb283030a4edf694f0eb15130e16c9e818b52651905200d',
}
src_map = {}
p = root / 'paths.tsv'
if p.is_file():
    for line in p.read_text().splitlines():
        k, _, v = line.partition('\t')
        src_map[k] = v
entries, sums = [], []
for rel in ['inputs/gpu-fw/gen80200_gmu.bin', 'inputs/gpu-fw/gen80200_sqe.fw',
            'inputs/gpu-fw/gen80200_aqe.fw', 'inputs/gpu-fw/gen80200_zap.mbn',
            'inputs/touch-fw/FW_NT36536_HUAXING.img']:
    f = root / rel
    data = f.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    name = f.name
    want = defaults.get(name)
    match = None if want is None else (digest == want)
    entries.append({'archive_path': rel, 'device_source': src_map.get(name, ''), 'bytes': len(data),
                    'sha256': digest, 'matches_bundled_default_pin': match})
    sums.append(f'{digest}  {rel}')
    flag = '' if want is None else (' (matches bundled pin)' if match else ' (DIFFERS from bundled pin -> keep allow_fw_mismatch=true)')
    print(f'{name}: {digest}{flag}')
(root / 'SHA256SUMS.txt').write_text('\n'.join(sums) + '\n')
(root / 'manifest.json').write_text(json.dumps({
    'device_model': model, 'ota_version': ota, 'fingerprint': fp,
    'default_pins_from': 'Lolip-Box OPD2513_16.0.7.202 reference unit',
    'files': entries,
}, indent=2, ensure_ascii=False) + '\n')
PY
else
  (cd "$WORK" && sha256sum inputs/gpu-fw/* inputs/touch-fw/* > SHA256SUMS.txt)
fi
rm -f "$WORK/SHA256SUMS-device-src.txt" "$WORK/paths.tsv"

mkdir -p "$(dirname "$OUT_TAR")"
OUT_ABS="$(cd "$(dirname "$OUT_TAR")" && pwd)/$(basename "$OUT_TAR")"
tar -czf "$OUT_ABS" -C "$WORK" .
echo
echo "Packed: $OUT_ABS ($(wc -c < "$OUT_ABS" | tr -d ' ') bytes)"
echo "Upload this file as asset 'opd2513-firmware.tar.gz' to a Release in your private board GitHub repository"
echo "(suggested tag: firmware-v1). NEVER commit the raw firmware blobs to git."
