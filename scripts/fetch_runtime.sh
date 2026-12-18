#!/bin/sh
# Verify and extract the bundled Terminal_Jailed runtime assets (AShellRuntime).
#
# The complete runtime archive is committed to this repository as split files under
# runtime/AShellRuntime.tar.gz.part* (each part < 100 MiB) together with
# runtime/SHA256SUMS. This script checks the checksums and extracts ./AShellRuntime.
#
# Usage:
#   ./scripts/fetch_runtime.sh
#   ./scripts/fetch_runtime.sh --archive-dir DIR   # use split parts from another directory
#
# Environment:
#   FORCE=1   re-extract even if ./AShellRuntime/Frameworks and ./AShellRuntime/root already exist

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ARCHIVE_DIR="$ROOT/runtime"

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi
if [ "${1:-}" = "--archive-dir" ]; then
  ARCHIVE_DIR=${2:-}
  if [ -z "$ARCHIVE_DIR" ] || [ ! -d "$ARCHIVE_DIR" ]; then
    echo "Error: archive directory not found: ${2:-}" >&2
    exit 1
  fi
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

DEST="$ROOT/AShellRuntime"
if [ -d "$DEST/Frameworks" ] && [ -d "$DEST/root" ] && [ "${FORCE:-0}" != "1" ]; then
  echo "AShellRuntime already present at $DEST (set FORCE=1 to re-extract)."
  exit 0
fi
if [ -e "$DEST" ]; then
  echo "Removing incomplete $DEST ..."
  rm -rf "$DEST"
fi

SUMS="$ARCHIVE_DIR/SHA256SUMS"
if [ ! -f "$SUMS" ]; then
  echo "Error: missing $SUMS" >&2
  exit 1
fi

PART_FILES=""
while read -r expect name; do
  [ -n "$name" ] || continue
  src="$ARCHIVE_DIR/$name"
  if [ ! -f "$src" ]; then
    echo "Error: missing runtime part: $src" >&2
    exit 1
  fi
  got=$(sha256_file "$src" || true)
  if [ "$got" != "$expect" ]; then
    echo "Error: SHA-256 mismatch for $name" >&2
    echo "  expected: $expect" >&2
    echo "  actual:   $got" >&2
    exit 1
  fi
  echo "  OK $name ($(wc -c < "$src" | tr -d ' ') bytes)"
  PART_FILES="$PART_FILES $src"
done < "$SUMS"

if [ -z "$PART_FILES" ]; then
  echo "Error: SHA256SUMS lists no runtime parts" >&2
  exit 1
fi

echo "Extracting AShellRuntime into $ROOT ..."
# shellcheck disable=SC2086
cat $PART_FILES | tar -xzf - -C "$ROOT"

if [ -d "$DEST/Frameworks" ] && [ -d "$DEST/root" ]; then
  echo "Done: $DEST"
  echo "Next: xcodebuild ... && ./scripts/assemble_sign.sh && ./scripts/make_light.sh"
else
  echo "Error: extraction did not produce $DEST/Frameworks and $DEST/root" >&2
  exit 1
fi
