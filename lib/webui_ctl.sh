#!/system/bin/sh
# CoreSurface - Lightweight Standalone WebUI Control Bridge
# Supports: status | tier <auto|low|balanced_pro|flagship> | set <KEY> <VAL>
#           | preset <stock-safe|balanced|flagship-max> | hot-sync
#           | camera-health | camera-rollback
#           | diag-report | export-diag [path] | reset-safemode

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
MODDIR=${CORESURFACE_MODDIR:-$(dirname -- "$SCRIPT_DIR")}

# shellcheck source=lib/detect.sh
. "$MODDIR/lib/detect.sh"
# shellcheck source=lib/watchdog.sh
. "$MODDIR/lib/watchdog.sh"
# shellcheck source=lib/rro.sh
. "$MODDIR/lib/rro.sh"
# shellcheck source=lib/props.sh
. "$MODDIR/lib/props.sh"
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
# shellcheck source=lib/cn_push_fix.sh
. "$MODDIR/lib/cn_push_fix.sh"

CS_CONFIG_FILE="$CS_STATE_DIR/config.prop"
CS_COREFLOW_DIR=${CORESURFACE_COREFLOW_DIR:-/data/adb/modules/cfae_framework}
CS_LOCK_DIR="$CS_STATE_DIR/.ctl.lock"

cs_ctl_unlock() {
  rm -rf "$CS_LOCK_DIR" 2>/dev/null || true
}

cs_ctl_lock() {
  cs_watchdog_init_dir || return 1
  _cs_lk_tries=0
  while ! mkdir "$CS_LOCK_DIR" 2>/dev/null; do
    if [ -r "$CS_LOCK_DIR/pid" ]; then
      _cs_lk_pid=$(tr -d ' \t\r\n' < "$CS_LOCK_DIR/pid" 2>/dev/null || true)
      if [ -n "$_cs_lk_pid" ] && ! kill -0 "$_cs_lk_pid" 2>/dev/null; then
        rm -rf "$CS_LOCK_DIR" 2>/dev/null || true
        continue
      fi
    fi
    _cs_lk_tries=$((_cs_lk_tries + 1))
    if [ "$_cs_lk_tries" -ge 20 ]; then
      rm -rf "$CS_LOCK_DIR" 2>/dev/null || true
      mkdir "$CS_LOCK_DIR" 2>/dev/null || true
      break
    fi
    sleep 1 2>/dev/null || true
  done
  printf '%s\n' "$$" > "$CS_LOCK_DIR/pid" 2>/dev/null || true
  trap 'cs_ctl_unlock' EXIT INT TERM
}

cs_ensure_config() {
  cs_watchdog_init_dir || return 1
  if [ ! -f "$CS_CONFIG_FILE" ] && [ -r "$MODDIR/defaults/config.prop" ]; then
    cp "$MODDIR/defaults/config.prop" "$CS_CONFIG_FILE"
  fi
}

cs_verify_get() {
  _cs_vgk=$1
  if [ -r "$CS_VERIFY_FILE" ]; then
    awk -F '=' -v k="$_cs_vgk" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$CS_VERIFY_FILE" 2>/dev/null || true
  fi
}

cs_detect_coreflow_guard() {
  if [ -d "$CS_COREFLOW_DIR" ] && [ ! -f "$CS_COREFLOW_DIR/disable" ]; then
    if pidof coreflowd >/dev/null 2>&1; then
      printf 'active\n'
      return 0
    fi
  fi
  printf 'inactive\n'
}

cs_add_pending_key() {
  _cs_pk_add=$1
  _cs_cur=$(cs_state_get "PENDING_KEYS")
  case ",$_cs_cur," in
    *",$_cs_pk_add,"*) return 0 ;;
  esac
  if [ -z "$_cs_cur" ]; then
    cs_state_set "PENDING_KEYS" "$_cs_pk_add"
  else
    cs_state_set "PENDING_KEYS" "${_cs_cur},${_cs_pk_add}"
  fi
}

cs_write_config_key() {
  _cs_wk=$1
  _cs_wv=$2
  _cs_tmp="$CS_CONFIG_FILE.tmp.$$"
  if [ -r "$CS_CONFIG_FILE" ]; then
    awk -F '=' -v k="$_cs_wk" '$1 != k { print $0 }' "$CS_CONFIG_FILE" > "$_cs_tmp" 2>/dev/null || : > "$_cs_tmp"
  else
    : > "$_cs_tmp"
  fi
  if printf '%s=%s\n' "$_cs_wk" "$_cs_wv" >> "$_cs_tmp" 2>/dev/null && [ -s "$_cs_tmp" ]; then
    mv -f "$_cs_tmp" "$CS_CONFIG_FILE"
  else
    rm -f "$_cs_tmp" 2>/dev/null || true
    return 1
  fi
}

cs_module_version() {
  _cs_mv=""
  if [ -r "$MODDIR/module.prop" ]; then
    while IFS='=' read -r _cs_mk _cs_mval || [ -n "$_cs_mk" ]; do
      if [ "$_cs_mk" = "version" ]; then
        _cs_mv=$(printf '%s' "$_cs_mval" | tr -d '\r')
        break
      fi
    done < "$MODDIR/module.prop"
  fi
  printf '%s' "${_cs_mv:-v1.6.3}"
}

cs_clear_legacy_overrides() {
  [ -r "$CS_CONFIG_FILE" ] || return 0
  _cs_tmp="$CS_CONFIG_FILE.tmp.$$"
  if awk -F '=' '
    $1 != "FEAT_BLUR" && $1 != "FEAT_ANIMATIONS" && $1 != "FEAT_XML_PATCHER" &&
    $1 != "FEAT_RRO_OVERLAYS" && $1 != "FEAT_VIDEO_DEPTH" && $1 != "FEAT_MULTITASK" &&
    $1 != "FEAT_DISPLAY_HZ" { print $0 }
  ' "$CS_CONFIG_FILE" > "$_cs_tmp" 2>/dev/null; then
    mv -f "$_cs_tmp" "$CS_CONFIG_FILE"
  else
    rm -f "$_cs_tmp" 2>/dev/null || true
    return 1
  fi
}

cs_sync_rro_for_next_boot() {
  cs_detect_rom || return 0
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_rro_stage "$MODDIR" || true
  cs_clear_system_prop "$MODDIR" || true
}

cs_cmd_status() {
  cs_ensure_config || true
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_camera_load_caps
  cs_haptic_load_caps

  # Single-pass pure-POSIX read of state.prop (0 awk forks)
  _cs_wd_status="" _cs_wd_reason="" _cs_pending_keys=""
  _cs_xml_status="" _cs_xml_source="" _cs_xml_tags=""
  _cs_rro_status="" _cs_rro_staged="" _cs_ad_hosts_st="" _cs_ad_pkgs_st="" _cs_ad_pkgs_n="" _cs_cnp_st=""
  if [ -r "$CS_STATE_FILE" ]; then
    while IFS='=' read -r _cs_sk _cs_sv || [ -n "$_cs_sk" ]; do
      case "$_cs_sk" in
        WATCHDOG_STATUS)  _cs_wd_status="$_cs_sv" ;;
        WATCHDOG_REASON)  _cs_wd_reason="$_cs_sv" ;;
        PENDING_KEYS)     _cs_pending_keys="$_cs_sv" ;;
        XML_STATUS)       _cs_xml_status="$_cs_sv" ;;
        XML_SOURCE)       _cs_xml_source="$_cs_sv" ;;
        XML_PATCHED_TAGS) _cs_xml_tags="$_cs_sv" ;;
        RRO_STATUS)       _cs_rro_status="$_cs_sv" ;;
        RRO_STAGED_COUNT) _cs_rro_staged="$_cs_sv" ;;
        AD_HOSTS_STATUS)  _cs_ad_hosts_st="$_cs_sv" ;;
        AD_PKGS_STATUS)   _cs_ad_pkgs_st="$_cs_sv" ;;
        AD_PKGS_DISABLED) _cs_ad_pkgs_n="$_cs_sv" ;;
        CN_PUSH_STATUS)   _cs_cnp_st="$_cs_sv" ;;
      esac
    done < "$CS_STATE_FILE"
  fi

  _cs_strikes=$(cs_read_strikes)
  _cs_cf_guard=$(cs_detect_coreflow_guard)
  _cs_disabled="0"
  if [ -f "$MODDIR/disable" ]; then
    _cs_disabled="1"
    if [ -z "$_cs_wd_status" ] || [ "$_cs_wd_status" = "healthy" ]; then
      _cs_wd_status="safe_mode_disabled"
    fi
  fi

  # Single-pass pure-POSIX read of verify.state (0 awk forks)
  _v_faod="" _v_faud="" _v_fsu="" _v_fbl="" _v_fce="" _v_fan="" _v_fcam="" _v_fleica="" _v_fad="" _v_fhap="" _v_fcnp=""
  _v_cnp_pk="" _v_cnp_millet="" _v_cnp_game="" _v_cnp_grz="" _v_cnp_frz="" _v_cnp_au="" _v_cnp_as="" _v_cnp_sock="" _v_cnp_guard=""
  _v_adp="" _v_adh=""
  _v_xmlm="" _v_rroa="" _v_rrot="" _v_ptot="" _v_pmat="" _v_fver="" _v_fev="" _v_pct=""
  if [ -r "$CS_VERIFY_FILE" ]; then
    while IFS='=' read -r _cs_vk _cs_vv || [ -n "$_cs_vk" ]; do
      case "$_cs_vk" in
        VERIFY_FEAT_AOD_UNLOCK)     _v_faod="$_cs_vv" ;;
        VERIFY_FEAT_FLAGSHIP_AUDIO) _v_faud="$_cs_vv" ;;
        VERIFY_FEAT_FLAGSHIP_SUITE) _v_fsu="$_cs_vv" ;;
        VERIFY_FEAT_CAMERA_PRO)     _v_fcam="$_cs_vv" ;;
        VERIFY_FEAT_LEICA_BRIDGE)   _v_fleica="$_cs_vv" ;;
        VERIFY_FEAT_AD_GUARD)       _v_fad="$_cs_vv" ;;
        VERIFY_FEAT_HAPTIC_PRO)     _v_fhap="$_cs_vv" ;;
        VERIFY_FEAT_CN_PUSH_FIX)    _v_fcnp="$_cs_vv" ;;
        VERIFY_CNP_PK)              _v_cnp_pk="$_cs_vv" ;;
        VERIFY_CNP_MILLET)          _v_cnp_millet="$_cs_vv" ;;
        VERIFY_CNP_GAME_ALLOW)      _v_cnp_game="$_cs_vv" ;;
        VERIFY_CNP_GREEZER)         _v_cnp_grz="$_cs_vv" ;;
        VERIFY_CNP_GMS_FREEZES)     _v_cnp_frz="$_cs_vv" ;;
        VERIFY_CNP_AUROGON_APPS)    _v_cnp_au="$_cs_vv" ;;
        VERIFY_CNP_AUTOSTART_APPS)  _v_cnp_as="$_cs_vv" ;;
        VERIFY_CNP_FCM_SOCKET)      _v_cnp_sock="$_cs_vv" ;;
        VERIFY_CNP_GUARD)           _v_cnp_guard="$_cs_vv" ;;
        VERIFY_AD_PKGS_DISABLED)    _v_adp="$_cs_vv" ;;
        VERIFY_AD_HOSTS_STATUS)     _v_adh="$_cs_vv" ;;
        VERIFY_FEAT_BLUR)           _v_fbl="$_cs_vv" ;;
        VERIFY_FEAT_ANIMATIONS)     _v_fan="$_cs_vv" ;;
        VERIFY_FEAT_COLOR_EXPERT)   _v_fce="$_cs_vv" ;;
        VERIFY_XML_MOUNT)           _v_xmlm="$_cs_vv" ;;
        VERIFY_RRO_ACTIVE)          _v_rroa="$_cs_vv" ;;
        VERIFY_RRO_TOTAL)           _v_rrot="$_cs_vv" ;;
        VERIFY_PROPS_TOTAL)         _v_ptot="$_cs_vv" ;;
        VERIFY_PROPS_MATCHED)       _v_pmat="$_cs_vv" ;;
        VERIFY_FEAT_VERIFIED)       _v_fver="$_cs_vv" ;;
        VERIFY_FEAT_EVALUATED)      _v_fev="$_cs_vv" ;;
        COMPAT_SCORE_PCT)           _v_pct="$_cs_vv" ;;
      esac
    done < "$CS_VERIFY_FILE"
  fi

  # Single-pass pure-POSIX read of os_bugs.state
  _b_det="" _b_mit="" _b_csv=""
  if [ -r "$CS_OS_BUGS_FILE" ]; then
    while IFS='=' read -r _cs_bk _cs_bv || [ -n "$_cs_bk" ]; do
      case "$_cs_bk" in
        OS_BUGS_DETECTED)  _b_det="$_cs_bv" ;;
        OS_BUGS_MITIGATED) _b_mit="$_cs_bv" ;;
        OS_BUGS_CSV)       _b_csv="$_cs_bv" ;;
      esac
    done < "$CS_OS_BUGS_FILE"
  fi

  printf 'module_version=%s\n' "$(cs_module_version)"
  printf 'watchdog_status=%s\n' "${_cs_wd_status:-unknown}"
  printf 'watchdog_reason=%s\n' "${_cs_wd_reason:-none}"
  printf 'boot_strikes=%s\n' "${_cs_strikes:-0}"
  printf 'module_disabled=%s\n' "$_cs_disabled"
  printf 'rom_family=%s\n' "$CS_ROM_FAMILY"
  printf 'rom_version=%s\n' "${CS_ROM_VERSION:-Unknown}"
  printf 'hyperos_major=%s\n' "$CS_HYPEROS_MAJOR"
  printf 'android_sdk=%s\n' "$CS_ANDROID_SDK"
  printf 'ram_mb=%s\n' "$CS_RAM_MB"
  printf 'ram_tier=%s\n' "$CS_RAM_TIER"
  printf 'ram_tier_label=%s\n' "$CS_RAM_TIER_LABEL"
  printf 'detected_tier=%s\n' "$CS_DETECTED_TIER"
  printf 'detected_tier_label=%s\n' "$CS_DETECTED_TIER_LABEL"
  printf 'cfg_tier_mode=%s\n' "$CFG_TIER_MODE"
  printf 'eff_tier=%s\n' "$CS_EFF_TIER"
  printf 'eff_tier_label=%s\n' "$CS_EFF_TIER_LABEL"
  printf 'coreflow_guard=%s\n' "$_cs_cf_guard"
  printf 'pending_keys=%s\n' "${_cs_pending_keys:-}"

  printf 'cfg_feat_aod_unlock=%s\n' "$CFG_FEAT_AOD_UNLOCK"
  printf 'cfg_feat_flagship_audio=%s\n' "$CFG_FEAT_FLAGSHIP_AUDIO"
  printf 'cfg_feat_flagship_suite=%s\n' "$CFG_FEAT_FLAGSHIP_SUITE"
  printf 'cfg_feat_camera_pro=%s\n' "$CFG_FEAT_CAMERA_PRO"
  printf 'cfg_feat_leica_bridge=%s\n' "$CFG_FEAT_LEICA_BRIDGE"
  printf 'cfg_feat_ad_guard=%s\n' "$CFG_FEAT_AD_GUARD"
  printf 'cfg_feat_haptic_pro=%s\n' "$CFG_FEAT_HAPTIC_PRO"
  printf 'cfg_feat_cn_push_fix=%s\n' "$CFG_FEAT_CN_PUSH_FIX"
  printf 'eff_feat_blur=%s\n' "$EFF_FEAT_BLUR"
  printf 'eff_feat_adv_textures=%s\n' "$EFF_FEAT_ADV_TEXTURES"
  printf 'eff_feat_color_expert=%s\n' "$EFF_FEAT_COLOR_EXPERT"
  printf 'stock_has_expert_color=%s\n' "${CS_STOCK_HAS_EXPERT_COLOR:-0}"
  printf 'eff_feat_aod_unlock=%s\n' "$EFF_FEAT_AOD_UNLOCK"
  printf 'eff_feat_flagship_audio=%s\n' "$EFF_FEAT_FLAGSHIP_AUDIO"
  printf 'eff_feat_flagship_suite=%s\n' "$EFF_FEAT_FLAGSHIP_SUITE"
  printf 'eff_feat_camera_pro=%s\n' "$EFF_FEAT_CAMERA_PRO"
  printf 'eff_feat_leica_bridge=%s\n' "$EFF_FEAT_LEICA_BRIDGE"
  printf 'eff_feat_ad_guard=%s\n' "$EFF_FEAT_AD_GUARD"
  printf 'eff_feat_haptic_pro=%s\n' "$EFF_FEAT_HAPTIC_PRO"
  printf 'eff_feat_cn_push_fix=%s\n' "$EFF_FEAT_CN_PUSH_FIX"
  printf 'cn_push_status=%s\n' "${_cs_cnp_st:-skipped}"

  printf 'haptic_probed=%s\n' "$CS_HAPTIC_PROBED"
  printf 'haptic_class=%s\n' "$CS_HAPTIC_CLASS"
  printf 'haptic_class_label=%s\n' "$(cs_haptic_class_label)"
  printf 'haptic_motor=%s\n' "${CS_HAPTIC_STOCK_MOTOR:-unknown}"
  printf 'haptic_has_amplitude=%s\n' "$CS_HAPTIC_HAS_AMPLITUDE"
  printf 'haptic_has_primitives=%s\n' "$CS_HAPTIC_HAS_PRIMITIVES"
  printf 'haptic_has_richtap=%s\n' "$CS_HAPTIC_HAS_RICHTAP_HAL"

  printf 'cam_probed=%s\n' "$CS_CAM_PROBED"
  printf 'cam_isp=%s\n' "$CS_CAM_ISP"
  printf 'cam_hal_level=%s\n' "$CS_CAM_HAL_LEVEL"
  printf 'cam_has_raw=%s\n' "$CS_CAM_HAS_RAW"
  printf 'cam_has_manual=%s\n' "$CS_CAM_HAS_MANUAL"
  printf 'cam_has_10bit=%s\n' "$CS_CAM_HAS_10BIT"
  printf 'cam_has_4k60=%s\n' "$CS_CAM_HAS_4K60"
  printf 'cam_lens_count=%s\n' "$CS_CAM_LENS_COUNT"
  printf 'cam_apk_version=%s\n' "$CS_CAM_APK_VERSION"
  printf 'cam_leica_source=%s\n' "$CS_CAM_LEICA_SOURCE"
  printf 'cam_companion_id=%s\n' "$CS_CAM_COMPANION_ID"
  printf 'cam_companion_name=%s\n' "$CS_CAM_COMPANION_NAME"
  printf 'cam_pro_cap_count=%s\n' "$(cs_camera_pro_cap_count)"
  printf 'cam_active_unlocks=%s\n' "$(cs_camera_active_unlocks_csv)"
  printf 'cam_readiness_profile=%s\n' "$(cs_camera_readiness_profile)"
  printf 'cam_crash_count=%s\n' "$CS_CAM_CRASH_COUNT"
  printf 'cam_watchdog_status=%s\n' "$CS_CAM_WATCHDOG_STATUS"
  printf 'cam_watchdog_reason=%s\n' "$CS_CAM_WATCHDOG_REASON"

  printf 'ad_hosts_status=%s\n' "${_v_adh:-${_cs_ad_hosts_st:-skipped}}"
  printf 'ad_pkgs_status=%s\n' "${_cs_ad_pkgs_st:-skipped}"
  printf 'ad_pkgs_disabled=%s\n' "${_v_adp:-${_cs_ad_pkgs_n:-0}}"

  printf 'xml_status=%s\n' "${_cs_xml_status:-skipped}"
  printf 'xml_source=%s\n' "${_cs_xml_source:-none}"
  printf 'xml_patched_tags=%s\n' "${_cs_xml_tags:-0}"
  printf 'rro_status=%s\n' "${_cs_rro_status:-skipped}"
  printf 'rro_staged_count=%s\n' "${_cs_rro_staged:-0}"

  printf 'os_bugs_detected=%s\n' "$_b_det"
  printf 'os_bugs_mitigated=%s\n' "$_b_mit"
  printf 'os_bugs_csv=%s\n' "$_b_csv"

  printf 'verify_feat_aod_unlock=%s\n' "$_v_faod"
  printf 'verify_feat_flagship_audio=%s\n' "$_v_faud"
  printf 'verify_feat_flagship_suite=%s\n' "$_v_fsu"
  printf 'verify_feat_camera_pro=%s\n' "$_v_fcam"
  printf 'verify_feat_leica_bridge=%s\n' "$_v_fleica"
  printf 'verify_feat_ad_guard=%s\n' "$_v_fad"
  printf 'verify_feat_haptic_pro=%s\n' "$_v_fhap"
  printf 'verify_feat_cn_push_fix=%s\n' "$_v_fcnp"
  printf 'verify_cnp_pk=%s\n' "$_v_cnp_pk"
  printf 'verify_cnp_millet=%s\n' "$_v_cnp_millet"
  printf 'verify_cnp_game_allow=%s\n' "$_v_cnp_game"
  printf 'verify_cnp_greezer=%s\n' "$_v_cnp_grz"
  printf 'verify_cnp_gms_freezes=%s\n' "$_v_cnp_frz"
  printf 'verify_cnp_aurogon_apps=%s\n' "$_v_cnp_au"
  printf 'verify_cnp_autostart_apps=%s\n' "$_v_cnp_as"
  printf 'verify_cnp_fcm_socket=%s\n' "$_v_cnp_sock"
  printf 'verify_cnp_guard=%s\n' "$_v_cnp_guard"
  printf 'verify_feat_blur=%s\n' "$_v_fbl"
  printf 'verify_feat_animations=%s\n' "$_v_fan"
  printf 'verify_feat_color_expert=%s\n' "$_v_fce"
  printf 'verify_xml_mount=%s\n' "$_v_xmlm"
  printf 'verify_rro_active=%s\n' "$_v_rroa"
  printf 'verify_rro_total=%s\n' "$_v_rrot"
  printf 'verify_props_total=%s\n' "$_v_ptot"
  printf 'verify_props_matched=%s\n' "$_v_pmat"
  printf 'verify_feat_verified=%s\n' "$_v_fver"
  printf 'verify_feat_evaluated=%s\n' "$_v_fev"
  printf 'compat_score_pct=%s\n' "$_v_pct"

  printf 'log_start\n'
  if [ -r "$CS_LOG_FILE" ]; then
    tail -n 25 "$CS_LOG_FILE" 2>/dev/null || true
  fi
  printf 'log_end\n'
}

cs_cmd_tier() {
  _cs_tm=$1
  case "$_cs_tm" in
    auto|low|balanced_pro|flagship) ;;
    *)
      printf 'Invalid tier mode: %s (expected auto|low|balanced_pro|flagship)\n' "$_cs_tm" >&2
      return 1
      ;;
  esac

  cs_ensure_config || return 1
  cs_clear_legacy_overrides
  cs_write_config_key "CS_TIER_MODE" "$_cs_tm"

  cs_sync_rro_for_next_boot || true
  cs_camera_load_caps
  cs_haptic_load_caps
  cs_reassert_computility_props || true
  cs_settings_sync_all || true
  _cs_boot_tier=$(cs_state_get "BOOT_EFF_TIER")
  if [ ! -s "$CS_VERIFY_FILE" ] || [ -z "$_cs_boot_tier" ] || [ "$_cs_boot_tier" = "$CS_EFF_TIER" ]; then
    cs_verifier_run || true
  fi
  cs_add_pending_key "CS_TIER_MODE"
  cs_log "WebUI set CS_TIER_MODE=${_cs_tm} (eff=${CS_EFF_TIER}; Computility live-synced, reboot for early-boot props/XML/RRO)."
  printf 'Tier mode "%s" saved (reboot once for early-boot props/XML/RRO).\n' "$_cs_tm"
}

cs_cmd_set() {
  _cs_set_k=$1
  _cs_set_v=$2

  case "$_cs_set_k" in
    CS_TIER_MODE)
      cs_cmd_tier "$_cs_set_v"
      return $?
      ;;
    FEAT_AOD_UNLOCK|FEAT_FLAGSHIP_AUDIO|FEAT_FLAGSHIP_SUITE|FEAT_CAMERA_PRO|FEAT_LEICA_BRIDGE|FEAT_AD_GUARD|FEAT_HAPTIC_PRO|FEAT_CN_PUSH_FIX|FEAT_BLUR|FEAT_ANIMATIONS|FEAT_XML_PATCHER|FEAT_RRO_OVERLAYS|FEAT_VIDEO_DEPTH|FEAT_MULTITASK|FEAT_DISPLAY_HZ|FEAT_COLOR_EXPERT)
      case "$_cs_set_v" in
        auto|1|0) ;;
        *)
          printf 'Invalid value for %s: %s (expected auto|1|0)\n' "$_cs_set_k" "$_cs_set_v" >&2
          return 1
          ;;
      esac
      ;;
    *)
      printf 'Unknown config key: %s\n' "$_cs_set_k" >&2
      return 1
      ;;
  esac

  cs_ensure_config || return 1
  cs_write_config_key "$_cs_set_k" "$_cs_set_v"

  cs_sync_rro_for_next_boot || true
  if [ "$_cs_set_k" = "FEAT_AD_GUARD" ]; then
    cs_ad_hosts_apply || true
    cs_ad_guard_sync_pkgs 1 || true
    cs_verifier_run || true
    cs_log "WebUI live-synced FEAT_AD_GUARD=${_cs_set_v} (instant apply, no reboot required)."
    printf 'Ad-Guard updated (%s=%s) and applied immediately.\n' "$_cs_set_k" "$_cs_set_v"
    return 0
  fi
  if [ "$_cs_set_k" = "FEAT_CN_PUSH_FIX" ]; then
    cs_cn_push_sync 1 || true
    cs_verifier_run || true
    cs_log "WebUI live-synced FEAT_CN_PUSH_FIX=${_cs_set_v} (instant apply, no reboot required)."
    printf 'CN Push Fix updated (%s=%s) and applied immediately.\n' "$_cs_set_k" "$_cs_set_v"
    return 0
  fi
  case "$_cs_set_k" in
    FEAT_BLUR|FEAT_ANIMATIONS|FEAT_MULTITASK)
      cs_settings_sync_all || true
      ;;
  esac
  cs_add_pending_key "$_cs_set_k"
  cs_log "WebUI updated ${_cs_set_k}=${_cs_set_v} (reboot required for early-boot props/XML/RRO)."
  printf 'Saved %s=%s. Reboot once to apply RRO/XML/props.\n' "$_cs_set_k" "$_cs_set_v"
}

cs_cmd_preset() {
  case "${1:-}" in
    stock-safe|low)        cs_cmd_tier "low" ;;
    balanced|balanced_pro) cs_cmd_tier "balanced_pro" ;;
    flagship-max|flagship) cs_cmd_tier "flagship" ;;
    auto)                  cs_cmd_tier "auto" ;;
    *)
      printf 'Unknown preset: %s (expected auto|low|balanced_pro|flagship)\n' "${1:-}" >&2
      return 1
      ;;
  esac
}

cs_cmd_hot_sync() {
  cs_ensure_config || return 1
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_camera_probe_hardware || true
  cs_camera_crash_inspect "$CS_CONFIG_FILE" || true
  cs_haptic_probe_hardware 1 || true
  cs_reassert_computility_props || true
  cs_rro_enable_staged || true
  cs_settings_sync_all || true
  cs_ad_hosts_apply || true
  cs_ad_guard_sync_pkgs 1 || true
  cs_cn_push_sync 1 || true
  cs_os_bug_scan "late" "$MODDIR" || true
  cs_verifier_run || true
  cs_log "WebUI triggered Computility + Camera + Haptic + RRO + Ad-Guard + CN-Push + settings hot-sync & re-verification."
  printf 'Hot-Sync & re-verification completed without reboot.\n'
}

cs_cmd_camera_health() {
  cs_ensure_config || return 1
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_camera_probe_hardware 1 || true
  cs_camera_crash_inspect "$CS_CONFIG_FILE" || true
  cs_verifier_run || true
  printf 'Camera Health Check: HAL=%s | ISP=%s | Leica=%s | Watchdog=%s (crashes=%s).\n' \
    "$CS_CAM_HAL_LEVEL" "$CS_CAM_ISP" "$CS_CAM_LEICA_SOURCE" "$CS_CAM_WATCHDOG_STATUS" "$CS_CAM_CRASH_COUNT"
}

cs_cmd_camera_rollback() {
  cs_ensure_config || return 1
  cs_camera_safe_rollback "$CS_CONFIG_FILE" || return 1
  cs_add_pending_key "FEAT_LEICA_BRIDGE"
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_verifier_run || true
}

cs_cmd_cn_push_repair() {
  cs_ensure_config || return 1
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_cn_push_sync 1 || true
  cs_verifier_run || true
  cs_log "WebUI triggered CN Push Repair & FCM Reconnect (status=${CS_CNP_V_RESULT:-unknown}, pk=${CS_CNP_V_PK:-unavailable}, millet=${CS_CNP_V_MILLET:-0}, night=${CS_CNP_V_GAME_ALLOW:-0}, aurogon=${CS_CNP_V_AUROGON_APPS:-0}, sock=${CS_CNP_V_FCM_SOCKET:-unknown})."
  printf 'CN Push Repair: status=%s | PK=%s | MILLET=%s | NightDoze=%s | Aurogon=%s apps | Autostart=%s | FCM=%s.\n' \
    "${CS_CNP_V_RESULT:-skipped}" \
    "${CS_CNP_V_PK:-unavailable}" \
    "${CS_CNP_V_MILLET:-0}" \
    "${CS_CNP_V_GAME_ALLOW:-0}" \
    "${CS_CNP_V_AUROGON_APPS:-0}" \
    "${CS_CNP_V_AUTOSTART_APPS:-0}" \
    "${CS_CNP_V_FCM_SOCKET:-unknown}"
}

cs_cmd_diag_report() {
  cs_ensure_config || true
  cs_detect_rom || true
  cs_detect_ram_tier
  cs_load_config "$CS_CONFIG_FILE"
  cs_resolve_features
  cs_camera_load_caps
  cs_haptic_load_caps

  _dr_bdet="0" _dr_bmit="0" _dr_bcsv="none"
  if [ -r "$CS_OS_BUGS_FILE" ]; then
    while IFS='=' read -r _dr_bk _dr_bv || [ -n "$_dr_bk" ]; do
      case "$_dr_bk" in
        OS_BUGS_DETECTED)  [ -n "$_dr_bv" ] && _dr_bdet="$_dr_bv" ;;
        OS_BUGS_MITIGATED) [ -n "$_dr_bv" ] && _dr_bmit="$_dr_bv" ;;
        OS_BUGS_CSV)       [ -n "$_dr_bv" ] && _dr_bcsv="$_dr_bv" ;;
      esac
    done < "$CS_OS_BUGS_FILE"
  fi

  _dr_rro_inact=$(cs_verify_get VERIFY_RRO_INACTIVE)
  _dr_rro_note=""
  [ -n "$_dr_rro_inact" ] && _dr_rro_note=" inactive=[${_dr_rro_inact}]"

  printf '=== CoreSurface %s Standalone Diagnostic Report ===\n' "$(cs_module_version)"
  printf 'ROM: %s (%s) | HyperOS Major: %s | Android SDK: %s\n' \
    "$CS_ROM_FAMILY" "${CS_ROM_VERSION:-Unknown}" "$CS_HYPEROS_MAJOR" "$CS_ANDROID_SDK"
  printf 'RAM: %s MB (%s) | Tier: %s (cfg=%s, detected=%s) | CoreFlow Guard: %s\n' \
    "$CS_RAM_MB" "$CS_RAM_TIER_LABEL" "$CS_EFF_TIER" "$CFG_TIER_MODE" "$CS_DETECTED_TIER" "$(cs_detect_coreflow_guard)"
  printf 'Watchdog: %s (reason=%s, strikes=%s/2)\n' \
    "$(cs_state_get WATCHDOG_STATUS)" "$(cs_state_get WATCHDOG_REASON)" "$(cs_read_strikes)"
  printf 'Compatibility Score: %s%% (%s/%s features verified; props %s/%s matched)\n' \
    "$(cs_verify_get COMPAT_SCORE_PCT)" \
    "$(cs_verify_get VERIFY_FEAT_VERIFIED)" "$(cs_verify_get VERIFY_FEAT_EVALUATED)" \
    "$(cs_verify_get VERIFY_PROPS_MATCHED)" "$(cs_verify_get VERIFY_PROPS_TOTAL)"
  printf 'OS Bug Logic: detected=%s mitigated=%s list=%s\n' \
    "$_dr_bdet" "$_dr_bmit" "$_dr_bcsv"
  printf 'XML Patcher: status=%s mount=%s tags=%s source=%s\n' \
    "$(cs_state_get XML_STATUS)" "$(cs_verify_get VERIFY_XML_MOUNT)" \
    "$(cs_state_get XML_PATCHED_TAGS)" "$(cs_state_get XML_SOURCE)"
  printf 'RRO Overlays: status=%s active=%s/%s%s | Custom Color Expert: %s | AOD Unlock: %s\n' \
    "$(cs_state_get RRO_STATUS)" "$(cs_verify_get VERIFY_RRO_ACTIVE)" \
    "$(cs_verify_get VERIFY_RRO_TOTAL)" "$_dr_rro_note" \
    "$(cs_verify_get VERIFY_FEAT_COLOR_EXPERT)" \
    "$(cs_verify_get VERIFY_FEAT_AOD_UNLOCK)"
  printf 'Flagship Porting: Audio & Speaker=%s | Porting Suite=%s | System Ad-Guard=%s (pkgs=%s, hosts=%s) | CN Push Fix=%s\n' \
    "$(cs_verify_get VERIFY_FEAT_FLAGSHIP_AUDIO)" \
    "$(cs_verify_get VERIFY_FEAT_FLAGSHIP_SUITE)" \
    "$(cs_verify_get VERIFY_FEAT_AD_GUARD)" \
    "$(cs_verify_get VERIFY_AD_PKGS_DISABLED)" \
    "$(cs_verify_get VERIFY_AD_HOSTS_STATUS)" \
    "$(cs_verify_get VERIFY_FEAT_CN_PUSH_FIX)"
  printf 'CN Push Engine: status=%s | PK=%s | MILLET=%s | NightDoze=%s | Greezer=%s (freezes=%s) | Aurogon=%s apps | Autostart=%s | Socket=%s | Guard=%s\n' \
    "$(cs_verify_get VERIFY_FEAT_CN_PUSH_FIX)" \
    "$(cs_verify_get VERIFY_CNP_PK)" \
    "$(cs_verify_get VERIFY_CNP_MILLET)" \
    "$(cs_verify_get VERIFY_CNP_GAME_ALLOW)" \
    "$(cs_verify_get VERIFY_CNP_GREEZER)" \
    "$(cs_verify_get VERIFY_CNP_GMS_FREEZES)" \
    "$(cs_verify_get VERIFY_CNP_AUROGON_APPS)" \
    "$(cs_verify_get VERIFY_CNP_AUTOSTART_APPS)" \
    "$(cs_verify_get VERIFY_CNP_FCM_SOCKET)" \
    "$(cs_verify_get VERIFY_CNP_GUARD)"
  printf 'Haptic Engine: status=%s | Class=%s | Motor=%s | Amp=%s Prim=%s RichTap=%s\n' \
    "$(cs_verify_get VERIFY_FEAT_HAPTIC_PRO)" \
    "$(cs_haptic_class_label)" "${CS_HAPTIC_STOCK_MOTOR:-unknown}" \
    "$CS_HAPTIC_HAS_AMPLITUDE" "$CS_HAPTIC_HAS_PRIMITIVES" "$CS_HAPTIC_HAS_RICHTAP_HAL"
  printf 'Camera Engine: Pro=%s | Leica Bridge=%s (source=%s, companion=%s) | HAL=%s ISP=%s RAW=%s Manual=%s 4K60=%s 10bit=%s | Watchdog=%s (crashes=%s)\n' \
    "$(cs_verify_get VERIFY_FEAT_CAMERA_PRO)" \
    "$(cs_verify_get VERIFY_FEAT_LEICA_BRIDGE)" \
    "$CS_CAM_LEICA_SOURCE" "${CS_CAM_COMPANION_ID:-none}" \
    "$CS_CAM_HAL_LEVEL" "$CS_CAM_ISP" "$CS_CAM_HAS_RAW" "$CS_CAM_HAS_MANUAL" "$CS_CAM_HAS_4K60" "$CS_CAM_HAS_10BIT" \
    "$CS_CAM_WATCHDOG_STATUS" "$CS_CAM_CRASH_COUNT"
  printf 'Camera Unlocks: [%s] | Companion Profile: %s\n' \
    "$(cs_camera_active_unlocks_csv)" "$(cs_camera_readiness_profile)"
  if [ -r "$CS_LOG_FILE" ]; then
    printf '\n--- Recent Logs ---\n'
    tail -n 15 "$CS_LOG_FILE" 2>/dev/null || true
  fi
}

cs_cmd_export_diag() {
  _ed_out=${1:-${CORESURFACE_DIAG_EXPORT_PATH:-/sdcard/Download/coresurface-diag.txt}}
  _ed_dir=$(dirname -- "$_ed_out")
  mkdir -p "$_ed_dir" 2>/dev/null || {
    printf 'Failed to create export directory: %s\n' "$_ed_dir" >&2
    return 1
  }
  _ed_tmp="${_ed_out}.tmp.$$"
  if ! cs_cmd_diag_report > "$_ed_tmp"; then
    rm -f "$_ed_tmp"
    printf 'Failed to write diagnostic report to %s\n' "$_ed_out" >&2
    return 1
  fi
  mv -f "$_ed_tmp" "$_ed_out"
  chmod 0644 "$_ed_out" 2>/dev/null || true
  cs_log "WebUI exported diagnostic report to ${_ed_out}."
  printf 'Diagnostic exported to %s\n' "$_ed_out"
}

cs_cmd_export_config() {
  cs_ensure_config || return 1
  _ec_out=${1:-${CORESURFACE_CONFIG_BACKUP_PATH:-/sdcard/Download/coresurface-config.prop}}
  _ec_dir=$(dirname -- "$_ec_out")
  mkdir -p "$_ec_dir" 2>/dev/null || {
    printf 'Failed to create backup directory: %s\n' "$_ec_dir" >&2
    return 1
  }
  cp -f "$CS_CONFIG_FILE" "$_ec_out" 2>/dev/null || {
    printf 'Failed to backup config to %s\n' "$_ec_out" >&2
    return 1
  }
  chmod 0644 "$_ec_out" 2>/dev/null || true
  cs_log "WebUI backed up config.prop to ${_ec_out}."
  printf 'Config backed up to %s\n' "$_ec_out"
}

cs_cmd_import_config() {
  cs_ensure_config || return 1
  _ic_in=${1:-${CORESURFACE_CONFIG_BACKUP_PATH:-/sdcard/Download/coresurface-config.prop}}
  if [ ! -r "$_ic_in" ]; then
    printf 'Backup file not found: %s\n' "$_ic_in" >&2
    return 1
  fi

  _ic_count=0
  while IFS='=' read -r _ic_k _ic_v || [ -n "$_ic_k" ]; do
    _ic_k=$(printf '%s' "$_ic_k" | tr -d '\r')
    _ic_v=$(printf '%s' "$_ic_v" | tr -d '\r')
    case "$_ic_k" in
      CS_TIER_MODE)
        case "$_ic_v" in
          auto|low|balanced_pro|flagship)
            cs_write_config_key "$_ic_k" "$_ic_v"
            _ic_count=$((_ic_count + 1))
            ;;
          lite)
            cs_write_config_key "$_ic_k" "low"
            _ic_count=$((_ic_count + 1))
            ;;
          max_flagship)
            cs_write_config_key "$_ic_k" "flagship"
            _ic_count=$((_ic_count + 1))
            ;;
        esac
        ;;
      FEAT_AOD_UNLOCK|FEAT_FLAGSHIP_AUDIO|FEAT_FLAGSHIP_SUITE|FEAT_CAMERA_PRO|FEAT_LEICA_BRIDGE|FEAT_AD_GUARD|FEAT_HAPTIC_PRO|FEAT_CN_PUSH_FIX|FEAT_BLUR|FEAT_ANIMATIONS|FEAT_XML_PATCHER|FEAT_RRO_OVERLAYS|FEAT_VIDEO_DEPTH|FEAT_MULTITASK|FEAT_DISPLAY_HZ|FEAT_COLOR_EXPERT)
        case "$_ic_v" in
          auto|0|1)
            cs_write_config_key "$_ic_k" "$_ic_v"
            _ic_count=$((_ic_count + 1))
            ;;
        esac
        ;;
    esac
  done < "$_ic_in"

  if [ "$_ic_count" -eq 0 ]; then
    printf 'No valid CoreSurface settings found in %s\n' "$_ic_in" >&2
    return 1
  fi

  cs_sync_rro_for_next_boot || true
  cs_camera_load_caps
  cs_haptic_load_caps
  cs_reassert_computility_props || true
  cs_settings_sync_all || true
  cs_ad_hosts_apply || true
  cs_ad_guard_sync_pkgs 1 || true
  cs_cn_push_sync 1 || true
  cs_verifier_run || true
  cs_add_pending_key "CS_TIER_MODE"
  cs_log "WebUI imported ${_ic_count} setting(s) from ${_ic_in}."
  printf 'Restored %s setting(s) from %s. Reboot once to apply early-boot changes.\n' "$_ic_count" "$_ic_in"
}

cs_cmd_reset_safemode() {
  cs_watchdog_init_dir || return 1
  rm -f "$MODDIR/disable"
  cs_write_strikes "0"
  cs_sync_rro_for_next_boot || true
  cs_state_set "WATCHDOG_STATUS" "pending_reboot"
  cs_state_set "WATCHDOG_REASON" "safemode_cleared_by_user"
  cs_log "WebUI cleared Safe-Mode: removed ${MODDIR}/disable, reset boot_strikes=0."
  printf 'Safe-Mode cleared and module re-enabled. Reboot to apply.\n'
}

case "${1:-}" in
  status)          cs_cmd_status ;;
  tier)            cs_ctl_lock && cs_cmd_tier "${2:-}" ;;
  set)             cs_ctl_lock && cs_cmd_set "${2:-}" "${3:-}" ;;
  preset)          cs_ctl_lock && cs_cmd_preset "${2:-}" ;;
  hot-sync)        cs_ctl_lock && cs_cmd_hot_sync ;;
  cn-push-repair)  cs_ctl_lock && cs_cmd_cn_push_repair ;;
  camera-health)   cs_ctl_lock && cs_cmd_camera_health ;;
  camera-rollback) cs_ctl_lock && cs_cmd_camera_rollback ;;
  diag-report)     cs_cmd_diag_report ;;
  export-diag)     cs_cmd_export_diag "${2:-}" ;;
  export-config)   cs_ctl_lock && cs_cmd_export_config "${2:-}" ;;
  import-config)   cs_ctl_lock && cs_cmd_import_config "${2:-}" ;;
  reset-safemode)  cs_ctl_lock && cs_cmd_reset_safemode ;;
  *)
    printf 'Usage: %s {status|tier <auto|low|balanced_pro|flagship>|set <KEY> <VALUE>|preset <...>|hot-sync|cn-push-repair|camera-health|camera-rollback|diag-report|export-diag [path]|export-config [path]|import-config [path]|reset-safemode}\n' "$0" >&2
    exit 1
    ;;
esac
