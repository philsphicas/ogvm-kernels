#!/bin/bash
# Check verify_bundle (scripts/bundle.sh) against a real CM81xx bundle:
#   scripts/test-bundle.sh CM81xx-<version>-production-signed.raucb
# The bundle must verify. A copy with one payload byte changed, a copy whose
# SquashFS extends beyond the signed payload, a truncated copy and a wrong
# signer pin must each be rejected, with the expected reason.
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 BUNDLE.raucb" >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
bundle=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# check NAME WANT FILE [PIN]: verify_bundle FILE must fail with WANT, or
# succeed if WANT is empty.
check() {
	local name=$1 want=$2 file=$3 pin=${4:-} work out status=0
	work=$(mktemp -d "$tmp/work.XXXXXX")
	out=$(OGVM_SIGNER_SHA256=$pin bash -c 'set -euo pipefail; source "$1/scripts/bundle.sh"; [ -n "$OGVM_SIGNER_SHA256" ] || unset OGVM_SIGNER_SHA256; verify_bundle "$2" "$3"; echo "verified $bundle_firmware $bundle_release"' \
		_ "$repo" "$file" "$work" 2>&1) || status=$?
	if [ -z "$want" ]; then
		[ "$status" = 0 ] || { echo "FAIL $name: rejected: $out" >&2; return 1; }
	else
		[ "$status" != 0 ] && grep -qF -- "$want" <<<"$out" || { echo "FAIL $name: want \"$want\", got ($status): $out" >&2; return 1; }
	fi
	echo "ok   $name: ${out##*$'\n'}"
}

# poke FILE OFFSET BYTES: overwrite bytes (printf escapes) in place.
poke() { printf "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none; }

check "real bundle" "" "$bundle"
copy=$tmp/copy.raucb
cp "$bundle" "$copy"
size=$(stat -c %s "$copy")
original=$(od -An -tx1 -j $((size / 2)) -N1 "$copy" | tr -d ' ')
poke "$copy" $((size / 2)) '\x5a'
[ "$original" != 5a ] || poke "$copy" $((size / 2)) '\xa5'
check "payload byte changed" "official bundle verification failed" "$copy"
cp "$bundle" "$copy"
poke "$copy" 40 '\xff\xff\xff\xff\x00\x00\x00\x00'
check "SquashFS beyond the payload" "extends beyond the signed payload" "$copy"
head -c $((size - 1)) "$bundle" >"$copy"
check "truncated" "no valid signature trailer" "$copy"
check "wrong signer pin" "does not carry the pinned signer certificate" "$bundle" "$(printf '0%.0s' {1..64})"
echo "All bundle checks passed."
