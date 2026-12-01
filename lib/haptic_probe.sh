#!/system/bin/sh
# CoreSurface - Hardware-Verified Flagship Haptic Engine Prober (0 KB Background Daemon)
# Pure POSIX sh + awk. Zero hardcoded device codenames. Zero placebo props.
# Policy:
#   - Hardware-Verified Fail-Closed: probes sys.haptic.motor, dumpsys vibrator_manager
#     (amplitude control, primitives, resonant f0/Q), LRA sysfs, and vendor RichTap HAL.
#   - Never spoofs ERM rotor or Z-axis motors as X-axis linear hardware.
#   - Never overwrites motor-specific vendor waveform slot tables (sys.haptic.tap.*, etc.).
#   - Never downgrades stock sys.haptic.version.
#   - Unlock-Only Policy: NEVER forces Android Settings haptic_feedback_enabled or intensity.

CS_HAPTIC_CAPS_FILE="$CS_STATE_DIR/haptic_caps.prop"

_cs_hap_timeout_run() {
  _cs_htr_sec=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    if timeout 1 true >/dev/null 2>&1; then
      timeout "$_cs_htr_sec" "$@"
    else
      timeout -t "$_cs_htr_sec" "$@"
    fi
  else
    "$@"
  fi
}

_cs_hap_find_busybox() {
  for _cs_hbb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_hbb" ]; then
      printf '%s' "$_cs_hbb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

_cs_hap_dumpsys_ok() {
  [ -s "$1" ] || return 1
  _cs_hdo_h=$(head -n 2 "$1" 2>/dev/null || true)
  case "$_cs_hdo_h" in
    *"Permission Denial"*|*"Can't find service"*|*SecurityException*|*"Error dumping"*|*"Failed to"*|*Binder*)
      return 1
      ;;
  esac
  return 0
}

# Safe dumpsys vibrator_manager wrapper (Android 12-16, KernelSU Binder-safe)
_cs_hap_dumpsys_vibrator() {
  command -v dumpsys >/dev/null 2>&1 || return 1

  _cs_hd_tmp="${CS_STATE_DIR:-/tmp}/.hap_ds.$$"
  rm -f "$_cs_hd_tmp" 2>/dev/null || true

  _cs_hap_timeout_run 5 dumpsys vibrator_manager </dev/null > "$_cs_hd_tmp" 2>&1 || true

  _cs_hd_bb=$(_cs_hap_find_busybox || true)
  if ! _cs_hap_dumpsys_ok "$_cs_hd_tmp" && [ -n "$_cs_hd_bb" ] && command -v runcon >/dev/null 2>&1; then
    _cs_hap_timeout_run 5 runcon u:r:shell:s0 "$_cs_hd_bb" setuidgid 2000 dumpsys vibrator_manager </dev/null > "$_cs_hd_tmp" 2>&1 || true
  fi
  if ! _cs_hap_dumpsys_ok "$_cs_hd_tmp" && command -v su >/dev/null 2>&1; then
    _cs_hap_timeout_run 5 su 2000 -c "dumpsys vibrator_manager" </dev/null > "$_cs_hd_tmp" 2>&1 || true
  fi
  if ! _cs_hap_dumpsys_ok "$_cs_hd_tmp" && command -v su >/dev/null 2>&1; then
    _cs_hap_timeout_run 5 su --context u:r:shell:s0 2000 -c "dumpsys vibrator_manager" </dev/null > "$_cs_hd_tmp" 2>&1 || true
  fi
  if ! _cs_hap_dumpsys_ok "$_cs_hd_tmp" && [ -n "$_cs_hd_bb" ]; then
    _cs_hap_timeout_run 5 "$_cs_hd_bb" setuidgid 2000 dumpsys vibrator_manager </dev/null > "$_cs_hd_tmp" 2>&1 || true
  fi

  if _cs_hap_dumpsys_ok "$_cs_hd_tmp"; then
    cat "$_cs_hd_tmp"
    rm -f "$_cs_hd_tmp" 2>/dev/null || true
    return 0
  fi
  rm -f "$_cs_hd_tmp" 2>/dev/null || true
  return 1
}

# Read-only check for vendor RichTap / Xiaomi VibratorFeature HAL presence
cs_haptic_probe_richtap_hal() {
  _cs_hr_vdir=${CORESURFACE_VENDOR_DIR:-/vendor}
  _cs_hr_odir=${CORESURFACE_ODM_DIR:-/odm}

  _cs_hr_stock=$(cs_getprop "sys.haptic.dynamiceffect.richtap")
  if [ "$_cs_hr_stock" = "true" ] || [ "$_cs_hr_stock" = "1" ]; then
    printf '1\n'
    return 0
  fi

  for _cs_hr_p in \
    "$_cs_hr_vdir/lib64/librichtap"* \
    "$_cs_hr_vdir/lib/librichtap"* \
    "$_cs_hr_vdir/etc/richtap"* \
    "$_cs_hr_vdir/etc/Hapticsconfig.xml" \
    "$_cs_hr_vdir/bin/hw/vendor.xiaomi.hardware.vibratorfeature.service" \
    "$_cs_hr_odir/lib64/librichtap"* \
    "$_cs_hr_odir/etc/richtap"*
  do
    if [ -e "$_cs_hr_p" ]; then
      printf '1\n'
      return 0
    fi
  done

  printf '0\n'
}

# Read-only check for physical LRA driver IC / resonant f0 sysfs nodes
cs_haptic_probe_lra_sysfs() {
  _cs_hl_sys=${CORESURFACE_HAPTIC_SYSFS:-/sys/class/leds/vibrator}
  for _cs_hl_p in \
    "$_cs_hl_sys/f0" \
    "$_cs_hl_sys/f0_value" \
    "$_cs_hl_sys/lra_resistance" \
    "$_cs_hl_sys/rtp" \
    "$_cs_hl_sys/aw_haptic" \
    "/sys/bus/i2c/drivers/aw869"* \
    "/sys/bus/i2c/drivers/aw862"* \
    "/sys/bus/i2c/drivers/cs40l"*
  do
    if [ -e "$_cs_hl_p" ]; then
      printf '1\n'
      return 0
    fi
  done
  printf '0\n'
}

# Compare major version integer of a haptic version string (e.g. "2.0" -> 2, "1.5" -> 1, "" -> 0)
cs_haptic_ver_major() {
  _cs_hvm=$(printf '%s' "${1:-}" | awk -F '.' '{ gsub(/[^0-9]/, "", $1); print ($1 == "" ? 0 : $1 + 0); exit }')
  printf '%s' "${_cs_hvm:-0}"
}

# Classify motor hardware strictly fail-closed from probed telemetry
# Sets: CS_HAPTIC_CLASS (none | erm | zlinear | xlinear | xlinear_richtap)
cs_haptic_classify() {
  CS_HAPTIC_CLASS="erm"
  export CS_HAPTIC_CLASS

  _cs_hc_dis=$(printf '%s' "${CS_HAPTIC_MOTOR_DISABLED:-}" | tr '[:upper:]' '[:lower:]')
  if [ "$_cs_hc_dis" = "true" ] || [ "$_cs_hc_dis" = "1" ]; then
    CS_HAPTIC_CLASS="none"
    return 0
  fi

  _cs_hc_mot=$(printf '%s' "${CS_HAPTIC_STOCK_MOTOR:-}" | tr '[:upper:]' '[:lower:]')
  case "$_cs_hc_mot" in
    erm|rotor|none|unsupport*)
      CS_HAPTIC_CLASS="erm"
      return 0
      ;;
    zlinear|z_linear|z-linear|zaxis)
      CS_HAPTIC_CLASS="zlinear"
      return 0
      ;;
    linear|xlinear|x_linear|x-linear|xaxis|aac_richtap)
      if [ "${CS_HAPTIC_HAS_RICHTAP_HAL:-0}" = "1" ]; then
        CS_HAPTIC_CLASS="xlinear_richtap"
      else
        CS_HAPTIC_CLASS="xlinear"
      fi
      return 0
      ;;
  esac

  # Fallback when sys.haptic.motor is blank: require real HAL/LRA proof (Fail-Closed!)
  if [ "${CS_HAPTIC_HAS_AMPLITUDE:-0}" = "1" ] && [ "${CS_HAPTIC_HAS_PRIMITIVES:-0}" = "1" ]; then
    if [ "${CS_HAPTIC_HAS_RICHTAP_HAL:-0}" = "1" ]; then
      CS_HAPTIC_CLASS="xlinear_richtap"
    else
      CS_HAPTIC_CLASS="xlinear"
    fi
  elif [ "${CS_HAPTIC_HAS_AMPLITUDE:-0}" = "1" ] || [ "${CS_HAPTIC_HAS_LRA:-0}" = "1" ]; then
    CS_HAPTIC_CLASS="zlinear"
  else
    CS_HAPTIC_CLASS="erm"
  fi
  return 0
}

cs_haptic_class_label() {
  case "${CS_HAPTIC_CLASS:-erm}" in
    xlinear_richtap) printf 'X-Axis Linear + RichTap' ;;
    xlinear)         printf 'X-Axis Linear' ;;
    zlinear)         printf 'Z-Axis Linear' ;;
    none)            printf 'No Motor' ;;
    *)               printf 'ERM Rotor (Hardware Limited)' ;;
  esac
}

cs_haptic_init_defaults() {
  CS_HAPTIC_PROBED="0"
  CS_HAPTIC_STOCK_MOTOR=""
  CS_HAPTIC_STOCK_VER=""
  CS_HAPTIC_MOTOR_DISABLED="false"
  CS_HAPTIC_HAS_AMPLITUDE="0"
  CS_HAPTIC_HAS_PRIMITIVES="0"
  CS_HAPTIC_HAS_LRA="0"
  CS_HAPTIC_HAS_RICHTAP_HAL="0"
  CS_HAPTIC_CLASS="erm"
  export CS_HAPTIC_PROBED CS_HAPTIC_STOCK_MOTOR CS_HAPTIC_STOCK_VER \
    CS_HAPTIC_MOTOR_DISABLED CS_HAPTIC_HAS_AMPLITUDE CS_HAPTIC_HAS_PRIMITIVES \
    CS_HAPTIC_HAS_LRA CS_HAPTIC_HAS_RICHTAP_HAL CS_HAPTIC_CLASS
}

# Early-boot read-only probe (no dumpsys needed; safe in post-fs-data)
cs_haptic_probe_early() {
  cs_haptic_init_defaults
  CS_HAPTIC_STOCK_MOTOR=$(cs_getprop "sys.haptic.motor")
  CS_HAPTIC_STOCK_VER=$(cs_getprop "sys.haptic.version")
  CS_HAPTIC_MOTOR_DISABLED=$(cs_getprop "ro.odm.mm.vibrator.motor_not_support")
  CS_HAPTIC_HAS_LRA=$(cs_haptic_probe_lra_sysfs)
  CS_HAPTIC_HAS_RICHTAP_HAL=$(cs_haptic_probe_richtap_hal)
  cs_haptic_classify
  return 0
}

# Load cached haptic capabilities if fingerprint matches; otherwise run fast early probe.
cs_haptic_load_caps() {
  cs_haptic_init_defaults
  _cs_hl_fp=$(cs_getprop "ro.build.fingerprint")
  _cs_hl_cached_fp=""

  if [ -r "$CS_HAPTIC_CAPS_FILE" ]; then
    while IFS='=' read -r _cs_hk _cs_hv || [ -n "$_cs_hk" ]; do
      case "$_cs_hk" in
        HAPTIC_FINGERPRINT)    _cs_hl_cached_fp="$_cs_hv" ;;
        HAPTIC_PROBED)         CS_HAPTIC_PROBED="$_cs_hv" ;;
        HAPTIC_STOCK_MOTOR)    CS_HAPTIC_STOCK_MOTOR="$_cs_hv" ;;
        HAPTIC_STOCK_VER)      CS_HAPTIC_STOCK_VER="$_cs_hv" ;;
        HAPTIC_MOTOR_DISABLED) CS_HAPTIC_MOTOR_DISABLED="$_cs_hv" ;;
        HAPTIC_HAS_AMPLITUDE)  CS_HAPTIC_HAS_AMPLITUDE="$_cs_hv" ;;
        HAPTIC_HAS_PRIMITIVES) CS_HAPTIC_HAS_PRIMITIVES="$_cs_hv" ;;
        HAPTIC_HAS_LRA)        CS_HAPTIC_HAS_LRA="$_cs_hv" ;;
        HAPTIC_HAS_RICHTAP)    CS_HAPTIC_HAS_RICHTAP_HAL="$_cs_hv" ;;
        HAPTIC_CLASS)          CS_HAPTIC_CLASS="$_cs_hv" ;;
      esac
    done < "$CS_HAPTIC_CAPS_FILE"

    if [ -n "$_cs_hl_fp" ] && [ "$_cs_hl_cached_fp" = "$_cs_hl_fp" ] && [ "$CS_HAPTIC_PROBED" = "1" ]; then
      cs_haptic_classify
      return 0
    fi
  fi

  cs_haptic_probe_early
  return 0
}

# Post-boot full hardware probe using dumpsys vibrator_manager (cached per ROM fingerprint)
# Usage: cs_haptic_probe_hardware [force_rescan_0_or_1]
cs_haptic_probe_hardware() {
  _cs_hp_force=${1:-0}
  CS_HAPTIC_NEWLY_PROBED="0"
  export CS_HAPTIC_NEWLY_PROBED

  _cs_hp_fp=$(cs_getprop "ro.build.fingerprint")
  if [ "$_cs_hp_force" != "1" ] && [ -r "$CS_HAPTIC_CAPS_FILE" ]; then
    _cs_hp_cfp=$(awk -F '=' '$1 == "HAPTIC_FINGERPRINT" { sub(/^[^=]*=/, ""); print; exit }' "$CS_HAPTIC_CAPS_FILE" 2>/dev/null || true)
    _cs_hp_cp=$(awk -F '=' '$1 == "HAPTIC_PROBED" { sub(/^[^=]*=/, ""); print; exit }' "$CS_HAPTIC_CAPS_FILE" 2>/dev/null || true)
    if [ -n "$_cs_hp_fp" ] && [ "$_cs_hp_cfp" = "$_cs_hp_fp" ] && [ "$_cs_hp_cp" = "1" ]; then
      cs_haptic_load_caps
      return 0
    fi
  fi

  cs_haptic_probe_early

  _cs_hp_dump=$(_cs_hap_dumpsys_vibrator || true)
  if [ -n "$_cs_hp_dump" ]; then
    _cs_hp_parsed=$(printf '%s\n' "$_cs_hp_dump" | awk '
      BEGIN { amp=0; prim=0; lra=0; has_vib=0 }
      /VibratorInfo|mVibrators|Vibrator id=|capabilities=|Capabilities:/ { has_vib=1 }
      /ON_AMPLITUDE_CONTROL|hasAmplitudeControl=true|hasAmplitudeControl: true/ { amp=1 }
      /ON_COMPOSITIONS/ { prim=1 }
      /([Ss]upported[[:space:]]*[Pp]rimitives|supportedPrimitives)/ {
        if ($0 ~ /(CLICK|TICK|THUD|QUICK_RISE|LOW_TICK)/ && $0 !~ /\[\]/) prim=1
      }
      /resonantFrequency=[0-9]|Resonant frequency:[[:space:]]*[0-9]|qFactor=[0-9]|Q factor:[[:space:]]*[0-9]/ {
        if ($0 !~ /NaN/) lra=1
      }
      END {
        printf "has_vib=%d\namp=%d\nprim=%d\nlra=%d\n", has_vib, amp, prim, lra
      }
    ')
    _cs_hp_amp=$(printf '%s\n' "$_cs_hp_parsed" | awk -F '=' '$1 == "amp" { print $2; exit }')
    _cs_hp_prim=$(printf '%s\n' "$_cs_hp_parsed" | awk -F '=' '$1 == "prim" { print $2; exit }')
    _cs_hp_lra=$(printf '%s\n' "$_cs_hp_parsed" | awk -F '=' '$1 == "lra" { print $2; exit }')
    [ "$_cs_hp_amp" = "1" ] && CS_HAPTIC_HAS_AMPLITUDE="1"
    [ "$_cs_hp_prim" = "1" ] && CS_HAPTIC_HAS_PRIMITIVES="1"
    [ "$_cs_hp_lra" = "1" ] && CS_HAPTIC_HAS_LRA="1"
    CS_HAPTIC_PROBED="1"
  fi

  cs_haptic_classify

  if [ -d "$CS_STATE_DIR" ] || mkdir -p "$CS_STATE_DIR" 2>/dev/null; then
    _cs_hp_tmp="${CS_HAPTIC_CAPS_FILE}.tmp.$$"
    {
      printf 'HAPTIC_FINGERPRINT=%s\n' "$_cs_hp_fp"
      printf 'HAPTIC_PROBED=%s\n' "$CS_HAPTIC_PROBED"
      printf 'HAPTIC_STOCK_MOTOR=%s\n' "$CS_HAPTIC_STOCK_MOTOR"
      printf 'HAPTIC_STOCK_VER=%s\n' "$CS_HAPTIC_STOCK_VER"
      printf 'HAPTIC_MOTOR_DISABLED=%s\n' "$CS_HAPTIC_MOTOR_DISABLED"
      printf 'HAPTIC_HAS_AMPLITUDE=%s\n' "$CS_HAPTIC_HAS_AMPLITUDE"
      printf 'HAPTIC_HAS_PRIMITIVES=%s\n' "$CS_HAPTIC_HAS_PRIMITIVES"
      printf 'HAPTIC_HAS_LRA=%s\n' "$CS_HAPTIC_HAS_LRA"
      printf 'HAPTIC_HAS_RICHTAP=%s\n' "$CS_HAPTIC_HAS_RICHTAP_HAL"
      printf 'HAPTIC_CLASS=%s\n' "$CS_HAPTIC_CLASS"
    } > "$_cs_hp_tmp"
    mv -f "$_cs_hp_tmp" "$CS_HAPTIC_CAPS_FILE"
    CS_HAPTIC_NEWLY_PROBED="1"
  fi

  cs_log "Haptic Probe: class=${CS_HAPTIC_CLASS} motor=${CS_HAPTIC_STOCK_MOTOR:-unknown} ver=${CS_HAPTIC_STOCK_VER:-none} amp=${CS_HAPTIC_HAS_AMPLITUDE} prim=${CS_HAPTIC_HAS_PRIMITIVES} lra=${CS_HAPTIC_HAS_LRA} richtap=${CS_HAPTIC_HAS_RICHTAP_HAL}."
  return 0
}
