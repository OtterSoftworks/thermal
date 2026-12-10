#include "csmc.h"
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>

// ---------------------------------------------------------------------------
// AppleSMC user client ABI. Layout must match the kernel's SMCKeyData_t (80 bytes).
// ---------------------------------------------------------------------------

enum {
    kSMCUserClientHandleYPCEvent = 2,
    kSMCCmdReadBytes   = 5,
    kSMCCmdWriteBytes  = 6,
    kSMCCmdReadIndex   = 8,
    kSMCCmdReadKeyInfo = 9,
};

typedef struct {
    char major, minor, build, reserved;
    uint16_t release;
} SMCVers;

typedef struct {
    uint16_t version, length;
    uint32_t cpuPLimit, gpuPLimit, memPLimit;
} SMCPLimit;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} SMCKeyInfoData;

typedef struct {
    uint32_t       key;
    SMCVers        vers;
    SMCPLimit      pLimitData;
    SMCKeyInfoData keyInfo;
    uint8_t        result;
    uint8_t        status;
    uint8_t        data8;
    uint32_t       data32;
    uint8_t        bytes[32];
} SMCKeyData;

_Static_assert(sizeof(SMCKeyData) == 80, "SMCKeyData must be 80 bytes");

static CSMCStatus call(io_connect_t conn, SMCKeyData *in, SMCKeyData *out) {
    size_t outSize = sizeof(SMCKeyData);
    memset(out, 0, sizeof(*out));
    kern_return_t kr = IOConnectCallStructMethod(conn, kSMCUserClientHandleYPCEvent,
                                                 in, sizeof(SMCKeyData), out, &outSize);
    CSMCStatus s = { kr, kr == KERN_SUCCESS ? out->result : 0xFF };
    return s;
}

kern_return_t csmc_open(io_connect_t *conn) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return kIOReturnNotFound;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, conn);
    IOObjectRelease(svc);
    return kr;
}

void csmc_close(io_connect_t conn) { IOServiceClose(conn); }

CSMCStatus csmc_key_info(io_connect_t conn, uint32_t key, CSMCKeyInfo *info) {
    SMCKeyData in = {0}, out;
    in.key = key;
    in.data8 = kSMCCmdReadKeyInfo;
    CSMCStatus s = call(conn, &in, &out);
    if (s.kr == KERN_SUCCESS && s.smcResult == 0) {
        info->dataSize = out.keyInfo.dataSize;
        info->dataType = out.keyInfo.dataType;
        info->attributes = out.keyInfo.dataAttributes;
    }
    return s;
}

CSMCStatus csmc_read(io_connect_t conn, uint32_t key, const CSMCKeyInfo *info, uint8_t bytes[32]) {
    SMCKeyData in = {0}, out;
    in.key = key;
    in.keyInfo.dataSize = info->dataSize;
    in.data8 = kSMCCmdReadBytes;
    CSMCStatus s = call(conn, &in, &out);
    if (s.kr == KERN_SUCCESS && s.smcResult == 0) memcpy(bytes, out.bytes, 32);
    return s;
}

CSMCStatus csmc_write(io_connect_t conn, uint32_t key, const uint8_t *bytes, uint32_t size) {
    SMCKeyData in = {0}, out;
    if (size > 32) { CSMCStatus bad = { kIOReturnBadArgument, 0xFF }; return bad; }
    in.key = key;
    in.data8 = kSMCCmdWriteBytes;
    in.keyInfo.dataSize = size;
    memcpy(in.bytes, bytes, size);
    return call(conn, &in, &out);
}

CSMCStatus csmc_key_at_index(io_connect_t conn, uint32_t index, uint32_t *key) {
    SMCKeyData in = {0}, out;
    in.data8 = kSMCCmdReadIndex;
    in.data32 = index;
    CSMCStatus s = call(conn, &in, &out);
    if (s.kr == KERN_SUCCESS && s.smcResult == 0) *key = out.key;
    return s;
}

// ---------------------------------------------------------------------------
// IOHIDEventSystem thermal sensors (private but long-stable API, used by
// powermetrics-style tools). Exported from IOKit.framework.
// ---------------------------------------------------------------------------

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;

extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
extern CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
extern IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timestamp);
extern CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef key);
extern double IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

#define kIOHIDEventTypeTemperature 15
#define IOHIDEventFieldBase(type) ((type) << 16)

int csmc_hid_temperatures(CSMCHIDTemp *out, int max) {
    IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!client) return -1;

    int page = 0xff00, usage = 5; // AppleVendor / TemperatureSensor
    CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &page);
    CFNumberRef u = CFNumberCreate(NULL, kCFNumberIntType, &usage);
    const void *keys[] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    const void *vals[] = { p, u };
    CFDictionaryRef match = CFDictionaryCreate(NULL, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOHIDEventSystemClientSetMatching(client, match);

    int n = 0;
    CFArrayRef services = IOHIDEventSystemClientCopyServices(client);
    if (services) {
        CFIndex count = CFArrayGetCount(services);
        for (CFIndex i = 0; i < count && n < max; i++) {
            IOHIDServiceClientRef sc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, i);
            IOHIDEventRef ev = IOHIDServiceClientCopyEvent(sc, kIOHIDEventTypeTemperature, 0, 0);
            if (!ev) continue;
            out[n].celsius = IOHIDEventGetFloatValue(ev, IOHIDEventFieldBase(kIOHIDEventTypeTemperature));
            CFRelease(ev);

            out[n].name[0] = 0;
            CFTypeRef name = IOHIDServiceClientCopyProperty(sc, CFSTR("Product"));
            if (name && CFGetTypeID(name) == CFStringGetTypeID()) {
                CFStringGetCString((CFStringRef)name, out[n].name, sizeof(out[n].name), kCFStringEncodingUTF8);
            }
            if (name) CFRelease(name);
            if (!out[n].name[0]) strcpy(out[n].name, "?");
            n++;
        }
        CFRelease(services);
    }
    CFRelease(match); CFRelease(p); CFRelease(u); CFRelease(client);
    return n;
}
