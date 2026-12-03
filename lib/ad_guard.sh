#!/system/bin/sh
# CoreSurface - Standalone HyperOS System Ad-Guard & Xiaomi Ad Hosts
# Pure POSIX sh. 0 KB background daemon, 100% non-destructive & reversible.
#   1. Disables ONLY safe Xiaomi system ad/analytics packages via `pm disable-user --user 0`
#      (com.miui.msa.global, com.miui.systemAdSolution, com.miui.analytics) with optional
#      fail-soft network block and full rollback (`pm enable --user 0`) on OFF/Safe-Mode/Uninstall.
#   2. Bind-mounts curated Xiaomi/HyperOS ad-only domains into /system/etc/hosts ONLY when
#      no external hosts manager (AdAway / bindhosts / systemless_hosts) is active.
#   NEVER touches Security Center, Joyose, Mi Account, OTA, Themes, or Play Store.

CS_AD_DISABLED_PKGS_FILE="$CS_STATE_DIR/ad_disabled_pkgs.list"
CS_AD_HOSTS_WORK_DIR="$CS_STATE_DIR/work"
CS_AD_HOSTS_WORK_FILE="$CS_AD_HOSTS_WORK_DIR/hosts"
CS_AD_HOSTS_MOUNT_MARKER="$CS_STATE_DIR/.ad_hosts_mounted"
CS_AD_TARGET_PKGS="com.miui.msa.global com.miui.systemAdSolution com.miui.analytics"

_cs_ad_find_busybox() {
  for _cs_abb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_cs_abb" ]; then
      printf '%s' "$_cs_abb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

_cs_ad_is_binder_err() {
  case "$1" in
    *Failure*|*Exception*|*Error*|*Binder*|*Permission*|*denied*|*"Can't find service"*) return 0 ;;
    *) return 1 ;;
  esac
}

_cs_ad_quote_cmd() {
  _cs_aq_out=""
  for _cs_aq_a in "$@"; do
    _cs_aq_q=$(printf '%s' "$_cs_aq_a" | sed "s/'/'\\\\''/g")
    if [ -z "$_cs_aq_out" ]; then
      _cs_aq_out="'${_cs_aq_q}'"
    else
      _cs_aq_out="${_cs_aq_out} '${_cs_aq_q}'"
    fi
  done
  printf '%s' "$_cs_aq_out"
}

# Execute `pm ...` or `cmd ...` across Android 15/16/17 KernelSU Binder contexts.
# Sets: CS_AD_EXEC_OUT. Returns 0 on clean execution, 1 on Binder/service error, 127 if binary missing.
_cs_ad_exec_bin() {
  _cs_aeb_bin=$1
  shift
  CS_AD_EXEC_OUT=""
  command -v "$_cs_aeb_bin" >/dev/null 2>&1 || return 127

  CS_AD_EXEC_OUT=$("$_cs_aeb_bin" "$@" </dev/null 2>&1)
  _cs_aeb_rc=$?
  if [ "$_cs_aeb_rc" -eq 0 ] && ! _cs_ad_is_binder_err "$CS_AD_EXEC_OUT"; then
    return 0
  fi
  # For `pm path`, non-zero with empty output means package is simply not installed (not a Binder error)
  if [ "$_cs_aeb_bin" = "pm" ] && [ "${1:-}" = "path" ] && [ -z "$CS_AD_EXEC_OUT" ]; then
    return 0
  fi

  _cs_aeb_bb=$(_cs_ad_find_busybox || true)
  if [ -n "$_cs_aeb_bb" ] && command -v runcon >/dev/null 2>&1; then
    CS_AD_EXEC_OUT=$(runcon u:r:shell:s0 "$_cs_aeb_bb" setuidgid 2000 "$_cs_aeb_bin" "$@" </dev/null 2>&1)
    _cs_aeb_rc=$?
    if [ "$_cs_aeb_rc" -eq 0 ] && ! _cs_ad_is_binder_err "$CS_AD_EXEC_OUT"; then
      return 0
    fi
    if [ "$_cs_aeb_bin" = "pm" ] && [ "${1:-}" = "path" ] && [ -z "$CS_AD_EXEC_OUT" ]; then
      return 0
    fi
  fi

  if command -v su >/dev/null 2>&1; then
    _cs_aeb_qcmd=$(_cs_ad_quote_cmd "$_cs_aeb_bin" "$@")
    CS_AD_EXEC_OUT=$(su 2000 -c "$_cs_aeb_qcmd" </dev/null 2>&1)
    _cs_aeb_rc=$?
    if [ "$_cs_aeb_rc" -eq 0 ] && ! _cs_ad_is_binder_err "$CS_AD_EXEC_OUT"; then
      return 0
    fi
    if [ "$_cs_aeb_bin" = "pm" ] && [ "${1:-}" = "path" ] && [ -z "$CS_AD_EXEC_OUT" ]; then
      return 0
    fi

    CS_AD_EXEC_OUT=$(su --context u:r:shell:s0 2000 -c "$_cs_aeb_qcmd" </dev/null 2>&1)
    _cs_aeb_rc=$?
    if [ "$_cs_aeb_rc" -eq 0 ] && ! _cs_ad_is_binder_err "$CS_AD_EXEC_OUT"; then
      return 0
    fi
    if [ "$_cs_aeb_bin" = "pm" ] && [ "${1:-}" = "path" ] && [ -z "$CS_AD_EXEC_OUT" ]; then
      return 0
    fi
  fi

  if [ -n "$_cs_aeb_bb" ]; then
    CS_AD_EXEC_OUT=$("$_cs_aeb_bb" setuidgid 2000 "$_cs_aeb_bin" "$@" </dev/null 2>&1)
    _cs_aeb_rc=$?
    if [ "$_cs_aeb_rc" -eq 0 ] && ! _cs_ad_is_binder_err "$CS_AD_EXEC_OUT"; then
      return 0
    fi
    if [ "$_cs_aeb_bin" = "pm" ] && [ "${1:-}" = "path" ] && [ -z "$CS_AD_EXEC_OUT" ]; then
      return 0
    fi
  fi

  return 1
}

_cs_ad_record_pkg() {
  _cs_arp_pkg=$1
  [ -n "$_cs_arp_pkg" ] || return 0
  if [ -r "$CS_AD_DISABLED_PKGS_FILE" ] && grep -F -x -q "$_cs_arp_pkg" "$CS_AD_DISABLED_PKGS_FILE" 2>/dev/null; then
    return 0
  fi
  printf '%s\n' "$_cs_arp_pkg" >> "$CS_AD_DISABLED_PKGS_FILE"
}

# Detect if an external hosts manager (AdAway / bindhosts / systemless_hosts) is active.
# Returns 0 if external hosts module/mount is detected (so CoreSurface skips hosts bind-mount).
cs_ad_hosts_external_active() {
  _cs_ahe_mods=${CORESURFACE_MODULES_DIR:-/data/adb/modules}
  if [ -d "$_cs_ahe_mods" ]; then
    for _cs_amdir in "$_cs_ahe_mods"/*; do
      [ -d "$_cs_amdir" ] || continue
      _cs_amid=$(basename -- "$_cs_amdir")
      [ "$_cs_amid" = "coresurface" ] && continue
      [ -f "$_cs_amdir/disable" ] && continue
      [ -f "$_cs_amdir/remove" ] && continue

      if [ -f "$_cs_amdir/system/etc/hosts" ]; then
        return 0
      fi
      _cs_amname=""
      if [ -r "$_cs_amdir/module.prop" ]; then
        _cs_amname=$(awk -F '=' '$1 == "name" { sub(/^[^=]*=/, ""); print; exit }' "$_cs_amdir/module.prop" 2>/dev/null | tr -d '\r')
      fi
      if printf '%s|%s\n' "$_cs_amid" "$_cs_amname" | grep -i -E '(adaway|bindhosts|systemless_hosts|energized|stevenblack)' >/dev/null 2>&1; then
        return 0
      fi
    done
  fi

  _cs_ahe_target=${CORESURFACE_HOSTS_TARGET:-/system/etc/hosts}
  _cs_ahe_mounts=${CORESURFACE_PROC_MOUNTS:-/proc/mounts}
  if [ ! -f "$CS_AD_HOSTS_MOUNT_MARKER" ] && [ -r "$_cs_ahe_mounts" ]; then
    if awk -v target="$_cs_ahe_target" '$2 == target || $2 == "/etc/hosts" { found=1; exit } END { exit(found ? 0 : 1) }' "$_cs_ahe_mounts" 2>/dev/null; then
      return 0
    fi
  fi

  return 1
}

cs_ad_hosts_unmount() {
  _cs_ahu_target=${CORESURFACE_HOSTS_TARGET:-/system/etc/hosts}
  _cs_ahu_mounts=${CORESURFACE_PROC_MOUNTS:-/proc/mounts}
  if [ -f "$CS_AD_HOSTS_MOUNT_MARKER" ]; then
    if [ -r "$_cs_ahu_mounts" ] && awk -v target="$_cs_ahu_target" '$2 == target { found=1; exit } END { exit(found ? 0 : 1) }' "$_cs_ahu_mounts" 2>/dev/null; then
      umount -l "$_cs_ahu_target" 2>/dev/null || umount "$_cs_ahu_target" 2>/dev/null || true
    fi
    rm -f "$CS_AD_HOSTS_MOUNT_MARKER" 2>/dev/null || true
  fi
  return 0
}

# Build & bind-mount curated Xiaomi/HyperOS ad-only hosts block (preserving stock hosts entries).
cs_ad_hosts_apply() {
  cs_watchdog_init_dir || return 0
  _cs_aha_target=${CORESURFACE_HOSTS_TARGET:-/system/etc/hosts}

  if [ "${EFF_FEAT_AD_GUARD:-0}" != "1" ]; then
    cs_ad_hosts_unmount || true
    cs_state_set "AD_HOSTS_STATUS" "disabled"
    return 0
  fi

  if cs_ad_hosts_external_active; then
    cs_ad_hosts_unmount || true
    cs_state_set "AD_HOSTS_STATUS" "external_active"
    cs_log "Ad-Guard Hosts: external hosts manager detected (AdAway/bindhosts); skipping hosts bind-mount cleanly."
    return 0
  fi

  # Unmount our own stale soft-reboot mount before reading stock hosts
  cs_ad_hosts_unmount || true

  if [ ! -r "$_cs_aha_target" ]; then
    cs_state_set "AD_HOSTS_STATUS" "skipped"
    return 0
  fi

  mkdir -p "$CS_AD_HOSTS_WORK_DIR" 2>/dev/null || {
    cs_state_set "AD_HOSTS_STATUS" "skipped"
    return 0
  }

  _cs_aha_tmp="$CS_AD_HOSTS_WORK_FILE.tmp.$$"
  {
    # Preserve stock hosts entries, stripping any previous CoreSurface block
    awk '
      /^# BEGIN CORESURFACE AD-GUARD/ { skip=1; next }
      /^# END CORESURFACE AD-GUARD/ { skip=0; next }
      !skip { print $0 }
    ' "$_cs_aha_target" 2>/dev/null || printf '127.0.0.1 localhost\n::1 ip6-localhost\n'
    cat <<'EOF'

# BEGIN CORESURFACE AD-GUARD (Xiaomi/HyperOS Ad & Tracking Domains Only)
0.0.0.0 ad.xiaomi.com
0.0.0.0 ad.intl.xiaomi.com
0.0.0.0 ad1.xiaomi.com
0.0.0.0 api.ad.xiaomi.com
0.0.0.0 api.ad.intl.xiaomi.com
0.0.0.0 sdkconfig.ad.xiaomi.com
0.0.0.0 sdkconfig.ad.intl.xiaomi.com
0.0.0.0 globalapi.ad.xiaomi.com
0.0.0.0 new.api.ad.xiaomi.com
0.0.0.0 ssp.ad.xiaomi.com
0.0.0.0 test.ad.xiaomi.com
0.0.0.0 e.ad.xiaomi.com
0.0.0.0 cdn.ad.xiaomi.com
0.0.0.0 zeus.ad.xiaomi.com
0.0.0.0 log.ad.xiaomi.com
0.0.0.0 m.track.ad.xiaomi.com
0.0.0.0 a.stat.xiaomi.com
0.0.0.0 abtest.mistat.xiaomi.com
0.0.0.0 abtest.mistat.intl.xiaomi.com
0.0.0.0 data.mistat.xiaomi.com
0.0.0.0 data.mistat.intl.xiaomi.com
0.0.0.0 data.mistat.india.xiaomi.com
0.0.0.0 data.mistat.rus.xiaomi.com
0.0.0.0 tracking.miui.com
0.0.0.0 tracking.intl.miui.com
0.0.0.0 tracking.india.miui.com
0.0.0.0 tracking.rus.miui.com
0.0.0.0 adinfo.ra1.xlmc.sec.miui.com
0.0.0.0 flash.sec.miui.com
0.0.0.0 sa.api.intl.miui.com
0.0.0.0 t1.a.market.xiaomi.com
0.0.0.0 t2.a.market.xiaomi.com
0.0.0.0 t3.a.market.xiaomi.com
# END CORESURFACE AD-GUARD
EOF
  } > "$_cs_aha_tmp"

  if [ ! -s "$_cs_aha_tmp" ] || ! grep -F -q "0.0.0.0 api.ad.xiaomi.com" "$_cs_aha_tmp" 2>/dev/null; then
    rm -f "$_cs_aha_tmp"
    cs_state_set "AD_HOSTS_STATUS" "skipped"
    return 0
  fi

  mv -f "$_cs_aha_tmp" "$CS_AD_HOSTS_WORK_FILE"
  chmod 0644 "$CS_AD_HOSTS_WORK_FILE" 2>/dev/null || true
  chown 0:0 "$CS_AD_HOSTS_WORK_FILE" 2>/dev/null || true
  if command -v chcon >/dev/null 2>&1; then
    chcon --reference="$_cs_aha_target" "$CS_AD_HOSTS_WORK_FILE" 2>/dev/null \
      || chcon "u:object_r:system_file:s0" "$CS_AD_HOSTS_WORK_FILE" 2>/dev/null \
      || true
  fi

  if mount --bind "$CS_AD_HOSTS_WORK_FILE" "$_cs_aha_target" 2>/dev/null; then
    : > "$CS_AD_HOSTS_MOUNT_MARKER" 2>/dev/null || true
    cs_state_set "AD_HOSTS_STATUS" "mounted"
    cs_log "Ad-Guard Hosts: bind-mounted curated Xiaomi ad-only blocklist onto ${_cs_aha_target}."
  else
    cs_state_set "AD_HOSTS_STATUS" "skipped"
    cs_log "Ad-Guard Hosts: mount --bind failed for ${_cs_aha_target}; fail-closed skip."
  fi
  return 0
}

# Re-enable any ad packages previously disabled by CoreSurface (preserves failed entries for retry).
cs_ad_guard_rollback_pkgs() {
  [ -r "$CS_AD_DISABLED_PKGS_FILE" ] || return 0
  command -v pm >/dev/null 2>&1 || return 0

  _cs_agr_rem="$CS_AD_DISABLED_PKGS_FILE.rem.$$"
  : > "$_cs_agr_rem"
  _cs_agr_failed=0
  _cs_agr_restored=0

  while IFS= read -r _cs_rpkg || [ -n "$_cs_rpkg" ]; do
    _cs_rpkg=$(printf '%s' "$_cs_rpkg" | tr -d ' \t\r\n')
    [ -n "$_cs_rpkg" ] || continue
    if _cs_ad_exec_bin pm enable --user 0 "$_cs_rpkg"; then
      _cs_ad_exec_bin cmd connectivity set-package-networking-enabled true "$_cs_rpkg" || true
      _cs_agr_restored=$((_cs_agr_restored + 1))
    else
      printf '%s\n' "$_cs_rpkg" >> "$_cs_agr_rem"
      _cs_agr_failed=$((_cs_agr_failed + 1))
    fi
  done < "$CS_AD_DISABLED_PKGS_FILE"

  if [ "$_cs_agr_failed" -eq 0 ]; then
    rm -f "$CS_AD_DISABLED_PKGS_FILE" "$_cs_agr_rem" "$CS_STATE_DIR/.ad_pkgs_synced.sig"
    if [ "$_cs_agr_restored" -gt 0 ] && command -v cs_log >/dev/null 2>&1; then
      cs_log "Ad-Guard rollback: restored ${_cs_agr_restored} Xiaomi ad package(s)."
    fi
  else
    mv -f "$_cs_agr_rem" "$CS_AD_DISABLED_PKGS_FILE"
    rm -f "$CS_STATE_DIR/.ad_pkgs_synced.sig"
    if command -v cs_log >/dev/null 2>&1; then
      cs_log "Ad-Guard rollback: ${_cs_agr_failed} package(s) failed to restore; preserved list for retry."
    fi
  fi
  return 0
}

# Sync Xiaomi system ad/analytics package state (post-boot or WebUI live toggle).
# Arg1: force=1 to bypass per-ROM fingerprint cache (used by WebUI set / hot-sync).
cs_ad_guard_sync_pkgs() {
  _cs_ag_force=${1:-0}
  cs_watchdog_init_dir || return 0
  _cs_ag_sig_file="$CS_STATE_DIR/.ad_pkgs_synced.sig"

  if [ "${EFF_FEAT_AD_GUARD:-0}" != "1" ]; then
    cs_ad_guard_rollback_pkgs || true
    rm -f "$_cs_ag_sig_file" 2>/dev/null || true
    cs_state_set_batch "AD_PKGS_STATUS=disabled" "AD_PKGS_DISABLED=0"
    return 0
  fi

  if ! command -v pm >/dev/null 2>&1; then
    cs_state_set_batch "AD_PKGS_STATUS=skipped" "AD_PKGS_DISABLED=0"
    return 0
  fi

  _cs_ag_fp=""
  if command -v cs_getprop >/dev/null 2>&1; then
    _cs_ag_fp=$(cs_getprop "ro.build.fingerprint")
  fi
  _cs_ag_sig="${_cs_ag_fp:-unknown}|${CS_ROM_VERSION:-unknown}"

  # Fast path on subsequent boots of the same ROM build: pm disable-user persists in Android
  # packages.xml, so skip redundant pm Binder forks (re-runs automatically after OTA or force=1).
  if [ "$_cs_ag_force" != "1" ] && [ -r "$_cs_ag_sig_file" ]; then
    _cs_ag_prev_sig=$(head -n 1 "$_cs_ag_sig_file" 2>/dev/null | tr -d '\r')
    if [ "$_cs_ag_prev_sig" = "$_cs_ag_sig" ]; then
      if [ -s "$CS_AD_DISABLED_PKGS_FILE" ]; then
        while IFS= read -r _cs_npkg || [ -n "$_cs_npkg" ]; do
          _cs_npkg=$(printf '%s' "$_cs_npkg" | tr -d ' \t\r\n')
          [ -n "$_cs_npkg" ] || continue
          _cs_ad_exec_bin cmd connectivity set-package-networking-enabled false "$_cs_npkg" || true
        done < "$CS_AD_DISABLED_PKGS_FILE"
      fi
      return 0
    fi
  fi

  _cs_ag_found=0
  _cs_ag_disabled=0
  _cs_ag_binder_err=0

  _cs_ag_plist=${CORESURFACE_PACKAGES_LIST:-/data/system/packages.list}
  for _cs_apkg in $CS_AD_TARGET_PKGS; do
    _cs_ag_present=0
    if [ -r "$_cs_ag_plist" ]; then
      if grep -q "^${_cs_apkg}[[:space:]]" "$_cs_ag_plist" 2>/dev/null; then
        _cs_ag_present=1
      else
        continue
      fi
    fi
    if [ "$_cs_ag_present" -eq 0 ]; then
      if ! _cs_ad_exec_bin pm path "$_cs_apkg"; then
        _cs_ag_binder_err=1
        break
      fi
      case "$CS_AD_EXEC_OUT" in
        package:*) _cs_ag_present=1 ;;
      esac
    fi
    if [ "$_cs_ag_present" -eq 1 ]; then
      _cs_ag_found=$((_cs_ag_found + 1))
      if _cs_ad_exec_bin pm disable-user --user 0 "$_cs_apkg"; then
        _cs_ad_record_pkg "$_cs_apkg"
        _cs_ag_disabled=$((_cs_ag_disabled + 1))
        # Optional fail-soft network restriction so system apps cannot wake MSA
        _cs_ad_exec_bin cmd connectivity set-package-networking-enabled false "$_cs_apkg" || true
      else
        _cs_ag_binder_err=1
        break
      fi
    fi
  done

  if [ "$_cs_ag_binder_err" -eq 1 ]; then
    cs_state_set_batch "AD_PKGS_STATUS=binder_restricted" "AD_PKGS_DISABLED=$_cs_ag_disabled"
    cs_log "Ad-Guard: pm Binder restricted (${_cs_ag_disabled} disabled); hosts guard continues independently."
  elif [ "$_cs_ag_disabled" -gt 0 ]; then
    printf '%s\n' "$_cs_ag_sig" > "$_cs_ag_sig_file" 2>/dev/null || true
    cs_state_set_batch "AD_PKGS_STATUS=active" "AD_PKGS_DISABLED=$_cs_ag_disabled"
    cs_log "Ad-Guard: disabled ${_cs_ag_disabled}/${_cs_ag_found} Xiaomi ad/analytics package(s) cleanly (reversible)."
  else
    printf '%s\n' "$_cs_ag_sig" > "$_cs_ag_sig_file" 2>/dev/null || true
    cs_state_set_batch "AD_PKGS_STATUS=none_installed" "AD_PKGS_DISABLED=0"
    cs_log "Ad-Guard: 0 target Xiaomi ad packages installed on this ROM."
  fi
  return 0
}

cs_ad_guard_rollback_all() {
  cs_ad_hosts_unmount || true
  cs_ad_guard_rollback_pkgs || true
  return 0
}
