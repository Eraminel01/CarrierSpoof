#!/system/bin/sh
# Early boot stage: runs before zygote. Must not use setprop (deadlock risk),
# so common.sh switches to resetprop -n in "early" mode.

MODDIR=${0%/*}
[ -f "$MODDIR/common.sh" ] || MODDIR="/data/adb/modules/carrier_spoof"
. "$MODDIR/common.sh"

apply_props early
