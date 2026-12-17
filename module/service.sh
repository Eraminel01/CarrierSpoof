#!/system/bin/sh
# Late-start service stage: non-blocking watchdog.
# Telephony rewrites gsm.sim.operator.* whenever SIM state changes, so we keep
# re-applying the configured per-SIM values every couple of seconds. When the
# module is disabled, apply_props restores the cached real values instead.

MODDIR=${0%/*}
[ -f "$MODDIR/common.sh" ] || MODDIR="/data/adb/modules/carrier_spoof"
. "$MODDIR/common.sh"

mkdir -p "$CONFIG_DIR" 2>/dev/null
# A stop marker written by uninstall is authoritative: exit without removing
# it so a concurrent uninstall cannot be raced into a respoof.
if [ -f "$SERVICE_STOP_FILE" ]; then
  exit 0
fi
echo "$$" > "$SERVICE_PID_FILE" 2>/dev/null

# Install or update the bundled LSPosed hook APK once boot has completed.
# Runs in the background so it never blocks the telephony prop watchdog.
(
  ensure_hook_apk
) &
_hook_pid=$!
echo "$_hook_pid" > "$HOOK_PID_FILE" 2>/dev/null

while true; do
  [ -f "$SERVICE_STOP_FILE" ] && break
  apply_props runtime || true
  sleep 2
done

if [ -n "${_hook_pid:-}" ]; then
  kill "$_hook_pid" 2>/dev/null || true
fi
if [ "$(cat "$SERVICE_PID_FILE" 2>/dev/null)" = "$$" ]; then
  rm -f "$SERVICE_PID_FILE" 2>/dev/null
fi
exit 0
