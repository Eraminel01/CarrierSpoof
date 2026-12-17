#!/system/bin/sh
MODDIR=${0%/*}
[ -f "$MODDIR/common.sh" ] || MODDIR="/data/adb/modules/carrier_spoof"
if [ -f "$MODDIR/common.sh" ]; then
  . "$MODDIR/common.sh"
fi

CONFIG_DIR="${CONFIG_DIR:-${CARRIER_SPOOF_CONFIG_DIR:-/data/adb/carrier_spoof}}"
SERVICE_PID_FILE="${SERVICE_PID_FILE:-$CONFIG_DIR/service.pid}"
HOOK_PID_FILE="${HOOK_PID_FILE:-$CONFIG_DIR/hook_ensure.pid}"
SERVICE_STOP_FILE="${SERVICE_STOP_FILE:-$CONFIG_DIR/stop}"
CARRIER_NAME_FLAG_PROP="${CARRIER_NAME_FLAG_PROP:-persist.sys.carrier_spoof.carrier_name}"
SPOOF_ENABLED_PROP="${SPOOF_ENABLED_PROP:-persist.sys.carrier_spoof.enabled}"
REAL_PROPS_FILE="${REAL_PROPS_FILE:-$CONFIG_DIR/real_props.conf}"
SPOOF_STATE_FILE="${SPOOF_STATE_FILE:-$CONFIG_DIR/spoof_state.conf}"

# Ask the watchdog/background hook installer to stop, then terminate the
# recorded PIDs only if their command line still points at service.sh.
mkdir -p "$CONFIG_DIR" 2>/dev/null
: > "$SERVICE_STOP_FILE" 2>/dev/null

_killed_any=0

signal_service_pids() {
  _ss_sig="$1"
  for _ss_pf in "$SERVICE_PID_FILE" "$HOOK_PID_FILE"; do
    [ -f "$_ss_pf" ] || continue
    _ss_pid="$(cat "$_ss_pf" 2>/dev/null)"
    case "$_ss_pid" in ''|*[!0-9]*) continue ;; esac
    [ "$_ss_pid" -gt 1 ] || continue
    _ss_cmd=""
    if [ -r "/proc/$_ss_pid/cmdline" ]; then
      _ss_cmd="$(tr '\0' ' ' < "/proc/$_ss_pid/cmdline" 2>/dev/null)"
    else
      _ss_cmd="$(ps -p "$_ss_pid" -o command= 2>/dev/null || ps -p "$_ss_pid" -o args= 2>/dev/null)"
    fi
    case "$_ss_cmd" in
      *service.sh*)
        if [ -n "$_ss_sig" ]; then
          kill "$_ss_sig" "$_ss_pid" 2>/dev/null && _killed_any=1
        else
          kill "$_ss_pid" 2>/dev/null && _killed_any=1
        fi
        ;;
    esac
  done
}

signal_service_pids ""
if [ "$_killed_any" = "1" ]; then
  sleep 1
  signal_service_pids "-9"
fi

un_reset_prop() {
  _urp="$1"
  if type set_prop_value >/dev/null 2>&1; then
    set_prop_value runtime "$_urp" 0 >/dev/null 2>&1 && return 0
  fi
  if command -v setprop >/dev/null 2>&1; then
    setprop "$_urp" 0 >/dev/null 2>&1 || true
  fi
  _urp_rp=""
  if type find_resetprop >/dev/null 2>&1; then
    _urp_rp="$(find_resetprop 2>/dev/null)"
  elif command -v resetprop >/dev/null 2>&1; then
    _urp_rp="$(command -v resetprop)"
  fi
  if [ -n "$_urp_rp" ]; then
    "$_urp_rp" -n "$_urp" 0 >/dev/null 2>&1 || true
  fi
  return 0
}

restore_cached_props() {
  # Restore cached originals directly first so cached values are never
  # overwritten by disabled-state reconciliation during uninstall.
  if [ -f "$REAL_PROPS_FILE" ]; then
    while IFS='=' read -r _urk _urv || [ -n "$_urk" ]; do
      case "$_urk" in
        gsm.sim.operator.numeric|gsm.operator.numeric|gsm.sim.operator.iso-country|gsm.operator.iso-country|gsm.sim.operator.alpha|gsm.operator.alpha) ;;
        *) continue ;;
      esac
      [ -n "$_urv" ] || continue
      if [ "$(getprop "$_urk" 2>/dev/null)" = "$_urv" ]; then
        continue
      fi
      if type set_prop_value >/dev/null 2>&1; then
        set_prop_value runtime "$_urk" "$_urv" >/dev/null 2>&1 || true
      elif command -v setprop >/dev/null 2>&1; then
        setprop "$_urk" "$_urv" >/dev/null 2>&1 || true
      fi
    done < "$REAL_PROPS_FILE"
  fi
  if [ -f "$REAL_PROPS_FILE" ] || [ -f "$SPOOF_STATE_FILE" ]; then
    if type apply_props >/dev/null 2>&1; then
      # Restore regardless of config ENABLED; skip boot-id cache clearing so
      # the cached originals are still available during uninstall.
      _BOOT_INIT_DONE=1
      _CONFIG_CACHE_VALID=0
      apply_props runtime 1 >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

# Stop the hook first, then restore real carrier properties before removing
# the cache directory they live in.
un_reset_prop "$SPOOF_ENABLED_PROP"
un_reset_prop "$CARRIER_NAME_FLAG_PROP"
restore_cached_props

if [ -n "$CONFIG_DIR" ] && [ "$CONFIG_DIR" != "/" ]; then
  rm -rf "$CONFIG_DIR"
fi

HOOK_PACKAGE="${HOOK_PACKAGE:-com.eraminel01.carrierspoof}"
if command -v pm >/dev/null 2>&1 && [ -n "$(pm path "$HOOK_PACKAGE" 2>/dev/null)" ]; then
  _pm_out="$(pm uninstall "$HOOK_PACKAGE" 2>&1)"
  _pm_rc=$?
  if [ "$_pm_rc" -ne 0 ]; then
    _pm_out2="$(pm uninstall --user 0 "$HOOK_PACKAGE" 2>&1)"
    _pm_rc2=$?
    if [ "$_pm_rc2" -ne 0 ]; then
      _pm_flat="$(printf '%s; %s' "$_pm_out" "$_pm_out2" | tr '\r\n' '  ')"
      echo "CarrierSpoof: hook uninstall failed: $_pm_flat"
    fi
  fi
fi

exit 0
