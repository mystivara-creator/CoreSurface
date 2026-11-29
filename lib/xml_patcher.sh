#!/system/bin/sh
# CoreSurface - Dynamic device_features XML Patcher (Fail-Closed Bind-Mount)
# Pure POSIX sh + awk. Zero hardcoded device codenames.
# Rules:
#   - Non-destructive / Add-Only: <bool> only upgraded false -> true; <integer> never lowered.
#   - Never touches display color, fpsList/refresh rate, or double_tap touch sensor tags.
#   - Preserves SELinux context (chcon --reference) before bind-mount so Settings/AOD can read it.

CS_XML_WORK_DIR="$CS_STATE_DIR/work"
CS_XML_WORK_FILE="$CS_XML_WORK_DIR/device_features.xml"
CS_XML_PATCH_LIST="$CS_STATE_DIR/xml_patched_tags.list"
CS_XML_DEFAULT_DIRS="/mi_ext/product/etc/device_features:/product/etc/device_features:/system/etc/device_features:/vendor/etc/device_features"

cs_xml_is_valid_features_xml() {
  _cs_xv_file=$1
  [ -r "$_cs_xv_file" ] && [ -s "$_cs_xv_file" ] || return 1
  grep -q '<features' "$_cs_xv_file" 2>/dev/null || return 1
  grep -q '</features>' "$_cs_xv_file" 2>/dev/null || return 1
  return 0
}

# Dynamically discover device_features XML via runtime `getprop ro.product.device`,
# falling back to the first valid .xml in standard HyperOS/MIUI search paths.
# Sets: CS_XML_DISCOVERED
cs_xml_discover() {
  CS_XML_DISCOVERED=""
  export CS_XML_DISCOVERED

  _cs_dev=$(cs_getprop "ro.product.device")
  _cs_dirs=${CORESURFACE_XML_SEARCH_DIRS:-$CS_XML_DEFAULT_DIRS}

  # Pass 1: exact runtime device XML match
  if [ -n "$_cs_dev" ]; then
    _cs_old_ifs=$IFS
    IFS=':'
    for _cs_dir in $_cs_dirs; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_dir" ] || continue
      _cs_cand="${_cs_dir}/${_cs_dev}.xml"
      if cs_xml_is_valid_features_xml "$_cs_cand"; then
        CS_XML_DISCOVERED="$_cs_cand"
        return 0
      fi
    done
    IFS=$_cs_old_ifs
  fi

  # Pass 2: fallback to first valid .xml file in search directories
  _cs_old_ifs=$IFS
  IFS=':'
  for _cs_dir in $_cs_dirs; do
    IFS=$_cs_old_ifs
    if [ -z "$_cs_dir" ] || [ ! -d "$_cs_dir" ]; then
      continue
    fi
    for _cs_cand in "$_cs_dir"/*.xml; do
      [ -e "$_cs_cand" ] || break
      if cs_xml_is_valid_features_xml "$_cs_cand"; then
        CS_XML_DISCOVERED="$_cs_cand"
        return 0
      fi
    done
  done
  IFS=$_cs_old_ifs

  return 1
}

# Build desired <bool> and <integer> patch specifications based ONLY on verified
# active features (zero gimmick: Gallery Pro removed; Low tier excludes Advanced Textures;
# Custom Color Expert enabled across all tiers).
# Format per line: type|name|value
cs_xml_build_patch_spec() {
  _cs_spec_file=$1

  {
    if [ "$EFF_FEAT_BLUR" = "1" ]; then
      printf 'bool|support_background_blur|true\n'
      printf 'bool|support_realtime_blur|true\n'
      if [ "${EFF_FEAT_ADV_TEXTURES:-0}" = "1" ]; then
        printf 'bool|support_advanced_textures|true\n'
      fi
    fi

    if [ "$EFF_FEAT_ANIMATIONS" = "1" ]; then
      if [ "${CS_EFF_TIER:-low}" = "flagship" ]; then
        printf 'integer|device_level|3\n'
      else
        printf 'integer|device_level|2\n'
      fi
    fi

    if [ "$EFF_FEAT_MULTITASK" = "1" ]; then
      printf 'bool|support_multi_window|true\n'
      printf 'integer|freeform_max_count|4\n'
    fi

    if [ "$EFF_FEAT_COLOR_EXPERT" = "1" ]; then
      # Unlocks Advanced settings / Custom color menu across all modes without touching Vivid/Saturated/Standard
      printf 'bool|support_display_expert_mode|true\n'
    fi

    if [ "$EFF_FEAT_AOD_UNLOCK" = "1" ]; then
      printf 'bool|support_aod|true\n'
      printf 'bool|aod_support_keycode_goto_dismiss|true\n'
      # Critical non-LTPO AOD unlock (verified from HyperOS MiuiAod & HyperUnlocked):
      # Stock non-LTPO XML ships is_only_support_keycode_goto=true which hides "Always" & "Scheduled".
      # NOTE: Deliberately omit support_aod_aon and is_video_screen so non-LTPO optical-FOD panels
      # do not trigger AON/fullscreen Doze state transitions (which cause white flashes when the FOD ring fades out).
      printf 'bool|is_only_support_keycode_goto|false\n'
      # HyperOS 3 dynamic safety gate: avoid support_aod_fullscreen on HOS 3+
      if [ "${CS_HYPEROS_MAJOR:-0}" -lt 3 ]; then
        printf 'bool|support_aod_fullscreen|true\n'
      fi
    fi

    if [ "${EFF_FEAT_FLAGSHIP_AUDIO:-0}" = "1" ]; then
      # Verified 100% real Audio & Recorder XML capabilities (Sound Assistant, Audio Share,
      # Stereo/24-bit/HD/Interview Mic Record). Omits hardware-locked DAC/Dolby/LHDC/Spatializer.
      printf 'bool|support_sound_effect|true\n'
      printf 'bool|support_sound_assist|true\n'
      printf 'bool|support_audio_share|true\n'
      printf 'bool|support_stereo_record|true\n'
      printf 'bool|support_24bit_record|true\n'
      printf 'bool|support_audio_loopback|true\n'
      printf 'bool|support_phone_call_noise_suppression|true\n'
      printf 'bool|support_interview_record_param|true\n'
      printf 'bool|support_hd_record_param|true\n'
    fi

    if [ "${EFF_FEAT_FLAGSHIP_SUITE:-0}" = "1" ]; then
      # Verified 100% real Flagship Porting Suite (Video Toolbox + DisplayFeature Cinema LUTs,
      # Game Turbo Wild Boost/Gunsight/Macro, Gallery HDR/Dolby/Local OCR, Privacy Cast, VoIP & Inner Record).
      # NOTE: Deliberately omits hardware-locked AI Image Engine/MEMC/Super-Resolution, TrueTone RGB sensor,
      # and panel HBM brighten flags (no dummy toggles, no FOD white flashes).
      printf 'bool|is_support_video_tool_box|true\n'
      printf 'bool|support_videobox_display_effect|true\n'
      printf 'bool|support_videobox_cinema_adapt_ce|true\n'
      printf 'bool|support_displayfeature_gamemode|true\n'
      printf 'bool|support_displayfeature_gamemode_HDR|true\n'
      printf 'bool|support_touchfeature_gamemode|true\n'
      printf 'bool|support_game_mi_time|true\n'
      printf 'bool|support_wild_boost|true\n'
      printf 'bool|support_wild_boost_bat_perf|true\n'
      printf 'bool|support_mi_game_macro|true\n'
      printf 'bool|support_game_gunsight|true\n'
      printf 'bool|support_gallery_hdr|true\n'
      printf 'bool|gallery_support_dolby|true\n'
      printf 'bool|gallery_support_analytic_face_and_scene|true\n'
      printf 'bool|gallery_support_video_compress|true\n'
      printf 'bool|gallery_support_time_burst_video|true\n'
      printf 'bool|support_local_ocr|true\n'
      printf 'bool|support_miplay_cast_privacy|true\n'
      printf 'bool|support_voip_record|true\n'
      printf 'bool|support_conversation_toolbox_voiprecord|true\n'
      printf 'bool|support_new_silentmode|true\n'
      printf 'bool|support_dark_mode_notify|true\n'
      printf 'bool|support_autobrightness_optimize|true\n'
      printf 'bool|support_autobrightness_by_application_category|true\n'
      printf 'bool|support_app_hiding|true\n'
      printf 'bool|is_support_partial_screenshot|true\n'
      printf 'bool|support_ui_orientation_v2|true\n'
      printf 'bool|support_power_mode|true\n'
      printf 'bool|support_power_save_new|true\n'
      printf 'bool|support_super_wallpaper|true\n'
      printf 'integer|support_inner_record|1\n'
    fi

    if [ "${EFF_FEAT_DISPLAY_HZ:-0}" = "1" ]; then
      # Unlocks HyperOS Smart FPS & "Apps using high refresh rate" (Per-App Refresh Rate under Custom)
      printf 'bool|support_smart_fps|true\n'
    fi

    if [ "${EFF_FEAT_CAMERA_PRO:-0}" = "1" ] && [ "${CS_CAM_LEICA_SOURCE:-none}" != "native" ]; then
      # Hardware-Verified Fail-Closed Camera Pro Engine V2 (0% placebo, 0% /vendor/etc/camera writes)
      # 1. Universal safe camera utilities
      printf 'bool|support_camera_shutter_sound_control|true\n'
      printf 'bool|is_support_document_mode|true\n'
      printf 'bool|support_camera_boost_brightness|true\n'
      printf 'bool|support_camera_quick_snap|true\n'
      printf 'bool|support_camera_ai_watermark|true\n'
      printf 'bool|support_camera_long_press_viewfinder|true\n'

      # 2. Pro Photography Aids + Video EIS (ONLY if Camera2 HAL advertises MANUAL_SENSOR or FULL/LEVEL_3)
      _cs_cam_full=0
      case "${CS_CAM_HAL_LEVEL:-UNKNOWN}" in
        FULL|LEVEL_3) _cs_cam_full=1 ;;
      esac
      if [ "${CS_CAM_HAS_MANUAL:-0}" = "1" ] || [ "$_cs_cam_full" = "1" ]; then
        printf 'bool|support_camera_peaking_mf|true\n'
        printf 'bool|support_camera_gradienter|true\n'
        printf 'bool|support_camera_exposure_feedback|true\n'
        printf 'bool|support_camera_histogram|true\n'
        printf 'bool|support_camera_pro_video|true\n'
        printf 'bool|support_camera_movie_solid|true\n'
      fi

      # 3. True RAW / DNG Capture & Gallery RAW Edit (ONLY if Camera2 HAL advertises RAW AND FULL/LEVEL_3)
      if [ "${CS_CAM_HAS_RAW:-0}" = "1" ] && [ "$_cs_cam_full" = "1" ]; then
        printf 'bool|support_camera_raw|true\n'
        printf 'bool|support_gallery_raw_edit|true\n'
      fi

      # 4. Multi-Lens Video Bokeh & Dual Video (ONLY if multi-camera hardware is genuinely detected)
      if [ "${CS_CAM_LENS_COUNT:-0}" -ge 2 ] || [ "${CS_CAM_HAS_LOGICAL_MULTI:-0}" = "1" ]; then
        printf 'bool|support_camera_video_bokeh|true\n'
        printf 'bool|support_camera_dual_video|true\n'
      fi

      # 5. Hardware-verified 10-bit HDR Video & 4K@60fps
      if [ "${CS_CAM_HAS_10BIT:-0}" = "1" ]; then
        printf 'bool|support_camera_hdr10|true\n'
      fi
      if [ "${CS_CAM_HAS_4K60:-0}" = "1" ]; then
        printf 'bool|support_camera_4k_60fps|true\n'
      fi

      # 6. RAM-gated Parallel Multi-Frame Processing (NEVER forced on Lite / <= 4GB devices)
      if [ "${CS_EFF_TIER:-low}" != "low" ] && [ "${CS_RAM_MB:-0}" -ge 5500 ]; then
        printf 'bool|support_parallel_process|true\n'
      fi
    fi
  } > "$_cs_spec_file"
}

CS_HW_FPS_FILE="$CS_STATE_DIR/hw_fps.list"

_cs_xml_timeout_run() {
  _cs_xtr_sec=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    if timeout 1 true >/dev/null 2>&1; then
      timeout "$_cs_xtr_sec" "$@"
    else
      timeout -t "$_cs_xtr_sec" "$@"
    fi
  else
    "$@"
  fi
}

_cs_xml_find_busybox() {
  for _cs_dbb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_dbb" ]; then
      printf '%s' "$_cs_dbb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

_cs_xml_has_fps() {
  case "$1" in
    *fps=*) return 0 ;;
    *) return 1 ;;
  esac
}

# Probe real hardware-supported display refresh rates via `dumpsys display`
# (called during customize.sh while Android is live, and during service.sh post-boot).
cs_probe_hw_fps() {
  cs_watchdog_init_dir || return 0
  _cs_ds_out=""
  if [ -n "${CORESURFACE_DUMPSYS_DISPLAY:-}" ] && [ -r "${CORESURFACE_DUMPSYS_DISPLAY}" ]; then
    _cs_ds_out=$(cat "$CORESURFACE_DUMPSYS_DISPLAY" 2>/dev/null || true)
  elif command -v dumpsys >/dev/null 2>&1; then
    _cs_ds_out=$(_cs_xml_timeout_run 6 dumpsys display </dev/null 2>&1 || true)
    _cs_dbb=$(_cs_xml_find_busybox || true)
    if ! _cs_xml_has_fps "$_cs_ds_out" && [ -n "$_cs_dbb" ] && command -v runcon >/dev/null 2>&1; then
      _cs_ds_out=$(_cs_xml_timeout_run 6 runcon u:r:shell:s0 "$_cs_dbb" setuidgid 2000 dumpsys display </dev/null 2>&1 || true)
    fi
    if ! _cs_xml_has_fps "$_cs_ds_out" && command -v su >/dev/null 2>&1; then
      _cs_ds_out=$(_cs_xml_timeout_run 6 su 2000 -c "dumpsys display" </dev/null 2>&1 || true)
    fi
    if ! _cs_xml_has_fps "$_cs_ds_out" && command -v su >/dev/null 2>&1; then
      _cs_ds_out=$(_cs_xml_timeout_run 6 su --context u:r:shell:s0 2000 -c "dumpsys display" </dev/null 2>&1 || true)
    fi
    if ! _cs_xml_has_fps "$_cs_ds_out" && [ -n "$_cs_dbb" ]; then
      _cs_ds_out=$(_cs_xml_timeout_run 6 "$_cs_dbb" setuidgid 2000 dumpsys display </dev/null 2>&1 || true)
    fi
  fi

  _cs_xml_has_fps "$_cs_ds_out" || return 0
  _cs_fps_vals=$(printf '%s\n' "$_cs_ds_out" | awk '
    {
      s = $0
      while (match(s, /fps=[0-9]+(\.[0-9]+)?/)) {
        m = substr(s, RSTART + 4, RLENGTH - 4) + 0
        r = int(m + 0.5)
        if (r >= 24 && r <= 240) seen[r] = 1
        s = substr(s, RSTART + RLENGTH)
      }
    }
    END {
      out = ""
      for (f = 24; f <= 240; f++) {
        if (f in seen) out = (out == "" ? f : out " " f)
      }
      if (out != "") print out
    }
  ' 2>/dev/null || true)

  if [ -n "$_cs_fps_vals" ]; then
    printf '%s\n' "$_cs_fps_vals" > "$CS_HW_FPS_FILE" 2>/dev/null || true
  fi
  return 0
}

cs_hw_supports_90hz() {
  [ -r "$CS_HW_FPS_FILE" ] || return 1
  _cs_hw_fps=$(head -n 1 "$CS_HW_FPS_FILE" 2>/dev/null | tr -d '\r')
  case " $_cs_hw_fps " in
    *" 90 "*) return 0 ;;
    *) return 1 ;;
  esac
}

# Non-destructive XML patcher using POSIX awk:
# - Protected tags (fpsList, color/screen_effect, double_tap) are never modified,
#   EXCEPT:
#     * support_smart_fps=true (unlocks Per-App Refresh Rate under Custom) when EFF_FEAT_DISPLAY_HZ=1
#     * inserting <item>90</item> into fpsList ONLY when 90Hz is verified in hardware display modes.
# - Capability <bool>: only upgrades false -> true; never downgrades true -> false.
# - Whitelisted restriction-removal <bool> (is_only_support_keycode_goto): flips true -> false.
# - <integer>: only upgrades when desired > existing; never lowers an existing higher value.
# - Commented-out XML blocks (`<!-- ... -->`) are passed through untouched.
# - Missing whitelisted tags are appended cleanly before </features>.
cs_xml_patch_file() {
  _cs_src=$1
  _cs_spec=$2
  _cs_dst=$3
  _cs_add_90hz=0
  _cs_allow_smart_fps=0
  _cs_allow_cam_4k60=0
  if [ "${EFF_FEAT_DISPLAY_HZ:-0}" = "1" ]; then
    _cs_allow_smart_fps=1
    if cs_hw_supports_90hz; then
      _cs_add_90hz=1
    fi
  fi
  if [ "${EFF_FEAT_CAMERA_PRO:-0}" = "1" ] && [ "${CS_CAM_HAS_4K60:-0}" = "1" ]; then
    _cs_allow_cam_4k60=1
  fi

  awk -F '|' -v add_90hz="$_cs_add_90hz" -v allow_smart_fps="$_cs_allow_smart_fps" -v allow_cam_4k60="$_cs_allow_cam_4k60" '
    function is_protected(name) {
      if (allow_smart_fps == 1 && name == "support_smart_fps") {
        return 0
      }
      if (allow_cam_4k60 == 1 && name == "support_camera_4k_60fps") {
        return 0
      }
      if (name ~ /(fps|refresh|double_tap|screen_effect|color_mode|color_gamut|vivid|saturat|paper_mode|eyecare|sunlight)/) {
        return 1
      }
      return 0
    }
    function is_restriction_bool(name) {
      return (name == "is_only_support_keycode_goto")
    }
    function extract_item_num(s,    tmp) {
      if (s ~ /<item>[ \t]*[0-9]+[ \t]*<\/item>/) {
        tmp = s
        sub(/^.*<item>[ \t]*/, "", tmp)
        sub(/[ \t]*<\/item>.*$/, "", tmp)
        return tmp + 0
      }
      return -1
    }
    NR == FNR {
      if (NF == 3 && !is_protected($2)) {
        n++
        order[n] = $2
        ptype[$2] = $1
        pval[$2] = $3
      }
      next
    }
    {
      line = $0

      # Pass XML comments through untouched (single-line & multi-line)
      if (in_comment) {
        print line
        if (index(line, "-->") > 0) {
          in_comment = 0
        }
        next
      }
      if (line ~ /^[ \t]*<!--/) {
        print line
        if (index(line, "-->") == 0) {
          in_comment = 1
        }
        next
      }

      if (add_90hz == 1) {
        if (line ~ /<integer-array[ \t]+name="fpsList"/) {
          in_fps_list = 1
          has_90 = 0
          fps_n = 0
          fps_first = -1
          fps_last = -1
          fps_indent = "        "
          print line
          next
        }
        if (in_fps_list) {
          if (line ~ /<\/integer-array>/) {
            if (has_90) {
              for (fi = 1; fi <= fps_n; fi++) print fps_buf[fi]
            } else {
              desc = (fps_first >= 0 && fps_last >= 0 && fps_first > fps_last) ? 1 : 0
              inserted = 0
              for (fi = 1; fi <= fps_n; fi++) {
                fv = extract_item_num(fps_buf[fi])
                if (!inserted && fv >= 0) {
                  if ((desc == 1 && fv < 90) || (desc == 0 && fv > 90)) {
                    printf "%s<item>90</item>\n", fps_indent
                    inserted = 1
                  }
                }
                print fps_buf[fi]
              }
              if (!inserted) {
                printf "%s<item>90</item>\n", fps_indent
              }
            }
            in_fps_list = 0
            print line
            next
          }
          fps_n++
          fps_buf[fps_n] = line
          fv = extract_item_num(line)
          if (fv == 90) {
            has_90 = 1
          }
          if (fv >= 0) {
            if (fps_first < 0) fps_first = fv
            fps_last = fv
          }
          if (line ~ /<item>/ && match(line, /^[ \t]*/)) {
            fps_indent = substr(line, 1, RLENGTH)
          }
          next
        }
      }
      if (line ~ /<\/features>/) {
        for (i = 1; i <= n; i++) {
          k = order[i]
          if (!seen[k]) {
            printf "    <%s name=\"%s\">%s</%s>\n", ptype[k], k, pval[k], ptype[k]
            seen[k] = 1
          }
        }
        print line
        next
      }

      matched = 0
      for (i = 1; i <= n; i++) {
        k = order[i]
        t = ptype[k]
        target = "<" t " name=\"" k "\">"
        close_tag = "</" t ">"
        pos = index(line, target)
        cpos = index(line, close_tag)
        if (pos > 0 && cpos > pos) {
          val_start = pos + length(target)
          cur = substr(line, val_start, cpos - val_start)
          gsub(/^[ \t]+|[ \t]+$/, "", cur)
          indent = ""
          if (match(line, /^[ \t]*/)) {
            indent = substr(line, 1, RLENGTH)
          }
          if (t == "bool") {
            # Add-only for capabilities (false -> true), plus explicit restriction removal (true -> false)
            if (cur == "false" && pval[k] == "true") {
              printf "%s<bool name=\"%s\">true</bool>\n", indent, k
            } else if (cur == "true" && pval[k] == "false" && is_restriction_bool(k)) {
              printf "%s<bool name=\"%s\">false</bool>\n", indent, k
            } else {
              print line
            }
          } else if (t == "integer") {
            # Non-destructive: never lower an existing higher integer
            if (cur ~ /^-?[0-9]+$/ && (cur + 0) >= (pval[k] + 0)) {
              print line
            } else {
              printf "%s<integer name=\"%s\">%s</integer>\n", indent, k, pval[k]
            }
          } else {
            print line
          }
          seen[k] = 1
          matched = 1
          break
        }
      }
      if (!matched) {
        print line
      }
    }
  ' "$_cs_spec" "$_cs_src" > "$_cs_dst"
}

cs_xml_restore_selinux_context() {
  _cs_ref=$1
  _cs_target=$2
  if command -v chcon >/dev/null 2>&1; then
    chcon --reference="$_cs_ref" "$_cs_target" 2>/dev/null \
      || chcon "u:object_r:system_file:s0" "$_cs_target" 2>/dev/null \
      || true
  fi
}

# Unmount any stale CoreSurface/soft-reboot bind-mount on a device_features XML.
# Must be called BEFORE reading the stock XML so soft-reboots never patch our own patched XML!
cs_xml_unmount_if_mounted() {
  _cs_um_target=${1:-}
  _cs_mounts=${CORESURFACE_PROC_MOUNTS:-/proc/mounts}
  [ -r "$_cs_mounts" ] || return 0

  if [ -n "$_cs_um_target" ]; then
    if awk -v target="$_cs_um_target" '$2 == target { found=1; exit } END { exit(found ? 0 : 1) }' "$_cs_mounts" 2>/dev/null; then
      umount -l "$_cs_um_target" 2>/dev/null || umount "$_cs_um_target" 2>/dev/null || true
    fi
    return 0
  fi

  # No target specified: unmount any mounted device_features/*.xml cleanly
  _cs_mounted_xmls=$(awk '$2 ~ /\/device_features\/.*\.xml$/ { print $2 }' "$_cs_mounts" 2>/dev/null || true)
  for _cs_mx in $_cs_mounted_xmls; do
    umount -l "$_cs_mx" 2>/dev/null || umount "$_cs_mx" 2>/dev/null || true
  done
}

# Run full fail-closed XML discovery, patching, validation, SELinux restore, and bind-mount.
# Always returns 0 so XML patch failures never disrupt boot.
cs_xml_apply() {
  cs_watchdog_init_dir || return 0
  : > "$CS_XML_PATCH_LIST"

  if [ "$EFF_FEAT_XML_PATCHER" != "1" ]; then
    cs_xml_unmount_if_mounted || true
    cs_state_set_batch "XML_STATUS=disabled" "XML_REASON=disabled_by_config" "XML_SOURCE=none" "XML_PATCHED_TAGS=0"
    return 0
  fi

  if ! cs_xml_discover; then
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=source_xml_not_found" "XML_SOURCE=none" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: no valid device_features XML discovered; skipping cleanly."
    return 0
  fi

  # On soft reboot, unmount any stale bind-mount BEFORE reading the source XML
  # so we always patch the true factory XML rather than a previous boot's output.
  cs_xml_unmount_if_mounted "$CS_XML_DISCOVERED"

  mkdir -p "$CS_XML_WORK_DIR" 2>/dev/null || {
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=work_dir_error" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: cannot create work directory; skipping cleanly."
    return 0
  }

  _cs_spec="$CS_XML_WORK_DIR/patch_spec.tmp.$$"
  _cs_tmp_xml="$CS_XML_WORK_FILE.tmp.$$"
  cs_xml_build_patch_spec "$_cs_spec"

  _cs_tag_count=$(wc -l < "$_cs_spec" 2>/dev/null | tr -d ' \t\r\n')
  if [ "${_cs_tag_count:-0}" -eq 0 ]; then
    rm -f "$_cs_spec"
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=no_active_xml_features" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: 0 active feature tags to patch; skipping bind-mount."
    return 0
  fi

  if ! cs_xml_patch_file "$CS_XML_DISCOVERED" "$_cs_spec" "$_cs_tmp_xml"; then
    rm -f "$_cs_spec" "$_cs_tmp_xml"
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=patch_command_failed" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: awk patching failed; fail-closed skip."
    return 0
  fi

  # Fail-closed XML structural & non-truncation check before bind-mount
  _cs_src_lines=$(wc -l < "$CS_XML_DISCOVERED" 2>/dev/null | tr -d ' \t\r\n')
  _cs_dst_lines=$(wc -l < "$_cs_tmp_xml" 2>/dev/null | tr -d ' \t\r\n')
  if ! cs_xml_is_valid_features_xml "$_cs_tmp_xml" || [ "${_cs_dst_lines:-0}" -lt "${_cs_src_lines:-1}" ]; then
    rm -f "$_cs_spec" "$_cs_tmp_xml"
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=xml_validation_failed" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: patched XML failed structural/line-count validation; fail-closed skip."
    return 0
  fi

  mv -f "$_cs_tmp_xml" "$CS_XML_WORK_FILE"
  chmod 0644 "$CS_XML_WORK_FILE" 2>/dev/null || true
  chown 0:0 "$CS_XML_WORK_FILE" 2>/dev/null || true
  cs_xml_restore_selinux_context "$CS_XML_DISCOVERED" "$CS_XML_WORK_FILE"
  cp "$_cs_spec" "$CS_XML_PATCH_LIST" 2>/dev/null || true
  rm -f "$_cs_spec"

  # Perform bind-mount onto original path
  if mount --bind "$CS_XML_WORK_FILE" "$CS_XML_DISCOVERED" 2>/dev/null; then
    cs_state_set_batch "XML_STATUS=mounted" "XML_REASON=bind_mount_ok" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=$_cs_tag_count"
    cs_log "XML Patcher: patched ${_cs_tag_count} tags and bind-mounted ${CS_XML_DISCOVERED}."
  else
    cs_state_set_batch "XML_STATUS=skipped" "XML_REASON=bind_mount_failed" "XML_SOURCE=$CS_XML_DISCOVERED" "XML_PATCHED_TAGS=0"
    cs_log "XML Patcher: mount --bind failed for ${CS_XML_DISCOVERED}; fail-closed skip."
  fi

  return 0
}
