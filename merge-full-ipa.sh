#!/bin/sh
# Merge the two Terminal_Jailed Full IPA release parts on macOS / Linux.
# Usage:
#   ./merge-full-ipa.sh [directory-containing-parts] [output.ipa]
# If no directory is given, looks in the current directory, then beside this script.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

if [ "${1:-}" != "" ]; then
  DIR=$1
elif [ -f "Terminal_Jailed-full.ipa.part1" ] && [ -f "Terminal_Jailed-full.ipa.part2" ]; then
  DIR=$PWD
else
  DIR=$SCRIPT_DIR
fi

PART1="Terminal_Jailed-full.ipa.part1"
PART2="Terminal_Jailed-full.ipa.part2"
OUT=${2:-Terminal_Jailed-full.ipa}

EXPECT1="b28984846315eaee0347f7284d595488d51811c42fc36efe70a10a2857753d55"
EXPECT2="60fede5dae4899da3859c811127b79b3321dd88ecf7c7ee121380ad0587df569"

cd -- "$DIR"

if [ ! -f "$PART1" ] || [ ! -f "$PART2" ]; then
  echo "Error: prerequisite parts not found in: $DIR" >&2
  echo "  Expected: $PART1 and $PART2" >&2
  exit 1
fi

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  else
    return 1
  fi
}

have_hash=1
HASH1=$(sha256_file "$PART1" || true)
HASH2=$(sha256_file "$PART2" || true)
if [ -n "$HASH1" ] && [ -n "$HASH2" ]; then
  if [ "$HASH1" != "$EXPECT1" ]; then
    echo "Error: SHA-256 mismatch for $PART1" >&2
    echo "  expected: $EXPECT1" >&2
    echo "  actual:   $HASH1" >&2
    echo "The file may be incomplete or corrupted; re-download it from the v1.0.0 Release." >&2
    exit 1
  fi
  if [ "$HASH2" != "$EXPECT2" ]; then
    echo "Error: SHA-256 mismatch for $PART2" >&2
    echo "  expected: $EXPECT2" >&2
    echo "  actual:   $HASH2" >&2
    echo "The file may be incomplete or corrupted; re-download it from the v1.0.0 Release." >&2
    exit 1
  fi
  echo "SHA-256 verification passed for part1 and part2."
  have_hash=0
else
  echo "Warning: no SHA-256 tool found (shasum/sha256sum/openssl); skipping verification." >&2
fi

echo "Merging $PART1 + $PART2 -> $OUT ..."
cat -- "$PART1" "$PART2" > "$OUT"

if [ "$have_hash" -eq 0 ]; then
  OUT_HASH=$(sha256_file "$OUT" || true)
  if [ -n "$OUT_HASH" ]; then
    echo "SHA-256 $OUT: $OUT_HASH"
  fi
fi
echo "Done: $DIR/$OUT"
