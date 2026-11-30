#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
#
# step1.sh - card E1, method step 1, on whatever toolchain is on PATH.
#
#   step1.sh <vhdx-gen> <out-dir>
#
# Gates (each one exits 1 when it fails):
#   G1 ext4 determinism matches the source-derived prediction: two payload
#      materialisations give byte-identical raw images iff mke2fs >= 1.47.1.
#      Before 1.47.1, mke2fs -d copies each file's host ctime; from 1.47.1 it
#      clamps times to E2FSPROGS_FAKE_TIME (e2fsprogs misc/create_inode.c,
#      clamped_time(); absent at v1.47.0, present at v1.47.1).
#   G2 every byte two qemu-img conversions of one raw image differ in falls in
#      a known random field (headers, log region, Page83Data); none is UNKNOWN.
#   G3 the normalised conversions are byte-identical.
#   G4 mutation "skip the normaliser once": a raw conversion and a normalised
#      one differ, so the identity check in G3 would catch the skip.
#   G5 the normalised image is X-CLEAN (check-clean.sh, with vhdx-gen verify).
# Writes <out-dir>/step1.json (JCS). On a stock runner this is an observation
# of that runner's tools, not of the toolshed's pinned toolchain (ruling P10).
# Exit: 0 = all gates pass; 1 = a gate failed; 2 = setup error.
set -euo pipefail

if [ "$#" -ne 2 ]; then echo "usage: step1.sh <vhdx-gen> <out-dir>" >&2; exit 2; fi
gen="$1" out="$2"
[ -x "$gen" ] || { echo "step1: not executable: $gen" >&2; exit 2; }
for t in qemu-img mke2fs e2fsck blkid node sha256sum cmp sort; do
  command -v "$t" >/dev/null || { echo "step1: missing tool: $t" >&2; exit 2; }
done
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
canon="$here/../../../scripts/ijson-jcs-cli.js"
mkdir -p "$out"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fixture="X-CLEAN"
size=$((64 * 1024 * 1024))
fake_time="$(node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1])).mtime))' "$here/payload.json")"
fs_uuid="$("$gen" uuid "$fixture")"
hash_seed="$("$gen" uuid "$fixture/hash_seed")"
mke2fs_v="$(mke2fs -V 2>&1 | head -1)"
e2fs_version="$(printf '%s\n' "$mke2fs_v" | awk '{print $2}')"
clamps=false
if [ "$(printf '%s\n%s\n' 1.47.1 "$e2fs_version" | sort -V | head -1)" = 1.47.1 ]; then clamps=true; fi

# Two materialisations, a second apart, each made into a raw ext4 image.
for n in 1 2; do
  node "$here/payload.js" write "$here/payload.json" "$work/payload$n" > "$work/payload$n.json"
  [ "$n" -eq 1 ] && sleep 1
  truncate -s "$size" "$work/r$n.raw"
  E2FSPROGS_FAKE_TIME="$fake_time" E2FSCK_TIME="$fake_time" mke2fs -q -F -t ext4 \
    -U "$fs_uuid" -E "hash_seed=$hash_seed,root_owner=0:0" -d "$work/payload$n" "$work/r$n.raw"
done
ext4_diff="$(cmp -l "$work/r1.raw" "$work/r2.raw" | wc -l | tr -d ' ' || true)"
g1=false
if [ "$clamps" = true ] && [ "$ext4_diff" -eq 0 ]; then g1=true; fi
if [ "$clamps" = false ] && [ "$ext4_diff" -gt 0 ]; then g1=true; fi

# Two conversions of one raw image.
for n in a b; do
  qemu-img convert -q -f raw -O vhdx -o subformat=dynamic,block_size=1M "$work/r1.raw" "$work/$n.vhdx"
done
"$gen" diff "$work/a.vhdx" "$work/b.vhdx" > "$work/diff-raw.json"
known='["header1.Checksum","header1.SequenceNumber","header1.FileWriteGuid","header1.DataWriteGuid","header2.Checksum","header2.SequenceNumber","header2.FileWriteGuid","header2.DataWriteGuid","log","metadata.Page83Data"]'
g2="$(KNOWN="$known" node -e '
  const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const known = new Set(JSON.parse(process.env.KNOWN));
  const fields = [...new Set(d.ranges.flatMap((r) => r.fields))];
  const ok = d.unknown_bytes === 0 && d.differing_bytes > 0 && fields.every((f) => known.has(f));
  process.stdout.write(ok ? "true" : "false");' "$work/diff-raw.json")"

# Normalise both; they must be identical, and a skipped normalisation must show.
"$gen" normalise "$fixture" "$work/a.vhdx" "$work/an.vhdx" >/dev/null
"$gen" normalise "$fixture" "$work/b.vhdx" "$work/bn.vhdx" >/dev/null
"$gen" diff "$work/an.vhdx" "$work/bn.vhdx" > "$work/diff-normalised.json"
"$gen" diff "$work/a.vhdx" "$work/bn.vhdx" > "$work/diff-skip.json"
count() { node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).differing_bytes))' "$1"; }
normalised_diff="$(count "$work/diff-normalised.json")"
skip_diff="$(count "$work/diff-skip.json")"
g3=false; [ "$normalised_diff" -eq 0 ] && g3=true
g4=false; [ "$skip_diff" -gt 0 ] && g4=true

clean_rc=0
VHDX_GEN="$gen" bash "$here/check-clean.sh" "$work/an.vhdx" "$size" "$fs_uuid" > "$work/x-clean.json" || clean_rc=$?
g5=false; [ "$clean_rc" -eq 0 ] && g5=true
cp "$work/diff-raw.json" "$work/x-clean.json" "$out/"

G1="$g1" G2="$g2" G3="$g3" G4="$g4" G5="$g5" MKE2FS_V="$mke2fs_v" CLAMPS="$clamps" EXT4_DIFF="$ext4_diff" \
NORM_DIFF="$normalised_diff" SKIP_DIFF="$skip_diff" FS_UUID="$fs_uuid" HASH_SEED="$hash_seed" FAKE_TIME="$fake_time" \
QEMU_V="$(qemu-img --version | head -1)" \
node -e '
  const fs = require("fs"), e = process.env;
  const raw = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  const clean = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
  const b = (v) => v === "true";
  process.stdout.write(JSON.stringify({
    experiment: "E1 step 1",
    toolchain: { mke2fs: e.MKE2FS_V, qemu_img: e.QEMU_V, pinned: false, note: "stock runner tools, not the P10 toolshed pin" },
    inputs: { fixture: "X-CLEAN", fs_uuid: e.FS_UUID, hash_seed: e.HASH_SEED, fake_time: Number(e.FAKE_TIME) },
    gates: {
      g1_ext4_determinism: { pass: b(e.G1), mke2fs_clamps_times: b(e.CLAMPS), differing_bytes_between_two_materialisations: Number(e.EXT4_DIFF) },
      g2_random_fields_known: { pass: b(e.G2), differing_bytes: raw.differing_bytes, unknown_bytes: raw.unknown_bytes, fields: [...new Set(raw.ranges.flatMap((r) => r.fields))] },
      g3_normalised_identical: { pass: b(e.G3), differing_bytes: Number(e.NORM_DIFF) },
      g4_skip_normaliser_detected: { pass: b(e.G4), differing_bytes: Number(e.SKIP_DIFF) },
      g5_x_clean: { pass: b(e.G5), x_clean: clean.x_clean }
    }
  }));' "$work/diff-raw.json" "$work/x-clean.json" | node "$canon" canon > "$out/step1.json"
printf '\n' >> "$out/step1.json"
cat "$out/step1.json"

for g in "$g1" "$g2" "$g3" "$g4" "$g5"; do [ "$g" = true ] || exit 1; done
echo "step1: all gates pass"
