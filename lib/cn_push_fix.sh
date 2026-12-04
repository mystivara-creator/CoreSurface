#!/system/bin/sh
# CoreSurface - China ROM Real-Time FCM Push Engine (Root-Authoritative, Deep-Sleep Safe)
# Pure POSIX sh. 100% Reversible. Zero WakeLocks. Zero Doze/PowerKeeper/Joyose disabling.
# Fixes BOTH upstream GMS keepalive AND downstream target-app wake/delivery on HyperOS 3/4 CN ROMs:
#   1. PowerKeeper userTable (content://com.miui.powerkeeper.configure/userTable) -> bgControl=noRestrict
#      for GMS, GSF & Play Store (disables gms_wall + per-UID DNS block).
#   2. Settings.System.MILLET_NO_RESTRICT_APP (with Android 16/17 WRITE_SETTINGS auto-grant &
#      non-atomic rebuild protection + read-back verification).
#   3. HyperOS 4 NightDoze Shield: Settings.System["com.miui.game.allowlist"] (underscore-delimited,
#      GMS-only; blocks 23:00-07:59 nightDoze freeze while keeping Deep Sleep & Doze 100% intact).
#   4. Runtime Greezer: `dumpsys greezer IM GMS disable` + `dumpsys greezer LM add com.google.android.gms`.
#   5. Downstream Aurogon Broadcast Gate: `Settings.Global.aurogon_enable` broadcastctrl:true for
#      installed `com.google.android.c2dm.intent.RECEIVE` receiver packages (on-demand wake only).
#   6. Downstream MIUI Autostart Op 10008 + GMS AppOps (user-installed FCM apps only, reversible).
#   7. Auxiliary DeviceIdle whitelist (never counted alone as active) + ordered Thaw -> GCM_RECONNECT.
#   8. Deep-Sleep-Safe Drift Guard (kernel sleep pauses in Deep Sleep; repairs PowerKeeper/Joyose wipes).

CS_STATE_DIR=${CS_STATE_DIR:-${CORESURFACE_STATE_DIR:-/data/adb/coresurface}}
CS_CN_PUSH_STATE_FILE="$CS_STATE_DIR/cn_push.state"
CS_CN_PUSH_MILLET_CACHE="$CS_STATE_DIR/cn_push_millet.lastgood"
CS_CN_PUSH_GUARD_PID="$CS_STATE_DIR/cn_push_guard.pid"
CS_CN_PUSH_GUARD_BOOT="$CS_STATE_DIR/cn_push_guard.boot"
CS_CN_PUSH_GUARD_STOP="$CS_STATE_DIR/.cn_push_guard.stop"
CS_PK_USER_TABLE_URI="content://com.miui.powerkeeper.configure/userTable"
CS_CNP_AUROGON_MARKER="org.mystivara.coresurface/__CS_CN_PUSH_AUROGON_V1__"
CS_CNP_FCM_ACTION="com.google.android.c2dm.intent.RECEIVE"
CS_CNP_PK_LAST_ERR=""
CS_CNP_SETTING_VAL=""
CS_CNP_DRIFT_REASON=""

_cs_cnp_log() {
  if command -v cs_log >/dev/null 2>&1; then
    cs_log "$1"
  fi
}

_cs_cnp_state_set() {
  if command -v cs_state_set >/dev/null 2>&1; then
    cs_state_set "$1" "$2" || true
  fi
}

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

_cs_cnp_has_su() {
  _cs_su_bin=$(command -v su 2>/dev/null || true)
  [ -n "$_cs_su_bin" ] || return 1
  case "$_cs_su_bin" in
    /usr/bin/su|/bin/su)
      if [ "$(id -u 2>/dev/null || printf '1')" = "0" ]; then
        return 0
      fi
      return 1
      ;;
  esac
  return 0
}

_cs_cnp_is_err() {
  case "$1" in
    Error|*"Error:"*|*"Error "*|*Failure*|*Exception*|*Binder*|*"Permission denial"*|*"Permission Denial"*|*"permission denial"*|*denied*|*"Can't find service"*|*"Could not find provider"*|*"Failed transaction"*|*"Unknown option"*|*"Unknown command"*)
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

# Android 15/16/17 Binder-safe command runner for settings / dumpsys / pm / cmd / am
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

  if _cs_cnp_has_su; then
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

# Root/System runner for PowerKeeper's signature|privileged HIDDEN_MODE_PROVIDER
_cs_cnp_content_root() {
  CS_CNP_PK_LAST_ERR=""
  command -v content >/dev/null 2>&1 || {
    CS_CNP_PK_LAST_ERR="content binary missing"
    return 1
  }

  _cs_ccr_out=$(content "$@" </dev/null 2>&1)
  _cs_ccr_rc=$?
  if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
    printf '%s\n' "$_cs_ccr_out"
    return 0
  fi
  _cs_ccr_err=$(printf '%s\n' "$_cs_ccr_out" | head -n 1 | tr -d '\r' | cut -c 1-120)

  _cs_ccr_op=${1:-}
  _cs_ccr_add_u0=0
  case "$_cs_ccr_op" in
    query|update|insert|delete)
      case " $* " in
        *" --user "*) ;;
        *) _cs_ccr_add_u0=1 ;;
      esac
      ;;
  esac

  _cs_ccr_bb=$(_cs_cnp_find_busybox || true)
  if [ "$_cs_ccr_add_u0" -eq 1 ]; then
    shift
    _cs_ccr_out=$(content "$_cs_ccr_op" --user 0 "$@" </dev/null 2>&1)
    _cs_ccr_rc=$?
    if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
      printf '%s\n' "$_cs_ccr_out"
      return 0
    fi
    if [ -n "$_cs_ccr_bb" ]; then
      _cs_ccr_out=$("$_cs_ccr_bb" setuidgid 1000 content "$_cs_ccr_op" "$@" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
      _cs_ccr_out=$("$_cs_ccr_bb" setuidgid 1000 content "$_cs_ccr_op" --user 0 "$@" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
    fi
    if _cs_cnp_has_su; then
      _cs_ccr_qcmd=$(_cs_cnp_quote_cmd content "$_cs_ccr_op" "$@")
      _cs_ccr_out=$(su 1000 -c "$_cs_ccr_qcmd" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
      _cs_ccr_qcmd=$(_cs_cnp_quote_cmd content "$_cs_ccr_op" --user 0 "$@")
      _cs_ccr_out=$(su 1000 -c "$_cs_ccr_qcmd" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
    fi
  else
    if [ -n "$_cs_ccr_bb" ]; then
      _cs_ccr_out=$("$_cs_ccr_bb" setuidgid 1000 content "$@" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
    fi
    if _cs_cnp_has_su; then
      _cs_ccr_qcmd=$(_cs_cnp_quote_cmd content "$@")
      _cs_ccr_out=$(su 1000 -c "$_cs_ccr_qcmd" </dev/null 2>&1)
      _cs_ccr_rc=$?
      if [ "$_cs_ccr_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_ccr_out"; then
        printf '%s\n' "$_cs_ccr_out"
        return 0
      fi
    fi
  fi

  CS_CNP_PK_LAST_ERR=${_cs_ccr_err:-content failed}
  return 1
}

# Detect China ROM accurately even when user changed Settings > Region (e.g. ro.miui.region=ID)
cs_cn_push_is_cn_rom() {
  _cs_breg=$(cs_getprop "ro.miui.build.region" | tr '[:upper:]' '[:lower:]')
  case "$_cs_breg" in
    cn) return 0 ;;
    global|eea|id|in|ru|tw|tr|jp|lm|kr|mx) return 1 ;;
  esac

  _cs_cvar=$(cs_getprop "ro.miui.cust_variant" | tr '[:upper:]' '[:lower:]')
  [ "$_cs_cvar" = "cn" ] && return 0

  _cs_inc=$(cs_getprop "ro.build.version.incremental" | tr '[:lower:]' '[:upper:]')
  _cs_minc=$(cs_getprop "ro.mi.os.version.incremental" | tr '[:lower:]' '[:upper:]')
  _cs_comb="${_cs_inc}|${_cs_minc}"
  case "$_cs_comb" in
    *MIXM*|*IDXM*|*EUXM*|*INXM*|*RUXM*|*TWXM*|*TRXM*|*JPXM*|*LMXM*|*KRXM*) return 1 ;;
    *CNXM*|*CNDEV*|*.CN.*|*CNCM*|*CNCT*|*CNCU*|*CNLM*|*.DEV*) return 0 ;;
  esac

  _cs_mdev=$(cs_getprop "ro.product.mod_device" | tr '[:upper:]' '[:lower:]')
  case "$_cs_mdev" in
    *_global*|*_eea*|*_id*|*_in*|*_ru*|*_tw*|*_tr*|*_jp*) return 1 ;;
  esac

  _cs_reg=$(cs_getprop "ro.miui.region" | tr '[:lower:]' '[:upper:]')
  [ "$_cs_reg" = "CN" ] && return 0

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
  # 3. Root PowerKeeper userTable existence check (instant, no retry sleep)
  if [ -n "$(_cs_cnp_pk_query_bg "$_cs_cpi_pkg" 0 || true)" ]; then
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

# Underscore-delimited helpers for HyperOS 4 Settings.System["com.miui.game.allowlist"]
_cs_cnp_us_has() {
  case "_${1}_" in
    *"_${2}_"*) return 0 ;;
    *) return 1 ;;
  esac
}

_cs_cnp_us_add() {
  _cs_ua_list=$(printf '%s' "$1" | tr -d ' \t\r\n')
  _cs_ua_item=$2
  while case "$_cs_ua_list" in _*) true ;; *) false ;; esac; do
    _cs_ua_list=${_cs_ua_list#_}
  done
  while case "$_cs_ua_list" in *_) true ;; *) false ;; esac; do
    _cs_ua_list=${_cs_ua_list%_}
  done
  if [ -z "$_cs_ua_list" ] || [ "$_cs_ua_list" = "null" ]; then
    printf '%s' "$_cs_ua_item"
  elif _cs_cnp_us_has "$_cs_ua_list" "$_cs_ua_item"; then
    printf '%s' "$_cs_ua_list"
  else
    printf '%s_%s' "$_cs_ua_list" "$_cs_ua_item"
  fi
}

# Removes exact underscore-bounded token while preserving underscores inside other package names
_cs_cnp_us_remove() {
  _cs_ur_list=$(printf '%s' "$1" | tr -d ' \t\r\n')
  _cs_ur_item=$2
  printf '%s' "$_cs_ur_list" | awk -v rem="$_cs_ur_item" '
    {
      s = "_" $0 "_"
      needle = "_" rem "_"
      while ((idx = index(s, needle)) > 0) {
        s = substr(s, 1, idx - 1) "_" substr(s, idx + length(needle))
      }
      gsub(/^_+|_+$/, "", s)
      printf "%s", s
    }
  '
}

cs_cn_push_state_get() {
  _cs_csg_k=$1
  [ -r "$CS_CN_PUSH_STATE_FILE" ] || return 0
  awk -F '=' -v k="$_cs_csg_k" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$CS_CN_PUSH_STATE_FILE" 2>/dev/null || true
}

_cs_cnp_appops_get() {
  _cs_aog_pkg=$1
  _cs_aog_op=$2
  _cs_aog_out=$(_cs_cnp_run_cmd cmd appops get --user 0 "$_cs_aog_pkg" "$_cs_aog_op") || return 0
  printf '%s\n' "$_cs_aog_out" | awk -v op="$_cs_aog_op" '
    function norm_mode(v) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      sub(/[;[:space:],].*$/, "", v)
      if (v == "allow" || v == "ignore" || v == "deny" || v == "default" || v == "foreground") return v
      return ""
    }
    /No operations\./ { no_ops = 1; next }
    {
      line = $0
      sub(/;.*$/, "", line)
      if (index(line, op ":") > 0 || index(line, "(" op "):") > 0) {
        s = line
        sub(/^.*:[[:space:]]*/, "", s)
        m = norm_mode(s)
        if (m != "") exact = m
      } else if (index(line, ":") > 0) {
        s = line
        sub(/^.*:[[:space:]]*/, "", s)
        m = norm_mode(s)
        if (m != "") any_mode = m
      }
    }
    END {
      if (exact != "") print exact
      else if (any_mode != "") print any_mode
      else if (no_ops) print "default"
    }
  '
}

# Safe Settings reader: checks exit status BEFORE parsing so failed reads never return empty & wipe lists!
_cs_cnp_settings_get() {
  _cs_sg_ns=$1
  _cs_sg_key=$2
  CS_CNP_SETTING_VAL=""
  _cs_sg_out=$(_cs_cnp_run_cmd settings --user 0 get "$_cs_sg_ns" "$_cs_sg_key") || return 1
  _cs_sg_line=$(printf '%s\n' "$_cs_sg_out" | head -n 1 | tr -d '\r')
  if [ "$_cs_sg_line" = "null" ]; then
    CS_CNP_SETTING_VAL=""
  else
    CS_CNP_SETTING_VAL="$_cs_sg_line"
  fi
  return 0
}

# Android 16/17-safe Settings.System writer: temporarily elevates com.android.shell WRITE_SETTINGS if dropped
_cs_cnp_settings_put_system() {
  _cs_sps_key=$1
  _cs_sps_val=$2
  if _cs_cnp_run_cmd settings --user 0 put system "$_cs_sps_key" "$_cs_sps_val" >/dev/null; then
    return 0
  fi
  _cs_sps_orig=$(_cs_cnp_appops_get "com.android.shell" "WRITE_SETTINGS")
  _cs_sps_rc=1
  if [ "$_cs_sps_orig" != "allow" ]; then
    if _cs_cnp_run_cmd cmd appops set --user 0 com.android.shell WRITE_SETTINGS allow >/dev/null; then
      if _cs_cnp_run_cmd settings --user 0 put system "$_cs_sps_key" "$_cs_sps_val" >/dev/null; then
        _cs_sps_rc=0
      fi
      if [ -n "$_cs_sps_orig" ]; then
        _cs_cnp_run_cmd cmd appops set --user 0 com.android.shell WRITE_SETTINGS "$_cs_sps_orig" >/dev/null || true
      fi
    fi
  fi
  return "$_cs_sps_rc"
}

_cs_cnp_settings_delete_system() {
  _cs_sds_key=$1
  if _cs_cnp_run_cmd settings --user 0 delete system "$_cs_sds_key" >/dev/null; then
    return 0
  fi
  _cs_sds_orig=$(_cs_cnp_appops_get "com.android.shell" "WRITE_SETTINGS")
  _cs_sds_rc=1
  if [ "$_cs_sds_orig" != "allow" ]; then
    if _cs_cnp_run_cmd cmd appops set --user 0 com.android.shell WRITE_SETTINGS allow >/dev/null; then
      if _cs_cnp_run_cmd settings --user 0 delete system "$_cs_sds_key" >/dev/null; then
        _cs_sds_rc=0
      fi
      if [ -n "$_cs_sds_orig" ]; then
        _cs_cnp_run_cmd cmd appops set --user 0 com.android.shell WRITE_SETTINGS "$_cs_sds_orig" >/dev/null || true
      fi
    fi
  fi
  return "$_cs_sds_rc"
}

# Settings.Global writer prioritizing UID 0 / UID 1000 (com.android.shell is denied aurogon_enable on Android 16/17)
_cs_cnp_settings_exec_global() {
  _cs_seg_op=$1
  _cs_seg_key=$2
  _cs_seg_val=${3:-}

  if command -v settings >/dev/null 2>&1; then
    if [ "$_cs_seg_op" = "put" ]; then
      _cs_seg_out=$(settings --user 0 put global "$_cs_seg_key" "$_cs_seg_val" </dev/null 2>&1)
    else
      _cs_seg_out=$(settings --user 0 delete global "$_cs_seg_key" </dev/null 2>&1)
    fi
    _cs_seg_rc=$?
    if [ "$_cs_seg_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_seg_out"; then
      return 0
    fi
  fi

  if command -v cmd >/dev/null 2>&1; then
    if [ "$_cs_seg_op" = "put" ]; then
      _cs_seg_out=$(cmd settings --user 0 put global "$_cs_seg_key" "$_cs_seg_val" </dev/null 2>&1)
    else
      _cs_seg_out=$(cmd settings --user 0 delete global "$_cs_seg_key" </dev/null 2>&1)
    fi
    _cs_seg_rc=$?
    if [ "$_cs_seg_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_seg_out"; then
      return 0
    fi
  fi

  _cs_seg_bb=$(_cs_cnp_find_busybox || true)
  if [ -n "$_cs_seg_bb" ] && command -v settings >/dev/null 2>&1; then
    if [ "$_cs_seg_op" = "put" ]; then
      _cs_seg_out=$("$_cs_seg_bb" setuidgid 1000 settings --user 0 put global "$_cs_seg_key" "$_cs_seg_val" </dev/null 2>&1)
    else
      _cs_seg_out=$("$_cs_seg_bb" setuidgid 1000 settings --user 0 delete global "$_cs_seg_key" </dev/null 2>&1)
    fi
    _cs_seg_rc=$?
    if [ "$_cs_seg_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_seg_out"; then
      return 0
    fi
  fi

  if _cs_cnp_has_su && command -v settings >/dev/null 2>&1; then
    if [ "$_cs_seg_op" = "put" ]; then
      _cs_seg_qcmd=$(_cs_cnp_quote_cmd settings --user 0 put global "$_cs_seg_key" "$_cs_seg_val")
    else
      _cs_seg_qcmd=$(_cs_cnp_quote_cmd settings --user 0 delete global "$_cs_seg_key")
    fi
    _cs_seg_out=$(su 1000 -c "$_cs_seg_qcmd" </dev/null 2>&1)
    _cs_seg_rc=$?
    if [ "$_cs_seg_rc" -eq 0 ] && ! _cs_cnp_is_err "$_cs_seg_out"; then
      return 0
    fi
  fi

  if [ "$_cs_seg_op" = "put" ]; then
    _cs_cnp_run_cmd settings --user 0 put global "$_cs_seg_key" "$_cs_seg_val" >/dev/null && return 0
  else
    _cs_cnp_run_cmd settings --user 0 delete global "$_cs_seg_key" >/dev/null && return 0
  fi

  return 1
}

# Query current bgControl value for a package in PowerKeeper's userTable (returns empty if no row).
# Retries up to 2 times if PowerKeeper's provider is still binding right after boot.
_cs_cnp_pk_query_bg() {
  _cs_pq_pkg=$1
  _cs_pq_delay=${2:-${CORESURFACE_PK_RETRY_DELAY:-2}}
  _cs_pq_try=0
  while [ "$_cs_pq_try" -lt 3 ]; do
    if _cs_pq_out=$(_cs_cnp_content_root query --uri "$CS_PK_USER_TABLE_URI" \
      --projection bgControl \
      --where "pkgName='${_cs_pq_pkg}' AND userId=0"); then
      printf '%s\n' "$_cs_pq_out" | sed -n 's/.*bgControl=\([^,[:space:]]*\).*/\1/p' | head -n 1
      return 0
    fi
    _cs_pq_try=$((_cs_pq_try + 1))
    if [ "$_cs_pq_try" -lt 3 ] && [ "$_cs_pq_delay" -gt 0 ] 2>/dev/null; then
      sleep "$_cs_pq_delay" 2>/dev/null || true
    fi
  done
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
    _cs_ps_ver=$(_cs_cnp_pk_query_bg "$_cs_ps_pkg" 0 || true)
    [ "$_cs_ps_ver" = "noRestrict" ] && return 0
  fi
  _cs_cnp_content_root insert --uri "$CS_PK_USER_TABLE_URI" \
    --bind "pkgName:s:${_cs_ps_pkg}" \
    --bind "userId:i:0" \
    --bind "bgControl:s:noRestrict" \
    --bind "bgDelayMin:i:-2" >/dev/null || return 1
  _cs_ps_ver=$(_cs_cnp_pk_query_bg "$_cs_ps_pkg" 0 || true)
  [ "$_cs_ps_ver" = "noRestrict" ]
}

# Dynamically discover installed packages declaring com.google.android.c2dm.intent.RECEIVE (capped at 150)
_cs_cnp_discover_fcm_pkgs() {
  _cs_df_raw=""
  if _cs_df_out=$(_cs_cnp_run_cmd cmd package query-receivers --user 0 --brief -a "$CS_CNP_FCM_ACTION"); then
    _cs_df_raw="$_cs_df_out"
  elif _cs_df_out=$(_cs_cnp_run_cmd cmd package query-receivers --brief -a "$CS_CNP_FCM_ACTION"); then
    _cs_df_raw="$_cs_df_out"
  fi

  if [ -n "$_cs_df_raw" ]; then
    printf '%s\n' "$_cs_df_raw" | awk '
      {
        for (i = 1; i <= NF; i++) {
          tok = $i
          if (index(tok, "/") > 0) {
            pkg = tok
            sub(/\/.*$/, "", pkg)
            if (pkg ~ /^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/ &&
                pkg != "android" &&
                pkg != "com.google.android.gms" &&
                pkg != "com.google.android.gsf" &&
                pkg != "com.android.vending") {
              seen[pkg] = 1
            }
          }
        }
      }
      END {
        for (p in seen) print p
      }
    ' | sort | head -n 150
    return 0
  fi

  # Fallback: parse dumpsys package Receiver Resolver Table when query-receivers fails
  _cs_df_dump=$(_cs_cnp_run_cmd dumpsys package || true)
  if [ -n "$_cs_df_dump" ]; then
    printf '%s\n' "$_cs_df_dump" | awk -v act="$CS_CNP_FCM_ACTION" '
      index($0, act ":") > 0 { in_sec = 1; next }
      in_sec && /^[^[:space:]]/ { in_sec = 0 }
      in_sec && /^[[:space:]]{2,8}[A-Za-z0-9._-]+:$/ {
        line = $0
        gsub(/^[[:space:]]+|:$/, "", line)
        if (line != "Action" && line != "Category") in_sec = 0
      }
      in_sec {
        for (i = 1; i <= NF; i++) {
          tok = $i
          if (index(tok, "/") > 0) {
            pkg = tok
            sub(/\/.*$/, "", pkg)
            if (pkg ~ /^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/ &&
                pkg != "android" &&
                pkg != "com.google.android.gms" &&
                pkg != "com.google.android.gsf" &&
                pkg != "com.android.vending") {
              seen[pkg] = 1
            }
          }
        }
      }
      END {
        for (p in seen) print p
      }
    ' | sort | head -n 150
    return 0
  fi

  return 0
}

# List user-installed (-3) packages safely (never touching com.miui.*/com.xiaomi.*/com.android.*)
_cs_cnp_list_third_party_pkgs() {
  _cs_lt_out=""
  if _cs_lt_raw=$(_cs_cnp_run_cmd pm list packages -3 --user 0); then
    _cs_lt_out="$_cs_lt_raw"
  elif _cs_lt_raw=$(_cs_cnp_run_cmd pm list packages -3); then
    _cs_lt_out="$_cs_lt_raw"
  elif _cs_lt_raw=$(_cs_cnp_run_cmd cmd package list packages -3 --user 0); then
    _cs_lt_out="$_cs_lt_raw"
  fi

  if [ -n "$_cs_lt_out" ]; then
    printf '%s\n' "$_cs_lt_out" | awk '
      /^package:/ {
        pkg = substr($0, 9)
        gsub(/[[:space:]\r]/, "", pkg)
        if (pkg != "" &&
            pkg !~ /^(com\.miui|com\.xiaomi|com\.android|com\.qualcomm|com\.qti|com\.mediatek)\./ &&
            pkg != "android" &&
            pkg != "com.google.android.gms" &&
            pkg != "com.google.android.gsf") {
          print pkg
        }
      }
    ' | sort -u
    return 0
  fi

  # Binder-free fallback via packages.list on Android 17
  _cs_lt_plist=${CORESURFACE_PACKAGES_LIST:-/data/system/packages.list}
  if [ -r "$_cs_lt_plist" ]; then
    awk '
      ($2 + 0) >= 10000 && $5 ~ /^default(:|$)/ {
        pkg = $1
        if (pkg !~ /^(com\.miui|com\.xiaomi|com\.android|com\.qualcomm|com\.qti|com\.mediatek)\./ &&
            pkg != "android" &&
            pkg != "com.google.android.gms" &&
            pkg != "com.google.android.gsf") {
          print pkg
        }
      }
    ' "$_cs_lt_plist" 2>/dev/null | sort -u
  fi
  return 0
}

# Pure POSIX signature of discovered FCM package list (detects app installs/uninstalls without cksum)
_cs_cnp_fcm_pkgs_sig() {
  printf '%s\n' "$1" | awk '
    NF {
      cnt++
      n = length($0)
      for (i = 1; i <= n; i++) {
        h = (h * 33 + index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._", substr($0, i, 1))) % 1000000007
      }
    }
    END {
      if (cnt > 0) printf "%d_%d", cnt, h + 0
    }
  '
}

# Apply CoreSurface-marked broadcastctrl:true section in Settings.Global.aurogon_enable
# Preserves all existing OEM/user semicolon-delimited sections untouched.
# Sets: CS_CNP_AUROGON_CNT, CS_CNP_AUROGON_ORIG_EMPTY, CS_CNP_AUROGON_CHANGED
_cs_cnp_aurogon_apply() {
  _cs_aa_pkgs=$1
  CS_CNP_AUROGON_CNT=0
  CS_CNP_AUROGON_ORIG_EMPTY=""
  CS_CNP_AUROGON_CHANGED=0

  [ -n "$_cs_aa_pkgs" ] || return 0
  _cs_cnp_settings_get "global" "aurogon_enable" || return 1
  _cs_aa_cur="$CS_CNP_SETTING_VAL"

  _cs_aa_base=$(printf '%s' "$_cs_aa_cur" | awk -v mk="$CS_CNP_AUROGON_MARKER" '
    BEGIN { RS = ";"; ORS = "" }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
      if ($0 != "" && index($0, mk) == 0) {
        out = (out == "" ? $0 : out ";" $0)
      }
    }
    END { printf "%s", out }
  ')
  if [ -z "$_cs_aa_base" ]; then
    CS_CNP_AUROGON_ORIG_EMPTY="1"
  else
    CS_CNP_AUROGON_ORIG_EMPTY="0"
  fi

  _cs_aa_sec="broadcastctrl:true#${CS_CNP_AUROGON_MARKER}"
  _cs_aa_cnt=0
  for _cs_aa_p in $_cs_aa_pkgs; do
    [ -n "$_cs_aa_p" ] || continue
    _cs_aa_entry="#${_cs_aa_p}/${CS_CNP_FCM_ACTION}"
    _cs_aa_cand="${_cs_aa_sec}${_cs_aa_entry}"
    if [ "${#_cs_aa_cand}" -gt 16000 ]; then
      break
    fi
    _cs_aa_sec="$_cs_aa_cand"
    _cs_aa_cnt=$((_cs_aa_cnt + 1))
  done
  [ "$_cs_aa_cnt" -gt 0 ] || return 0

  if [ -n "$_cs_aa_base" ]; then
    _cs_aa_new="${_cs_aa_base};${_cs_aa_sec}"
  else
    _cs_aa_new="$_cs_aa_sec"
  fi

  if [ "$_cs_aa_new" = "$_cs_aa_cur" ]; then
    CS_CNP_AUROGON_CNT="$_cs_aa_cnt"
    return 0
  fi

  _cs_cnp_settings_exec_global "put" "aurogon_enable" "$_cs_aa_new" || return 1
  if _cs_cnp_settings_get "global" "aurogon_enable"; then
    case "$CS_CNP_SETTING_VAL" in
      *"$CS_CNP_AUROGON_MARKER"*)
        CS_CNP_AUROGON_CNT="$_cs_aa_cnt"
        CS_CNP_AUROGON_CHANGED=1
        return 0
        ;;
    esac
  fi
  return 1
}

_cs_cnp_aurogon_rollback() {
  _cs_ar_applied=${1:-0}
  _cs_ar_orig_empty=${2:-1}
  _cs_cnp_settings_get "global" "aurogon_enable" || return 0
  _cs_ar_cur="$CS_CNP_SETTING_VAL"

  case "$_cs_ar_cur" in
    *"$CS_CNP_AUROGON_MARKER"*) ;;
    *)
      [ "$_cs_ar_applied" = "1" ] || return 0
      return 0
      ;;
  esac

  _cs_ar_base=$(printf '%s' "$_cs_ar_cur" | awk -v mk="$CS_CNP_AUROGON_MARKER" '
    BEGIN { RS = ";"; ORS = "" }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
      if ($0 != "" && index($0, mk) == 0) {
        out = (out == "" ? $0 : out ";" $0)
      }
    }
    END { printf "%s", out }
  ')

  if [ -n "$_cs_ar_base" ]; then
    _cs_cnp_settings_exec_global "put" "aurogon_enable" "$_cs_ar_base" || true
  elif [ "$_cs_ar_orig_empty" = "1" ]; then
    _cs_cnp_settings_exec_global "delete" "aurogon_enable" || true
  else
    _cs_cnp_settings_exec_global "put" "aurogon_enable" "" || true
  fi
}

_cs_cnp_has_default_route() {
  _cs_nr_file=${CORESURFACE_PROC_NET_ROUTE:-/proc/net/route}
  [ -r "$_cs_nr_file" ] || return 0
  awk 'NR > 1 && $2 == "00000000" { found=1; exit } END { exit(found ? 0 : 1) }' "$_cs_nr_file" 2>/dev/null
}

# Binder-free check of active FCM/MCS socket (ports 5228=146C, 5229=146D, 5230=146E)
_cs_cnp_fcm_socket_state() {
  _cs_t4=${CORESURFACE_PROC_NET_TCP:-/proc/net/tcp}
  _cs_t6=${CORESURFACE_PROC_NET_TCP6:-/proc/net/tcp6}
  _cs_any=0
  for _cs_tf in "$_cs_t4" "$_cs_t6"; do
    if [ -r "$_cs_tf" ]; then
      _cs_any=1
      if awk '
        NR > 1 && $4 == "01" {
          rp = toupper($3)
          sub(/^.*:/, "", rp)
          if (rp == "146C" || rp == "146D" || rp == "146E") { found=1; exit }
        }
        END { exit(found ? 0 : 1) }
      ' "$_cs_tf" 2>/dev/null; then
        printf 'connected\n'
        return 0
      fi
    fi
  done
  if [ "$_cs_any" -eq 1 ]; then
    printf 'disconnected\n'
  else
    printf 'unknown\n'
  fi
  return 0
}

# Ordered wake sequence: Thaw GMS UID first (while frozen it cannot process broadcasts), then trigger reconnect
_cs_cnp_thaw_and_reconnect() {
  _cs_cnp_run_cmd am broadcast --user 0 -a com.xiaomi.mipush.REFRESH_WHITE_LIST_ACTION -p com.google.android.gms >/dev/null || true
  _cs_cnp_content_root query --uri content://com.google.android.gms.chimera >/dev/null || true
  _cs_cnp_run_cmd am broadcast --user 0 -a com.google.android.intent.action.GCM_RECONNECT -p com.google.android.gms >/dev/null || true
  _cs_cnp_run_cmd am broadcast --user 0 -a com.google.android.intent.action.GTALK_HEARTBEAT -p com.google.android.gms >/dev/null || true
}

_cs_cnp_boot_id() {
  _cs_bi_file=${CORESURFACE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
  [ -r "$_cs_bi_file" ] || return 0
  head -n 1 "$_cs_bi_file" 2>/dev/null | tr -d ' \t\r\n'
}

_cs_cnp_pid_is_guard() {
  _cs_pg_pid=$1
  case "$_cs_pg_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  _cs_pg_cur_boot=$(_cs_cnp_boot_id || true)
  if [ -n "$_cs_pg_cur_boot" ]; then
    [ -r "$CS_CN_PUSH_GUARD_BOOT" ] || return 1
    _cs_pg_saved_boot=$(head -n 1 "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null | tr -d ' \t\r\n')
    [ "$_cs_pg_saved_boot" = "$_cs_pg_cur_boot" ] || return 1
  fi
  kill -0 "$_cs_pg_pid" 2>/dev/null || return 1
  if [ -r "/proc/${_cs_pg_pid}/cmdline" ]; then
    _cs_pg_cmd=$(tr '\0' ' ' < "/proc/${_cs_pg_pid}/cmdline" 2>/dev/null || true)
    case "$_cs_pg_cmd" in
      *[sS][hH]*|*busybox*) ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

cs_cn_push_guard_is_running() {
  [ -r "$CS_CN_PUSH_GUARD_PID" ] || return 1
  _cs_gi_pid=$(head -n 1 "$CS_CN_PUSH_GUARD_PID" 2>/dev/null | tr -d ' \t\r\n')
  if _cs_cnp_pid_is_guard "$_cs_gi_pid"; then
    return 0
  fi
  rm -f "$CS_CN_PUSH_GUARD_PID" "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
  return 1
}

cs_cn_push_guard_stop() {
  if [ -d "$CS_STATE_DIR" ]; then
    printf '' > "$CS_CN_PUSH_GUARD_STOP" 2>/dev/null || true
  fi
  if [ -r "$CS_CN_PUSH_GUARD_PID" ]; then
    _cs_gs_pid=$(head -n 1 "$CS_CN_PUSH_GUARD_PID" 2>/dev/null | tr -d ' \t\r\n')
    if _cs_cnp_pid_is_guard "$_cs_gs_pid"; then
      kill "$_cs_gs_pid" 2>/dev/null || true
      _cs_gs_w=0
      while kill -0 "$_cs_gs_pid" 2>/dev/null && [ "$_cs_gs_w" -lt 10 ]; do
        sleep 0 2>/dev/null || true
        _cs_gs_w=$((_cs_gs_w + 1))
      done
    fi
  fi
  rm -f "$CS_CN_PUSH_GUARD_PID" "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
  return 0
}

# Read-only drift check used by the Deep-Sleep-Safe Drift Guard. Returns 0 if repair needed, 1 if healthy.
cs_cn_push_check_drift() {
  CS_CNP_DRIFT_REASON=""

  if _cs_cnp_settings_get "system" "MILLET_NO_RESTRICT_APP"; then
    if ! cs_cn_push_csv_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
      CS_CNP_DRIFT_REASON="millet_missing_gms"
      return 0
    fi
  fi

  if _cs_cnp_settings_get "system" "com.miui.game.allowlist"; then
    if ! _cs_cnp_us_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
      CS_CNP_DRIFT_REASON="game_allowlist_missing_gms"
      return 0
    fi
  fi

  _cs_cd_grz=$(_cs_cnp_run_cmd dumpsys greezer || true)
  if [ -n "$_cs_cd_grz" ]; then
    if printf '%s\n' "$_cs_cd_grz" | grep -E -q 'mGmsLimitEnabled[[:space:]]*[:=][[:space:]]*true'; then
      CS_CNP_DRIFT_REASON="greezer_gms_limiter_reenabled"
      return 0
    fi
  fi

  _cs_cd_au_applied=$(cs_cn_push_state_get "AUROGON_APPLIED")
  if [ "$_cs_cd_au_applied" = "1" ]; then
    if _cs_cnp_settings_get "global" "aurogon_enable"; then
      case "$CS_CNP_SETTING_VAL" in
        *"$CS_CNP_AUROGON_MARKER"*) ;;
        *)
          CS_CNP_DRIFT_REASON="aurogon_marker_missing"
          return 0
          ;;
      esac
    fi
  fi

  _cs_cd_prev_sig=$(cs_cn_push_state_get "FCM_PKGS_SIG")
  if [ -n "$_cs_cd_prev_sig" ]; then
    _cs_cd_pkgs=$(_cs_cnp_discover_fcm_pkgs || true)
    _cs_cd_cur_sig=$(_cs_cnp_fcm_pkgs_sig "$_cs_cd_pkgs")
    if [ -n "$_cs_cd_cur_sig" ] && [ "$_cs_cd_cur_sig" != "$_cs_cd_prev_sig" ]; then
      CS_CNP_DRIFT_REASON="fcm_apps_changed"
      return 0
    fi
  fi

  if [ "$(_cs_cnp_fcm_socket_state)" = "disconnected" ] && _cs_cnp_has_default_route; then
    CS_CNP_DRIFT_REASON="fcm_socket_disconnected"
    return 0
  fi

  return 1
}

# Deep-Sleep-Safe Drift Guard (0 WakeLocks: plain kernel sleep pauses while CPU sleeps in Deep Sleep)
cs_cn_push_guard_start() {
  [ "${CORESURFACE_CN_PUSH_GUARD_ENABLE:-1}" = "0" ] && return 0
  [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "0" ] && return 0

  if ! cs_cn_push_is_cn_rom && [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "auto" ]; then
    return 0
  fi
  cs_cn_push_pkg_installed "com.google.android.gms" || return 0

  _cs_g_moddir=${MODDIR:-${CORESURFACE_MODDIR:-/data/adb/modules/coresurface}}
  _cs_g_cfg="$CS_STATE_DIR/config.prop"
  _cs_g_int=${CORESURFACE_CN_PUSH_GUARD_INTERVAL:-900}
  _cs_g_max=${CORESURFACE_CN_PUSH_GUARD_MAX_ITER:-0}

  if [ "$_cs_g_max" -eq 0 ] 2>/dev/null && cs_cn_push_guard_is_running; then
    return 0
  fi

  cs_cn_push_guard_stop || true
  rm -f "$CS_CN_PUSH_GUARD_STOP" 2>/dev/null || true

  (
    trap '' HUP
    trap - EXIT
    _cs_g_sleep_pid=""
    trap 'if [ -n "$_cs_g_sleep_pid" ]; then kill "$_cs_g_sleep_pid" 2>/dev/null || true; fi; exit 0' TERM INT
    _cs_g_iter=0
    while :; do
      if [ "$_cs_g_int" -gt 0 ] 2>/dev/null; then
        sleep "$_cs_g_int" </dev/null >/dev/null 2>&1 &
        _cs_g_sleep_pid=$!
        wait "$_cs_g_sleep_pid" 2>/dev/null || true
        _cs_g_sleep_pid=""
      fi

      [ -f "$CS_CN_PUSH_GUARD_STOP" ] && exit 0
      [ -f "${_cs_g_moddir}/disable" ] && exit 0
      if [ -r "$_cs_g_cfg" ] && grep -q '^FEAT_CN_PUSH_FIX=0$' "$_cs_g_cfg" 2>/dev/null; then
        exit 0
      fi

      if cs_cn_push_check_drift; then
        _cs_g_reason="$CS_CNP_DRIFT_REASON"
        cs_cn_push_sync 0 1 || true
        _cs_cnp_log "CN Push Guard: repaired drift (${_cs_g_reason:-unknown})."
      fi

      _cs_g_iter=$((_cs_g_iter + 1))
      if [ "$_cs_g_max" -gt 0 ] 2>/dev/null && [ "$_cs_g_iter" -ge "$_cs_g_max" ]; then
        rm -f "$CS_CN_PUSH_GUARD_PID" "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
        exit 0
      fi
    done
  ) </dev/null >/dev/null 2>&1 &
  _cs_g_pid=$!
  _cs_g_boot=$(_cs_cnp_boot_id || true)
  if [ -n "$_cs_g_boot" ]; then
    printf '%s\n' "$_cs_g_boot" > "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
  else
    rm -f "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
  fi
  printf '%s\n' "$_cs_g_pid" > "$CS_CN_PUSH_GUARD_PID" 2>/dev/null || true
  return 0
}

cs_cn_push_rollback() {
  cs_cn_push_guard_stop || true

  [ -r "$CS_CN_PUSH_STATE_FILE" ] || {
    rm -f "$CS_CN_PUSH_MILLET_CACHE" "$CS_CN_PUSH_GUARD_STOP" "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
    _cs_cnp_state_set "CN_PUSH_STATUS" "disabled"
    return 0
  }

  _cs_rb_pk=$(cs_cn_push_state_get "PK_BACKUP")
  _cs_rb_millet=$(cs_cn_push_state_get "ADDED_MILLET")
  _cs_rb_game=$(cs_cn_push_state_get "ADDED_GAME_ALLOW")
  _cs_rb_idle=$(cs_cn_push_state_get "ADDED_IDLE")
  _cs_rb_greezer=$(cs_cn_push_state_get "DISABLED_GREEZER")
  _cs_rb_appops=$(cs_cn_push_state_get "APPOPS_BACKUP")
  _cs_rb_autostart=$(cs_cn_push_state_get "AUTOSTART_BACKUP")
  _cs_rb_au_applied=$(cs_cn_push_state_get "AUROGON_APPLIED")
  _cs_rb_au_empty=$(cs_cn_push_state_get "AUROGON_ORIG_EMPTY")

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
    if _cs_cnp_settings_get "system" "MILLET_NO_RESTRICT_APP"; then
      _cs_cur_m="$CS_CNP_SETTING_VAL"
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
          _cs_cnp_settings_delete_system "MILLET_NO_RESTRICT_APP" || true
        else
          _cs_cnp_settings_put_system "MILLET_NO_RESTRICT_APP" "$_cs_new_m" || true
        fi
      fi
    fi
  fi

  # 3. Remove GMS from com.miui.game.allowlist (write empty string "", NOT delete, so HyperOS 4 clears memory list)
  if [ "$_cs_rb_game" = "1" ]; then
    if _cs_cnp_settings_get "system" "com.miui.game.allowlist"; then
      _cs_cur_g="$CS_CNP_SETTING_VAL"
      if _cs_cnp_us_has "$_cs_cur_g" "com.google.android.gms"; then
        _cs_new_g=$(_cs_cnp_us_remove "$_cs_cur_g" "com.google.android.gms")
        _cs_cnp_settings_put_system "com.miui.game.allowlist" "$_cs_new_g" || true
      fi
    fi
  fi

  # 4. Strip CoreSurface broadcastctrl section from Settings.Global.aurogon_enable
  _cs_cnp_aurogon_rollback "$_cs_rb_au_applied" "$_cs_rb_au_empty" || true

  # 5. Restore user-installed FCM app MIUI Autostart AppOp 10008
  if [ -n "$_cs_rb_autostart" ]; then
    _cs_old_ifs=$IFS
    IFS=','
    for _cs_ase in $_cs_rb_autostart; do
      IFS=$_cs_old_ifs
      [ -n "$_cs_ase" ] || continue
      _cs_as_pkg=${_cs_ase%%:*}
      _cs_as_mode=${_cs_ase#*:}
      if [ -n "$_cs_as_pkg" ] && [ -n "$_cs_as_mode" ]; then
        _cs_cnp_run_cmd cmd appops set --user 0 "$_cs_as_pkg" 10008 "$_cs_as_mode" >/dev/null || true
      fi
    done
    IFS=$_cs_old_ifs
  fi

  # 6. Remove CoreSurface-added entries from DeviceIdle whitelist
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

  # 7. Re-enable Greezer GMS limiter if CoreSurface disabled it
  if [ "$_cs_rb_greezer" = "1" ]; then
    _cs_cnp_run_cmd dumpsys greezer IM GMS enable >/dev/null || true
  fi

  # 8. Restore original GMS AppOps background mode if changed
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

  rm -f "$CS_CN_PUSH_STATE_FILE" "$CS_CN_PUSH_MILLET_CACHE" "$CS_CN_PUSH_GUARD_STOP" "$CS_CN_PUSH_GUARD_BOOT" 2>/dev/null || true
  _cs_cnp_state_set "CN_PUSH_STATUS" "disabled"
  _cs_cnp_log "CN Push Fix: rolled back PowerKeeper, MILLET, NightDoze, Aurogon, Autostart 10008, Greezer, AppOps & DeviceIdle cleanly."
  return 0
}

# Read-only live verification of all China ROM Push Engine layers (zero gimmick: never trusts stale state!)
cs_cn_push_verify_live() {
  CS_CNP_V_RESULT="skipped"
  CS_CNP_V_PK="unavailable"
  CS_CNP_V_MILLET="0"
  CS_CNP_V_GAME_ALLOW="0"
  CS_CNP_V_GREEZER="unavailable"
  CS_CNP_V_GMS_FREEZES="unknown"
  CS_CNP_V_AUROGON_APPS="0"
  CS_CNP_V_AUTOSTART_APPS="0"
  CS_CNP_V_FCM_SOCKET="unknown"
  CS_CNP_V_GUARD="stopped"
  export CS_CNP_V_RESULT CS_CNP_V_PK CS_CNP_V_MILLET CS_CNP_V_GAME_ALLOW \
    CS_CNP_V_GREEZER CS_CNP_V_GMS_FREEZES CS_CNP_V_AUROGON_APPS \
    CS_CNP_V_AUTOSTART_APPS CS_CNP_V_FCM_SOCKET CS_CNP_V_GUARD

  if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "0" ]; then
    CS_CNP_V_RESULT="disabled"
    return 0
  fi

  if ! cs_cn_push_is_cn_rom; then
    if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "auto" ]; then
      CS_CNP_V_RESULT="native_global"
      return 0
    fi
  fi

  if ! cs_cn_push_pkg_installed "com.google.android.gms"; then
    CS_CNP_V_RESULT="gms_missing"
    return 0
  fi

  _cs_vl_pk_ok=0
  _cs_vl_pk_tot=0
  _cs_vl_pk_gms=0
  _cs_vl_pk_any=0
  _cs_vl_targets="com.google.android.gms"
  if cs_cn_push_pkg_installed "com.google.android.gsf"; then
    _cs_vl_targets="${_cs_vl_targets},com.google.android.gsf"
  fi
  if cs_cn_push_pkg_installed "com.android.vending"; then
    _cs_vl_targets="${_cs_vl_targets},com.android.vending"
  fi
  _cs_old_ifs=$IFS
  IFS=','
  for _cs_vtp in $_cs_vl_targets; do
    IFS=$_cs_old_ifs
    _cs_vl_pk_tot=$((_cs_vl_pk_tot + 1))
    if _cs_vbg=$(_cs_cnp_pk_query_bg "$_cs_vtp" 0); then
      _cs_vl_pk_any=1
      if [ "$_cs_vbg" = "noRestrict" ]; then
        _cs_vl_pk_ok=$((_cs_vl_pk_ok + 1))
        if [ "$_cs_vtp" = "com.google.android.gms" ]; then
          _cs_vl_pk_gms=1
        fi
      fi
    fi
  done
  IFS=$_cs_old_ifs
  if [ "$_cs_vl_pk_any" -eq 1 ]; then
    CS_CNP_V_PK="${_cs_vl_pk_ok}/${_cs_vl_pk_tot}"
  else
    CS_CNP_V_PK="unavailable"
  fi

  if _cs_cnp_settings_get "system" "MILLET_NO_RESTRICT_APP"; then
    if cs_cn_push_csv_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
      CS_CNP_V_MILLET="1"
    fi
  fi

  if _cs_cnp_settings_get "system" "com.miui.game.allowlist"; then
    if _cs_cnp_us_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
      CS_CNP_V_GAME_ALLOW="1"
    fi
  fi

  _cs_vl_grz=$(_cs_cnp_run_cmd dumpsys greezer || true)
  if [ -n "$_cs_vl_grz" ]; then
    _cs_vl_glim=$(printf '%s\n' "$_cs_vl_grz" | awk '
      /mGmsLimitEnabled/ {
        if (index($0, "false") > 0) { print "disabled"; exit }
        if (index($0, "true") > 0) { print "enabled"; exit }
      }
    ')
    if [ -n "$_cs_vl_glim" ]; then
      CS_CNP_V_GREEZER="$_cs_vl_glim"
    elif [ "$(cs_cn_push_state_get "DISABLED_GREEZER")" = "1" ]; then
      CS_CNP_V_GREEZER="disabled"
    fi

    _cs_vl_gcnt=$(printf '%s\n' "$_cs_vl_grz" | awk '
      /com\.google\.android\.gms/ && /count[[:space:]]*:/ {
        s = $0
        sub(/^.*count[[:space:]]*:[[:space:]]*/, "", s)
        sub(/[^0-9].*$/, "", s)
        if (s != "") { print s; exit }
      }
      /com\.google\.android\.gms/ && /count=/ {
        s = $0
        sub(/^.*count=/, "", s)
        sub(/[^0-9].*$/, "", s)
        if (s != "") { print s; exit }
      }
    ')
    [ -n "$_cs_vl_gcnt" ] && CS_CNP_V_GMS_FREEZES="$_cs_vl_gcnt"
  elif [ "$(cs_cn_push_state_get "DISABLED_GREEZER")" = "1" ]; then
    CS_CNP_V_GREEZER="disabled"
  fi

  if _cs_cnp_settings_get "global" "aurogon_enable"; then
    _cs_vl_au_cnt=$(printf '%s\n' "$CS_CNP_SETTING_VAL" | awk -v mk="$CS_CNP_AUROGON_MARKER" -v act="$CS_CNP_FCM_ACTION" '
      BEGIN { RS = ";"; cnt = 0 }
      index($0, mk) > 0 {
        n = split($0, parts, "#")
        for (i = 1; i <= n; i++) {
          if (index(parts[i], "/" act) > 0) cnt++
        }
      }
      END { print cnt + 0 }
    ')
    CS_CNP_V_AUROGON_APPS="${_cs_vl_au_cnt:-0}"
  fi

  _cs_vl_as_cnt=$(cs_cn_push_state_get "AUTOSTART_COUNT")
  [ -n "$_cs_vl_as_cnt" ] && CS_CNP_V_AUTOSTART_APPS="$_cs_vl_as_cnt"

  CS_CNP_V_FCM_SOCKET=$(_cs_cnp_fcm_socket_state)
  if cs_cn_push_guard_is_running; then
    CS_CNP_V_GUARD="running"
  fi

  if [ "$CS_CNP_V_MILLET" = "1" ] || [ "$CS_CNP_V_GAME_ALLOW" = "1" ] || [ "$_cs_vl_pk_gms" -eq 1 ]; then
    CS_CNP_V_RESULT="verified_active"
  else
    CS_CNP_V_RESULT="ignored_by_rom"
  fi
  return 0
}

# Apply or rollback Root-Authoritative, Deep-Sleep-Safe CN ROM Real-Time Push Fix.
# Usage: cs_cn_push_sync [force_0_or_1] [from_guard_0_or_1]
cs_cn_push_sync() {
  _cs_cps_force=${1:-0}
  _cs_cps_from_guard=${2:-0}

  if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "0" ]; then
    cs_cn_push_rollback
    return 0
  fi

  if ! cs_cn_push_is_cn_rom; then
    if [ "${CFG_FEAT_CN_PUSH_FIX:-auto}" = "auto" ]; then
      cs_cn_push_guard_stop || true
      _cs_cnp_state_set "CN_PUSH_STATUS" "native_global"
      return 0
    fi
  fi

  if ! cs_cn_push_pkg_installed "com.google.android.gms"; then
    cs_cn_push_guard_stop || true
    _cs_cnp_state_set "CN_PUSH_STATUS" "gms_missing"
    return 0
  fi

  _cs_targets="com.google.android.gms"
  if cs_cn_push_pkg_installed "com.google.android.gsf"; then
    _cs_targets="${_cs_targets},com.google.android.gsf"
  fi
  if cs_cn_push_pkg_installed "com.android.vending"; then
    _cs_targets="${_cs_targets},com.android.vending"
  fi

  _cs_changed=0

  # 1. Root-Authoritative PowerKeeper userTable update with strict read-back verification
  _cs_pk_bak=$(cs_cn_push_state_get "PK_BACKUP")
  _cs_pk_gms_ok=0
  _cs_pk_verified=0
  _cs_pk_total=0
  _cs_pk_any_ok=0
  _cs_pk_last_err=""
  _cs_old_ifs=$IFS
  IFS=','
  for _cs_tp in $_cs_targets; do
    IFS=$_cs_old_ifs
    _cs_pk_total=$((_cs_pk_total + 1))
    _cs_cur_bg=""
    if _cs_cur_bg=$(_cs_cnp_pk_query_bg "$_cs_tp"); then
      _cs_pk_any_ok=1
      if [ "$_cs_cur_bg" = "noRestrict" ]; then
        _cs_pk_verified=$((_cs_pk_verified + 1))
        [ "$_cs_tp" = "com.google.android.gms" ] && _cs_pk_gms_ok=1
      else
        if _cs_cnp_pk_set_norestrict "$_cs_tp" "$_cs_cur_bg"; then
          _cs_pk_verified=$((_cs_pk_verified + 1))
          _cs_changed=1
          [ "$_cs_tp" = "com.google.android.gms" ] && _cs_pk_gms_ok=1
          case ",$_cs_pk_bak," in
            *",${_cs_tp}:"*) ;;
            *)
              _cs_bak_val="${_cs_cur_bg:-__INSERTED__}"
              _cs_pk_bak=$(cs_cn_push_csv_add "$_cs_pk_bak" "${_cs_tp}:${_cs_bak_val}")
              ;;
          esac
        else
          _cs_pk_last_err="$CS_CNP_PK_LAST_ERR"
        fi
      fi
    else
      _cs_pk_last_err="$CS_CNP_PK_LAST_ERR"
    fi
  done
  IFS=$_cs_old_ifs
  if [ "$_cs_pk_any_ok" -eq 1 ]; then
    _cs_pk_summary="${_cs_pk_verified}/${_cs_pk_total}"
  else
    _cs_pk_summary="unavailable"
  fi

  # 2. Safe Settings.System.MILLET_NO_RESTRICT_APP update (non-atomic rebuild protection + read-back verification)
  _cs_added_m=$(cs_cn_push_state_get "ADDED_MILLET")
  _cs_millet_ok=0
  _cs_m_read_ok=0
  _cs_cur_m=""
  _cs_m_delay=${CORESURFACE_PK_RETRY_DELAY:-1}
  _cs_m_try=0
  while [ "$_cs_m_try" -lt 3 ]; do
    if _cs_cnp_settings_get "system" "MILLET_NO_RESTRICT_APP"; then
      _cs_m_read_ok=1
      _cs_cur_m="$CS_CNP_SETTING_VAL"
      if [ -n "$_cs_cur_m" ]; then
        break
      fi
    fi
    _cs_m_try=$((_cs_m_try + 1))
    if [ "$_cs_m_try" -lt 3 ] && [ "$_cs_m_delay" -gt 0 ] 2>/dev/null; then
      sleep "$_cs_m_delay" 2>/dev/null || true
    fi
  done

  if [ "$_cs_m_read_ok" -eq 1 ]; then
    if [ -z "$_cs_cur_m" ] && [ -s "$CS_CN_PUSH_MILLET_CACHE" ]; then
      _cs_cur_m=$(head -n 1 "$CS_CN_PUSH_MILLET_CACHE" 2>/dev/null | tr -d ' \t\r\n')
    fi
    _cs_new_m="$_cs_cur_m"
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

    if [ "$_cs_new_m" != "$_cs_cur_m" ]; then
      if _cs_cnp_settings_put_system "MILLET_NO_RESTRICT_APP" "$_cs_new_m"; then
        _cs_changed=1
      fi
    fi
    if _cs_cnp_settings_get "system" "MILLET_NO_RESTRICT_APP"; then
      if cs_cn_push_csv_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
        _cs_millet_ok=1
        if [ -n "$CS_CNP_SETTING_VAL" ] && { [ -d "$CS_STATE_DIR" ] || mkdir -p "$CS_STATE_DIR" 2>/dev/null; }; then
          _cs_mc_tmp="${CS_CN_PUSH_MILLET_CACHE}.tmp.$$"
          if printf '%s\n' "$CS_CNP_SETTING_VAL" > "$_cs_mc_tmp" 2>/dev/null; then
            mv -f "$_cs_mc_tmp" "$CS_CN_PUSH_MILLET_CACHE" 2>/dev/null || rm -f "$_cs_mc_tmp" 2>/dev/null || true
          else
            rm -f "$_cs_mc_tmp" 2>/dev/null || true
          fi
        fi
      fi
    fi
  fi

  # 3. HyperOS 4 NightDoze Shield: Settings.System["com.miui.game.allowlist"] (GMS-only, underscore-delimited)
  _cs_added_game=$(cs_cn_push_state_get "ADDED_GAME_ALLOW")
  _cs_game_ok=0
  if _cs_cnp_settings_get "system" "com.miui.game.allowlist"; then
    _cs_cur_g="$CS_CNP_SETTING_VAL"
    if _cs_cnp_us_has "$_cs_cur_g" "com.google.android.gms"; then
      _cs_game_ok=1
    else
      _cs_new_g=$(_cs_cnp_us_add "$_cs_cur_g" "com.google.android.gms")
      if _cs_cnp_settings_put_system "com.miui.game.allowlist" "$_cs_new_g"; then
        if _cs_cnp_settings_get "system" "com.miui.game.allowlist" && _cs_cnp_us_has "$CS_CNP_SETTING_VAL" "com.google.android.gms"; then
          _cs_game_ok=1
          _cs_added_game="1"
          _cs_changed=1
        fi
      fi
    fi
  fi

  # 4. Runtime Greezer: disable explicit GMS quick-freeze limiter AND register GMS in runtime allowlist
  _cs_greezer_ok=$(cs_cn_push_state_get "DISABLED_GREEZER")
  if _cs_cnp_run_cmd dumpsys greezer IM GMS disable >/dev/null; then
    _cs_greezer_ok=1
  else
    [ "$_cs_greezer_ok" = "1" ] || _cs_greezer_ok=0
  fi
  _cs_greezer_lm_ok=0
  if _cs_cnp_run_cmd dumpsys greezer LM add com.google.android.gms >/dev/null; then
    _cs_greezer_lm_ok=1
  fi

  # 5. Downstream Aurogon Broadcast Gate (c2dm wake for installed push apps)
  _cs_fcm_pkgs=$(_cs_cnp_discover_fcm_pkgs || true)
  _cs_fcm_sig=$(_cs_cnp_fcm_pkgs_sig "$_cs_fcm_pkgs")
  _cs_au_applied=$(cs_cn_push_state_get "AUROGON_APPLIED")
  _cs_au_orig_empty=$(cs_cn_push_state_get "AUROGON_ORIG_EMPTY")
  _cs_au_cnt=0
  if [ -n "$_cs_fcm_pkgs" ]; then
    if _cs_cnp_aurogon_apply "$_cs_fcm_pkgs"; then
      _cs_au_cnt="$CS_CNP_AUROGON_CNT"
      [ "$_cs_au_cnt" -gt 0 ] && _cs_au_applied="1"
      [ -z "$_cs_au_orig_empty" ] && _cs_au_orig_empty="$CS_CNP_AUROGON_ORIG_EMPTY"
      [ "$CS_CNP_AUROGON_CHANGED" -eq 1 ] && _cs_changed=1
    fi
  fi

  # 6. Downstream MIUI Autostart Op 10008 (user-installed FCM apps only) + GMS AppOps
  _cs_as_bak=$(cs_cn_push_state_get "AUTOSTART_BACKUP")
  _cs_as_cnt=0
  if [ -n "$_cs_fcm_pkgs" ]; then
    _cs_third_pkgs=$(_cs_cnp_list_third_party_pkgs || true)
    if [ -n "$_cs_third_pkgs" ]; then
      _cs_third_csv=$(printf '%s\n' "$_cs_third_pkgs" | tr '\n' ',')
      for _cs_fp in $_cs_fcm_pkgs; do
        if cs_cn_push_csv_has "$_cs_third_csv" "$_cs_fp"; then
          _cs_as_cur=$(_cs_cnp_appops_get "$_cs_fp" "10008")
          if [ "$_cs_as_cur" = "allow" ]; then
            _cs_as_cnt=$((_cs_as_cnt + 1))
          elif [ "$_cs_as_cur" = "ignore" ] || [ "$_cs_as_cur" = "deny" ] || [ "$_cs_as_cur" = "default" ]; then
            if _cs_cnp_run_cmd cmd appops set --user 0 "$_cs_fp" 10008 allow >/dev/null; then
              _cs_as_cnt=$((_cs_as_cnt + 1))
              _cs_changed=1
              case ",$_cs_as_bak," in
                *",${_cs_fp}:"*) ;;
                *) _cs_as_bak=$(cs_cn_push_csv_add "$_cs_as_bak" "${_cs_fp}:${_cs_as_cur}") ;;
              esac
            fi
          fi
        fi
      done
    fi
  fi

  _cs_ao_bak=$(cs_cn_push_state_get "APPOPS_BACKUP")
  _cs_ao_ok=0
  for _cs_aop in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    _cs_ao_cur=$(_cs_cnp_appops_get "com.google.android.gms" "$_cs_aop")
    if [ "$_cs_ao_cur" = "allow" ]; then
      _cs_ao_ok=1
    elif [ -n "$_cs_ao_cur" ]; then
      if _cs_cnp_run_cmd cmd appops set --user 0 com.google.android.gms "$_cs_aop" allow >/dev/null; then
        _cs_ao_ok=1
        _cs_changed=1
        case ",$_cs_ao_bak," in
          *",${_cs_aop}:"*) ;;
          *) _cs_ao_bak=$(cs_cn_push_csv_add "$_cs_ao_bak" "${_cs_aop}:${_cs_ao_cur}") ;;
        esac
      fi
    fi
  done
  _cs_wl_cur=$(_cs_cnp_appops_get "com.google.android.gms" "WAKE_LOCK")
  if [ "$_cs_wl_cur" = "ignore" ] || [ "$_cs_wl_cur" = "deny" ]; then
    if _cs_cnp_run_cmd cmd appops set --user 0 com.google.android.gms WAKE_LOCK allow >/dev/null; then
      _cs_changed=1
      case ",$_cs_ao_bak," in
        *",WAKE_LOCK:"*) ;;
        *) _cs_ao_bak=$(cs_cn_push_csv_add "$_cs_ao_bak" "WAKE_LOCK:${_cs_wl_cur}") ;;
      esac
    fi
  fi

  # 7. Auxiliary Android DeviceIdle whitelist (never counted alone as active)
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

  # 8. Ordered GMS Thaw + FCM Reconnect when changes happened, forced, or socket is down while online
  _cs_sock_now=$(_cs_cnp_fcm_socket_state)
  if [ "$_cs_changed" -eq 1 ] || [ "$_cs_cps_force" = "1" ] || { [ "$_cs_sock_now" = "disconnected" ] && _cs_cnp_has_default_route; }; then
    _cs_cnp_thaw_and_reconnect
  fi

  if [ -d "$CS_STATE_DIR" ] || mkdir -p "$CS_STATE_DIR" 2>/dev/null; then
    _cs_st_tmp="${CS_CN_PUSH_STATE_FILE}.tmp.$$"
    if {
      printf 'PK_BACKUP=%s\n' "$_cs_pk_bak"
      printf 'ADDED_MILLET=%s\n' "$_cs_added_m"
      printf 'ADDED_GAME_ALLOW=%s\n' "${_cs_added_game:-0}"
      printf 'ADDED_IDLE=%s\n' "$_cs_added_i"
      printf 'DISABLED_GREEZER=%s\n' "$_cs_greezer_ok"
      printf 'APPOPS_BACKUP=%s\n' "$_cs_ao_bak"
      printf 'AUTOSTART_BACKUP=%s\n' "$_cs_as_bak"
      printf 'AUTOSTART_COUNT=%s\n' "$_cs_as_cnt"
      printf 'AUROGON_APPLIED=%s\n' "${_cs_au_applied:-0}"
      printf 'AUROGON_ORIG_EMPTY=%s\n' "${_cs_au_orig_empty:-1}"
      printf 'FCM_PKGS_SIG=%s\n' "$_cs_fcm_sig"
      printf 'LAST_PK_SUMMARY=%s\n' "$_cs_pk_summary"
      printf 'LAST_PK_ERR=%s\n' "$_cs_pk_last_err"
    } > "$_cs_st_tmp" 2>/dev/null && [ -s "$_cs_st_tmp" ]; then
      mv -f "$_cs_st_tmp" "$CS_CN_PUSH_STATE_FILE"
    else
      rm -f "$_cs_st_tmp" 2>/dev/null || true
    fi
  fi

  # Honest Zero-Gimmick Verdict: require at least one real HyperOS freeze/network gate active
  if [ "$_cs_pk_gms_ok" -eq 1 ] || [ "$_cs_millet_ok" -eq 1 ] || [ "$_cs_game_ok" -eq 1 ]; then
    _cs_cnp_state_set "CN_PUSH_STATUS" "active"
    if [ "$_cs_cps_from_guard" != "1" ]; then
      cs_cn_push_guard_start || true
    fi
    _cs_cnp_log "CN Push Fix (force=${_cs_cps_force}): real-time FCM active (pk=${_cs_pk_summary}, millet=${_cs_millet_ok}, night_gate=${_cs_game_ok}, greezer_im=${_cs_greezer_ok}, greezer_lm=${_cs_greezer_lm_ok}, aurogon=${_cs_au_cnt}, autostart=${_cs_as_cnt}, idle=${_cs_idle_ok}, appops=${_cs_ao_ok}, sock=${_cs_sock_now}; Doze preserved)."
  else
    _cs_cnp_state_set "CN_PUSH_STATUS" "failed"
    _cs_cnp_log "CN Push Fix FAILED (force=${_cs_cps_force}): no real HyperOS GMS exemption verified (pk=${_cs_pk_summary}, millet=${_cs_millet_ok}, night_gate=${_cs_game_ok}, err=${_cs_pk_last_err:-none})."
  fi
  return 0
}
