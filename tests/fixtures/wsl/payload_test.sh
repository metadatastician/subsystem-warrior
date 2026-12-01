#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
#
# payload_test.sh - the E1 payload materialiser, tested both ways, offline.
#
# A written tree must match the spec, two writes must be identical, and the
# content rule must be reproducible with coreutils alone. A tampered tree
# (content, mode, mtime, an extra file, a missing file) must fail `check`.
# Usage: payload_test.sh [JS_RUNTIME...]   (default: node, and bun if present)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
spec="$here/payload.json"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
check() {
  local label="$1"; shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}
# expect_rc WANT LABEL COMMAND...: pass if the command exits WANT.
expect_rc() {
  local want="$1" label="$2" got=0; shift 2
  "$@" >/dev/null 2>&1 || got=$?
  check "$label -> exit $got, expected $want" [ "$got" = "$want" ]
}

runtimes=("$@")
if [ "${#runtimes[@]}" -eq 0 ]; then
  runtimes=(node)
  command -v bun >/dev/null && runtimes+=(bun)
fi
for rt in "${runtimes[@]}"; do
  command -v "$rt" >/dev/null || { echo "payload_test: missing runtime: $rt" >&2; exit 2; }
done
rt="${runtimes[0]}"
js() { "$rt" "$here/payload.js" "$@"; }

js write "$spec" "$tmp/a" > "$tmp/a.json"
js write "$spec" "$tmp/b" > "$tmp/b.json"
check "two writes give the same listing" cmp -s "$tmp/a.json" "$tmp/b.json"
check "two writes give the same tree" diff -r "$tmp/a" "$tmp/b"
expect_rc 0 "check on a fresh tree" js check "$spec" "$tmp/a"
expect_rc 2 "write into an existing directory" js write "$spec" "$tmp/a"

# Every runtime gives the same listing.
for other in "${runtimes[@]:1}"; do
  "$other" "$here/payload.js" write "$spec" "$tmp/$other" > "$tmp/$other.json"
  check "$other gives the same listing as $rt" cmp -s "$tmp/a.json" "$tmp/$other.json"
done

# The content rule, reproduced with printf and sha256sum: SHA-256(seed:path:k).
seed="$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1])).seed)' "$spec")"
want="$( { printf '%s:%s:0' "$seed" data/tiny.bin | sha256sum | cut -c1-64;
           printf '%s:%s:1' "$seed" data/tiny.bin | sha256sum | cut -c1-64; } | tr -d '\n' | cut -c1-80)"
got="$(od -An -tx1 -v "$tmp/a/data/tiny.bin" | tr -d ' \n')"
check "tiny.bin is the first 40 stream bytes, by sha256sum" [ "$want" = "$got" ]
# Inside a run the bytes sit at their stream offsets: six-runs.bin, run 2 at 256 KiB.
k=$(( 262144 / 32 ))
want="$(printf '%s:%s:%s' "$seed" data/six-runs.bin "$k" | sha256sum | cut -c1-64)"
got="$(od -An -tx1 -v -j 262144 -N 32 "$tmp/a/data/six-runs.bin" | tr -d ' \n')"
check "six-runs.bin run 2 holds stream block $k, by sha256sum" [ "$want" = "$got" ]

# Holes are holes: six 4 KiB runs allocate 24 KiB, not 1 MiB.
alloc=$(( $(stat -c %b "$tmp/a/data/six-runs.bin") * $(stat -c %B "$tmp/a/data/six-runs.bin") ))
check "six-runs.bin allocates 24 KiB ($alloc bytes)" [ "$alloc" -eq 24576 ]

check "500 htree entries" [ "$(find "$tmp/a/htree" -type f | wc -l)" -eq 500 ]
check "every htree name is 100 bytes" [ "$(find "$tmp/a/htree" -type f -printf '%f\n' | awk '{print length($0)}' | sort -u)" = 100 ]

# Tampering must fail check, each for its own reason.
tamper() {
  local name="$1"; shift
  rm -rf "$tmp/t"; cp -a "$tmp/a" "$tmp/t"
  "$@"
  local out rc=0
  out="$(js check "$spec" "$tmp/t" 2>&1 >/dev/null)" || rc=$?
  check "tampered ($name) -> exit $rc, expected 1" [ "$rc" = 1 ]
  case "$out" in *"$name"*) pass "tampered ($name) is reported as such" ;; *) fail "tampered ($name) not reported: $out" ;; esac
}
t="$(node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1])).mtime))' "$spec")"
tamper "content differs" sh -c "printf X | dd of='$tmp/t/data/large.bin' bs=1 seek=1000 conv=notrunc status=none; touch -d @$t '$tmp/t/data/large.bin'"
tamper "mode 600" chmod 600 "$tmp/t/etc/wsl.conf"
tamper "mtime" touch -d @0 "$tmp/t/data/tiny.bin"
tamper "not in the spec" sh -c "touch '$tmp/t/data/extra'; touch -d @$t '$tmp/t/data' '$tmp/t/data/extra'"
tamper "missing" sh -c "rm '$tmp/t/etc/wsl.conf'; touch -d @$t '$tmp/t/etc'"

if [ "$fails" -ne 0 ]; then echo "FAIL: $fails payload check(s)"; exit 1; fi
echo "PASS: payload checks"
