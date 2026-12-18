#!/bin/zsh
# 构建保守 light 版（TeX 全移除 + Python A 槽 + PkgSeed Web node_modules + pandoc/dot），并打包 IPA。
# 依赖完整版已组装在 build/Assembled/Terminal_Jailed.app（APFS clone 后裁剪，不修改完整版）。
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
FULL="$ROOT/build/Assembled/Terminal_Jailed.app"
LIGHT="$ROOT/build/Assembled_light/Terminal_Jailed.app"
STAGE="$ROOT/build/ipa_light"
IPA="${LIGHT_IPA:-$ROOT/build/Terminal_Jailed-light.ipa}"
KC="${SIGN_KEYCHAIN:-/tmp/fast_sign.keychain-db}"
IDENTITY="${SIGN_IDENTITY:-901673C6DE0228DD14E6EEF3380021A1F9A2A3F5}"
PROFILE="${PROVISIONING_PROFILE:-/Volumes/COW/model/certs/BY2YMU/BY2YMU.mobileprovision}"
ENT="${SIGN_ENTITLEMENTS:-/tmp/profile_ent.plist}"
BUNDLE_ID=com.jbjf.terminal_jailed_light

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

if [[ ! -d "$FULL/Frameworks" || ! -f "$FULL/.nested_signed" ]]; then
  echo "ERROR: 请先运行 scripts/assemble_sign.sh 生成完整版 build/Assembled/Terminal_Jailed.app" >&2
  exit 1
fi
if [[ ! -d "$XAPP" ]]; then
  echo "ERROR: 缺少 Xcode 构建产物 $XAPP" >&2
  exit 1
fi

if [[ ! -d "$LIGHT" ]]; then
  echo "==> Clone full assembled app (APFS clone)"
  mkdir -p "$ROOT/build/Assembled_light"
  cp -Rc "$FULL" "$LIGHT"
fi
echo "==> Overlay freshly built xcode app"
rsync -a "$XAPP/" "$LIGHT/"
# light 版使用独立 Bundle ID，可与完整版同时安装
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$LIGHT/Info.plist"
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$LIGHT/Info.plist"

echo "==> Prune light app"
python3 "$ROOT/scripts/prune_light.py" "$LIGHT"

# 完整版组装时 vendor 文件覆盖后会重签；这里同样确保 light 克隆里的 libssh/openssl 签名有效
echo "==> Re-signing vendor libs"
rm -rf "$LIGHT/Frameworks/openssl.framework/_CodeSignature"
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$LIGHT/Frameworks/libssh.4.dylib" >/dev/null 2>&1
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$LIGHT/Frameworks/openssl.framework/openssl" >/dev/null 2>&1
codesign -f --keychain "$KC" -s "$IDENTITY" --timestamp=none "$LIGHT/Frameworks/openssl.framework" >/dev/null 2>&1

echo "==> Signing light main binary"
cp "$LIGHT/Terminal_Jailed" /tmp/Terminal_Jailed.light.sign
codesign -f --keychain "$KC" -s "$IDENTITY" -i "$BUNDLE_ID" --entitlements "$ENT" --timestamp=none /tmp/Terminal_Jailed.light.sign 2>&1 | tail -1
cp /tmp/Terminal_Jailed.light.sign "$LIGHT/Terminal_Jailed"
chmod +x "$LIGHT/Terminal_Jailed"
rm -rf "$LIGHT/_CodeSignature"
rm -f "$LIGHT"/localCertificate*
cp "$PROFILE" "$LIGHT/embedded.mobileprovision"
echo "LIGHT_SIGNED_OK $LIGHT"
codesign -dv "$LIGHT/Terminal_Jailed" 2>&1 | grep -E "Identifier=|TeamIdentifier=" | head -2

if [[ "${SKIP_IPA:-0}" != "1" ]]; then
  echo "==> Packaging IPA"
  rm -rf "$STAGE"
  mkdir -p "$STAGE/Payload"
  cp -Rc "$LIGHT" "$STAGE/Payload/Terminal_Jailed.app"
  rm -f "$IPA"
  ( cd "$STAGE" && zip -qry -6 "$IPA" Payload )
  rm -rf "$STAGE"
  echo "IPA_OK $IPA"
  ls -lh "$IPA"
fi
