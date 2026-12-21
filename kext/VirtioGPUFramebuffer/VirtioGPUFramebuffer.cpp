// VirtioGPUFramebuffer - stage 2c: the screen. A kext of its own in the Auxiliary kernel
// collection, because IOFramebuffer lives in IOGraphicsFamily (System KC), which OpenCore can't
// link injected kexts against.
//
// Matches the VirtioGPUDisplay nub that VirtioGPU.kext (the core, injected by OpenCore) publishes,
// and talks to the core only through callPlatformFunction (../VirtioGPUAPI.h). Gives WindowServer
// a block of contiguous RAM as VRAM (aperture), shows it through a virtio-gpu 2D scanout resource,
// and pushes the whole frame to the host 30 times a second (WindowServer doesn't say what
// changed). Hardware cursor: 64x64 ARGB images converted by convertCursorImage, shown and moved on
// the device's cursor queue, so pointer motion doesn't depend on the frame flush. The core's
// VirtioGPUFramebufferSlot keeps IONDRVFramebuffer off the PCI device, so this is the only
// framebuffer.
//
// Stage 5a: what WindowServer's accelerated path needs from a framebuffer: IOFBDependentIndex (the display machine and
// AGDC name framebuffers by it), a VBL interrupt (a 60 Hz timer: the display pipe completes transactions and WindowServer
// paces frames on it) and the scanout's RAM for the accelerator's display pipe to copy composited frames into
// (kVGPUFBScanoutInfo / kVGPUFBPresent in ../VirtioGPUAPI.h).
//
// Stage 5b: CoreDisplay takes the IOPresentment path (and WindowServer composites with Metal) only when every
// IOFramebuffer's class name names a GPU vendor it knows: "Intel", "AMD", "NVDA" or "AppleParavirt"
// (GetGPUVendorForFramebufferService; any other name makes the vendor mask 0 and UseIOPresentment() false). So at
// vgpuaccel>=4 the framebuffer is VirtioGPUFramebufferAppleParavirt, the same class under a name with Apple's
// paravirtual GPU's vendor (the closest thing: a VM's GPU with a display pipe and no mux). Catalina predates
// AppleParavirt, so its build uses the AMD class name for IOPresentment. Below 4, or with
// -vgpunovendor, it is plain VirtioGPUFramebuffer and the software desktop is untouched.

#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <IOKit/graphics/IOFramebuffer.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>

#include "../VirtioGPUAPI.h"

namespace {

struct Mode {
    uint32_t width;
    uint32_t height;
};

// Mode IDs are index + 1. The host's preferred size is added if it isn't here. The larger ones are for Retina: with
// Venera's display override (install.sh: scale-resolutions for QEMU's display), macOS offers 2560x1600 as "looks like
// 1280x800" at twice the pixels, which a Retina Mac's Screen Sharing shows sharp. VRAM is sized for the largest mode
// (3840x2160: 32 MB of contiguous RAM); when that much isn't there, the modes above 1920x1200 go.
const Mode kBaseModes[] = {{1024, 768},  {1280, 800},  {1440, 900},  {1680, 1050}, {1920, 1080},
                           {1920, 1200}, {2560, 1440}, {2560, 1600}, {2880, 1800}, {3840, 2160}};
constexpr unsigned kMaxModes = 12;
constexpr uint32_t kMaxWidth = 3840;
constexpr uint32_t kMaxHeight = 2400;
constexpr uint32_t kSmallArea = 1920 * 1200; // the fallback's largest
constexpr uint32_t kFlushIntervalMs = 33;
constexpr uint32_t kVblHz = kVGPUDisplayRefreshHz; // vgpuvblhz=N (24-240) runs the timer at N to measure
constexpr unsigned kMaxVblClients = 4;

const char kPixelFormats[] = IO32BitDirectPixels "\0";

} // namespace

class VirtioGPUFramebuffer : public IOFramebuffer {
    OSDeclareDefaultStructors(VirtioGPUFramebuffer)

public:
    IOService *probe(IOService *provider, SInt32 *score) override;
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;

    IOReturn enableController() override;
    bool isConsoleDevice() override { return false; }
    IODeviceMemory *getApertureRange(IOPixelAperture aperture) override;
    IODeviceMemory *getVRAMRange() override;
    const char *getPixelFormats() override { return kPixelFormats; }
    IOItemCount getDisplayModeCount() override { return modeCount_; }
    IOReturn getDisplayModes(IODisplayModeID *allDisplayModes) override;
    IOReturn getInformationForDisplayMode(IODisplayModeID mode, IODisplayModeInformation *info) override;
    UInt64 getPixelFormatsForDisplayMode(IODisplayModeID, IOIndex) override { return 0; }
    IOReturn getPixelInformation(IODisplayModeID mode, IOIndex depth, IOPixelAperture aperture,
                                 IOPixelInformation *info) override;
    IOReturn getCurrentDisplayMode(IODisplayModeID *mode, IOIndex *depth) override;
    IOReturn setDisplayMode(IODisplayModeID mode, IOIndex depth) override;
    IOReturn getStartupDisplayMode(IODisplayModeID *mode, IOIndex *depth) override;
    IOReturn getTimingInfoForDisplayMode(IODisplayModeID mode, IOTimingInformation *info) override;
    IOItemCount getConnectionCount() override { return 1; }
    IOReturn getAttribute(IOSelect attribute, uintptr_t *value) override;
    IOReturn getAttributeForConnection(IOIndex index, IOSelect attribute, uintptr_t *value) override;
    IOReturn setAttributeForConnection(IOIndex index, IOSelect attribute, uintptr_t value) override;
    bool hasDDCConnect(IOIndex index) override;
    IOReturn setCursorImage(void *cursorImage) override;
    IOReturn setCursorState(SInt32 x, SInt32 y, bool visible) override;
    IOReturn getDDCBlock(IOIndex index, UInt32 blockNumber, IOSelect blockType, IOOptionBits options,
                         UInt8 *data, IOByteCount *length) override;
    IOReturn registerForInterruptType(IOSelect type, IOFBInterruptProc proc, OSObject *target, void *ref,
                                      void **interruptRef) override;
    IOReturn unregisterInterrupt(void *interruptRef) override;
    IOReturn setInterruptState(void *interruptRef, UInt32 state) override;
    IOReturn callPlatformFunction(const OSSymbol *function, bool wait, void *p1, void *p2, void *p3,
                                  void *p4) override;

private:
    const Mode *modeFor(IODisplayModeID id) const {
        return (id >= 1 && (unsigned)id <= modeCount_) ? &modes_[id - 1] : nullptr;
    }
    bool applyMode(IODisplayModeID id);
    void log(const char *fmt, ...) __attribute__((format(printf, 2, 3)));
    void preferRetinaSize();
    IOReturn call(const char *function, void *p1 = nullptr, void *p2 = nullptr, void *p3 = nullptr,
                  void *p4 = nullptr);
    bool setScanout(uint32_t w, uint32_t h, uint32_t stride) {
        return call(kVGPUSetScanout, vram_, (void *)(uintptr_t)w, (void *)(uintptr_t)h,
                    (void *)(uintptr_t)stride) == kIOReturnSuccess;
    }
    void publish() { call(kVGPULog, nullptr, (void *)1); }
    void flushTick(IOTimerEventSource *timer);
    void vblTick(IOTimerEventSource *timer);

    IOService *nub_ = nullptr;
    OSData *edid_ = nullptr;
    IOBufferMemoryDescriptor *vram_ = nullptr;
    uint64_t vramPhys_ = 0;
    uint32_t vramBytes_ = 0;
    Mode modes_[kMaxModes] = {};
    unsigned modeCount_ = 0;
    IODisplayModeID preferredMode_ = 0;
    IODisplayModeID defaultMode_ = 0; // what the EDID names as preferred: preferredMode_, or its Retina size
    IODisplayModeID currentMode_ = 0;
    // Own work loop: a flush waits ~4 ms on the host, which shouldn't hold IOFramebuffer's.
    IOWorkLoop *flushLoop_ = nullptr;
    IOTimerEventSource *flushTimer_ = nullptr;
    volatile bool flushing_ = false;
    uint32_t cursorPixels_[kVGPUCursorSize * kVGPUCursorSize] = {};
    uint32_t cursorHotX_ = 0, cursorHotY_ = 0;
    bool cursorReady_ = false;
    uint32_t cursorImages_ = 0, cursorMoves_ = 0;
    uint32_t ticks_ = 0;
    // VBL: registered handlers and the timer that calls them (own work loop: a handler may take IOFramebuffer's locks).
    struct VblClient {
        IOFBInterruptProc proc;
        OSObject *target;
        void *ref;
        volatile bool enabled;
    };
    VblClient vbl_[kMaxVblClients] = {};
    IOWorkLoop *vblLoop_ = nullptr;
    IOTimerEventSource *vblTimer_ = nullptr;
    uint64_t vblCount_ = 0;
    uint32_t vblHz_ = kVblHz;
    uint64_t vblInterval_ = 0, vblNext_ = 0;   // absolute time: each tick on its deadline, not 16.667 ms after the last (round 21)
    uint32_t presents_ = 0;
};

OSDefineMetaClassAndStructors(VirtioGPUFramebuffer, IOFramebuffer)

// Matched first (higher IOProbeScore); declines unless the accelerator will arm WindowServer, and the plain class
// matches instead.
#ifdef VGPU_CATALINA
class VirtioGPUFramebufferAMD : public VirtioGPUFramebuffer {
    OSDeclareDefaultStructors(VirtioGPUFramebufferAMD)
#else
class VirtioGPUFramebufferAppleParavirt : public VirtioGPUFramebuffer {
    OSDeclareDefaultStructors(VirtioGPUFramebufferAppleParavirt)
#endif

public:
    IOService *probe(IOService *provider, SInt32 *score) override {
        uint32_t level = 0;
        bool novendor = false;
        PE_parse_boot_argn("vgpuaccel", &level, sizeof(level));
        PE_parse_boot_argn("-vgpunovendor", &novendor, sizeof(novendor));
        if (level < 4 || novendor) {
            return nullptr;
        }
        return VirtioGPUFramebuffer::probe(provider, score);
    }
};

#ifdef VGPU_CATALINA
OSDefineMetaClassAndStructors(VirtioGPUFramebufferAMD, VirtioGPUFramebuffer)
#else
OSDefineMetaClassAndStructors(VirtioGPUFramebufferAppleParavirt, VirtioGPUFramebuffer)
#endif

void VirtioGPUFramebuffer::log(const char *fmt, ...) {
    char line[200];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    char prefixed[210];
    snprintf(prefixed, sizeof(prefixed), "fb: %s", line);
    IOLog("VirtioGPU %s\n", prefixed);
    call(kVGPULog, prefixed);
}

IOReturn VirtioGPUFramebuffer::call(const char *function, void *p1, void *p2, void *p3, void *p4) {
    if (!nub_) {
        return kIOReturnNotReady;
    }
    const OSSymbol *sym = OSSymbol::withCString(function);
    if (!sym) {
        return kIOReturnNoMemory;
    }
    IOReturn r = nub_->callPlatformFunction(sym, false, p1, p2, p3, p4);
    sym->release();
    return r;
}

IOService *VirtioGPUFramebuffer::probe(IOService *provider, SInt32 *score) {
    // -vgpuoff is handled by the core: without it there's no VirtioGPUDisplay nub to match.
    return IOFramebuffer::probe(provider, score);
}

bool VirtioGPUFramebuffer::start(IOService *provider) {
    nub_ = provider; // VirtioGPUDisplay, published by the core once the device is up
    uint32_t pw = 0, ph = 0;
    if (call(kVGPUPreferredSize, &pw, &ph) != kIOReturnSuccess) {
        IOLog("VirtioGPU fb: the core didn't answer; not starting\n");
        nub_ = nullptr;
        return false;
    }
    if (call(kVGPUCopyEDID, &edid_) != kIOReturnSuccess) {
        edid_ = nullptr;
    }
    for (const Mode &m : kBaseModes) {
        modes_[modeCount_++] = m;
        if (m.width == pw && m.height == ph) {
            preferredMode_ = (IODisplayModeID)modeCount_;
        }
    }
    if (!preferredMode_ && pw && ph && pw <= kMaxWidth && ph <= kMaxHeight) {
        modes_[modeCount_++] = {pw, ph};
        preferredMode_ = (IODisplayModeID)modeCount_;
    }
    if (!preferredMode_) {
        preferredMode_ = 2; // 1280x800
    }

    for (int attempt = 0; attempt < 2 && !vram_; attempt++) {
        uint32_t area = 0;
        for (unsigned i = 0; i < modeCount_; i++) {
            area = modes_[i].width * modes_[i].height > area ? modes_[i].width * modes_[i].height : area;
        }
        vramBytes_ = (uint32_t)round_page(area * 4);
        vram_ = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
            kernel_task, kIODirectionInOut | kIOMemoryPhysicallyContiguous, vramBytes_, 0xFFFFFFFFFFFFF000ULL);
        if (vram_ && vram_->prepare() != kIOReturnSuccess) {
            OSSafeReleaseNULL(vram_);
        }
        if (!vram_ && attempt == 0) { // keep the modes up to 1920x1200 (the preferred one too, if it fits)
            log("VRAM allocation (%u bytes) failed: modes up to 1920x1200 only", vramBytes_);
            const Mode prefMode = modes_[preferredMode_ - 1];
            unsigned n = 0;
            preferredMode_ = 0;
            for (unsigned i = 0; i < modeCount_; i++) {
                if (modes_[i].width * modes_[i].height <= kSmallArea) {
                    modes_[n++] = modes_[i];
                    if (modes_[i].width == prefMode.width && modes_[i].height == prefMode.height) {
                        preferredMode_ = (IODisplayModeID)n;
                    }
                }
            }
            modeCount_ = n;
            if (!preferredMode_) {
                preferredMode_ = 2; // 1280x800
            }
        }
    }
    if (!vram_) {
        log("VRAM allocation (%u bytes) failed", vramBytes_);
        OSSafeReleaseNULL(edid_);
        nub_ = nullptr;
        return false;
    }
    bzero(vram_->getBytesNoCopy(), vramBytes_);
    vramPhys_ = vram_->getPhysicalSegment(0, nullptr, kIOMemoryMapperNone);
    log("start: %u modes, preferred %u (%ux%u), VRAM %u bytes at 0x%llx", modeCount_, preferredMode_,
        modes_[preferredMode_ - 1].width, modes_[preferredMode_ - 1].height, vramBytes_,
        (unsigned long long)vramPhys_);
    defaultMode_ = preferredMode_;
    preferRetinaSize();

    flushLoop_ = IOWorkLoop::workLoop();
    flushTimer_ = IOTimerEventSource::timerEventSource(
        this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &VirtioGPUFramebuffer::flushTick));
    if (!flushLoop_ || !flushTimer_ || flushLoop_->addEventSource(flushTimer_) != kIOReturnSuccess) {
        log("flush timer setup failed");
        return false;
    }
    // The accelerator's display machine and AGDC's 0x980 answer find framebuffers by these (NV's NVRMFB sets both);
    // they must be there before IOFramebuffer::start registers the service.
    setProperty("IOFBDependentID", 0x5647505500000001ULL, 64);
    setProperty("IOFBDependentIndex", 0ULL, 32);
    vblLoop_ = IOWorkLoop::workLoop();
    vblTimer_ = IOTimerEventSource::timerEventSource(
        this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &VirtioGPUFramebuffer::vblTick));
    if (!vblLoop_ || !vblTimer_ || vblLoop_->addEventSource(vblTimer_) != kIOReturnSuccess) {
        log("VBL timer setup failed");
        return false;
    }
    uint32_t hz = kVblHz;
    if (PE_parse_boot_argn("vgpuvblhz", &hz, sizeof(hz)) && (hz < 24 || hz > 240)) {
        hz = kVblHz;
    }
    vblHz_ = hz;
    if (hz != kVblHz) {
        log("VBL timer at %u Hz (vgpuvblhz; the modes still say %u)", hz, kVblHz);
    }
    nanoseconds_to_absolutetime(1000000000ull / hz, &vblInterval_);
    vblNext_ = mach_absolute_time() + vblInterval_;
    vblTimer_->wakeAtTime(vblNext_);
    if (!IOFramebuffer::start(provider)) {
        log("IOFramebuffer::start failed");
        return false;
    }
    publish();
    return true;
}

void VirtioGPUFramebuffer::stop(IOService *provider) {
    flushing_ = false;
    if (vblTimer_) {
        vblTimer_->cancelTimeout();
        if (vblLoop_) {
            vblLoop_->removeEventSource(vblTimer_);
        }
        OSSafeReleaseNULL(vblTimer_);
    }
    OSSafeReleaseNULL(vblLoop_);
    if (flushTimer_) {
        flushTimer_->cancelTimeout();
        if (flushLoop_) {
            flushLoop_->removeEventSource(flushTimer_);
        }
        OSSafeReleaseNULL(flushTimer_);
    }
    OSSafeReleaseNULL(flushLoop_);
    if (nub_) {
        call(kVGPUDisableScanout);
        nub_ = nullptr;
    }
    OSSafeReleaseNULL(edid_);
    if (vram_) {
        vram_->complete();
        vram_->release();
        vram_ = nullptr;
    }
    IOFramebuffer::stop(provider);
}

bool VirtioGPUFramebuffer::applyMode(IODisplayModeID id) {
    const Mode *m = modeFor(id);
    if (!m || !nub_) {
        return false;
    }
    bool ok = setScanout(m->width, m->height, m->width * 4);
    log("mode %d %ux%u -> %s", id, m->width, m->height, ok ? "on screen" : "FAILED");
    if (ok) {
        currentMode_ = id;
        if (!flushing_ && flushTimer_) {
            flushing_ = true;
            flushTimer_->setTimeoutMS(kFlushIntervalMs);
        }
    }
    publish();
    return ok;
}

void VirtioGPUFramebuffer::flushTick(IOTimerEventSource *) {
    if (!flushing_) {
        return;
    }
    if (const Mode *m = modeFor(currentMode_)) {
        call(kVGPUFlush, nullptr, nullptr, (void *)(uintptr_t)m->width, (void *)(uintptr_t)m->height);
    }
    if (++ticks_ % 300 == 0) { // every ~10 s
        publish();
    }
    flushTimer_->setTimeoutMS(kFlushIntervalMs);
}

IOReturn VirtioGPUFramebuffer::enableController() {
    log("enableController");
    return applyMode(currentMode_ ? currentMode_ : preferredMode_) ? kIOReturnSuccess : kIOReturnError;
}

IODeviceMemory *VirtioGPUFramebuffer::getApertureRange(IOPixelAperture aperture) {
    const Mode *m = modeFor(currentMode_ ? currentMode_ : preferredMode_);
    if (aperture != kIOFBSystemAperture || !m) {
        return nullptr;
    }
    return IODeviceMemory::withRange(vramPhys_, round_page(m->width * 4 * m->height));
}

IODeviceMemory *VirtioGPUFramebuffer::getVRAMRange() {
    return IODeviceMemory::withRange(vramPhys_, vramBytes_);
}

IOReturn VirtioGPUFramebuffer::getDisplayModes(IODisplayModeID *allDisplayModes) {
    for (unsigned i = 0; i < modeCount_; i++) {
        allDisplayModes[i] = (IODisplayModeID)(i + 1);
    }
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::getInformationForDisplayMode(IODisplayModeID id,
                                                            IODisplayModeInformation *info) {
    const Mode *m = modeFor(id);
    if (!m || !info) {
        return kIOReturnBadArgument;
    }
    bzero(info, sizeof(*info));
    info->nominalWidth = m->width;
    info->nominalHeight = m->height;
    info->refreshRate = kVblHz << 16;
    info->maxDepthIndex = 0;
    info->flags = kDisplayModeValidFlag | kDisplayModeSafeFlag;
    if (m->width >= 2560) { // can back a Retina mode (the display override's scale-resolutions name these sizes)
        info->flags |= kDisplayModeValidForHiResFlag;
    }
    // The default as the host's EDID has it; none when the EDID names the Retina size (preferRetinaSize): macOS calls
    // that one the default from the EDID alone, and a Default flag on it made a fresh install start there, in 1x
    // 2560x1600, instead of in the mode the framebuffer is in (round 23, VM 108).
    if (id == preferredMode_ && defaultMode_ == preferredMode_) {
        info->flags |= kDisplayModeDefaultFlag;
    }
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::getPixelInformation(IODisplayModeID id, IOIndex depth,
                                                   IOPixelAperture aperture, IOPixelInformation *info) {
    const Mode *m = modeFor(id);
    if (!m || depth != 0 || aperture != kIOFBSystemAperture || !info) {
        return kIOReturnBadArgument;
    }
    bzero(info, sizeof(*info));
    info->bytesPerRow = m->width * 4;
    info->bitsPerPixel = 32;
    info->pixelType = kIORGBDirectPixels;
    info->componentCount = 3;
    info->bitsPerComponent = 8;
    info->componentMasks[0] = 0x00ff0000;
    info->componentMasks[1] = 0x0000ff00;
    info->componentMasks[2] = 0x000000ff;
    strlcpy(info->pixelFormat, IO32BitDirectPixels, sizeof(info->pixelFormat));
    info->activeWidth = m->width;
    info->activeHeight = m->height;
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::getCurrentDisplayMode(IODisplayModeID *mode, IOIndex *depth) {
    if (mode) {
        *mode = currentMode_ ? currentMode_ : preferredMode_;
    }
    if (depth) {
        *depth = 0;
    }
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::setDisplayMode(IODisplayModeID mode, IOIndex depth) {
    if (!modeFor(mode) || depth != 0) {
        return kIOReturnBadArgument;
    }
    return applyMode(mode) ? kIOReturnSuccess : kIOReturnError;
}

IOReturn VirtioGPUFramebuffer::getStartupDisplayMode(IODisplayModeID *mode, IOIndex *depth) {
    if (mode) {
        *mode = preferredMode_;
    }
    if (depth) {
        *depth = 0;
    }
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::getTimingInfoForDisplayMode(IODisplayModeID id, IOTimingInformation *info) {
    const Mode *m = modeFor(id);
    if (!m || !info) {
        return kIOReturnBadArgument;
    }
    bzero(info, sizeof(*info));
    info->appleTimingID = kIOTimingIDApple_FixedRateLCD;
    info->flags = kIODetailedTimingValid;
    auto &d = info->detailedInfo.v2;
    d.horizontalActive = m->width;
    d.horizontalBlanking = 160;
    d.horizontalSyncOffset = 48;
    d.horizontalSyncPulseWidth = 32;
    d.verticalActive = m->height;
    d.verticalBlanking = 30;
    d.verticalSyncOffset = 3;
    d.verticalSyncPulseWidth = 6;
    d.pixelClock = (uint64_t)(m->width + 160) * (m->height + 30) * kVblHz;
    d.minPixelClock = d.pixelClock;
    d.maxPixelClock = d.pixelClock;
    return kIOReturnSuccess;
}

IOReturn VirtioGPUFramebuffer::getAttribute(IOSelect attribute, uintptr_t *value) {
    if (attribute == kIOHardwareCursorAttribute) {
        if (value) {
            *value = 1; // cursor queue
        }
        return kIOReturnSuccess;
    }
    return IOFramebuffer::getAttribute(attribute, value);
}

IOReturn VirtioGPUFramebuffer::getAttributeForConnection(IOIndex index, IOSelect attribute,
                                                         uintptr_t *value) {
    switch (attribute) {
    case kConnectionEnable:
    case kConnectionCheckEnable:
        if (value) {
            *value = 1;
        }
        return kIOReturnSuccess;
    case kConnectionFlags:
        if (value) {
            *value = 0;
        }
        return kIOReturnSuccess;
    case kConnectionSupportsHLDDCSense:
        return edid_ ? kIOReturnSuccess : kIOReturnUnsupported;
    case kConnectionDisplayParameterCount:
        if (value) {
            *value = 0;
        }
        return kIOReturnSuccess;
    default:
        return IOFramebuffer::getAttributeForConnection(index, attribute, value);
    }
}

IOReturn VirtioGPUFramebuffer::setAttributeForConnection(IOIndex index, IOSelect attribute, uintptr_t value) {
    switch (attribute) {
    case kConnectionEnable:
    case kConnectionCheckEnable:
        return kIOReturnSuccess;
    default:
        return IOFramebuffer::setAttributeForConnection(index, attribute, value);
    }
}

// The size the EDID names as preferred is the one macOS calls the default, and System Settings lists the default size
// once: its 1x mode and the Retina one twice its size as one entry, "1280 x 800 (Default)", that always picks Retina.
// Once away from 1x 1280x800 there was no way back to it (round 23). So when the mode twice the host's size is here
// (and so offered as Retina), the EDID's first timing becomes that size's: Settings then lists "1280 x 800" (Retina)
// and "1280 x 800 (low resolution)" as it does every other size, and calls the twice-as-big 1x mode the default. No
// mode is flagged Default then, so a fresh install keeps the host's size, which the framebuffer starts in.
// The timing is CVT reduced blanking at 60 Hz, the image size and the rest of the EDID as the host gave them.
void VirtioGPUFramebuffer::preferRetinaSize() {
    const Mode *p = modeFor(preferredMode_);
    if (!p || !edid_ || edid_->getLength() < 128) {
        return;
    }
    IODisplayModeID twice = 0;
    for (unsigned i = 0; i < modeCount_; i++) {
        if (modes_[i].width == 2 * p->width && modes_[i].height == 2 * p->height && modes_[i].width >= 2560) {
            twice = (IODisplayModeID)(i + 1);
        }
    }
    const uint8_t *in = static_cast<const uint8_t *>(edid_->getBytesNoCopy());
    if (!twice || (in[54] == 0 && in[55] == 0)) { // no such mode, or the first descriptor isn't a timing
        return;
    }
    const uint32_t ha = 2 * p->width, va = 2 * p->height, hb = 160, hfp = 48, hsw = 32, vfp = 3;
    const uint32_t ratio = ha * 10 / va; // CVT's vertical sync width by aspect ratio
    const uint32_t vsw = ratio == 13 ? 4 : ratio == 17 ? 5 : ratio == 16 ? 6 : 10;
    const uint32_t lineNs = (16666667 - 460000) / va; // the line time for a 460 us minimum blanking
    uint32_t vb = 460000 / lineNs + 1;
    vb = vb < vfp + vsw + 6 ? vfp + vsw + 6 : vb;
    uint32_t clock = (uint32_t)((uint64_t)60 * (ha + hb) * (va + vb) / 10000); // 10 kHz units
    clock -= clock % 25;                                                        // CVT's 0.25 MHz steps
    OSData *copy = OSData::withBytes(in, edid_->getLength());
    if (!copy) {
        return;
    }
    uint8_t *e = static_cast<uint8_t *>(const_cast<void *>(copy->getBytesNoCopy()));
    uint8_t *d = e + 54;
    d[0] = (uint8_t)clock, d[1] = (uint8_t)(clock >> 8);
    d[2] = (uint8_t)ha, d[3] = (uint8_t)hb, d[4] = (uint8_t)(((ha >> 8) << 4) | (hb >> 8));
    d[5] = (uint8_t)va, d[6] = (uint8_t)vb, d[7] = (uint8_t)(((va >> 8) << 4) | (vb >> 8));
    d[8] = (uint8_t)hfp, d[9] = (uint8_t)hsw, d[10] = (uint8_t)(((vfp & 15) << 4) | (vsw & 15));
    d[11] = (uint8_t)(((hfp >> 8) << 6) | ((hsw >> 8) << 4) | ((vfp >> 4) << 2) | (vsw >> 4));
    uint8_t sum = 0; // bytes 12-17 (image size, borders, flags) stay the host's
    for (unsigned i = 0; i < 127; i++) {
        sum += e[i];
    }
    e[127] = (uint8_t)(0x100 - sum);
    OSSafeReleaseNULL(edid_);
    edid_ = copy;
    defaultMode_ = twice;
    log("EDID: preferred timing %ux%u (the Retina size of %ux%u), so Settings lists both of every size", ha, va,
        p->width, p->height);
}

bool VirtioGPUFramebuffer::hasDDCConnect(IOIndex index) {
    return index == 0 && edid_ && edid_->getLength() >= 128;
}

IOReturn VirtioGPUFramebuffer::getDDCBlock(IOIndex index, UInt32 blockNumber, IOSelect blockType,
                                           IOOptionBits, UInt8 *data, IOByteCount *length) {
    OSData *edid = edid_;
    if (index != 0 || blockType != kIODDCBlockTypeEDID || !edid || !data || !length || blockNumber < 1) {
        return kIOReturnBadArgument;
    }
    uint32_t offset = (blockNumber - 1) * 128;
    if (offset + 128 > edid->getLength() || *length < 128) {
        return kIOReturnBadArgument;
    }
    memcpy(data, static_cast<const uint8_t *>(edid->getBytesNoCopy()) + offset, 128);
    *length = 128;
    return kIOReturnSuccess;
}

// ---- Hardware cursor ----

IOReturn VirtioGPUFramebuffer::setCursorImage(void *cursorImage) {
    IOHardwareCursorDescriptor desc;
    bzero(&desc, sizeof(desc));
    desc.majorVersion = kHardwareCursorDescriptorMajorVersion;
    desc.height = kVGPUCursorSize;
    desc.width = kVGPUCursorSize;
    desc.bitDepth = 32; // ARGB, which is B8G8R8A8 in memory
    IOHardwareCursorInfo info;
    bzero(&info, sizeof(info));
    info.majorVersion = kHardwareCursorInfoMajorVersion;
    bzero(cursorPixels_, sizeof(cursorPixels_));
    info.hardwareCursorData = reinterpret_cast<UInt8 *>(cursorPixels_);
    if (!convertCursorImage(cursorImage, &desc, &info)) {
        return kIOReturnUnsupported;
    }
    // convertCursorImage packs rows at the cursor's own width; the device wants a 64-pixel stride.
    uint32_t w = info.cursorWidth, h = info.cursorHeight;
    if (w && w < kVGPUCursorSize) {
        for (int y = (int)h - 1; y >= 0; y--) {
            memmove(&cursorPixels_[y * kVGPUCursorSize], &cursorPixels_[y * w], w * 4);
            bzero(&cursorPixels_[y * kVGPUCursorSize + w], (kVGPUCursorSize - w) * 4);
        }
    }
    // macOS hands the image over with premultiplied alpha; the device (QEMU) takes straight alpha. QEMU's VNC cursor
    // (Proxmox's console) has no alpha, only a mask: a pixel is drawn solid from half opacity up, and hidden below it.
    // So each partly transparent pixel gets its color back (premultiplied, the anti-aliased rim of the spinning wait
    // cursor came out as a dark, ragged ring), and the cursor's drop shadow (black, partly transparent) stays under half
    // opacity: where it was over half, the console drew it as solid black specks under the cursor. A client with
    // alpha (SPICE) still draws the shadow, its darkest part a little lighter.
    // Proxmox's console (noVNC 1.x) also reads a VNC cursor's red and blue the wrong way round (its rich-cursor decoder
    // takes BGRX while it asks QEMU for RGBX), so the wait cursor's orange came out light blue: red and blue are sent
    // swapped, which that console shows right. The boot argument -vgpucursorrgb keeps them as they are, for a viewer
    // that reads them right.
    static int swapRB = -1;
    if (swapRB < 0) {
        bool keep = false;
        PE_parse_boot_argn("-vgpucursorrgb", &keep, sizeof(keep));
        swapRB = keep ? 0 : 1;
    }
    for (uint32_t i = 0; i < kVGPUCursorSize * kVGPUCursorSize; i++) {
        const uint32_t px = cursorPixels_[i];
        uint32_t a = px >> 24, r = (px >> 16) & 0xff, g = (px >> 8) & 0xff, b = px & 0xff;
        if (a && a < 255) {
            r = r * 255 / a;
            g = g * 255 / a;
            b = b * 255 / a;
            r = r > 255 ? 255 : r;
            g = g > 255 ? 255 : g;
            b = b > 255 ? 255 : b;
            if (a >= 128 && r < 48 && g < 48 && b < 48) {
                a = 127;   // shadow
            }
        }
        cursorPixels_[i] = swapRB ? (a << 24) | (b << 16) | (g << 8) | r : (a << 24) | (r << 16) | (g << 8) | b;
    }
    cursorHotX_ = info.cursorHotSpotX;
    cursorHotY_ = info.cursorHotSpotY;
    cursorReady_ = call(kVGPUSetCursor, cursorPixels_, (void *)(uintptr_t)cursorHotX_,
                        (void *)(uintptr_t)cursorHotY_) == kIOReturnSuccess;
    if (cursorImages_++ < 3) {
        log("cursor image %ux%u hot %u,%u -> %s", w, h, cursorHotX_, cursorHotY_,
            cursorReady_ ? "on the cursor queue" : "FAILED");
    }
    return cursorReady_ ? kIOReturnSuccess : kIOReturnError;
}

IOReturn VirtioGPUFramebuffer::setCursorState(SInt32 x, SInt32 y, bool visible) {
    if (!cursorReady_) {
        return kIOReturnNotReady;
    }
    // IOFramebuffer gives the image's top-left corner; virtio-gpu positions the hot spot.
    SInt32 hx = x + (SInt32)cursorHotX_, hy = y + (SInt32)cursorHotY_;
    call(kVGPUMoveCursor, (void *)(uintptr_t)(hx < 0 ? 0 : hx), (void *)(uintptr_t)(hy < 0 ? 0 : hy),
         visible ? (void *)1 : nullptr);
    if (cursorMoves_++ == 0) {
        log("first cursor move to %d,%d visible %d", (int)hx, (int)hy, visible);
    }
    return kIOReturnSuccess;
}

// ---- VBL (stage 5a) ----
// No hardware vblank: a 60 Hz timer calls every registered handler. IOFramebuffer registers its own (it times frames
// for WindowServer) and the accelerator's display pipe may register another, so a few are kept.

IOReturn VirtioGPUFramebuffer::registerForInterruptType(IOSelect type, IOFBInterruptProc proc, OSObject *target,
                                                        void *ref, void **interruptRef) {
    if (type != kIOFBVBLInterruptType) {
        return IOFramebuffer::registerForInterruptType(type, proc, target, ref, interruptRef);
    }
    for (unsigned i = 0; i < kMaxVblClients; i++) {
        if (!vbl_[i].proc) {
            vbl_[i].target = target;
            vbl_[i].ref = ref;
            vbl_[i].enabled = true;
            __asm__ __volatile__("" ::: "memory");
            vbl_[i].proc = proc;
            if (interruptRef) {
                *interruptRef = &vbl_[i];
            }
            log("VBL handler %u registered (timer, %u Hz)", i, vblHz_);
            return kIOReturnSuccess;
        }
    }
    log("VBL: no free handler slot");
    return kIOReturnNoResources;
}

IOReturn VirtioGPUFramebuffer::unregisterInterrupt(void *interruptRef) {
    for (unsigned i = 0; i < kMaxVblClients; i++) {
        if (interruptRef == &vbl_[i]) {
            vbl_[i].proc = nullptr;
            vbl_[i].enabled = false;
            log("VBL handler %u unregistered", i);
            return kIOReturnSuccess;
        }
    }
    return IOFramebuffer::unregisterInterrupt(interruptRef);
}

IOReturn VirtioGPUFramebuffer::setInterruptState(void *interruptRef, UInt32 state) {
    for (unsigned i = 0; i < kMaxVblClients; i++) {
        if (interruptRef == &vbl_[i]) {
            vbl_[i].enabled = state != kDisabledInterruptState;
            return kIOReturnSuccess;
        }
    }
    return IOFramebuffer::setInterruptState(interruptRef, state);
}

void VirtioGPUFramebuffer::vblTick(IOTimerEventSource *) {
    vblCount_++;
    for (unsigned i = 0; i < kMaxVblClients; i++) {
        IOFBInterruptProc proc = vbl_[i].proc;
        if (proc && vbl_[i].enabled) {
            proc(vbl_[i].target, vbl_[i].ref);
        }
    }
    if (vblCount_ % (vblHz_ * 10) == 0) { // every ~10 s
        setProperty("VirtioGPUVBLCount", vblCount_, 64);
        setProperty("VirtioGPUPipePresents", presents_, 32);
    }
    uint64_t now = mach_absolute_time();
    vblNext_ += vblInterval_;
    if (vblNext_ <= now) {
        vblNext_ = now + vblInterval_;   // fell behind: from now on, not a burst of catch-up VBLs
    }
    vblTimer_->wakeAtTime(vblNext_);   // re-armed 16.667 ms after each tick, it ran at ~59.3 Hz
}

// ---- the accelerator's display pipe (stage 5a) ----

IOReturn VirtioGPUFramebuffer::callPlatformFunction(const OSSymbol *function, bool wait, void *p1, void *p2,
                                                    void *p3, void *p4) {
    if (function && function->isEqualTo(kVGPUFBScanoutInfo)) {
        auto *info = static_cast<VGPUScanoutInfo *>(p1);
        const Mode *m = modeFor(currentMode_);
        if (!info || !m || !vram_) {
            return kIOReturnNotReady;
        }
        info->kva = vram_->getBytesNoCopy();
        info->pitch = m->width * 4;
        info->width = m->width;
        info->height = m->height;
        info->bytes = vramBytes_;
        return kIOReturnSuccess;
    }
    if (function && function->isEqualTo(kVGPUFBPresent)) {
        // The 30 Hz flush timer carries the frame to the host; count it here.
        if (presents_++ == 0) {
            log("first display-pipe frame in the scanout");
        }
        return kIOReturnSuccess;
    }
    return IOFramebuffer::callPlatformFunction(function, wait, p1, p2, p3, p4);
}
