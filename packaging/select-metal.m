// Change the plugin for new Metal clients until reboot. Never arm a disabled accelerator or reset its guard.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <string.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2 || (strcmp(argv[1], "VirtioGPUMetal") && strcmp(argv[1], "VirtioGPUMetalSystem"))) {
            return 1;
        }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("VirtioGPUAccel"));
        if (!svc) {
            return 1;
        }
        NSString *current = CFBridgingRelease(IORegistryEntryCreateCFProperty(svc, CFSTR("MetalPluginName"), NULL, 0));
        NSString *name = [NSString stringWithUTF8String:argv[1]];
        IOReturn result = kIOReturnNotReady;
        if ([current isEqual:name]) {
            result = kIOReturnSuccess;
        } else if ([current isEqual:@"VirtioGPUMetal"] || [current isEqual:@"VirtioGPUMetalSystem"]) {
            NSDictionary *arm = @{@"MetalPluginName": name, @"MetalPluginClassName": @"VGMTLDevice"};
            result = IORegistryEntrySetCFProperties(svc, (__bridge CFDictionaryRef)@{@"VirtioGPUArm": arm});
        }
        IOObjectRelease(svc);
        return result != kIOReturnSuccess;
    }
}
