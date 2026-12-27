#!/system/bin/sh
# CoreSurface - Late Start Service (100% Standalone Pure User-Space)
# 1. Monitors sys.boot_completed=1 + SystemUI PID grace window + 30s stability.
# 2. Removes any legacy org.mystivara.coresurface.engine APK left over from older versions.
# 3. Re-asserts flagship computility props, activates staged RROs, and syncs transactional settings.
# 4. Runs OS Bug Logic late scan + User-Space Capability Verifier -> verify.state.

MODDIR=${CORESURFACE_MODDIR:-$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)}

# shellcheck source=lib/detect.sh
. "$MODDIR/lib/detect.sh"
# shellcheck source=lib/watchdog.sh
. "$MODDIR/lib/watchdog.sh"
# shellcheck source=lib/props.sh
. "$MODDIR/lib/props.sh"
# shellcheck source=lib/rro.sh
. "$MODDIR/lib/rro.sh"
# shellcheck source=lib/xml_patcher.sh
. "$MODDIR/lib/xml_patcher.sh"
# shellcheck source=lib/settings_tx.sh
. "$MODDIR/lib/settings_tx.sh"
# shellcheck source=lib/verifier.sh
. "$MODDIR/lib/verifier.sh"
# shellcheck source=lib/os_bug_logic.sh
. "$MODDIR/lib/os_bug_logic.sh"
# shellcheck source=lib/camera_probe.sh
. "$MODDIR/lib/camera_probe.sh"
# shellcheck source=lib/ad_guard.sh
. "$MODDIR/lib/ad_guard.sh"
# shellcheck source=lib/haptic_probe.sh
. "$MODDIR/lib/haptic_probe.sh"

CS_CONFIG_FILE="$CS_STATE_DIR/config.prop"

cs_cleanup_legacy_engine_once() {
  _cs_leg_marker="$CS_STATE_DIR/.removed_legacy_engine_v13"
  [ -f "$_cs_leg_marker" ] && return 0
  command -v pm >/dev/null 2>&1 || return 0

  _cs_leg_pkg="org.mystivara.coresurface.engine"
  if cs_binder_exec pm path "$_cs_leg_pkg"; then
    case "$CS_BINDER_OUT" in
      package:*)
        cs_binder_exec pm uninstall "$_cs_leg_pkg" || true
        cs_log "Upgrade cleanup: removed legacy CoreSurfaceEngine.apk (CoreSurface is now 100% standalone)."
        ;;
    esac
    : > "$_cs_leg_marker" 2>/dev/null || true
  fi
}

# One-time v2.0.0 upgrade hygiene: stop any leftover v1.6.x cn_push_guard process and remove stale cn_push files.
cs_cleanup_legacy_cn_push_once() {
  _cs_cnp_marker="$CS_STATE_DIR/.removed_legacy_cn_push_v2"
  [ -f "$_cs_cnp_marker" ] && return 0

  _cs_cnp_had=0
  if [ -r "$CS_STATE_DIR/cn_push_guard.pid" ]; then
    _cs_cnp_had=1
    _cs_cg_pid=$(head -n 1 "$CS_STATE_DIR/cn_push_guard.pid" 2>/dev/null | tr -d ' \t\r\n')
    case "$_cs_cg_pid" in
      ''|*[!0-9]*) ;;
      *)
        _cs_cg_boot_ok=1
        _cs_cg_bfile=${CORESURFACE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
        if [ -r "$_cs_cg_bfile" ] && [ -r "$CS_STATE_DIR/cn_push_guard.boot" ]; then
          _cs_cg_cb=$(head -n 1 "$_cs_cg_bfile" 2>/dev/null | tr -d ' \t\r\n')
          _cs_cg_sb=$(head -n 1 "$CS_STATE_DIR/cn_push_guard.boot" 2>/dev/null | tr -d ' \t\r\n')
          [ "$_cs_cg_cb" = "$_cs_cg_sb" ] || _cs_cg_boot_ok=0
        fi
        if [ "$_cs_cg_boot_ok" -eq 1 ] && [ -r "/proc/${_cs_cg_pid}/cmdline" ]; then
          _cs_cg_cmd=$(tr '\0' ' ' < "/proc/${_cs_cg_pid}/cmdline" 2>/dev/null || true)
          case "$_cs_cg_cmd" in
            *[sS][hH]*|*busybox*) kill "$_cs_cg_pid" 2>/dev/null || true ;;
          esac
        fi
        ;;
    esac
  fi

  for _cs_cnp_f in \
    "$CS_STATE_DIR/cn_push.state" \
    "$CS_STATE_DIR/cn_push_millet.lastgood" \
    "$CS_STATE_DIR/cn_push_guard.pid" \
    "$CS_STATE_DIR/cn_push_guard.boot" \
    "$CS_STATE_DIR/.cn_push_guard.stop"
  do
    if [ -e "$_cs_cnp_f" ]; then
      _cs_cnp_had=1
      rm -f "$_cs_cnp_f" 2>/dev/null || true
    fi
  done

  if [ "$_cs_cnp_had" -eq 1 ]; then
    cs_log "Upgrade cleanup v2.0: removed legacy cn_push_guard & stale cn_push state files (0 KB daemon restored)."
  fi
  : > "$_cs_cnp_marker" 2>/dev/null || true
}

_cs_cur_status=$(cs_state_get "WATCHDOG_STATUS")
case "$_cs_cur_status" in
  unsupported_rom)
    exit 0
    ;;
  safe_mode_disabled)
    # Wait for boot completion before rolling back any prior settings & ad-guard overrides
    _cs_sb_t=0
    _cs_sb_max=${CORESURFACE_BOOT_TIMEOUT:-120}
    _cs_sb_poll=${CORESURFACE_POLL_INTERVAL:-2}
    while [ "$(getprop sys.boot_completed 2>/dev/null || true)" != "1" ]; do
      [ "$_cs_sb_t" -ge "$_cs_sb_max" ] && break
      sleep "$_cs_sb_poll"
      _cs_sb_t=$((_cs_sb_t + _cs_sb_poll))
    done
    cs_settings_rollback_all || true
    cs_ad_guard_rollback_all || true
    cs_cleanup_legacy_cn_push_once || true
    exit 0
    ;;
esac

if cs_watchdog_monitor_systemui; then
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features

  cs_cleanup_legacy_engine_once || true
  cs_cleanup_legacy_cn_push_once || true
  [ -s "$CS_HW_FPS_FILE" ] || cs_probe_hw_fps || true
  cs_camera_probe_hardware || true
  if [ "${CS_CAM_NEWLY_PROBED:-0}" = "1" ] && [ "${EFF_FEAT_CAMERA_PRO:-0}" = "1" ] && [ "${CS_CAM_LEICA_SOURCE:-none}" != "native" ]; then
    cs_log "Camera Probe (first live boot): cached HAL=${CS_CAM_HAL_LEVEL:-UNKNOWN} RAW=${CS_CAM_HAS_RAW:-0} Manual=${CS_CAM_HAS_MANUAL:-0} — reboot once to apply hardware-verified XML unlocks."
  fi
  cs_camera_crash_inspect "$CS_CONFIG_FILE" || true
  cs_haptic_probe_hardware 0 || true
  cs_reassert_computility_props || true
  cs_rro_enable_staged || true
  cs_settings_sync_all || true
  cs_ad_guard_sync_pkgs 0 || true
  cs_os_bug_scan "late" "$MODDIR" || true
  cs_verifier_run || true
fi

exit 0
