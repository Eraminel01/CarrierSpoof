SKIPUNZIP=0

ui_print "- Open the WebUI to configure"

set_perm "$MODPATH" 0 0 0755
set_perm "$MODPATH/common.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/webui.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755

if [ -f "$MODPATH/CarrierSpoofHook.apk" ]; then
  set_perm "$MODPATH/CarrierSpoofHook.apk" 0 0 0644
fi

if [ -d "$MODPATH/webroot" ]; then
  set_perm_recursive "$MODPATH/webroot" 0 0 0755 0644
fi

# Install the bundled LSPosed companion APK during flash when pm is available.
# The APK stays in the module directory for the boot-time retry and manual fallback.
if [ -f "$MODPATH/CarrierSpoofHook.apk" ]; then
  if [ -f "$MODPATH/common.sh" ]; then
    . "$MODPATH/common.sh"
  fi

  hook_apk="$MODPATH/CarrierSpoofHook.apk"
  hook_ok=0
  hook_err=""
  if command -v pm >/dev/null 2>&1; then
    if type install_hook_apk >/dev/null 2>&1; then
      if install_hook_apk "$hook_apk"; then
        hook_ok=1
      else
        hook_err="${HOOK_INSTALL_ERROR:-unknown error}"
      fi
    else
      if command -v timeout >/dev/null 2>&1; then
        hook_out="$(timeout 120 pm install -r -g "$hook_apk" 2>&1)"
      else
        hook_out="$(pm install -r -g "$hook_apk" 2>&1)"
      fi
      hook_rc=$?
      if [ "$hook_rc" -eq 0 ]; then
        hook_ok=1
      else
        hook_err="pm install exited $hook_rc: $(printf '%s' "$hook_out" | tr '\r\n' '  ')"
      fi
    fi
  else
    hook_err="pm not available during flash"
  fi

  if [ "$hook_ok" = "1" ]; then
    ui_print "- CarrierSpoof APK installed"
    ui_print "- Open LSPosed Manager, enable 'CarrierSpoof', select scope"
    ui_print "  'com.android.phone' only, then reboot."
  else
    ui_print "- CarrierSpoof APK was not installed during flash."
    if [ -n "$hook_err" ]; then
      ui_print "  Reason: $hook_err"
    fi
    ui_print "  It will be installed automatically after boot, or install manually:"
    ui_print "  adb install -r -g $MODPATH/CarrierSpoofHook.apk"
    ui_print "  Then enable 'CarrierSpoof' in LSPosed with scope com.android.phone"
    ui_print "  and reboot."
  fi
fi
