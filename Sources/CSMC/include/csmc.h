#pragma once
#include <stdint.h>
#include <IOKit/IOKitLib.h>

/// Key metadata as reported by the SMC.
typedef struct {
    uint32_t dataSize;
    uint32_t dataType;   // FourCC, e.g. 'flt ', 'ui8 '
    uint8_t  attributes;
} CSMCKeyInfo;

/// Result of a single SMC call: the IOKit return code plus the SMC's own result byte.
typedef struct {
    kern_return_t kr;    // KERN_SUCCESS / kIOReturn*
    uint8_t smcResult;   // 0 = OK, 0x84 = key not found, ...
} CSMCStatus;

kern_return_t csmc_open(io_connect_t *conn);
void csmc_close(io_connect_t conn);

CSMCStatus csmc_key_info(io_connect_t conn, uint32_t key, CSMCKeyInfo *info);
/// Reads up to 32 bytes into `bytes`; `info` must come from csmc_key_info.
CSMCStatus csmc_read(io_connect_t conn, uint32_t key, const CSMCKeyInfo *info, uint8_t bytes[32]);
/// Writes `size` bytes (must equal the key's dataSize). Requires root.
CSMCStatus csmc_write(io_connect_t conn, uint32_t key, const uint8_t *bytes, uint32_t size);
CSMCStatus csmc_key_at_index(io_connect_t conn, uint32_t index, uint32_t *key);

/// Reads `n` keys of type 'flt ' (4-byte little-endian float) in one go, without any
/// allocation. `values[i]` is NAN when a read fails.
void csmc_read_flt_batch(io_connect_t conn, const uint32_t *keys, int n, double *values);

/// One thermal sensor from the IOHIDEventSystem (Apple Silicon die/PMU sensors).
typedef struct {
    char name[64];
    double celsius;
} CSMCHIDTemp;

/// Fills up to `max` entries; returns the count, or -1 if the HID client could not be created.
/// The HID client, its service list and the service names are created once and cached
/// (creating them costs ~85 ms); only the temperature events are read per call.
/// Not thread-safe.
int csmc_hid_temperatures(CSMCHIDTemp *out, int max);

/// Drops the cached HID client (e.g. after wake, if sensors changed).
void csmc_hid_reset(void);

// MARK: - Processes (workload detection)

/// One process: identity, parent and accumulated CPU time.
typedef struct {
    int32_t pid;
    int32_t ppid;
    uint64_t start_usec;   ///< start time (opaque, Mach absolute time), to tell reused pids apart
    uint64_t cpu_ns;       ///< user + system CPU time so far, nanoseconds
    char name[33];         ///< process name (2 × MAXCOMLEN + 1)
} CSMCProc;

/// Fills up to `max` entries with every process the caller may inspect (root: all) and returns
/// the count. One proc_pid_rusage call per process (it does not walk threads, unlike
/// PROC_PIDTASKINFO); parent and name are cached per pid and start time, so the BSD info call
/// is made only for processes not seen before. Not thread-safe.
int csmc_processes(CSMCProc *out, int max);

/// Whole-machine CPU ticks (busy, total) since boot, from one host_statistics call. The busy
/// share between two calls × core count gives total CPU in "% of one core".
void csmc_cpu_ticks(uint64_t *busy, uint64_t *total);
