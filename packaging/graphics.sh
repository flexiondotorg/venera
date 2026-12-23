#!/bin/bash
# Stage the built graphics driver and unsigned guest installers in a new directory.
set -euo pipefail
D=${1:?usage: bash packaging/graphics.sh DESTDIR}
case $D in /*) ;; *) D=$PWD/$D ;; esac
cd "$(dirname "$0")/.."
mkdir "$D"
P=$D/payload
target=${MACOS_MIN:-13.0}
mkdir -p "$P"/{OpenCore,Extensions,GPUBundles,Support} "$D/licenses"
cp -R build/VirtioGPU.kext "$P/OpenCore/"
cp -R build/VirtioGPUFramebuffer.kext build/VirtioGPUAccel.kext "$P/Extensions/"
cp -R build/VirtioGPUMetal.bundle "$P/GPUBundles/"
cp packaging/{sysvol.sh,venera-watch.sh,local.venera.watch.plist} "$P/Support/"
if [ "$target" = 13.0 ]; then
  xcrun clang -arch x86_64 -mmacosx-version-min="$target" -O2 -Wall -fobjc-arc \
    -framework Foundation -framework IOKit packaging/select-metal.m -o "$P/Support/select-metal"
  codesign -f -s - "$P/Support/select-metal"
fi
cp VERSION LICENSE NOTICE.md "$D/"
{
  printf '%s\n' '# Graphics-only test build' '' \
    'Use only in a disposable x86_64 macOS guest. Keep a stopped copy of its disks, OpenCore and firmware together.' \
    "Graphics deployment target: $target."
  if [ "$target" = 13.0 ]; then
    printf '%s\n' \
      'On Sonoma, Sequoia and Tahoe, Install Venera Graphics.pkg and Recovery enable hardware WebGL in Safari.' \
      'They change OpenCore (SIP 0xA03, relaxed AMFI), disable authenticated root and break the system seal.' \
      'Restart to apply the settings. The installer can restart the guest again to activate the system copy.' \
      'For the same installation from Terminal use sudo ./install.sh --set-security.' \
      'To skip the copy use sudo ./install.sh --set-security --no-system-volume instead.'
  else
    echo 'Install Venera Graphics.pkg leaves OpenCore and security settings alone. It does not load the transport at boot.'
  fi
  printf '%s\n' \
    'Use install-venera in Recovery to install or remove graphics. Removal does not restore the security settings.' \
    'The upstream guide below describes the full distribution. This build has no app, agent or video driver.' ''
  cat docs/INSTALL.md
} >"$D/INSTALL.md"
cp vendor/nullmoth/LICENSE "$D/licenses/NullMoth-PolyForm-Noncommercial-1.0.0.txt"
cp build/VirtioGPUMetal.bundle/Contents/Resources/libnvmtl_translate.LICENSE "$D/licenses/metal2vulkan-LGPL-3.0.txt"
cp "${MESA:-$HOME/src/mesa}/docs/license.rst" "$D/licenses/Mesa-license.rst"

# The installed uninstaller and startup jobs must retain this choice without the archive or environment.
for f in install.sh uninstall.sh status.sh recovery/install-venera; do
  dest=$D/${f##*/}
  awk -v target="$target" '
    /^GRAPHICS_ONLY=0$/ { $0="GRAPHICS_ONLY=1"; n++ }
    /^GRAPHICS_TARGET=$/ { $0="GRAPHICS_TARGET=" target }
    { print }
    END { exit n != 1 }
  ' "packaging/$f" >"$dest"
  chmod 755 "$dest"
  /bin/bash -n "$dest"
done

VERSION=$(<VERSION)
B=$(mktemp -d)
trap 'rm -rf "$B"' EXIT
V="$B/root/Library/Application Support/Venera"
mkdir -p "$V" "$B/normal" "$B/stage"
cp -R "$D" "$V/Venera-$VERSION"
rm "$V/Venera-$VERSION/install-venera"
mkdir "$D/Recovery"
COPYFILE_DISABLE=1 tar -czf "$D/Recovery/Venera-$VERSION.tar.gz" -C "$V" "Venera-$VERSION"
mv "$V/Venera-$VERSION" "$V/release"

# The older packages remain controls that never edit OpenCore.
normal=(--no-opencore --no-system-volume)
stage=(--set-security --no-system-volume)
if [ "$target" = 13.0 ]; then
  normal=(--set-security)
  stage=(--set-security)
fi
printf '%s\n' '#!/bin/bash' '[ "$3" = / ] || exit 1' \
  "exec \"/Library/Application Support/Venera/release/install.sh\" ${normal[*]} --no-app --no-agent" >"$B/normal/postinstall"
chmod 755 "$B/normal/postinstall"
pkgbuild --analyze --root "$B/root" "$B/components.plist"
i=0
while plutil -extract "$i.RootRelativeBundlePath" raw -o - "$B/components.plist" >/dev/null 2>&1; do
  plutil -replace "$i.BundleIsRelocatable" -bool NO "$B/components.plist"
  plutil -replace "$i.BundleOverwriteAction" -string upgrade "$B/components.plist"
  i=$((i + 1))
done
args=(--root "$B/root" --component-plist "$B/components.plist" --version "$VERSION" --ownership recommended --install-location /)
pkgbuild "${args[@]}" --scripts "$B/normal" --identifier local.homelab.venera.graphics "$D/Install Venera Graphics.pkg"

# startosinstall runs the existing first-boot job before Setup Assistant.
mkdir "$B/root/Library/LaunchDaemons"
cp packaging/recovery/local.venera.finish.plist "$B/root/Library/LaunchDaemons/"
cp packaging/recovery/stage-postinstall "$B/stage/postinstall"
: >"$V/finish-first"
printf '%s\n' "${stage[@]}" --no-app --no-agent >"$V/finish-args"
chmod 600 "$V/finish-args"
pkgbuild "${args[@]}" --scripts "$B/stage" --identifier local.homelab.venera.graphics.stage "$B/stage.pkg"
productbuild --package "$B/stage.pkg" "$D/Recovery/Venera Stage.pkg"
