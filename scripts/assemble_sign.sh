#!/bin/zsh
setopt null_glob
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RT="${ASHELL_RUNTIME:-}"
if [[ -z "$RT" ]]; then
  if [[ -d "$ROOT/AShellRuntime/Frameworks" && -d "$ROOT/AShellRuntime/root" ]]; then
    RT="$ROOT/AShellRuntime"
  else
    RT="/Volumes/COW/model/AShellRuntime"
  fi
fi
XAPP="$ROOT/build/Build/Products/Release-iphoneos/Terminal_Jailed.app"
FINAL="$ROOT/build/Assembled/Terminal_Jailed.app"
KC="${SIGN_KEYCHAIN:-/tmp/fast_sign.keychain-db}"
IDENTITY="${SIGN_IDENTITY:-901673C6DE0228DD14E6EEF3380021A1F9A2A3F5}"
PROFILE="${PROVISIONING_PROFILE:-/Volumes/COW/model/certs/BY2YMU/BY2YMU.mobileprovision}"
ENT="${SIGN_ENTITLEMENTS:-/tmp/profile_ent.plist}"
BUNDLE_ID=com.jbjf.terminal_jailed

# /tmp 可能被系统清理：自动恢复快速签名钥匙串与描述文件 entitlements
if [[ ! -f "$KC" && -f "$ROOT/../certs/sign_work.keychain-db" ]]; then
  cp "$ROOT/../certs/sign_work.keychain-db" "$KC"
fi
if [[ ! -f "$ENT" && -f "$PROFILE" ]]; then
  _profile_tmp="$(mktemp "${TMPDIR:-/tmp}/profile.XXXXXX.plist")"
  security cms -D -i "$PROFILE" > "$_profile_tmp" 2>/dev/null
  plutil -extract Entitlements xml1 -o "$ENT" "$_profile_tmp" 2>/dev/null
  rm -f "$_profile_tmp"
fi
if [[ ! -f "$KC" || ! -f "$ENT" ]]; then
  echo "ERROR: 缺少签名钥匙串或 entitlements（$KC / $ENT）" >&2
  exit 1
fi

security unlock-keychain -p peak "$KC" >/dev/null 2>&1

if [[ ! -d "$FINAL" ]]; then
  echo "==> First-time assembly (APFS clone runtime root)"
  mkdir -p "$ROOT/build/Assembled"
  cp -Rc "$RT/root" "$FINAL"
  rsync -a "$RT/Frameworks/" "$FINAL/Frameworks/"
fi
echo "==> Overlay freshly built xcode app"
rsync -a "$XAPP/" "$FINAL/"
mkdir -p "$FINAL/Frameworks"
cp "$ROOT/vendor/libssh/libssh.4.dylib" "$FINAL/Frameworks/libssh.4.dylib"
rm -rf "$FINAL/Frameworks/openssl.framework"
rsync -a --exclude '_CodeSignature' "$ROOT/vendor/openssl.framework" "$FINAL/Frameworks/"
chmod +x "$FINAL/Frameworks/openssl.framework/openssl"

# vendor 文件每次都会覆盖，必须重新签名（否则 libssh/openssl 无法被 dlopen，SSH 启动报 libssh is not linked）
rm -rf "$FINAL/Frameworks/openssl.framework/_CodeSignature"
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$FINAL/Frameworks/libssh.4.dylib" >/dev/null 2>&1
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$FINAL/Frameworks/openssl.framework/openssl" >/dev/null 2>&1
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$FINAL/Frameworks/openssl.framework" >/dev/null 2>&1

if [[ ! -f "$FINAL/.nested_signed" ]]; then
  echo "==> Signing nested Mach-O binaries and frameworks (first time)"
  sign_dirs=("$FINAL/Frameworks" "$FINAL/usr" "$FINAL/Library" "$FINAL/bin" "$FINAL/sbin")
  existing=()
  for d in "${sign_dirs[@]}"; do [[ -d "$d" ]] && existing+=("$d"); done
  find "${existing[@]}" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -111 \) -print0 2>/dev/null |
    while IFS= read -r -d '' f; do
      file -b "$f" | grep -q 'Mach-O' || continue
      codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$f" >/dev/null 2>&1 || true
    done
  find "$FINAL/Frameworks" -type d -name '*.framework' -print 2>/dev/null |
    awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2- |
    while IFS= read -r fw; do
      codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$fw" >/dev/null 2>&1 || true
    done
  touch "$FINAL/.nested_signed"
fi

echo "==> Signing main binary"
cp "$FINAL/Terminal_Jailed" /tmp/Terminal_Jailed.main.sign
codesign -f --keychain "$KC" -s "$IDENTITY" -i "$BUNDLE_ID" --entitlements "$ENT" --timestamp=none /tmp/Terminal_Jailed.main.sign 2>&1 | tail -1
cp /tmp/Terminal_Jailed.main.sign "$FINAL/Terminal_Jailed"
chmod +x "$FINAL/Terminal_Jailed"
rm -rf "$FINAL/_CodeSignature"
rm -f "$FINAL"/localCertificate*
cp "$PROFILE" "$FINAL/embedded.mobileprovision"
echo "SIGNED_OK $FINAL"
codesign -dv "$FINAL/Terminal_Jailed" 2>&1 | grep -E "Identifier=|TeamIdentifier=" | head -2
codesign -dv "$FINAL/Frameworks/llama.framework" 2>&1 | grep -E "Identifier=" | head -1 || true
