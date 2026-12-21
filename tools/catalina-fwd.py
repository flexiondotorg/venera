"""Adapt the pinned forwarding macros to the x86_64 vtables in macOS 10.15.7 (19H15)."""
import re
import sys

contexts = {"VGGLContext", "VG2DContext", "VGCLContext", "VGVideoContext"}
# Each of these methods follows a slot absent on Catalina. Check its original byte offset.
shift = {("VGMemoryMap", "getLength"): 376, ("VGGLContext", "processSwap"): 2944}
for cls in ("VGSysMemory", "VGVidMemory"):
    shift[cls, "setTag"] = 376
    shift[cls, "getTag"] = 384
for cls in contexts:
    shift[cls, "postTokenSanityCheck"] = 2608
    shift[cls, "getDataBufferPrivate"] = 2696
    shift[cls, "validateDataBuffer"] = 2704
    shift[cls, "invalidate"] = 2744
    shift[cls, "getFrameDelimiter"] = 2752

declarations = contexts.copy()
definitions = contexts.copy()
for line in sys.stdin:
    if line.startswith("#define NM_TAHOE_FWD_VG"):
        owner = line.split()[1].removeprefix("NM_TAHOE_FWD_")
    if "bool isOpportunisticWorkload() const override;" in line:
        declarations.remove(owner)
        continue
    match = re.search(r"(\w+)::(\w+)\(.*jmpq \*(\d+)\(", line)
    if match:
        cls, method, offset = match.groups()
        if method == "isOpportunisticWorkload":
            definitions.remove(cls)
            continue
        if (cls, method) in shift:
            if shift.pop((cls, method)) != int(offset):
                sys.exit(f"Unexpected offset for {cls}::{method}: {offset}")
            line = line[:match.start(3)] + str(int(offset) - 8) + line[match.end(3):]
    sys.stdout.write(line.replace("68 forwarded slots", "64 forwarded slots"))

if declarations or definitions or shift:
    sys.exit("Missing expected forwarding entries for Catalina")
