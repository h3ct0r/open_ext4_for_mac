#!/usr/bin/env bash
# Seeds for the LVM metadata fuzz target (tools/fuzz/lvm_fuzz.c), into the
# directory given (make fuzz-lvm passes .fuzz/seeds-lvm).
#
# From each committed LVM fixture (Tests/fixtures/lvm, made by real LVM):
#   <name>.img      its first 1 MiB + 64 KiB -- label, PV header and the whole
#                   metadata area -- for the harness's first way in, a device;
#   <name>.txt      its metadata text alone, for the second, the parser;
#   <name>.geo      the text behind the 16-byte geometry the
#                   harness's third way in reads: label in sector 1, a 16 KiB
#                   area, the text at the ring's start;
#   <name>.wrap     the same, with the text starting 700 bytes before the
#                   ring's end, so it wraps.
# Needs python3 only.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${1:?usage: make_lvm_seeds.sh <dir>}"
mkdir -p "$OUT"

for gz in "$ROOT"/Tests/fixtures/lvm/*.img.gz; do
  name="$(basename "$gz" .img.gz)"
  gunzip -c "$gz" | head -c $((1024 * 1024 + 65536)) > "$OUT/$name.img" || true
  python3 -I "$ROOT/Tests/lvm_meta.py" text "$OUT/$name.img" > "$OUT/$name.txt" 2>/dev/null || { rm -f "$OUT/$name.txt"; continue; }
  python3 -I - "$OUT/$name.txt" "$OUT/$name" <<'PY'
import sys
text = open(sys.argv[1], 'rb').read()
out = sys.argv[2]
# g[1] = 3: a 16 KiB area (2048 << 3), ring 15872 bytes from offset 512.
ring = (2048 << 3) - 512
plain = bytes([1, 3, 0, 0, 4, 0, 0]) + bytes(9)
v = (16384 - 700 - 512) % ring
wrap = bytes([1, 3, v & 0xff, v >> 8, 4, 0, 0]) + bytes(9)
open(out + '.geo', 'wb').write(plain + text)
open(out + '.wrap', 'wb').write(wrap + text)
PY
done
echo "seeds: $(ls "$OUT" | wc -l | tr -d ' ') LVM seeds in $OUT"
