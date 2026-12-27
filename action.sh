#!/system/bin/sh
# CoreSurface - Root Manager Action Button (KernelSU-Next / Magisk 28+ / APatch)
# Runs instant live hot-sync & re-verification and prints a clean diagnostic summary.

MODDIR=${CORESURFACE_MODDIR:-$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)}
_cs_ver=""
if [ -r "$MODDIR/module.prop" ]; then
  _cs_cr=$(printf '\r')
  while IFS='=' read -r _k _v || [ -n "$_k" ]; do
    if [ "$_k" = "version" ]; then
      _cs_ver=${_v%"$_cs_cr"}
      break
    fi
  done < "$MODDIR/module.prop"
fi
_cs_ver=${_cs_ver:-v2.0.0}

printf '================================================\n'
printf '  CoreSurface %s - Live Sync & Diagnostics\n' "$_cs_ver"
printf '================================================\n'

if [ ! -r "$MODDIR/lib/webui_ctl.sh" ]; then
  printf 'ERROR: %s/lib/webui_ctl.sh not found.\n' "$MODDIR" >&2
  exit 1
fi

sh "$MODDIR/lib/webui_ctl.sh" hot-sync || true
printf '\n'
sh "$MODDIR/lib/webui_ctl.sh" diag-report || true
printf '\nTip: Open CoreSurface WebUI in KernelSU-Next / MMRL for 4-Tier & Flagship controls.\n'
exit 0
