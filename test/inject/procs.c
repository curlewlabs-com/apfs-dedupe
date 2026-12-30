/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, gives a test
 * the process table views the writer scan must handle and no test can make
 * for real: a failed process list, a process it cannot read, a list longer
 * than its buffer, and what root sees.
 *
 * Replaced: proc_listpids, proc_pidinfo, geteuid.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   hook, hook-on   the hook, as inject.h describes it, on proc_listpids;
 *                   NAME is "-".
 *   euid            a number geteuid returns instead.
 *   list-errno      an errno: proc_listpids fails with it, returning 0.
 *   blind-pid       a pid: listing its descriptors fails with EPERM.
 *   maps-errno      an errno: reading any process's memory map fails with it.
 *   as-root         present: an EPERM the kernel gives for a process becomes
 *                   ESRCH, so another user's processes look as they would to
 *                   root, none unreadable. blind-pid and maps-errno still
 *                   apply.
 *   full-below      a number of bytes: proc_listpids, or a descriptor list,
 *                   given a smaller buffer fills it to the end with zeros, a
 *                   list of nothing the scan acts on, as if the list ran past
 *                   it; a scan that did not read it again into a larger
 *                   buffer would miss every process and every file.
 */
#include <errno.h>
#include <libproc.h>
#include <stdbool.h>
#include <string.h>
#include <sys/proc_info.h>
#include <unistd.h>

#include "inject.h"

static unsigned long listpids_calls;
static bool hook_running;

static bool fills(void *buffer, int size) {
    long long below;
    if (!state_number("full-below", &below) || size >= below) {
        return false;
    }
    memset(buffer, 0, (size_t)size);
    return true;
}

static int listpids_as_set(uint32_t type, uint32_t typeinfo, void *buffer, int size) {
    if (hook_running) {
        return proc_listpids(type, typeinfo, buffer, size);
    }
    unsigned long n = ++listpids_calls;
    run_hook("before", "proc_listpids", n, "-", &hook_running);
    long long error;
    int used;
    if (state_number("list-errno", &error)) {
        errno = (int)error;
        used = 0;
    } else {
        used = fills(buffer, size) ? size : proc_listpids(type, typeinfo, buffer, size);
    }
    int saved = errno;
    run_hook("after", "proc_listpids", n, "-", &hook_running);
    errno = saved;
    return used;
}

static int pidinfo_as_set(int pid, int flavor, uint64_t arg, void *buffer, int size) {
    long long value;
    if (flavor == PROC_PIDLISTFDS && state_number("blind-pid", &value) && value == pid) {
        errno = EPERM;
        return 0;
    }
    if (flavor == PROC_PIDREGIONPATHINFO && state_number("maps-errno", &value)) {
        errno = (int)value;
        return 0;
    }
    if (flavor == PROC_PIDLISTFDS && fills(buffer, size)) {
        return size;
    }
    int used = proc_pidinfo(pid, flavor, arg, buffer, size);
    if (used <= 0 && errno == EPERM && state_present("as-root")) {
        errno = ESRCH;
    }
    return used;
}

static uid_t geteuid_as_set(void) {
    long long euid;
    if (state_number("euid", &euid)) {
        return (uid_t)euid;
    }
    return geteuid();
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(uint32_t, uint32_t, void *, int);
    int (*replacee)(uint32_t, uint32_t, void *, int);
} interpose_listpids = {listpids_as_set, proc_listpids};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(int, int, uint64_t, void *, int);
    int (*replacee)(int, int, uint64_t, void *, int);
} interpose_pidinfo = {pidinfo_as_set, proc_pidinfo};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    uid_t (*replacement)(void);
    uid_t (*replacee)(void);
} interpose_geteuid = {geteuid_as_set, geteuid};
