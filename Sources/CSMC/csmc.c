// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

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
#include <sys/sysctl.h>

// Cache of parent, name and (for interpreters) argument summary by pid, validated by the
// process start time. Rechecked every 16th sighting, since exec keeps pid and start time.
#define CSMC_PID_CACHE 4096
typedef struct { int32_t pid; uint64_t start; int32_t ppid; uint32_t seen; char name[33]; char args[96]; } CSMCProcInfo;
static CSMCProcInfo g_proc_cache[CSMC_PID_CACHE];

static int csmc_is_interpreter(const char *n) {
    static const char *list[] = {"node", "java", "python", "python3", "ruby", "perl", "bash", "sh", "zsh", "dash", "bun", "deno", NULL};
    for (int i = 0; list[i]; i++) if (strcmp(n, list[i]) == 0) return 1;
    return strncmp(n, "python3.", 8) == 0;
}

/// Basenames of argv[1...] that are not flags, joined by spaces (KERN_PROCARGS2).
static void csmc_args_summary(pid_t pid, char *out, size_t outSize) {
    out[0] = 0;
    static char buf[16384];
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = sizeof(buf);
    if (sysctl(mib, 3, buf, &size, NULL, 0) != 0 || size < sizeof(int)) return;
    int argc;
    memcpy(&argc, buf, sizeof(int));
    // Every scan below is bounded by `end`: the kernel's buffer may be truncated, leaving the
    // last string without a terminating zero (other processes' arguments are untrusted input).
    const char *p = buf + sizeof(int), *end = buf + size;
    const char *z = memchr(p, 0, (size_t)(end - p));   // executable path
    if (!z) return;
    p = z;
    while (p < end && !*p) p++;                         // padding
    size_t used = 0;
    for (int i = 0; i < argc && p < end; i++) {
        const char *arg = p;
        const char *argEnd = memchr(arg, 0, (size_t)(end - arg));
        if (!argEnd) break;                             // unterminated: stop
        p = argEnd + 1;
        if (i == 0 || argEnd == arg || arg[0] == '-') continue; // argv[0], empty, flags
        const char *base = arg;
        for (const char *q = argEnd; q > arg; q--) if (q[-1] == '/') { base = q; break; }
        size_t len = (size_t)(argEnd - base);
        if (len > 64) len = 64;
        if (len == 0 || used + len + 2 > outSize) break;
        if (used) out[used++] = ' ';
        memcpy(out + used, base, len);
        used += len;
        out[used] = 0;
    }
}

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
        if (c->pid != pid || c->start != start || (++c->seen & 15) == 0) {
            struct proc_bsdinfo bsd;
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) continue;
            int fresh = c->pid != pid || c->start != start;
            char name[33];
            strlcpy(name, bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm, sizeof(name));
            if (fresh || strcmp(name, c->name) != 0) {
                c->pid = pid;
                c->start = start;
                memcpy(c->name, name, sizeof(name));
                if (csmc_is_interpreter(name)) csmc_args_summary(pid, c->args, sizeof(c->args));
                else c->args[0] = 0;
            }
            c->ppid = (int32_t)bsd.pbi_ppid;
        }
        CSMCProc *p = &out[count++];
        p->pid = pid;
        p->ppid = c->ppid;
        p->start_usec = start;
        // ri_user_time / ri_system_time are Mach absolute time units on Apple Silicon.
        p->cpu_ns = (ru.ri_user_time + ru.ri_system_time) * tb.numer / tb.denom;
        p->child_ns = (ru.ri_child_user_time + ru.ri_child_system_time) * tb.numer / tb.denom;
        memcpy(p->name, c->name, sizeof(p->name));
        memcpy(p->args, c->args, sizeof(p->args));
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

// MARK: - Crash guard

#include <signal.h>

static io_connect_t g_guard_conn;
static uint32_t g_guard_keys[16], g_guard_sizes[16];
static volatile sig_atomic_t g_guard_count;

static void csmc_guard_zero(void) {
    // Only an IOKit call per key: no allocation, no locks, no Swift runtime.
    static const uint8_t zeros[32] = {0};
    for (int i = 0; i < g_guard_count; i++) {
        uint32_t size = g_guard_sizes[i] > 32 ? 32 : g_guard_sizes[i];
        csmc_write(g_guard_conn, g_guard_keys[i], zeros, size);
    }
}

static void csmc_crash_handler(int sig) {
    csmc_guard_zero();
    signal(sig, SIG_DFL);
    raise(sig);
}

void csmc_crash_guard_install(io_connect_t conn, const uint32_t *keys, const uint32_t *sizes, int n) {
    if (n > 16) n = 16;
    g_guard_count = 0;
    g_guard_conn = conn;
    for (int i = 0; i < n; i++) { g_guard_keys[i] = keys[i]; g_guard_sizes[i] = sizes[i]; }
    g_guard_count = n;

    static int installed = 0;
    if (installed) return;
    installed = 1;
    static uint8_t altstack[64 * 1024];
    stack_t ss = { .ss_sp = altstack, .ss_size = sizeof(altstack), .ss_flags = 0 };
    sigaltstack(&ss, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = csmc_crash_handler;
    sa.sa_flags = SA_ONSTACK | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE};
    for (int i = 0; i < 6; i++) sigaction(sigs[i], &sa, NULL);
}

// MARK: - Watchdog

#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

static atomic_uint_fast64_t g_wd_beat;
static atomic_bool g_wd_paused;
static uint64_t g_wd_timeout_ns;

// Uptime clock: stops while the Mac sleeps, so a wake is not mistaken for a hang.
static uint64_t csmc_uptime_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void *csmc_watchdog_loop(void *arg) {
    (void)arg;
    for (;;) {
        sleep(1);
        if (atomic_load(&g_wd_paused)) continue;
        if (csmc_uptime_ns() - atomic_load(&g_wd_beat) <= g_wd_timeout_ns) continue;
        csmc_guard_zero();
        static const char msg[] = "thermald watchdog: control loop stalled; fans handed back to macOS, aborting\n";
        write(2, msg, sizeof(msg) - 1);
        abort();
    }
    return NULL;
}

void csmc_watchdog_start(double timeout_seconds) {
    static int started = 0;
    if (started) return;
    started = 1;
    g_wd_timeout_ns = (uint64_t)(timeout_seconds * 1e9);
    atomic_store(&g_wd_beat, csmc_uptime_ns());
    pthread_t t;
    if (pthread_create(&t, NULL, csmc_watchdog_loop, NULL) == 0) pthread_detach(t);
}

void csmc_watchdog_beat(void) { atomic_store(&g_wd_beat, csmc_uptime_ns()); }

void csmc_watchdog_pause(bool paused) {
    if (!paused) atomic_store(&g_wd_beat, csmc_uptime_ns());
    atomic_store(&g_wd_paused, paused);
}

// MARK: - Stress load (fanctl bench)

static atomic_bool g_stress_run;
static atomic_uint_fast64_t g_stress_rounds;
static pthread_t g_stress_threads[256];
static int g_stress_count;

static void *csmc_stress_worker(void *arg) {
    (void)arg;
    double x = 1.0001, y = 0.9999;
    while (atomic_load_explicit(&g_stress_run, memory_order_relaxed)) {
        for (int i = 0; i < 200000; i++) { x = x * y + 0.000001; y = y * 0.9999999 + x * 0.0000001; }
        atomic_fetch_add_explicit(&g_stress_rounds, 1, memory_order_relaxed);
    }
    // Keep the result alive so the loop isn't optimised away.
    volatile double sink = x + y;
    (void)sink;
    return NULL;
}

void csmc_stress_start(int threads) {
    if (g_stress_count) return;
    if (threads > 256) threads = 256;
    atomic_store(&g_stress_rounds, 0);
    atomic_store(&g_stress_run, true);
    for (int i = 0; i < threads; i++) {
        if (pthread_create(&g_stress_threads[i], NULL, csmc_stress_worker, NULL) == 0) g_stress_count++;
    }
}

uint64_t csmc_stress_rounds(void) { return atomic_load(&g_stress_rounds); }

void csmc_stress_stop(void) {
    atomic_store(&g_stress_run, false);
    for (int i = 0; i < g_stress_count; i++) pthread_join(g_stress_threads[i], NULL);
    g_stress_count = 0;
}
