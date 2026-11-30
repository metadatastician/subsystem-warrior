#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
#
# check-clean.sh - the X-CLEAN oracle (card E1: "qemu-img check clean;
# e2fsck -fn clean"), run on the final VHDX, never on an intermediate raw.
#
#   check-clean.sh <image.vhdx> <expected-virtual-size> <expected-fs-uuid>
#
# Checks, each recorded with its exit status and an output digest:
#   * qemu-img check reports "No errors were found" and exits 0;
#   * qemu-img info reports the expected virtual size;
#   * the raw image extracted from the VHDX passes e2fsck -fn (exit 0);
#   * blkid -p reads the expected filesystem UUID from it;
#   * with VHDX_GEN set, `vhdx-gen verify` finds both header and both
#     region-table checksums valid.
# The tools come from PATH and their versions are recorded: this script does
# not pin them (ruling P10: the pinned toolchain is the toolshed's).
#
# Prints one JCS object. Exit: 0 = X-CLEAN; 1 = not clean; 2 = setup error.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: check-clean.sh <image.vhdx> <expected-virtual-size> <expected-fs-uuid>" >&2
  exit 2
fi
image="$1" want_size="$2" want_uuid="$3"
[ -f "$image" ] || { echo "check-clean: no such file: $image" >&2; exit 2; }
for t in qemu-img e2fsck blkid sha256sum node; do
  command -v "$t" >/dev/null || { echo "check-clean: missing tool: $t" >&2; exit 2; }
done
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
canon="$here/../../../scripts/ijson-jcs-cli.js"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
digest() { sha256sum | cut -c1-64; }

check_out="$(qemu-img check -f vhdx "$image" 2>&1)" && check_rc=0 || check_rc=$?
case "$check_out" in *"No errors were found"*) check_clean=true ;; *) check_clean=false ;; esac

info="$(qemu-img info --output=json -f vhdx "$image" 2>/dev/null)" || info='{}'
got_size="$(node -e 'try{const j=JSON.parse(process.argv[1]);process.stdout.write(String(j["virtual-size"]??""))}catch{}' "$info")"

# A fixed name, so e2fsck's output (which names the device) has a stable digest.
raw="$work/image.raw"
extract_rc=0
qemu-img convert -q -f vhdx -O raw "$image" "$raw" 2>"$work/extract.err" || extract_rc=$?
fsck_rc=-1 fsck_digest="" raw_sha="" got_uuid=""
if [ "$extract_rc" -eq 0 ]; then
  raw_sha="$(digest < "$raw")"
  fsck_out="$(cd "$work" && e2fsck -fn image.raw 2>&1)" && fsck_rc=0 || fsck_rc=$?
  fsck_digest="$(printf '%s' "$fsck_out" | digest)"
  got_uuid="$(blkid -p -o value -s UUID "$raw" 2>/dev/null || true)"
fi

verify_rc=-1
if [ -n "${VHDX_GEN:-}" ]; then
  "$VHDX_GEN" verify "$image" >"$work/verify.json" 2>&1 && verify_rc=0 || verify_rc=$?
fi

clean=true
[ "$check_rc" -eq 0 ] && [ "$check_clean" = true ] || clean=false
[ "$got_size" = "$want_size" ] || clean=false
[ "$extract_rc" -eq 0 ] && [ "$fsck_rc" -eq 0 ] || clean=false
[ "$got_uuid" = "$want_uuid" ] || clean=false
if [ -n "${VHDX_GEN:-}" ] && [ "$verify_rc" -ne 0 ]; then clean=false; fi

IMAGE_SHA="$(digest < "$image")" CHECK_RC="$check_rc" CHECK_CLEAN="$check_clean" \
CHECK_DIGEST="$(printf '%s' "$check_out" | digest)" WANT_SIZE="$want_size" GOT_SIZE="$got_size" \
EXTRACT_RC="$extract_rc" RAW_SHA="$raw_sha" FSCK_RC="$fsck_rc" FSCK_DIGEST="$fsck_digest" \
WANT_UUID="$want_uuid" GOT_UUID="$got_uuid" VERIFY_RC="$verify_rc" CLEAN="$clean" \
QEMU_V="$(qemu-img --version | head -1)" E2FSCK_V="$(e2fsck -V 2>&1 | head -1)" BLKID_V="$(blkid -V | head -1)" \
node -e '
  const e = process.env;
  process.stdout.write(JSON.stringify({
    oracle: "X-CLEAN",
    image_sha256: e.IMAGE_SHA,
    qemu_img_check: { rc: Number(e.CHECK_RC), no_errors_found: e.CHECK_CLEAN === "true", output_sha256: e.CHECK_DIGEST },
    virtual_size: { want: e.WANT_SIZE, got: e.GOT_SIZE },
    extract: { rc: Number(e.EXTRACT_RC), raw_sha256: e.RAW_SHA },
    e2fsck_fn: { rc: Number(e.FSCK_RC), output_sha256: e.FSCK_DIGEST },
    fs_uuid: { want: e.WANT_UUID, got: e.GOT_UUID },
    vhdx_gen_verify: { rc: Number(e.VERIFY_RC), ran: e.VERIFY_RC !== "-1" },
    tools: { qemu_img: e.QEMU_V, e2fsck: e.E2FSCK_V, blkid: e.BLKID_V },
    x_clean: e.CLEAN === "true"
  }));' | node "$canon" canon
echo

[ "$clean" = true ] && exit 0
exit 1
