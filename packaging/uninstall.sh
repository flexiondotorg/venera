#!/bin/bash
# Venera uninstaller: run inside the macOS guest, as root.
#
#   sudo ./uninstall.sh [--oc /Volumes/EFI] [--no-opencore] [--dry-run] [--at-boot]
#
# --at-boot: the one-time startup job (local.venera.remove) the Venera Tools CD's install-venera leaves from macOS
# Recovery: waits for OpenCore's disk, takes the job out, and restarts when done.
# Removes the Metal driver, the Venera app, the guest agent (mac-guest-agent back if Venera's took its place), the two
# Auxiliary KC kexts (and rebuilds the Auxiliary KC from what is left in
# /Library/Extensions), and in OpenCore the VirtioGPU.kext entry and folder and vgpuaccel from boot-args (config.plist
# backed up first). SIP and amfi_get_out_of_my_way are left as they are: put them back from a config.plist backup
# (EFI/OC/config.plist.venera-*) or by hand. Then reboot: the VM is back on the firmware's framebuffer.
set -u
GRAPHICS_ONLY=0
OC_ROOT=
NO_OC=0
DRY=0
AT_BOOT=0
GUID=7C436110-AB2A-4BBB-A880-FE41995C9F82
MOUNTED=

say() { printf '%s\n' "$*"; }
cleanup() {
  local disk=${1:-$MOUNTED}
  [ -n "$disk" ] || return 0
  if ! diskutil unmount "$disk" >/dev/null 2>&1 && [ $DRY = 1 ]; then
    printf 'error: cannot unmount %s after dry run\n' "$disk" >&2
    return 1
  fi
  [ "$disk" != "$MOUNTED" ] || MOUNTED=
}
die() {
  printf 'error: %s\n' "$*" >&2
  cleanup
  exit 1
}
run() {
  say "  + $*"
  [ $DRY = 1 ] || "$@"
}

while [ $# -gt 0 ]; do
  case $1 in
  --oc) OC_ROOT=$2; shift ;;
  --no-opencore) NO_OC=1 ;;
  --dry-run) DRY=1 ;;
  --at-boot) AT_BOOT=1 ;;
  -h | --help)
    if [ $GRAPHICS_ONLY = 1 ]; then
      say "sudo ./uninstall.sh [--oc /Volumes/EFI | --no-opencore] [--dry-run] [--at-boot]"
      say "Removes only the graphics driver. Restore security settings separately."
    else sed -n '2,13p' "$0"; fi
    exit 0 ;;
  *) die "unknown option $1 (--help)" ;;
  esac
  shift
done
[ "$(id -u)" = 0 ] || die "run as root: sudo $0"
[ $DRY = 0 ] || say "Dry run: previewing Venera removal"
if [ $AT_BOOT = 1 ]; then   # once only, whatever happens
  [ $DRY = 1 ] || printf '\n%s Venera: removing it at startup (install-venera remove)\n' "$(date '+%F %T')"
  run rm -f /Library/LaunchDaemons/local.venera.remove.plist
fi

V="/Library/Application Support/Venera"
CATALINA=0
if [[ $(sw_vers -productVersion) = 10.15.* ]] || [ -f "$V/catalina.sha256" ]; then
  [ "$(sw_vers -buildVersion):$(uname -r):$(uname -m)" = 19H15:19.6.0:x86_64 ] &&
    [ $GRAPHICS_ONLY = 1 ] && [ ! -L "$V" ] && [ -f "$V/catalina.sha256" ] &&
    [ ! -L "$V/catalina.sha256" ] && [ -O "$V/catalina.sha256" ] || die "not a recorded Catalina graphics installation"
  CATALINA=1
  NO_OC=1
  BOOT=$(sysctl -n kern.bootargs) || die "cannot read the current boot arguments"
  case "$BOOT" in *vgpuaccel*) die "remove vgpuaccel and reboot before removal" ;; esac
  plutil -lint /usr/standalone/bootcaches.plist || die "invalid boot cache configuration"
  # Compare the complete set. A partial record must not authorise removal of another kext.
  files=()
  for k in VirtioGPU VirtioGPUFramebuffer VirtioGPUAccel; do
    [ ! -L "/Library/Extensions/$k.kext" ] || die "unexpected link: $k.kext"
    files+=("/Library/Extensions/$k.kext/Contents/"{Info.plist,MacOS/"$k"})
  done
  hashes=$(shasum -a 256 "${files[@]}") || die "cannot read the installed kexts"
  printf '%s\n' "$hashes" | cmp -s - "$V/catalina.sha256" || die "the installed kexts or installation record changed"
  if [ $DRY = 0 ]; then
    WORK=$(mktemp -d /private/var/tmp/venera-remove.XXXXXX) || die "cannot create a quarantine"
    say "Catalina: retaining kexts, hashes and cache log in $WORK"
    cp "$V/catalina.sha256" "$WORK/" &&
      mv /Library/Extensions/VirtioGPU{,Framebuffer,Accel}.kext "$WORK/" &&
      touch /Library/Extensions &&
      kextcache -invalidate / -v 3 >"$WORK/cache.log" 2>&1 &&
      kextcache -update-volume / -v 3 >>"$WORK/cache.log" 2>&1 ||
      die "cache removal failed. Keep the Metal driver and restore the stopped guest set"
    rm "$V/catalina.sha256" || die "cannot remove the Catalina installation record"
    say "Check the cache log and restore the private OpenCore and firmware separately."
  else
    say "Catalina: would move the kexts to quarantine and rebuild the boot cache"
  fi
fi

# ---- the app, the watcher, the Metal driver and its files ------------------------------------------------------------
if [ $GRAPHICS_ONLY = 0 ]; then
  CUID=$(stat -f %u /dev/console)
  if [ -f /Library/LaunchAgents/local.venera.helper.plist ]; then
    [ $DRY = 1 ] || { [ "$CUID" != 0 ] && launchctl bootout "gui/$CUID/local.venera.helper" 2>/dev/null; }
    run rm -f /Library/LaunchAgents/local.venera.helper.plist
  fi
  [ $DRY = 1 ] || pkill -x Venera 2>/dev/null
  [ -d /Applications/Venera.app ] && run rm -rf /Applications/Venera.app
fi
# an install's second pass that hasn't run yet
if [ -f /Library/LaunchDaemons/local.venera.finish.plist ]; then
  run rm -f /Library/LaunchDaemons/local.venera.finish.plist "/Library/Application Support/Venera/finish-args" "/Library/Application Support/Venera/finish-tries"
fi
if [ -f /Library/LaunchDaemons/local.venera.watch.plist ]; then
  [ $DRY = 1 ] || launchctl bootout system/local.venera.watch 2>/dev/null
  run rm -f /Library/LaunchDaemons/local.venera.watch.plist
fi
if [ $CATALINA = 0 ] && [ -d /System/Library/Extensions/VirtioGPUMetal.bundle ]; then
  if [ -x "/Library/Application Support/Venera/sysvol.sh" ] &&
    csrutil authenticated-root status 2>/dev/null | grep -qi disabled; then
    [ $DRY = 1 ] || say "system volume: taking the driver out (a new snapshot, after the reboot)"
    run "/Library/Application Support/Venera/sysvol.sh" remove
  else
    say "warning: the driver stays in /System/Library/Extensions until authenticated root is off (then:"
    say "  sudo sysvol.sh remove); nothing loads it with the rest gone"
  fi
fi
if [ -e "$V/select-metal" ]; then
  run rm -f "$V/select-metal" /Library/GPUBundles/VirtioGPUMetalSystem.bundle
fi
run rm -rf /Library/GPUBundles/VirtioGPUMetal.bundle /Library/GPUBundles/Venera
# the Retina display override (Venera's, for QEMU's display)
OVR=/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-4914
[ $CATALINA = 0 ] && [ -e "$OVR/DisplayProductID-1234" ] && run rm -f "$OVR/DisplayProductID-1234"
[ $CATALINA = 0 ] && [ -d "$OVR" ] && run rmdir "$OVR" 2>/dev/null
for f in /Library/GPUBundles/VirtioGPUMetal-*; do [ -e "$f" ] && run rm -f "$f"; done
# translated shaders (and WindowServer's display snapshots) every process kept, in its own cache folder
# These folders are the users': root never walks one with rm (a user could swap a folder for a link mid-delete and
# make it remove something else), the folder's owner does. Root's own, under /private/var/folders/zz, is root's to remove.
while IFS= read -r d; do
  [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] || continue
  o=$(stat -f %u "$d" 2>/dev/null) || continue
  if [ "$o" != 0 ]; then
    run sudo -u "#$o" /bin/rm -rf "$d"
  else
    case "$d" in /private/var/folders/zz/*) run rm -rf "$d" ;; esac
  fi
done < <(find /private/var/folders /Users/*/Library/Containers -type d -name local.homelab.VirtioGPUMetal -prune 2>/dev/null)
# the clipboard agent, in the console user's session
if [ $GRAPHICS_ONLY = 0 ] && [ -f /Library/LaunchAgents/local.venera.clipboard.plist ]; then
  [ $DRY = 1 ] || { [ "$CUID" -ge 501 ] 2>/dev/null && launchctl bootout "gui/$CUID/local.venera.clipboard" 2>/dev/null; }
  run rm -f /Library/LaunchAgents/local.venera.clipboard.plist
fi
# the guest agent, stopped by a one-time job once this has finished (it may be carrying this very uninstall: stopping
# it now would end this script with it), and mac-guest-agent back if Venera's took its place
if [ $GRAPHICS_ONLY = 0 ] && [ -f /Library/LaunchDaemons/local.venera.agent.plist ]; then
  run rm -f /Library/LaunchDaemons/local.venera.agent.plist
  START=""
  if [ -f "/Library/Application Support/Venera/replaced/com.macos.guest-agent.plist" ]; then
    run mv "/Library/Application Support/Venera/replaced/com.macos.guest-agent.plist" /Library/LaunchDaemons/
    START="launchctl bootstrap system /Library/LaunchDaemons/com.macos.guest-agent.plist;"
    say "guest agent: mac-guest-agent back once this has finished"
  fi
  SW=/Library/LaunchDaemons/local.venera.agent-swap.plist
  if [ $DRY = 0 ]; then
    cat >"$SW" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.venera.agent-swap</string>
  <key>ProgramArguments</key><array><string>/bin/sh</string><string>-c</string>
  <string>sleep 10; while pgrep -f "Venera/release/install.sh|uninstall.sh" >/dev/null; do sleep 2; done; launchctl bootout system/local.venera.agent 2>/dev/null; sleep 1; $START rm -f '$SW'; launchctl bootout system/local.venera.agent-swap</string></array>
  <key>RunAtLoad</key><true/>
  <key>LaunchOnlyOnce</key><true/>
</dict></plist>
PL
    chown root:wheel "$SW" && chmod 644 "$SW" && launchctl bootstrap system "$SW"
  fi
  say "guest agent: local.venera.agent stops once this has finished"
fi
if [ $GRAPHICS_ONLY = 1 ]; then
  run rm -rf "$V/release"
  run rm -f "$V"/{sysvol.sh,venera-watch.sh,uninstall.sh,status.sh,VERSION,TESTED_BUILD,NO_SYSVOL,watch-state,watch.log,finish-first}
  run rmdir "$V" 2>/dev/null
  receipts='^local\.homelab\.venera\.graphics(\.stage)?$'
else
  run rm -rf "$V"
  receipts='^local\.homelab\.venera\.'
fi
for r in $(pkgutil --pkgs 2>/dev/null | grep -E "$receipts"); do run pkgutil --forget "$r" >/dev/null; done

if [ $CATALINA = 0 ]; then
# ---- the Auxiliary KC ----------------------------------------------------------------------------------------------
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
for k in VirtioGPUFramebuffer VirtioGPUAccel; do
  [ -d "/Library/Extensions/$k.kext" ] && run rm -rf "/Library/Extensions/$k.kext"
done
if [ $DRY = 0 ]; then
  if ls -d /Library/Extensions/*.kext >/dev/null 2>&1; then
    say "Auxiliary KC: rebuilding from what is left in /Library/Extensions"
    KLOG=$(mktemp /private/var/run/venera-kmutil.XXXXXX) || KLOG=/dev/null   # not a fixed /tmp name (a planted symlink)
    KDK=
    kmutil help create 2>&1 | grep -q -- '--allow-missing-kdk' && KDK=--allow-missing-kdk
    kmutil create -n aux --volume-root / ${KDK:+"$KDK"} --kernel /System/Library/Kernels/kernel \
      -B /System/Library/KernelCollections/BootKernelExtensions.kc \
      -S /System/Library/KernelCollections/SystemKernelExtensions.kc \
      --repository /Library/Extensions -A "$KC.venera-new" -z >"$KLOG" 2>&1 &&
      mv -f "$KC.venera-new" "$KC" ||
      say "warning: kmutil failed ($KLOG); the old Auxiliary KC still lists the driver's kexts, which
  then fail to load harmlessly. Rebuild it once the other kexts are sorted out."
  elif [ -f "$KC" ]; then
    say "Auxiliary KC: no third-party kexts left; removing it"
    rm -f "$KC"
  fi
fi
fi

# ---- OpenCore ------------------------------------------------------------------------------------------------------
pl() { plutil "$@" "$CONFIG"; }
# Big Sur's plutil can extract XML, but not raw values.
oc_read() {
  local xml value
  xml=$(pl -extract "$1" xml1 -o -) || return 1
  value=$(xmllint --xpath "concat(name(/plist/*), ':', $3)" - <<<"$xml") || return 1
  [ "${value%%:*}" = "$2" ] || return 1
  printf '%s' "${value#*:}"
}
if [ $NO_OC = 0 ]; then
  tries=0
  while [ -z "$OC_ROOT" ]; do
    for p in $(diskutil list | awk '/ EFI / {print $NF}'); do
      mp=$(diskutil info "$p" | awk -F': *' '/Mount Point/ {print $2}')
      fresh=
      if [ -z "$mp" ]; then
        if [ $DRY = 1 ]; then
          diskutil mount readOnly "$p"
        else
          diskutil mount "$p"
        fi >/dev/null 2>&1 || continue
        mp=$(diskutil info "$p" | awk -F': *' '/Mount Point/ {print $2}')
        fresh=$p
      fi
      if [ -n "$mp" ] && [ -f "$mp/EFI/OC/config.plist" ] && [ -z "$OC_ROOT" ]; then
        OC_ROOT=$mp
        MOUNTED=$fresh
      elif [ -n "$fresh" ]; then
        cleanup "$fresh" || { cleanup; exit 1; }
      fi
    done
    # at startup the disks come a little later: up to two minutes for OpenCore's
    [ -z "$OC_ROOT" ] && [ $AT_BOOT = 1 ] && [ $tries -lt 24 ] || break
    sleep 5
    tries=$((tries + 1))
  done
  if [ -z "$OC_ROOT" ]; then
    say "OpenCore: not found; remove VirtioGPU.kext and vgpuaccel from its config.plist yourself"
  else
    CONFIG=$OC_ROOT/EFI/OC/config.plist
    OCARGS=$(oc_read "NVRAM.Add.$GUID.boot-args" string /plist/string) || die "can't read OpenCore boot-args"
    N=$(oc_read Kernel.Add array 'count(/plist/array/*)') || die "can't read Kernel > Add"
    for ((i=0; i<N; i++)); do
      BUNDLE[$i]=$(oc_read "Kernel.Add.$i.BundlePath" string /plist/string) || die "can't read Kernel > Add > $i > BundlePath"
    done
    BACKUP=$CONFIG.venera-$(date +%Y%m%d-%H%M%S)
    run cp "$CONFIG" "$BACKUP" || die "can't back up $CONFIG"
    i=$((N - 1))
    # VeneraVideo stays while the host still gives this VM its video device (1af4:1110): without it, Apple's VirtIO
    # driver takes the device and hangs on it, and the boot never publishes the OpenCore disk's partitions (round 11)
    KEEP_VIDEO=$GRAPHICS_ONLY
    if [ $GRAPHICS_ONLY = 0 ] && ioreg -r -c IOPCIDevice -d1 -w0 2>/dev/null | grep -q '"pci1af4,1110"'; then
      KEEP_VIDEO=1
      say "OpenCore: keeping VeneraVideo.kext: the host still gives this VM its video device. Take it out on the host"
      say "  (install-host.sh --remove-vm VMID), start the VM again, then run this again to remove VeneraVideo too."
    fi
    while [ $i -ge 0 ]; do   # from the end: removing shifts the ones after
      case "${BUNDLE[$i]}" in
      VirtioGPU.kext) run pl -remove Kernel.Add.$i ;;
      VeneraVideo.kext) [ $KEEP_VIDEO = 1 ] || run pl -remove Kernel.Add.$i ;;
      VeneraConsole.kext | VeneraBalloon.kext) [ $GRAPHICS_ONLY = 0 ] && run pl -remove Kernel.Add.$i ;;
      esac
      i=$((i - 1))
    done
    run rm -rf "$OC_ROOT/EFI/OC/Kexts/VirtioGPU.kext"
    [ $KEEP_VIDEO = 1 ] || run rm -rf "$OC_ROOT/EFI/OC/Kexts/VeneraVideo.kext"
    [ $GRAPHICS_ONLY = 0 ] && run rm -rf "$OC_ROOT/EFI/OC/Kexts/VeneraConsole.kext" "$OC_ROOT/EFI/OC/Kexts/VeneraBalloon.kext"
    NEW=
    set -f
    for a in $OCARGS; do
      case $a in vgpuaccel=* | vgpuflipms=* | vgpugl=* | -vgpu*) ;; *) NEW="$NEW $a" ;; esac
    done
    set +f
    run pl -replace "NVRAM.Add.$GUID.boot-args" -string "${NEW# }"
    [ $DRY = 1 ] || plutil -lint "$CONFIG" >/dev/null || {
      cp "$BACKUP" "$CONFIG"
      die "config.plist didn't validate after the edit; restored the backup"
    }
    [ $DRY = 1 ] || say "OpenCore: VirtioGPU.kext$([ $KEEP_VIDEO = 1 ] || echo ", VeneraVideo.kext")$([ $GRAPHICS_ONLY = 0 ] && echo ", VeneraConsole.kext, VeneraBalloon.kext") removed, boot-args \"${NEW# }\" (backup: $BACKUP)"
    cleanup || exit 1
  fi
fi

if [ $CATALINA = 1 ] && [ $DRY = 0 ]; then
  for path in /Library/Extensions/VirtioGPU{,Framebuffer,Accel}.kext /Library/GPUBundles/{Venera,VirtioGPUMetal.bundle} \
    /Library/LaunchDaemons/local.venera.watch.plist; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || die "removal incomplete: $path"
  done
  if launchctl print system/local.venera.watch >/dev/null 2>&1; then die "watcher still loaded"; fi
fi
say ""
if [ $DRY = 1 ]; then
  say "Dry run complete. Venera and OpenCore are unchanged."
  exit 0
fi
if [ $AT_BOOT = 1 ]; then
  say "Venera removed; restarting"
  shutdown -r now
  exit 0
fi
say "Venera removed. Reboot to finish: sudo shutdown -r now"
