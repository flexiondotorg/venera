#pragma once
#include <IOKit/IOKitLib.h>

#if __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__ < 120000
#define kIOMainPortDefault kIOMasterPortDefault
#endif
