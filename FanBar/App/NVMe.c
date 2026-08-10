#include "NVMe.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>

bool fb_read_drive_health(FBDriveHealth *out) {
    if (!out) return false;

    // Match on the SMART-capable PROPERTY rather than on a class name. The
    // internal drive here is an IOEmbeddedNVMeBlockDevice, not the
    // IONVMeController that Intel Macs expose, and hard-coding either would make
    // this work on exactly one family of machines.
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!props) return false;
    CFDictionarySetValue(props, CFSTR(kIOPropertyNVMeSMARTCapableKey), kCFBooleanTrue);

    CFMutableDictionaryRef match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!match) { CFRelease(props); return false; }
    CFDictionarySetValue(match, CFSTR(kIOPropertyMatchKey), props);
    CFRelease(props);

    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS) return false;

    bool ok = false;
    io_service_t svc;
    while (!ok && (svc = IOIteratorNext(it))) {
        IOCFPlugInInterface **plugin = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(svc, kIONVMeSMARTUserClientTypeID,
                                              kIOCFPlugInInterfaceID, &plugin, &score)
            == KERN_SUCCESS && plugin) {
            IONVMeSMARTInterface **smart = NULL;
            if ((*plugin)->QueryInterface(plugin,
                    CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (LPVOID *)&smart)
                == S_OK && smart) {
                NVMeSMARTData d;
                memset(&d, 0, sizeof d);
                if ((*smart)->SMARTReadData(smart, &d) == kIOReturnSuccess) {
                    // Fill a local and copy only on success: writing straight
                    // through `out` leaves the caller's struct clobbered when
                    // this returns false.
                    FBDriveHealth h;
                    h.temperatureC     = (double)d.TEMPERATURE - 273.15;   // kelvin
                    h.percentageUsed   = d.PERCENTAGE_USED;
                    h.availableSpare   = d.AVAILABLE_SPARE;
                    h.dataUnitsWritten = d.DATA_UNITS_WRITTEN[0];          // low 64 of 128
                    h.powerOnHours     = d.POWER_ON_HOURS[0];
                    h.unsafeShutdowns  = d.UNSAFE_SHUTDOWNS[0];
                    h.mediaErrors      = d.MEDIA_ERRORS[0];
                    h.criticalWarning  = d.CRITICAL_WARNING;

                    ok = h.temperatureC > 0 && h.temperatureC < 120;
                    if (ok) *out = h;
                }
                (*smart)->Release(smart);
            }
            IODestroyPlugInInterface(plugin);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
    return ok;
}
