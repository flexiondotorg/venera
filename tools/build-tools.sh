#!/bin/zsh
# User-space tools and Metal shader libraries for the VM (x86_64).
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p build
CC=(xcrun clang -arch x86_64 -mmacosx-version-min=${MACOS_MIN:-26.0} -O2 -Wall)
$CC -framework IOKit -framework CoreFoundation tools/vgputest.c -o build/vgputest
$CC -I"${MESA_DIR:-$HOME/src/mesa}/include" tools/vkprobe.c -o build/vkprobe
$CC -I"${MESA_DIR:-$HOME/src/mesa}/include" tools/vkexec.c -o build/vkexec
$CC -framework IOKit -framework CoreFoundation tools/acceltest.c -o build/acceltest
$CC tools/llvmprobe.c -o build/llvmprobe
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlprobe.m -o build/mtlprobe
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlcompute.m -o build/mtlcompute
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlrender.m -o build/mtlrender
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtllat.m -o build/mtllat
$CC -fobjc-arc -framework Foundation -framework Metal -framework IOKit tools/blobtest.m -o build/blobtest
$CC -fobjc-arc -framework Cocoa tools/dragtest.m -o build/dragtest
$CC -fobjc-arc -framework Cocoa -framework QuartzCore -framework CoreGraphics tools/teartest.m -o build/teartest
$CC -fobjc-arc -framework Foundation -framework CoreGraphics -framework ImageIO tools/pngdiff.m -o build/pngdiff
$CC -fobjc-arc -framework Foundation -framework CoreGraphics tools/modetest.m -o build/modetest
$CC -fobjc-arc -framework Foundation -framework Metal -framework IOSurface tools/mtlsurface.m -o build/mtlsurface
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlcaps.m -o build/mtlcaps
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlsource.m -o build/mtlsource
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlatlas.m -o build/mtlatlas
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlpath.m -o build/mtlpath
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlptr.m -o build/mtlptr
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtltess.m -o build/mtltess
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlcube.m -o build/mtlcube
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlalign.m -o build/mtlalign
$CC -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework CoreVideo tools/mtlregroup.m -o build/mtlregroup
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlpipe.m -o build/mtlpipe
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtllifetime.m -o build/mtllifetime
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlorder.m -o build/mtlorder
$CC -fobjc-arc -framework Foundation -framework Metal -framework IOSurface tools/mtllockwait.m -o build/mtllockwait
$CC -fobjc-arc -dynamiclib -framework Foundation -framework Metal -framework IOSurface -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit -lz tools/streamprobe.m -o build/streamprobe.dylib
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtldraws.m -o build/mtldraws
$CC -fobjc-arc -framework Foundation -framework Metal tools/mtlresident.m -o build/mtlresident
$CC -fobjc-arc -Wno-deprecated-declarations -framework Foundation -framework Metal -framework AVFoundation -framework CoreMedia -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers tools/vtstill.m -o build/vtstill
$CC -framework IOKit tools/smckeys.c -o build/smckeys
$CC -fobjc-arc -framework Foundation -framework CoreGraphics tools/wininfo.m -o build/wininfo
$CC -fobjc-arc -Wno-deprecated-declarations -framework Foundation -framework Metal -framework CoreImage tools/citest.m -o build/citest
$CC -fobjc-arc -framework Foundation -framework Metal -framework QuartzCore -framework CoreGraphics -framework ImageIO tools/carender.m -o build/carender
$CC -fobjc-arc -framework Cocoa -framework Metal -framework QuartzCore -framework IOSurface -framework ImageIO tools/mtlwindow.m -o build/mtlwindow
for s in compute render; do
  flags=()
  if [[ $s == render && ${MACOS_MIN:-26.0} == 10.* ]]; then
    # macOS 10.x rejects fragment colour inputs. Keep the fetch test in a separate library.
    xcrun metal -target air64-apple-macos11.0 -c tools/shaders/render.metal -o build/fetch.air
    xcrun metallib build/fetch.air -o build/fetch.metallib
    flags=(-DVG_FETCH_SIDECAR)
  fi
  xcrun metal -target air64-apple-macos${MACOS_MIN:-26.0} $flags -c tools/shaders/$s.metal -o build/$s.air
  xcrun metallib build/$s.air -o build/$s.metallib
done
file build/vgputest build/vkprobe build/vkexec build/acceltest build/llvmprobe build/mtlprobe build/mtlcompute
$CC -fobjc-arc -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo tools/vtenc.m -framework IOSurface -framework AVFoundation -o build/vtenc
