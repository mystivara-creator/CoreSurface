#!/system/bin/sh
# CoreSurface - China ROM Real-Time FCM Push Fix (Deep-Sleep Safe, 0 KB Daemon)
# Pure POSIX sh. 100% Reversible.
# Root cause on HyperOS 3/4 China ROM:
#   1. Settings.System.MILLET_NO_RESTRICT_APP omits com.google.android.gms, so Aurogon
#      quick-freeze & PowerStrategyMode freeze GMS ~10s after screen-off.
#   2. GreezeManagerService (mGmsLimitEnabled=true) explicitly quick-freezes GMS UIDs.
#   3. Android DeviceIdle whitelist may omit GMS/GSF on CN builds.
# Policy:
#   - NEVER disables Doze, NEVER disables cached_apps_freezer, NEVER disables PowerKeeper/Joyose.
#   - Auto-activates ONLY on China ROMs with com.google.android.gms installed (skips Global/ID/EEA).
#   - Preserves all existing user apps in MILLET_NO_RESTRICT_APP and rolls back cleanly.

CS_CN_PUSH_STATE_FILE="$CS_STATE_DIR/cn_push.state"

_cs_cnp_find_busybox() {
  for _cs_cbb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_cbb" ]; then
      printf '%s' "$_cs_cbb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

_cs_cnp_is_err() {
  case "$1" in
    *Failure*|*Exception*|*Error*|*Binder*|*Permission*|*denied*|*"Can't find service"*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Android 15/16/17 Binder-safe command runner for settings / dumpsys / pm
_cs_cnp_run_cmd() {
  _cs_cr_bin=$1
  shift
  command -v "$_cs_cr_bin" >/dev/null 2>&1 || return 1

  _cs_cr_out=$("$_cs_cr_bin" "$@" </dev/null 2>&1)
  _cs_cr_rc=$?
  if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
    printf '%s\n' "$_cs_cr_out"
    return 0
  fi

  _cs_cr_bb=$(_cs_cnp_find_busybox || true)
  if [ -n "$_cs_cr_bb" ] && command -v runcon >/dev/null 2>&1; then
    _cs_cr_out=$(runcon u:r:shell:s0 "$_cs_cr_bb" setuidgid 2000 "$_cs_cr_bin" "$@" </dev/null 2>&1)
    _cs_cr_rc=$?
    if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
      printf '%s\n' "$_cs_cr_out"
      return 0
    fi
  fi

  if command -v su >/dev/null 2>&1; then
    _cs_cr_out=$(su 2000 -c "$_cs_cr_bin $*" </dev/null 2>&1)
    _cs_cr_rc=$?
    if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
      printf '%s\n' "$_cs_cr_out"
      return 0
    fi
    _cs_cr_out=$(su --context u:r:shell:s0 2000 -c "$_cs_cr_bin $*" </dev/null 2>&1)
    _cs_cr_rc=$?
    if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
      printf '%s\n' "$_cs_cr_out"
      return 0
    fi
  fi

  if [ -n "$_cs_cr_bb" ]; then
    _cs_cr_out=$("$_cs_cr_bb" setuidgid 2000 "$_cs_cr_bin" "$@" </dev/null 2>&1)
    _cs_cr_rc=$?
    if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
      printf '%s\n' "$_cs_cr_out"
      return 0
    fi
  fi

  return 1
}

# Detect China ROM via ro.miui.region / incremental build code (e.g. 4.0.2.0.XPQCNXM.D02)
cs_cn_push_is_cn_rom() {
  _cs_reg=$(cs_getprop "ro.miui.region" | tr '[:lower:]' '[:upper:]')
  [ "$_cs_reg" = "CN" ] && return 0

  _cs_inc=$(cs_getprop "ro.build.version.incremental" | tr '[:lower:]' '[:upper:]')
  _cs_minc=$(cs_getprop "ro.mi.os.version.incremental" | tr '[:lower:]' '[:upper:]')
  _cs_comb="${_cs_inc}|${_cs_minc}"
  case "$_cs_comb" in
    *CNXM*|*.CN.*|*CNDEV*) return 0 ;;
  esac
  return 1
}

cs_cn_push_pkg_installed() {
  _cs_cpi_pkg=$1
  _cs_cpi_out=$(_cs_cnp_run_cmd pm path "$_cs_cpi_pkg" || true)
  case "$_cs_cpi_out" in
    package:*) return 0 ;;
    *) return 1 ;;
  esac
}

cs_cn_push_csv_has() {
  _cs_ch_list=$1
  _cs_ch_item=$2
  case ",$_cs_ch_list," in
    *",$_cs_ch_item,"*) return 0 ;;
    *) return 1 ;;
  esac
}

cs_cn_push_csv_add() {
  _cs_ca_list=$1
  _cs_ca_item=$2
  _cs_ca_clean=$(printf '%s' "$_cs_ca_list" | tr -d ' \t\r\n')
  if [ -z "$_cs_ca_clean" ] || [ "$_cs_ca_clean" = "null" ]; then
    printf '%s' "$_cs_ca_item"
  elif cs_cn_push_csv_has "$_cs_ca_clean" "$_cs_ca_item"; then
    printf '%s' "$_cs_ca_clean"
  else
    printf '%s,%s' "$_cs_ca_clean" "$_cs_ca_item"
  fi
}

cs_cn_push_csv_remove() {
  _cs_crm_list=$1
  _cs_crm_item=$2
  printf '%s' "$_cs_crm_list" | awk -F ',' -v rem="$_cs_crm_item" '
    {
      out = ""
      for (i = 1; i <= NF; i++) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
        if ($i != "" && $i != rem) {
          out = (out == "" ? $i : out "," $i)
        }
      }
      printf "%s", out
    }
  '
}

cs_cn_push_state_get() {
  _cs_csg_k=$1
  [ -r "$CS_CN_PUSH_STATE_FILE" ] || return 0
  awk -F '=' -v k="$_cs_csg_k" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$CS_CN_PUSH_STATE_FILE" 2>/dev/null || true
}

cs_cn_push_rollback() {
  [ -r "$CS_CN_PUSH_STATE_FILE" ] || {
    cs_state_set "CN_PUSH_STATUS" "disabled"
    return 0
  }

  _cs_rb_millet=$(cs_cn_push_state_get "ADDED_MILLET")
  _cs_rb_idle=$(cs_cn_push_state_get "ADDED_IDLE")
  _cs_rb_greezer=$(cs_cn_push_state_get "DISABLED_GREEZER")

  if [ -n "$_cs_rb_millet" ]; then
    _cs_cur_m=$(_cs_cnp_run_cmd settings --user 0 get system MILLET_NO_RESTRICT_APP | head -n 1 | tr -d '\r')
    _cs_new_m="$_cs_cur_m"
    _cs_old_ifs=$IFS
    IFS=','
    for _cs_mp in $_cs_rb_millet; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_mp" ] || continue
      _cs_new_m=$(cs_cn_push_csv_remove "$_cs_new_m" "$_cs_mp")
    done
    IFS=$_cs_old_ifs
    if [ "$_cs_new_m" != "$_cs_cur_m" ]; then
      if [ -z "$_cs_new_m" ]; then
        _cs_cnp_run_cmd settings --user 0 delete system MILLET_NO_RESTRICT_APP >/dev/null || true
      else
        _cs_cnp_run_cmd settings --user 0 put system MILLET_NO_RESTRICT_APP "$_cs_new_m" >/dev/null || true
      fi
    fi
  fi

  if [ -n "$_cs_rb_idle" ]; then
    _cs_old_ifs=$IFS
    IFS=','
    for _cs_ip in $_cs_rb_idle; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_ip" ] || continue
      _cs_cnp_run_cmd dumpsys deviceidle whitelist "-${_cs_ip}" >/dev/null || true
    done
    IFS=$_cs_old_ifs
  fi

  if [ "$_cs_rb_greezer" = "1" ]; then
    _cs_cnp_run_cmd dumpsys greezer IM GMS enable >/dev/null || true
  fi

  rm -f "$CS_CN_PUSH_STATE_FILE" 2>/dev/null || true
  cs_state_set "CN_PUSH_STATUS" "disabled"
  cs_log "CN Push Fix: rolled back MILLET_NO_RESTRICT_APP, Greezer GMS limiter & DeviceIdle whitelist cleanly."
  return 0
}

# Apply or rollback Deep-Sleep-Safe CN ROM Real-Time Push Fix.
# Usage: cs_cn_push_sync [force_0_or_1]
cs_cn_push_sync() {
  _cs_cps_force=${1:-0}

  if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "0" ]; then
    cs_cn_push_rollback
    return 0
  fi

  # On non-China ROMs (Global/ID/EEA), auto mode cleanly skips (native factory GMS whitelist)
  if ! cs_cn_push_is_cn_rom; then
    if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "auto" ]; then
      cs_state_set "CN_PUSH_STATUS" "native_global"
      return 0
    fi
  fi

  # Require com.google.android.gms installed
  if ! cs_cn_push_pkg_installed "com.google.android.gms"; then
    cs_state_set "CN_PUSH_STATUS" "gms_missing"
    return 0
  fi

  _cs_targets="com.google.android.gms"
  if cs_cn_push_pkg_installed "com.google.android.gsf"; then
    _cs_targets="com.google.android.gms,com.google.android.gsf"
  fi

  # 1. Preserve all user entries in Settings.System.MILLET_NO_RESTRICT_APP and append GMS/GSF
  _cs_cur_m=$(_cs_cnp_run_cmd settings --user 0 get system MILLET_NO_RESTRICT_APP | head -n 1 | tr -d '\r')
  _cs_new_m="$_cs_cur_m"
  _cs_added_m=$(cs_cn_push_state_get "ADDED_MILLET")
  _cs_old_ifs=$IFS
  IFS=','
  for _cs_tp in $_cs_targets; do
    IFS=$_cs_old_ifs
    if ! cs_cn_push_csv_has "$_cs_new_m" "$_cs_tp"; then
      _cs_new_m=$(cs_cn_push_csv_add "$_cs_new_m" "$_cs_tp")
      _cs_added_m=$(cs_cn_push_csv_add "$_cs_added_m" "$_cs_tp")
    fi
  done
  IFS=$_cs_old_ifs

  _cs_millet_ok=0
  if [ "$_cs_new_m" != "$_cs_cur_m" ]; then
    if _cs_cnp_run_cmd settings --user 0 put system MILLET_NO_RESTRICT_APP "$_cs_new_m" >/dev/null; then
      _cs_millet_ok=1
    fi
  elif cs_cn_push_csv_has "$_cs_cur_m" "com.google.android.gms"; then
    _cs_millet_ok=1
  fi

  # 2. Disable ONLY HyperOS China Greezer's explicit GMS quick-freeze limiter (Deep Sleep stays 100% ON)
  _cs_greezer_ok=0
  if _cs_cnp_run_cmd dumpsys greezer IM GMS disable >/dev/null; then
    _cs_greezer_ok=1
  fi

  # 3. Ensure GMS/GSF are in native Android DeviceIdle whitelist (identical to Global/ID ROM)
  _cs_idle_list=$(_cs_cnp_run_cmd dumpsys deviceidle whitelist || true)
  _cs_added_i=$(cs_cn_push_state_get "ADDED_IDLE")
  _cs_idle_ok=0
  _cs_old_ifs=$IFS
  IFS=','
  for _cs_tp in $_cs_targets; do
    IFS=$_cs_old_ifs
    if printf '%s\n' "$_cs_idle_list" | grep -F -q ",${_cs_tp},"; then
      _cs_idle_ok=1
    else
      if _cs_cnp_run_cmd dumpsys deviceidle whitelist "+${_cs_tp}" >/dev/null; then
        _cs_added_i=$(cs_cn_push_csv_add "$_cs_added_i" "$_cs_tp")
        _cs_idle_ok=1
      fi
    fi
  done
  IFS=$_cs_old_ifs

  if [ -d "$CS_STATE_DIR" ] || mkdir -p "$CS_STATE_DIR" 2>/dev/null; then
    _cs_st_tmp="${CS_CN_PUSH_STATE_FILE}.tmp.$$"
    {
      printf 'ADDED_MILLET=%s\n' "$_cs_added_m"
      printf 'ADDED_IDLE=%s\n' "$_cs_added_i"
      printf 'DISABLED_GREEZER=%s\n' "$_cs_greezer_ok"
    } > "$_cs_st_tmp"
    mv -f "$_cs_st_tmp" "$CS_CN_PUSH_STATE_FILE"
  fi

  if [ "$_cs_millet_ok" = "1" ] || [ "$_cs_greezer_ok" = "1" ] || [ "$_cs_idle_ok" = "1" ]; then
    cs_state_set "CN_PUSH_STATUS" "active"
    cs_log "CN Push Fix (force=${_cs_cps_force}): real-time FCM active (millet=${_cs_millet_ok}, greezer=${_cs_greezer_ok}, idle=${_cs_idle_ok}; Deep Sleep preserved)."
  else
    cs_state_set "CN_PUSH_STATUS" "skipped"
  fi
  return 0
}
