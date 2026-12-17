#!/usr/bin/env bash
# Builds the LSPosed companion APK with the Gradle wrapper and places it:
#   - dist/carrier_spoof_hook-v<version>.apk  (standalone manual-install artifact)
#   - module/CarrierSpoofHook.apk              (bundled inside the KernelSU module zip)
#
# Before building it verifies that the hook versionCode in app/build.gradle
# matches HOOK_VERSION_CODE in module/common.sh and that a dedicated release
# signing keystore is configured. It never falls back to the debug key.
set -euo pipefail

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HOOK_DIR/.." && pwd)"
DIST_DIR="$ROOT/dist"
MOD_DIR="$ROOT/module"
GRADLE_FILE="$HOOK_DIR/app/build.gradle"
COMMON_SH="$MOD_DIR/common.sh"
PROPS_FILE="$HOOK_DIR/keystore.properties"
EXPECTED_SIGNER_FILE="$HOOK_DIR/expected-signer.sha256"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

command -v cmp >/dev/null 2>&1 || die "required tool not found: cmp"

# Resolve the Android SDK location.
if [ -z "${ANDROID_HOME:-}" ] && [ -z "${ANDROID_SDK_ROOT:-}" ]; then
  for candidate in \
    "$HOME/Library/Android/sdk" \
    "$HOME/Android/Sdk" \
    "/opt/android-sdk" \
    "/usr/lib/android-sdk"; do
    if [ -d "$candidate" ]; then
      export ANDROID_HOME="$candidate"
      break
    fi
  done
fi
if [ -z "${ANDROID_HOME:-}" ] && [ -n "${ANDROID_SDK_ROOT:-}" ]; then
  export ANDROID_HOME="$ANDROID_SDK_ROOT"
fi
if [ -z "${ANDROID_HOME:-}" ]; then
  die "Android SDK not found. Set ANDROID_HOME."
fi
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"

[ -f "$GRADLE_FILE" ] || die "missing Gradle build file: $GRADLE_FILE"
[ -f "$COMMON_SH" ] || die "missing module/common.sh (needed for HOOK_VERSION_CODE check): $COMMON_SH"

# --- Version sync check -----------------------------------------------------
# Extract versionName ('1.0.0' or "1.0.0") and versionCode (1 or = 1) from
# app/build.gradle, and HOOK_VERSION_CODE from module/common.sh.
HOOK_VERSION=""
HOOK_VERSION_CODE=""
VERSION_NAME_RE="^[[:space:]]*versionName[[:space:]]*(=[[:space:]]*)?['\"]([^'\"]+)['\"]"
VERSION_CODE_RE="^[[:space:]]*versionCode[[:space:]]*(=[[:space:]]*)?([0-9]+)([^0-9]|$)"

while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  if [ -z "$HOOK_VERSION" ] && [[ "$line" =~ $VERSION_NAME_RE ]]; then
    HOOK_VERSION="${BASH_REMATCH[2]}"
  fi
  if [ -z "$HOOK_VERSION_CODE" ] && [[ "$line" =~ $VERSION_CODE_RE ]]; then
    HOOK_VERSION_CODE="${BASH_REMATCH[2]}"
  fi
done < "$GRADLE_FILE"

[ -n "$HOOK_VERSION" ] || die "could not extract versionName from $GRADLE_FILE"
[ -n "$HOOK_VERSION_CODE" ] || die "could not extract versionCode from $GRADLE_FILE"

COMMON_HOOK_VERSION_CODE=""
HOOK_CODE_RE='^[[:space:]]*(export[[:space:]]+)?HOOK_VERSION_CODE[[:space:]]*='
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  if [ -z "$COMMON_HOOK_VERSION_CODE" ] && [[ "$line" =~ $HOOK_CODE_RE ]]; then
    raw="${line#*=}"
    raw="${raw%%#*}"
    raw="${raw//[^0-9]/}"
    if [[ "$raw" =~ ^[0-9]+$ ]]; then
      COMMON_HOOK_VERSION_CODE="$raw"
    fi
  fi
done < "$COMMON_SH"

[ -n "$COMMON_HOOK_VERSION_CODE" ] || die "could not extract HOOK_VERSION_CODE from $COMMON_SH"

if [ "$HOOK_VERSION_CODE" != "$COMMON_HOOK_VERSION_CODE" ]; then
  die "hook versionCode mismatch: hook/app/build.gradle versionCode=$HOOK_VERSION_CODE, module/common.sh HOOK_VERSION_CODE=$COMMON_HOOK_VERSION_CODE. Update both together."
fi

# Soft consistency check between the hook versionName and module.prop version.
MODULE_PROP="$MOD_DIR/module.prop"
if [ -f "$MODULE_PROP" ]; then
  MODULE_VERSION="$(sed -n 's/^version=//p' "$MODULE_PROP" | head -n 1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  NORMALIZED_MODULE_VERSION="${MODULE_VERSION#[vV]}"
  if [ -n "$NORMALIZED_MODULE_VERSION" ] && [ "$NORMALIZED_MODULE_VERSION" != "$HOOK_VERSION" ]; then
    echo "WARNING: hook versionName ($HOOK_VERSION) differs from module.prop version ($MODULE_VERSION). Continuing." >&2
  fi
fi

# --- Release signing prerequisites -----------------------------------------
if [ ! -f "$PROPS_FILE" ]; then
  echo "ERROR: Release signing is not configured: $PROPS_FILE is missing." >&2
  echo "Generate a dedicated release keystore (gitignored) with:" >&2
  echo "  $HOOK_DIR/gen-release-keystore.sh" >&2
  echo "or restore your backed-up hook/keystore/ and hook/keystore.properties (see README.md)." >&2
  exit 1
fi

prop_value() {
  local key="$1" line
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$PROPS_FILE" | tail -n 1 || true)"
  line="${line#*=}"
  line="${line%$'\r'}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  printf '%s' "$line"
}

for key in storeFile storePassword keyAlias keyPassword; do
  [ -n "$(prop_value "$key")" ] || die "$PROPS_FILE is missing a value for '$key' (see README.md)"
done

STORE_FILE_VALUE="$(prop_value storeFile)"
case "$STORE_FILE_VALUE" in
  /*) KEYSTORE_PATH="$STORE_FILE_VALUE" ;;
  *) KEYSTORE_PATH="$HOOK_DIR/$STORE_FILE_VALUE" ;;
esac
[ -f "$KEYSTORE_PATH" ] || die "release keystore not found at $KEYSTORE_PATH (referenced by $PROPS_FILE); run $HOOK_DIR/gen-release-keystore.sh or restore your keystore (see README.md)"

# --- Build ------------------------------------------------------------------
cd "$HOOK_DIR"
chmod 0755 ./gradlew
./gradlew --no-daemon --console=plain :app:assembleRelease

APK="$HOOK_DIR/app/build/outputs/apk/release/app-release.apk"
[ -f "$APK" ] || die "expected release APK not found at $APK"

# --- Verify signing identity -------------------------------------------------
APKSIGNER="$(find "$ANDROID_HOME/build-tools" -maxdepth 2 -type f -name apksigner 2>/dev/null | sort -V | tail -n 1 || true)"
[ -n "$APKSIGNER" ] && [ -x "$APKSIGNER" ] || die "apksigner not found under $ANDROID_HOME/build-tools (install Android build-tools 36.0.0)."

CERT_OUT="$("$APKSIGNER" verify --print-certs "$APK" 2>&1)" || die "built APK failed signature verification: $APK ($CERT_OUT)"
if printf '%s\n' "$CERT_OUT" | grep -q 'CN=Android Debug'; then
  die "built APK is signed with the Android debug certificate; refusing to publish $APK"
fi

KEYTOOL="$(command -v keytool || true)"
if [ -z "$KEYTOOL" ] && [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/keytool" ]; then
  KEYTOOL="$JAVA_HOME/bin/keytool"
fi
[ -n "$KEYTOOL" ] && [ -x "$KEYTOOL" ] || die "keytool not found (needed to verify the release signing certificate; install a JDK 17+ or set JAVA_HOME)"

[ -f "$EXPECTED_SIGNER_FILE" ] || die "missing pinned release signer file: $EXPECTED_SIGNER_FILE"
PINNED_SHA256="$(sed -e 's/#.*//' "$EXPECTED_SIGNER_FILE" | tr -d '[:space:]' | tr 'A-F' 'a-f')"
if ! [[ "$PINNED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  die "pinned release signer file must contain exactly one SHA-256 digest: $EXPECTED_SIGNER_FILE"
fi

APK_SHA256="$(printf '%s\n' "$CERT_OUT" | sed -n 's/.*certificate SHA-256 digest:[[:space:]]*//p' | tr -d '[:space:]' | tr 'A-F' 'a-f')"
if ! [[ "$APK_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  die "could not read a single signer SHA-256 digest from apksigner output for $APK"
fi
if [ "$APK_SHA256" != "$PINNED_SHA256" ]; then
  die "APK signer SHA-256 ($APK_SHA256) does not match pinned release certificate ($PINNED_SHA256); refusing to publish $APK"
fi

KEYSTORE_CERT_OUT="$("$KEYTOOL" -J-Duser.language=en -list -v -keystore "$KEYSTORE_PATH" -storepass "$(prop_value storePassword)" -alias "$(prop_value keyAlias)" 2>&1)" || die "keytool failed to read certificate from release keystore $KEYSTORE_PATH: $KEYSTORE_CERT_OUT"
EXPECTED_SHA256="$(printf '%s\n' "$KEYSTORE_CERT_OUT" | sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p' | tr -d ':[:space:]' | tr 'A-F' 'a-f')"
if ! [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  die "could not read a single certificate SHA-256 digest from release keystore $KEYSTORE_PATH"
fi
if [ "$APK_SHA256" != "$EXPECTED_SHA256" ]; then
  die "APK signer SHA-256 ($APK_SHA256) does not match configured release keystore ($EXPECTED_SHA256)"
fi
echo "Release signing certificate SHA-256: $APK_SHA256 (pinned and keystore verified)"

# --- Publish copies ----------------------------------------------------------
mkdir -p "$DIST_DIR" "$MOD_DIR"
OUT_APK="$DIST_DIR/carrier_spoof_hook-v${HOOK_VERSION}.apk"
cp -f "$APK" "$OUT_APK"
cp -f "$APK" "$MOD_DIR/CarrierSpoofHook.apk"
chmod 0644 "$OUT_APK" "$MOD_DIR/CarrierSpoofHook.apk"

cmp -s "$APK" "$OUT_APK" || die "standalone APK copy does not match built APK: $OUT_APK"
cmp -s "$APK" "$MOD_DIR/CarrierSpoofHook.apk" || die "bundled APK copy does not match built APK: $MOD_DIR/CarrierSpoofHook.apk"

echo "Built hook APK:   $OUT_APK"
echo "Bundled hook APK: $MOD_DIR/CarrierSpoofHook.apk"
echo "Hook version:     $HOOK_VERSION (versionCode $HOOK_VERSION_CODE; module HOOK_VERSION_CODE=$COMMON_HOOK_VERSION_CODE)"
ls -l "$OUT_APK" "$MOD_DIR/CarrierSpoofHook.apk"
