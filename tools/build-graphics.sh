#!/bin/bash
# Run from a clean Actions checkout with a new dist/ directory.
set -euo pipefail
. packaging/UPSTREAM
[[ $(git rev-parse HEAD) == "$GITHUB_SHA" && ! -e mesa/out ]]
mkdir build
work=$(mktemp -d "$RUNNER_TEMP/graphics.XXXXXX")
export MESA_DIR="$work/mesa" MESA_TARBALL="$work/mesa-$MESA_VERSION.tar.xz"
export MESA="$MESA_DIR" NVSRC="$work/nvidia-macos-driver"
export RUSTUP_TOOLCHAIN="$TRANSLATOR_RUSTC" CARGO_HOME="$work/cargo"
export MACOS_MIN=${MACOS_MIN:-13.0}

curl -fsSL --retry 3 "$MESA_URL" -o "$MESA_TARBALL"
echo "$MESA_SHA256  $MESA_TARBALL" | shasum -a 256 -c -
revision=87e524ab36f12d17c04626d6cf7fc3bde1cc63e4
[[ $revision == "$TRANSLATOR_COMMIT"* ]]
git init -q "$NVSRC"
git -C "$NVSRC" fetch --depth=1 "$TRANSLATOR_REPO" "$revision"
git -C "$NVSRC" checkout -q --detach FETCH_HEAD
[[ $(git -C "$NVSRC" rev-parse HEAD) == "$revision" ]]

# Venera renamed the generated classes and added a non-virtual VBL declaration in round 21.
(
  cd vendor/nullmoth
  for h in accel/{iofam,re}/*.h accel/nv*.h; do
    if [[ $h == accel/iofam/IOAccelDisplayPipe.h ]]; then
      grep -vE '^    (//|void signalVBLInterrupt\(void \*\);$)' "$h" | cmp - "$NVSRC/kexts/NVRM/$h"
    else
      cmp "$h" "$NVSRC/kexts/NVRM/$h"
    fi
  done
  cmp agdc/AppleGraphicsDeviceControl_re.h "$NVSRC/kexts/NVRMAGDC/AppleGraphicsDeviceControl_re.h"
  cmp plugin/nvmtl_fetch_copy.h "$NVSRC/plugin/nvmtl_fetch_copy.h"
  perl -pe 's/NVAccel/VirtioGPUAccel/g; s/NV/VG/g' "$NVSRC/kexts/NVRM/accel/tahoe_fwd.h" | cmp - accel/vg_tahoe_fwd.h
)
rustup toolchain install "$TRANSLATOR_RUSTC" --profile minimal --component rust-src
[[ $(rustc --version) == "rustc $TRANSLATOR_RUSTC "* ]]
xcrun metal --version || xcodebuild -downloadComponent metalToolchain
{
  echo "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT"
  echo "Venera $GITHUB_SHA"
  echo "Graphics deployment target $MACOS_MIN"
  echo "$TRANSLATOR_REPO $revision"
  echo "$MESA_URL $MESA_SHA256"
  uname -m
  sw_vers
  xcodebuild -version
  xcrun --sdk macosx --show-sdk-version
  xcrun clang --version
  xcrun metal --version
  rustc -vV
  cargo --version
  shasum -a 256 mesa/requirements.txt mesa/patches/*.patch packaging/translator/*.patch \
    "$NVSRC"/translator/{wrapper,translator}/Cargo.lock vendor/nullmoth/{accel,accel/re,accel/iofam,agdc,plugin}/*.h
} > dist/manifest.txt

mesa/build-mesa.sh
[[ $(<"$MESA_DIR/VERSION") == "$MESA_VERSION" ]]
"$MESA_DIR/.venv/bin/pip" freeze >> dist/manifest.txt
shasum -a 256 "$MESA_DIR/include/vulkan/vulkan_core.h" >> dist/manifest.txt
if [[ $MACOS_MIN != 10.14 ]]; then tools/build.sh; fi
tools/build-translator.sh
cmp "$NVSRC/translator/wrapper/Cargo.lock" build/translator-src/translator/wrapper/Cargo.lock
tools/build-metal.sh
tools/build-tools.sh
xcrun clang -arch x86_64 -mmacosx-version-min=10.14 -std=c11 -O2 -Wall -Wextra -Werror \
  -fno-builtin-memcpy -fno-builtin-memset -I"$MESA_DIR/include" tools/vkmem.c -o build/vkmem
xcrun clang -arch x86_64 -mmacosx-version-min=10.14 -O2 -Wall -fobjc-arc \
  -framework Foundation -framework Metal -framework IOSurface tools/mtlhandoff.m -o build/mtlhandoff
shasum -a 256 tools/vkmem.c tools/mtlhandoff.m tools/triangle/* >> dist/manifest.txt
if [[ $MACOS_MIN == 10.14 ]]; then
  kit=Venera-mojave-user-preflight
  mkdir -p "build/$kit"/{payload/GPUBundles,licenses}
  cp -R build/VirtioGPUMetal.bundle "build/$kit/payload/GPUBundles/"
  cp VERSION LICENSE NOTICE.md "build/$kit/"
  cp vendor/nullmoth/LICENSE "build/$kit/licenses/NullMoth-PolyForm-Noncommercial-1.0.0.txt"
  cp "$MESA/docs/license.rst" "build/$kit/licenses/Mesa-license.rst"
  echo 'Mojave user-space preflight only. No kernel extensions or installer.' | tee "build/$kit/README.txt" >> dist/manifest.txt
else
  kit=Venera-graphics
  bash packaging/graphics.sh "$PWD/build/$kit"
fi
cd "build/$kit"
mkdir fixtures
cp ../{vgputest,vkprobe,vkexec,vkmem,acceltest,blobtest,dragtest,modetest,teartest,pngdiff,wininfo,citest,carender} ../mtl* fixtures/
tools=(fixtures/*)
for tool in "${tools[@]}"; do codesign -f -s - "$tool"; done
bash ../../tools/triangle/build.sh fixtures/triangle
tools+=(fixtures/triangle/control/triangle fixtures/triangle/{cli.bundle,triangle.app}/Contents/MacOS/triangle)
cp ../{compute,render}.metallib ../../tools/apptest/{gpu-page,canvas-colors}.html fixtures/
if [[ $MACOS_MIN == 10.* ]]; then
  cp ../fetch.metallib fixtures/
  echo 'Framebuffer fetch fixture deployment target 11.0' >> ../../dist/manifest.txt
fi

bundle=payload/GPUBundles/VirtioGPUMetal.bundle
binaries=("$bundle"/Contents/{MacOS/*,Resources/*.dylib} "${tools[@]}")
if [[ $MACOS_MIN == 13.0 ]]; then binaries+=(payload/Support/select-metal); fi
if [[ $MACOS_MIN != 10.14 ]]; then
  for kext in payload/OpenCore/VirtioGPU.kext payload/Extensions/VirtioGPU{Framebuffer,Accel}.kext; do
    codesign --verify --strict "$kext"
  done
  binaries=(payload/{OpenCore,Extensions}/*.kext/Contents/MacOS/* "${binaries[@]}")
fi
codesign --verify --strict "$bundle"
for lib in libvulkan_virtio.dylib libnvmtl_translate.dylib; do
  cmp "../VirtioGPUMetal.bundle/Contents/Resources/$lib" "$bundle/Contents/Resources/$lib"
done

for binary in "${binaries[@]}"; do
  echo "Checking $binary"
  lipo "$binary" -verify_arch x86_64
  case "$binary" in
    */Contents/MacOS/*) ;; # Verified with the enclosing bundle.
    *) codesign --verify --strict "$binary" ;;
  esac
  {
    file "$binary"
    shasum -a 256 "$binary"
    otool -l "$binary" | awk '
      $1 == "cmd" && $2 ~ /^LC_DYLD_/ {print}
      /cmd LC_(BUILD_VERSION|VERSION_MIN_MACOSX|RPATH)$/ {n=6}
      n>0 {print; n--}
      $1 == "path" && $2 ~ /^\// && $2 !~ /^\/(usr\/lib|System\/Library)\// {exit 1}'
    otool -L "$binary" | awk -v id="@rpath/${binary##*/}" '
      {print}
      NR > 1 && $1 !~ /^\/(usr\/lib|System\/Library)\// && $1 != id {exit 1}'
  } >> ../../dist/manifest.txt
  echo "$binary" >> ../../dist/imports.txt
  nm -um "$binary" >> ../../dist/imports.txt
done
if [[ $MACOS_MIN == 12.0 || $MACOS_MIN == 11.0 || $MACOS_MIN == 10.15 ]]; then
  grep -Fq '__ZN16IOAccelMemoryMap26_RESERVEDIOAccelMemoryMap0Ev' ../../dist/imports.txt
fi
if [[ $MACOS_MIN == 11.0 || $MACOS_MIN == 10.15 ]]; then
  grep -Fq '__ZN16IOAccelResource225_RESERVEDIOAccelResource0Ev' ../../dist/imports.txt
  grep -Fq '__ZN16IOAccelResource225_RESERVEDIOAccelResource1Ev' ../../dist/imports.txt
  grep -Fq '_kIOMasterPortDefault' ../../dist/imports.txt
  if grep -F '_kIOMainPortDefault' ../../dist/imports.txt; then exit 1; fi
fi
if [[ $MACOS_MIN == 10.15 ]]; then
  grep -Fq '__ZN20IOAccelEventMachine229_RESERVEDIOAccelEventMachine0Ev' ../../dist/imports.txt
  grep -Fq '__ZN22IOGraphicsAccelerator231_RESERVEDIOGraphicsAccelerator1Ev' ../../dist/imports.txt
  shasum -a 256 ../obj/VirtioGPUAccel/vg_tahoe_fwd.h >> ../../dist/manifest.txt
fi
if [[ $MACOS_MIN == 10.14 ]]; then
  awk -v count="${#binaries[@]}" '
    $1 == "minos" && $2 == "10.14" {ok++}
    $2 == "LC_DYLD_CHAINED_FIXUPS" || $2 == "LC_DYLD_EXPORTS_TRIE" {print; bad=1}
    END {exit (bad || ok != count)}' ../../dist/manifest.txt
  grep -Fq '_kIOMasterPortDefault' ../../dist/imports.txt
  if grep -F '_kIOMainPortDefault' ../../dist/imports.txt; then exit 1; fi
fi
find . -type f -print0 | xargs -0 shasum -a 256 > ../SHA256SUMS
mv ../SHA256SUMS .
shasum -a 256 -c SHA256SUMS
COPYFILE_DISABLE=1 tar -czf "../../dist/Venera-graphics-$GITHUB_SHA${ARCHIVE_SUFFIX:-}.tar.gz" -C .. "$kit"
