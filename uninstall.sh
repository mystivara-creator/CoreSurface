#!/system/bin/sh
# CoreSurface - Clean Uninstall Script (100% Standalone)
# Unmounts any XML bind-mount, rolls back all transactional Android `settings` overrides,
# purges any legacy leaked persist.* keys & legacy engine APK, and removes the state directory.

MODDIR=${CORESURFACE_MODDIR:-$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)}
CS_STATE_DIR=${CORESURFACE_STATE_DIR:-/data/adb/coresurface}

if [ -r "$MODDIR/lib/watchdog.sh" ]; then
  # shellcheck source=lib/watchdog.sh
  . "$MODDIR/lib/watchdog.sh"
fi

if [ -r "$MODDIR/lib/props.sh" ]; then
  # shellcheck source=lib/props.sh
  . "$MODDIR/lib/props.sh"
  cs_clear_system_prop "$MODDIR" || true
  rm -f "$CS_STATE_DIR/.purged_leaked_persist_v1" "$CS_STATE_DIR/.purged_leaked_persist_v2" "$CS_STATE_DIR/.purged_leaked_persist_v3" "$CS_STATE_DIR/.cleared_hos3_stuck_blur_v3" 2>/dev/null || true
  cs_purge_leaked_persist_props || true
fi

if [ -r "$MODDIR/lib/xml_patcher.sh" ]; then
  # shellcheck source=lib/xml_patcher.sh
  . "$MODDIR/lib/xml_patcher.sh"
  cs_xml_unmount_if_mounted || true
fi

if [ -r "$MODDIR/lib/settings_tx.sh" ]; then
  # shellcheck source=lib/settings_tx.sh
  . "$MODDIR/lib/settings_tx.sh"
  cs_settings_rollback_all || true
fi

if [ -r "$MODDIR/lib/ad_guard.sh" ]; then
  # shellcheck source=lib/ad_guard.sh
  . "$MODDIR/lib/ad_guard.sh"
  cs_ad_guard_rollback_all || true
fi

if [ -r "$MODDIR/lib/cn_push_fix.sh" ]; then
  # shellcheck source=lib/cn_push_fix.sh
  . "$MODDIR/lib/cn_push_fix.sh"
  cs_cn_push_rollback || true
fi

if [ -d "$CS_STATE_DIR" ]; then
  rm -rf "$CS_STATE_DIR"
fi

exit 0
