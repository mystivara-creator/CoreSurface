#!/bin/sh
# CoreSurface v1.0.0 - Host Unit Test Suite (Pure POSIX sh)
# Mocks getprop, resetprop, pidof, sleep, mount, settings, /proc/meminfo, and /proc/mounts.

set -eu

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TMP_BASE=$(mktemp -d)
trap 'rm -rf "$TMP_BASE"' EXIT INT TERM
export CORESURFACE_CN_PUSH_GUARD_ENABLE=0

PASS_COUNT=0
FAIL_COUNT=0

fail() {
  printf '  [FAIL] %s\n' "$1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

pass() {
  printf '  [PASS] %s\n' "$1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

assert_eq() {
  _actual=$1
  _expected=$2
  _label=$3
  if [ "$_actual" = "$_expected" ]; then
    pass "$_label"
  else
    fail "${_label} (expected='${_expected}', actual='${_actual}')"
  fi
}

assert_file_contains() {
  _file=$1
  _pattern=$2
  _label=$3
  if [ -r "$_file" ] && grep -F -q -- "$_pattern" "$_file"; then
    pass "$_label"
  else
    fail "${_label} (missing '${_pattern}' in ${_file})"
  fi
}

assert_file_not_contains() {
  _file=$1
  _pattern=$2
  _label=$3
  if [ ! -r "$_file" ] || ! grep -F -q -- "$_pattern" "$_file"; then
    pass "$_label"
  else
    fail "${_label} (unexpected '${_pattern}' found in ${_file})"
  fi
}

# Create a fresh isolated test environment with mock binaries.
setup_sandbox() {
  _name=$1
  SB="$TMP_BASE/$_name"
  SB_BIN="$SB/bin"
  SB_MOD="$SB/mod"
  SB_STATE="$SB/state"
  SB_PROPS_LOG="$SB/resetprop.calls"
  SB_PROPS_DB="$SB/live_props.db"
  SB_MOUNT_LOG="$SB/mount.calls"
  SB_CHCON_LOG="$SB/chcon.calls"
  SB_PROC_MOUNTS="$SB/proc_mounts"
  SB_SETTINGS_DB="$SB/settings.db"
  SB_SETTINGS_LOG="$SB/settings.calls"
  SB_MEMINFO="$SB/meminfo"
  SB_XML_DIR1="$SB/xml_dir1"
  SB_XML_DIR2="$SB/xml_dir2"
  SB_CF_DIR="$SB/cfae_framework"

  mkdir -p "$SB_BIN" "$SB_MOD" "$SB_STATE" "$SB_XML_DIR1" "$SB_XML_DIR2"
  : > "$SB_PROPS_LOG"
  : > "$SB_PROPS_DB"
  : > "$SB_MOUNT_LOG"
  : > "$SB_CHCON_LOG"
  : > "$SB_PROC_MOUNTS"
  : > "$SB_SETTINGS_DB"
  : > "$SB_SETTINGS_LOG"

  cp -R "$REPO_ROOT/lib" "$REPO_ROOT/defaults" "$REPO_ROOT/post-fs-data.sh" "$REPO_ROOT/service.sh" "$REPO_ROOT/action.sh" "$REPO_ROOT/uninstall.sh" "$SB_MOD/"

  # Fast no-op sleep mock
  cat > "$SB_BIN/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$SB_BIN/sleep"

  # chcon mock to verify SELinux context restoration before bind-mount
  cat > "$SB_BIN/chcon" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_CHCON_LOG"
exit 0
EOF
  chmod +x "$SB_BIN/chcon"

  # Strict resetprop mock:
  # - Permits `-p -d <key>` exclusively for one-time leaked persist.* cleanup
  # - MUST receive `-n` for every property write (never writes /data/property)
  cat > "$SB_BIN/resetprop" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-p" ] && [ "\${2:-}" = "-d" ]; then
  printf 'PURGED:%s\n' "\${3:-}" >> "$SB_PROPS_LOG"
  exit 0
fi
if [ "\${1:-}" != "-n" ]; then
  printf 'NON_PERSIST_VIOLATION:%s\n' "\$*" >> "$SB_PROPS_LOG"
  exit 99
fi
shift
k=\${1:-}
v=\${2:-}
printf '%s=%s\n' "\$k" "\$v" >> "$SB_PROPS_LOG"
tmp="$SB_PROPS_DB.tmp.\$\$"
awk -F '=' -v key="\$k" '\$1 != key { print \$0 }' "$SB_PROPS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
printf '%s=%s\n' "\$k" "\$v" >> "\$tmp"
mv -f "\$tmp" "$SB_PROPS_DB"
exit 0
EOF
  chmod +x "$SB_BIN/resetprop"

  # Mount mock: records bind mounts and appends to mock /proc/mounts
  cat > "$SB_BIN/mount" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--bind" ]; then
  printf '%s -> %s\n' "\${2:-}" "\${3:-}" >> "$SB_MOUNT_LOG"
  printf '%s %s ext4 ro,relatime 0 0\n' "\${2:-}" "\${3:-}" >> "$SB_PROC_MOUNTS"
  exit 0
fi
exit 1
EOF
  chmod +x "$SB_BIN/mount"

  # Transactional settings mock supporting --user 0 (Android 16 / SDK 36)
  cat > "$SB_BIN/settings" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_SETTINGS_LOG"
if [ "\${1:-}" = "--user" ]; then
  shift 2
fi
cmd=\${1:-}
ns=\${2:-}
key=\${3:-}
val=\${4:-}
id="\${ns}|\${key}"
case "\$cmd" in
  get)
    out=\$(awk -F '=' -v id="\$id" '\$1 == id { sub(/^[^=]*=/, ""); print; exit }' "$SB_SETTINGS_DB" 2>/dev/null || true)
    if [ -z "\$out" ]; then
      printf 'null\n'
    else
      printf '%s\n' "\$out"
    fi
    ;;
  put)
    tmp="$SB_SETTINGS_DB.tmp.\$\$"
    awk -F '=' -v id="\$id" '\$1 != id { print \$0 }' "$SB_SETTINGS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
    printf '%s=%s\n' "\$id" "\$val" >> "\$tmp"
    mv -f "\$tmp" "$SB_SETTINGS_DB"
    ;;
  delete)
    tmp="$SB_SETTINGS_DB.tmp.\$\$"
    awk -F '=' -v id="\$id" '\$1 != id { print \$0 }' "$SB_SETTINGS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
    mv -f "\$tmp" "$SB_SETTINGS_DB"
    ;;
  *) exit 1 ;;
esac
exit 0
EOF
  chmod +x "$SB_BIN/settings"
}

write_mock_getprop() {
  _hos=$1
  _miui=$2
  _sdk=$3
  _boot=${4:-1}
  _dev=${5:-testdevice}
  _mkt=${6:-}
  cat > "$SB_BIN/getprop" <<EOF
#!/bin/sh
k=\${1:-}
case "\$k" in
  ro.mi.os.version.name) printf '%s\n' "$_hos" ; exit 0 ;;
  ro.miui.ui.version.name) printf '%s\n' "$_miui" ; exit 0 ;;
  ro.build.version.sdk) printf '%s\n' "$_sdk" ; exit 0 ;;
  sys.boot_completed) printf '%s\n' "$_boot" ; exit 0 ;;
  ro.product.device) printf '%s\n' "$_dev" ; exit 0 ;;
  ro.product.marketname) printf '%s\n' "$_mkt" ; exit 0 ;;
esac
awk -F '=' -v key="\$k" '\$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$SB_PROPS_DB" 2>/dev/null || true
EOF
  chmod +x "$SB_BIN/getprop"
}

write_mock_meminfo() {
  _kb=$1
  printf 'MemTotal:       %s kB\nMemFree:        1024000 kB\n' "$_kb" > "$SB_MEMINFO"
}

write_sample_xml() {
  _path=$1
  cat > "$_path" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">false</bool>
    <integer name="device_level">1</integer>
    <bool name="support_aod">false</bool>
    <bool name="support_screen_effect">true</bool>
    <bool name="support_double_tap_to_wake">true</bool>
    <integer-array name="fpsList">
        <item>120</item>
        <item>60</item>
    </integer-array>
</features>
EOF
}

run_post_fs_data() {
  PATH="$SB_BIN:$PATH" \
  CORESURFACE_MODDIR="$SB_MOD" \
  CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PROC_MOUNTS="$SB_PROC_MOUNTS" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  sh "$SB_MOD/post-fs-data.sh"
}

run_service() {
  PATH="$SB_BIN:$PATH" \
  CORESURFACE_MODDIR="$SB_MOD" \
  CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PROC_MOUNTS="$SB_PROC_MOUNTS" \
  CORESURFACE_BOOT_TIMEOUT=6 \
  CORESURFACE_SYSUI_WAIT=6 \
  CORESURFACE_HEALTH_SECONDS=6 \
  CORESURFACE_POLL_INTERVAL=2 \
  sh "$SB_MOD/service.sh"
}

# ---------------------------------------------------------------------------
printf '=== Test 1: Non-HyperOS/MIUI ROM Gate ===\n'
setup_sandbox "t1_non_hyperos"
write_mock_getprop "" "" "35" "1"
write_mock_meminfo "8000000"
run_post_fs_data
_rc=$?
assert_eq "$_rc" "0" "Non-HyperOS post-fs-data exits 0"
assert_eq "$(wc -l < "$SB_PROPS_LOG" | tr -d ' ')" "0" "Non-HyperOS writes zero properties"
assert_file_contains "$SB_STATE/state.prop" "WATCHDOG_STATUS=unsupported_rom" "State records unsupported_rom"
assert_eq "$( [ -f "$SB_STATE/boot_strikes" ] && printf 'exists' || printf 'absent' )" "absent" "Non-HyperOS does not increment boot_strikes"

# ---------------------------------------------------------------------------
printf '=== Test 2: Watchdog Auto-Disable on Strike 2 (Fail-Closed) ===\n'
setup_sandbox "t2_watchdog_strike"
write_mock_getprop "OS2.0" "" "35" "1"
write_mock_meminfo "8000000"

run_post_fs_data
assert_eq "$(cat "$SB_STATE/boot_strikes")" "1" "Boot 1 increments boot_strikes to 1"
assert_eq "$( [ -f "$SB_MOD/disable" ] && printf 'yes' || printf 'no' )" "no" "Module still enabled after strike 1"

run_post_fs_data
assert_eq "$(cat "$SB_STATE/boot_strikes")" "2" "Boot 2 increments boot_strikes to 2"

: > "$SB_PROPS_LOG"
: > "$SB_MOUNT_LOG"
run_post_fs_data
_rc=$?
assert_eq "$_rc" "0" "Strike >= 2 exits 0 cleanly"
assert_eq "$( [ -f "$SB_MOD/disable" ] && printf 'yes' || printf 'no' )" "yes" "Strike >= 2 creates disable file"
assert_eq "$(cat "$SB_STATE/boot_strikes")" "0" "Strike >= 2 resets boot_strikes to 0"
assert_eq "$(wc -l < "$SB_PROPS_LOG" | tr -d ' ')" "0" "Strike >= 2 applies zero properties"
assert_eq "$(wc -l < "$SB_MOUNT_LOG" | tr -d ' ')" "0" "Strike >= 2 skips XML bind-mount"
assert_file_contains "$SB_STATE/state.prop" "WATCHDOG_STATUS=safe_mode_disabled" "State records safe_mode_disabled"

# ---------------------------------------------------------------------------
printf '=== Test 3: Watchdog service.sh Grace Window + Stable SystemUI ===\n'
setup_sandbox "t3_sysui_grace_healthy"
write_mock_getprop "OS2.0" "" "35" "1"
write_mock_meminfo "8000000"
run_post_fs_data

_pid_counter="$SB/pid_calls"
printf '0\n' > "$_pid_counter"
cat > "$SB_BIN/pidof" <<EOF
#!/bin/sh
c=\$(cat "$_pid_counter")
c=\$((c + 1))
printf '%s\n' "\$c" > "$_pid_counter"
if [ "\$c" -le 2 ]; then
  exit 1
fi
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_service
assert_eq "$(cat "$SB_STATE/boot_strikes")" "0" "Stable SystemUI after grace window resets boot_strikes to 0"
assert_file_contains "$SB_STATE/state.prop" "WATCHDOG_STATUS=healthy" "State records healthy"

# ---------------------------------------------------------------------------
printf '=== Test 4: Watchdog service.sh Detects SystemUI Crash ===\n'
setup_sandbox "t4_sysui_crash"
write_mock_getprop "OS2.0" "" "35" "1"
write_mock_meminfo "8000000"
run_post_fs_data

_pid_counter="$SB/pid_calls"
printf '0\n' > "$_pid_counter"
cat > "$SB_BIN/pidof" <<EOF
#!/bin/sh
c=\$(cat "$_pid_counter")
c=\$((c + 1))
printf '%s\n' "\$c" > "$_pid_counter"
if [ "\$c" -le 2 ]; then
  printf '4242\n'
else
  printf '5151\n'
fi
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_service
assert_eq "$(cat "$SB_STATE/boot_strikes")" "1" "SystemUI PID change keeps boot_strikes=1"
assert_file_contains "$SB_STATE/state.prop" "WATCHDOG_STATUS=degraded" "State records degraded on PID change"

# ---------------------------------------------------------------------------
printf '=== Test 5: 4-Tier Hardware Classification (Non-Pro vs Pro/Pro+ vs Flagship) & resetprop -n ===\n'
# 5a: Mid-Range Non-Pro (Redmi Note 15 5G, 8GB) -> auto detects low (Blur ON, NO Advanced Textures)
setup_sandbox "t5_mid_non_pro"
write_mock_getprop "OS3.0" "" "36" "1" "middev" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/middev.xml"
run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "NON_PERSIST_VIOLATION" "Non-Pro: all resetprop calls use -n"
assert_file_contains "$SB_STATE/state.prop" "DETECTED_TIER=low" "Non-Pro 8GB Redmi Note 15 5G auto-detects low tier"
assert_file_contains "$SB_STATE/state.prop" "EFF_TIER=low" "Non-Pro effective tier is low"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.has_blur=1" "Low tier keeps standard blur enabled"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.background_blur_status_default=false" "Low tier keeps Advanced Textures OFF"
assert_file_not_contains "$SB_STATE/work/device_features.xml" "support_advanced_textures" "Low tier NEVER injects support_advanced_textures in XML"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_display_expert_mode">true</bool>' "Low tier includes Custom Color Expert mode"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.deviceLevelList=v:1,c:2,g:2" "Low tier uses light animation deviceLevelList"
assert_file_not_contains "$SB_PROPS_LOG" "ro.config.low_ram=false" "Low tier keeps heavy multitask flags OFF"

# 5b: Mid-Range Pro/Pro+ (Redmi Note 15 Pro+ 5G / POCO X8 Pro, 8GB) -> auto detects balanced_pro
setup_sandbox "t5_mid_pro"
write_mock_getprop "OS3.0" "" "36" "1" "prodev" "Redmi Note 15 Pro+ 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/prodev.xml"
run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "NON_PERSIST_VIOLATION" "Mid Pro+: all resetprop calls use -n"
assert_file_contains "$SB_STATE/state.prop" "DETECTED_TIER=balanced_pro" "Redmi Note 15 Pro+ 5G auto-detects balanced_pro tier"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.deviceLevelList=v:1,c:2,g:3" "Balance Pro/Pro+ sets mid-pro deviceLevelList"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.hyper_transition=true" "Balance Pro/Pro+ enables HyperTransition"
assert_file_contains "$SB_PROPS_LOG" "ro.sf.blurs_are_expensive=0" "Balance Pro/Pro+ unlocks consistent SurfaceFlinger blur"
assert_file_contains "$SB_PROPS_LOG" "ro.config.low_ram=false" "Balance Pro/Pro+ enables multitask relaxation"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.support_high_refresh_rate=true" "Balance Pro/Pro+ enables high refresh rate flag"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_display_expert_mode">true</bool>' "Balance Pro/Pro+ includes Custom Color Expert"

# 5c: Flagship Tier (12GB RAM or explicit CS_TIER_MODE=flagship)
setup_sandbox "t5_flagship"
write_mock_getprop "OS2.0" "" "35" "1" "ultradev" "Xiaomi 15 Ultra"
write_mock_meminfo "11800000"
run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "NON_PERSIST_VIOLATION" "Flagship: all resetprop calls use -n"
assert_file_contains "$SB_STATE/state.prop" "DETECTED_TIER=flagship" "12GB Xiaomi 15 Ultra auto-detects flagship tier"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.device_level=3" "Flagship: sets device_level=3"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.deviceLevelList=v:1,c:3,g:3" "Flagship: sets c:3,g:3 deviceLevelList"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.hyper_transition=true" "Flagship: enables HyperTransition"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.enable_parallel_sweep=true" "Flagship: enables parallel sweep"
assert_file_contains "$SB_PROPS_LOG" "ro.sf.blurs_are_expensive=0" "Flagship: disables blurs_are_expensive throttle"
assert_file_not_contains "$SB_PROPS_LOG" "enable_blurs_on_windows=" "Flagship: omits enable_blurs_on_windows that bloats Toasts"
assert_file_contains "$SB_PROPS_LOG" "ro.config.low_ram=false" "Flagship: enables multitask relaxation"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.support_high_refresh_rate=true" "Flagship: enables high refresh rate"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.hyperai_enabled=true" "Zero-gimmick: never emits placebo hyperai prop"

# 5d: Genuine Native Flagship (stock XML already has device_level=3 + support_background_blur=true) -> motion_only passthrough
setup_sandbox "t5_native_flagship_passthrough"
write_mock_getprop "OS3.0" "" "36" "1" "xuanyuan" "Xiaomi 15 Ultra"
write_mock_meminfo "15600000"
mkdir -p "$SB_MOD/overlays"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
cat > "$SB_XML_DIR1/xuanyuan.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <integer name="device_level">3</integer>
    <bool name="support_background_blur">true</bool>
    <bool name="support_display_expert_mode">true</bool>
</features>
EOF
run_post_fs_data
assert_file_contains "$SB_STATE/state.prop" "DETECTED_TIER=motion_only" "Genuine Native Flagship auto-detects motion_only passthrough"
assert_file_contains "$SB_STATE/state.prop" "EFF_TIER=motion_only" "Native Flagship effective tier is motion_only"
assert_file_not_contains "$SB_PROPS_LOG" "ro.miui.device_level=" "Native Flagship skips redundant device_level prop override"
assert_file_not_contains "$SB_PROPS_LOG" "ro.miui.has_blur=1" "Native Flagship skips redundant blur prop overrides"
assert_eq "$(wc -l < "$SB_MOUNT_LOG" | tr -d ' ')" "0" "Native Flagship skips XML bind-mount when factory XML already has expert color"
assert_eq "$( [ -d "$SB_MOD/system/product/overlay" ] && printf 'exists' || printf 'cleared' )" "cleared" "Native Flagship skips staging RRO overlays"

# ---------------------------------------------------------------------------
printf '=== Test 6: Dynamic device_features XML Patcher (Non-Destructive, SELinux, Fail-Closed) ===\n'
# 6a: Runtime ro.product.device auto-discovery + non-destructive patch + SELinux + bind-mount
setup_sandbox "t6_xml_happy"
write_mock_getprop "OS2.0" "" "35" "1" "aurora"
write_mock_meminfo "11800000"
write_sample_xml "$SB_XML_DIR2/aurora.xml"
printf 'CS_TIER_MODE=flagship\nFEAT_AOD_UNLOCK=0\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_STATE/state.prop" "XML_STATUS=mounted" "XML patcher mounts discovered runtime device XML"
assert_file_contains "$SB_STATE/state.prop" "XML_SOURCE=$SB_XML_DIR2/aurora.xml" "XML patcher records exact discovered source path"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_background_blur">true</bool>' "XML patcher upgrades <bool> false -> true"
assert_file_contains "$SB_STATE/work/device_features.xml" '<integer name="device_level">3</integer>' "XML patcher upgrades lower <integer> 1 -> 3 in flagship tier"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_display_expert_mode">true</bool>' "XML patcher enables Custom Color Expert across all modes"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_aod">false</bool>' "XML patcher does NOT touch AOD tag when FEAT_AOD_UNLOCK=0"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="gallery_support_video_compress">true</bool>' "Flagship Suite XML enables verified Gallery video compress"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_screen_effect">true</bool>' "XML patcher preserves stock display color tag"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_double_tap_to_wake">true</bool>' "XML patcher preserves stock double_tap tag"
assert_file_contains "$SB_STATE/work/device_features.xml" '<integer-array name="fpsList">' "XML patcher preserves stock fpsList array"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_smart_fps">true</bool>' "XML patcher enables support_smart_fps=true for Per-App Refresh Rate when FEAT_DISPLAY_HZ=1"
assert_file_contains "$SB_STATE/work/device_features.xml" '</features>' "XML patcher preserves closing </features> tag"
assert_file_contains "$SB_CHCON_LOG" "--reference=$SB_XML_DIR2/aurora.xml $SB_STATE/work/device_features.xml" "XML patcher restores SELinux context via chcon --reference before bind-mount"
assert_file_contains "$SB_MOUNT_LOG" "$SB_STATE/work/device_features.xml -> $SB_XML_DIR2/aurora.xml" "XML patcher calls mount --bind to original XML path"

# 6b: Never lower an already higher <integer> in stock XML + fallback + HOS 3 AOD safety gate
setup_sandbox "t6_xml_fallback"
write_mock_getprop "OS3.0" "" "36" "1" "unmatched_name"
write_mock_meminfo "7800000"
cat > "$SB_XML_DIR1/fallback_model.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <integer name="device_level">5</integer>
    <integer name="freeform_max_count">8</integer>
    <bool name="support_aod">false</bool>
</features>
EOF
printf 'CS_TIER_MODE=balanced_pro\nFEAT_AOD_UNLOCK=1\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_STATE/state.prop" "XML_SOURCE=$SB_XML_DIR1/fallback_model.xml" "XML patcher falls back to first valid .xml"
assert_file_contains "$SB_STATE/work/device_features.xml" '<integer name="device_level">5</integer>' "XML patcher never lowers existing higher integer device_level=5"
assert_file_contains "$SB_STATE/work/device_features.xml" '<integer name="freeform_max_count">8</integer>' "XML patcher never lowers existing higher integer freeform_max_count=8"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_aod">true</bool>' "XML patcher enables support_aod when FEAT_AOD_UNLOCK=1"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_aod_fullscreen' "HyperOS 3 safety gate skips support_aod_fullscreen"

# 6c: Fail-closed when XML is corrupt (missing </features>)
setup_sandbox "t6_xml_corrupt"
write_mock_getprop "OS2.0" "" "35" "1" "broken"
write_mock_meminfo "7800000"
printf '<features><bool name="support_aod">false</bool>\n' > "$SB_XML_DIR1/broken.xml"
run_post_fs_data
_rc=$?
assert_eq "$_rc" "0" "Corrupt XML fails closed without aborting boot"
assert_file_contains "$SB_STATE/state.prop" "XML_STATUS=skipped" "Corrupt XML sets XML_STATUS=skipped"
assert_eq "$(wc -l < "$SB_MOUNT_LOG" | tr -d ' ')" "0" "Corrupt XML never calls mount --bind"

# 6d: Fail-closed when mount --bind fails
setup_sandbox "t6_xml_mount_fail"
write_mock_getprop "OS2.0" "" "35" "1" "aurora"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"
cat > "$SB_BIN/mount" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$SB_BIN/mount"
run_post_fs_data
_rc=$?
assert_eq "$_rc" "0" "Mount failure fails closed with exit 0"
assert_file_contains "$SB_STATE/state.prop" "XML_STATUS=skipped" "Mount failure records XML_STATUS=skipped"
assert_file_contains "$SB_STATE/state.prop" "XML_REASON=bind_mount_failed" "Mount failure records reason"

# ---------------------------------------------------------------------------
printf '=== Test 7: User-Space Capability Verifier (verified_active, ignored_by_rom, Binder error) ===\n'
setup_sandbox "t7_verifier"
write_mock_getprop "OS2.0" "" "35" "1" "aurora"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
# Simulate ROM overriding one FEAT_DISPLAY_HZ prop while FEAT_BLUR & XML stay intact
tmp_db="$SB_PROPS_DB.mod"
awk -F '=' '$1 != "ro.miui.support_high_refresh_rate" { print $0 }' "$SB_PROPS_DB" > "$tmp_db"
printf 'ro.miui.support_high_refresh_rate=false\n' >> "$tmp_db"
mv -f "$tmp_db" "$SB_PROPS_DB"

run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_BLUR=verified_active" "Verifier marks matching FEAT_BLUR as verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_XML_PATCHER=verified_active" "Verifier confirms active XML bind-mount in /proc/mounts"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_COLOR_EXPERT=verified_active" "Verifier confirms Custom Color Expert verified_active in XML"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_DISPLAY_HZ=ignored_by_rom" "Verifier detects ROM-overridden FEAT_DISPLAY_HZ as ignored_by_rom"
assert_file_contains "$SB_STATE/overridden_props.list" "FEAT_DISPLAY_HZ|ro.miui.support_high_refresh_rate|true|false" "Verifier logs exact overridden prop diff"
assert_file_contains "$SB_SETTINGS_LOG" "--user 0 get global disable_window_blurs" "Verifier calls settings with --user 0"

# Simulate Android 16 Binder failure on settings get -> must NOT mark FEAT_MULTITASK as ignored_by_rom
cat > "$SB_BIN/settings" <<'EOF'
#!/bin/sh
printf 'cmd: Failure calling service settings: Failed transaction (2147483646)\n'
exit 0
EOF
chmod +x "$SB_BIN/settings"
run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_MULTITASK=verified_active" "Verifier ignores Binder Failure on settings and keeps matching props verified_active"
assert_file_not_contains "$SB_STATE/overridden_props.list" "Failed transaction" "Verifier does not record Binder failure as overridden prop"

# Simulate bind-mount stripped from /proc/mounts -> ignored_by_rom
: > "$SB_PROC_MOUNTS"
run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_XML_PATCHER=ignored_by_rom" "Verifier detects missing bind-mount in /proc/mounts as ignored_by_rom"

# ---------------------------------------------------------------------------
printf '=== Test 8: Transactional Settings Backup (--user 0), Rollback & Uninstall ===\n'
setup_sandbox "t8_settings_tx"
write_mock_getprop "OS3.0" "" "36" "1" "aurora"
write_mock_meminfo "7800000"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

# Seed initial vendor settings: disable_window_blurs=1, stuck HOS3 background_blur_enable=1
printf 'global|disable_window_blurs=1\nsecure|background_blur_enable=1\n' > "$SB_SETTINGS_DB"

run_post_fs_data
run_service
assert_file_contains "$SB_SETTINGS_LOG" "--user 0 get global disable_window_blurs" "Settings TX reads via --user 0"
assert_file_contains "$SB_SETTINGS_LOG" "--user 0 put global disable_window_blurs 0" "Settings TX writes via --user 0"
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "Settings TX applies disable_window_blurs=0 for FEAT_BLUR"
assert_file_contains "$SB_SETTINGS_DB" "secure|background_blur_enable=0" "One-time HOS3 cleanup clears stuck secure/background_blur_enable=1"
assert_file_contains "$SB_SETTINGS_DB" "global|enable_freeform_support=1" "Settings TX applies enable_freeform_support=1 for FEAT_MULTITASK"
assert_file_contains "$SB_STATE/settings_backup.prop" "global|disable_window_blurs=1" "Settings TX backs up original value=1"
assert_file_contains "$SB_STATE/settings_backup.prop" "global|enable_freeform_support=null" "Settings TX backs up originally absent key as null"

# Re-run service.sh: backup MUST remain idempotent (still 1, not overwritten with 0!)
run_service
assert_file_contains "$SB_STATE/settings_backup.prop" "global|disable_window_blurs=1" "Idempotent backup never overwrites original value=1"

# Disable FEAT_MULTITASK and FEAT_BLUR -> automatic rollback on next sync
cat > "$SB_STATE/config.prop" <<'EOF'
FEAT_BLUR=0
FEAT_ANIMATIONS=auto
FEAT_XML_PATCHER=auto
FEAT_MULTITASK=0
FEAT_DISPLAY_HZ=auto
FEAT_GALLERY_PRO=0
FEAT_AOD_UNLOCK=0
EOF
run_service
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=1" "Disabling FEAT_BLUR restores original disable_window_blurs=1"
assert_file_not_contains "$SB_SETTINGS_DB" "global|enable_freeform_support=" "Disabling FEAT_MULTITASK deletes key whose original was null"
assert_file_contains "$SB_SETTINGS_LOG" "--user 0 delete global enable_freeform_support" "Settings TX deletes null-original key via --user 0"

# Verify uninstall.sh rolls back remaining keys and cleans state dir
assert_file_contains "$SB_SETTINGS_DB" "system|deviceLevelList=" "FEAT_ANIMATIONS deviceLevelList setting active before uninstall"
PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/uninstall.sh"
assert_file_not_contains "$SB_SETTINGS_DB" "system|deviceLevelList=" "uninstall.sh rolls back remaining settings before deleting state"
assert_eq "$( [ -d "$SB_STATE" ] && printf 'exists' || printf 'removed' )" "removed" "uninstall.sh removes state directory"

# ---------------------------------------------------------------------------
printf '=== Test 9: WebUI Control Bridge (Granular Whitelist, Verify State & CoreFlow) ===\n'
setup_sandbox "t9_webui_ctl"
write_mock_getprop "OS2.0" "" "35" "1" "aurora"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"
mkdir -p "$SB_CF_DIR"

cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "coreflowd" ] || [ "${1:-}" = "com.android.systemui" ]; then
  printf '9999\n'
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
run_service

_status_out=$(PATH="$SB_BIN:$PATH" \
  CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_COREFLOW_DIR="$SB_CF_DIR" \
  sh "$SB_MOD/lib/webui_ctl.sh" status)
printf '%s\n' "$_status_out" > "$SB/status.out"

assert_file_contains "$SB/status.out" "coreflow_guard=active" "WebUI detects active CoreFlow Thermal Guard"
assert_file_contains "$SB/status.out" "verify_feat_blur=verified_active" "WebUI exposes verified_active status for FEAT_BLUR"
assert_file_contains "$SB/status.out" "xml_status=mounted" "WebUI exposes XML Patcher mounted status"
assert_file_contains "$SB/status.out" "xml_source=$SB_XML_DIR1/aurora.xml" "WebUI exposes discovered XML source path"

# Test tier & granular key whitelist (valid + invalid)
for _tm in auto low balanced_pro flagship; do
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" tier "$_tm" >/dev/null
  assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=${_tm}" "WebUI accepts tier=${_tm}"
done
if PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" tier invalid_tier >/dev/null 2>&1; then
  fail "WebUI should reject invalid tier mode"
else
  pass "WebUI rejects invalid tier mode"
fi

for _gk in FEAT_AOD_UNLOCK FEAT_FLAGSHIP_AUDIO FEAT_FLAGSHIP_SUITE FEAT_BLUR FEAT_ANIMATIONS FEAT_XML_PATCHER FEAT_RRO_OVERLAYS FEAT_VIDEO_DEPTH FEAT_MULTITASK FEAT_DISPLAY_HZ FEAT_COLOR_EXPERT; do
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" set "$_gk" 0 >/dev/null
  assert_file_contains "$SB_STATE/config.prop" "${_gk}=0" "WebUI accepts key ${_gk}=0"
done
if PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_MOTION_PROFILE snappy >/dev/null 2>&1; then
  fail "WebUI should reject removed FEAT_MOTION_PROFILE key"
else
  pass "Standalone: WebUI rejects removed FEAT_MOTION_PROFILE key"
fi
if PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_GALLERY_PRO 1 >/dev/null 2>&1; then
  fail "WebUI should reject removed FEAT_GALLERY_PRO key"
else
  pass "Zero-gimmick: WebUI rejects removed FEAT_GALLERY_PRO key"
fi
if PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" set BAD_KEY 1 >/dev/null 2>&1; then
  fail "WebUI should reject unknown key"
else
  pass "WebUI rejects unknown config key"
fi

: > "$SB_MOD/disable"
printf '2\n' > "$SB_STATE/boot_strikes"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" reset-safemode >/dev/null
assert_eq "$( [ -f "$SB_MOD/disable" ] && printf 'yes' || printf 'no' )" "no" "reset-safemode removes auto-resolved MODDIR/disable"
assert_eq "$(cat "$SB_STATE/boot_strikes")" "0" "reset-safemode resets boot_strikes=0"

# ---------------------------------------------------------------------------
printf '=== Test 10: Clean-Room RRO Staging, Fail-Closed Clear, Verifier & Zero-Gimmick HyperOS 3 Audit ===\n'
setup_sandbox "t10_rro_and_hos3"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 Pro+ 5G"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"

mkdir -p "$SB_MOD/overlays"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUILiteBlur.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceThemeManager.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceMiWallpaper.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceMiuiAod.apk"

cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

cat > "$SB_BIN/cmd" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "overlay" ] && [ "${2:-}" = "list" ]; then
  printf 'com.android.systemui\n[x] org.mystivara.coresurface.overlay.systemui\n'
  printf 'com.android.thememanager\n[x] org.mystivara.coresurface.overlay.thememanager\n'
  printf 'com.miui.miwallpaper\n[x] org.mystivara.coresurface.overlay.miwallpaper\n'
  printf 'com.miui.aod\n[x] org.mystivara.coresurface.overlay.miuiaod\n'
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/cmd"

run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.advanced_visual_release=3" "HyperOS 3 skips dropped legacy persist.sys.advanced_visual_release"
assert_file_contains "$SB_PROPS_LOG" "PURGED:persist.sys.advanced_visual_release" "Cleanup v3 purges leaked persist.sys.advanced_visual_release from /data/property"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.background_blur_status_default=" "HyperOS 3 Flagship does not fight user's Advanced Textures Settings toggle"
assert_file_contains "$SB_PROPS_LOG" "debug.sysui.use_control_center=1" "Verified split Control Center prop is applied"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.background_blur_version=2" "HyperOS 3 avoids forcing blur version 2"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.feature.island=1" "Zero-gimmick: purged placebo persist.sys.feature.island prop"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.hyperai_enabled=true" "Zero-gimmick: purged placebo persist.sys.hyperai_enabled prop"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.aod_limit_disabled=true" "Zero-gimmick: purged placebo persist.sys.aod_limit_disabled prop"
assert_file_contains "$SB_PROPS_LOG" "PURGED:persist.sys.support_window_mishadow" "One-time cleanup purges leaked persist.* keys from /data/property"
assert_eq "$( [ -f "$SB_MOD/system.prop" ] && printf 'exists' || printf 'absent' )" "absent" "Never creates system.prop (strictly memory-only resetprop -n)"
assert_file_contains "$SB_CHCON_LOG" "-R u:object_r:system_file:s0 $SB_MOD/system" "RRO Manager restores SELinux system_file context on staged overlays"
assert_eq "$( [ -f "$SB_MOD/system/product/media/wallpaper/sysui_editor_wallpaper_group/enable_video_depth" ] && printf 'yes' || printf 'no' )" "yes" "Stages zero-byte Lockscreen Video Depth marker in Balance Pro/Pro+"
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceSystemUI.apk" ] && printf 'yes' || printf 'no' )" "yes" "RRO stages CoreSurfaceSystemUI.apk"
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceSystemUILiteBlur.apk" ] && printf 'yes' || printf 'no' )" "no" "RRO skips LiteBlur overlay when full FEAT_BLUR is active"
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceMiuiAod.apk" ] && printf 'yes' || printf 'no' )" "yes" "RRO stages CoreSurfaceMiuiAod.apk by default for Non-LTPO AOD"

CORESURFACE_LIVE_OVERLAY_DIR="$SB_MOD/system/product/overlay" \
CORESURFACE_VIDEO_DEPTH_PATH="$SB_MOD/system/product/media/wallpaper/sysui_editor_wallpaper_group/enable_video_depth" run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_BLUR=verified_active" "HyperOS 3 FEAT_BLUR achieves 100% verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_VIDEO_DEPTH=verified_active" "Verifier marks FEAT_VIDEO_DEPTH as verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_RRO_OVERLAYS=verified_active" "Verifier marks active RRO overlays via cmd overlay list as verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_RRO_ACTIVE=4" "Verifier counts 4/4 active RRO overlays"
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "ROM Compatibility Score reaches 100% when all active features match"

# Low tier keeps SystemUI + ThemeManager RRO but skips heavy MiWallpaper & Video Depth
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" tier low >/dev/null
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceSystemUI.apk" ] && printf 'yes' || printf 'no' )" "yes" "Low tier keeps CoreSurfaceSystemUI.apk"
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceMiWallpaper.apk" ] && printf 'yes' || printf 'no' )" "no" "Low tier skips heavy CoreSurfaceMiWallpaper.apk"
assert_eq "$( [ -e "$SB_MOD/system/product/media/wallpaper/sysui_editor_wallpaper_group/enable_video_depth" ] && printf 'yes' || printf 'no' )" "no" "Low tier skips Video Depth marker"

# Turning FEAT_AOD_UNLOCK=0 removes CoreSurfaceMiuiAod.apk
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_AOD_UNLOCK 0 >/dev/null
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceMiuiAod.apk" ] && printf 'yes' || printf 'no' )" "no" "Disabling FEAT_AOD_UNLOCK=0 removes CoreSurfaceMiuiAod.apk"

# Turning FEAT_RRO_OVERLAYS=0 via webui_ctl immediately unstages RRO APKs for next boot
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_RRO_OVERLAYS 0 >/dev/null
assert_eq "$( [ -d "$SB_MOD/system/product/overlay" ] && printf 'exists' || printf 'cleared' )" "cleared" "Setting FEAT_RRO_OVERLAYS=0 clears staged overlays for next boot"

# Watchdog Safe-Mode (boot_strikes=2) clears system.prop, staged RRO APKs & Video Depth marker fail-closed
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" tier flagship >/dev/null
printf '2\n' > "$SB_STATE/boot_strikes"
run_post_fs_data
assert_eq "$( [ -f "$SB_MOD/system.prop" ] && printf 'exists' || printf 'cleared' )" "cleared" "Watchdog Safe-Mode clears system.prop fail-closed"
assert_eq "$( [ -d "$SB_MOD/system/product/overlay" ] && printf 'exists' || printf 'cleared' )" "cleared" "Watchdog Safe-Mode clears staged RRO overlays fail-closed"
assert_eq "$( [ -e "$SB_MOD/system/product/media/wallpaper/sysui_editor_wallpaper_group/enable_video_depth" ] && printf 'exists' || printf 'cleared' )" "cleared" "Watchdog Safe-Mode clears Video Depth marker fail-closed"

# ---------------------------------------------------------------------------
printf '=== Test 11: 4-Tier Switching, Instant Hot-Sync & Diagnostic Report ===\n'
setup_sandbox "t11_tiers_hotsync"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 5G"
write_mock_meminfo "7800000"
mkdir -p "$SB_MOD/overlays"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
printf 'global|disable_window_blurs=1\n' > "$SB_SETTINGS_DB"

PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" tier flagship >/dev/null
assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=flagship" "tier flagship sets CS_TIER_MODE=flagship"
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "tier flagship immediately hot-syncs settings"
assert_file_not_contains "$SB_SETTINGS_DB" "secure|doze_always_on=" "Unlock-Only policy: CoreSurface never auto-forces secure/doze_always_on"
assert_file_not_contains "$SB_SETTINGS_DB" "secure|aod_mode_time=" "Unlock-Only policy: CoreSurface never auto-forces secure/aod_mode_time"
assert_file_not_contains "$SB_SETTINGS_DB" "system|miui_refresh_rate_adaptive=" "Unlock-Only policy: CoreSurface never auto-forces system/miui_refresh_rate_adaptive"

PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" tier low >/dev/null
assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=low" "tier low sets CS_TIER_MODE=low"
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "tier low STILL keeps standard blur enabled"

PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" hot-sync >/dev/null
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "hot-sync applies settings without reboot"

_diag=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" diag-report)
printf '%s\n' "$_diag" > "$SB/diag.txt"
assert_file_contains "$SB/diag.txt" "=== CoreSurface v1.6.3 Standalone Diagnostic Report ===" "diag-report outputs structured Standalone v1.6.3 header"
assert_file_contains "$SB/diag.txt" "Custom Color Expert:" "diag-report includes Custom Color Expert status"
assert_file_contains "$SB/diag.txt" "AOD Unlock:" "diag-report includes AOD Unlock status"

if PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" sh "$SB_MOD/lib/webui_ctl.sh" preset invalid-mode >/dev/null 2>&1; then
  fail "WebUI should reject unknown preset name"
else
  pass "WebUI rejects unknown preset name"
fi

# ---------------------------------------------------------------------------
printf '=== Test 12: Custom Color Expert Always-On (All Modes) & Non-LTPO AOD XML ===\n'
setup_sandbox "t12_color_expert_and_aod"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
cat > "$SB_XML_DIR1/aurora.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_display_expert_mode">false</bool>
    <bool name="support_screen_effect">true</bool>
    <bool name="support_double_tap_to_wake">true</bool>
    <bool name="support_aod">false</bool>
</features>
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

# Even in Low mode (Redmi Note 15 5G), Custom Color Expert & Non-LTPO AOD XML tags are enabled,
# while support_advanced_textures is NOT injected!
run_post_fs_data
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_display_expert_mode">true</bool>' "Low mode upgrades support_display_expert_mode -> true"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_screen_effect">true</bool>' "Preserves stock Vivid/Saturated/Standard tag"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_advanced_textures' "Low mode never adds support_advanced_textures"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="aod_support_keycode_goto_dismiss">true</bool>' "Non-LTPO AOD adds aod_support_keycode_goto_dismiss=true"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_aod_fullscreen' "HyperOS 3 still skips support_aod_fullscreen"

run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_COLOR_EXPERT=verified_active" "Verifier confirms FEAT_COLOR_EXPERT as verified_active in Low mode"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_AOD_UNLOCK=verified_active" "Verifier confirms FEAT_AOD_UNLOCK as verified_active via XML"

# ---------------------------------------------------------------------------
printf '=== Test 13: Standalone Upgrade Hygiene (One-Time Legacy CoreSurfaceEngine Cleanup) ===\n'
setup_sandbox "t13_standalone_upgrade_cleanup"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 Pro+ 5G"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"
printf 'CS_TIER_MODE=auto\n' > "$SB_STATE/config.prop"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

SB_PM_LOG="$SB/pm.calls"
: > "$SB_PM_LOG"
cat > "$SB_BIN/pm" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_PM_LOG"
case "\$1" in
  path)
    if [ ! -f "$SB_STATE/.removed_legacy_engine_v13" ]; then
      printf 'package:/data/app/org.mystivara.coresurface.engine/base.apk\n'
      exit 0
    fi
    exit 1
    ;;
  uninstall)
    printf 'Success\n'
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "$SB_BIN/pm"

run_post_fs_data
run_service
assert_file_contains "$SB_PM_LOG" "uninstall org.mystivara.coresurface.engine" "service.sh automatically removes legacy CoreSurfaceEngine.apk on first boot after upgrade"
assert_eq "$( [ -f "$SB_STATE/.removed_legacy_engine_v13" ] && printf 'yes' || printf 'no' )" "yes" "service.sh writes idempotent .removed_legacy_engine_v13 marker"

# Second boot must skip pm completely (zero overhead)
: > "$SB_PM_LOG"
run_service
assert_eq "$(wc -l < "$SB_PM_LOG" | tr -d ' ')" "0" "Second boot skips legacy engine cleanup completely (0 pm calls)"

# ---------------------------------------------------------------------------
printf '=== Test 14: Interactive Volume Up / Volume Down 4-Tier Installer (customize.sh) ===\n'
setup_sandbox "t14_volkey_installer"
cp "$REPO_ROOT/customize.sh" "$SB_MOD/"
mkdir -p "$SB_MOD/overlays"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceThemeManager.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceMiWallpaper.apk"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceMiuiAod.apk"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"

# Mock getevent sequence: Vol+ (1->2), Vol+ (2->3 balanced_pro), Vol- (confirm tier)
SB_VK_STEP="$SB/vk.step"
printf '0\n' > "$SB_VK_STEP"
cat > "$SB_BIN/getevent" <<EOF
#!/bin/sh
n=\$(cat "$SB_VK_STEP")
n=\$((n + 1))
printf '%s\n' "\$n" > "$SB_VK_STEP"
case "\$n" in
  1|2) printf '/dev/input/event1: EV_KEY KEY_VOLUMEUP DOWN\n' ;;
  3)   printf '/dev/input/event1: EV_KEY KEY_VOLUMEDOWN DOWN\n' ;;
esac
exit 0
EOF
chmod +x "$SB_BIN/getevent"

PATH="$SB_BIN:$PATH" MODPATH="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/customize.sh" >/dev/null
assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=balanced_pro" "Volume Up x2 + Volume Down selects balanced_pro tier"
assert_eq "$( [ -f "$SB_MOD/system/product/overlay/CoreSurfaceMiWallpaper.apk" ] && printf 'yes' || printf 'no' )" "yes" "customize.sh stages balanced_pro RRO overlays immediately after volume selection"

# Non-interactive fallback leaves CS_TIER_MODE=auto cleanly without hanging
setup_sandbox "t14_noninteractive"
cp "$REPO_ROOT/customize.sh" "$SB_MOD/"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
PATH="$SB_BIN:$PATH" MODPATH="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_NONINTERACTIVE=1 sh "$SB_MOD/customize.sh" >/dev/null
assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=auto" "Non-interactive install preserves default CS_TIER_MODE=auto cleanly"

# ---------------------------------------------------------------------------
printf '=== Test 15: Device Logic & OS/System Bug Detector ===\n'
setup_sandbox "t15_os_bug_logic"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
mkdir -p "$SB_MOD/overlays"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
# Seed pre-existing stale XML mount + leaked persist prop + vendor blur throttle
printf '/dev/block/dm-0 /product/etc/device_features/kunzite.xml ext4 ro 0 0\n' > "$SB_PROC_MOUNTS"
printf 'persist.sys.advanced_visual_release=3\nro.sf.blurs_are_expensive=1\n' > "$SB_PROPS_DB"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
assert_file_contains "$SB_STATE/os_bugs.state" "HOS3_ADVTEX_TOAST_RECENTS" "Device Logic detects HyperOS 3 Advanced Textures Toast/Recents bug"
assert_file_contains "$SB_STATE/os_bugs.state" "HOS3_AOD_FULLSCREEN_CRASH" "Device Logic detects HyperOS 3 fullscreen AOD crash risk"
assert_file_contains "$SB_STATE/os_bugs.state" "SDK35_ROOT_BINDER_GUARD" "Device Logic detects Android 16 root Binder restriction"
assert_file_contains "$SB_STATE/os_bugs.state" "SOFT_REBOOT_STALE_XML" "Device Logic detects stale soft-reboot XML mount"
assert_file_contains "$SB_STATE/os_bugs.state" "NON_LTPO_AOD_10S_CAP" "Device Logic detects Non-LTPO 10s AOD cap"
assert_file_contains "$SB_STATE/os_bugs.state" "VENDOR_BLUR_LOWRAM_THROTTLE" "Device Logic detects vendor blurs_are_expensive throttle"
assert_file_contains "$SB_STATE/os_bugs.state" "LEAKED_PERSIST_PROPS" "Device Logic detects leaked persist.sys.advanced_visual_release"

# Post-boot late scan detects missing meta-overlayfs when staged APK is absent from live overlay dir
CORESURFACE_LIVE_OVERLAY_DIR="$SB/empty_live_overlay" \
  run_service
assert_file_contains "$SB_STATE/os_bugs.state" "MISSING_META_OVERLAYFS" "Late Device Logic detects missing meta-overlayfs metamodule"

_diag15=$(PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" diag-report)
printf '%s\n' "$_diag15" > "$SB/diag15.txt"
assert_file_contains "$SB/diag15.txt" "OS Bug Logic: detected=" "diag-report prints OS Bug Logic line"
assert_file_not_contains "$SB/diag15.txt" "OS Bug Logic: detected= mitigated=" "diag-report populates OS Bug Logic counts instead of blank values"
assert_file_contains "$SB/diag15.txt" "HOS3_ADVTEX_TOAST_RECENTS" "diag-report includes detected OS Bug Logic CSV list"

# ---------------------------------------------------------------------------
printf '=== Test 16: Immutable Stock Snapshot (No Flagship Self-Misclassification) & Never-Downgrade ===\n'
setup_sandbox "t16_stock_snapshot"
write_mock_getprop "OS3.0" "" "36" "1" "nonflag" "POCO F7 Ultra"
write_mock_meminfo "11800000"
write_sample_xml "$SB_XML_DIR1/nonflag.xml"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
assert_file_contains "$SB_STATE/stock_caps.prop" "STOCK_DEVICE_LEVEL=1" "Early boot snapshots true factory STOCK_DEVICE_LEVEL=1"
assert_file_contains "$SB_STATE/stock_caps.prop" "STOCK_HAS_BLUR=0" "Early boot snapshots true factory STOCK_HAS_BLUR=0"
assert_file_contains "$SB_STATE/state.prop" "EFF_TIER=flagship" "12GB non-native device resolves flagship tier at post-fs-data"

# Simulate bind-mount now exposing CoreSurface's patched XML (device_level=3 + blur=true) at original XML path
cp "$SB_STATE/work/device_features.xml" "$SB_XML_DIR1/nonflag.xml"

# Late boot service.sh and WebUI MUST reuse stock_caps.prop and NOT misclassify as motion_only!
run_service
assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "service.sh keeps flagship blur setting (never misclassified as motion_only)"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_BLUR=verified_active" "service.sh verifies FEAT_BLUR active instead of skipping"

_st16=$(PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  sh "$SB_MOD/lib/webui_ctl.sh" status)
printf '%s\n' "$_st16" > "$SB/status16.out"
assert_file_contains "$SB/status16.out" "detected_tier=flagship" "WebUI preserves true detected_tier=flagship after XML bind-mount"
assert_file_contains "$SB/status16.out" "eff_tier=flagship" "WebUI preserves true eff_tier=flagship after XML bind-mount"

# Never-Downgrade on persist.sys.deviceLevelList when user selects low tier on stock c:3,g:3
setup_sandbox "t16_nd_levellist"
write_mock_getprop "OS3.0" "" "36" "1" "middev" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
printf 'persist.sys.deviceLevelList=v:1,c:3,g:3\n' > "$SB_PROPS_DB"
printf 'CS_TIER_MODE=low\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "persist.sys.deviceLevelList=v:1,c:3,g:3" "Never-Downgrade preserves stock c:3,g:3 even in low tier"

# ---------------------------------------------------------------------------
printf '=== Test 17: Android 16 su 2000 Transactional Settings Fallback ===\n'
setup_sandbox "t17_binder_su2000"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 Pro+ 5G"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

# Mock settings that rejects direct UID 0 calls (Android 16 Binder) and only succeeds under SU2000_ACTIVE=1
cat > "$SB_BIN/settings" <<EOF
#!/bin/sh
if [ "\${SU2000_ACTIVE:-0}" != "1" ]; then
  printf 'Failure calling service settings: Failed transaction (2147483646)\n' >&2
  exit 1
fi
printf '%s\n' "\$*" >> "$SB_SETTINGS_LOG"
if [ "\${1:-}" = "--user" ]; then
  shift 2
fi
cmd=\${1:-}
ns=\${2:-}
key=\${3:-}
val=\${4:-}
id="\${ns}|\${key}"
case "\$cmd" in
  get)
    out=\$(awk -F '=' -v id="\$id" '\$1 == id { sub(/^[^=]*=/, ""); print; exit }' "$SB_SETTINGS_DB" 2>/dev/null || true)
    if [ -z "\$out" ]; then printf 'null\n'; else printf '%s\n' "\$out"; fi
    ;;
  put)
    tmp="$SB_SETTINGS_DB.tmp.\$\$"
    awk -F '=' -v id="\$id" '\$1 != id { print \$0 }' "$SB_SETTINGS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
    printf '%s=%s\n' "\$id" "\$val" >> "\$tmp"
    mv -f "\$tmp" "$SB_SETTINGS_DB"
    ;;
  delete)
    tmp="$SB_SETTINGS_DB.tmp.\$\$"
    awk -F '=' -v id="\$id" '\$1 != id { print \$0 }' "$SB_SETTINGS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
    mv -f "\$tmp" "$SB_SETTINGS_DB"
    ;;
esac
exit 0
EOF
chmod +x "$SB_BIN/settings"

cat > "$SB_BIN/su" <<'EOF'
#!/bin/sh
if [ "$1" = "2000" ] && [ "$2" = "-c" ]; then
  SU2000_ACTIVE=1 sh -c "$3"
  exit $?
fi
exit 1
EOF
chmod +x "$SB_BIN/su"

printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
run_service

assert_file_contains "$SB_SETTINGS_DB" "global|disable_window_blurs=0" "su 2000 -c fallback writes global/disable_window_blurs=0 cleanly when UID 0 Binder fails"
assert_file_contains "$SB_SETTINGS_DB" "system|deviceLevelList=v:1,c:3,g:3" "su 2000 -c fallback writes system/deviceLevelList=v:1,c:3,g:3 cleanly"

# ---------------------------------------------------------------------------
printf '=== Test 18: Safe-Mode, action.sh Standalone Report & Clean Uninstall ===\n'
setup_sandbox "t18_safemode_action_uninstall"
write_mock_getprop "OS3.0" "" "36" "1" "aurora" "Redmi Note 15 Pro+ 5G"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/aurora.xml"

# Trigger Safe-Mode (strike 2): post-fs-data applies 0 props cleanly
printf '2\n' > "$SB_STATE/boot_strikes"
run_post_fs_data
assert_eq "$(wc -l < "$SB_PROPS_LOG" | tr -d ' ')" "0" "Safe-Mode post-fs-data executes strictly 0 resetprop calls"
run_service

# Test action.sh runs cleanly and produces standalone diagnostic report
_act_out=$(PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/action.sh")
printf '%s\n' "$_act_out" > "$SB/action.out"
assert_file_contains "$SB/action.out" "CoreSurface v1.6.3 - Live Sync & Diagnostics" "action.sh prints live sync banner"
assert_file_contains "$SB/action.out" "=== CoreSurface v1.6.3 Standalone Diagnostic Report ===" "action.sh runs standalone diagnostic report cleanly"

# Test uninstall.sh cleanly removes state directory
PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  sh "$SB_MOD/uninstall.sh"
assert_eq "$( [ -d "$SB_STATE" ] && printf 'exists' || printf 'removed' )" "removed" "uninstall.sh removes state directory cleanly"

# ---------------------------------------------------------------------------
printf '=== Test 19: Flagship Computility (Level 6/4) Re-Assertion, system/deviceLevelList & Non-LTPO AOD Keycode-Goto Flip ===\n'
setup_sandbox "t19_computility_and_aod_always"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
cat > "$SB_XML_DIR1/kunzite.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">false</bool>
    <integer name="device_level">1</integer>
    <bool name="support_aod">true</bool>
    <bool name="is_only_support_keycode_goto">true</bool>
    <bool name="support_screen_effect">true</bool>
</features>
EOF
printf 'CS_TIER_MODE=flagship\nFEAT_AOD_UNLOCK=1\n' > "$SB_STATE/config.prop"
printf 'persist.sys.computility.cpulevel=2\npersist.sys.computility.gpulevel=2\n' > "$SB_PROPS_DB"
printf 'system|deviceLevelList=v:1,c:2,g:2\n' > "$SB_SETTINGS_DB"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computility.cpulevel=6" "Flagship sets persist.sys.computility.cpulevel=6"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computility.gpulevel=6" "Flagship sets persist.sys.computility.gpulevel=6"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computility.version=2025" "Flagship sets persist.sys.computility.version=2025"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computilityV2.cpulevel=4" "Flagship sets persist.sys.computilityV2.cpulevel=4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computilityV2.gpulevel=4" "Flagship sets persist.sys.computilityV2.gpulevel=4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computilityV2.devicelevel=4" "Flagship sets persist.sys.computilityV2.devicelevel=4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.hyper_transition_v=3" "Flagship sets persist.sys.hyper_transition_v=3"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.shell_anim_enable_fcb=true" "Flagship sets ro.miui.shell_anim_enable_fcb=true"
assert_file_contains "$SB_PROPS_LOG" "persist.hyper.barfollow_anim=true" "Flagship sets persist.hyper.barfollow_anim=true"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="is_only_support_keycode_goto">false</bool>' "Non-LTPO AOD flips is_only_support_keycode_goto true -> false to unlock Always/Scheduled"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'is_video_screen' "Non-LTPO AOD omits is_video_screen to prevent FOD fade-out white flash"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_aod_aon' "Non-LTPO AOD omits support_aod_aon to prevent AON Doze blink"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_hdr_hbm_brighten' "Flagship Suite omits panel HBM brighten override to prevent FOD white flash"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_screen_effect">true</bool>' "Protected stock display tag remains untouched"

# Simulate HyperOS ComputilityService resetting cpulevel & gpulevel back to 2 during boot
tmp_db="$SB_PROPS_DB.reverted"
awk -F '=' '$1 != "persist.sys.computility.cpulevel" && $1 != "persist.sys.computility.gpulevel" { print $0 }' "$SB_PROPS_DB" > "$tmp_db"
printf 'persist.sys.computility.cpulevel=2\npersist.sys.computility.gpulevel=2\n' >> "$tmp_db"
mv -f "$tmp_db" "$SB_PROPS_DB"

run_service
assert_file_contains "$SB_PROPS_DB" "persist.sys.computility.cpulevel=6" "service.sh re-asserts persist.sys.computility.cpulevel=6 after ComputilityService boot overwrite"
assert_file_contains "$SB_PROPS_DB" "persist.sys.computility.gpulevel=6" "service.sh re-asserts persist.sys.computility.gpulevel=6 after ComputilityService boot overwrite"
assert_file_contains "$SB_SETTINGS_DB" "system|deviceLevelList=v:1,c:3,g:3" "service.sh syncs settings system/deviceLevelList=v:1,c:3,g:3 for Control Center"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_ANIMATIONS=verified_active" "Verifier confirms FEAT_ANIMATIONS verified_active with computility level 6"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_AOD_UNLOCK=verified_active" "Verifier confirms FEAT_AOD_UNLOCK verified_active via is_only_support_keycode_goto=false"

# Verify uninstall cleanly restores original system/deviceLevelList=v:1,c:2,g:2
PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  sh "$SB_MOD/uninstall.sh"
assert_file_contains "$SB_SETTINGS_DB" "system|deviceLevelList=v:1,c:2,g:2" "uninstall.sh restores original system/deviceLevelList cleanly"

# ---------------------------------------------------------------------------
printf '=== Test 20: Flagship Audio & Speaker Enhancement + Flagship Exclusive Porting Suite ===\n'
setup_sandbox "t20_flagship_audio_and_porting_suite"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 Pro"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

run_post_fs_data
# Complete HyperOS 3 Advanced Textures v4 contract on Max Flagship (eliminates black Recent Apps & stiff parallel anim while keeping -1 Screen blink-free)
assert_file_contains "$SB_PROPS_LOG" "persist.sys.sf.disable_blurs=false" "Blur contract sets persist.sys.sf.disable_blurs=false"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.launcher_blur_supported=true" "Non-flagship HOS 3 omits launcher_blur_supported to prevent -1 Screen black blink"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.background_blur_setting=1" "Blur contract omits conflicting user-toggle background_blur_setting prop"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.advanced_visual_release=4" "HyperOS 3 Flagship sets native Advanced Textures release=4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.mi_shadow_supported=true" "Max Flagship completes mi_shadow_supported=true for Advanced Textures v4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_window_mishadow=true" "Max Flagship completes support_window_mishadow=true for Advanced Textures v4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_window_smoothcorner=true" "HyperOS 3 Flagship sets support_window_smoothcorner=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_view_smoothcorner=true" "Max Flagship restores support_view_smoothcorner=true for fluid parallel corner morphing"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.multi_task.mask_blur_enable=true" "Max Flagship restores multi_task.mask_blur_enable=true to prevent black Recent Apps"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.feature.island.shader=false" "Max Flagship never cripples HyperIsland shader"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.backdrop_sampling_enabled=true" "Max Flagship restores backdrop_sampling_enabled=true for Advanced Textures v4"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.add_blurnoise_supported=true" "Max Flagship restores add_blurnoise_supported=true for Advanced Textures v4"
# Audio & Speaker props (100% real user-space; zero hardware-locked gimmicks)
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.spk.clean=true" "Flagship Audio sets ro.vendor.audio.spk.clean=true"
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.sfx.scenario=true" "Flagship Audio sets ro.vendor.audio.sfx.scenario=true"
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.voice.change.support=true" "Flagship Audio sets ro.vendor.audio.voice.change.support=true"
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.hifi=true" "Zero-gimmick Audio omits hardware-locked ro.vendor.audio.hifi"
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.spk.stereo=true" "Zero-gimmick Audio omits redundant ro.vendor.audio.spk.stereo"
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.dolby.dax.support=true" "Zero-gimmick Audio omits vendor-owned dolby.dax.support"
assert_file_not_contains "$SB_PROPS_LOG" "ro.audio.spatializer_enabled=true" "Zero-gimmick Audio omits hardware-locked spatializer_enabled"
# Audio XML tags
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<bool name="support_hifi">true</bool>' "Zero-gimmick Audio XML omits hardware-locked support_hifi"
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<bool name="support_dolby">true</bool>' "Zero-gimmick Audio XML omits vendor-owned support_dolby"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_sound_assist">true</bool>' "Flagship Audio XML enables support_sound_assist"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_24bit_record">true</bool>' "Flagship Audio XML enables support_24bit_record"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_stereo_record">true</bool>' "Flagship Audio XML enables support_stereo_record"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_interview_record_param">true</bool>' "Flagship Audio XML enables studio interview mic mode"
# Flagship Porting Suite props
assert_file_contains "$SB_PROPS_LOG" "ro.miui.ui.font.animation=enable" "Flagship Suite sets ro.miui.ui.font.animation=enable"
assert_file_contains "$SB_PROPS_LOG" "ro.multiwin.fulldecor_support=true" "Flagship Suite sets ro.multiwin.fulldecor_support=true"
assert_file_contains "$SB_PROPS_LOG" "ro.product.camera.livephoto.support=3" "Flagship Suite sets ro.product.camera.livephoto.support=3"
assert_file_contains "$SB_PROPS_LOG" "ro.camera.sound.forced=0" "Flagship Suite allows muting camera shutter sound"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.power_mode_support=true" "Flagship Suite sets persist.sys.power_mode_support=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.launch_response_optimization.enable=true" "Flagship Suite sets persist.sys.launch_response_optimization.enable=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_ai_wakeup_effect=true" "Flagship Suite sets AI wakeup effect"
assert_file_contains "$SB_PROPS_LOG" "persist.vendor.night.charge=true" "Flagship Suite sets optimized Night Charge"
assert_file_contains "$SB_PROPS_LOG" "persist.vendor.battery.ai.predict=true" "Flagship Suite sets AI Battery Prediction"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.translate.state.supportAiSubtitles=true" "Flagship Suite sets supportAiSubtitles=true"
# Flagship Porting Suite XML tags (zero-gimmick: omits dummy AI HDR/Super-Res/TrueTone; keeps real features)
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_super_resolution' "Zero-gimmick Suite omits hardware-locked support_super_resolution"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_hdr_enhance' "Zero-gimmick Suite omits hardware-locked support_hdr_enhance"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_truetone' "Zero-gimmick Suite omits RGB-sensor-dependent support_truetone"
assert_file_not_contains "$REPO_ROOT/overlays-src/systemui-ui/res/values/bools.xml" 'support_aod_linkage_anim' "SystemUI RRO omits support_aod_linkage_anim to prevent 30Hz Video-Mode AOD wake blink"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="is_support_video_tool_box">true</bool>' "Flagship Suite XML enables is_support_video_tool_box"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_wild_boost">true</bool>' "Flagship Suite XML enables support_wild_boost"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_game_gunsight">true</bool>' "Flagship Suite XML enables support_game_gunsight"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_gallery_hdr">true</bool>' "Flagship Suite XML enables Gallery HDR"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="gallery_support_dolby">true</bool>' "Flagship Suite XML enables Gallery Dolby"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_local_ocr">true</bool>' "Flagship Suite XML enables on-device Local OCR"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_miplay_cast_privacy">true</bool>' "Flagship Suite XML enables MiPlay Cast Privacy"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_voip_record">true</bool>' "Flagship Suite XML enables VoIP Call Recording"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_super_wallpaper">true</bool>' "Flagship Suite XML enables Super Wallpaper Personalization gate"
assert_file_contains "$SB_STATE/work/device_features.xml" '<integer name="support_inner_record">1</integer>' "Flagship Suite XML enables Internal Audio Recording"

run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_FLAGSHIP_AUDIO=verified_active" "Verifier marks FEAT_FLAGSHIP_AUDIO=verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_FLAGSHIP_SUITE=verified_active" "Verifier marks FEAT_FLAGSHIP_SUITE=verified_active"

# WebUI status & set whitelist
_t20_status=$(PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" status)
printf '%s\n' "$_t20_status" > "$SB/t20_status.out"
assert_file_contains "$SB/t20_status.out" "eff_feat_flagship_audio=1" "WebUI status reports eff_feat_flagship_audio=1"
assert_file_contains "$SB/t20_status.out" "eff_feat_flagship_suite=1" "WebUI status reports eff_feat_flagship_suite=1"
assert_file_contains "$SB/t20_status.out" "verify_feat_flagship_audio=verified_active" "WebUI status reports verify_feat_flagship_audio=verified_active"
assert_file_contains "$SB/t20_status.out" "verify_feat_flagship_suite=verified_active" "WebUI status reports verify_feat_flagship_suite=verified_active"

PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_FLAGSHIP_AUDIO 0 >/dev/null
assert_file_contains "$SB_STATE/config.prop" "FEAT_FLAGSHIP_AUDIO=0" "WebUI set accepts FEAT_FLAGSHIP_AUDIO=0"
PATH="$SB_BIN:$PATH" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_STATE_DIR="$SB_STATE" \
  CORESURFACE_MEMINFO="$SB_MEMINFO" sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_FLAGSHIP_SUITE 0 >/dev/null
assert_file_contains "$SB_STATE/config.prop" "FEAT_FLAGSHIP_SUITE=0" "WebUI set accepts FEAT_FLAGSHIP_SUITE=0"

# Lite tier: Audio ON by default, Porting Suite & Advanced Textures v4 OFF by default
setup_sandbox "t20b_lite_audio_on_suite_off"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "5500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf 'CS_TIER_MODE=low\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.advanced_visual_release=4" "Lite tier skips Advanced Textures v4 release=4"
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.spk.clean=true" "Lite tier keeps optional Flagship Audio OFF by default (smart auto)"
assert_file_not_contains "$SB_PROPS_LOG" "ro.miui.ui.font.animation=enable" "Lite tier keeps heavy Flagship Porting Suite OFF by default"
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<bool name="support_sound_assist">true</bool>' "Lite tier XML skips optional Audio support_sound_assist by default"
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<bool name="support_wild_boost">true</bool>' "Lite tier XML skips Flagship Porting Suite tags"

# Native Flagship Passthrough (motion_only): skips both Audio & Porting Suite overrides
setup_sandbox "t20c_native_flagship_skips_audio_suite"
write_mock_getprop "OS3.0" "" "36" "1" "houji" "Xiaomi 15 Ultra"
write_mock_meminfo "15600000"
printf 'ro.miui.device_level=3\nro.surface_flinger.supports_background_blur=1\n' > "$SB_PROPS_DB"
cat > "$SB_XML_DIR1/houji.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">true</bool>
    <integer name="device_level">3</integer>
    <bool name="support_aod">true</bool>
</features>
EOF
printf 'CS_TIER_MODE=auto\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.spk.clean=true" "Native Flagship motion_only skips Flagship Audio prop overrides"
assert_file_not_contains "$SB_PROPS_LOG" "ro.miui.ui.font.animation=enable" "Native Flagship motion_only skips Flagship Suite prop overrides"

# ---------------------------------------------------------------------------
printf '=== Test 21: HyperOS 4.0 (Android 17) Bionic Material & Never-Downgrade Visual Release ===\n'
setup_sandbox "t21_hyperos4_bionic_material"
write_mock_getprop "OS4.0" "" "37" "1" "malachite" "Redmi Note 16 Pro"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/malachite.xml"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "persist.sys.advanced_visual_release=5" "HyperOS 4 Flagship sets native advanced_visual_release=5"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.bionic_material_supported=true" "HyperOS 4 Flagship enables persist.sys.bionic_material_supported=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computility.cpulevel=6" "HyperOS 4 Flagship sets computility cpulevel=6"
assert_file_not_contains "$SB_STATE/os_bugs.state" "LEAKED_PERSIST_PROPS" "HyperOS 4 does not falsely flag native release=5 as leaked prop"

# Simulate HyperOS 4 boot service overwriting persist.sys.advanced_visual_release back to 3 -> service.sh re-asserts 5
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
tmp_db="$SB_PROPS_DB.hos4"
awk -F '=' '$1 != "persist.sys.advanced_visual_release" { print $0 }' "$SB_PROPS_DB" > "$tmp_db"
printf 'persist.sys.advanced_visual_release=3\n' >> "$tmp_db"
mv -f "$tmp_db" "$SB_PROPS_DB"
run_service
assert_file_contains "$SB_PROPS_DB" "persist.sys.advanced_visual_release=5" "service.sh re-asserts persist.sys.advanced_visual_release=5 on HyperOS 4 after boot overwrite"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_PROPS_OVERRIDDEN=0" "HyperOS 4 achieves 0 overridden props after re-assertion"
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "HyperOS 4 reaches 100% compatibility score after re-assertion"

# Future HyperOS 4.1+ ROM with stock advanced_visual_release=6 must NEVER be downgraded to 5
setup_sandbox "t21b_hyperos4_never_downgrade_avr6"
write_mock_getprop "OS4.1" "" "37" "1" "malachite" "Redmi Note 16 Pro"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/malachite.xml"
printf 'persist.sys.advanced_visual_release=6\n' > "$SB_PROPS_DB"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "persist.sys.advanced_visual_release=6" "HyperOS 4.1+ Never-Downgrade preserves stock advanced_visual_release=6"
assert_file_not_contains "$SB_STATE/os_bugs.state" "LEAKED_PERSIST_PROPS" "HyperOS 4.1+ release=6 is not flagged as leaked"

# ---------------------------------------------------------------------------
printf '=== Test 22: Zero-Hesitation App Launch Props Across Tiers ===\n'
setup_sandbox "t22_launch_props"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "ro.launcher.blur.appLaunch=1" "Max Flagship enables full app-launch parallel blur curve (ro.launcher.blur.appLaunch=1)"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.launch_response_optimization.enable=true" "Launch response optimization enabled on Flagship tier"

# Lite tier also gets launch_response_optimization & appLaunch=0 + trims HyperIsland shader
setup_sandbox "t22b_lite_launch_opt"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "5500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf 'CS_TIER_MODE=low\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "ro.launcher.blur.appLaunch=0" "Lite tier keeps ro.launcher.blur.appLaunch=0"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.feature.island.shader=false" "Lite tier trims heavy HyperIsland shader for ultra-light 60Hz priority"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.launch_response_optimization.enable=true" "Lite tier also receives zero-cost launch response optimization"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.shell_anim_enable_fcb=true" "Lite tier receives zero-GPU-cost Frame Callback Booster (FCB)"

# Native flagship GPU (device_level=3) retains ro.launcher.blur.appLaunch=1
setup_sandbox "t22c_flagship_gpu_applaunch"
write_mock_getprop "OS3.0" "" "36" "1" "houji" "Xiaomi 15 Ultra"
write_mock_meminfo "15600000"
printf 'ro.miui.device_level=3\n' > "$SB_PROPS_DB"
write_sample_xml "$SB_XML_DIR1/houji.xml"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "ro.launcher.blur.appLaunch=1" "Native flagship GPU (device_level=3) keeps ro.launcher.blur.appLaunch=1"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.multi_task.mask_blur_enable=true" "Native flagship GPU retains Recents mask blur"

# ---------------------------------------------------------------------------
printf '=== Test 23: v1.6.3 Release Metadata, English UI Localization, Zero Scale Hacks & Binder Circuit-Breaker ===\n'
setup_sandbox "t23_v140_english_and_binder_cb"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"

assert_file_contains "$REPO_ROOT/module.prop" "version=v1.6.3" "module.prop is at v1.6.3"
assert_file_contains "$REPO_ROOT/module.prop" "versionCode=163" "module.prop is at versionCode=163"
assert_file_contains "$REPO_ROOT/webroot/index.html" '<html lang="en">' "WebUI declares English locale (lang=en)"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'v1.6.3' "WebUI displays v1.6.3 badge"
assert_file_contains "$REPO_ROOT/customize.sh" 'SELECT CORESURFACE TIER MODE' "Volume-key installer prompts are in English"
assert_file_not_contains "$REPO_ROOT/lib/settings_tx.sh" 'window_animation_scale' "CoreSurface never touches Developer Options window_animation_scale"
assert_file_not_contains "$REPO_ROOT/lib/settings_tx.sh" 'transition_animation_scale' "CoreSurface never touches Developer Options transition_animation_scale"
assert_file_not_contains "$REPO_ROOT/lib/settings_tx.sh" 'animator_duration_scale' "CoreSurface never touches Developer Options animator_duration_scale"

# Verify fast Binder circuit-breaker in lib/settings_tx.sh prevents 40+ wasted forks & log spam
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
SB_SETTINGS_CALLS="$SB/settings_calls.log"
: > "$SB_SETTINGS_CALLS"
cat > "$SB_BIN/settings" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_SETTINGS_CALLS"
printf 'cmd: Failure calling service settings: Failed transaction (2147483646)\n' >&2
exit 1
EOF
chmod +x "$SB_BIN/settings"
rm -f "$SB_BIN/cmd" "$SB_BIN/su"

run_service
_call_cnt=$(wc -l < "$SB_SETTINGS_CALLS" | tr -d ' ')
assert_eq "$( [ "$_call_cnt" -ge 1 ] && [ "$_call_cnt" -le 4 ] && printf 'fast' || printf 'unexpected:%s' "$_call_cnt" )" "fast" "Binder circuit-breaker stops wasted settings subprocess retries (1..4 calls total)"
assert_file_contains "$SB_STATE/coresurface.log" "skipping settings writes cleanly" "Settings TX logs clean single-line Binder circuit-breaker skip"
assert_file_not_contains "$SB_STATE/coresurface.log" "WARN: settings get" "Settings TX does not spam WARN lines on Android 15/16 root Binder block"
assert_file_not_contains "$SB_STATE/coresurface.log" "Verifier: settings service rejected Binder call" "Verifier respects CS_SETTINGS_BINDER_FAILED without redundant Binder retry"

# Second run in the same boot hits per-boot Binder cache -> strictly 0 settings calls!
: > "$SB_SETTINGS_CALLS"
run_service
assert_eq "$(wc -l < "$SB_SETTINGS_CALLS" | tr -d ' ')" "0" "Per-boot Binder cache skips settings calls completely on subsequent runs (0 calls)"

# ---------------------------------------------------------------------------
printf '=== Test 24: Full-Stack Lightness, Audio HAL Never-Fight, Batch getprop & Balanced Pro Parallel Sweep ===\n'
setup_sandbox "t24_fullstack_perfection"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 Pro"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf 'ro.vendor.audio.soundfx.type=dolby\n' > "$SB_PROPS_DB"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data

assert_file_contains "$SB_PROPS_LOG" "persist.sys.multi_task.mask_blur_enable=true" "Max Flagship keeps Recents mask blur enabled to prevent black Recents under Advanced Textures"
assert_file_not_contains "$SB_PROPS_LOG" "ro.vendor.audio.soundfx.type=mi" "Audio Never-Downgrade preserves factory stock ro.vendor.audio.soundfx.type=dolby"
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.sfx.independentequalizer=true" "Flagship Audio unlocks zero-overhead 10-band Graphic EQ"
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.sfx.earadj=true" "Flagship Audio unlocks earphone acoustic calibration"
assert_file_contains "$SB_PROPS_LOG" "ro.vendor.audio.game.effect=true" "Flagship Audio unlocks Game Turbo audio enhancement"
assert_file_not_contains "$SB_PROPS_LOG" "persist.vendor.audio.misound.disable" "Audio HAL Never-Fight omits persist.vendor.audio.misound.disable so Dolby/audioserver never clashes"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_sound_effect">true</bool>' "Flagship Audio XML enables support_sound_effect"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_audio_share">true</bool>' "Flagship Audio XML enables support_audio_share"
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<bool name="support_spatial_audio">true</bool>' "Zero-gimmick Audio XML omits hardware-locked support_spatial_audio"

# Verify single-pass batch getprop ([key]: [value] dump) achieves 100% score & 0 overridden props
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
cat > "$SB_BIN/getprop" <<EOF
#!/bin/sh
if [ \$# -eq 0 ]; then
  awk -F '=' 'NF >= 2 { k=\$1; sub(/^[^=]*=/, ""); printf "[%s]: [%s]\\n", k, \$0 }' "$SB_PROPS_DB" 2>/dev/null || true
  exit 0
fi
case "\$1" in
  sys.boot_completed) printf '1\\n'; exit 0 ;;
  ro.mi.os.version.name) printf 'OS3.0\\n'; exit 0 ;;
  ro.build.version.sdk) printf '36\\n'; exit 0 ;;
  ro.product.device) printf 'kunzite\\n'; exit 0 ;;
  ro.product.marketname) printf 'Redmi Note 15 Pro\\n'; exit 0 ;;
esac
awk -F '=' -v k="\$1" '\$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$SB_PROPS_DB" 2>/dev/null || true
EOF
chmod +x "$SB_BIN/getprop"
run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_PROPS_OVERRIDDEN=0" "Batch getprop verifier reports 0 overridden props"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_FLAGSHIP_AUDIO=verified_active" "Batch getprop verifier confirms FEAT_FLAGSHIP_AUDIO=verified_active"
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "Batch getprop verifier reaches 100% compatibility score"

# Verify balanced_pro receives zero-cost parallel_sweep & FCB
setup_sandbox "t24b_balanced_pro_parallel"
write_mock_getprop "OS3.0" "" "36" "1" "emerald" "Redmi Note 15 Pro"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/emerald.xml"
printf 'CS_TIER_MODE=balanced_pro\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_LOG" "persist.sys.enable_parallel_sweep=true" "Balanced Pro receives zero-GPU-cost parallel gesture interruptibility"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.shell_anim_enable_fcb=true" "Balanced Pro receives Frame Callback Booster (FCB)"

# ---------------------------------------------------------------------------
printf '=== Test 25: High-Priority RRO (9999) & Hardware-Verified 90Hz Refresh Rate Unlock ===\n'
assert_file_contains "$REPO_ROOT/overlays-src/miwallpaper/AndroidManifest.xml" 'android:priority="9999"' "MiWallpaper RRO uses priority=9999 to override vendor Super Wallpaper gates"
assert_file_contains "$REPO_ROOT/overlays-src/thememanager/AndroidManifest.xml" 'android:priority="9999"' "ThemeManager RRO uses priority=9999"
assert_file_contains "$REPO_ROOT/overlays-src/miuiaod/AndroidManifest.xml" 'android:priority="9999"' "MiuiAod RRO uses priority=9999"
assert_file_contains "$REPO_ROOT/overlays-src/systemui-ui/AndroidManifest.xml" 'android:priority="9998"' "SystemUI RRO uses priority=9998"
assert_file_contains "$REPO_ROOT/overlays-src/systemui-lite-blur/AndroidManifest.xml" 'android:priority="9999"' "SystemUILiteBlur RRO uses priority=9999 above SystemUI"

# 25a: Panel with hardware 90Hz in dumpsys display -> safely injects <item>90</item> into fpsList + support_smart_fps=true
setup_sandbox "t25a_hw_90hz_supported"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
cat > "$SB_XML_DIR1/kunzite.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">false</bool>
    <integer name="device_level">1</integer>
    <integer-array name="fpsList">
        <item>120</item>
        <item>60</item>
    </integer-array>
</features>
EOF
cat > "$SB/dumpsys_90.txt" <<'EOF'
  mSupportedModesByDisplay:
    Mode{id=1, width=1080, height=2400, fps=120.00001}
    Mode{id=2, width=1080, height=2400, fps=90.00001}
    Mode{id=3, width=1080, height=2400, fps=60.000004}
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_DISPLAY="$SB/dumpsys_90.txt" run_service
assert_file_contains "$SB_STATE/hw_fps.list" "60 90 120" "cs_probe_hw_fps extracts hardware-verified 60 90 120 Hz from dumpsys display"
run_post_fs_data
assert_file_contains "$SB_STATE/work/device_features.xml" '<item>90</item>' "XML patcher injects <item>90</item> into fpsList when panel hardware supports 90Hz"
assert_file_contains "$SB_STATE/work/device_features.xml" '<item>120</item>' "XML patcher preserves stock <item>120</item> in fpsList"
assert_file_contains "$SB_STATE/work/device_features.xml" '<item>60</item>' "XML patcher preserves stock <item>60</item> in fpsList"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_smart_fps">true</bool>' "XML patcher enables support_smart_fps=true when 90Hz is hardware-verified"

# 25b: Panel WITHOUT 90Hz in dumpsys display -> fpsList remains 100% untouched (fail-closed)
setup_sandbox "t25b_hw_no_90hz"
write_mock_getprop "OS3.0" "" "36" "1" "no90dev" "Redmi Note 15"
write_mock_meminfo "7500000"
cat > "$SB_XML_DIR1/no90dev.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">false</bool>
    <integer name="device_level">1</integer>
    <integer-array name="fpsList">
        <item>120</item>
        <item>60</item>
    </integer-array>
</features>
EOF
cat > "$SB/dumpsys_no90.txt" <<'EOF'
    Mode{id=1, width=1080, height=2400, fps=120.0}
    Mode{id=2, width=1080, height=2400, fps=60.0}
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_DISPLAY="$SB/dumpsys_no90.txt" run_service
assert_file_contains "$SB_STATE/hw_fps.list" "60 120" "cs_probe_hw_fps records only 60 120 on non-90Hz panel"
run_post_fs_data
assert_file_not_contains "$SB_STATE/work/device_features.xml" '<item>90</item>' "XML patcher refuses to inject 90Hz on panels without hardware 90Hz support"

# ---------------------------------------------------------------------------
printf '=== Test 26: One-Tap Diagnostic Export, Camera UI Controls & Clean Copy ===\n'
setup_sandbox "t26_export_diag"
write_mock_getprop "OS3.0" "" "36" "1" "emerald" "Redmi Note 15 Pro"
write_mock_meminfo "7500000"
_t26_diag_out="$SB/exports/coresurface-diag.txt"
_t26_out=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" export-diag "$_t26_diag_out")
assert_eq "$_t26_out" "Diagnostic exported to $_t26_diag_out" "webui_ctl export-diag reports exported file path"
assert_file_contains "$_t26_diag_out" "=== CoreSurface v1.6.3 Standalone Diagnostic Report ===" "Exported diagnostic file contains v1.6.3 report header"
assert_file_contains "$_t26_diag_out" "Camera Engine:" "Exported diagnostic file includes Camera Engine telemetry"
assert_file_contains "$REPO_ROOT/webroot/index.html" "Camera Pro Engine" "WebUI displays Camera Pro Engine toggle card"
assert_file_contains "$REPO_ROOT/webroot/index.html" "Leica Camera Bridge" "WebUI displays Leica Camera Bridge card"
assert_file_contains "$REPO_ROOT/webroot/index.html" "Camera Hardware Inspector" "WebUI includes collapsible Camera Hardware Inspector"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-cam-health"' "WebUI exposes Camera Health Check button"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-cam-rollback"' "WebUI exposes 1-tap Camera Safe Rollback button"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-save-diag"' "WebUI exposes one-tap Export File button"
assert_file_not_contains "$REPO_ROOT/webroot/index.html" "LSPosed" "WebUI has zero legacy LSPosed mentions"
assert_file_not_contains "$REPO_ROOT/module.prop" "LSPosed" "module.prop has zero legacy LSPosed mentions"

# ---------------------------------------------------------------------------
printf '=== Test 27: Hardware-Verified Camera Pro Engine (Snapdragon FULL, MediaTek LIMITED, Native Leica) ===\n'

# 27a: Qualcomm Snapdragon FULL HAL + RAW + Manual + 4K60 + 10-bit (8 GB RAM)
setup_sandbox "t27a_snapdragon_full_cam"
write_mock_getprop "OS3.0" "" "36" "1" "garnet" "Redmi Note 13 Pro 5G"
printf 'ro.board.platform=garnet\nro.hardware=qcom\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/garnet.xml"
cat > "$SB/cam_snapdragon.txt" <<'EOF'
== Camera device 0 dynamic info: ==
  android.info.supportedHardwareLevel: [FULL]
  android.request.availableCapabilities:
    [BACKWARD_COMPATIBLE MANUAL_SENSOR MANUAL_POST_PROCESSING RAW LOGICAL_MULTI_CAMERA DYNAMIC_RANGE_TEN_BIT]
  Stream 3840x2160 60fps minDuration=16666666
== Camera device 1 dynamic info: ==
== Camera device 2 dynamic info: ==
EOF
cat > "$SB/cam_pkg.txt" <<'EOF'
  Package [com.android.camera] (12345):
    versionName=6.0.001230.1
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=balanced_pro\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_CAMERA="$SB/cam_snapdragon.txt" \
  CORESURFACE_DUMPSYS_CAMERA_PKG="$SB/cam_pkg.txt" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_ISP=snapdragon" "Prober identifies Qualcomm Snapdragon ISP"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAL_LEVEL=FULL" "Prober extracts Camera2 HAL level FULL"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_RAW=1" "Prober extracts genuine Camera2 RAW support"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_MANUAL=1" "Prober extracts genuine MANUAL_SENSOR support"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_4K60=1" "Prober extracts genuine 4K@60fps stream support"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_10BIT=1" "Prober extracts genuine 10-bit HDR support"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LENS_COUNT=3" "Prober counts 3 camera devices"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_APK_VERSION=6.0.001230.1" "Prober reads stock MiuiCamera version"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LEICA_SOURCE=none" "Stock non-Leica device honestly reports CAM_LEICA_SOURCE=none"
run_post_fs_data
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_histogram">true</bool>' "Snapdragon FULL unlocks live Histogram"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_peaking_mf">true</bool>' "Snapdragon FULL unlocks Focus Peaking"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_raw">true</bool>' "Snapdragon FULL with RAW HAL unlocks true RAW/DNG"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_4k_60fps">true</bool>' "Snapdragon FULL with 4K60 HAL unlocks 4K60"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_hdr10">true</bool>' "Snapdragon FULL with 10-bit HAL unlocks HDR10"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_parallel_process">true</bool>' "8GB Balanced Pro unlocks RAM-gated Parallel Processing"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.camera.parallel_process=true" "8GB Balanced Pro sets non-persistent parallel_process prop"
assert_file_not_contains "$SB_PROPS_LOG" "ro.product.mod_device=" "CoreSurface NEVER spoofs global ro.product.mod_device"

# 27b: MediaTek Entry-Level LIMITED HAL (No RAW, No Manual, No 4K60, No 10-bit, 4 GB RAM / Lite)
setup_sandbox "t27b_mtk_limited_failclosed"
write_mock_getprop "OS3.0" "" "35" "1" "gale" "Redmi 13C"
printf 'ro.board.platform=mt6768\nro.hardware=mt6768\n' >> "$SB_PROPS_DB"
write_mock_meminfo "3800000"
write_sample_xml "$SB_XML_DIR1/gale.xml"
cat > "$SB/cam_mtk_limited.txt" <<'EOF'
== Camera device 0 dynamic info: ==
  android.info.supportedHardwareLevel: [LIMITED]
  android.request.availableCapabilities:
    [BACKWARD_COMPATIBLE]
== Camera device 1 dynamic info: ==
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=low\nFEAT_CAMERA_PRO=1\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_CAMERA="$SB/cam_mtk_limited.txt" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_ISP=mediatek" "Prober identifies MediaTek ISP"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAL_LEVEL=LIMITED" "Prober extracts LIMITED HAL level"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_RAW=0" "LIMITED HAL reports RAW=0"
run_post_fs_data
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_shutter_sound_control">true</bool>' "Entry-level device still gets safe universal camera utilities"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_camera_raw' "Fail-closed XML refuses to inject RAW on LIMITED HAL without RAW"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_camera_peaking_mf' "Fail-closed XML refuses to inject Manual Pro aids without MANUAL_SENSOR"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_camera_4k_60fps' "Fail-closed XML refuses to inject 4K60 without 4K60 stream"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_camera_hdr10' "Fail-closed XML refuses to inject 10-bit HDR without 10-bit HAL"
assert_file_not_contains "$SB_STATE/work/device_features.xml" 'support_parallel_process' "4GB Lite device refuses RAM-heavy Parallel Processing"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.camera.parallel_process" "4GB Lite device skips parallel_process prop"

# 27c: Native Leica Flagship (Never-Downgrade Passthrough)
setup_sandbox "t27c_native_leica_passthrough"
write_mock_getprop "OS3.0" "" "36" "1" "xuanyuan" "Xiaomi 15 Ultra"
printf 'ro.board.platform=sun\nro.hardware=qcom\nro.miui.device_level=3\n' >> "$SB_PROPS_DB"
write_mock_meminfo "15500000"
cat > "$SB_XML_DIR1/xuanyuan.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <bool name="support_background_blur">true</bool>
    <bool name="support_display_expert_mode">true</bool>
    <bool name="is_support_leica">true</bool>
    <integer name="device_level">3</integer>
</features>
EOF
cat > "$SB/cam_leica.txt" <<'EOF'
== Camera device 0 dynamic info: ==
  android.info.supportedHardwareLevel: [LEVEL_3]
  android.request.availableCapabilities:
    [BACKWARD_COMPATIBLE MANUAL_SENSOR RAW LOGICAL_MULTI_CAMERA DYNAMIC_RANGE_TEN_BIT]
  Stream 3840x2160 60fps minDuration=16666666
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_DUMPSYS_CAMERA="$SB/cam_leica.txt" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_STOCK_HAS_LEICA=1" "Native Leica flagship detected from stock XML"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LEICA_SOURCE=native" "Native Leica flagship sets CAM_LEICA_SOURCE=native"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_LEICA_BRIDGE=native_passthrough" "Verifier marks Native Leica as native_passthrough"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CAMERA_PRO=native_passthrough" "Verifier marks Native Leica Camera Pro as native_passthrough"

# ---------------------------------------------------------------------------
printf '=== Test 28: Dual-Support Leica Companion Bridge, 0 KB Crash Auto-Revert & Safe Rollback ===\n'
setup_sandbox "t28_leica_companion_watchdog"
write_mock_getprop "OS3.0" "" "36" "1" "emerald" "Redmi Note 15 Pro"
printf 'ro.board.platform=mt6878\nro.hardware=mt6878\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/emerald.xml"
mkdir -p "$SB/modules/leica_cam_pack/system/priv-app/MiuiCamera"
cat > "$SB/modules/leica_cam_pack/module.prop" <<'EOF'
id=leica_cam_pack
name=HyperOS Leica Camera Companion
version=v6.0
EOF
cat > "$SB/cam_ok.txt" <<'EOF'
== Camera device 0 dynamic info: ==
  android.info.supportedHardwareLevel: [FULL]
  android.request.availableCapabilities: [BACKWARD_COMPATIBLE MANUAL_SENSOR RAW]
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

# 28a: Healthy Companion Module -> companion_active
printf 'CS_TIER_MODE=balanced_pro\nFEAT_LEICA_BRIDGE=1\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_CAMERA="$SB/cam_ok.txt" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  CORESURFACE_CAMERA_CRASH_LOG="$SB/no_crash.log" \
  run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LEICA_SOURCE=companion" "Dual-Support Bridge detects external Leica Companion module"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_COMPANION_ID=leica_cam_pack" "Bridge records companion module ID"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_LEICA_BRIDGE=companion_active" "Healthy Leica Companion verified as companion_active"
assert_eq "$( [ -f "$SB/modules/leica_cam_pack/disable" ] && printf 'disabled' || printf 'enabled' )" "enabled" "Healthy companion module remains enabled"

# 28b: Repeated com.android.camera crash loop (>= 2x) -> 0 KB Crash Inspector auto-reverts!
cat > "$SB/cam_crash.log" <<'EOF'
11-28 00:10:01.100  5100  5100 E AndroidRuntime: FATAL EXCEPTION: main
11-28 00:10:01.101  5100  5100 E AndroidRuntime: Process: com.android.camera, PID: 5100
11-28 00:10:15.200  5400  5400 E AndroidRuntime: FATAL EXCEPTION: main
11-28 00:10:15.201  5400  5400 E AndroidRuntime: Process: com.android.camera, PID: 5400
EOF
_t28_health=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_DUMPSYS_CAMERA="$SB/cam_ok.txt" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  CORESURFACE_CAMERA_CRASH_LOG="$SB/cam_crash.log" \
  sh "$SB_MOD/lib/webui_ctl.sh" camera-health)
printf '%s\n' "$_t28_health" > "$SB/health.out"
assert_file_contains "$SB/health.out" "Watchdog=auto_reverted" "Camera Crash Inspector triggers auto_reverted on 2x camera crashes"
assert_file_contains "$SB_STATE/config.prop" "FEAT_LEICA_BRIDGE=0" "Auto-revert writes FEAT_LEICA_BRIDGE=0 to config.prop"
assert_eq "$( [ -f "$SB/modules/leica_cam_pack/disable" ] && printf 'disabled' || printf 'enabled' )" "disabled" "Auto-revert writes disable flag to incompatible Leica Companion module"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_LEICA_BRIDGE=auto_reverted" "Verifier exposes auto_reverted state honestly"

# 28c: Explicit 1-tap camera-rollback command
rm -f "$SB/modules/leica_cam_pack/disable"
printf 'CS_TIER_MODE=balanced_pro\nFEAT_LEICA_BRIDGE=1\n' > "$SB_STATE/config.prop"
_t28_rb=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  sh "$SB_MOD/lib/webui_ctl.sh" camera-rollback)
printf '%s\n' "$_t28_rb" > "$SB/rollback.out"
assert_file_contains "$SB/rollback.out" "Camera Safe Rollback applied (companion disabled: leica_cam_pack)" "1-tap camera-rollback disables companion cleanly"
assert_eq "$( [ -f "$SB/modules/leica_cam_pack/disable" ] && printf 'disabled' || printf 'enabled' )" "disabled" "1-tap rollback creates disable file on companion module"
assert_file_contains "$SB_STATE/config.prop" "FEAT_LEICA_BRIDGE=0" "1-tap rollback disables FEAT_LEICA_BRIDGE"

# ---------------------------------------------------------------------------
printf '=== Test 29: Full Audit Regression Guards (Multi-Arg dumpsys, Anti-False-Positive, State Preservation & Packaging) ===\n'
setup_sandbox "t29_audit_regressions"
write_mock_getprop "OS3.0" "" "36" "1" "garnet" "Redmi Note 13 Pro 5G"
printf 'ro.board.platform=garnet\nro.hardware=qcom\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7800000"
write_sample_xml "$SB_XML_DIR1/garnet.xml"

# 29a: Mock live `dumpsys` verifying multi-arg `dumpsys package com.android.camera` & `dumpsys media.camera`
cat > "$SB_BIN/dumpsys" <<'EOF'
#!/bin/sh
if [ "$1" = "package" ] && [ "$2" = "com.android.camera" ]; then
  printf '  Package [com.android.camera] (abc):\n    versionName=6.1.002400.0\n'
  exit 0
fi
if [ "$1" = "media.camera" ] && [ "$#" -eq 1 ]; then
  printf '== Camera device 0 dynamic info: ==\n'
  printf '  android.info.supportedHardwareLevel (e0000): byte[1]\n'
  printf '    [FULL ]\n'
  printf '  android.request.availableCapabilities:\n'
  printf '    [BACKWARD_COMPATIBLE MANUAL_SENSOR RAW]\n'
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/dumpsys"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"

# 29b: Unrelated module mentioning Leica/Camera ONLY in description= must NOT false-positive!
mkdir -p "$SB/modules/unrelated_theme_mod"
cat > "$SB/modules/unrelated_theme_mod/module.prop" <<'EOF'
id=unrelated_theme_mod
name=HyperOS Clean Icons
description=Works great alongside Leica Camera and HyperOS camera apps
EOF
printf 'CS_TIER_MODE=balanced_pro\n' > "$SB_STATE/config.prop"
CORESURFACE_MODULES_DIR="$SB/modules" run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_APK_VERSION=6.1.002400.0" "Multi-arg live dumpsys package com.android.camera parses APK version cleanly"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAL_LEVEL=FULL" "Multi-line Android 15/16 dumpsys media.camera parses [FULL ] cleanly"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LEICA_SOURCE=none" "Unrelated module mentioning Leica only in description= does NOT false-positive"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_COMPANION_ID=" "No false companion ID recorded"

# 29c: Switching Tier Mode preserves Companion Leica verification state (no clobber!)
mkdir -p "$SB/modules/real_leica_pack/system/priv-app/MiuiCamera"
cat > "$SB/modules/real_leica_pack/module.prop" <<'EOF'
id=real_leica_pack
name=Real Leica Camera Port
EOF
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  sh "$SB_MOD/lib/webui_ctl.sh" camera-health >/dev/null
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_LEICA_BRIDGE=companion_active" "Real Leica companion verified before tier switch"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  sh "$SB_MOD/lib/webui_ctl.sh" tier flagship >/dev/null
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_LEICA_BRIDGE=companion_active" "Switching Tier preserves VERIFY_FEAT_LEICA_BRIDGE=companion_active"

# 29d: Running hot-sync after auto_reverted preserves auto_reverted banner state
cat > "$SB/cam_crash2.log" <<'EOF'
Process: com.android.camera, PID: 1001
Process: com.android.camera, PID: 1002
EOF
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  CORESURFACE_CAMERA_CRASH_LOG="$SB/cam_crash2.log" \
  sh "$SB_MOD/lib/webui_ctl.sh" camera-health >/dev/null
assert_file_contains "$SB_STATE/camera_watchdog.state" "CAM_WATCHDOG_STATUS=auto_reverted" "Crash loop triggers auto_reverted"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_XML_SEARCH_DIRS="$SB_XML_DIR1:$SB_XML_DIR2" \
  CORESURFACE_MODULES_DIR="$SB/modules" \
  CORESURFACE_CAMERA_CRASH_LOG="$SB/cam_crash2.log" \
  sh "$SB_MOD/lib/webui_ctl.sh" hot-sync >/dev/null
assert_file_contains "$SB_STATE/camera_watchdog.state" "CAM_WATCHDOG_STATUS=auto_reverted" "Subsequent hot-sync preserves auto_reverted status so WebUI alert stays visible"

# 29e: Packager includes lib/camera_probe.sh in chmod and required flashable check
# shellcheck disable=SC2016
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"$STAGE_DIR/lib/camera_probe.sh"' "package.sh marks lib/camera_probe.sh executable"
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"lib/camera_probe.sh"' "package.sh verifies lib/camera_probe.sh inside release ZIP"

# 29f: Android 16 (SDK 36) numeric HAL enum ([3 ]=LEVEL_3), camera ID dedup & UNKNOWN cache auto-refresh
cat > "$SB/cam_sdk36_num.txt" <<'EOF'
== Camera device 0 static info: ==
  android.info.supportedHardwareLevel (b0000): byte[1]
    [3 ]
  android.request.availableCapabilities:
    [BACKWARD_COMPATIBLE MANUAL_SENSOR RAW]
== Camera device 0 dynamic info: ==
  Device 0 is closed, no client instance
== Camera device 1 static info: ==
  android.info.supportedHardwareLevel (b0000): byte[1]
    [1 ]
== Camera device 1 dynamic info: ==
  Device 1 is closed, no client instance
EOF
cat > "$SB_STATE/camera_caps.prop" <<EOF
CAM_SNAP_ID=|garnet|OS3.0
CAM_PROBED=1
CAM_HAL_LEVEL=UNKNOWN
CAM_COMPANION_ID=
EOF
CORESURFACE_DUMPSYS_CAMERA="$SB/cam_sdk36_num.txt" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  run_service
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAL_LEVEL=LEVEL_3" "Android 16 numeric [3 ] hardware level parsed as LEVEL_3 & refreshes stale UNKNOWN cache"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_LENS_COUNT=2" "Duplicate static/dynamic/status entries for camera 0 & 1 deduplicate to 2 sensors"

# ---------------------------------------------------------------------------
printf '=== Test 30: Camera Pro Engine V2 Unlocks, Companion Readiness Profile & Mutable HOS3 RROs ===\n'
setup_sandbox "t30_cam_v2_and_rro"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 Pro"
printf 'ro.board.platform=garnet\nro.hardware=qcom\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
cat > "$SB/cam_v2.txt" <<'EOF'
== Camera device 0 static info: ==
  android.info.supportedHardwareLevel (b0000): byte[1]
    [1 ]
  android.request.availableCapabilities:
    [BACKWARD_COMPATIBLE MANUAL_SENSOR RAW LOGICAL_MULTI_CAMERA]
  Stream 3840x2160 60fps minDuration=16666666
== Camera device 1 static info: ==
EOF
cat > "$SB/cam_v2_pkg.txt" <<'EOF'
  Package [com.android.camera]:
    versionName=6.4.000430.0
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
CORESURFACE_DUMPSYS_CAMERA="$SB/cam_v2.txt" \
  CORESURFACE_DUMPSYS_CAMERA_PKG="$SB/cam_v2_pkg.txt" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  run_service
run_post_fs_data
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_movie_solid">true</bool>' "Camera Pro V2 unlocks Video EIS (support_camera_movie_solid)"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_gallery_raw_edit">true</bool>' "Camera Pro V2 unlocks Gallery RAW Edit when RAW+FULL"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_video_bokeh">true</bool>' "Camera Pro V2 unlocks Multi-Lens Video Bokeh when >= 2 sensors"
assert_file_contains "$SB_STATE/work/device_features.xml" '<bool name="support_camera_quick_snap">true</bool>' "Camera Pro V2 unlocks Quick Snap utility"
_t30_st=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" status)
printf '%s\n' "$_t30_st" > "$SB/t30_status.txt"
assert_file_contains "$SB/t30_status.txt" "cam_active_unlocks=Pro Utilities, Pro Aids + EIS, True RAW/DNG, Multi-Lens Bokeh, 4K@60, Parallel Process" "Status emits accurate Active Camera Unlocks CSV"
assert_file_contains "$SB/t30_status.txt" "cam_readiness_profile=HOS3-SDK36-SNAPDRAGON-HAL_FULL-CAM_6.4.000430.0" "Status emits deterministic Leica Companion Readiness Profile"
assert_file_contains "$REPO_ROOT/overlays-src/thememanager/AndroidManifest.xml" 'android:isStatic="false"' "ThemeManager RRO is mutable for GetApps-updated HyperOS 3 activation"
assert_file_contains "$REPO_ROOT/overlays-src/miuiaod/AndroidManifest.xml" 'android:isStatic="false"' "MiuiAod RRO is mutable for GetApps-updated HyperOS 3 activation"
assert_file_contains "$REPO_ROOT/lib/settings_tx.sh" "runcon_shell" "settings_tx.sh supports Android 16 runcon u:r:shell:s0 Binder transport"

# ---------------------------------------------------------------------------
printf '=== Test 31: Deep Audit Regression Suite (AdvTex Sync, Camera 4K30, 90Hz Round, Binder & WebUI Sync) ===\n'
setup_sandbox "t31_deep_audit"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
printf 'persist.sys.hyper_transition_v=5\npersist.sys.computilityV2.version=2028\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7500000"
cat > "$SB_XML_DIR1/kunzite.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<features>
    <!-- <bool name="support_aod">false</bool> -->
    <!-- <integer name="device_level">3</integer> -->
    <bool name="support_background_blur">false</bool>
    <integer-array name="fpsList">
        <item>120</item>
        <item>60</item>
    </integer-array>
</features>
EOF

# 31a + 31i: balanced_pro gets complete HOS3 Advanced Textures v4 contract & Never-Downgrade transition/V2 versions
printf 'CS_TIER_MODE=balanced_pro\nFEAT_FLAGSHIP_AUDIO=0\nFEAT_FLAGSHIP_SUITE=0\n' > "$SB_STATE/config.prop"
# 31d: Fractional 89.99999Hz panel rounds cleanly to 90Hz -> sorted 120, 90, 60 in fpsList & comments ignored
cat > "$SB/display_frac90.txt" <<'EOF'
  mSupportedModes=[{id=1, width=1080, height=2400, fps=119.980003}, {id=2, width=1080, height=2400, fps=89.999992}, {id=3, width=1080, height=2400, fps=59.940002}]
EOF
(
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_DUMPSYS_DISPLAY="$SB/display_frac90.txt" \
    sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/xml_patcher.sh"; cs_probe_hw_fps' sh "$SB_MOD"
)
assert_file_contains "$SB_STATE/hw_fps.list" "60 90 120" "Fractional DSI panel fps (59.94/89.99999/119.98) rounds cleanly to 60 90 120"

run_post_fs_data
assert_file_contains "$SB_STATE/state.prop" "BOOT_EFF_TIER=balanced_pro" "post-fs-data records BOOT_EFF_TIER for pre-reboot WebUI verification guard"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.mi_shadow_supported=true" "balanced_pro syncs master persist.sys.mi_shadow_supported=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_window_mishadow=true" "balanced_pro syncs persist.sys.support_window_mishadow=true"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_view_mishadow=true" "balanced_pro syncs persist.sys.support_view_mishadow=true"
assert_file_contains "$SB_PROPS_LOG" "ro.miui.backdrop_sampling_enabled=true" "balanced_pro syncs ro.miui.backdrop_sampling_enabled=true"
assert_file_contains "$SB_PROPS_LOG" "ro.launcher.blur.appLaunch=0" "balanced_pro keeps ultra-light ro.launcher.blur.appLaunch=0"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.background_blur_status_default=true" "HOS3 balanced_pro never forces legacy background_blur_status_default=true"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.launcher_blur_supported=true" "HOS3 non-flagship keeps launcher_blur_supported omitted to prevent -1 Screen blink"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.hyper_transition_v=5" "Never-Downgrade preserves higher stock persist.sys.hyper_transition_v=5"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.computilityV2.version=2028" "Never-Downgrade preserves higher stock persist.sys.computilityV2.version=2028"
assert_file_contains "$SB_STATE/work/device_features.xml" '<!-- <bool name="support_aod">false</bool> -->' "XML patcher passes commented-out tags through untouched"
assert_file_contains "$SB_STATE/work/device_features.xml" '    <bool name="support_aod">true</bool>' "XML patcher appends real support_aod=true when only a commented tag existed"
_t31_fps_seq=$(awk '/<integer-array name="fpsList">/{f=1;next} /<\/integer-array>/{f=0} f && /<item>/{gsub(/[^0-9]/,""); printf "%s ", $0}' "$SB_STATE/work/device_features.xml")
assert_eq "$_t31_fps_seq" "120 90 60 " "XML patcher inserts <item>90</item> in clean descending order (120 90 60)"

# 31b: Post-boot cs_reassert_computility_props re-asserts full blur contract even if FEAT_ANIMATIONS=0
: > "$SB_PROPS_LOG"
(
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
    sh -c '
      . "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/props.sh"
      cs_detect_rom; cs_detect_ram_tier
      EFF_FEAT_BLUR=1; EFF_FEAT_ADV_TEXTURES=1; EFF_FEAT_ANIMATIONS=0; CS_EFF_TIER=balanced_pro
      cs_reassert_computility_props
    ' sh "$SB_MOD"
)
assert_file_contains "$SB_PROPS_LOG" "persist.sys.mi_shadow_supported=true" "Post-boot re-assert restores persist.sys.mi_shadow_supported even when FEAT_ANIMATIONS=0"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.support_view_mishadow=true" "Post-boot re-assert restores persist.sys.support_view_mishadow even when FEAT_ANIMATIONS=0"
assert_file_contains "$SB_PROPS_LOG" "persist.sys.add_blurnoise_supported=true" "Post-boot re-assert restores persist.sys.add_blurnoise_supported even when FEAT_ANIMATIONS=0"

# 31c: Camera2 4K@30fps must NOT false-positive as 4K@60 (2160 contains 60!), and vendor tag must reset in_caps
cat > "$SB/cam_4k30_only.txt" <<'EOF'
== Camera device 0 static info: ==
  android.info.supportedHardwareLevel (b0000): byte[1]
    [1 ]
  android.request.availableCapabilities (d0009): byte[2]
    [BACKWARD_COMPATIBLE MANUAL_SENSOR]
  com.xiaomi.camera.RAW_PREVIEW (80000001): byte[1]
    [RAW]
  Stream 3840x2160 30fps minDuration=33333333
EOF
(
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_DUMPSYS_CAMERA="$SB/cam_4k30_only.txt" \
    CORESURFACE_MODULES_DIR="$SB/empty_mods" \
    sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/camera_probe.sh"; cs_detect_rom; cs_camera_probe_hardware 1' sh "$SB_MOD"
)
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_4K60=0" "4K@30fps stream (3840x2160 30fps) does NOT false-positive as 4K@60"
assert_file_contains "$SB_STATE/camera_caps.prop" "CAM_HAS_RAW=0" "Vendor tag after availableCapabilities resets in_caps and does NOT false-positive RAW"

# 31e: OS Bug Logic preserves early-boot mitigations into late scan & ignores stock advanced_visual_release=0
setup_sandbox "t31e_os_bugs"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
printf 'persist.sys.advanced_visual_release=0\n' >> "$SB_PROPS_DB"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf '/dev/block/dm-0 /product/etc/device_features/kunzite.xml ext4 ro 0 0\n' > "$SB_PROC_MOUNTS"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
run_post_fs_data
assert_file_not_contains "$SB_STATE/os_bugs.state" "LEAKED_PERSIST_PROPS" "Stock persist.sys.advanced_visual_release=0 is NOT flagged as leaked prop"
assert_file_contains "$SB_STATE/os_bugs.state" "SOFT_REBOOT_STALE_XML" "Early scan records SOFT_REBOOT_STALE_XML"
run_service
assert_file_contains "$SB_STATE/os_bugs.state" "SOFT_REBOOT_STALE_XML" "Late scan preserves early-boot SOFT_REBOOT_STALE_XML mitigation"

# 31f: settings_tx preserves backup on failed rollback & uses runcon_shell for put/delete
setup_sandbox "t31f_settings_tx"
cat > "$SB_BIN/settings" <<'EOF'
#!/bin/sh
printf 'Permission Denial: Binder rejected root\n' >&2
exit 1
EOF
chmod +x "$SB_BIN/settings"
cat > "$SB_BIN/su" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$SB_BIN/su"
printf 'global|disable_window_blurs=1\n' > "$SB_STATE/settings_backup.prop"
(
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" \
    sh -c '. "$1/lib/watchdog.sh"; . "$1/lib/settings_tx.sh"; cs_settings_rollback_key global disable_window_blurs || true' sh "$SB_MOD"
)
assert_file_contains "$SB_STATE/settings_backup.prop" "global|disable_window_blurs=1" "Failed settings rollback preserves backup entry for retry"

# 31g: WebUI tier switch preserves explicit user toggles & guards pre-reboot verify.state
setup_sandbox "t31g_webui_tier"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
chmod +x "$SB_BIN/pidof"
printf 'CS_TIER_MODE=balanced_pro\nFEAT_FLAGSHIP_AUDIO=0\nFEAT_FLAGSHIP_SUITE=0\n' > "$SB_STATE/config.prop"
run_post_fs_data
run_service
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "Booted balanced_pro verifies at 100%"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" tier flagship >/dev/null
assert_file_contains "$SB_STATE/config.prop" "FEAT_FLAGSHIP_AUDIO=0" "Switching tier preserves explicit FEAT_FLAGSHIP_AUDIO=0 toggle"
assert_file_contains "$SB_STATE/config.prop" "FEAT_FLAGSHIP_SUITE=0" "Switching tier preserves explicit FEAT_FLAGSHIP_SUITE=0 toggle"
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "Pre-reboot tier switch does NOT corrupt booted verify.state score"

# 31h: Android 16 RRO activation refreshes cache via runcon u:r:shell:s0 so verifier reports verified_active
setup_sandbox "t31h_rro_runcon"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
mkdir -p "$SB_MOD/overlays" "$SB/live_ov"
printf 'apk' > "$SB_MOD/overlays/CoreSurfaceSystemUI.apk"
printf 'apk' > "$SB/live_ov/CoreSurfaceSystemUI.apk"
cat > "$SB_BIN/cmd" <<EOF
#!/bin/sh
if [ "\${CS_MOCK_RUNCON:-0}" != "1" ]; then
  printf 'Permission Denial: root Binder denied\n' >&2
  exit 1
fi
if [ "\$1" = "overlay" ] && [ "\$2" = "enable" ]; then
  : > "$SB/ov_enabled"
  exit 0
fi
if [ "\$1" = "overlay" ] && [ "\$2" = "set-priority" ]; then
  exit 0
fi
if [ "\$1" = "overlay" ] && [ "\$2" = "list" ]; then
  if [ -f "$SB/ov_enabled" ]; then
    printf '[x] org.mystivara.coresurface.overlay.systemui\n'
  else
    printf '[ ] org.mystivara.coresurface.overlay.systemui\n'
  fi
  exit 0
fi
exit 0
EOF
cat > "$SB_BIN/busybox" <<'EOF'
#!/bin/sh
if [ "$1" = "setuidgid" ]; then
  shift 2
  exec "$@"
fi
exit 1
EOF
cat > "$SB_BIN/runcon" <<'EOF'
#!/bin/sh
if [ "$1" = "u:r:shell:s0" ]; then
  shift
  CS_MOCK_RUNCON=1 exec "$@"
fi
exit 1
EOF
chmod +x "$SB_BIN/cmd" "$SB_BIN/busybox" "$SB_BIN/runcon"
(
  PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_LIVE_OVERLAY_DIR="$SB/live_ov" \
    sh -c '
      . "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/rro.sh"; . "$1/lib/verifier.sh"
      CFG_FEAT_RRO_OVERLAYS=auto; EFF_FEAT_RRO_OVERLAYS=1; EFF_FEAT_BLUR=1; EFF_FEAT_ANIMATIONS=1; CS_EFF_TIER=balanced_pro
      cs_rro_stage "$1"
      cs_rro_enable_staged
      cs_verify_rro_overlays
      printf "FEAT=%s ACTIVE=%s TOTAL=%s\n" "$CS_V_RRO_FEAT" "$CS_V_RRO_ACTIVE" "$CS_V_RRO_TOTAL"
    ' sh "$SB_MOD" > "$SB/rro_runcon.out"
)
assert_file_contains "$SB/rro_runcon.out" "FEAT=verified_active ACTIVE=1 TOTAL=1" "Android 16 runcon u:r:shell:s0 RRO enable refreshes cache and verifies 1/1 active"

# ---------------------------------------------------------------------------
printf '=== Test 32: HyperOS System Ad-Guard (MSA/Analytics Reversible Disable + Conflict-Aware Xiaomi Ad Hosts) ===\n'
setup_sandbox "t32_ad_guard"
write_mock_getprop "OS3.0" "" "36" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo "7500000"
write_sample_xml "$SB_XML_DIR1/kunzite.xml"
printf '127.0.0.1 localhost\n::1 ip6-localhost\n' > "$SB/stock_hosts"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
exit 0
EOF
cat > "$SB_BIN/pm" <<EOF
#!/bin/sh
if [ "\${CS_MOCK_RUNCON:-0}" != "1" ]; then
  printf 'Permission Denial: root Binder rejected\n' >&2
  exit 1
fi
if [ "\$1" = "path" ]; then
  case "\$2" in
    com.miui.msa.global|com.miui.analytics)
      printf 'package:/system/app/%s/base.apk\n' "\$2"
      exit 0
      ;;
    *)
      exit 1
      ;;
  esac
fi
if [ "\$1" = "disable-user" ]; then
  printf 'DISABLE:%s\n' "\$4" >> "$SB/pm.log"
  printf 'Package %s new state: disabled-user\n' "\$4"
  exit 0
fi
if [ "\$1" = "enable" ]; then
  printf 'ENABLE:%s\n' "\$4" >> "$SB/pm.log"
  printf 'Package %s new state: enabled\n' "\$4"
  exit 0
fi
exit 0
EOF
cat > "$SB_BIN/busybox" <<'EOF'
#!/bin/sh
if [ "$1" = "setuidgid" ]; then
  shift 2
  exec "$@"
fi
exit 1
EOF
cat > "$SB_BIN/runcon" <<'EOF'
#!/bin/sh
if [ "$1" = "u:r:shell:s0" ]; then
  shift
  CS_MOCK_RUNCON=1 exec "$@"
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/busybox" "$SB_BIN/runcon"

# 32a: Default auto enables Ad-Guard -> bind-mounts Xiaomi Ad Hosts & disables MSA + Analytics via Android 16 runcon
CORESURFACE_HOSTS_TARGET="$SB/stock_hosts" CORESURFACE_MODULES_DIR="$SB/empty_mods" run_post_fs_data
assert_file_contains "$SB_STATE/state.prop" "AD_HOSTS_STATUS=mounted" "Ad-Guard bind-mounts Xiaomi Ad Hosts by default"
assert_file_contains "$SB_STATE/work/hosts" "127.0.0.1 localhost" "Ad-Guard Hosts preserves stock localhost entry"
assert_file_contains "$SB_STATE/work/hosts" "0.0.0.0 api.ad.xiaomi.com" "Ad-Guard Hosts blocks Xiaomi ad endpoint"
assert_file_not_contains "$SB_STATE/work/hosts" "update.miui.com" "Ad-Guard Hosts NEVER blocks HyperOS OTA update domain"
assert_file_not_contains "$SB_STATE/work/hosts" "account.xiaomi.com" "Ad-Guard Hosts NEVER blocks Xiaomi Account domain"

CORESURFACE_HOSTS_TARGET="$SB/stock_hosts" CORESURFACE_MODULES_DIR="$SB/empty_mods" run_service
assert_file_contains "$SB/pm.log" "DISABLE:com.miui.msa.global" "Ad-Guard disables com.miui.msa.global via Android 16 runcon transport"
assert_file_contains "$SB/pm.log" "DISABLE:com.miui.analytics" "Ad-Guard disables com.miui.analytics via Android 16 runcon transport"
assert_file_not_contains "$SB/pm.log" "com.miui.securitycenter" "Ad-Guard NEVER touches Security Center"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_AD_GUARD=verified_active" "Verifier marks System Ad-Guard as verified_active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_AD_PKGS_DISABLED=2" "Verifier reports 2 disabled ad packages"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_AD_HOSTS_STATUS=mounted" "Verifier confirms Ad-Guard hosts mount is live"

# 32b: Live toggle OFF via webui_ctl immediately restores disabled packages & unmounts hosts without reboot
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_HOSTS_TARGET="$SB/stock_hosts" CORESURFACE_PROC_MOUNTS="$SB_PROC_MOUNTS" \
  CORESURFACE_MODULES_DIR="$SB/empty_mods" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_AD_GUARD 0 >/dev/null
assert_file_contains "$SB/pm.log" "ENABLE:com.miui.msa.global" "Toggling FEAT_AD_GUARD=0 immediately restores com.miui.msa.global"
assert_file_contains "$SB/pm.log" "ENABLE:com.miui.analytics" "Toggling FEAT_AD_GUARD=0 immediately restores com.miui.analytics"
assert_file_contains "$SB_STATE/state.prop" "AD_HOSTS_STATUS=disabled" "Toggling FEAT_AD_GUARD=0 disables & unmounts Ad-Guard hosts"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_AD_GUARD=disabled" "Verifier updates FEAT_AD_GUARD to disabled immediately"

# 32c: External hosts manager (AdAway / bindhosts) detected -> Ad-Guard skips hosts cleanly while still disabling MSA/Analytics
mkdir -p "$SB/ext_mods/bindhosts/system/etc"
printf '127.0.0.1 localhost\n' > "$SB/ext_mods/bindhosts/system/etc/hosts"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_HOSTS_TARGET="$SB/stock_hosts" CORESURFACE_PROC_MOUNTS="$SB_PROC_MOUNTS" \
  CORESURFACE_MODULES_DIR="$SB/ext_mods" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_AD_GUARD 1 >/dev/null
assert_file_contains "$SB_STATE/state.prop" "AD_HOSTS_STATUS=external_active" "Ad-Guard auto-skips hosts bind-mount when bindhosts/AdAway is active"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_AD_GUARD=verified_active" "Ad-Guard remains verified_active via MSA/Analytics guard alongside external hosts"

# 32d: WebUI & Packager include System Ad-Guard
assert_file_contains "$REPO_ROOT/webroot/index.html" 'data-key="FEAT_AD_GUARD"' "WebUI exposes HyperOS System Ad-Guard toggle card"
# shellcheck disable=SC2016
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"$STAGE_DIR/lib/ad_guard.sh"' "package.sh marks lib/ad_guard.sh executable"
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"lib/ad_guard.sh"' "package.sh verifies lib/ad_guard.sh inside release ZIP"

# 32e: Unlock-Only Policy — upgrading from <= v1.5.0 cleanly restores previously backed-up AOD & Refresh Rate user toggles
printf 'secure|doze_always_on=0\nsecure|aod_mode_time=1\nsystem|miui_refresh_rate_adaptive=0\n' > "$SB_STATE/settings_backup.prop"
printf 'secure|doze_always_on=1\nsecure|aod_mode_time=0\nsystem|miui_refresh_rate_adaptive=1\n' > "$SB_SETTINGS_DB"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_HOSTS_TARGET="$SB/stock_hosts" CORESURFACE_PROC_MOUNTS="$SB_PROC_MOUNTS" \
  CORESURFACE_MODULES_DIR="$SB/ext_mods" \
  sh "$SB_MOD/lib/webui_ctl.sh" hot-sync >/dev/null
assert_file_contains "$SB_SETTINGS_DB" "secure|doze_always_on=0" "Upgrade rollback restores user's original secure/doze_always_on=0"
assert_file_contains "$SB_SETTINGS_DB" "secure|aod_mode_time=1" "Upgrade rollback restores user's original secure/aod_mode_time=1"
assert_file_contains "$SB_SETTINGS_DB" "system|miui_refresh_rate_adaptive=0" "Upgrade rollback restores user's original system/miui_refresh_rate_adaptive=0"

# ---------------------------------------------------------------------------
printf '=== Test 33: Hardware-Verified Flagship Haptic Engine (X-Axis+RichTap, Z-Axis, ERM Fail-Closed, Never-Downgrade, Unlock-Only) ===\n'
# 33a: X-Axis Linear + RichTap HAL -> full flagship haptic unlock
setup_sandbox "t33a_haptic_x"
write_mock_getprop "OS3.0.1.0" "" "35" "1" "haptic_x" "Redmi Note 14 Pro"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.build.fingerprint=Xiaomi/haptic_x/haptic_x:15/AQ3A/OS3.0.1.0:user/release-keys
sys.haptic.motor=linear
sys.haptic.version=1.0
EOF
mkdir -p "$SB/vendor_rt/lib64" "$SB/odm_empty" "$SB/sysfs_empty"
: > "$SB/vendor_rt/lib64/librichtap.so"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
EOF
cat > "$SB_BIN/dumpsys" <<'EOF'
#!/bin/sh
if [ "$1" = "vibrator_manager" ]; then
  cat <<'VEOF'
VibratorManager:
  Vibrator id=0:
    Capabilities: ON_AMPLITUDE_CONTROL, ON_COMPOSITIONS
    Supported primitives: CLICK, TICK, THUD, QUICK_RISE, LOW_TICK
    Resonant frequency: 170.0 Hz
VEOF
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/dumpsys"

CORESURFACE_VENDOR_DIR="$SB/vendor_rt" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_post_fs_data
assert_file_contains "$SB_PROPS_DB" "sys.haptic.infinitelevel=true" "X-Axis Linear unlocks continuous Haptic Level slider (infinitelevel)"
assert_file_contains "$SB_PROPS_DB" "sys.haptic.dynamiceffect=true" "X-Axis Linear unlocks HyperOS Dynamic Haptic Effects"
assert_file_contains "$SB_PROPS_DB" "sys.haptic.dynamiceffect.richtap=true" "X-Axis Linear + RichTap HAL unlocks RichTap HD Dynamic Haptics"
assert_file_contains "$SB_PROPS_DB" "sys.haptic.version=2.0" "X-Axis Linear upgrades Haptic V1.0 -> V2.0 on HyperOS"
assert_file_not_contains "$SB_PROPS_LOG" "sys.haptic.motor" "Haptic Engine NEVER overwrites sys.haptic.motor"
assert_file_not_contains "$SB_PROPS_LOG" "ro.haptic.vibrate_ex.enabled" "Haptic Engine NEVER writes legacy MIUI 5/6 placebo props"

CORESURFACE_VENDOR_DIR="$SB/vendor_rt" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_service
assert_file_contains "$SB_STATE/haptic_caps.prop" "HAPTIC_CLASS=xlinear_richtap" "Haptic Probe caches xlinear_richtap class"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_HAPTIC_PRO=verified_active" "Verifier marks X-Axis + RichTap Haptic Engine as verified_active"
assert_file_not_contains "$SB_SETTINGS_DB" "haptic_feedback_enabled" "Unlock-Only Policy: Haptic Engine NEVER forces Android Settings haptic_feedback_enabled"

# 33b: Z-Axis Linear without RichTap HAL + stock version 3.0 -> Never-Downgrade & Fail-Closed RichTap
setup_sandbox "t33b_haptic_z"
write_mock_getprop "OS3.0.1.0" "" "35" "1" "haptic_z" "Redmi Note 14 Pro"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.build.fingerprint=Xiaomi/haptic_z/haptic_z:15/AQ3A/OS3.0.1.0:user/release-keys
sys.haptic.motor=zlinear
sys.haptic.version=3.0
EOF
mkdir -p "$SB/vendor_empty" "$SB/odm_empty" "$SB/sysfs_empty"
CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_post_fs_data
assert_file_contains "$SB_PROPS_DB" "sys.haptic.infinitelevel=true" "Z-Axis Linear unlocks continuous Haptic Level slider"
assert_file_contains "$SB_PROPS_DB" "sys.haptic.dynamiceffect=true" "Z-Axis Linear unlocks HyperOS Dynamic Haptic Effects"
assert_file_not_contains "$SB_PROPS_DB" "sys.haptic.dynamiceffect.richtap=true" "Z-Axis Linear without RichTap HAL refuses RichTap spoof (Fail-Closed)"
assert_file_contains "$SB_PROPS_DB" "sys.haptic.version=3.0" "Never-Downgrade preserves stock sys.haptic.version=3.0"
assert_file_not_contains "$SB_PROPS_LOG" "sys.haptic.version" "Never-Downgrade skips resetprop on sys.haptic.version when stock >= 2.0"

# 33c: ERM Rotor Motor -> Fail-Closed applies 0 haptic props & Verifier reports hardware_limited
setup_sandbox "t33c_haptic_erm"
write_mock_getprop "OS3.0.1.0" "" "35" "1" "haptic_erm" "Redmi 14"
write_mock_meminfo 6291456
cat >> "$SB_PROPS_DB" <<'EOF'
ro.build.fingerprint=Xiaomi/haptic_erm/haptic_erm:15/AQ3A/OS3.0.1.0:user/release-keys
sys.haptic.motor=erm
EOF
mkdir -p "$SB/vendor_empty" "$SB/odm_empty" "$SB/sysfs_empty"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4242\n'
EOF
cat > "$SB_BIN/dumpsys" <<'EOF'
#!/bin/sh
if [ "$1" = "vibrator_manager" ]; then
  printf 'VibratorManager:\n  Vibrator id=0:\n    Capabilities: NONE\n'
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/dumpsys"
CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_post_fs_data
assert_file_not_contains "$SB_PROPS_LOG" "sys.haptic." "ERM rotor motor: Fail-Closed applies 0 sys.haptic.* props"
CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_HAPTIC_PRO=hardware_limited" "ERM rotor motor: Verifier honestly reports hardware_limited"

# 33d: WebUI status/toggle & packager verification
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" \
  sh "$SB_MOD/lib/webui_ctl.sh" status > "$SB/t33_status.out"
assert_file_contains "$SB/t33_status.out" "haptic_class=erm" "WebUI status reports detected haptic_class"
assert_file_contains "$SB/t33_status.out" "verify_feat_haptic_pro=hardware_limited" "WebUI status reports verify_feat_haptic_pro"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_HAPTIC_PRO 0 >/dev/null
assert_file_contains "$SB_STATE/config.prop" "FEAT_HAPTIC_PRO=0" "WebUI set FEAT_HAPTIC_PRO 0 persists cleanly"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'data-key="FEAT_HAPTIC_PRO"' "WebUI exposes Flagship Haptic Engine toggle card"
# shellcheck disable=SC2016
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"$STAGE_DIR/lib/haptic_probe.sh"' "package.sh marks lib/haptic_probe.sh executable"
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"lib/haptic_probe.sh"' "package.sh verifies lib/haptic_probe.sh inside release ZIP"

# 33e: Android 17 (SDK 37) HyperOS 4 lightweight animation/HWUI contract + strict empty supportedPrimitives=[]
setup_sandbox "t33e_hos4_sdk37"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 Pro"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.build.fingerprint=Xiaomi/kunzite/kunzite:17/XPQ/4.0.2.0:user/release-keys
persist.secondpageanim.enable=false
EOF
mkdir -p "$SB/vendor_empty" "$SB/odm_empty" "$SB/sysfs_empty"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/dumpsys" <<'EOF'
#!/bin/sh
if [ "$1" = "vibrator_manager" ]; then
  cat <<'VEOF'
VibratorManagerService:
  Legacy HAL VibratorManager:
    VibratorInfo:
      capabilities = [ON_CALLBACK, PERFORM_CALLBACK]
      supportedEffects = []
      supportedPrimitives = []
  VibrationHistory:
    effect = CLICK
VEOF
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/dumpsys"
CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_post_fs_data
assert_file_contains "$SB_PROPS_DB" "persist.secondpageanim.enable=true" "HyperOS 4 balanced_pro unlocks persist.secondpageanim.enable=true"
assert_file_contains "$SB_PROPS_DB" "persist.sys.hyper_view_scale=true" "HyperOS 4 balanced_pro unlocks persist.sys.hyper_view_scale=true"
assert_file_contains "$SB_PROPS_DB" "persist.sys.device.animation_hwui_corner_supported=true" "HyperOS 4 balanced_pro unlocks HWUI animation rounded corners"
assert_file_contains "$SB_PROPS_DB" "persist.sys.device.freeform_hwui_corner_supported=true" "HyperOS 4 balanced_pro unlocks Freeform HWUI rounded corners"
assert_file_contains "$SB_PROPS_DB" "persist.sys.device.freeform_hwui_shadow_supported=true" "HyperOS 4 balanced_pro unlocks Freeform HWUI shadow"
CORESURFACE_VENDOR_DIR="$SB/vendor_empty" CORESURFACE_ODM_DIR="$SB/odm_empty" CORESURFACE_HAPTIC_SYSFS="$SB/sysfs_empty" run_service
assert_file_contains "$SB_STATE/haptic_caps.prop" "HAPTIC_HAS_PRIMITIVES=0" "Strict Android 17 parser ignores VibrationHistory CLICK when supportedPrimitives=[]"
assert_file_contains "$SB_STATE/haptic_caps.prop" "HAPTIC_CLASS=erm" "Android 17 Legacy HAL VibratorManager classifies accurately as erm"

# ---------------------------------------------------------------------------
printf '=== Test 34: CN ROM Real-Time FCM Push Fix (Deep-Sleep Safe) & WebUI Config Backup/Restore ===\n'
# 34a: HyperOS 4 China ROM (CNXM) with GMS -> protects MILLET_NO_RESTRICT_APP (preserving existing user apps),
#      disables Greezer GMS limiter, adds DeviceIdle whitelist, NEVER disables Doze or PowerKeeper.
setup_sandbox "t34a_cn_push"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=CN
ro.build.version.incremental=4.0.2.0.XPQCNXM.D02
ro.build.fingerprint=Xiaomi/kunzite/kunzite:17/XPQ/4.0.2.0:user/release-keys
EOF
printf 'system|MILLET_NO_RESTRICT_APP=com.whatsapp\n' > "$SB_SETTINGS_DB"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/pm" <<EOF
#!/bin/sh
if [ "\$1" = "path" ] && { [ "\$2" = "com.google.android.gms" ] || [ "\$2" = "com.google.android.gsf" ] || [ "\$2" = "com.android.vending" ]; }; then
  printf 'package:/product/priv-app/%s/base.apk\n' "\$2"
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/content" <<EOF
#!/bin/sh
printf 'CONTENT:%s\n' "\$*" >> "$SB/content.log"
PK_DB="$SB/pk_table.db"
[ -f "\$PK_DB" ] || printf 'com.google.android.gms=miuiAuto\ncom.google.android.gsf=miuiAuto\ncom.android.vending=miuiAuto\n' > "\$PK_DB"
op="\$1"
shift
where=""
bind_bg=""
bind_pkg=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --where) where="\$2"; shift 2 ;;
    --bind)
      case "\$2" in
        bgControl:s:*) bind_bg="\${2#bgControl:s:}" ;;
        pkgName:s:*)   bind_pkg="\${2#pkgName:s:}" ;;
      esac
      shift 2
      ;;
    *) shift ;;
  esac
done
pkg=\$(printf '%s' "\$where" | sed -n "s/.*pkgName='\([^']*\)'.*/\1/p")
[ -z "\$pkg" ] && pkg="\$bind_pkg"
case "\$op" in
  query)
    val=\$(awk -F '=' -v p="\$pkg" '\$1 == p { print \$2; exit }' "\$PK_DB")
    if [ -n "\$val" ]; then
      printf 'Row: 0 bgControl=%s\n' "\$val"
    else
      printf 'No result found.\n'
    fi
    exit 0
    ;;
  update|insert)
    if [ -n "\$pkg" ] && [ -n "\$bind_bg" ]; then
      awk -F '=' -v p="\$pkg" '\$1 != p { print \$0 }' "\$PK_DB" > "\$PK_DB.tmp"
      printf '%s=%s\n' "\$pkg" "\$bind_bg" >> "\$PK_DB.tmp"
      mv -f "\$PK_DB.tmp" "\$PK_DB"
    fi
    exit 0
    ;;
  delete)
    if [ -n "\$pkg" ]; then
      awk -F '=' -v p="\$pkg" '\$1 != p { print \$0 }' "\$PK_DB" > "\$PK_DB.tmp"
      mv -f "\$PK_DB.tmp" "\$PK_DB"
    fi
    exit 0
    ;;
esac
exit 0
EOF
cat > "$SB_BIN/dumpsys" <<EOF
#!/bin/sh
printf 'DUMPSYS:%s\n' "\$*" >> "$SB/dumpsys.log"
if [ "\$1" = "greezer" ] && [ "\$2" = "IM" ] && [ "\$3" = "GMS" ]; then
  printf 'OK\n'
  exit 0
fi
if [ "\$1" = "deviceidle" ] && [ "\$2" = "whitelist" ]; then
  if [ -n "\${3:-}" ]; then
    printf 'Added/Removed: %s\n' "\$3"
  else
    printf 'system,com.example.other,10001\n'
  fi
  exit 0
fi
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/content" "$SB_BIN/dumpsys"

CORESURFACE_PK_RETRY_DELAY=0 run_post_fs_data
CORESURFACE_PK_RETRY_DELAY=0 run_service
assert_file_contains "$SB/content.log" "CONTENT:update --uri content://com.miui.powerkeeper.configure/userTable --where pkgName='com.google.android.gms' AND userId=0 --bind bgControl:s:noRestrict" "CN Push Fix updates PowerKeeper userTable for com.google.android.gms as root"
assert_file_contains "$SB/content.log" "CONTENT:update --uri content://com.miui.powerkeeper.configure/userTable --where pkgName='com.android.vending' AND userId=0 --bind bgControl:s:noRestrict" "CN Push Fix updates PowerKeeper userTable for com.android.vending (disables gms_wall)"
assert_file_contains "$SB/pk_table.db" "com.google.android.gms=noRestrict" "PowerKeeper userTable read-back verifies com.google.android.gms=noRestrict"
assert_file_contains "$SB_SETTINGS_DB" "system|MILLET_NO_RESTRICT_APP=com.whatsapp,com.google.android.gms,com.google.android.gsf,com.android.vending" "CN Push Fix preserves com.whatsapp and appends GMS/GSF/Vending to MILLET_NO_RESTRICT_APP"
assert_file_contains "$SB/dumpsys.log" "DUMPSYS:greezer IM GMS disable" "CN Push Fix disables Greezer explicit GMS quick-freeze limiter"
assert_file_contains "$SB/dumpsys.log" "DUMPSYS:deviceidle whitelist +com.google.android.gms" "CN Push Fix adds GMS to native Android DeviceIdle whitelist"
assert_file_not_contains "$SB/dumpsys.log" "deviceidle disable" "CN Push Fix NEVER disables Android Doze / Deep Sleep"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=verified_active" "Verifier marks CN Push Fix as verified_active on CN ROM"

# 34b: Instant live toggle OFF rolls back ONLY CoreSurface-added entries while preserving com.whatsapp
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" CORESURFACE_PK_RETRY_DELAY=0 \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 0 >/dev/null
assert_file_contains "$SB/content.log" "CONTENT:update --uri content://com.miui.powerkeeper.configure/userTable --where pkgName='com.google.android.gms' AND userId=0 --bind bgControl:s:miuiAuto" "CN Push rollback restores PowerKeeper userTable bgControl=miuiAuto for GMS"
assert_file_contains "$SB/content.log" "CONTENT:update --uri content://com.miui.powerkeeper.configure/userTable --where pkgName='com.android.vending' AND userId=0 --bind bgControl:s:miuiAuto" "CN Push rollback restores PowerKeeper userTable bgControl=miuiAuto for Play Store"
assert_file_contains "$SB_SETTINGS_DB" "system|MILLET_NO_RESTRICT_APP=com.whatsapp" "CN Push rollback restores MILLET_NO_RESTRICT_APP to user's com.whatsapp"
assert_file_not_contains "$SB_SETTINGS_DB" "com.google.android.gms" "CN Push rollback removes com.google.android.gms cleanly"
assert_file_contains "$SB/dumpsys.log" "DUMPSYS:greezer IM GMS enable" "CN Push rollback re-enables Greezer GMS limiter"
assert_file_contains "$SB/dumpsys.log" "DUMPSYS:deviceidle whitelist -com.google.android.gms" "CN Push rollback removes GMS from DeviceIdle whitelist"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=disabled" "Verifier updates FEAT_CN_PUSH_FIX to disabled immediately"

# 34c: Global / Indonesia ROM (IDXM) auto-skips cleanly with 0 Greezer/MILLET writes
setup_sandbox "t34c_global_skip"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=ID
ro.build.version.incremental=4.0.2.0.XPQIDXM
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
chmod +x "$SB_BIN/pidof"
run_post_fs_data
run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=native_global" "Global/ID ROM skips CN Push Fix cleanly as native_global"
assert_file_not_contains "$SB_SETTINGS_DB" "MILLET_NO_RESTRICT_APP" "Global/ID ROM never writes MILLET_NO_RESTRICT_APP"

# 34d: Smart Hardware-Aware Auto Detection on detected=low device switched to Max Flagship visual tier
printf 'CS_TIER_MODE=flagship\nFEAT_FLAGSHIP_AUDIO=auto\nFEAT_FLAGSHIP_SUITE=auto\nFEAT_CAMERA_PRO=auto\n' > "$SB_STATE/config.prop"
run_post_fs_data
run_service
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_BLUR=verified_active" "detected=low in Max Flagship tier still activates Flagship Blur & Bionic Material"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_FLAGSHIP_AUDIO=auto_skipped" "detected=low keeps optional FEAT_FLAGSHIP_AUDIO=auto cleanly OFF (auto_skipped)"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_FLAGSHIP_SUITE=auto_skipped" "detected=low keeps optional FEAT_FLAGSHIP_SUITE=auto cleanly OFF (auto_skipped)"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CAMERA_PRO=auto_skipped" "detected=low keeps optional FEAT_CAMERA_PRO=auto cleanly OFF (auto_skipped)"
assert_file_contains "$SB_STATE/verify.state" "COMPAT_SCORE_PCT=100" "auto_skipped optional suites do NOT penalize 100% compatibility score"

# 34e: 1-Tap Config Backup & Restore (with strict key/value validation)
_t34_bak="$SB/backup/coresurface-config.prop"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_AOD_UNLOCK 0 >/dev/null
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" export-config "$_t34_bak" >/dev/null
assert_file_contains "$_t34_bak" "FEAT_AOD_UNLOCK=0" "export-config backs up custom user toggles"
printf 'EVIL_INJECT=rm -rf /\nFEAT_FLAGSHIP_AUDIO=0\n' >> "$_t34_bak"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_AOD_UNLOCK 1 >/dev/null
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" import-config "$_t34_bak" >/dev/null
assert_file_contains "$SB_STATE/config.prop" "FEAT_AOD_UNLOCK=0" "import-config restores FEAT_AOD_UNLOCK=0"
assert_file_contains "$SB_STATE/config.prop" "FEAT_FLAGSHIP_AUDIO=0" "import-config restores FEAT_FLAGSHIP_AUDIO=0"
assert_file_not_contains "$SB_STATE/config.prop" "EVIL_INJECT" "import-config rejects unknown/unwhitelisted keys"

# 34f: WebUI & Packager checks
assert_file_contains "$REPO_ROOT/webroot/index.html" 'data-key="FEAT_CN_PUSH_FIX"' "WebUI exposes CN ROM Real-Time Push Fix card"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'Optional Hardware-Dependent Suites' "WebUI separates Optional Hardware-Dependent Suites clearly"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="haptic-inspector-list"' "WebUI exposes collapsible Haptic Hardware Inspector"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-export-config"' "WebUI exposes Backup Config button"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-import-config"' "WebUI exposes Restore Config button"
# shellcheck disable=SC2016
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"$STAGE_DIR/lib/cn_push_fix.sh"' "package.sh marks lib/cn_push_fix.sh executable"
assert_file_contains "$REPO_ROOT/scripts/package.sh" '"lib/cn_push_fix.sh"' "package.sh verifies lib/cn_push_fix.sh inside release ZIP"

# ---------------------------------------------------------------------------
printf '=== Test 35: v1.6.2 Parallel Interruptible App Open/Close Engine & Android 17 Hardening ===\n'
# 35a: Flagship tier unlocks full RT Parallel Animation Scheduler + hardware-safe dynamic sf_cores + v2 stock_caps migration
setup_sandbox "t35a_parallel_anim"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.build.fingerprint=Xiaomi/kunzite/kunzite:17/XPQ/4.0.2.0:user/release-keys
persist.sys.miui_animator_sched.bigcores=4-7
EOF
# Simulate stale v1 stock_caps.prop from v1.6.1 upgrade (lacking |v2 suffix & STOCK_ANIM_BIGCORES)
printf 'SNAP_ID=Xiaomi/kunzite/kunzite:17/XPQ/4.0.2.0:user/release-keys|kunzite|OS4.0\nSTOCK_DEVICE_LEVEL=1\n' > "$SB_STATE/stock_caps.prop"
printf 'CS_TIER_MODE=flagship\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_STATE/stock_caps.prop" "|v2" "stock_caps.prop auto-migrates stale v1 snapshot to v2 schema on upgrade"
assert_file_contains "$SB_STATE/stock_caps.prop" "STOCK_ANIM_BIGCORES=4-7" "stock_caps v2 caches device native bigcores (4-7)"
assert_file_contains "$SB_PROPS_DB" "persist.sys.transition_rt.enable=true" "Parallel Anim Engine enables RT Shell Transition priority"
assert_file_contains "$SB_PROPS_DB" "persist.sys.raise_anim_prio=true" "Parallel Anim Engine elevates animation thread priority"
assert_file_contains "$SB_PROPS_DB" "persist.sys.bindcore_anim_enable=true" "Parallel Anim Engine binds animation threads to perf cluster"
assert_file_contains "$SB_PROPS_DB" "persist.sys.enable_parallel_sweep=true" "Parallel Anim Engine enables interruptible parallel sweep"
assert_file_contains "$SB_PROPS_DB" "persist.sys.miui_animator_sched.sched_threads=3" "Flagship tier unlocks 3 parallel animator scheduler threads"
assert_file_contains "$SB_PROPS_DB" "persist.sys.miui.sf_cores=4-7" "Flagship tier mirrors verified device bigcores (4-7) to persist.sys.miui.sf_cores"

# 35b: Zero hardcoded CPU cores & Never-Downgrade sched_threads=4
setup_sandbox "t35b_no_hardcode_cores"
write_mock_getprop "OS4.0" "" "37" "1" "generic_soc" "Redmi Note 15 Pro"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
persist.sys.miui_animator_sched.sched_threads=4
EOF
run_post_fs_data
assert_file_contains "$SB_PROPS_DB" "persist.sys.miui_animator_sched.sched_threads=4" "Never-Downgrade preserves stock sched_threads=4"
assert_file_not_contains "$SB_PROPS_LOG" "persist.sys.miui.sf_cores" "Zero hardcoded CPU cores: omits sf_cores when stock bigcores is absent"

# 35c: Lite tier receives zero-GPU-cost interruptible parallel transition scheduling (sched_threads=2)
setup_sandbox "t35c_lite_parallel"
write_mock_getprop "OS4.0" "" "37" "1" "lite_dev" "Redmi 15"
write_mock_meminfo 6291456
printf 'CS_TIER_MODE=low\n' > "$SB_STATE/config.prop"
run_post_fs_data
assert_file_contains "$SB_PROPS_DB" "persist.sys.transition_rt.enable=true" "Lite tier gets zero-GPU-cost RT Shell Transition priority"
assert_file_contains "$SB_PROPS_DB" "persist.sys.enable_parallel_sweep=true" "Lite tier gets interruptible parallel sweep"
assert_file_contains "$SB_PROPS_DB" "persist.sys.miui_animator_sched.sched_threads=2" "Lite tier unlocks dual-thread animator scheduling (sched_threads=2)"

# 35d: Android 17 Binder-blocked pm path uses /data/system/packages.list + reversible AppOps allow/rollback
setup_sandbox "t35d_a17_binder_cnp"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=CN
ro.build.version.incremental=4.0.2.0.XPQCNXM.D02
EOF
cat > "$SB/packages.list" <<'EOF'
com.google.android.gms 10129 0 /data/user/0/com.google.android.gms default:targetSdkVersion=35 none 0 1
com.google.android.gsf 10208 0 /data/user/0/com.google.android.gsf default:targetSdkVersion=35 none 0 1
com.android.vending 10121 0 /data/user/0/com.android.vending default:targetSdkVersion=35 none 0 1
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/pm" <<'EOF'
#!/bin/sh
printf 'cmd: Failure calling service package: Failed transaction (2147483646)\n' >&2
exit 1
EOF
cat > "$SB_BIN/cmd" <<EOF
#!/bin/sh
AO_DB="$SB/appops.db"
[ -f "\$AO_DB" ] || printf 'RUN_IN_BACKGROUND=ignore\nRUN_ANY_IN_BACKGROUND=ignore\n' > "\$AO_DB"
if [ "\$1" = "appops" ] && [ "\$2" = "get" ]; then
  val=\$(awk -F '=' -v op="\$6" '\$1 == op { print \$2; exit }' "\$AO_DB")
  printf '%s: %s\n' "\$6" "\${val:-default}"
  exit 0
fi
if [ "\$1" = "appops" ] && [ "\$2" = "set" ]; then
  awk -F '=' -v op="\$6" '\$1 != op { print \$0 }' "\$AO_DB" > "\$AO_DB.tmp"
  printf '%s=%s\n' "\$6" "\$7" >> "\$AO_DB.tmp"
  mv -f "\$AO_DB.tmp" "\$AO_DB"
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/content" <<EOF
#!/bin/sh
PK_DB="$SB/pk_insert.db"
[ -f "\$PK_DB" ] || : > "\$PK_DB"
op="\$1"; shift
where=""; bind_bg=""; bind_pkg=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --where) where="\$2"; shift 2 ;;
    --bind)
      case "\$2" in
        bgControl:s:*) bind_bg="\${2#bgControl:s:}" ;;
        pkgName:s:*)   bind_pkg="\${2#pkgName:s:}" ;;
      esac
      shift 2
      ;;
    *) shift ;;
  esac
done
pkg=\$(printf '%s' "\$where" | sed -n "s/.*pkgName='\([^']*\)'.*/\1/p")
[ -z "\$pkg" ] && pkg="\$bind_pkg"
case "\$op" in
  query)
    val=\$(awk -F '=' -v p="\$pkg" '\$1 == p { print \$2; exit }' "\$PK_DB")
    [ -n "\$val" ] && printf 'Row: 0 bgControl=%s\n' "\$val" || printf 'No result found.\n'
    ;;
  insert)
    printf '%s=%s\n' "\$pkg" "\$bind_bg" >> "\$PK_DB"
    ;;
  delete)
    awk -F '=' -v p="\$pkg" '\$1 != p { print \$0 }' "\$PK_DB" > "\$PK_DB.tmp"
    mv -f "\$PK_DB.tmp" "\$PK_DB"
    ;;
esac
exit 0
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/cmd" "$SB_BIN/content"
CORESURFACE_PACKAGES_LIST="$SB/packages.list" CORESURFACE_PK_RETRY_DELAY=0 run_post_fs_data
CORESURFACE_PACKAGES_LIST="$SB/packages.list" CORESURFACE_PK_RETRY_DELAY=0 run_service
assert_file_contains "$SB/pk_insert.db" "com.google.android.gms=noRestrict" "Android 17 Binder-free packages.list detects GMS and inserts PowerKeeper userTable row cleanly"
assert_file_contains "$SB/appops.db" "RUN_ANY_IN_BACKGROUND=allow" "CN Push Fix sets GMS AppOps RUN_ANY_IN_BACKGROUND=allow"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=verified_active" "Android 17 CN Push Fix verifies active despite pm Failed transaction (2147483646)"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PACKAGES_LIST="$SB/packages.list" CORESURFACE_PK_RETRY_DELAY=0 \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 0 >/dev/null
assert_file_contains "$SB/appops.db" "RUN_ANY_IN_BACKGROUND=ignore" "CN Push Fix rollback restores original GMS AppOps mode (ignore)"

# 35e: import-config accepts legacy tier aliases (max_flagship -> flagship)
printf 'CS_TIER_MODE=max_flagship\n' > "$SB/legacy_bak.prop"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PACKAGES_LIST="$SB/packages.list" CORESURFACE_PK_RETRY_DELAY=0 \
  sh "$SB_MOD/lib/webui_ctl.sh" import-config "$SB/legacy_bak.prop" >/dev/null
assert_file_contains "$SB_STATE/config.prop" "CS_TIER_MODE=flagship" "import-config normalizes legacy tier alias max_flagship -> flagship"

# ---------------------------------------------------------------------------
printf '=== Test 36: v1.6.3 CN Push Anti-Gimmick Audit, WRITE_SETTINGS, HyperOS 4 NightDoze, Downstream Aurogon/10008 & Drift Guard ===\n'
# 36a: Anti-gimmick: DeviceIdle already containing GMS while PK/MILLET/NightDoze all fail MUST report failed / ignored_by_rom
setup_sandbox "t36a_cnp_antigimmick"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=CN
ro.build.version.incremental=4.0.2.0.XPQCNXM
EOF
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/pm" <<'EOF'
#!/bin/sh
if [ "$1" = "path" ] && [ "$2" = "com.google.android.gms" ]; then
  printf 'package:/product/priv-app/GmsCore/GmsCore.apk\n'
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/content" <<'EOF'
#!/bin/sh
printf 'Could not find provider: com.miui.powerkeeper.configure\n' >&2
exit 1
EOF
cat > "$SB_BIN/settings" <<'EOF'
#!/bin/sh
printf 'cmd: Failure calling service settings: Failed transaction (2147483646)\n' >&2
exit 1
EOF
cat > "$SB_BIN/dumpsys" <<'EOF'
#!/bin/sh
if [ "$1" = "deviceidle" ] && [ "$2" = "whitelist" ]; then
  if [ -n "${3:-}" ]; then
    printf 'Added: %s\n' "$3"
  else
    printf 'system,com.google.android.gms,10129\n'
  fi
  exit 0
fi
printf "Can't find service: %s\n" "${1:-unknown}" >&2
exit 1
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/content" "$SB_BIN/settings" "$SB_BIN/dumpsys"
CORESURFACE_PK_RETRY_DELAY=0 run_post_fs_data
CORESURFACE_PK_RETRY_DELAY=0 run_service
assert_file_contains "$SB_STATE/state.prop" "CN_PUSH_STATUS=failed" "Anti-gimmick: DeviceIdle-only marks CN_PUSH_STATUS=failed when real gates fail"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=ignored_by_rom" "Anti-gimmick: Verifier reports ignored_by_rom instead of false-positive active"
assert_file_not_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=verified_active" "Anti-gimmick: never claims verified_active when MILLET/PK/NightDoze all failed"

# 36b: Android 16/17 WRITE_SETTINGS auto-grant + restoration + transient get failure protection
setup_sandbox "t36b_write_settings_guard"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=CN
ro.build.version.incremental=4.0.4.0.XPQCNXM
EOF
printf 'system|MILLET_NO_RESTRICT_APP=com.whatsapp\n' > "$SB_SETTINGS_DB"
printf 'com.android.shell|WRITE_SETTINGS=ignore\n' > "$SB/appops.db"
: > "$SB/appops.log"
: > "$SB/fail_get_mode"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/pm" <<'EOF'
#!/bin/sh
if [ "$1" = "path" ] && [ "$2" = "com.google.android.gms" ]; then
  printf 'package:/product/priv-app/GmsCore/GmsCore.apk\n'
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/content" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$SB_BIN/busybox" <<'EOF'
#!/bin/sh
if [ "$1" = "setuidgid" ]; then
  shift 2
  exec "$@"
fi
exit 1
EOF
cat > "$SB_BIN/runcon" <<'EOF'
#!/bin/sh
if [ "$1" = "u:r:shell:s0" ]; then
  shift
  CS_MOCK_RUNCON=1 exec "$@"
fi
exit 1
EOF
cat > "$SB_BIN/cmd" <<EOF
#!/bin/sh
AO_DB="$SB/appops.db"
if [ "\$1" = "appops" ] && [ "\$2" = "get" ]; then
  val=\$(awk -F '=' -v k="\${5}|\${6}" '\$1 == k { print \$2; exit }' "\$AO_DB")
  printf 'Uid mode: %s: %s\n' "\$6" "\${val:-default}"
  exit 0
fi
if [ "\$1" = "appops" ] && [ "\$2" = "set" ]; then
  printf 'SET:%s:%s:%s\n' "\$5" "\$6" "\$7" >> "$SB/appops.log"
  awk -F '=' -v k="\${5}|\${6}" '\$1 != k { print \$0 }' "\$AO_DB" > "\$AO_DB.tmp"
  printf '%s=%s\n' "\${5}|\${6}" "\$7" >> "\$AO_DB.tmp"
  mv -f "\$AO_DB.tmp" "\$AO_DB"
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/settings" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SB_SETTINGS_LOG"
if [ "\${1:-}" = "--user" ]; then
  shift 2
fi
cmd=\${1:-}; ns=\${2:-}; key=\${3:-}; val=\${4:-}
id="\${ns}|\${key}"
case "\$cmd" in
  get)
    if grep -q 'always' "$SB/fail_get_mode" 2>/dev/null; then
      printf 'cmd: Failure calling service settings: Failed transaction (2147483646)\n' >&2
      exit 1
    fi
    out=\$(awk -F '=' -v id="\$id" '\$1 == id { sub(/^[^=]*=/, ""); print; exit }' "$SB_SETTINGS_DB" 2>/dev/null || true)
    [ -z "\$out" ] && printf 'null\n' || printf '%s\n' "\$out"
    ;;
  put)
    if [ "\${CS_MOCK_RUNCON:-0}" != "1" ]; then
      printf 'cmd: Failure calling service settings: Failed transaction (2147483646)\n' >&2
      exit 1
    fi
    if [ "\$ns" = "system" ]; then
      ws=\$(awk -F '=' '\$1 == "com.android.shell|WRITE_SETTINGS" { print \$2; exit }' "$SB/appops.db")
      if [ "\$ws" != "allow" ]; then
        printf 'java.lang.SecurityException: com.android.shell was not granted this permission: android.permission.WRITE_SETTINGS.\n' >&2
        exit 1
      fi
    fi
    tmp="$SB_SETTINGS_DB.tmp.\$\$"
    awk -F '=' -v id="\$id" '\$1 != id { print \$0 }' "$SB_SETTINGS_DB" > "\$tmp" 2>/dev/null || : > "\$tmp"
    printf '%s=%s\n' "\$id" "\$val" >> "\$tmp"
    mv -f "\$tmp" "$SB_SETTINGS_DB"
    ;;
  *) exit 1 ;;
esac
exit 0
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/content" "$SB_BIN/busybox" "$SB_BIN/runcon" "$SB_BIN/cmd" "$SB_BIN/settings"
CORESURFACE_PK_RETRY_DELAY=0 run_post_fs_data
CORESURFACE_PK_RETRY_DELAY=0 run_service
assert_file_contains "$SB/appops.log" "SET:com.android.shell:WRITE_SETTINGS:allow" "Android 16/17 WRITE_SETTINGS auto-grants temporarily to com.android.shell"
assert_file_contains "$SB/appops.log" "SET:com.android.shell:WRITE_SETTINGS:ignore" "Android 16/17 WRITE_SETTINGS restores original com.android.shell mode (ignore)"
assert_file_contains "$SB/appops.db" "com.android.shell|WRITE_SETTINGS=ignore" "Final WRITE_SETTINGS mode for com.android.shell remains ignore"
assert_file_contains "$SB_SETTINGS_DB" "system|MILLET_NO_RESTRICT_APP=com.whatsapp,com.google.android.gms" "MILLET_NO_RESTRICT_APP written after WRITE_SETTINGS auto-grant preserving com.whatsapp"
assert_file_contains "$SB_SETTINGS_DB" "system|com.miui.game.allowlist=com.google.android.gms" "HyperOS 4 NightDoze com.miui.game.allowlist written after WRITE_SETTINGS auto-grant"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_MILLET=1" "Live verifier confirms MILLET=1"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_GAME_ALLOW=1" "Live verifier confirms NightDoze com.miui.game.allowlist=1"

# Simulate failed settings get -> must NEVER wipe existing user apps in MILLET_NO_RESTRICT_APP
printf 'system|MILLET_NO_RESTRICT_APP=com.whatsapp,com.signal\n' > "$SB_SETTINGS_DB"
printf 'always\n' > "$SB/fail_get_mode"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" CORESURFACE_PK_RETRY_DELAY=0 \
  sh "$SB_MOD/lib/webui_ctl.sh" cn-push-repair >/dev/null
assert_file_contains "$SB_SETTINGS_DB" "system|MILLET_NO_RESTRICT_APP=com.whatsapp,com.signal" "Failed settings get never wipes existing user apps in MILLET_NO_RESTRICT_APP"

# 36c: Full upstream + downstream stack (CN build w/ region=ID, NightDoze, Aurogon, Autostart 10008, ordered Thaw->Reconnect, clean rollback)
setup_sandbox "t36c_full_stack"
write_mock_getprop "OS4.0" "" "37" "1" "kunzite" "Redmi Note 15 5G"
write_mock_meminfo 8388608
cat >> "$SB_PROPS_DB" <<'EOF'
ro.miui.region=ID
ro.miui.build.region=cn
ro.build.version.incremental=4.0.4.0.XPQCNXM
EOF
cat > "$SB_SETTINGS_DB" <<'EOF'
system|MILLET_NO_RESTRICT_APP=com.whatsapp
system|com.miui.game.allowlist=com.miHoYo.Yuanshen
global|aurogon_enable=vendor_rule:true#foo/bar
EOF
cat > "$SB/appops.db" <<'EOF'
com.google.android.gms|RUN_IN_BACKGROUND=ignore
com.google.android.gms|RUN_ANY_IN_BACKGROUND=ignore
com.google.android.gms|WAKE_LOCK=ignore
com.whatsapp|10008=ignore
org.telegram.messenger|10008=default
com.google.android.gm|10008=ignore
com.miui.securitycenter|10008=ignore
EOF
cat > "$SB/proc_net_tcp" <<'EOF'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100A8C0:9C41 8EFA1012:146C 01 00000000:00000000 00:00000000 00000000 10129 0 12345 1 00000000 20 4 1 10 -1
EOF
cat > "$SB/proc_net_route" <<'EOF'
Iface	Destination	Gateway 	Flags	RefCnt	Use	Metric	Mask		MTU	Window	IRTT
wlan0	00000000	0100A8C0	0003	0	0	0	00000000	0	0	0
EOF
: > "$SB/events.log"
cat > "$SB_BIN/pidof" <<'EOF'
#!/bin/sh
printf '4437\n'
EOF
cat > "$SB_BIN/pm" <<'EOF'
#!/bin/sh
if [ "$1" = "path" ]; then
  case "$2" in
    com.google.android.gms|com.google.android.gsf|com.android.vending)
      printf 'package:/product/priv-app/%s/base.apk\n' "$2"
      exit 0
      ;;
  esac
  exit 1
fi
if [ "$1" = "list" ] && [ "$2" = "packages" ] && [ "$3" = "-3" ]; then
  printf 'package:com.whatsapp\npackage:org.telegram.messenger\npackage:com.google.android.gm\n'
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/content" <<EOF
#!/bin/sh
PK_DB="$SB/pk_table.db"
[ -f "\$PK_DB" ] || printf 'com.google.android.gms=miuiAuto\ncom.google.android.gsf=miuiAuto\ncom.android.vending=miuiAuto\n' > "\$PK_DB"
op="\$1"; shift
uri=""; where=""; bind_bg=""; bind_pkg=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --uri) uri="\$2"; shift 2 ;;
    --where) where="\$2"; shift 2 ;;
    --bind)
      case "\$2" in
        bgControl:s:*) bind_bg="\${2#bgControl:s:}" ;;
        pkgName:s:*)   bind_pkg="\${2#pkgName:s:}" ;;
      esac
      shift 2
      ;;
    *) shift ;;
  esac
done
if [ "\$uri" = "content://com.google.android.gms.chimera" ]; then
  printf 'EVENT:CHIMERA_THAW\n' >> "$SB/events.log"
  printf 'No result found.\n'
  exit 0
fi
pkg=\$(printf '%s' "\$where" | sed -n "s/.*pkgName='\([^']*\)'.*/\1/p")
[ -z "\$pkg" ] && pkg="\$bind_pkg"
case "\$op" in
  query)
    val=\$(awk -F '=' -v p="\$pkg" '\$1 == p { print \$2; exit }' "\$PK_DB")
    [ -n "\$val" ] && printf 'Row: 0 bgControl=%s\n' "\$val" || printf 'No result found.\n'
    ;;
  update|insert)
    awk -F '=' -v p="\$pkg" '\$1 != p { print \$0 }' "\$PK_DB" > "\$PK_DB.tmp"
    printf '%s=%s\n' "\$pkg" "\$bind_bg" >> "\$PK_DB.tmp"
    mv -f "\$PK_DB.tmp" "\$PK_DB"
    ;;
esac
exit 0
EOF
cat > "$SB_BIN/cmd" <<EOF
#!/bin/sh
AO_DB="$SB/appops.db"
if [ "\$1" = "package" ] && [ "\$2" = "query-receivers" ]; then
  cat <<'QEOF'
priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
com.whatsapp/.FcmReceiver
com.google.android.gm/com.google.firebase.iid.FirebaseInstanceIdReceiver
org.telegram.messenger/.GcmBroadcastReceiver
com.miui.securitycenter/.KeepAliveReceiver
QEOF
  exit 0
fi
if [ "\$1" = "appops" ] && [ "\$2" = "get" ]; then
  val=\$(awk -F '=' -v k="\${5}|\${6}" '\$1 == k { print \$2; exit }' "\$AO_DB")
  if [ "\${val:-default}" = "default" ]; then
    printf 'No operations.\n'
  else
    printf 'Uid mode: %s: %s\n' "\$6" "\$val"
  fi
  exit 0
fi
if [ "\$1" = "appops" ] && [ "\$2" = "set" ]; then
  awk -F '=' -v k="\${5}|\${6}" '\$1 != k { print \$0 }' "\$AO_DB" > "\$AO_DB.tmp"
  printf '%s=%s\n' "\${5}|\${6}" "\$7" >> "\$AO_DB.tmp"
  mv -f "\$AO_DB.tmp" "\$AO_DB"
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/dumpsys" <<EOF
#!/bin/sh
printf 'DUMPSYS:%s\n' "\$*" >> "$SB/dumpsys.log"
G_STATE="$SB/greezer_limit.state"
[ -f "\$G_STATE" ] || printf 'true\n' > "\$G_STATE"
if [ "\$1" = "greezer" ]; then
  if [ "\${2:-}" = "IM" ] && [ "\${3:-}" = "GMS" ] && [ "\${4:-}" = "disable" ]; then
    printf 'false\n' > "\$G_STATE"
    printf 'OK\n'
    exit 0
  fi
  if [ "\${2:-}" = "IM" ] && [ "\${3:-}" = "GMS" ] && [ "\${4:-}" = "enable" ]; then
    printf 'true\n' > "\$G_STATE"
    printf 'OK\n'
    exit 0
  fi
  if [ "\${2:-}" = "LM" ] && [ "\${3:-}" = "add" ]; then
    printf 'OK\n'
    exit 0
  fi
  if [ -z "\${2:-}" ]; then
    glim=\$(cat "\$G_STATE")
    printf 'IM mGmsLimitEnabled : %s\n' "\$glim"
    printf 'pkg: com.google.android.gms uid: 10129 frozenTime: 0 count: 0\n'
    exit 0
  fi
fi
if [ "\$1" = "deviceidle" ] && [ "\$2" = "whitelist" ]; then
  [ -n "\${3:-}" ] && printf 'OK\n' || printf 'system,com.example.other,10001\n'
  exit 0
fi
exit 1
EOF
cat > "$SB_BIN/am" <<EOF
#!/bin/sh
printf 'AM:%s\n' "\$*" >> "$SB/events.log"
exit 0
EOF
chmod +x "$SB_BIN/pidof" "$SB_BIN/pm" "$SB_BIN/content" "$SB_BIN/cmd" "$SB_BIN/dumpsys" "$SB_BIN/am"

CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" run_post_fs_data
CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" run_service

assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=verified_active" "CN build detected even when user set ro.miui.region=ID"
assert_file_contains "$SB_SETTINGS_DB" "system|com.miui.game.allowlist=com.miHoYo.Yuanshen_com.google.android.gms" "HyperOS 4 NightDoze com.miui.game.allowlist preserves existing app and appends GMS"
assert_file_contains "$SB/dumpsys.log" "DUMPSYS:greezer LM add com.google.android.gms" "CN Push Fix registers GMS in Greezer runtime allowlist via LM add"
assert_file_contains "$SB_SETTINGS_DB" "global|aurogon_enable=vendor_rule:true#foo/bar;broadcastctrl:true#org.mystivara.coresurface/__CS_CN_PUSH_AUROGON_V1__#" "Aurogon preserves vendor section and appends marked CoreSurface section"
assert_file_contains "$SB_SETTINGS_DB" "com.whatsapp/com.google.android.c2dm.intent.RECEIVE" "Aurogon includes discovered WhatsApp FCM receiver"
assert_file_contains "$SB_SETTINGS_DB" "org.telegram.messenger/com.google.android.c2dm.intent.RECEIVE" "Aurogon includes discovered Telegram FCM receiver"
assert_file_contains "$SB/appops.db" "com.whatsapp|10008=allow" "MIUI Autostart Op 10008 set to allow for user FCM app (WhatsApp)"
assert_file_contains "$SB/appops.db" "org.telegram.messenger|10008=allow" "MIUI Autostart Op 10008 set to allow from default for user FCM app (Telegram)"
assert_file_contains "$SB/appops.db" "com.miui.securitycenter|10008=ignore" "MIUI Autostart Op 10008 NEVER modifies Xiaomi system package"
assert_file_contains "$SB/appops.db" "com.google.android.gms|WAKE_LOCK=allow" "GMS restricted WAKE_LOCK restored to allow"

_thaw_line=$(grep -n 'REFRESH_WHITE_LIST_ACTION' "$SB/events.log" | head -n 1 | cut -d ':' -f 1)
_chimera_line=$(grep -n 'CHIMERA_THAW' "$SB/events.log" | head -n 1 | cut -d ':' -f 1)
_reconn_line=$(grep -n 'GCM_RECONNECT' "$SB/events.log" | head -n 1 | cut -d ':' -f 1)
if [ -n "$_thaw_line" ] && [ -n "$_chimera_line" ] && [ -n "$_reconn_line" ] && [ "$_thaw_line" -lt "$_reconn_line" ] && [ "$_chimera_line" -lt "$_reconn_line" ]; then
  pass "Ordered wake sequence executes GMS Thaw (REFRESH_WHITE_LIST_ACTION + Chimera) BEFORE GCM_RECONNECT"
else
  fail "Ordered wake sequence order invalid (thaw=$_thaw_line chimera=$_chimera_line reconn=$_reconn_line)"
fi

assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_GREEZER=disabled" "Live verifier confirms Greezer mGmsLimitEnabled=false"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_GMS_FREEZES=0" "Live verifier extracts GMS freeze count=0"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_AUROGON_APPS=4" "Live verifier counts 4 Aurogon FCM apps"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_AUTOSTART_APPS=3" "Live verifier counts 3 user-installed Autostart FCM apps"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_FCM_SOCKET=connected" "Live verifier detects active port 5228 (:146C) FCM socket"

# Full clean rollback
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 0 >/dev/null
assert_file_contains "$SB_SETTINGS_DB" "system|com.miui.game.allowlist=com.miHoYo.Yuanshen" "Rollback restores com.miui.game.allowlist to com.miHoYo.Yuanshen"
assert_file_not_contains "$SB_SETTINGS_DB" "com.miHoYo.Yuanshen_com.google.android.gms" "Rollback removes GMS from com.miui.game.allowlist"
assert_file_contains "$SB_SETTINGS_DB" "global|aurogon_enable=vendor_rule:true#foo/bar" "Rollback strips only CoreSurface Aurogon section and preserves vendor rule"
assert_file_not_contains "$SB_SETTINGS_DB" "__CS_CN_PUSH_AUROGON_V1__" "Rollback removes CoreSurface Aurogon marker cleanly"
assert_file_contains "$SB/appops.db" "com.whatsapp|10008=ignore" "Rollback restores WhatsApp Op 10008 to ignore"
assert_file_contains "$SB/appops.db" "org.telegram.messenger|10008=default" "Rollback restores Telegram Op 10008 to default"
assert_file_contains "$SB/appops.db" "com.google.android.gms|WAKE_LOCK=ignore" "Rollback restores GMS WAKE_LOCK to ignore"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=disabled" "Rollback updates VERIFY_FEAT_CN_PUSH_FIX=disabled"

# Verify empty com.miui.game.allowlist rollback writes "" (NOT delete) so HyperOS 4 clears memory list
awk -F '|' '$2 !~ /^com\.miui\.game\.allowlist=/ { print $0 }' "$SB_SETTINGS_DB" > "$SB_SETTINGS_DB.tmp"
mv -f "$SB_SETTINGS_DB.tmp" "$SB_SETTINGS_DB"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 1 >/dev/null
assert_file_contains "$SB_SETTINGS_DB" "system|com.miui.game.allowlist=com.google.android.gms" "Re-enabling populates empty com.miui.game.allowlist with GMS"
: > "$SB_SETTINGS_LOG"
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 0 >/dev/null
assert_file_contains "$SB_SETTINGS_LOG" "--user 0 put system com.miui.game.allowlist " "Empty NightDoze rollback writes empty string instead of delete"
assert_file_not_contains "$SB_SETTINGS_LOG" "--user 0 delete system com.miui.game.allowlist" "Empty NightDoze rollback never calls delete"

# 36d: Live drift detection & bounded Deep-Sleep-Safe Drift Guard self-heal
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" set FEAT_CN_PUSH_FIX 1 >/dev/null

# Simulate PowerKeeper + Joyose wiping GMS from MILLET, NightDoze, and PowerKeeper DB
printf 'com.google.android.gms=miuiAuto\ncom.google.android.gsf=miuiAuto\ncom.android.vending=miuiAuto\n' > "$SB/pk_table.db"
awk -F '|' '
  $2 ~ /^MILLET_NO_RESTRICT_APP=/ { print "system|MILLET_NO_RESTRICT_APP=com.whatsapp"; next }
  $2 ~ /^com\.miui\.game\.allowlist=/ { print "system|com.miui.game.allowlist="; next }
  { print $0 }
' "$SB_SETTINGS_DB" > "$SB_SETTINGS_DB.tmp"
mv -f "$SB_SETTINGS_DB.tmp" "$SB_SETTINGS_DB"

# Run verifier alone -> must honestly detect drift!
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/camera_probe.sh"; . "$1/lib/haptic_probe.sh"; . "$1/lib/cn_push_fix.sh"; . "$1/lib/verifier.sh"; cs_detect_rom || true; cs_detect_ram_tier; cs_load_config "$2/config.prop"; cs_resolve_features; cs_verifier_run' _ "$SB_MOD" "$SB_STATE"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_MILLET=0" "Live verifier honestly detects wiped MILLET (0)"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_CNP_GAME_ALLOW=0" "Live verifier honestly detects wiped NightDoze gate (0)"
assert_file_contains "$SB_STATE/verify.state" "VERIFY_FEAT_CN_PUSH_FIX=ignored_by_rom" "Live verifier marks drifted CN Push as ignored_by_rom"

# Launch bounded Deep-Sleep-Safe Drift Guard (1 iteration) and verify self-heal + clean exit
PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MODDIR="$SB_MOD" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  CORESURFACE_CN_PUSH_GUARD_ENABLE=1 CORESURFACE_CN_PUSH_GUARD_INTERVAL=0 CORESURFACE_CN_PUSH_GUARD_MAX_ITER=1 \
  sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/cn_push_fix.sh"; cs_detect_rom || true; cs_load_config "$2/config.prop"; cs_cn_push_guard_start; gpid=$(cat "$2/cn_push_guard.pid" 2>/dev/null || true); w=0; while [ -n "$gpid" ] && kill -0 "$gpid" 2>/dev/null && [ "$w" -lt 50 ]; do /bin/sleep 0.1 2>/dev/null || break; w=$((w + 1)); done' _ "$SB_MOD" "$SB_STATE"
assert_file_contains "$SB_SETTINGS_DB" "system|MILLET_NO_RESTRICT_APP=com.whatsapp,com.google.android.gms" "Drift Guard heals wiped MILLET_NO_RESTRICT_APP"
assert_file_contains "$SB_SETTINGS_DB" "system|com.miui.game.allowlist=com.google.android.gms" "Drift Guard heals wiped NightDoze com.miui.game.allowlist"
assert_file_contains "$SB_STATE/coresurface.log" "CN Push Guard: repaired drift" "Drift Guard logs repaired drift event"
_guard_pid_state=$(if [ -f "$SB_STATE/cn_push_guard.pid" ]; then printf 'exists'; else printf 'cleaned'; fi)
assert_eq "$_guard_pid_state" "cleaned" "Bounded Drift Guard cleans PID file cleanly upon exit"
_guard_boot_state=$(if [ ! -f "$SB_STATE/cn_push_guard.boot" ]; then printf 'cleaned'; else printf 'exists'; fi)
assert_eq "$_guard_boot_state" "cleaned" "Bounded Drift Guard cleans boot_id file cleanly upon exit"

printf 'boot-new-2222\n' > "$SB/boot_id.mock"
printf '%s\n' "$$" > "$SB_STATE/cn_push_guard.pid"
printf 'boot-old-1111\n' > "$SB_STATE/cn_push_guard.boot"
_stale_running=$(CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_BOOT_ID_FILE="$SB/boot_id.mock" \
  sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/cn_push_fix.sh"; if cs_cn_push_guard_is_running; then printf running; else printf not_running; fi' _ "$SB_MOD")
assert_eq "$_stale_running" "not_running" "Drift Guard rejects live recycled PID from previous boot_id"

printf '%s\n' "$$" > "$SB_STATE/cn_push_guard.pid"
printf 'boot-old-1111\n' > "$SB_STATE/cn_push_guard.boot"
CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_BOOT_ID_FILE="$SB/boot_id.mock" \
  sh -c '. "$1/lib/detect.sh"; . "$1/lib/watchdog.sh"; . "$1/lib/cn_push_fix.sh"; cs_cn_push_guard_stop' _ "$SB_MOD"
_stale_cleanup=$(if [ ! -f "$SB_STATE/cn_push_guard.pid" ] && [ ! -f "$SB_STATE/cn_push_guard.boot" ]; then printf 'cleaned'; else printf 'leftover'; fi)
assert_eq "$_stale_cleanup" "cleaned" "Stale boot_id cs_cn_push_guard_stop spares recycled PID and removes stale pid/boot files"

# 36e: WebUI cn-push-repair, diag-report CN Push telemetry & HTML/JS inspector assertions
_repair_out=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" cn-push-repair)
printf '%s\n' "$_repair_out" > "$SB/repair.out"
assert_file_contains "$SB/repair.out" "CN Push Repair: status=verified_active" "webui_ctl.sh cn-push-repair reports verified_active"
assert_file_contains "$SB/repair.out" "FCM=connected" "webui_ctl.sh cn-push-repair reports FCM=connected"

_diag36=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  CORESURFACE_PK_RETRY_DELAY=0 CORESURFACE_PROC_NET_TCP="$SB/proc_net_tcp" CORESURFACE_PROC_NET_ROUTE="$SB/proc_net_route" \
  sh "$SB_MOD/lib/webui_ctl.sh" diag-report)
printf '%s\n' "$_diag36" > "$SB/diag36.txt"
assert_file_contains "$SB/diag36.txt" "CN Push Engine: status=verified_active" "diag-report outputs dedicated CN Push Engine telemetry"
assert_file_contains "$SB/diag36.txt" "NightDoze=1" "diag-report includes NightDoze status"
assert_file_contains "$SB/diag36.txt" "Socket=connected" "diag-report includes live FCM socket state"

_status36=$(PATH="$SB_BIN:$PATH" CORESURFACE_STATE_DIR="$SB_STATE" CORESURFACE_MEMINFO="$SB_MEMINFO" \
  sh "$SB_MOD/lib/webui_ctl.sh" status)
printf '%s\n' "$_status36" > "$SB/status36.out"
assert_file_contains "$SB/status36.out" "verify_cnp_game_allow=1" "WebUI status emits verify_cnp_game_allow"
assert_file_contains "$SB/status36.out" "verify_cnp_fcm_socket=connected" "WebUI status emits verify_cnp_fcm_socket"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="cnp-inspector-list"' "WebUI exposes CN Push Live Inspector"
assert_file_contains "$REPO_ROOT/webroot/index.html" 'id="btn-cnp-repair"' "WebUI exposes Repair & Reconnect FCM button"
assert_file_contains "$REPO_ROOT/webroot/app.js" 'cn-push-repair' "WebUI app.js invokes cn-push-repair command"
assert_file_contains "$REPO_ROOT/webroot/app.js" 'cnp-inspector-list' "WebUI app.js populates cnp-inspector-list"

# ---------------------------------------------------------------------------
printf '\nResults: %s passed, %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
