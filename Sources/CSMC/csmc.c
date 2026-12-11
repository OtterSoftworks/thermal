#include "csmc.h"
#include <string.h>
#include <stdlib.h>
#include <math.h>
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

void csmc_read_flt_batch(io_connect_t conn, const uint32_t *keys, int n, double *values) {
    SMCKeyData in, out;
    for (int i = 0; i < n; i++) {
        memset(&in, 0, sizeof(in));
        in.key = keys[i];
        in.keyInfo.dataSize = 4;
        in.data8 = kSMCCmdReadBytes;
        CSMCStatus s = call(conn, &in, &out);
        if (s.kr == KERN_SUCCESS && s.smcResult == 0) {
            float f;
            memcpy(&f, out.bytes, 4); // Apple Silicon is little-endian, as is 'flt '
            values[i] = f;
        } else {
            values[i] = __builtin_nan("");
        }
    }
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

static IOHIDEventSystemClientRef g_client = NULL;
static CFArrayRef g_services = NULL;
static CSMCHIDTemp *g_names = NULL; // cached names; celsius unused
static CFIndex g_count = 0;

void csmc_hid_reset(void) {
    if (g_services) CFRelease(g_services);
    if (g_client) CFRelease(g_client);
    free(g_names);
    g_services = NULL; g_client = NULL; g_names = NULL; g_count = 0;
}

static int hid_open(void) {
    if (g_client) return 0;
    g_client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!g_client) return -1;

    int page = 0xff00, usage = 5; // AppleVendor / TemperatureSensor
    CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &page);
    CFNumberRef u = CFNumberCreate(NULL, kCFNumberIntType, &usage);
    const void *keys[] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    const void *vals[] = { p, u };
    CFDictionaryRef match = CFDictionaryCreate(NULL, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOHIDEventSystemClientSetMatching(g_client, match);
    CFRelease(match); CFRelease(p); CFRelease(u);

    g_services = IOHIDEventSystemClientCopyServices(g_client);
    g_count = g_services ? CFArrayGetCount(g_services) : 0;
    g_names = calloc(g_count > 0 ? g_count : 1, sizeof(CSMCHIDTemp));
    for (CFIndex i = 0; i < g_count; i++) {
        IOHIDServiceClientRef sc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(g_services, i);
        CFTypeRef name = IOHIDServiceClientCopyProperty(sc, CFSTR("Product"));
        if (name && CFGetTypeID(name) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)name, g_names[i].name, sizeof(g_names[i].name), kCFStringEncodingUTF8);
        }
        if (name) CFRelease(name);
        if (!g_names[i].name[0]) strcpy(g_names[i].name, "?");
    }
    return 0;
}

int csmc_hid_temperatures(CSMCHIDTemp *out, int max) {
    if (hid_open() != 0) return -1;
    int n = 0;
    for (CFIndex i = 0; i < g_count && n < max; i++) {
        IOHIDServiceClientRef sc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(g_services, i);
        IOHIDEventRef ev = IOHIDServiceClientCopyEvent(sc, kIOHIDEventTypeTemperature, 0, 0);
        if (!ev) continue;
        out[n] = g_names[i];
        out[n].celsius = IOHIDEventGetFloatValue(ev, IOHIDEventFieldBase(kIOHIDEventTypeTemperature));
        CFRelease(ev);
        n++;
    }
    return n;
}

// MARK: - Processes

#include <libproc.h>
#include <sys/proc_info.h>
#include <mach/mach_time.h>

// Cache of parent and name by pid, validated by the process start time.
#define CSMC_PID_CACHE 4096
typedef struct { int32_t pid; uint64_t start; int32_t ppid; char name[33]; } CSMCProcInfo;
static CSMCProcInfo g_proc_cache[CSMC_PID_CACHE];

int csmc_processes(CSMCProc *out, int max) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    static pid_t pids[8192];
    int n = proc_listallpids(pids, sizeof(pids));
    if (n <= 0) return 0;
    int count = 0;
    for (int i = 0; i < n && count < max; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        struct rusage_info_v2 ru;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&ru) != 0) continue;
        uint64_t start = ru.ri_proc_start_abstime;
        CSMCProcInfo *c = &g_proc_cache[(uint32_t)pid % CSMC_PID_CACHE];
        if (c->pid != pid || c->start != start) {
            struct proc_bsdinfo bsd;
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) continue;
            c->pid = pid;
            c->start = start;
            c->ppid = (int32_t)bsd.pbi_ppid;
            strlcpy(c->name, bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm, sizeof(c->name));
        }
        CSMCProc *p = &out[count++];
        p->pid = pid;
        p->ppid = c->ppid;
        p->start_usec = start;
        // ri_user_time / ri_system_time are Mach absolute time units on Apple Silicon.
        p->cpu_ns = (ru.ri_user_time + ru.ri_system_time) * tb.numer / tb.denom;
        memcpy(p->name, c->name, sizeof(p->name));
    }
    return count;
}

#include <mach/mach_host.h>

void csmc_cpu_ticks(uint64_t *busy, uint64_t *total) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    *busy = 0; *total = 0;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS) return;
    uint64_t u = info.cpu_ticks[CPU_STATE_USER], s = info.cpu_ticks[CPU_STATE_SYSTEM];
    uint64_t ni = info.cpu_ticks[CPU_STATE_NICE], id = info.cpu_ticks[CPU_STATE_IDLE];
    *busy = u + s + ni;
    *total = u + s + ni + id;
}
