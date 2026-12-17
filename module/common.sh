#!/system/bin/sh
# CarrierSpoof shared helpers.
# Sourced by post-fs-data.sh, service.sh and webui.sh.

# CARRIER_SPOOF_CONFIG_DIR is a testability hook; production uses /data/adb/carrier_spoof.
CONFIG_DIR="${CARRIER_SPOOF_CONFIG_DIR:-/data/adb/carrier_spoof}"
CONFIG_FILE="$CONFIG_DIR/config.conf"
LOG_FILE="$CONFIG_DIR/service.log"
REAL_PROPS_FILE="$CONFIG_DIR/real_props.conf"
SPOOF_STATE_FILE="$CONFIG_DIR/spoof_state.conf"
BOOT_ID_FILE="$CONFIG_DIR/boot_id"
SERVICE_PID_FILE="$CONFIG_DIR/service.pid"
HOOK_PID_FILE="$CONFIG_DIR/hook_ensure.pid"
SERVICE_STOP_FILE="$CONFIG_DIR/stop"
BOOT_ID_SRC="${CARRIER_SPOOF_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

# Bundled LSPosed companion hook.
HOOK_PACKAGE="com.eraminel01.carrierspoof"
HOOK_VERSION_CODE=1
HOOK_APK_NAME="CarrierSpoofHook.apk"
CARRIER_NAME_FLAG_PROP="persist.sys.carrier_spoof.carrier_name"
# Persistent switch observed by the companion hook. 1 while spoofing is active,
# 0 before any restore so the hook stops overriding values.
SPOOF_ENABLED_PROP="persist.sys.carrier_spoof.enabled"

# Defaults (US / T-Mobile).
ENABLED=1
SLOT0_NUMERIC=310030
SLOT0_COUNTRY=us
SAME_AS_SLOT0=1
SLOT1_NUMERIC=310030
SLOT1_COUNTRY=us
# Per-SIM operator/carrier display names (customizable in WebUI).
SLOT0_ALPHA="T-Mobile"
SLOT1_ALPHA="T-Mobile"
# Optional SubscriptionInfo carrierName/displayName spoof (0 = real names).
SPOOF_CARRIER_NAME=0

TELEPHONY_PROPS="gsm.sim.operator.numeric gsm.operator.numeric gsm.sim.operator.iso-country gsm.operator.iso-country gsm.sim.operator.alpha gsm.operator.alpha"

# Cached original (real) values and last spoofed values, loaded from disk.
RP_SIM_NUM=""
RP_NET_NUM=""
RP_SIM_ISO=""
RP_NET_ISO=""
RP_SIM_ALPHA=""
RP_NET_ALPHA=""
LS_SIM_NUM=""
LS_NET_NUM=""
LS_SIM_ISO=""
LS_NET_ISO=""
LS_SIM_ALPHA=""
LS_NET_ALPHA=""
_REAL_DIRTY=0
_STATE_DIRTY=0

# Per-process state.
_CONFIG_CACHE_VALID=0
_CONFIG_CACHE_STAMP=""
_BOOT_INIT_DONE=0
_LAST_APPLY_ERROR=""
_LAST_APPLY_WARNINGS=""

valid_numeric() {
  case "$1" in
    [0-9][0-9][0-9][0-9][0-9]) return 0 ;;
    [0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
  esac
  return 1
}

valid_iso() {
  case "$1" in
    [a-z][a-z]) return 0 ;;
  esac
  return 1
}

valid_alpha() {
  [ -n "$1" ] || return 1
  [ "${#1}" -le 32 ] || return 1
  case "$1" in
    -*) return 1 ;;
    *','*|*'='*) return 1 ;;
  esac
  _va_rest="$1"
  while [ -n "$_va_rest" ]; do
    _va_c="${_va_rest%"${_va_rest#?}"}"
    _va_rest="${_va_rest#?}"
    case "$_va_c" in
      [A-Za-z0-9]|'.'|'_'|'+'|'&'|'('|')'|'/'|'-'|' ') ;;
      *) return 1 ;;
    esac
  done
  return 0
}

ensure_config() {
  [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null
  if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<'EOF'
# CarrierSpoof configuration
ENABLED=1
SLOT0_NUMERIC=310030
SLOT0_COUNTRY=us
SAME_AS_SLOT0=1
SLOT1_NUMERIC=310030
SLOT1_COUNTRY=us
SLOT0_ALPHA=T-Mobile
SLOT1_ALPHA=T-Mobile
SPOOF_CARRIER_NAME=0
EOF
    chmod 0644 "$CONFIG_FILE" 2>/dev/null
  fi
}

normalize_config() {
  case "$ENABLED" in 0|1) ;; *) ENABLED=1 ;; esac

  case "$SLOT0_COUNTRY" in *[A-Z]*) SLOT0_COUNTRY="$(printf '%s' "$SLOT0_COUNTRY" | tr 'A-Z' 'a-z')" ;; esac
  case "$SLOT1_COUNTRY" in *[A-Z]*) SLOT1_COUNTRY="$(printf '%s' "$SLOT1_COUNTRY" | tr 'A-Z' 'a-z')" ;; esac

  valid_numeric "$SLOT0_NUMERIC" || SLOT0_NUMERIC=310030
  valid_numeric "$SLOT1_NUMERIC" || SLOT1_NUMERIC=310030
  valid_iso "$SLOT0_COUNTRY" || SLOT0_COUNTRY=us
  valid_iso "$SLOT1_COUNTRY" || SLOT1_COUNTRY=us

  case "$SAME_AS_SLOT0" in 0|1) ;; *) SAME_AS_SLOT0=1 ;; esac
  case "$SPOOF_CARRIER_NAME" in 0|1) ;; *) SPOOF_CARRIER_NAME=0 ;; esac

  while [ "${SLOT0_ALPHA# }" != "$SLOT0_ALPHA" ]; do SLOT0_ALPHA="${SLOT0_ALPHA# }"; done
  while [ "${SLOT0_ALPHA% }" != "$SLOT0_ALPHA" ]; do SLOT0_ALPHA="${SLOT0_ALPHA% }"; done
  while [ "${SLOT1_ALPHA# }" != "$SLOT1_ALPHA" ]; do SLOT1_ALPHA="${SLOT1_ALPHA# }"; done
  while [ "${SLOT1_ALPHA% }" != "$SLOT1_ALPHA" ]; do SLOT1_ALPHA="${SLOT1_ALPHA% }"; done
  valid_alpha "$SLOT0_ALPHA" || SLOT0_ALPHA="T-Mobile"
  valid_alpha "$SLOT1_ALPHA" || SLOT1_ALPHA="T-Mobile"
}

load_config() {
  ENABLED=1
  SLOT0_NUMERIC=310030
  SLOT0_COUNTRY=us
  SAME_AS_SLOT0=1
  SLOT1_NUMERIC=310030
  SLOT1_COUNTRY=us
  SLOT0_ALPHA="T-Mobile"
  SLOT1_ALPHA="T-Mobile"
  SPOOF_CARRIER_NAME=0

  ensure_config

  if [ -f "$CONFIG_FILE" ]; then
    while IFS='=' read -r key value || [ -n "$key" ]; do
      case "$key" in
        ENABLED) ENABLED="$value" ;;
        SLOT0_NUMERIC) SLOT0_NUMERIC="$value" ;;
        SLOT0_COUNTRY) SLOT0_COUNTRY="$value" ;;
        SAME_AS_SLOT0) SAME_AS_SLOT0="$value" ;;
        SLOT1_NUMERIC) SLOT1_NUMERIC="$value" ;;
        SLOT1_COUNTRY) SLOT1_COUNTRY="$value" ;;
        SLOT0_ALPHA) SLOT0_ALPHA="$value" ;;
        SLOT1_ALPHA) SLOT1_ALPHA="$value" ;;
        SPOOF_CARRIER_NAME) SPOOF_CARRIER_NAME="$value" ;;
      esac
    done < "$CONFIG_FILE"
  fi

  normalize_config
}

config_stamp() {
  if [ -f "$CONFIG_FILE" ]; then
    CONFIG_STAMP="$(cksum < "$CONFIG_FILE" 2>/dev/null)"
  else
    CONFIG_STAMP=""
  fi
}

# load_config_cached: in long-running processes (service.sh watchdog) avoid
# re-parsing the config every cycle unless the file content changed.
load_config_cached() {
  config_stamp
  if [ "$_CONFIG_CACHE_VALID" = "1" ] \
    && [ -n "$CONFIG_STAMP" ] \
    && [ "$CONFIG_STAMP" = "$_CONFIG_CACHE_STAMP" ]; then
    return 0
  fi
  load_config
  _CONFIG_CACHE_STAMP="$CONFIG_STAMP"
  _CONFIG_CACHE_VALID=1
  return 0
}

# Read the telephony properties we care about in one getprop + grep call so a
# WebUI request does not fork ~20 times for individual getprop invocations.
_SP_SIM_NUM=""
_SP_NET_NUM=""
_SP_SIM_ISO=""
_SP_NET_ISO=""
_SP_SIM_ALPHA=""
_SP_NET_ALPHA=""
_SP_SIM_STATE=""
_SP_MULTISIM=""
_SP_CARRIER_NAME_FLAG=""
_SP_SPOOF_ENABLED=""

snapshot_props() {
  _sp_sim_num=""
  _sp_net_num=""
  _sp_sim_iso=""
  _sp_net_iso=""
  _sp_sim_alpha=""
  _sp_net_alpha=""
  _sp_sim_state=""
  _sp_multisim=""
  _sp_flag=""
  _sp_enabled=""
  _sp_lines="$(getprop 2>/dev/null | grep -E '^\[(gsm\.sim\.operator\.(numeric|iso-country|alpha)|gsm\.sim\.state|gsm\.operator\.(numeric|iso-country|alpha)|persist\.radio\.multisim\.config|persist\.sys\.carrier_spoof\.carrier_name|persist\.sys\.carrier_spoof\.enabled)\]: ')"
  while IFS= read -r _sp_line; do
    [ -n "$_sp_line" ] || continue
    _sp_val="${_sp_line#*: \[}"
    _sp_val="${_sp_val%\]}"
    case "$_sp_line" in
      '[gsm.sim.operator.numeric]: '*) _sp_sim_num="$_sp_val" ;;
      '[gsm.operator.numeric]: '*) _sp_net_num="$_sp_val" ;;
      '[gsm.sim.operator.iso-country]: '*) _sp_sim_iso="$_sp_val" ;;
      '[gsm.operator.iso-country]: '*) _sp_net_iso="$_sp_val" ;;
      '[gsm.sim.operator.alpha]: '*) _sp_sim_alpha="$_sp_val" ;;
      '[gsm.operator.alpha]: '*) _sp_net_alpha="$_sp_val" ;;
      '[gsm.sim.state]: '*) _sp_sim_state="$_sp_val" ;;
      '[persist.radio.multisim.config]: '*) _sp_multisim="$_sp_val" ;;
      '[persist.sys.carrier_spoof.carrier_name]: '*) _sp_flag="$_sp_val" ;;
      '[persist.sys.carrier_spoof.enabled]: '*) _sp_enabled="$_sp_val" ;;
    esac
  done <<EOF
$_sp_lines
EOF
  _SP_SIM_NUM="$_sp_sim_num"
  _SP_NET_NUM="$_sp_net_num"
  _SP_SIM_ISO="$_sp_sim_iso"
  _SP_NET_ISO="$_sp_net_iso"
  _SP_SIM_ALPHA="$_sp_sim_alpha"
  _SP_NET_ALPHA="$_sp_net_alpha"
  _SP_SIM_STATE="$_sp_sim_state"
  _SP_MULTISIM="$_sp_multisim"
  _SP_CARRIER_NAME_FLAG="$_sp_flag"
  _SP_SPOOF_ENABLED="$_sp_enabled"
}

snap_value() {
  case "$1" in
    gsm.sim.operator.numeric) PROP_VALUE="$_SP_SIM_NUM" ;;
    gsm.operator.numeric) PROP_VALUE="$_SP_NET_NUM" ;;
    gsm.sim.operator.iso-country) PROP_VALUE="$_SP_SIM_ISO" ;;
    gsm.operator.iso-country) PROP_VALUE="$_SP_NET_ISO" ;;
    gsm.sim.operator.alpha) PROP_VALUE="$_SP_SIM_ALPHA" ;;
    gsm.operator.alpha) PROP_VALUE="$_SP_NET_ALPHA" ;;
    gsm.sim.state) PROP_VALUE="$_SP_SIM_STATE" ;;
    persist.radio.multisim.config) PROP_VALUE="$_SP_MULTISIM" ;;
    persist.sys.carrier_spoof.carrier_name) PROP_VALUE="$_SP_CARRIER_NAME_FLAG" ;;
    persist.sys.carrier_spoof.enabled) PROP_VALUE="$_SP_SPOOF_ENABLED" ;;
    *) PROP_VALUE="" ;;
  esac
}

log_msg() {
  [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null
  size="$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d ' ')"
  if [ -n "$size" ] && [ "$size" -gt 32768 ]; then
    _lm_tmp="$LOG_FILE.tmp.$$"
    if tail -n 200 "$LOG_FILE" > "$_lm_tmp" 2>/dev/null; then
      mv -f "$_lm_tmp" "$LOG_FILE" 2>/dev/null || rm -f "$_lm_tmp" 2>/dev/null
    else
      rm -f "$_lm_tmp" 2>/dev/null
    fi
  fi
}

find_resetprop() {
  if command -v resetprop >/dev/null 2>&1; then
    command -v resetprop
    return 0
  fi
  for p in /data/adb/ksu/bin/resetprop /data/adb/magisk/resetprop; do
    if [ -x "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

# set_prop_value <early|runtime> <prop> <value>
# early: post-fs-data stage, must use resetprop -n (setprop can deadlock init).
# runtime: normal path is setprop (goes through property_service and notifies
#          listeners); resetprop is only a fallback.
# Returns nonzero if the property could not be verified.
set_prop_value() {
  _sp_mode="$1"
  _sp_prop="$2"
  _sp_value="$3"

  if [ "$_sp_mode" = "early" ]; then
    _sp_rp="$(find_resetprop 2>/dev/null)"
    if [ -n "$_sp_rp" ]; then
      "$_sp_rp" -n "$_sp_prop" "$_sp_value" >/dev/null 2>&1
      if [ "$(getprop "$_sp_prop" 2>/dev/null)" = "$_sp_value" ]; then
        return 0
      fi
    fi
    return 1
  fi

  setprop "$_sp_prop" "$_sp_value" >/dev/null 2>&1
  if [ "$(getprop "$_sp_prop" 2>/dev/null)" = "$_sp_value" ]; then
    return 0
  fi

  _sp_rp="$(find_resetprop 2>/dev/null)"
  if [ -n "$_sp_rp" ]; then
    "$_sp_rp" "$_sp_prop" "$_sp_value" >/dev/null 2>&1
    if [ "$(getprop "$_sp_prop" 2>/dev/null)" = "$_sp_value" ]; then
      return 0
    fi
    "$_sp_rp" -n "$_sp_prop" "$_sp_value" >/dev/null 2>&1
    if [ "$(getprop "$_sp_prop" 2>/dev/null)" = "$_sp_value" ]; then
      return 0
    fi
  fi

  return 1
}

# --- Pure-shell list helpers (no awk/tr forks) -----------------------------

# count_entries <comma-list> -> REPLY = number of entries
count_entries() {
  _ce_c=0
  if [ -z "$1" ]; then
    REPLY=0
    return 0
  fi
  _ce_r="$1"
  while :; do
    _ce_c=$((_ce_c + 1))
    case "$_ce_r" in
      *,*) _ce_r="${_ce_r#*,}" ;;
      *) break ;;
    esac
  done
  REPLY=$_ce_c
}

# state_entry <gsm.sim.state> <1-based index> -> STATE_ENTRY
state_entry() {
  _se_state="$1"
  _se_idx="$2"
  STATE_ENTRY=""
  [ -n "$_se_state" ] || return 0
  _se_i=1
  _se_rest="$_se_state"
  while :; do
    case "$_se_rest" in
      *,*) _se_item="${_se_rest%%,*}"; _se_rest="${_se_rest#*,}"; _se_more=1 ;;
      *) _se_item="$_se_rest"; _se_rest=""; _se_more=0 ;;
    esac
    if [ "$_se_i" -eq "$_se_idx" ]; then
      STATE_ENTRY="$_se_item"
      return 0
    fi
    [ "$_se_more" = "1" ] || break
    _se_i=$((_se_i + 1))
  done
  return 0
}

# compute_slot_count <gsm.sim.state> <persist.radio.multisim.config> -> SLOT_COUNT
compute_slot_count() {
  _cs_state="$1"
  _cs_multi="$2"
  _cs_count=1
  if [ -n "$_cs_state" ]; then
    count_entries "$_cs_state"
    if [ "$REPLY" -gt "$_cs_count" ]; then
      _cs_count="$REPLY"
    fi
  fi
  case "$_cs_multi" in
    dsds|dsda) [ "$_cs_count" -lt 2 ] && _cs_count=2 ;;
    tsts|tst|triple) [ "$_cs_count" -lt 3 ] && _cs_count=3 ;;
    qsts|qst) [ "$_cs_count" -lt 4 ] && _cs_count=4 ;;
  esac
  SLOT_COUNT=$_cs_count
}

# build_list <cur> <v0> <v1> <same> <slots> <gsm.sim.state>
# Builds the comma-separated telephony property value. Existing non-empty
# entries are replaced; explicit empty entries (absent SIMs) are preserved.
# Missing trailing entries are padded up to <slots> (device slot count), using
# an empty value when gsm.sim.state reports that slot as ABSENT.
# Result in BUILD_LIST_RESULT.
build_list() {
  _bl_cur="$1"
  _bl_v0="$2"
  _bl_v1="$3"
  _bl_same="$4"
  _bl_slots="$5"
  _bl_state="$6"
  [ "$_bl_same" = "1" ] && _bl_v1="$_bl_v0"
  _bl_out=""
  _bl_n=0

  if [ -n "$_bl_cur" ]; then
    _bl_rest="$_bl_cur"
    while :; do
      case "$_bl_rest" in
        *,*) _bl_item="${_bl_rest%%,*}"; _bl_rest="${_bl_rest#*,}"; _bl_sep="," ;;
        *) _bl_item="$_bl_rest"; _bl_rest=""; _bl_sep="" ;;
      esac
      _bl_n=$((_bl_n + 1))
      if [ "$_bl_n" -eq 1 ]; then
        _bl_val="$_bl_v0"
      else
        _bl_val="$_bl_v1"
      fi
      if [ -n "$_bl_item" ]; then
        _bl_out="$_bl_out$_bl_val"
      fi
      _bl_out="$_bl_out$_bl_sep"
      [ -n "$_bl_sep" ] || break
    done
  fi

  while [ "$_bl_n" -lt "$_bl_slots" ]; do
    _bl_n=$((_bl_n + 1))
    if [ "$_bl_n" -eq 1 ]; then
      _bl_val="$_bl_v0"
    else
      _bl_val="$_bl_v1"
    fi
    state_entry "$_bl_state" "$_bl_n"
    if [ "$STATE_ENTRY" = "ABSENT" ]; then
      _bl_val=""
    fi
    if [ "$_bl_n" -eq 1 ]; then
      _bl_out="$_bl_out$_bl_val"
    else
      _bl_out="$_bl_out,$_bl_val"
    fi
  done

  BUILD_LIST_RESULT="$_bl_out"
}

spoof_target_for() {
  _st_prop="$1"
  _st_cur="$2"
  _st_state="$3"
  _st_slots="$4"
  case "$_st_prop" in
    *.numeric) _st_v0="$SLOT0_NUMERIC"; _st_v1="$SLOT1_NUMERIC" ;;
    *.iso-country) _st_v0="$SLOT0_COUNTRY"; _st_v1="$SLOT1_COUNTRY" ;;
    *.alpha) _st_v0="$SLOT0_ALPHA"; _st_v1="$SLOT1_ALPHA" ;;
  esac
  build_list "$_st_cur" "$_st_v0" "$_st_v1" "$SAME_AS_SLOT0" "$_st_slots" "$_st_state"
  TARGET="$BUILD_LIST_RESULT"
}

# --- Cached original / spoof-state property helpers ------------------------

real_get() {
  case "$1" in
    gsm.sim.operator.numeric) REAL_VALUE="$RP_SIM_NUM" ;;
    gsm.operator.numeric) REAL_VALUE="$RP_NET_NUM" ;;
    gsm.sim.operator.iso-country) REAL_VALUE="$RP_SIM_ISO" ;;
    gsm.operator.iso-country) REAL_VALUE="$RP_NET_ISO" ;;
    gsm.sim.operator.alpha) REAL_VALUE="$RP_SIM_ALPHA" ;;
    gsm.operator.alpha) REAL_VALUE="$RP_NET_ALPHA" ;;
    *) REAL_VALUE="" ;;
  esac
}

real_set() {
  case "$1" in
    gsm.sim.operator.numeric) RP_SIM_NUM="$2" ;;
    gsm.operator.numeric) RP_NET_NUM="$2" ;;
    gsm.sim.operator.iso-country) RP_SIM_ISO="$2" ;;
    gsm.operator.iso-country) RP_NET_ISO="$2" ;;
    gsm.sim.operator.alpha) RP_SIM_ALPHA="$2" ;;
    gsm.operator.alpha) RP_NET_ALPHA="$2" ;;
  esac
  _REAL_DIRTY=1
}

spoof_last_get() {
  case "$1" in
    gsm.sim.operator.numeric) SPOOF_LAST_VALUE="$LS_SIM_NUM" ;;
    gsm.operator.numeric) SPOOF_LAST_VALUE="$LS_NET_NUM" ;;
    gsm.sim.operator.iso-country) SPOOF_LAST_VALUE="$LS_SIM_ISO" ;;
    gsm.operator.iso-country) SPOOF_LAST_VALUE="$LS_NET_ISO" ;;
    gsm.sim.operator.alpha) SPOOF_LAST_VALUE="$LS_SIM_ALPHA" ;;
    gsm.operator.alpha) SPOOF_LAST_VALUE="$LS_NET_ALPHA" ;;
    *) SPOOF_LAST_VALUE="" ;;
  esac
}

spoof_last_set() {
  case "$1" in
    gsm.sim.operator.numeric) LS_SIM_NUM="$2" ;;
    gsm.operator.numeric) LS_NET_NUM="$2" ;;
    gsm.sim.operator.iso-country) LS_SIM_ISO="$2" ;;
    gsm.operator.iso-country) LS_NET_ISO="$2" ;;
    gsm.sim.operator.alpha) LS_SIM_ALPHA="$2" ;;
    gsm.operator.alpha) LS_NET_ALPHA="$2" ;;
  esac
  _STATE_DIRTY=1
}

load_runtime_state() {
  RP_SIM_NUM=""
  RP_NET_NUM=""
  RP_SIM_ISO=""
  RP_NET_ISO=""
  RP_SIM_ALPHA=""
  RP_NET_ALPHA=""
  LS_SIM_NUM=""
  LS_NET_NUM=""
  LS_SIM_ISO=""
  LS_NET_ISO=""
  LS_SIM_ALPHA=""
  LS_NET_ALPHA=""
  _REAL_DIRTY=0
  _STATE_DIRTY=0

  if [ -f "$REAL_PROPS_FILE" ]; then
    while IFS='=' read -r key value || [ -n "$key" ]; do
      case "$key" in
        gsm.sim.operator.numeric) RP_SIM_NUM="$value" ;;
        gsm.operator.numeric) RP_NET_NUM="$value" ;;
        gsm.sim.operator.iso-country) RP_SIM_ISO="$value" ;;
        gsm.operator.iso-country) RP_NET_ISO="$value" ;;
        gsm.sim.operator.alpha) RP_SIM_ALPHA="$value" ;;
        gsm.operator.alpha) RP_NET_ALPHA="$value" ;;
      esac
    done < "$REAL_PROPS_FILE" 2>/dev/null
  fi

  if [ -f "$SPOOF_STATE_FILE" ]; then
    while IFS='=' read -r key value || [ -n "$key" ]; do
      case "$key" in
        gsm.sim.operator.numeric) LS_SIM_NUM="$value" ;;
        gsm.operator.numeric) LS_NET_NUM="$value" ;;
        gsm.sim.operator.iso-country) LS_SIM_ISO="$value" ;;
        gsm.operator.iso-country) LS_NET_ISO="$value" ;;
        gsm.sim.operator.alpha) LS_SIM_ALPHA="$value" ;;
        gsm.operator.alpha) LS_NET_ALPHA="$value" ;;
      esac
    done < "$SPOOF_STATE_FILE" 2>/dev/null
  fi
  return 0
}

save_real_cache() {
  [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
  _sr_tmp="${REAL_PROPS_FILE}.tmp.$$"
  {
    if [ -n "$RP_SIM_NUM" ]; then printf 'gsm.sim.operator.numeric=%s\n' "$RP_SIM_NUM"; fi
    if [ -n "$RP_NET_NUM" ]; then printf 'gsm.operator.numeric=%s\n' "$RP_NET_NUM"; fi
    if [ -n "$RP_SIM_ISO" ]; then printf 'gsm.sim.operator.iso-country=%s\n' "$RP_SIM_ISO"; fi
    if [ -n "$RP_NET_ISO" ]; then printf 'gsm.operator.iso-country=%s\n' "$RP_NET_ISO"; fi
    if [ -n "$RP_SIM_ALPHA" ]; then printf 'gsm.sim.operator.alpha=%s\n' "$RP_SIM_ALPHA"; fi
    if [ -n "$RP_NET_ALPHA" ]; then printf 'gsm.operator.alpha=%s\n' "$RP_NET_ALPHA"; fi
    :
  } > "$_sr_tmp" 2>/dev/null || { rm -f "$_sr_tmp" 2>/dev/null; return 1; }
  chmod 0644 "$_sr_tmp" 2>/dev/null
  mv -f "$_sr_tmp" "$REAL_PROPS_FILE" 2>/dev/null || { rm -f "$_sr_tmp" 2>/dev/null; return 1; }
  _REAL_DIRTY=0
  return 0
}

save_spoof_state() {
  [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
  _ss_tmp="${SPOOF_STATE_FILE}.tmp.$$"
  {
    if [ -n "$LS_SIM_NUM" ]; then printf 'gsm.sim.operator.numeric=%s\n' "$LS_SIM_NUM"; fi
    if [ -n "$LS_NET_NUM" ]; then printf 'gsm.operator.numeric=%s\n' "$LS_NET_NUM"; fi
    if [ -n "$LS_SIM_ISO" ]; then printf 'gsm.sim.operator.iso-country=%s\n' "$LS_SIM_ISO"; fi
    if [ -n "$LS_NET_ISO" ]; then printf 'gsm.operator.iso-country=%s\n' "$LS_NET_ISO"; fi
    if [ -n "$LS_SIM_ALPHA" ]; then printf 'gsm.sim.operator.alpha=%s\n' "$LS_SIM_ALPHA"; fi
    if [ -n "$LS_NET_ALPHA" ]; then printf 'gsm.operator.alpha=%s\n' "$LS_NET_ALPHA"; fi
    :
  } > "$_ss_tmp" 2>/dev/null || { rm -f "$_ss_tmp" 2>/dev/null; return 1; }
  chmod 0644 "$_ss_tmp" 2>/dev/null
  mv -f "$_ss_tmp" "$SPOOF_STATE_FILE" 2>/dev/null || { rm -f "$_ss_tmp" 2>/dev/null; return 1; }
  _STATE_DIRTY=0
  return 0
}

# On a new boot, discard property state cached from the previous boot: fresh
# boot properties start empty and are repopulated by telephony, so restoring
# stale values (or trusting stale spoof fingerprints) would be wrong.
init_boot_state() {
  [ "$_BOOT_INIT_DONE" = "1" ] && return 0
  _BOOT_INIT_DONE=1
  _bi_cur=""
  if [ -r "$BOOT_ID_SRC" ]; then
    IFS= read -r _bi_cur < "$BOOT_ID_SRC" 2>/dev/null || true
  fi
  if [ -z "$_bi_cur" ]; then
    # Boot id unavailable: discard cached state as a safe default so stale
    # values from a previous boot are never restored.
    _bi_cleared=0
    if [ -f "$REAL_PROPS_FILE" ]; then
      rm -f "$REAL_PROPS_FILE" 2>/dev/null
      _bi_cleared=1
    fi
    if [ -f "$SPOOF_STATE_FILE" ]; then
      rm -f "$SPOOF_STATE_FILE" 2>/dev/null
      _bi_cleared=1
    fi
    if [ "$_bi_cleared" = "1" ]; then
      log_msg "boot: boot_id unavailable; cleared cached property state"
    fi
    return 0
  fi
  _bi_prev=""
  if [ -r "$BOOT_ID_FILE" ]; then
    IFS= read -r _bi_prev < "$BOOT_ID_FILE" 2>/dev/null || true
  fi
  if [ "$_bi_prev" != "$_bi_cur" ]; then
    _bi_cleared=0
    if [ -f "$REAL_PROPS_FILE" ]; then
      rm -f "$REAL_PROPS_FILE" 2>/dev/null
      _bi_cleared=1
    fi
    if [ -f "$SPOOF_STATE_FILE" ]; then
      rm -f "$SPOOF_STATE_FILE" 2>/dev/null
      _bi_cleared=1
    fi
    [ -d "$CONFIG_DIR" ] || mkdir -p "$CONFIG_DIR" 2>/dev/null
    printf '%s\n' "$_bi_cur" > "${BOOT_ID_FILE}.tmp.$$" 2>/dev/null \
      && chmod 0644 "${BOOT_ID_FILE}.tmp.$$" 2>/dev/null \
      && mv -f "${BOOT_ID_FILE}.tmp.$$" "$BOOT_ID_FILE" 2>/dev/null
    rm -f "${BOOT_ID_FILE}.tmp.$$" 2>/dev/null
    if [ "$_bi_cleared" = "1" ]; then
      log_msg "boot: cleared cached property state from previous boot"
    fi
  fi
  return 0
}

_apply_add_error() {
  _APPLY_ERRORS="${_APPLY_ERRORS}${_APPLY_ERRORS:+; }$1"
}

_apply_add_warning() {
  _APPLY_WARNINGS="${_APPLY_WARNINGS}${_APPLY_WARNINGS:+; }$1"
}

# apply_props <early|runtime> [force_disabled]
# Returns 0 if all requested property changes succeeded. In disabled mode,
# original values that are genuinely unknown and cannot be restored are
# surfaced as warnings and make the function return nonzero (reboot needed).
# force_disabled=1 lets uninstall force a restore regardless of config.
apply_props() {
  _mode="${1:-runtime}"
  _force_disabled="${2:-0}"
  _APPLY_ERRORS=""
  _APPLY_WARNINGS=""
  _APPLY_RESTORE_FAILED=0
  load_config_cached
  if [ "$_force_disabled" = "1" ]; then
    ENABLED=0
  fi
  init_boot_state
  load_runtime_state

  snapshot_props
  _state="$_SP_SIM_STATE"
  _multi="$_SP_MULTISIM"
  compute_slot_count "$_state" "$_multi"
  _slots="$SLOT_COUNT"

  # Publish the hook switch before touching properties while disabled so the
  # hook stops overriding values; when enabling it is published after apply.
  if [ "$ENABLED" != "1" ] && [ "$_SP_SPOOF_ENABLED" != "0" ]; then
    if set_prop_value "$_mode" "$SPOOF_ENABLED_PROP" "0"; then
      [ "$_mode" = "runtime" ] && log_msg "$SPOOF_ENABLED_PROP: '$_SP_SPOOF_ENABLED' -> '0'"
    else
      _apply_add_error "failed to set $SPOOF_ENABLED_PROP to '0'"
      _APPLY_RESTORE_FAILED=1
    fi
  fi

  _flag="$SPOOF_CARRIER_NAME"
  [ "$ENABLED" = "1" ] || _flag=0
  _cur_flag="$_SP_CARRIER_NAME_FLAG"
  if [ "$_cur_flag" != "$_flag" ]; then
    if set_prop_value "$_mode" "$CARRIER_NAME_FLAG_PROP" "$_flag"; then
      [ "$_mode" = "runtime" ] && log_msg "$CARRIER_NAME_FLAG_PROP: '$_cur_flag' -> '$_flag'"
    else
      _apply_add_error "failed to set $CARRIER_NAME_FLAG_PROP to '$_flag'"
    fi
  fi

  if [ "$ENABLED" = "1" ]; then
    for _prop in $TELEPHONY_PROPS; do
      snap_value "$_prop"
      _cur="$PROP_VALUE"
      spoof_target_for "$_prop" "$_cur" "$_state" "$_slots"
      _want="$TARGET"
      real_get "$_prop"; _orig="$REAL_VALUE"
      spoof_last_get "$_prop"; _last="$SPOOF_LAST_VALUE"

      _is_our_spoof=0
      if [ -n "$_last" ] && [ "$_cur" = "$_last" ]; then
        _is_our_spoof=1
      fi

      if [ "$_cur" = "$_want" ]; then
        # Already at target. If the current value is not provably our earlier
        # spoof stamp (e.g. the real value already equals the target, or
        # telephony published the target as a genuine value), remember it as
        # the original.
        if [ -n "$_cur" ] && [ "$_is_our_spoof" = "0" ] && [ "$_cur" != "$_orig" ]; then
          real_set "$_prop" "$_cur"
        fi
        if [ -n "$_want" ] && [ "$_last" != "$_want" ]; then
          spoof_last_set "$_prop" "$_want"
        fi
        continue
      fi

      # Cache a genuine original before overwriting: only non-empty values
      # that are not provably our previous spoof stamp.
      if [ -n "$_cur" ] && [ "$_is_our_spoof" = "0" ] && [ "$_cur" != "$_orig" ]; then
        real_set "$_prop" "$_cur"
      fi

      if set_prop_value "$_mode" "$_prop" "$_want"; then
        [ "$_mode" = "runtime" ] && log_msg "$_prop: '$_cur' -> '$_want'"
        # Never stamp a value written over an empty property as last-spoofed:
        # telephony may later publish a real value equal to the target.
        if [ -n "$_cur" ] && [ -n "$_want" ] && [ "$_last" != "$_want" ]; then
          spoof_last_set "$_prop" "$_want"
        fi
      else
        _apply_add_error "failed to set $_prop to '$_want' (current '$_cur')"
      fi
    done

    if [ "$_SP_SPOOF_ENABLED" != "1" ]; then
      if set_prop_value "$_mode" "$SPOOF_ENABLED_PROP" "1"; then
        [ "$_mode" = "runtime" ] && log_msg "$SPOOF_ENABLED_PROP: '$_SP_SPOOF_ENABLED' -> '1'"
      else
        _apply_add_error "failed to set $SPOOF_ENABLED_PROP to '1'"
      fi
    fi
  else
    for _prop in $TELEPHONY_PROPS; do
      snap_value "$_prop"
      _cur="$PROP_VALUE"
      real_get "$_prop"; _orig="$REAL_VALUE"
      spoof_last_get "$_prop"; _last="$SPOOF_LAST_VALUE"

      if [ -n "$_orig" ]; then
        if [ "$_cur" = "$_orig" ]; then
          continue
        fi
        # While disabled, spoof_state holds the original value (baseline) once
        # restored, and holds the spoofed value only while a spoof is active.
        _is_spoof=0
        if [ -n "$_last" ]; then
          if [ "$_last" != "$_orig" ] && [ "$_cur" = "$_last" ]; then
            _is_spoof=1
          fi
        else
          spoof_target_for "$_prop" "$_orig" "$_state" "$_slots"
          if [ "$_cur" = "$TARGET" ]; then
            _is_spoof=1
          fi
        fi
        if [ "$_is_spoof" = "1" ]; then
          if set_prop_value "$_mode" "$_prop" "$_orig"; then
            [ "$_mode" = "runtime" ] && log_msg "$_prop: restored '$_cur' -> '$_orig'"
            if [ "$_last" != "$_orig" ]; then
              spoof_last_set "$_prop" "$_orig"
            fi
          else
            _apply_add_error "failed to restore $_prop to '$_orig' (current '$_cur')"
            _APPLY_RESTORE_FAILED=1
          fi
        else
          # Not the cached original and not an active spoof: telephony likely
          # published a new real value; remember it and leave it alone.
          if [ -n "$_cur" ]; then
            if [ "$_cur" != "$_orig" ]; then
              real_set "$_prop" "$_cur"
            fi
            if [ "$_last" != "$_cur" ]; then
              spoof_last_set "$_prop" "$_cur"
            fi
          fi
        fi
      else
        if [ -n "$_cur" ]; then
          spoof_last_get "$_prop"; _last="$SPOOF_LAST_VALUE"
          spoof_target_for "$_prop" "$_cur" "$_state" "$_slots"
          if { [ -n "$_last" ] && [ "$_cur" = "$_last" ]; } || [ "$_cur" = "$TARGET" ]; then
            _apply_add_warning "cannot restore $_prop: original value unknown (leaving '$_cur'; a reboot may be required to clear spoofed properties)"
            _APPLY_RESTORE_FAILED=1
          else
            # No original cached yet; if this looks like a real telephony value
            # rather than our spoof target, cache it for future restores.
            real_set "$_prop" "$_cur"
            if [ "$_last" != "$_cur" ]; then
              spoof_last_set "$_prop" "$_cur"
            fi
          fi
        fi
      fi
    done
  fi

  if [ "$_REAL_DIRTY" = "1" ]; then
    save_real_cache || log_msg "warning: failed to write $REAL_PROPS_FILE"
  fi
  if [ "$_STATE_DIRTY" = "1" ]; then
    save_spoof_state || log_msg "warning: failed to write $SPOOF_STATE_FILE"
  fi

  if [ -n "$_APPLY_WARNINGS" ]; then
    if [ "$_APPLY_WARNINGS" != "$_LAST_APPLY_WARNINGS" ]; then
      log_msg "apply: $_APPLY_WARNINGS"
      _LAST_APPLY_WARNINGS="$_APPLY_WARNINGS"
    fi
  else
    _LAST_APPLY_WARNINGS=""
  fi

  if [ -n "$_APPLY_ERRORS" ]; then
    if [ "$_APPLY_ERRORS" != "$_LAST_APPLY_ERROR" ]; then
      log_msg "apply: $_APPLY_ERRORS"
      _LAST_APPLY_ERROR="$_APPLY_ERRORS"
    fi
  else
    _LAST_APPLY_ERROR=""
  fi

  if [ -n "$_APPLY_ERRORS" ]; then
    return 1
  fi
  if [ "$ENABLED" != "1" ] && [ "$_APPLY_RESTORE_FAILED" = "1" ]; then
    return 1
  fi
  return 0
}

# Evaluate restore state without mutating properties. Expects snapshot_props()
# to have run and current config/runtime state to be loaded.
# Sets RESTORE_PROPS_RESTORED (0|1), RESTORE_REBOOT_REQUIRED (0|1) and
# RESTORE_WARNINGS (possibly empty).
compute_restore_status() {
  RESTORE_PROPS_RESTORED=1
  RESTORE_REBOOT_REQUIRED=0
  RESTORE_WARNINGS=""
  if [ "$ENABLED" = "1" ]; then
    RESTORE_PROPS_RESTORED=0
    return 0
  fi
  _crs_state="$_SP_SIM_STATE"
  _crs_multi="$_SP_MULTISIM"
  compute_slot_count "$_crs_state" "$_crs_multi"
  _crs_slots="$SLOT_COUNT"
  for _crs_prop in $TELEPHONY_PROPS; do
    snap_value "$_crs_prop"; _crs_cur="$PROP_VALUE"
    real_get "$_crs_prop"; _crs_orig="$REAL_VALUE"
    _crs_pending=0
    if [ -n "$_crs_orig" ]; then
      if [ "$_crs_cur" = "$_crs_orig" ]; then
        continue
      fi
      spoof_last_get "$_crs_prop"; _crs_last="$SPOOF_LAST_VALUE"
      if [ -n "$_crs_last" ]; then
        if [ "$_crs_last" != "$_crs_orig" ] && [ "$_crs_cur" = "$_crs_last" ]; then
          _crs_pending=1
        fi
      else
        spoof_target_for "$_crs_prop" "$_crs_orig" "$_crs_state" "$_crs_slots"
        if [ "$_crs_cur" = "$TARGET" ]; then
          _crs_pending=1
        fi
      fi
      if [ "$_crs_pending" = "1" ]; then
        RESTORE_PROPS_RESTORED=0
        RESTORE_REBOOT_REQUIRED=1
        RESTORE_WARNINGS="${RESTORE_WARNINGS}${RESTORE_WARNINGS:+; }cannot restore $_crs_prop: spoofed value still present; a reboot may be required"
      fi
    elif [ -n "$_crs_cur" ]; then
      spoof_last_get "$_crs_prop"; _crs_last="$SPOOF_LAST_VALUE"
      spoof_target_for "$_crs_prop" "$_crs_cur" "$_crs_state" "$_crs_slots"
      if { [ -n "$_crs_last" ] && [ "$_crs_cur" = "$_crs_last" ]; } || [ "$_crs_cur" = "$TARGET" ]; then
        RESTORE_PROPS_RESTORED=0
        RESTORE_REBOOT_REQUIRED=1
        RESTORE_WARNINGS="${RESTORE_WARNINGS}${RESTORE_WARNINGS:+; }cannot restore $_crs_prop: original value unknown; a reboot may be required"
      fi
    fi
  done
  return 0
}

# --- LSPosed companion hook install helpers --------------------------------

# Print the installed versionCode of the hook APK, or nothing if not installed.
installed_hook_version_code() {
  dumpsys package "$HOOK_PACKAGE" 2>/dev/null \
    | sed -n 's/.*versionCode=\([0-9][0-9]*\).*/\1/p' \
    | head -n 1
}

# Raw pm install attempt; captures stdout/stderr and exit status into
# HOOK_INSTALL_ERROR on failure.
pm_install_once() {
  _pi_apk="$1"
  if command -v timeout >/dev/null 2>&1; then
    _pi_out="$(timeout 120 pm install -r -g "$_pi_apk" 2>&1)"
  else
    _pi_out="$(pm install -r -g "$_pi_apk" 2>&1)"
  fi
  _pi_rc=$?
  if [ "$_pi_rc" -eq 0 ]; then
    HOOK_INSTALL_ERROR=""
    return 0
  fi
  _pi_flat="$(printf '%s' "$_pi_out" | tr '\r\n' '  ')"
  HOOK_INSTALL_ERROR="pm install exited $_pi_rc: ${_pi_flat:-no output}"
  return 1
}

# install_hook_apk <apk>
# Installs/updates the bundled hook APK. If the module path is not readable by
# pm, copy it to /data/local/tmp and retry. Returns 0 on success; on failure
# HOOK_INSTALL_ERROR holds the exit code and pm output.
install_hook_apk() {
  apk="$1"
  HOOK_INSTALL_ERROR=""
  if [ ! -f "$apk" ]; then
    HOOK_INSTALL_ERROR="APK not found: $apk"
    return 1
  fi
  if ! command -v pm >/dev/null 2>&1; then
    HOOK_INSTALL_ERROR="pm not available"
    return 1
  fi

  if pm_install_once "$apk"; then
    return 0
  fi
  _ih_first="$HOOK_INSTALL_ERROR"

  tmp_base="${HOOK_TMP_DIR:-/data/local/tmp}"
  tmp_dir=""
  if command -v mktemp >/dev/null 2>&1; then
    tmp_dir="$(mktemp -d "${tmp_base}/carrierspoof.XXXXXX" 2>/dev/null)"
  fi
  if [ -z "$tmp_dir" ] || [ ! -d "$tmp_dir" ]; then
    tmp_dir="${tmp_base}/carrierspoof.$$"
    if ! (umask 077; mkdir "$tmp_dir" >/dev/null 2>&1); then
      tmp_dir=""
    fi
  fi
  if [ -n "$tmp_dir" ]; then
    chmod 0700 "$tmp_dir" >/dev/null 2>&1
    tmp="$tmp_dir/$HOOK_APK_NAME"
    if [ "$apk" != "$tmp" ]; then
      if cp -f "$apk" "$tmp" >/dev/null 2>&1; then
        chmod 0644 "$tmp" >/dev/null 2>&1
        if pm_install_once "$tmp"; then
          rm -rf "$tmp_dir" >/dev/null 2>&1
          HOOK_INSTALL_ERROR=""
          return 0
        fi
        _ih_second="$HOOK_INSTALL_ERROR"
        rm -rf "$tmp_dir" >/dev/null 2>&1
        HOOK_INSTALL_ERROR="$_ih_first; copy retry: $_ih_second"
      else
        rm -rf "$tmp_dir" >/dev/null 2>&1
        HOOK_INSTALL_ERROR="$_ih_first; copy to $tmp failed"
      fi
    fi
  else
    HOOK_INSTALL_ERROR="$_ih_first; could not create temporary directory in $tmp_base"
  fi

  return 1
}

# ensure_hook_apk
# Called from service.sh in the background. Waits for boot/user unlock and the
# package manager, then installs/updates the bundled hook APK if missing or
# older than HOOK_VERSION_CODE. Retries with exponential backoff for up to
# ~15 minutes, logging pm output on failures.
ensure_hook_apk() {
  hook_apk="${MODDIR:-/data/adb/modules/carrier_spoof}/$HOOK_APK_NAME"
  if [ ! -f "$hook_apk" ]; then
    log_msg "hook: bundled APK not found at $hook_apk"
    return 1
  fi

  installed="$(installed_hook_version_code)"
  case "$installed" in
    ''|*[!0-9]*) installed="" ;;
  esac
  if [ -n "$installed" ] && [ "$installed" -ge "$HOOK_VERSION_CODE" ]; then
    return 0
  fi

  _eh_deadline=900
  _eh_elapsed=0
  _eh_poll=2
  _eh_ready=0
  while [ "$_eh_elapsed" -lt "$_eh_deadline" ]; do
    if [ -f "$SERVICE_STOP_FILE" ]; then
      log_msg "hook: stop requested; aborting hook install"
      return 1
    fi
    if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
      _eh_ce="$(getprop sys.user.0.ce_available 2>/dev/null)"
      if [ -z "$_eh_ce" ] || [ "$_eh_ce" = "1" ]; then
        if command -v pm >/dev/null 2>&1 && pm path android >/dev/null 2>&1; then
          _eh_ready=1
          break
        fi
      fi
    fi
    sleep "$_eh_poll"
    _eh_elapsed=$((_eh_elapsed + _eh_poll))
    _eh_poll=$((_eh_poll * 2))
    [ "$_eh_poll" -gt 30 ] && _eh_poll=30
  done

  if [ "$_eh_ready" != "1" ]; then
    log_msg "hook: package manager/user not ready after ${_eh_elapsed}s; skipping hook install"
    return 1
  fi

  installed="$(installed_hook_version_code)"
  case "$installed" in
    ''|*[!0-9]*) installed="" ;;
  esac
  if [ -n "$installed" ] && [ "$installed" -ge "$HOOK_VERSION_CODE" ]; then
    return 0
  fi

  _eh_attempt=0
  _eh_retry=15
  while [ "$_eh_elapsed" -lt "$_eh_deadline" ]; do
    if [ -f "$SERVICE_STOP_FILE" ]; then
      log_msg "hook: stop requested; aborting hook install"
      return 1
    fi
    if [ ! -f "$hook_apk" ]; then
      log_msg "hook: bundled APK disappeared at $hook_apk"
      return 1
    fi
    _eh_attempt=$((_eh_attempt + 1))
    log_msg "hook: installing $HOOK_APK_NAME (attempt $_eh_attempt, installed=${installed:-none}, wanted=$HOOK_VERSION_CODE)"
    if install_hook_apk "$hook_apk"; then
      now="$(installed_hook_version_code)"
      log_msg "hook: install succeeded (installed=${now:-unknown}; enable 'CarrierSpoof' in LSPosed with scope com.android.phone and reboot)"
      return 0
    fi
    log_msg "hook: install attempt $_eh_attempt failed: ${HOOK_INSTALL_ERROR:-unknown error}"
    sleep "$_eh_retry"
    _eh_elapsed=$((_eh_elapsed + _eh_retry))
    _eh_retry=$((_eh_retry * 2))
    [ "$_eh_retry" -gt 180 ] && _eh_retry=180
  done

  log_msg "hook: install failed after ${_eh_attempt} attempt(s); install manually: adb install -r -g $hook_apk"
  return 1
}
