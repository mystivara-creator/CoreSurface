#!/system/bin/sh
# CoreSurface - Dynamic Clean-Room RRO Overlay & Video Depth Staging Manager
# Pure POSIX sh. Idempotent staging with SELinux u:object_r:system_file:s0 labeling
# so PackageManager / OverlayManagerService can load RRO APKs under SELinux Enforcing.

CS_RRO_STAGED_LIST="$CS_STATE_DIR/rro_staged.list"
CS_VIDEO_DEPTH_REL="system/product/media/wallpaper/sysui_editor_wallpaper_group/enable_video_depth"

cs_rro_fix_labels() {
  _cs_rl_moddir=$1
  [ -d "$_cs_rl_moddir/system" ] || return 0
  chown -R 0:0 "$_cs_rl_moddir/system" 2>/dev/null || true
  find "$_cs_rl_moddir/system" -type d -exec chmod 0755 {} + 2>/dev/null || true
  find "$_cs_rl_moddir/system" -type f -exec chmod 0644 {} + 2>/dev/null || true
  if command -v chcon >/dev/null 2>&1; then
    chcon -R u:object_r:system_file:s0 "$_cs_rl_moddir/system" 2>/dev/null || true
  fi
}

cs_rro_clear() {
  _cs_rc_moddir=$1
  _cs_rc_dst="$_cs_rc_moddir/system/product/overlay"
  _cs_rc_vd="$_cs_rc_moddir/$CS_VIDEO_DEPTH_REL"

  if [ -d "$_cs_rc_dst" ]; then
    rm -f "$_cs_rc_dst"/CoreSurface*.apk 2>/dev/null || true
    rmdir "$_cs_rc_dst" 2>/dev/null || true
  fi

  if [ -e "$_cs_rc_vd" ]; then
    rm -f "$_cs_rc_vd" 2>/dev/null || true
    rmdir "$_cs_rc_moddir/system/product/media/wallpaper/sysui_editor_wallpaper_group" 2>/dev/null || true
    rmdir "$_cs_rc_moddir/system/product/media/wallpaper" 2>/dev/null || true
    rmdir "$_cs_rc_moddir/system/product/media" 2>/dev/null || true
  fi

  rmdir "$_cs_rc_moddir/system/product" 2>/dev/null || true
  rmdir "$_cs_rc_moddir/system" 2>/dev/null || true

  cs_watchdog_init_dir || return 0
  : > "$CS_RRO_STAGED_LIST"
  cs_state_set "RRO_STAGED_COUNT" "0"
  cs_state_set "VIDEO_DEPTH_STATUS" "disabled"
  return 0
}

cs_rro_sync_one() {
  _cs_rs_src_dir=$1
  _cs_rs_dst_dir=$2
  _cs_rs_apk=$3
  _cs_rs_pkg=$4

  [ -r "$_cs_rs_src_dir/$_cs_rs_apk" ] || return 0
  # Idempotent: only copy if missing or content differs (preserves idmap2 cache)
  if [ ! -f "$_cs_rs_dst_dir/$_cs_rs_apk" ] || ! cmp -s "$_cs_rs_src_dir/$_cs_rs_apk" "$_cs_rs_dst_dir/$_cs_rs_apk"; then
    cp "$_cs_rs_src_dir/$_cs_rs_apk" "$_cs_rs_dst_dir/$_cs_rs_apk" || return 1
  fi
  printf '%s|%s\n' "$_cs_rs_apk" "$_cs_rs_pkg" >> "$CS_RRO_STAGED_LIST"
  CS_RRO_COUNT=$((CS_RRO_COUNT + 1))
  return 0
}

cs_rro_remove_unwanted() {
  _cs_ru_dst_dir=$1
  [ -d "$_cs_ru_dst_dir" ] || return 0
  for _cs_existing in "$_cs_ru_dst_dir"/CoreSurface*.apk; do
    [ -e "$_cs_existing" ] || break
    _cs_base=$(basename "$_cs_existing")
    if ! grep -F -q "${_cs_base}|" "$CS_RRO_STAGED_LIST" 2>/dev/null; then
      rm -f "$_cs_existing" 2>/dev/null || true
    fi
  done
}

# Stage RRO APKs and Lockscreen Video Depth marker idempotently with proper SELinux labels.
cs_rro_stage() {
  _cs_rs_moddir=$1
  _cs_rs_src="$_cs_rs_moddir/overlays"
  _cs_rs_dst="$_cs_rs_moddir/system/product/overlay"

  cs_watchdog_init_dir || return 0
  : > "$CS_RRO_STAGED_LIST"
  CS_RRO_COUNT=0

  # 1. Clean-Room RRO APKs
  if [ "$EFF_FEAT_RRO_OVERLAYS" = "1" ]; then
    if [ -d "$_cs_rs_src" ] && mkdir -p "$_cs_rs_dst" 2>/dev/null; then
      if [ "$EFF_FEAT_ANIMATIONS" = "1" ] || [ "$EFF_FEAT_BLUR" = "1" ]; then
        cs_rro_sync_one "$_cs_rs_src" "$_cs_rs_dst" \
          "CoreSurfaceSystemUI.apk" "org.mystivara.coresurface.overlay.systemui" || true
      fi

      if [ "$EFF_FEAT_BLUR" != "1" ]; then
        cs_rro_sync_one "$_cs_rs_src" "$_cs_rs_dst" \
          "CoreSurfaceSystemUILiteBlur.apk" "org.mystivara.coresurface.overlay.systemui.liteblur" || true
      fi

      cs_rro_sync_one "$_cs_rs_src" "$_cs_rs_dst" \
        "CoreSurfaceThemeManager.apk" "org.mystivara.coresurface.overlay.thememanager" || true

      if [ "${CS_EFF_TIER:-low}" != "low" ]; then
        cs_rro_sync_one "$_cs_rs_src" "$_cs_rs_dst" \
          "CoreSurfaceMiWallpaper.apk" "org.mystivara.coresurface.overlay.miwallpaper" || true
      fi

      if [ "$EFF_FEAT_AOD_UNLOCK" = "1" ]; then
        cs_rro_sync_one "$_cs_rs_src" "$_cs_rs_dst" \
          "CoreSurfaceMiuiAod.apk" "org.mystivara.coresurface.overlay.miuiaod" || true
      fi

      cs_rro_remove_unwanted "$_cs_rs_dst"
      cs_state_set "RRO_STAGED_COUNT" "$CS_RRO_COUNT"
      if [ "$CS_RRO_COUNT" -gt 0 ]; then
        cs_state_set "RRO_STATUS" "staged"
        cs_log "RRO Manager: synced ${CS_RRO_COUNT} clean-room overlays (SELinux system_file)."
      else
        rmdir "$_cs_rs_dst" 2>/dev/null || true
        cs_state_set "RRO_STATUS" "skipped"
      fi
    else
      cs_state_set "RRO_STATUS" "skipped"
    fi
  else
    if [ -d "$_cs_rs_dst" ]; then
      rm -f "$_cs_rs_dst"/CoreSurface*.apk 2>/dev/null || true
      rmdir "$_cs_rs_dst" 2>/dev/null || true
    fi
    cs_state_set "RRO_STAGED_COUNT" "0"
    cs_state_set "RRO_STATUS" "disabled"
  fi

  # 2. Lockscreen Video Depth zero-byte marker
  _cs_vd_dir="$_cs_rs_moddir/system/product/media/wallpaper/sysui_editor_wallpaper_group"
  if [ "$EFF_FEAT_VIDEO_DEPTH" = "1" ]; then
    if mkdir -p "$_cs_vd_dir" 2>/dev/null; then
      [ -f "$_cs_vd_dir/enable_video_depth" ] || : > "$_cs_vd_dir/enable_video_depth"
      cs_state_set "VIDEO_DEPTH_STATUS" "staged"
    else
      cs_state_set "VIDEO_DEPTH_STATUS" "skipped"
    fi
  else
    if [ -e "$_cs_vd_dir/enable_video_depth" ]; then
      rm -f "$_cs_vd_dir/enable_video_depth" 2>/dev/null || true
      rmdir "$_cs_vd_dir" 2>/dev/null || true
      rmdir "$_cs_rs_moddir/system/product/media/wallpaper" 2>/dev/null || true
      rmdir "$_cs_rs_moddir/system/product/media" 2>/dev/null || true
    fi
    cs_state_set "VIDEO_DEPTH_STATUS" "disabled"
  fi

  # Clean up empty parent directories if nothing is staged
  rmdir "$_cs_rs_moddir/system/product" 2>/dev/null || true
  rmdir "$_cs_rs_moddir/system" 2>/dev/null || true

  # Always restore ownership, permissions, and SELinux system_file context
  cs_rro_fix_labels "$_cs_rs_moddir"
  return 0
}

_cs_rro_find_busybox() {
  for _cs_rbb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_rbb" ]; then
      printf '%s' "$_cs_rbb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

_cs_rro_is_err_output() {
  case "$1" in
    *Failure*|*Exception*|*Error*|*Binder*|*Permission*|*denied*|*"Can't find service"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Helper: run `cmd overlay ...` across Android 15/16 KernelSU Binder contexts (direct -> runcon u:r:shell:s0 -> su 2000 -> su_shell -> setuidgid)
_cs_rro_cmd_overlay() {
  _cs_rc_out=$(cmd overlay "$@" </dev/null 2>&1)
  _cs_rc_st=$?
  _cs_rro_is_err_output "$_cs_rc_out" && _cs_rc_st=1
  if [ "$_cs_rc_st" -eq 0 ] && { [ -n "$_cs_rc_out" ] || [ "$1" != "list" ]; }; then
    printf '%s' "$_cs_rc_out"
    return 0
  fi

  _cs_rro_bb=$(_cs_rro_find_busybox || true)
  if [ -n "$_cs_rro_bb" ] && command -v runcon >/dev/null 2>&1; then
    _cs_rc_out=$(runcon u:r:shell:s0 "$_cs_rro_bb" setuidgid 2000 cmd overlay "$@" </dev/null 2>&1)
    _cs_rc_st=$?
    _cs_rro_is_err_output "$_cs_rc_out" && _cs_rc_st=1
    if [ "$_cs_rc_st" -eq 0 ] && { [ -n "$_cs_rc_out" ] || [ "$1" != "list" ]; }; then
      printf '%s' "$_cs_rc_out"
      return 0
    fi
  fi

  if command -v su >/dev/null 2>&1; then
    _cs_rc_qcmd="cmd overlay"
    for _cs_rc_a in "$@"; do
      _cs_rc_qa=$(printf '%s' "$_cs_rc_a" | sed "s/'/'\\\\''/g")
      _cs_rc_qcmd="${_cs_rc_qcmd} '${_cs_rc_qa}'"
    done
    _cs_rc_out=$(su 2000 -c "$_cs_rc_qcmd" </dev/null 2>&1)
    _cs_rc_st=$?
    _cs_rro_is_err_output "$_cs_rc_out" && _cs_rc_st=1
    if [ "$_cs_rc_st" -eq 0 ] && { [ -n "$_cs_rc_out" ] || [ "$1" != "list" ]; }; then
      printf '%s' "$_cs_rc_out"
      return 0
    fi

    _cs_rc_out=$(su --context u:r:shell:s0 2000 -c "$_cs_rc_qcmd" </dev/null 2>&1)
    _cs_rc_st=$?
    _cs_rro_is_err_output "$_cs_rc_out" && _cs_rc_st=1
    if [ "$_cs_rc_st" -eq 0 ] && { [ -n "$_cs_rc_out" ] || [ "$1" != "list" ]; }; then
      printf '%s' "$_cs_rc_out"
      return 0
    fi
  fi

  if [ -n "$_cs_rro_bb" ]; then
    _cs_rc_out=$("$_cs_rro_bb" setuidgid 2000 cmd overlay "$@" </dev/null 2>&1)
    _cs_rc_st=$?
    _cs_rro_is_err_output "$_cs_rc_out" && _cs_rc_st=1
    if [ "$_cs_rc_st" -eq 0 ] && { [ -n "$_cs_rc_out" ] || [ "$1" != "list" ]; }; then
      printf '%s' "$_cs_rc_out"
      return 0
    fi
  fi
  return 1
}

# Post-boot RRO activator: enables any staged CoreSurface overlay that OverlayManagerService
# registered as disabled (`[ ] <pkg>`) and elevates mutable overlays to highest priority.
cs_rro_enable_staged() {
  CS_RRO_OV_LIST_CACHE=""
  export CS_RRO_OV_LIST_CACHE
  [ "${EFF_FEAT_RRO_OVERLAYS:-0}" = "1" ] || return 0
  [ -s "$CS_RRO_STAGED_LIST" ] || return 0
  command -v cmd >/dev/null 2>&1 || return 0

  _cs_ov_list=$(_cs_rro_cmd_overlay list --user 0 || true)
  [ -n "$_cs_ov_list" ] || return 0

  _cs_en_count=0
  while IFS='|' read -r _cs_eapk _cs_epkg || [ -n "$_cs_eapk" ]; do
    [ -n "$_cs_epkg" ] || continue
    if printf '%s\n' "$_cs_ov_list" | grep -F -q "[ ] $_cs_epkg"; then
      if _cs_rro_cmd_overlay enable --user 0 "$_cs_epkg" >/dev/null 2>&1; then
        _cs_rro_cmd_overlay set-priority --user 0 "$_cs_epkg" highest >/dev/null 2>&1 || true
        _cs_en_count=$((_cs_en_count + 1))
      fi
    fi
  done < "$CS_RRO_STAGED_LIST"

  if [ "$_cs_en_count" -gt 0 ]; then
    cs_log "RRO Manager: enabled ${_cs_en_count} registered overlay(s) via OverlayManagerService."
    # Refresh list cache post-enable so verifier.sh reads the live [x] state via the same transport
    _cs_ov_list_post=$(_cs_rro_cmd_overlay list --user 0 || true)
    if [ -n "$_cs_ov_list_post" ]; then
      CS_RRO_OV_LIST_CACHE="$_cs_ov_list_post"
      export CS_RRO_OV_LIST_CACHE
    fi
  else
    CS_RRO_OV_LIST_CACHE="$_cs_ov_list"
    export CS_RRO_OV_LIST_CACHE
  fi
  return 0
}
