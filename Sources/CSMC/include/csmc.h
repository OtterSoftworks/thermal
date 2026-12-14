// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once
#include <stdbool.h>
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

/// CPU load for `fanctl bench`: `threads` workers run a fixed floating-point kernel and count
/// completed rounds (C11 atomics). Throughput (rounds/s) falls when the chip throttles.
void csmc_stress_start(int threads);
/// Rounds completed so far by all workers.
uint64_t csmc_stress_rounds(void);
void csmc_stress_stop(void);

/// Crash guard: on SIGSEGV, SIGBUS, SIGILL, SIGTRAP (Swift traps), SIGABRT or SIGFPE, writes
/// zeros to each key in order (`sizes[i]` bytes; e.g. every fan's mode key, then Ftst) so macOS
/// gets the fans back, then re-raises the signal with the default action (crash report, exit).
/// Uses an alternate signal stack, so a stack overflow is covered too. Up to 16 keys; calling
/// again replaces the list.
void csmc_crash_guard_install(io_connect_t conn, const uint32_t *keys, const uint32_t *sizes, int n);

/// Watchdog: a thread that, when `csmc_watchdog_beat` hasn't been called for `timeout_seconds`
/// (uptime, so sleep doesn't count) while not paused, zeroes the crash guard's keys (fans back
/// to macOS) and aborts, so launchd restarts the daemon. Covers hangs, which signals don't.
void csmc_watchdog_start(double timeout_seconds);
void csmc_watchdog_beat(void);
/// Pause while the daemon is suspended for sleep; unpausing counts as a beat.
void csmc_watchdog_pause(bool paused);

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
    uint64_t child_ns;     ///< CPU time of its exited (reaped) children, nanoseconds
    char name[33];         ///< process name (2 × MAXCOMLEN + 1)
    char args[96];         ///< interpreters only (node, java, python, shells…): basenames of the
                           ///< non-flag arguments, space-separated, e.g. "tsc -p" → "tsc"; else ""
} CSMCProc;

/// Fills up to `max` entries with every process the caller may inspect (root: all) and returns
/// the count. One proc_pid_rusage call per process (it does not walk threads, unlike
/// PROC_PIDTASKINFO); parent and name are cached per pid and start time, so the BSD info call
/// is made only for processes not seen before. Not thread-safe.
int csmc_processes(CSMCProc *out, int max);

/// Whole-machine CPU ticks (busy, total) since boot, from one host_statistics call. The busy
/// share between two calls × core count gives total CPU in "% of one core".
void csmc_cpu_ticks(uint64_t *busy, uint64_t *total);
