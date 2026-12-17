#!/system/bin/sh
# Command backend for the CarrierSpoof WebUI.
# Usage:
#   webui.sh read
#   webui.sh apply
#   webui.sh save <enabled> <s0_num> <s0_iso> <same> <s1_num> <s1_iso> <spoof_carrier_name> <s0_alpha> <s1_alpha>

MODDIR=${0%/*}
[ -f "$MODDIR/common.sh" ] || MODDIR="/data/adb/modules/carrier_spoof"
. "$MODDIR/common.sh"

write_config() {
  [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
  tmp="$CONFIG_FILE.tmp.$$"
  {
    printf '%s\n' "# CarrierSpoof configuration"
    printf 'ENABLED=%s\n' "$ENABLED"
    printf 'SLOT0_NUMERIC=%s\n' "$SLOT0_NUMERIC"
    printf 'SLOT0_COUNTRY=%s\n' "$SLOT0_COUNTRY"
    printf 'SAME_AS_SLOT0=%s\n' "$SAME_AS_SLOT0"
    printf 'SLOT1_NUMERIC=%s\n' "$SLOT1_NUMERIC"
    printf 'SLOT1_COUNTRY=%s\n' "$SLOT1_COUNTRY"
    printf 'SLOT0_ALPHA=%s\n' "$SLOT0_ALPHA"
    printf 'SLOT1_ALPHA=%s\n' "$SLOT1_ALPHA"
    printf 'SPOOF_CARRIER_NAME=%s\n' "$SPOOF_CARRIER_NAME"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  chmod 0644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$CONFIG_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  return 0
}

print_status() {
  [ "$_CONFIG_CACHE_VALID" = "1" ] || load_config
  init_boot_state
  load_runtime_state
  snapshot_props
  compute_restore_status
  echo "ENABLED=$ENABLED"
  echo "SLOT0_NUMERIC=$SLOT0_NUMERIC"
  echo "SLOT0_COUNTRY=$SLOT0_COUNTRY"
  echo "SAME_AS_SLOT0=$SAME_AS_SLOT0"
  echo "SLOT1_NUMERIC=$SLOT1_NUMERIC"
  echo "SLOT1_COUNTRY=$SLOT1_COUNTRY"
  echo "SLOT0_ALPHA=$SLOT0_ALPHA"
  echo "SLOT1_ALPHA=$SLOT1_ALPHA"
  echo "SPOOF_CARRIER_NAME=$SPOOF_CARRIER_NAME"
  echo "PROP_SIM_NUMERIC=$_SP_SIM_NUM"
  echo "PROP_SIM_ISO=$_SP_SIM_ISO"
  echo "PROP_SIM_ALPHA=$_SP_SIM_ALPHA"
  echo "PROP_SIM_STATE=$_SP_SIM_STATE"
  echo "PROP_NET_NUMERIC=$_SP_NET_NUM"
  echo "PROP_NET_ISO=$_SP_NET_ISO"
  echo "PROP_NET_ALPHA=$_SP_NET_ALPHA"
  echo "MULTISIM=$_SP_MULTISIM"
  echo "PROPS_RESTORED=$RESTORE_PROPS_RESTORED"
  echo "REBOOT_REQUIRED=$RESTORE_REBOOT_REQUIRED"
  _warn="$RESTORE_WARNINGS"
  if [ -n "$_APPLY_WARNINGS" ]; then
    _warn="$_APPLY_WARNINGS"
  fi
  if [ -n "$_warn" ]; then
    _warn="$(printf '%s' "$_warn" | tr '\r\n' '  ' | tr '=' ':')"
    _warn="$(printf '%.160s' "$_warn")"
    [ -n "$_warn" ] && echo "WARN=$_warn"
  fi
  version=""
  if [ -r "$MODDIR/module.prop" ]; then
    while IFS='=' read -r _mk _mv || [ -n "$_mk" ]; do
      if [ "$_mk" = "version" ]; then
        version="$_mv"
        break
      fi
    done < "$MODDIR/module.prop"
  fi
  echo "MODULE_VERSION=$version"
}

apply_error_detail() {
  _detail="$_APPLY_WARNINGS"
  if [ -n "$_APPLY_ERRORS" ]; then
    _detail="${_detail}${_detail:+; }$_APPLY_ERRORS"
  fi
  _detail="$(printf '%s' "$_detail" | tr '\r\n' '  ' | tr '=' ':')"
  _detail="$(printf '%.200s' "$_detail")"
  APPLY_ERROR_DETAIL="$_detail"
}

cmd="${1:-}"
if [ "$#" -gt 0 ]; then
  shift
fi

case "$cmd" in
  read)
    print_status
    ;;

  apply)
    apply_props runtime
    rc=$?
    if [ "$rc" -ne 0 ]; then
      apply_error_detail
      echo "ERR=Failed to apply one or more properties${APPLY_ERROR_DETAIL:+: $APPLY_ERROR_DETAIL} (see $LOG_FILE)"
      exit 1
    fi
    print_status
    ;;

  save)
    if [ "$#" -lt 9 ]; then
      echo "ERR=Missing save arguments (need enabled, sim1 numeric/iso, same, sim2 numeric/iso, carrier-name flag, sim1/sim2 operator names)"
      exit 1
    fi
    load_config
    ENABLED="$1"
    SLOT0_NUMERIC="$2"
    SLOT0_COUNTRY="$3"
    SAME_AS_SLOT0="$4"
    SLOT1_NUMERIC="$5"
    SLOT1_COUNTRY="$6"
    SPOOF_CARRIER_NAME="$7"
    SLOT0_ALPHA="$8"
    SLOT1_ALPHA="$9"

    SLOT0_COUNTRY="$(printf '%s' "$SLOT0_COUNTRY" | tr 'A-Z' 'a-z')"
    SLOT1_COUNTRY="$(printf '%s' "$SLOT1_COUNTRY" | tr 'A-Z' 'a-z')"

    case "$ENABLED" in 0|1) ;; *) echo "ERR=Invalid enabled flag"; exit 1 ;; esac
    case "$SAME_AS_SLOT0" in 0|1) ;; *) echo "ERR=Invalid same-as-SIM-1 flag"; exit 1 ;; esac
    case "$SPOOF_CARRIER_NAME" in 0|1) ;; *) echo "ERR=Invalid spoof-carrier-name flag"; exit 1 ;; esac
    SLOT0_ALPHA="$(printf '%s' "$SLOT0_ALPHA" | sed 's/^ *//; s/ *$//')"
    SLOT1_ALPHA="$(printf '%s' "$SLOT1_ALPHA" | sed 's/^ *//; s/ *$//')"
    valid_alpha "$SLOT0_ALPHA" || { echo "ERR=SIM 1 operator name must be 1-32 chars: letters, digits, space and . _ + & ( ) / - (must not start with '-')"; exit 1; }
    valid_alpha "$SLOT1_ALPHA" || { echo "ERR=SIM 2 operator name must be 1-32 chars: letters, digits, space and . _ + & ( ) / - (must not start with '-')"; exit 1; }

    valid_numeric "$SLOT0_NUMERIC" || { echo "ERR=SIM 1 operator numeric must be 5 or 6 digits"; exit 1; }
    valid_iso "$SLOT0_COUNTRY" || { echo "ERR=SIM 1 country must be a 2-letter ISO code"; exit 1; }
    valid_numeric "$SLOT1_NUMERIC" || { echo "ERR=SIM 2 operator numeric must be 5 or 6 digits"; exit 1; }
    valid_iso "$SLOT1_COUNTRY" || { echo "ERR=SIM 2 country must be a 2-letter ISO code"; exit 1; }

    if ! write_config; then
      echo "ERR=Failed to write configuration to $CONFIG_FILE"
      exit 1
    fi

    _CONFIG_CACHE_VALID=0
    apply_props runtime
    rc=$?
    if [ "$rc" -ne 0 ]; then
      apply_error_detail
      echo "ERR=Configuration saved, but failed to apply one or more properties${APPLY_ERROR_DETAIL:+: $APPLY_ERROR_DETAIL} (see $LOG_FILE)"
      exit 1
    fi
    print_status
    exit 0
    ;;

  *)
    echo "ERR=Unknown command"
    exit 1
    ;;
esac
