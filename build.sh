#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
MOD_DIR="$ROOT/module"
DIST_DIR="$ROOT/dist"
HOOK_SCRIPT="$ROOT/hook/build-hook.sh"

# Fixed archive timestamp (2026-01-01T00:00:00Z) so repeated builds of the same
# sources produce byte-identical zips. Override with SOURCE_DATE_EPOCH if needed.
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1767225600}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

case "$SOURCE_DATE_EPOCH" in
  ''|*[!0-9]*) die "SOURCE_DATE_EPOCH must be an integer UNIX timestamp (got: $SOURCE_DATE_EPOCH)" ;;
esac

for tool in zip unzip cmp find date awk; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

[ -f "$MOD_DIR/module.prop" ] || die "missing module.prop: $MOD_DIR/module.prop"
[ -f "$HOOK_SCRIPT" ] || die "missing hook build script: $HOOK_SCRIPT"
chmod 0755 "$HOOK_SCRIPT" 2>/dev/null || true

# Remove stale artifacts so local/CI builds can never ship an old zip or APK.
mkdir -p "$DIST_DIR"
rm -f "$DIST_DIR"/carrier_spoof-*.zip "$DIST_DIR"/carrier_spoof_hook-*.apk
rm -f "$MOD_DIR/CarrierSpoofHook.apk"

# Build the LSPosed companion APK (validates version sync and signing) and
# bundle it into the module directory.
"$HOOK_SCRIPT"

if [ ! -s "$MOD_DIR/CarrierSpoofHook.apk" ]; then
  die "bundled hook APK missing or empty: $MOD_DIR/CarrierSpoofHook.apk"
fi

VERSION="$(sed -n 's/^version=//p' "$MOD_DIR/module.prop" | head -n 1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
[ -n "$VERSION" ] || die "could not read 'version=' from $MOD_DIR/module.prop"
MODULE_VERSION_CODE="$(sed -n 's/^versionCode=//p' "$MOD_DIR/module.prop" | head -n 1 | tr -d '\r' | tr -cd '0-9')"
[ -n "$MODULE_VERSION_CODE" ] || die "could not read numeric 'versionCode=' from $MOD_DIR/module.prop"

OUT="$DIST_DIR/carrier_spoof-${VERSION}.zip"

# Convert SOURCE_DATE_EPOCH to a touch(1) timestamp, supporting BSD/macOS and GNU date.
if TZ=UTC date -u -r "$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S >/dev/null 2>&1; then
  STAMP="$(TZ=UTC date -u -r "$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S)"
elif TZ=UTC date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S >/dev/null 2>&1; then
  STAMP="$(TZ=UTC date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S)"
else
  die "could not convert SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH to a UTC timestamp"
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/carrier_spoof-stage.XXXXXX")"
ENTRIES_FILE="$(mktemp "${TMPDIR:-/tmp}/carrier_spoof-entries.XXXXXX")"
ACTUAL_ENTRIES_FILE="$(mktemp "${TMPDIR:-/tmp}/carrier_spoof-actual.XXXXXX")"
trap 'rm -rf "$STAGE" "$ENTRIES_FILE" "$ACTUAL_ENTRIES_FILE"' EXIT

# --- Stage the module layout with fixed permissions and mtimes --------------
stage_file() {
  local rel="$1" mode="$2"
  mkdir -p "$STAGE/$(dirname "$rel")"
  cp "$MOD_DIR/$rel" "$STAGE/$rel"
  chmod "$mode" "$STAGE/$rel"
}

stage_file module.prop 0644
for script in customize.sh common.sh post-fs-data.sh service.sh webui.sh uninstall.sh; do
  stage_file "$script" 0755
done
stage_file META-INF/com/google/android/update-binary 0755
stage_file META-INF/com/google/android/updater-script 0644
stage_file CarrierSpoofHook.apk 0644

cp -R "$MOD_DIR/webroot" "$STAGE/webroot"
find "$STAGE/webroot" \( -name '.DS_Store' -o -name '._*' -o -name '__MACOSX' \) -exec rm -rf {} +
find "$STAGE/webroot" -type d -exec chmod 0755 {} +
find "$STAGE/webroot" -type f -exec chmod 0644 {} +

find "$STAGE" -exec env TZ=UTC touch -h -t "$STAMP" {} +

# --- Create deterministic zip (explicit sorted entry list including dirs) ---
(
  cd "$STAGE"
  find . -mindepth 1 -print \
    | sed 's|^\./||' \
    | LC_ALL=C sort \
    | while IFS= read -r rel; do
        if [ -d "$rel" ]; then
          printf '%s/\n' "$rel"
        else
          printf '%s\n' "$rel"
        fi
      done
) > "$ENTRIES_FILE"

( cd "$STAGE" && TZ=UTC zip -X -q -9 "$OUT" -@ < "$ENTRIES_FILE" )

# --- Verify archive integrity, entry order, contents and script modes ------
unzip -tq "$OUT" >/dev/null || die "module zip failed integrity check: $OUT"

unzip -Z1 "$OUT" > "$ACTUAL_ENTRIES_FILE"
if ! cmp -s "$ENTRIES_FILE" "$ACTUAL_ENTRIES_FILE"; then
  echo "Expected entries:" >&2
  cat "$ENTRIES_FILE" >&2
  echo "Actual entries:" >&2
  cat "$ACTUAL_ENTRIES_FILE" >&2
  die "module zip entry list/order differs from staged files: $OUT"
fi

while IFS= read -r entry; do
  case "$entry" in
    */) continue ;;
  esac
  if ! unzip -p "$OUT" "$entry" | cmp -s - "$STAGE/$entry"; then
    die "module zip content mismatch for $entry in $OUT"
  fi
done < "$ENTRIES_FILE"

for script in customize.sh common.sh post-fs-data.sh service.sh webui.sh uninstall.sh META-INF/com/google/android/update-binary; do
  mode="$(unzip -Z "$OUT" "$script" | awk '$1 ~ /^-/ { print $1; exit }')"
  [ "$mode" = "-rwxr-xr-x" ] || die "module zip entry is not executable (mode ${mode:-missing}): $script"
done

echo "Built: $OUT (module $VERSION, versionCode $MODULE_VERSION_CODE, mtime $(TZ=UTC date -u -r "$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$SOURCE_DATE_EPOCH"))"
unzip -l "$OUT"
