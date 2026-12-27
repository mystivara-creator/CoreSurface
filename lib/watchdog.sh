#!/system/bin/sh
# CoreSurface - Layer 3: Bootloop & SystemUI Health Watchdog
# Pure POSIX sh. Fail-closed on >= 2 consecutive failed boots.

CS_STATE_DIR=${CORESURFACE_STATE_DIR:-/data/adb/coresurface}
CS_STRIKE_FILE="$CS_STATE_DIR/boot_strikes"
CS_STATE_FILE="$CS_STATE_DIR/state.prop"
CS_LOG_FILE="$CS_STATE_DIR/coresurface.log"
CS_PROPS_AUDIT_FILE="$CS_STATE_DIR/applied_props.list"

cs_watchdog_init_dir() {
  mkdir -p "$CS_STATE_DIR" 2>/dev/null || return 1
}

cs_log() {
  cs_watchdog_init_dir || return 0
  _cs_ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'boot')
  printf '[%s] %s\n' "$_cs_ts" "$1" >> "$CS_LOG_FILE" 2>/dev/null || true
}

cs_log_trim() {
  [ -r "$CS_LOG_FILE" ] || return 0
  _cs_lsz=$(wc -c < "$CS_LOG_FILE" 2>/dev/null | tr -d ' \t\r\n')
  if [ -n "$_cs_lsz" ] && [ "$_cs_lsz" -gt 65536 ] 2>/dev/null; then
    _cs_ltmp="${CS_LOG_FILE}.tmp.$$"
    if tail -n 200 "$CS_LOG_FILE" > "$_cs_ltmp" 2>/dev/null; then
      mv -f "$_cs_ltmp" "$CS_LOG_FILE" 2>/dev/null || rm -f "$_cs_ltmp" 2>/dev/null || true
    else
      rm -f "$_cs_ltmp" 2>/dev/null || true
    fi
  fi
}

cs_atomic_write() {
  _cs_aw_target=$1
  _cs_aw_content=$2
  _cs_aw_tmp="${_cs_aw_target}.tmp.$$"
  if printf '%s\n' "$_cs_aw_content" > "$_cs_aw_tmp" 2>/dev/null; then
    mv -f "$_cs_aw_tmp" "$_cs_aw_target"
  else
    rm -f "$_cs_aw_tmp" 2>/dev/null || true
    return 1
  fi
}

cs_read_strikes() {
  _cs_val="0"
  if [ -r "$CS_STRIKE_FILE" ]; then
    _cs_raw=$(head -n 1 "$CS_STRIKE_FILE" 2>/dev/null | tr -d ' \t\r\n')
    case "$_cs_raw" in
      ''|*[!0-9]*) _cs_val="0" ;;
      *) _cs_val="$_cs_raw" ;;
    esac
  fi
  printf '%s\n' "$_cs_val"
}

cs_write_strikes() {
  cs_watchdog_init_dir || return 1
  cs_atomic_write "$CS_STRIKE_FILE" "$1"
}

cs_state_set() {
  _cs_sk=$1
  _cs_sv=$2
  cs_watchdog_init_dir || return 1
  _cs_tmp="$CS_STATE_FILE.tmp.$$"
  if [ -r "$CS_STATE_FILE" ]; then
    awk -F '=' -v k="$_cs_sk" '$1 != k { print $0 }' "$CS_STATE_FILE" > "$_cs_tmp" 2>/dev/null || : > "$_cs_tmp"
  else
    : > "$_cs_tmp"
  fi
  if printf '%s=%s\n' "$_cs_sk" "$_cs_sv" >> "$_cs_tmp" 2>/dev/null && [ -s "$_cs_tmp" ]; then
    mv -f "$_cs_tmp" "$CS_STATE_FILE"
  else
    rm -f "$_cs_tmp" 2>/dev/null || true
    return 1
  fi
}

# Batch atomic state update: writes multiple KEY=VAL pairs in 1 awk + 1 mv pass.
cs_state_set_batch() {
  cs_watchdog_init_dir || return 1
  _cs_btmp="$CS_STATE_FILE.tmp.$$"
  _cs_bkeys="|"
  for _cs_bkv in "$@"; do
    _cs_bk=${_cs_bkv%%=*}
    _cs_bkeys="${_cs_bkeys}${_cs_bk}|"
  done
  if [ -r "$CS_STATE_FILE" ]; then
    awk -F '=' -v ks="$_cs_bkeys" 'index(ks, "|" $1 "|") == 0 { print $0 }' "$CS_STATE_FILE" > "$_cs_btmp" 2>/dev/null || : > "$_cs_btmp"
  else
    : > "$_cs_btmp"
  fi
  _cs_bw_ok=1
  for _cs_bkv in "$@"; do
    printf '%s\n' "$_cs_bkv" >> "$_cs_btmp" 2>/dev/null || _cs_bw_ok=0
  done
  if [ "$_cs_bw_ok" -eq 1 ] && [ -s "$_cs_btmp" ]; then
    mv -f "$_cs_btmp" "$CS_STATE_FILE"
  else
    rm -f "$_cs_btmp" 2>/dev/null || true
    return 1
  fi
}

cs_state_get() {
  _cs_gk=$1
  if [ -r "$CS_STATE_FILE" ]; then
    awk -F '=' -v k="$_cs_gk" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$CS_STATE_FILE" 2>/dev/null || true
  fi
}

# Preflight strike check in post-fs-data.sh BEFORE applying any resetprop.
# Returns:
#   0 -> safe to proceed (strike incremented)
#   2 -> safe-mode triggered (module disabled, caller must exit 0 immediately)
cs_watchdog_preflight() {
  _cs_moddir=$1
  cs_watchdog_init_dir || return 1

  _cs_strikes=$(cs_read_strikes)
  if [ "$_cs_strikes" -ge 2 ]; then
    : > "$_cs_moddir/disable"
    cs_write_strikes "0"
    : > "$CS_PROPS_AUDIT_FILE"
    cs_state_set_batch \
      "WATCHDOG_STATUS=safe_mode_disabled" \
      "WATCHDOG_REASON=boot_strikes_reached_2_auto_disabled"
    cs_log "SAFE-MODE: boot_strikes=${_cs_strikes} (>=2). Created ${_cs_moddir}/disable, reset strikes=0, exiting fail-closed."
    return 2
  fi

  _cs_next=$((_cs_strikes + 1))
  cs_write_strikes "$_cs_next"
  cs_state_set_batch \
    "WATCHDOG_STATUS=booting" \
    "WATCHDOG_REASON=preflight_strike_${_cs_next}"
  cs_log "Watchdog preflight: boot_strikes incremented ${_cs_strikes} -> ${_cs_next}."
  return 0
}

# Monitor boot completion and com.android.systemui PID stability in service.sh.
# Environment overrides for host unit tests:
#   CORESURFACE_BOOT_TIMEOUT   (default 180s)
#   CORESURFACE_SYSUI_WAIT     (default 30s grace window for SystemUI to appear)
#   CORESURFACE_HEALTH_SECONDS (default 30s continuous stability window)
#   CORESURFACE_POLL_INTERVAL  (default 2s)
cs_watchdog_monitor_systemui() {
  _cs_boot_timeout=${CORESURFACE_BOOT_TIMEOUT:-180}
  _cs_sysui_wait=${CORESURFACE_SYSUI_WAIT:-30}
  _cs_health_secs=${CORESURFACE_HEALTH_SECONDS:-30}
  _cs_poll=${CORESURFACE_POLL_INTERVAL:-2}

  # 1. Wait for sys.boot_completed=1
  _cs_elapsed=0
  while [ "$(getprop sys.boot_completed 2>/dev/null || true)" != "1" ]; do
    if [ "$_cs_elapsed" -ge "$_cs_boot_timeout" ]; then
      cs_state_set_batch \
        "WATCHDOG_STATUS=degraded" \
        "WATCHDOG_REASON=boot_completed_timeout"
      cs_log "Watchdog: timed out waiting for sys.boot_completed=1 (${_cs_boot_timeout}s)."
      return 1
    fi
    sleep "$_cs_poll"
    _cs_elapsed=$((_cs_elapsed + _cs_poll))
  done

  # 2. Grace window: wait for com.android.systemui PID to appear
  _cs_wait_elapsed=0
  _cs_initial_pid=""
  while [ -z "$_cs_initial_pid" ]; do
    _cs_initial_pid=$(pidof com.android.systemui 2>/dev/null | awk '{print $1}' || true)
    if [ -n "$_cs_initial_pid" ]; then
      break
    fi
    if [ "$_cs_wait_elapsed" -ge "$_cs_sysui_wait" ]; then
      cs_state_set_batch \
        "WATCHDOG_STATUS=degraded" \
        "WATCHDOG_REASON=systemui_pid_missing_after_grace_window"
      cs_log "Watchdog: com.android.systemui did not appear within ${_cs_sysui_wait}s grace window."
      return 1
    fi
    sleep "$_cs_poll"
    _cs_wait_elapsed=$((_cs_wait_elapsed + _cs_poll))
  done

  cs_log "Watchdog: com.android.systemui detected (PID=${_cs_initial_pid}); verifying ${_cs_health_secs}s stability."

  # 3. Verify SystemUI PID stays identical and alive for full health window
  _cs_stable_elapsed=0
  while [ "$_cs_stable_elapsed" -lt "$_cs_health_secs" ]; do
    sleep "$_cs_poll"
    _cs_stable_elapsed=$((_cs_stable_elapsed + _cs_poll))
    _cs_cur_pid=$(pidof com.android.systemui 2>/dev/null | awk '{print $1}' || true)
    if [ -z "$_cs_cur_pid" ] || [ "$_cs_cur_pid" != "$_cs_initial_pid" ]; then
      cs_state_set_batch \
        "WATCHDOG_STATUS=degraded" \
        "WATCHDOG_REASON=systemui_pid_changed_or_crashed"
      cs_log "Watchdog: SystemUI unstable (initial=${_cs_initial_pid}, current=${_cs_cur_pid:-none} at ${_cs_stable_elapsed}s). Keeping boot_strikes."
      return 1
    fi
  done

  # 4. SystemUI verified healthy: clear boot_strikes
  cs_write_strikes "0"
  cs_state_set_batch \
    "WATCHDOG_STATUS=healthy" \
    "WATCHDOG_REASON=systemui_stable_${_cs_health_secs}s"
  cs_log "Watchdog: SystemUI stable (PID=${_cs_initial_pid}) for ${_cs_health_secs}s. Reset boot_strikes=0, status=healthy."
  return 0
}

# Unified cached BusyBox discovery (probed once per process).
CS_CACHED_BUSYBOX=""
CS_CACHED_BUSYBOX_PROBED=0

cs_find_busybox() {
  if [ "$CS_CACHED_BUSYBOX_PROBED" -eq 1 ]; then
    [ -n "$CS_CACHED_BUSYBOX" ] || return 1
    printf '%s' "$CS_CACHED_BUSYBOX"
    return 0
  fi
  CS_CACHED_BUSYBOX_PROBED=1
  for _cs_fbb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_fbb" ]; then
      CS_CACHED_BUSYBOX="$_cs_fbb"
      printf '%s' "$CS_CACHED_BUSYBOX"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    CS_CACHED_BUSYBOX=$(command -v busybox)
    printf '%s' "$CS_CACHED_BUSYBOX"
    return 0
  fi
  CS_CACHED_BUSYBOX=""
  return 1
}

cs_is_binder_err() {
  case "$1" in
    *Failure*|*Exception*|*Error*|*Binder*|*Permission*|*denied*|*"Can't find service"*) return 0 ;;
    *) return 1 ;;
  esac
}

cs_sh_quote_cmd() {
  _cs_sq_out=""
  for _cs_sq_a in "$@"; do
    _cs_sq_q=$(printf '%s' "$_cs_sq_a" | sed "s/'/'\\\\''/g")
    if [ -z "$_cs_sq_out" ]; then
      _cs_sq_out="'${_cs_sq_q}'"
    else
      _cs_sq_out="${_cs_sq_out} '${_cs_sq_q}'"
    fi
  done
  printf '%s' "$_cs_sq_out"
}

_cs_binder_check_result() {
  _cs_bc_bin=$1
  _cs_bc_a1=$2
  _cs_bc_a2=$3
  _cs_bc_rc=$4
  if [ "$_cs_bc_rc" -eq 0 ] && ! cs_is_binder_err "$CS_BINDER_OUT"; then
    if [ "$_cs_bc_bin" = "cmd" ] && [ "$_cs_bc_a1" = "overlay" ] && [ "$_cs_bc_a2" = "list" ] && [ -z "$CS_BINDER_OUT" ]; then
      return 1
    fi
    return 0
  fi
  if [ "$_cs_bc_bin" = "pm" ] && [ "$_cs_bc_a1" = "path" ] && [ -z "$CS_BINDER_OUT" ]; then
    return 0
  fi
  return 1
}

_cs_binder_try_transport() {
  _cs_bt_tr=$1
  shift
  _cs_bt_bin=$1
  _cs_bt_a1=${2:-}
  _cs_bt_a2=${3:-}
  CS_BINDER_OUT=""

  case "$_cs_bt_tr" in
    direct)
      CS_BINDER_OUT=$("$@" </dev/null 2>&1)
      _cs_bt_rc=$?
      ;;
    runcon_shell)
      command -v runcon >/dev/null 2>&1 || return 127
      cs_find_busybox >/dev/null || return 127
      CS_BINDER_OUT=$(runcon u:r:shell:s0 "$CS_CACHED_BUSYBOX" setuidgid 2000 "$@" </dev/null 2>&1)
      _cs_bt_rc=$?
      ;;
    su2000)
      command -v su >/dev/null 2>&1 || return 127
      _cs_bt_qcmd=$(cs_sh_quote_cmd "$@")
      CS_BINDER_OUT=$(su 2000 -c "$_cs_bt_qcmd" </dev/null 2>&1)
      _cs_bt_rc=$?
      ;;
    su_shell)
      command -v su >/dev/null 2>&1 || return 127
      _cs_bt_qcmd=$(cs_sh_quote_cmd "$@")
      CS_BINDER_OUT=$(su --context u:r:shell:s0 2000 -c "$_cs_bt_qcmd" </dev/null 2>&1)
      _cs_bt_rc=$?
      ;;
    setuidgid)
      cs_find_busybox >/dev/null || return 127
      CS_BINDER_OUT=$("$CS_CACHED_BUSYBOX" setuidgid 2000 "$@" </dev/null 2>&1)
      _cs_bt_rc=$?
      ;;
    *)
      return 127
      ;;
  esac

  _cs_binder_check_result "$_cs_bt_bin" "$_cs_bt_a1" "$_cs_bt_a2" "$_cs_bt_rc"
}

# Unified Android 15/16/17 Binder-safe command runner with per-process transport caching.
# Sets: CS_BINDER_OUT, CS_BINDER_TRANSPORT. Returns 0 on success, 1 on Binder error, 127 if missing.
CS_BINDER_TRANSPORT=""
CS_BINDER_OUT=""

cs_binder_exec() {
  _cs_be_bin=${1:-}
  CS_BINDER_OUT=""
  [ -n "$_cs_be_bin" ] || return 127
  command -v "$_cs_be_bin" >/dev/null 2>&1 || return 127

  if [ -n "$CS_BINDER_TRANSPORT" ]; then
    if _cs_binder_try_transport "$CS_BINDER_TRANSPORT" "$@"; then
      return 0
    fi
    CS_BINDER_TRANSPORT=""
  fi

  for _cs_be_tr in direct runcon_shell su2000 su_shell setuidgid; do
    _cs_binder_try_transport "$_cs_be_tr" "$@"
    _cs_be_rc=$?
    [ "$_cs_be_rc" -eq 127 ] && continue
    if [ "$_cs_be_rc" -eq 0 ]; then
      CS_BINDER_TRANSPORT="$_cs_be_tr"
      return 0
    fi
  done

  return 1
}
