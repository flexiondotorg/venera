#!/bin/zsh
# Build the kexts into build/<Name>.kext (x86_64, macOS 26 by default):
#   VirtioGPU.kext            - the core, injected by OpenCore (Boot kernel collection)
#   VirtioGPUFramebuffer.kext - the IOFramebuffer, loaded from /Library/Extensions (Auxiliary KC)
#   VirtioGPUAccel.kext       - the IOAccelerator (stage 4), Auxiliary KC; NV's reconstructed IOAccel headers
#   VeneraVideo.kext          - hardware video decoding through the host (Apple's paravirtualized VideoToolbox), OpenCore
#   VeneraHide.kext           - hides the VM from kern.hv_vmm_present (Apple Account sign-in), OpenCore; replaces VMHide
#   VeneraConsole.kext        - QEMU's virtio-serial device (the guest agent's port) in place of Apple's driver, OpenCore
#   VeneraBalloon.kext        - QEMU's virtio-balloon device, statistics only (Proxmox's memory figure), OpenCore
set -euo pipefail
cd "${0:A:h}/.."
SDK=$(xcrun --sdk macosx --show-sdk-path)
COMMON=(-arch x86_64 -mmacosx-version-min=${MACOS_MIN:-26.0} -O2 -Wall -Wno-unused-parameter -Wno-deprecated-declarations
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT
  -fno-builtin -fno-common -mkernel -nostdinc -nostdlib
  -isysroot "$SDK" -I"$SDK/System/Library/Frameworks/Kernel.framework/Headers")
CXXFLAGS=($COMMON -std=gnu++17 -fno-rtti -fno-exceptions -fapple-kext)
CFLAGS=($COMMON -std=gnu11)

# only the kexts: build/ also holds the translator, the Metal bundle and the test tools
rm -rf build/obj build/VirtioGPU.kext build/VirtioGPUFramebuffer.kext build/VirtioGPUAccel.kext build/VeneraVideo.kext build/VeneraConsole.kext build/VeneraBalloon.kext build/VeneraHide.kext && mkdir -p build
for NAME in VirtioGPU VirtioGPUFramebuffer VirtioGPUAccel VeneraVideo VeneraConsole VeneraBalloon VeneraHide; do
  SRC=kext/$NAME
  EXTRA=()
  [[ $NAME == VirtioGPUAccel ]] && EXTRA=(-DNM_TAHOE -Ivendor/nullmoth/accel -Ivendor/nullmoth/accel/re -Ivendor/nullmoth/accel/iofam -Ivendor/nullmoth/agdc)
  # Monterey still uses a reserved entry at IOAccelMemoryMap slot 50.
  [[ $NAME == VirtioGPUAccel && ${MACOS_MIN:-} == 12.0 ]] && EXTRA+=(-DNM_ERA=1200)
  # Big Sur also reserves IOAccelResource2 slots 70 and 71.
  [[ $NAME == VirtioGPUAccel && ${MACOS_MIN:-} == 11.0 ]] && EXTRA+=(-DNM_ERA=1100)
  OUT=build/$NAME.kext
  OBJ=build/obj/$NAME
  mkdir -p $OBJ "$OUT/Contents/MacOS"
  cp $SRC/Info.plist "$OUT/Contents/Info.plist"
  if [[ $NAME == VirtioGPUFramebuffer && ${MACOS_MIN:-} == 10.15 ]]; then
    EXTRA+=(-DVGPU_CATALINA)
    /usr/libexec/PlistBuddy -c 'Set :IOKitPersonalities:VirtioGPUFramebufferAppleParavirt:IOClass VirtioGPUFramebufferAMD' "$OUT/Contents/Info.plist"
  fi
  if [[ $NAME == VirtioGPUAccel && ${MACOS_MIN:-} == 10.15 ]]; then
    python3 tools/catalina-fwd.py < vendor/nullmoth/accel/vg_tahoe_fwd.h > "$OBJ/vg_tahoe_fwd.h"
    EXTRA=(-DNM_ERA=1015 -I"$OBJ" "${EXTRA[@]}")
  fi
  SRCS=($SRC/*.cpp)
  [[ $NAME == VeneraConsole || $NAME == VeneraBalloon ]] && SRCS+=(kext/VirtioGPU/VirtioPCI.cpp)   # the virtio-pci transport, shared
  for f in $SRCS; do
    xcrun clang++ "${CXXFLAGS[@]}" "${EXTRA[@]}" -c "$f" -o "$OBJ/${f:t:r}.o"
  done
  for f in $SRC/*.c; do
    xcrun clang -x c "${CFLAGS[@]}" -c "$f" -o "$OBJ/${f:t:r}.o"
  done
  xcrun clang++ -arch x86_64 -mmacosx-version-min=${MACOS_MIN:-26.0} -isysroot "$SDK" -nostdlib \
    -Xlinker -kext -Xlinker -no_data_const -lkmod -lkmodc++ -lcc_kext $OBJ/*.o \
    -o "$OUT/Contents/MacOS/$NAME" 2> >(grep -v "was built for newer" >&2)
  plutil -lint "$OUT/Contents/Info.plist" >/dev/null
  codesign -s - --force "$OUT" 2>/dev/null || true
  file "$OUT/Contents/MacOS/$NAME"
done
