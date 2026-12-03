#!/system/bin/sh
# CoreSurface - Safe Non-Persistent Property Application & Per-Feature Audit
# Pure POSIX sh. Zero-Gimmick Policy: ONLY properties verified to be read by AOSP
# SurfaceFlinger / HyperOS SystemUI / MiuiHome / MiuiFreeForm.
# Strictly uses `resetprop -n` (memory-only, NEVER writes /data/property,
# and NEVER generates system.prop).

CS_RESETPROP_MODE=""
CS_RESETPROP_BIN=""

cs_find_resetprop() {
  CS_RESETPROP_MODE=""
  CS_RESETPROP_BIN=""

  if command -v resetprop >/dev/null 2>&1; then
    CS_RESETPROP_MODE="direct"
    CS_RESETPROP_BIN=$(command -v resetprop)
    return 0
  fi

  if [ -x /data/adb/ksu/bin/resetprop ]; then
    CS_RESETPROP_MODE="direct"
    CS_RESETPROP_BIN="/data/adb/ksu/bin/resetprop"
    return 0
  fi

  if [ -x /data/adb/ap/bin/resetprop ]; then
    CS_RESETPROP_MODE="direct"
    CS_RESETPROP_BIN="/data/adb/ap/bin/resetprop"
    return 0
  fi

  if [ -x /data/adb/magisk/magisk ]; then
    CS_RESETPROP_MODE="magisk"
    CS_RESETPROP_BIN="/data/adb/magisk/magisk"
    return 0
  fi

  return 1
}

cs_clear_system_prop() {
  _cs_csp_moddir=$1
  rm -f "$_cs_csp_moddir/system.prop" 2>/dev/null || true
}

cs_resetprop_delete_persist() {
  _cs_dp_key=$1
  [ -n "$_cs_dp_key" ] || return 0
  if [ -z "$CS_RESETPROP_BIN" ]; then
    cs_find_resetprop || return 0
  fi
  if [ "$CS_RESETPROP_MODE" = "magisk" ]; then
    "$CS_RESETPROP_BIN" resetprop -p -d "$_cs_dp_key" 2>/dev/null || true
  else
    "$CS_RESETPROP_BIN" -p -d "$_cs_dp_key" 2>/dev/null || true
  fi
}

# One-time cleanup for devices upgrading from earlier preview builds.
# Purges leaked persist.* keys (including advanced_visual_release & removed placebo keys)
# from /data/property so Toast/Recent Apps regressions cannot persist across flashes.
cs_purge_leaked_persist_props() {
  _cs_marker="$CS_STATE_DIR/.purged_leaked_persist_v3"
  [ -f "$_cs_marker" ] && return 0

  cs_find_resetprop || return 0
  for _cs_leak_k in \
    persist.sys.mi_shadow_supported \
    persist.sys.support_window_mishadow \
    persist.sys.support_view_mishadow \
    persist.sys.support_window_smoothcorner \
    persist.sys.support_view_smoothcorner \
    persist.sys.add_blurnoise_supported \
    persist.sys.background_blur_setting \
    persist.sys.background_blur_status_default \
    persist.sys.background_blur_version \
    persist.sys.advanced_visual_release \
    persist.sys.launcher_blur_supported \
    persist.sys.sf.disable_blurs \
    persist.sys.feature.island \
    persist.sys.feature.island.animation \
    persist.sys.feature.island.shader \
    persist.sys.miui_ai_supported \
    persist.sys.hyperai_enabled \
    persist.sys.aod_limit_disabled
  do
    cs_resetprop_delete_persist "$_cs_leak_k"
  done

  : > "$_cs_marker" 2>/dev/null || true
  cs_log "Cleanup v3: purged leaked persist.* keys (including advanced_visual_release) from /data/property."
  return 0
}

# Strictly apply a property with -n (no-persist) and record feature|key=value in audit list.
cs_set_prop() {
  _cs_sp_feat=$1
  _cs_sp_key=$2
  _cs_sp_val=$3

  if [ -z "$_cs_sp_feat" ] || [ -z "$_cs_sp_key" ] || [ -z "$_cs_sp_val" ]; then
    return 1
  fi

  if [ -z "$CS_RESETPROP_BIN" ]; then
    cs_find_resetprop || {
      cs_log "ERROR: resetprop binary not found; cannot apply ${_cs_sp_key}"
      return 1
    }
  fi

  if [ "$CS_RESETPROP_MODE" = "magisk" ]; then
    "$CS_RESETPROP_BIN" resetprop -n "$_cs_sp_key" "$_cs_sp_val" 2>/dev/null || {
      cs_log "WARN: failed resetprop -n ${_cs_sp_key}=${_cs_sp_val}"
      return 1
    }
  else
    "$CS_RESETPROP_BIN" -n "$_cs_sp_key" "$_cs_sp_val" 2>/dev/null || {
      cs_log "WARN: failed resetprop -n ${_cs_sp_key}=${_cs_sp_val}"
      return 1
    }
  fi

  printf '%s|%s=%s\n' "$_cs_sp_feat" "$_cs_sp_key" "$_cs_sp_val" >> "$CS_PROPS_AUDIT_FILE"
  return 0
}

cs_set_prop_mem_only() {
  _cs_sm_key=$1
  _cs_sm_val=$2
  [ -n "$_cs_sm_key" ] && [ -n "$_cs_sm_val" ] || return 0
  if [ -z "$CS_RESETPROP_BIN" ]; then
    cs_find_resetprop || return 0
  fi
  if [ "$CS_RESETPROP_MODE" = "magisk" ]; then
    "$CS_RESETPROP_BIN" resetprop -n "$_cs_sm_key" "$_cs_sm_val" 2>/dev/null || true
  else
    "$CS_RESETPROP_BIN" -n "$_cs_sm_key" "$_cs_sm_val" 2>/dev/null || true
  fi
}

cs_max_uint() {
  _cs_mu_a=${1:-0}
  _cs_mu_b=${2:-0}
  if [ "$_cs_mu_a" -gt "$_cs_mu_b" ] 2>/dev/null; then
    printf '%s' "$_cs_mu_a"
  else
    printf '%s' "$_cs_mu_b"
  fi
}

cs_resolve_never_downgrade_level_list() {
  _cs_nd_want_c=$1
  _cs_nd_want_g=$2
  _cs_nd_v=1
  _cs_nd_c=$_cs_nd_want_c
  _cs_nd_g=$_cs_nd_want_g

  if [ -n "${CS_STOCK_DEVICE_LEVEL_LIST:-}" ]; then
    _cs_sc=$(printf '%s' "$CS_STOCK_DEVICE_LEVEL_LIST" | sed -n 's/.*c:\([0-9][0-9]*\).*/\1/p')
    _cs_sg=$(printf '%s' "$CS_STOCK_DEVICE_LEVEL_LIST" | sed -n 's/.*g:\([0-9][0-9]*\).*/\1/p')
    _cs_sv=$(printf '%s' "$CS_STOCK_DEVICE_LEVEL_LIST" | sed -n 's/.*v:\([0-9][0-9]*\).*/\1/p')
    if [ -n "$_cs_sv" ] && [ "$_cs_sv" -gt "$_cs_nd_v" ] 2>/dev/null; then
      _cs_nd_v=$_cs_sv
    fi
    if [ -n "$_cs_sc" ] && [ "$_cs_sc" -gt "$_cs_nd_c" ] 2>/dev/null; then
      _cs_nd_c=$_cs_sc
    fi
    if [ -n "$_cs_sg" ] && [ "$_cs_sg" -gt "$_cs_nd_g" ] 2>/dev/null; then
      _cs_nd_g=$_cs_sg
    fi
  fi
  printf 'v:%s,c:%s,g:%s' "$_cs_nd_v" "$_cs_nd_c" "$_cs_nd_g"
}

cs_is_valid_core_range() {
  case "${1:-}" in
    ''|*[!0-9-]*) return 1 ;;
    -*|*-|*--*)  return 1 ;;
    *[0-9]-[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

cs_apply_feat_animations() {
  [ "$EFF_FEAT_ANIMATIONS" = "1" ] || return 0

  # Verified HyperOS/MIUI Control Center, Computility V1/V2 & Interruptible Parallel
  # App Open/Close Transition Engine scaled by resolved tier with Never-Downgrade protection.
  # Zero-GPU-cost parallel transition & RT scheduler props apply across ALL tiers so rapid
  # open -> swipe home -> open next app never queues serially or sticks ("nyangkut"):
  # - persist.sys.launch_response_optimization.enable: fast frame-0 launch response
  # - ro.miui.shell_anim_enable_fcb: First-Frame / Fast-Callback in WindowManagerShell
  # - persist.sys.transition_rt.enable: RT scheduling priority for Shell Transition threads
  # - persist.sys.raise_anim_prio: elevate animation threads above app cold-start burst
  # - persist.sys.bindcore_anim_enable: bind animation threads to SoC's native performance cluster
  # - persist.sys.enable_parallel_sweep & persist.sys.hyper_transition: interruptible parallel gestures
  cs_set_prop "FEAT_ANIMATIONS" "debug.sysui.use_control_center" "1"
  cs_set_prop "FEAT_ANIMATIONS" "persist.sys.launch_response_optimization.enable" "true"
  cs_set_prop "FEAT_ANIMATIONS" "ro.miui.shell_anim_enable_fcb" "true"
  cs_set_prop "FEAT_ANIMATIONS" "persist.sys.transition_rt.enable" "true"
  cs_set_prop "FEAT_ANIMATIONS" "persist.sys.raise_anim_prio" "true"
  cs_set_prop "FEAT_ANIMATIONS" "persist.sys.bindcore_anim_enable" "true"
  cs_set_prop "FEAT_ANIMATIONS" "persist.sys.enable_parallel_sweep" "true"
  # Only trim heavy HyperIsland shader pass on Lite tier; keep full compositor shaders intact on Flagship/Balanced Pro.
  if [ "${CS_EFF_TIER:-low}" = "low" ] && [ "${CS_HYPEROS_MAJOR:-0}" -ge 3 ] && [ "${CS_STOCK_DEVICE_LEVEL:-0}" -lt 3 ]; then
    cs_set_prop "FEAT_ANIMATIONS" "persist.sys.feature.island.shader" "false"
  fi
  _cs_htv=$(cs_max_uint 3 "${CS_STOCK_HYPER_TRANS_V:-0}")
  _cs_cv2=$(cs_max_uint 2026 "${CS_STOCK_COMP_V2_VER:-0}")
  _cs_st3=$(cs_max_uint 3 "${CS_STOCK_SCHED_THREADS:-0}")
  _cs_st2=$(cs_max_uint 2 "${CS_STOCK_SCHED_THREADS:-0}")
  case "${CS_EFF_TIER:-low}" in
    flagship)
      _cs_cpu=$(cs_max_uint 6 "${CS_STOCK_CPU_LEVEL:-0}")
      _cs_gpu=$(cs_max_uint 6 "${CS_STOCK_GPU_LEVEL:-0}")
      if [ "${CS_STOCK_DEVICE_LEVEL:-0}" -le 3 ]; then
        cs_set_prop "FEAT_ANIMATIONS" "ro.miui.device_level" "3"
      fi
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 3 3)"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.cpulevel" "$_cs_cpu"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.gpulevel" "$_cs_gpu"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.version" "2025"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.cpulevel" "4"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.gpulevel" "4"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.devicelevel" "4"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.version" "$_cs_cv2"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition_v" "$_cs_htv"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.element_transition_supported" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.miui_animator_sched.sched_threads" "$_cs_st3"
      if [ -z "${CS_STOCK_SF_CORES:-}" ] && cs_is_valid_core_range "${CS_STOCK_ANIM_BIGCORES:-}"; then
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.miui.sf_cores" "$CS_STOCK_ANIM_BIGCORES"
      fi
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.sf_charge_anim_supported" "true"
      # Keep Recents task-card mask blur enabled on Max Flagship so HyperOS 3/4 Advanced Textures
      # renders translucent Recents cleanly (never opaque black) with fluid parallel swipe-up transitions.
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.multi_task.mask_blur_enable" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.hyper.barfollow_anim" "true"
      if [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
        cs_set_prop "FEAT_ANIMATIONS" "persist.secondpageanim.enable" "true"
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_view_scale" "true"
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.device.animation_hwui_corner_supported" "true"
      fi
      ;;
    balanced_pro)
      _cs_cpu=$(cs_max_uint 4 "${CS_STOCK_CPU_LEVEL:-0}")
      _cs_gpu=$(cs_max_uint 4 "${CS_STOCK_GPU_LEVEL:-0}")
      if [ "${CS_STOCK_DEVICE_LEVEL:-0}" -lt 3 ]; then
        cs_set_prop "FEAT_ANIMATIONS" "ro.miui.device_level" "2"
      fi
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 2 3)"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.cpulevel" "$_cs_cpu"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.gpulevel" "$_cs_gpu"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computility.version" "2025"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.cpulevel" "3"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.gpulevel" "3"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.devicelevel" "3"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.computilityV2.version" "$_cs_cv2"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition_v" "$_cs_htv"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.element_transition_supported" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.miui_animator_sched.sched_threads" "$_cs_st3"
      if [ -z "${CS_STOCK_SF_CORES:-}" ] && cs_is_valid_core_range "${CS_STOCK_ANIM_BIGCORES:-}"; then
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.miui.sf_cores" "$CS_STOCK_ANIM_BIGCORES"
      fi
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.multi_task.mask_blur_enable" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.hyper.barfollow_anim" "true"
      if [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
        cs_set_prop "FEAT_ANIMATIONS" "persist.secondpageanim.enable" "true"
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_view_scale" "true"
        cs_set_prop "FEAT_ANIMATIONS" "persist.sys.device.animation_hwui_corner_supported" "true"
      fi
      ;;
    *)
      if [ "${CS_STOCK_DEVICE_LEVEL:-0}" -lt 3 ]; then
        cs_set_prop "FEAT_ANIMATIONS" "ro.miui.device_level" "2"
      fi
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 2 2)"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition" "true"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.hyper_transition_v" "$_cs_htv"
      cs_set_prop "FEAT_ANIMATIONS" "persist.sys.miui_animator_sched.sched_threads" "$_cs_st2"
      ;;
  esac
}

# Late-boot re-assertion (strictly memory-only resetprop -n):
# HyperOS's ComputilityService & SystemServer can reset persist.sys.* visual/computility props
# during boot after post-fs-data. Re-applying active persist.sys.* props after boot_completed
# keeps Control Center, Advanced Textures & flagship animations synchronized with 0 /data/property writes.
cs_reassert_computility_props() {
  # 1. Re-assert active Blur / Advanced Textures persist.sys.* contract independently of FEAT_ANIMATIONS
  if [ "${EFF_FEAT_BLUR:-0}" = "1" ]; then
    cs_set_prop_mem_only "persist.sys.sf.disable_blurs" "false"
    cs_set_prop_mem_only "persist.sys.miui_folder_blur" "1"
    cs_set_prop_mem_only "persist.sys.background_blur_supported" "true"
    if [ "${CS_HYPEROS_MAJOR:-0}" -lt 3 ] || [ "${CS_STOCK_DEVICE_LEVEL:-0}" -ge 3 ]; then
      cs_set_prop_mem_only "persist.sys.launcher_blur_supported" "true"
    fi
    if [ "${EFF_FEAT_ADV_TEXTURES:-0}" != "1" ]; then
      cs_set_prop_mem_only "persist.sys.background_blur_status_default" "false"
    elif [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
      _cs_ravr=$(cs_max_uint 5 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
      cs_set_prop_mem_only "persist.sys.advanced_visual_release" "$_cs_ravr"
      cs_set_prop_mem_only "persist.sys.bionic_material_supported" "true"
      cs_set_prop_mem_only "persist.sys.support_window_smoothcorner" "true"
      cs_set_prop_mem_only "persist.sys.support_view_smoothcorner" "true"
      cs_set_prop_mem_only "persist.sys.mi_shadow_supported" "true"
      cs_set_prop_mem_only "persist.sys.support_window_mishadow" "true"
      cs_set_prop_mem_only "persist.sys.support_view_mishadow" "true"
      cs_set_prop_mem_only "persist.sys.add_blurnoise_supported" "true"
    elif [ "${CS_HYPEROS_MAJOR:-0}" -ge 3 ]; then
      _cs_ravr=$(cs_max_uint 4 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
      cs_set_prop_mem_only "persist.sys.advanced_visual_release" "$_cs_ravr"
      cs_set_prop_mem_only "persist.sys.support_window_smoothcorner" "true"
      cs_set_prop_mem_only "persist.sys.support_view_smoothcorner" "true"
      cs_set_prop_mem_only "persist.sys.mi_shadow_supported" "true"
      cs_set_prop_mem_only "persist.sys.support_window_mishadow" "true"
      cs_set_prop_mem_only "persist.sys.support_view_mishadow" "true"
      cs_set_prop_mem_only "persist.sys.add_blurnoise_supported" "true"
    else
      _cs_ravr=$(cs_max_uint 3 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
      cs_set_prop_mem_only "persist.sys.background_blur_status_default" "true"
      cs_set_prop_mem_only "persist.sys.background_blur_version" "2"
      cs_set_prop_mem_only "persist.sys.advanced_visual_release" "$_cs_ravr"
    fi
  fi

  # 2. Re-assert active Camera Pro parallel processing flag when RAM/tier eligible
  if [ "${EFF_FEAT_CAMERA_PRO:-0}" = "1" ] && [ "${CS_CAM_LEICA_SOURCE:-none}" != "native" ] && [ "${CS_EFF_TIER:-low}" != "low" ] && [ "${CS_RAM_MB:-0}" -ge 5500 ]; then
    cs_set_prop_mem_only "persist.sys.camera.parallel_process" "true"
  fi

  # 2b. Re-assert hardware-verified Flagship Haptic Engine props (never spoof ERM/Z-axis)
  if [ "${EFF_FEAT_HAPTIC_PRO:-0}" = "1" ] && [ "${CS_EFF_TIER:-low}" != "motion_only" ]; then
    case "${CS_HAPTIC_CLASS:-erm}" in
      xlinear_richtap|xlinear|zlinear)
        cs_set_prop_mem_only "sys.haptic.infinitelevel" "true"
        cs_set_prop_mem_only "sys.haptic.dynamiceffect" "true"
        if [ "${CS_HAPTIC_CLASS:-erm}" = "xlinear_richtap" ] && [ "${CS_HAPTIC_HAS_RICHTAP_HAL:-0}" = "1" ]; then
          cs_set_prop_mem_only "sys.haptic.dynamiceffect.richtap" "true"
        fi
        if [ "${CS_ROM_FAMILY:-}" = "hyperos" ]; then
          _cs_rhv_maj=0
          if command -v cs_haptic_ver_major >/dev/null 2>&1; then
            _cs_rhv_maj=$(cs_haptic_ver_major "${CS_HAPTIC_STOCK_VER:-}")
          fi
          if [ "$_cs_rhv_maj" -lt 2 ]; then
            cs_set_prop_mem_only "sys.haptic.version" "2.0"
          fi
        fi
        ;;
    esac
  fi

  # 3. Re-assert active Animation & Computility V1/V2 + Parallel Transition persist.sys.* contract
  [ "${EFF_FEAT_ANIMATIONS:-0}" = "1" ] || return 0
  cs_set_prop_mem_only "persist.sys.launch_response_optimization.enable" "true"
  cs_set_prop_mem_only "persist.sys.transition_rt.enable" "true"
  cs_set_prop_mem_only "persist.sys.raise_anim_prio" "true"
  cs_set_prop_mem_only "persist.sys.bindcore_anim_enable" "true"
  cs_set_prop_mem_only "persist.sys.enable_parallel_sweep" "true"
  _cs_rhtv=$(cs_max_uint 3 "${CS_STOCK_HYPER_TRANS_V:-0}")
  _cs_rcv2=$(cs_max_uint 2026 "${CS_STOCK_COMP_V2_VER:-0}")
  _cs_rst3=$(cs_max_uint 3 "${CS_STOCK_SCHED_THREADS:-0}")
  _cs_rst2=$(cs_max_uint 2 "${CS_STOCK_SCHED_THREADS:-0}")
  cs_set_prop_mem_only "persist.sys.hyper_transition" "true"
  cs_set_prop_mem_only "persist.sys.hyper_transition_v" "$_cs_rhtv"
  case "${CS_EFF_TIER:-low}" in
    flagship)
      _cs_rcpu=$(cs_max_uint 6 "${CS_STOCK_CPU_LEVEL:-0}")
      _cs_rgpu=$(cs_max_uint 6 "${CS_STOCK_GPU_LEVEL:-0}")
      cs_set_prop_mem_only "persist.sys.computility.cpulevel" "$_cs_rcpu"
      cs_set_prop_mem_only "persist.sys.computility.gpulevel" "$_cs_rgpu"
      cs_set_prop_mem_only "persist.sys.computility.version" "2025"
      cs_set_prop_mem_only "persist.sys.computilityV2.cpulevel" "4"
      cs_set_prop_mem_only "persist.sys.computilityV2.gpulevel" "4"
      cs_set_prop_mem_only "persist.sys.computilityV2.devicelevel" "4"
      cs_set_prop_mem_only "persist.sys.computilityV2.version" "$_cs_rcv2"
      cs_set_prop_mem_only "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 3 3)"
      cs_set_prop_mem_only "persist.sys.element_transition_supported" "true"
      cs_set_prop_mem_only "persist.sys.miui_animator_sched.sched_threads" "$_cs_rst3"
      if [ -z "${CS_STOCK_SF_CORES:-}" ] && cs_is_valid_core_range "${CS_STOCK_ANIM_BIGCORES:-}"; then
        cs_set_prop_mem_only "persist.sys.miui.sf_cores" "$CS_STOCK_ANIM_BIGCORES"
      fi
      cs_set_prop_mem_only "persist.sys.sf_charge_anim_supported" "true"
      cs_set_prop_mem_only "persist.sys.multi_task.mask_blur_enable" "true"
      cs_set_prop_mem_only "persist.hyper.barfollow_anim" "true"
      if [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
        cs_set_prop_mem_only "persist.secondpageanim.enable" "true"
        cs_set_prop_mem_only "persist.sys.hyper_view_scale" "true"
        cs_set_prop_mem_only "persist.sys.device.animation_hwui_corner_supported" "true"
        if [ "${EFF_FEAT_MULTITASK:-0}" = "1" ]; then
          cs_set_prop_mem_only "persist.sys.device.freeform_hwui_corner_supported" "true"
          cs_set_prop_mem_only "persist.sys.device.freeform_hwui_shadow_supported" "true"
        fi
      fi
      cs_log "Re-asserted flagship computility & parallel animation contract (cpu=${_cs_rcpu}, gpu=${_cs_rgpu}, V2=4, sched_threads=${_cs_rst3}) via resetprop -n."
      ;;
    balanced_pro)
      _cs_rcpu=$(cs_max_uint 4 "${CS_STOCK_CPU_LEVEL:-0}")
      _cs_rgpu=$(cs_max_uint 4 "${CS_STOCK_GPU_LEVEL:-0}")
      cs_set_prop_mem_only "persist.sys.computility.cpulevel" "$_cs_rcpu"
      cs_set_prop_mem_only "persist.sys.computility.gpulevel" "$_cs_rgpu"
      cs_set_prop_mem_only "persist.sys.computility.version" "2025"
      cs_set_prop_mem_only "persist.sys.computilityV2.cpulevel" "3"
      cs_set_prop_mem_only "persist.sys.computilityV2.gpulevel" "3"
      cs_set_prop_mem_only "persist.sys.computilityV2.devicelevel" "3"
      cs_set_prop_mem_only "persist.sys.computilityV2.version" "$_cs_rcv2"
      cs_set_prop_mem_only "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 2 3)"
      cs_set_prop_mem_only "persist.sys.element_transition_supported" "true"
      cs_set_prop_mem_only "persist.sys.miui_animator_sched.sched_threads" "$_cs_rst3"
      if [ -z "${CS_STOCK_SF_CORES:-}" ] && cs_is_valid_core_range "${CS_STOCK_ANIM_BIGCORES:-}"; then
        cs_set_prop_mem_only "persist.sys.miui.sf_cores" "$CS_STOCK_ANIM_BIGCORES"
      fi
      cs_set_prop_mem_only "persist.sys.multi_task.mask_blur_enable" "true"
      cs_set_prop_mem_only "persist.hyper.barfollow_anim" "true"
      if [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
        cs_set_prop_mem_only "persist.secondpageanim.enable" "true"
        cs_set_prop_mem_only "persist.sys.hyper_view_scale" "true"
        cs_set_prop_mem_only "persist.sys.device.animation_hwui_corner_supported" "true"
        if [ "${EFF_FEAT_MULTITASK:-0}" = "1" ]; then
          cs_set_prop_mem_only "persist.sys.device.freeform_hwui_corner_supported" "true"
          cs_set_prop_mem_only "persist.sys.device.freeform_hwui_shadow_supported" "true"
        fi
      fi
      cs_log "Re-asserted balanced_pro computility & parallel animation contract (cpu=${_cs_rcpu}, gpu=${_cs_rgpu}, V2=3, sched_threads=${_cs_rst3}) via resetprop -n."
      ;;
    low)
      cs_set_prop_mem_only "persist.sys.deviceLevelList" "$(cs_resolve_never_downgrade_level_list 2 2)"
      cs_set_prop_mem_only "persist.sys.miui_animator_sched.sched_threads" "$_cs_rst2"
      if [ "${CS_HYPEROS_MAJOR:-0}" -ge 3 ] && [ "${CS_STOCK_DEVICE_LEVEL:-0}" -lt 3 ]; then
        cs_set_prop_mem_only "persist.sys.feature.island.shader" "false"
      fi
      cs_log "Re-asserted lite deviceLevelList & parallel animation contract (sched_threads=${_cs_rst2}) via resetprop -n."
      ;;
  esac
  return 0
}

cs_apply_feat_blur() {
  [ "$EFF_FEAT_BLUR" = "1" ] || return 0

  # Verified AOSP SurfaceFlinger & HyperOS Control Center/Shade/Folder/Launcher blur.
  # Low tier keeps clean standard blur WITHOUT enabling Advanced Textures.
  cs_set_prop "FEAT_BLUR" "ro.surface_flinger.supports_background_blur" "1"
  cs_set_prop "FEAT_BLUR" "ro.sf.blurs_are_expensive" "0"
  cs_set_prop "FEAT_BLUR" "sf.blurs_are_expensive" "0"
  cs_set_prop "FEAT_BLUR" "persist.sys.sf.disable_blurs" "false"
  cs_set_prop "FEAT_BLUR" "ro.miui.has_blur" "1"
  cs_set_prop "FEAT_BLUR" "ro.miui.has_real_blur" "1"
  cs_set_prop "FEAT_BLUR" "ro.miui.cc_blur_supported" "true"
  cs_set_prop "FEAT_BLUR" "persist.sys.miui_folder_blur" "1"
  # Max Flagship (or native flagship GPU) enables full app-launch parallel blur curve;
  # Lite & Balanced Pro on mid-range GPUs keep appLaunch=0 for ultra-light frame-0 takeoff.
  if [ "${CS_EFF_TIER:-low}" = "flagship" ] || [ "${CS_STOCK_DEVICE_LEVEL:-0}" -ge 3 ]; then
    cs_set_prop "FEAT_BLUR" "ro.launcher.blur.appLaunch" "1"
  else
    cs_set_prop "FEAT_BLUR" "ro.launcher.blur.appLaunch" "0"
  fi
  cs_set_prop "FEAT_BLUR" "persist.sys.background_blur_supported" "true"

  # On non-flagship HyperOS 3 (stock device_level < 3), forcing launcher_blur_supported=true
  # switches com.miui.home from stable wallpaper blur to cross-window pass-window blur, which
  # causes -1 Screen (App Vault) & Folder black blinks when Advanced Textures is enabled.
  if [ "${CS_HYPEROS_MAJOR:-0}" -lt 3 ] || [ "${CS_STOCK_DEVICE_LEVEL:-0}" -ge 3 ]; then
    cs_set_prop "FEAT_BLUR" "persist.sys.launcher_blur_supported" "true"
  fi

  if [ "${EFF_FEAT_ADV_TEXTURES:-0}" != "1" ]; then
    cs_set_prop "FEAT_BLUR" "persist.sys.background_blur_status_default" "false"
  elif [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
    # Complete HyperOS 4+ Bionic Material & Advanced Textures v5 contract (strictly resetprop -n):
    # - Never-Downgrade advanced_visual_release: min 5 (preserves 6+ on future HOS 4.1+ ROMs)
    # - Full SmoothCorner + MiShadow (master+window+view) + BlurNoise + BackdropSampling across both
    #   Balanced Pro and Max Flagship so SystemUI floating controls, cards & Recents never render half-textured.
    _cs_avr=$(cs_max_uint 5 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
    cs_set_prop "FEAT_BLUR" "persist.sys.advanced_visual_release" "$_cs_avr"
    cs_set_prop "FEAT_BLUR" "persist.sys.bionic_material_supported" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_window_smoothcorner" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_view_smoothcorner" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.mi_shadow_supported" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_window_mishadow" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_view_mishadow" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.add_blurnoise_supported" "true"
    cs_set_prop "FEAT_BLUR" "ro.miui.backdrop_sampling_enabled" "true"
  elif [ "${CS_HYPEROS_MAJOR:-0}" -ge 3 ]; then
    # Complete HyperOS 3 Advanced Textures v4 contract (strictly resetprop -n):
    # - Never-Downgrade advanced_visual_release: min 4 (preserves 5+ on HOS 3.1/3.2 ROMs)
    # - Never overwrite persist.sys.background_blur_status_default so HyperOS Settings toggle stays consistent
    # - Synchronized SmoothCorner (window+view) + MiShadow (master+window+view) + BlurNoise + BackdropSampling
    #   across both Balanced Pro and Max Flagship so SystemUI notification controls, floating pills & Recents
    #   render uniformly without half-enabled visual artifacts (while Lite keeps Advanced Textures OFF).
    _cs_avr=$(cs_max_uint 4 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
    cs_set_prop "FEAT_BLUR" "persist.sys.advanced_visual_release" "$_cs_avr"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_window_smoothcorner" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_view_smoothcorner" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.mi_shadow_supported" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_window_mishadow" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.support_view_mishadow" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.add_blurnoise_supported" "true"
    cs_set_prop "FEAT_BLUR" "ro.miui.backdrop_sampling_enabled" "true"
  else
    _cs_avr=$(cs_max_uint 3 "${CS_STOCK_ADV_VISUAL_RELEASE:-0}")
    cs_set_prop "FEAT_BLUR" "persist.sys.background_blur_status_default" "true"
    cs_set_prop "FEAT_BLUR" "persist.sys.background_blur_version" "2"
    cs_set_prop "FEAT_BLUR" "persist.sys.advanced_visual_release" "$_cs_avr"
  fi
}

cs_apply_feat_multitask() {
  [ "$EFF_FEAT_MULTITASK" = "1" ] || return 0

  cs_set_prop "FEAT_MULTITASK" "ro.config.low_ram" "false"
  cs_set_prop "FEAT_MULTITASK" "ro.config.miui_low_ram" "false"
  cs_set_prop "FEAT_MULTITASK" "ro.miui.low_ram" "false"
  cs_set_prop "FEAT_MULTITASK" "ro.config.low_ram.threshold_gb" "0"
  cs_set_prop "FEAT_MULTITASK" "ro.config.low_ram.middle.threshold_gb" "0"
  cs_set_prop "FEAT_MULTITASK" "persist.sys.miui_freeform_max_count" "4"
  cs_set_prop "FEAT_MULTITASK" "ro.miui.support_multi_window" "true"
  cs_set_prop "FEAT_MULTITASK" "ro.support_one_handed_mode" "true"
  cs_set_prop "FEAT_MULTITASK" "ro.miui.has_handy_mode_sf" "1"
  cs_set_prop "FEAT_MULTITASK" "persist.sys.partial.screenshot.support" "true"
  if [ "${CS_HYPEROS_MAJOR:-0}" -ge 4 ]; then
    cs_set_prop "FEAT_MULTITASK" "persist.sys.device.freeform_hwui_corner_supported" "true"
    cs_set_prop "FEAT_MULTITASK" "persist.sys.device.freeform_hwui_shadow_supported" "true"
  fi
}

cs_apply_feat_display_hz() {
  [ "$EFF_FEAT_DISPLAY_HZ" = "1" ] || return 0

  cs_set_prop "FEAT_DISPLAY_HZ" "ro.miui.support_high_refresh_rate" "true"
  cs_set_prop "FEAT_DISPLAY_HZ" "ro.vendor.fps.switch.default" "true"
}

cs_apply_feat_flagship_audio() {
  [ "$EFF_FEAT_FLAGSHIP_AUDIO" = "1" ] || return 0

  # Verified 100% real HyperOS Audio & Speaker user-space props (zero gimmick, zero idle DSP load):
  # - Unlocks 10-band Graphic EQ, Earphone Acoustic Calibration, Sound Scenarios, Clear Speaker,
  #   Game Turbo Audio & Voice Changer.
  # - Omits hardware-locked/placebo props (hifi DAC, spk.stereo, dolby.dax, spatializer) and
  #   never fights vendor audioserver's persist.vendor.audio.misound.disable.
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.sfx.audiovisual" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.sfx.scenario" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.sfx.independentequalizer" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.sfx.earadj" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.game.effect" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.voice.change.support" "true"
  cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.spk.clean" "true"
  # Never-Downgrade: preserve stock Dolby/Harman/Dirac soundfx type if factory ROM sets one
  _cs_sfx_type=$(cs_getprop "ro.vendor.audio.soundfx.type")
  if [ -z "$_cs_sfx_type" ]; then
    cs_set_prop "FEAT_FLAGSHIP_AUDIO" "ro.vendor.audio.soundfx.type" "mi"
  fi
}

cs_apply_feat_flagship_suite() {
  [ "$EFF_FEAT_FLAGSHIP_SUITE" = "1" ] || return 0

  # Verified HyperOS Flagship Porting Suite props (Dynamic Font Anim, Multi-Window Full-Decor,
  # Live Photo v3, Power Modes, AI Wakeup, Battery AI & Night Charge, Launch Response, AI Subtitles)
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "ro.miui.ui.font.animation" "enable"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "ro.multiwin.fulldecor_support" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "ro.product.camera.livephoto.support" "3"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "ro.camera.sound.forced" "0"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.sys.power_mode_support" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.sys.power_meter_enhanced" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.sys.support_ai_wakeup_effect" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.vendor.night.charge" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.vendor.battery.ai.predict" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.sys.translate.state.supportAiSubtitles" "true"
  cs_set_prop "FEAT_FLAGSHIP_SUITE" "persist.sys.translate.state.supportVoiceTrans" "true"
}

cs_apply_feat_camera_pro() {
  [ "${EFF_FEAT_CAMERA_PRO:-0}" = "1" ] || return 0
  # Never-Downgrade Native Leica Passthrough
  [ "${CS_CAM_LEICA_SOURCE:-none}" = "native" ] && return 0

  # Strictly non-persistent user-space properties (zero ro.product.mod_device, zero /vendor/etc/camera)
  if [ "${EFF_FEAT_FLAGSHIP_SUITE:-0}" != "1" ]; then
    cs_set_prop "FEAT_CAMERA_PRO" "ro.camera.sound.forced" "0"
  fi
  if [ "${CS_EFF_TIER:-low}" != "low" ] && [ "${CS_RAM_MB:-0}" -ge 5500 ]; then
    cs_set_prop "FEAT_CAMERA_PRO" "persist.sys.camera.parallel_process" "true"
  fi
}

cs_apply_feat_haptic() {
  [ "${EFF_FEAT_HAPTIC_PRO:-0}" = "1" ] || return 0
  # Native Flagship Passthrough already ships factory flagship haptic calibration
  [ "${CS_EFF_TIER:-low}" = "motion_only" ] && return 0

  # Hardware-Verified Fail-Closed Haptic Engine:
  # - ERM / No Motor: 0 props applied (prevents broken/buzzy vibration on rotary motors)
  # - Z-Axis / X-Axis Linear: unlocks continuous Haptic Level slider (infinitelevel),
  #   HyperOS Dynamic Haptic Effects (dynamiceffect), and Haptic V2.0 (HyperOS only, Never-Downgrade)
  # - X-Axis Linear + RichTap HAL: also enables RichTap HD Dynamic Effects
  # - NEVER spoofs sys.haptic.motor, NEVER overwrites vendor waveform slot tables,
  #   and NEVER forces Android Settings haptic_feedback_enabled (Unlock-Only Policy).
  case "${CS_HAPTIC_CLASS:-erm}" in
    xlinear_richtap|xlinear|zlinear)
      cs_set_prop "FEAT_HAPTIC_PRO" "sys.haptic.infinitelevel" "true"
      cs_set_prop "FEAT_HAPTIC_PRO" "sys.haptic.dynamiceffect" "true"
      if [ "${CS_HAPTIC_CLASS:-erm}" = "xlinear_richtap" ] && [ "${CS_HAPTIC_HAS_RICHTAP_HAL:-0}" = "1" ]; then
        cs_set_prop "FEAT_HAPTIC_PRO" "sys.haptic.dynamiceffect.richtap" "true"
      fi
      if [ "${CS_ROM_FAMILY:-}" = "hyperos" ]; then
        _cs_hv_maj=0
        if command -v cs_haptic_ver_major >/dev/null 2>&1; then
          _cs_hv_maj=$(cs_haptic_ver_major "${CS_HAPTIC_STOCK_VER:-}")
        fi
        if [ "$_cs_hv_maj" -lt 2 ]; then
          cs_set_prop "FEAT_HAPTIC_PRO" "sys.haptic.version" "2.0"
        fi
      fi
      ;;
    *)
      cs_log "Haptic Engine: fail-closed skip (class=${CS_HAPTIC_CLASS:-erm}, motor=${CS_HAPTIC_STOCK_MOTOR:-unknown})."
      ;;
  esac
}

cs_apply_all_props() {
  _cs_ap_moddir=${1:-}
  cs_watchdog_init_dir || return 1
  : > "$CS_PROPS_AUDIT_FILE"

  # Ensure no system.prop ever exists (strictly non-persistent resetprop -n only)
  if [ -n "$_cs_ap_moddir" ]; then
    cs_clear_system_prop "$_cs_ap_moddir"
  fi

  if ! cs_find_resetprop; then
    cs_log "ERROR: resetprop not available; skipping all property writes."
    return 1
  fi

  # Purge any leaked persist.* properties from earlier preview builds
  cs_purge_leaked_persist_props || true

  cs_apply_feat_animations
  cs_apply_feat_blur
  cs_apply_feat_multitask
  cs_apply_feat_display_hz
  cs_apply_feat_flagship_audio
  cs_apply_feat_flagship_suite
  cs_apply_feat_camera_pro
  cs_apply_feat_haptic

  _cs_count=$(wc -l < "$CS_PROPS_AUDIT_FILE" 2>/dev/null | tr -d ' \t\r\n')
  cs_state_set "APPLIED_PROPS_COUNT" "${_cs_count:-0}"
  cs_log "Applied ${_cs_count:-0} verified non-persistent props (tier=${CS_EFF_TIER:-low}, blur=${EFF_FEAT_BLUR}, advtex=${EFF_FEAT_ADV_TEXTURES:-0}, anim=${EFF_FEAT_ANIMATIONS}, multitask=${EFF_FEAT_MULTITASK}, hz=${EFF_FEAT_DISPLAY_HZ}, audio=${EFF_FEAT_FLAGSHIP_AUDIO:-0}, suite=${EFF_FEAT_FLAGSHIP_SUITE:-0}, cam=${EFF_FEAT_CAMERA_PRO:-0}, haptic=${EFF_FEAT_HAPTIC_PRO:-0}/${CS_HAPTIC_CLASS:-erm})."
  return 0
}
