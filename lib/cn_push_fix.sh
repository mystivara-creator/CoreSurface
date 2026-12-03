#!/system/bin/sh
# CoreSurface - China ROM Real-Time FCM Push Fix (Root-Authoritative, Deep-Sleep Safe, 0 KB Daemon)
# Pure POSIX sh. 100% Reversible.
# Root cause on HyperOS 3/4 China ROM vs Global/Indonesia ROM:
#   1. PowerKeeper's private UserConfigure table (content://com.miui.powerkeeper.configure/userTable)
#      keeps com.google.android.gms on `miuiAuto` (hidden from UI because GMS has no launcher icon)
#      and regenerates Settings.System.MILLET_NO_RESTRICT_APP from userTable, erasing shell-only edits!
#   2. PowerKeeper GmsObserver (`gms_wall` firewall + per-UID DNS blocker) uses com.android.vending
#      (Google Play Store)'s `bgControl=noRestrict` as its master off switch!
#   3. GreezeManagerService (`mGmsLimitEnabled=true`) quick-freezes GMS 10s after screen-off.
#   4. Android DeviceIdle whitelist may omit GMS/GSF on CN builds.
# Policy:
#   - Uses Root (UID 0) to set `bgControl=noRestrict` directly in PowerKeeper's authoritative userTable
#     for com.google.android.gms, com.google.android.gsf, and com.android.vending (with exact rollback).
#   - NEVER disables Doze, NEVER disables cached_apps_freezer, NEVER disables PowerKeeper/Joyose.
#   - Auto-activates ONLY on China ROMs with com.google.android.gms installed (skips Global/ID/EEA).

CS_CN_PUSH_STATE_FILE="$CS_STATE_DIR/cn_push.state"
CS_PK_USER_TABLE_URI="content://com.miui.powerkeeper.configure/userTable"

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
    *Failure*|*Exception*|*Error*|*Binder*|*Permission*|*denied*|*"Can't find service"*|*"Could not find provider"*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

_cs_cnp_quote_cmd() {
  _cs_qc_out=""
  for _cs_qc_a in "$@"; do
    _cs_qc_q=$(printf '%s' "$_cs_qc_a" | sed "s/'/'\\\\''/g")
    if [ -z "$_cs_qc_out" ]; then
      _cs_qc_out="'${_cs_qc_q}'"
    else
      _cs_qc_out="${_cs_qc_out} '${_cs_qc_q}'"
    fi
  done
  printf '%s' "$_cs_qc_out"
}

# Android 15/16/17 Binder-safe command runner for settings / dumpsys / pm / cmd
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
    _cs_cr_qcmd=$(_cs_cnp_quote_cmd "$_cs_cr_bin" "$@")
    _cs_cr_out=$(su 2000 -c "$_cs_cr_qcmd" </dev/null 2>&1)
    _cs_cr_rc=$?
    if [ "$_cs_cr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_cr_out"; then
      printf '%s\n' "$_cs_cr_out"
      return 0
    fi
    _cs_cr_out=$(su --context u:r:shell:s0 2000 -c "$_cs_cr_qcmd" </dev/null 2>&1)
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

# Root-only runner for PowerKeeper's signature|privileged HIDDEN_MODE_PROVIDER (MUST run as UID 0)
_cs_cnp_content_root() {
  command -v content >/dev/null 2>&1 || return 1
  _cs_ccr_out=$(content "$@" </dev/null 2>&1)
  _cs_ccr_rc=$?
  if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
    printf '%s\n' "$_cs_ccr_out"
    return 0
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
  # 1. Fast, Binder-free check via /data/system/packages.list (immune to Android 17 Failed transaction)
  _cs_cpi_plist=${CORESURFACE_PACKAGES_LIST:-/data/system/packages.list}
  if [ -r "$_cs_cpi_plist" ]; then
    if grep -q "^${_cs_cpi_pkg}[[:space:]]" "$_cs_cpi_plist" 2>/dev/null; then
      return 0
    fi
  fi
  # 2. Standard pm path check (for non-root test harnesses or when packages.list is absent)
  _cs_cpi_out=$(_cs_cnp_run_cmd pm path "$_cs_cpi_pkg" || true)
  case "$_cs_cpi_out" in
    package:*) return 0 ;;
  esac
  # 3. Root PowerKeeper userTable existence check
  if [ -n "$(_cs_cnp_pk_query_bg "$_cs_cpi_pkg")" ]; then
    return 0
  fi
  return 1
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

# Query current bgControl value for a package in PowerKeeper's userTable (returns empty if no row).
# Retries once after a short delay if PowerKeeper's provider is still binding right after boot.
_cs_cnp_pk_query_bg() {
  _cs_pq_pkg=$1
  if _cs_pq_out=$(_cs_cnp_content_root query --uri "$CS_PK_USER_TABLE_URI" \
    --projection bgControl \
    --where "pkgName='${_cs_pq_pkg}' AND userId=0"); then
    printf '%s\n' "$_cs_pq_out" | sed -n 's/.*bgControl=\([^,[:space:]]*\).*/\1/p' | head -n 1
    return 0
  fi
  _cs_pq_delay=${CORESURFACE_PK_RETRY_DELAY:-2}
  if [ "$_cs_pq_delay" -gt 0 ] 2>/dev/null; then
    sleep "$_cs_pq_delay" 2>/dev/null || true
  fi
  if _cs_pq_out=$(_cs_cnp_content_root query --uri "$CS_PK_USER_TABLE_URI" \
    --projection bgControl \
    --where "pkgName='${_cs_pq_pkg}' AND userId=0"); then
    printf '%s\n' "$_cs_pq_out" | sed -n 's/.*bgControl=\([^,[:space:]]*\).*/\1/p' | head -n 1
    return 0
  fi
  return 1
}

# Set bgControl=noRestrict in PowerKeeper's authoritative userTable and verify via read-back.
_cs_cnp_pk_set_norestrict() {
  _cs_ps_pkg=$1
  _cs_ps_cur=$2
  if [ -n "$_cs_ps_cur" ]; then
    _cs_cnp_content_root update --uri "$CS_PK_USER_TABLE_URI" \
      --where "pkgName='${_cs_ps_pkg}' AND userId=0" \
      --bind bgControl:s:noRestrict >/dev/null || true
    _cs_ps_ver=$(_cs_cnp_pk_query_bg "$_cs_ps_pkg" || true)
    [ "$_cs_ps_ver" = "noRestrict" ] && return 0
  fi
  _cs_cnp_content_root insert --uri "$CS_PK_USER_TABLE_URI" \
    --bind "pkgName:s:${_cs_ps_pkg}" \
    --bind "userId:i:0" \
    --bind "bgControl:s:noRestrict" \
    --bind "bgDelayMin:i:-2" >/dev/null || return 1
  _cs_ps_ver=$(_cs_cnp_pk_query_bg "$_cs_ps_pkg" || true)
  [ "$_cs_ps_ver" = "noRestrict" ]
}

_cs_cnp_appops_get() {
  _cs_aog_pkg=$1
  _cs_aog_op=$2
  _cs_aog_out=$(_cs_cnp_run_cmd cmd appops get --user 0 "$_cs_aog_pkg" "$_cs_aog_op" || true)
  printf '%s\n' "$_cs_aog_out" | awk -v op="$_cs_aog_op" '
    index($0, op ":") > 0 {
      s = $0
      sub(/^.*:[[:space:]]*/, "", s)
      sub(/[;[:space:]].*$/, "", s)
      print s
      exit
    }
  '
}

cs_cn_push_rollback() {
  [ -r "$CS_CN_PUSH_STATE_FILE" ] || {
    cs_state_set "CN_PUSH_STATUS" "disabled"
    return 0
  }

  _cs_rb_pk=$(cs_cn_push_state_get "PK_BACKUP")
  _cs_rb_millet=$(cs_cn_push_state_get "ADDED_MILLET")
  _cs_rb_idle=$(cs_cn_push_state_get "ADDED_IDLE")
  _cs_rb_greezer=$(cs_cn_push_state_get "DISABLED_GREEZER")
  _cs_rb_appops=$(cs_cn_push_state_get "APPOPS_BACKUP")

  # 1. Restore PowerKeeper userTable exact original bgControl rows
  if [ -n "$_cs_rb_pk" ]; then
    _cs_old_ifs=$IFS
    IFS=','
    for _cs_entry in $_cs_rb_pk; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_entry" ] || continue
      _cs_rpkg=${_cs_entry%%:*}
      _cs_rorig=${_cs_entry#*:}
      if [ "$_cs_rorig" = "__INSERTED__" ]; then
        _cs_cnp_content_root delete --uri "$CS_PK_USER_TABLE_URI" \
          --where "pkgName='${_cs_rpkg}' AND userId=0" >/dev/null || true
      elif [ -n "$_cs_rorig" ]; then
        _cs_cnp_content_root update --uri "$CS_PK_USER_TABLE_URI" \
          --where "pkgName='${_cs_rpkg}' AND userId=0" \
          --bind "bgControl:s:${_cs_rorig}" >/dev/null || true
      fi
    done
    IFS=$_cs_old_ifs
  fi

  # 2. Remove CoreSurface-added entries from MILLET_NO_RESTRICT_APP (preserve all user apps)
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

  # 3. Remove CoreSurface-added entries from DeviceIdle whitelist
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

  # 4. Re-enable Greezer GMS limiter if CoreSurface disabled it
  if [ "$_cs_rb_greezer" = "1" ]; then
    _cs_cnp_run_cmd dumpsys greezer IM GMS enable >/dev/null || true
  fi

  # 5. Restore original GMS AppOps background mode if changed
  if [ -n "$_cs_rb_appops" ]; then
    _cs_old_ifs=$IFS
    IFS=','
    for _cs_aoe in $_cs_rb_appops; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_aoe" ] || continue
      _cs_ao_op=${_cs_aoe%%:*}
      _cs_ao_mode=${_cs_aoe#*:}
      if [ -n "$_cs_ao_op" ] && [ -n "$_cs_ao_mode" ]; then
        _cs_cnp_run_cmd cmd appops set --user 0 com.google.android.gms "$_cs_ao_op" "$_cs_ao_mode" >/dev/null || true
      fi
    done
    IFS=$_cs_old_ifs
  fi

  rm -f "$CS_CN_PUSH_STATE_FILE" 2>/dev/null || true
  cs_state_set "CN_PUSH_STATUS" "disabled"
  cs_log "CN Push Fix: rolled back PowerKeeper userTable, MILLET_NO_RESTRICT_APP, Greezer, AppOps & DeviceIdle cleanly."
  return 0
}

# Apply or rollback Root-Authoritative, Deep-Sleep-Safe CN ROM Real-Time Push Fix.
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

  # Core GMS push stack:
  # - com.google.android.gms: FCM/MCS socket (mtalk.google.com:5228)
  # - com.google.android.gsf: Google Services Framework
  # - com.android.vending: Master switch for PowerKeeper GmsObserver (`gms_wall` firewall + DNS blocker!)
  _cs_targets="com.google.android.gms"
  if cs_cn_push_pkg_installed "com.google.android.gsf"; then
    _cs_targets="${_cs_targets},com.google.android.gsf"
  fi
  if cs_cn_push_pkg_installed "com.android.vending"; then
    _cs_targets="${_cs_targets},com.android.vending"
  fi

  # 1. Root-Authoritative PowerKeeper userTable update with strict read-back verification
  #    (prevents PowerKeeper from erasing GMS and disables gms_wall via com.android.vending=noRestrict)
  _cs_pk_bak=$(cs_cn_push_state_get "PK_BACKUP")
  _cs_pk_ok=0
  _cs_pk_verified=0
  _cs_pk_total=0
  _cs_old_ifs=$IFS
  IFS=','
  for _cs_tp in $_cs_targets; do
    IFS=$_cs_old_ifs
    _cs_pk_total=$((_cs_pk_total + 1))
    _cs_cur_bg=$(_cs_cnp_pk_query_bg "$_cs_tp" || true)
    if [ "$_cs_cur_bg" = "noRestrict" ]; then
      _cs_pk_ok=1
      _cs_pk_verified=$((_cs_pk_verified + 1))
    else
      if _cs_cnp_pk_set_norestrict "$_cs_tp" "$_cs_cur_bg"; then
        _cs_pk_ok=1
        _cs_pk_verified=$((_cs_pk_verified + 1))
        case ",$_cs_pk_bak," in
          *",${_cs_tp}:"*) ;;
          *)
            _cs_bak_val="${_cs_cur_bg:-__INSERTED__}"
            _cs_pk_bak=$(cs_cn_push_csv_add "$_cs_pk_bak" "${_cs_tp}:${_cs_bak_val}")
            ;;
        esac
      fi
    fi
  done
  IFS=$_cs_old_ifs

  # 2. Sync Settings.System.MILLET_NO_RESTRICT_APP immediately (preserving all existing user apps)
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

  # 3. Disable ONLY HyperOS China Greezer's explicit GMS quick-freeze limiter (Deep Sleep stays 100% ON)
  _cs_greezer_ok=0
  if _cs_cnp_run_cmd dumpsys greezer IM GMS disable >/dev/null; then
    _cs_greezer_ok=1
  fi

  # 4. Ensure GMS/GSF/Vending are in native Android DeviceIdle whitelist (identical to Global/ID ROM)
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

  # 5. Ensure Android AppOps never blocks GMS background FCM delivery (fail-soft, reversible)
  _cs_ao_bak=$(cs_cn_push_state_get "APPOPS_BACKUP")
  _cs_ao_ok=0
  for _cs_aop in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    _cs_ao_cur=$(_cs_cnp_appops_get "com.google.android.gms" "$_cs_aop")
    if [ "$_cs_ao_cur" = "allow" ]; then
      _cs_ao_ok=1
    elif [ -n "$_cs_ao_cur" ]; then
      if _cs_cnp_run_cmd cmd appops set --user 0 com.google.android.gms "$_cs_aop" allow >/dev/null; then
        _cs_ao_ok=1
        case ",$_cs_ao_bak," in
          *",${_cs_aop}:"*) ;;
          *) _cs_ao_bak=$(cs_cn_push_csv_add "$_cs_ao_bak" "${_cs_aop}:${_cs_ao_cur}") ;;
        esac
      fi
    fi
  done

  if [ -d "$CS_STATE_DIR" ] || mkdir -p "$CS_STATE_DIR" 2>/dev/null; then
    _cs_st_tmp="${CS_CN_PUSH_STATE_FILE}.tmp.$$"
    if {
      printf 'PK_BACKUP=%s\n' "$_cs_pk_bak"
      printf 'ADDED_MILLET=%s\n' "$_cs_added_m"
      printf 'ADDED_IDLE=%s\n' "$_cs_added_i"
      printf 'DISABLED_GREEZER=%s\n' "$_cs_greezer_ok"
      printf 'APPOPS_BACKUP=%s\n' "$_cs_ao_bak"
    } > "$_cs_st_tmp" 2>/dev/null && [ -s "$_cs_st_tmp" ]; then
      mv -f "$_cs_st_tmp" "$CS_CN_PUSH_STATE_FILE"
    else
      rm -f "$_cs_st_tmp" 2>/dev/null || true
    fi
  fi

  if [ "$_cs_pk_ok" = "1" ] || [ "$_cs_millet_ok" = "1" ] || [ "$_cs_greezer_ok" = "1" ] || [ "$_cs_idle_ok" = "1" ]; then
    cs_state_set "CN_PUSH_STATUS" "active"
    cs_log "CN Push Fix (force=${_cs_cps_force}): real-time FCM active (powerkeeper_db=${_cs_pk_verified}/${_cs_pk_total}, millet=${_cs_millet_ok}, greezer=${_cs_greezer_ok}, idle=${_cs_idle_ok}, appops=${_cs_ao_ok}; Deep Sleep preserved)."
  else
    cs_state_set "CN_PUSH_STATUS" "skipped"
  fi
  return 0
}
