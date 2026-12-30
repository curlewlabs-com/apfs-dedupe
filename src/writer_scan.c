/*
 * Which files some process could still write, read through libproc, the
 * interface lsof is built on, and the startup probe that proves it works.
 *
 * A scan lists every process, then each one's descriptors, and records the
 * device and inode behind each vnode descriptor opened for writing. With the
 * memory maps it also walks each process's regions and records the file
 * behind each writable one: a process can close the descriptor and keep
 * writing through the mapping. Private mappings count too; telling them from
 * shared ones gains little, and the only cost is leaving a file in use out of
 * the run. A region or descriptor without an inode is anonymous memory, or a
 * file the process may not stat, which the kernel checks with that process's
 * own credentials, as the run's lstat of a duplicate does, so it is never one
 * the run swaps.
 *
 * The kernel stops a list at the end of the buffer without saying so, so a
 * list that fills its buffer is read again into one twice the size; the
 * buffers are kept from scan to scan, as lib/writer_scan.py kept them. A
 * process that has exited (ESRCH) holds nothing; one that cannot be read
 * becomes a blind spot. An empty descriptor list with no error is a live
 * process with every descriptor closed, which can still write through a
 * mapping, so its map is still walked. kernel_task, pid 0, holds no
 * descriptors and refuses anyone but root, so it is passed over. The map walk
 * ends on EINVAL, the kernel's answer past the last region, or ESRCH; a walk
 * that does not move forward, or whose next address would pass 2^64, is a
 * blind spot rather than a loop.
 *
 * The probe: the scan fails silently if a future macOS changes the structs it
 * reads, so every apply first makes a file it holds open for writing and one
 * it maps writable and closes, and requires a descriptor scan to find the
 * first and not the second and a scan with maps to find the second. What it
 * made it undoes in the reverse order, every step of it, and of several
 * failures the last is the one reported, as lib/writer_scan.py's ExitStack
 * reported it.
 */
#include "writer_scan.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach/vm_prot.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <unistd.h>

#include "memory.h"
#include "work_dir.h"

struct list_buffer {
    char *bytes;
    int size;
};

static struct list_buffer pids = {NULL, 4 * 4096};
static struct list_buffer fds = {NULL, (int)sizeof(struct proc_fdinfo) * 1024};

static void grow(struct list_buffer *b) {
    if (b->bytes != NULL) {
        if (b->size > INT_MAX / 2) {
            out_of_memory();
        }
        b->size *= 2;
    }
    free(b->bytes);
    b->bytes = alloc_array((size_t)b->size, 1);
}

static void add_file(struct writer_scan *s, uint32_t dev, uint64_t ino) {
    if (s->file_count == s->file_room) {
        s->file_room = s->file_room == 0 ? 256 : s->file_room * 2;
        s->files = grow_array(s->files, s->file_room, sizeof *s->files);
    }
    s->files[s->file_count++] = (struct file_key){.dev = dev, .ino = ino};
}

static void add_blind(struct writer_scan *s, pid_t pid, enum blind_kind kind, int error) {
    if (s->blind_count == s->blind_room) {
        s->blind_room = s->blind_room == 0 ? 64 : s->blind_room * 2;
        s->blind = grow_array(s->blind, s->blind_room, sizeof *s->blind);
    }
    struct blind_spot *spot = &s->blind[s->blind_count++];
    *spot = (struct blind_spot){.pid = pid, .kind = kind, .error = error};
    if (kind == BLIND_LIST) {
        return;
    }
    if (proc_name(pid, spot->name, sizeof spot->name) > 0) {
        spot->name_len = strnlen(spot->name, sizeof spot->name);
    } else {
        memcpy(spot->name, "unknown", 7);
        spot->name_len = 7;
    }
}

/* Records the files PID has mapped writable, and a blind spot if the walk stops short. */
static void add_writable_maps(struct writer_scan *s, pid_t pid) {
    uint64_t address = 0;
    for (;;) {
        struct proc_regionwithpathinfo region;
        errno = 0;
        if (proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, sizeof region) !=
            (int)sizeof region) {
            int error = errno;
            if (error != EINVAL && error != ESRCH) {
                add_blind(s, pid, BLIND_MAP, error);
            }
            return;
        }
        if ((region.prp_prinfo.pri_protection & VM_PROT_WRITE) != 0 &&
            region.prp_vip.vip_vi.vi_stat.vst_ino != 0) {
            add_file(s, region.prp_vip.vip_vi.vi_stat.vst_dev,
                     region.prp_vip.vip_vi.vi_stat.vst_ino);
        }
        uint64_t start = region.prp_prinfo.pri_address;
        uint64_t size = region.prp_prinfo.pri_size;
        if (start > UINT64_MAX - size || start + size <= address) {
            add_blind(s, pid, BLIND_MAP_STUCK, 0);
            return;
        }
        address = start + size;
    }
}

static int compare_keys(const void *a, const void *b) {
    const struct file_key *x = a, *y = b;
    if (x->dev != y->dev) {
        return x->dev < y->dev ? -1 : 1;
    }
    return (x->ino > y->ino) - (x->ino < y->ino);
}

void scan_writers(struct writer_scan *s, bool maps) {
    s->file_count = 0;
    s->blind_count = 0;
    if (pids.bytes == NULL) {
        grow(&pids);
        grow(&fds);
    }
    int listed;
    for (;;) {
        errno = 0;
        listed = proc_listpids(PROC_ALL_PIDS, 0, pids.bytes, pids.size);
        if (listed < pids.size) {
            break;
        }
        grow(&pids);
    }
    if (listed <= 0) {
        add_blind(s, 0, BLIND_LIST, errno);
        return;
    }
    size_t pid_count = (size_t)listed / sizeof(int);
    for (size_t i = 0; i < pid_count; i++) {
        int pid;
        memcpy(&pid, pids.bytes + i * sizeof pid, sizeof pid);
        if (pid == 0) {
            continue;
        }
        int used;
        for (;;) {
            errno = 0;
            used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds.bytes, fds.size);
            if (used < fds.size) {
                break;
            }
            grow(&fds);
        }
        int error = errno;
        if (used <= 0 && error != 0) {
            if (error != ESRCH) {
                add_blind(s, pid, BLIND_FDS, error);
            }
            continue;
        }
        size_t fd_count = used > 0 ? (size_t)used / sizeof(struct proc_fdinfo) : 0;
        for (size_t k = 0; k < fd_count; k++) {
            struct proc_fdinfo fd;
            memcpy(&fd, fds.bytes + k * sizeof fd, sizeof fd);
            struct vnode_fdinfo vnode;
            if (fd.proc_fdtype == PROX_FDTYPE_VNODE &&
                proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &vnode, sizeof vnode) ==
                    (int)sizeof vnode &&
                (vnode.pfi.fi_openflags & FWRITE) != 0) {
                add_file(s, vnode.pvi.vi_stat.vst_dev, vnode.pvi.vi_stat.vst_ino);
            }
        }
        if (maps) {
            add_writable_maps(s, pid);
        }
    }
    if (s->file_count == 0) {
        return;
    }
    qsort(s->files, s->file_count, sizeof *s->files, compare_keys);
    size_t kept = 1;
    for (size_t i = 1; i < s->file_count; i++) {
        if (compare_keys(&s->files[kept - 1], &s->files[i]) != 0) {
            s->files[kept++] = s->files[i];
        }
    }
    s->file_count = kept;
}

bool scan_reliable(const struct writer_scan *s) {
    if (geteuid() == 0) {
        return s->blind_count == 0;
    }
    for (size_t i = 0; i < s->blind_count; i++) {
        if (s->blind[i].pid == 0) {
            return false;
        }
    }
    return true;
}

bool scan_holds(const struct writer_scan *s, struct file_key key) {
    return s->file_count != 0 &&
           bsearch(&key, s->files, s->file_count, sizeof key, compare_keys) != NULL;
}

static void blind_reason_text(char *buf, size_t size, const struct blind_spot *spot) {
    switch (spot->kind) {
    case BLIND_LIST:
        snprintf(buf, size, "could not list processes: %s", strerror(spot->error));
        break;
    case BLIND_FDS:
        snprintf(buf, size, "%s", strerror(spot->error));
        break;
    case BLIND_MAP:
        snprintf(buf, size, "cannot read its memory map: %s", strerror(spot->error));
        break;
    case BLIND_MAP_STUCK:
        snprintf(buf, size, "its memory map did not advance");
        break;
    }
}

void print_blind_reason(FILE *out, const struct blind_spot *spot) {
    char reason[128];
    blind_reason_text(reason, sizeof reason, spot);
    fputs(reason, out);
}

int compare_blind_spots(const void *a, const void *b) {
    const struct blind_spot *x = a, *y = b;
    if (x->pid != y->pid) {
        return x->pid < y->pid ? -1 : 1;
    }
    size_t shorter = x->name_len < y->name_len ? x->name_len : y->name_len;
    int by_name = memcmp(x->name, y->name, shorter);
    if (by_name != 0) {
        return by_name;
    }
    if (x->name_len != y->name_len) {
        return x->name_len < y->name_len ? -1 : 1;
    }
    char rx[128], ry[128];
    blind_reason_text(rx, sizeof rx, x);
    blind_reason_text(ry, sizeof ry, y);
    return strcmp(rx, ry);
}

static struct file_key key_of(const struct stat *st) {
    return (struct file_key){.dev = (uint32_t)st->st_dev, .ino = st->st_ino};
}

bool writer_scan_works(int work_fd, bool *works, struct failure *f) {
    /* Static, since a failure can name either after this returns. */
    static char opened[WORK_NAME_SIZE], mapped[WORK_NAME_SIZE];
    new_work_name(opened);
    new_work_name(mapped);
    *works = false;
    const int flags = O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC;

    int open_fd = openat(work_fd, opened, flags, 0600);
    if (open_fd < 0) {
        *f = failure_named(errno, opened, strlen(opened));
        return false;
    }
    bool failed = false;
    bool mapped_made = false;
    void *address = MAP_FAILED;
    size_t length = 0;
    struct stat st_mapped, st_opened;

    int map_fd = openat(work_fd, mapped, flags, 0600);
    if (map_fd < 0) {
        *f = failure_named(errno, mapped, strlen(mapped));
        failed = true;
        goto cleanup;
    }
    mapped_made = true;
    ssize_t written = write(map_fd, "x", 1);
    if (written >= 0) {
        length = (size_t)written;
    }
    if (written < 0 || fstat(map_fd, &st_mapped) != 0) {
        *f = failure_of(errno);
        failed = true;
    } else {
        address = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_SHARED, map_fd, 0);
        if (address == MAP_FAILED) {
            *f = (struct failure){.error = errno, .context = "cannot map the writer probe"};
            failed = true;
        }
    }
    if (close(map_fd) != 0) {
        *f = failure_of(errno);
        failed = true;
    }
    if (failed) {
        goto cleanup;
    }
    if (fstat(open_fd, &st_opened) != 0) {
        *f = failure_of(errno);
        failed = true;
        goto cleanup;
    }
    struct writer_scan scan = {0};
    scan_writers(&scan, false);
    *works = scan_holds(&scan, key_of(&st_opened)) && !scan_holds(&scan, key_of(&st_mapped));
    if (*works) {
        scan_writers(&scan, true);
        *works = scan_holds(&scan, key_of(&st_mapped));
    }
    free(scan.files);
    free(scan.blind);

cleanup:
    if (address != MAP_FAILED && munmap(address, length) != 0) {
        *f = (struct failure){.error = errno, .context = "cannot unmap the writer probe"};
        failed = true;
    }
    if (mapped_made && unlinkat(work_fd, mapped, 0) != 0) {
        *f = failure_named(errno, mapped, strlen(mapped));
        failed = true;
    }
    if (close(open_fd) != 0) {
        *f = failure_of(errno);
        failed = true;
    }
    if (unlinkat(work_fd, opened, 0) != 0) {
        *f = failure_named(errno, opened, strlen(opened));
        failed = true;
    }
    if (failed) {
        *works = false;
    }
    return !failed;
}
