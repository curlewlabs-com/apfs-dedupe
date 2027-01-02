# Architecture

## Split of responsibilities

Finding duplicates well - pre-filtering by size, parallel hashing, correct
grouping at scale - is solved. [`fclones`](https://github.com/pkolaczk/fclones)
does it fast and is widely used, so `apfs-dedupe` shells out to it for detection
and consumes its JSON report. The value this project adds is entirely in the
**apply** step, where the mature tools have macOS-specific gaps.

## The engine and how it is built

`apfs-dedupe.sh` and `install-daily.sh` are shell. Each step they hand to the
engine is its own process: a subcommand of the compiled engine,
`lib/apfs-dedupe-engine`.

The engine's source is in `src/`, in C17 with Apple's clang and nothing but
the system libraries; `src/main.c` dispatches the subcommands.
`require-apfs SCOPE` (`src/require_apfs.c`) refuses a first scope that is not
on APFS, for the wrapper and, at install time, the installer.
`with-cache-lock` and `clear-cache` (`src/cache_lock.c`) hold and clear
`fclones`' hash cache, for the wrapper and the uninstall, and `prefilter`
(`src/prefilter.c`, with `src/bulk.c`, `src/exclude.c`, `src/scopes.c` and
`src/walk.c`) chooses what `fclones` is given to hash, both as described under
[Re-runs](#re-runs-hashing-only-what-changed). `apply` (`src/apply.c`) is the
apply. It reads the report (`src/report.c`), inspects each file
(`src/inspect.c`) and decides which duplicates to leave as they are
(`src/dedupe.c`); without `--apply` it prints the plan, and with it it makes
the checks an apply starts with, the work directory (`src/work_dir.c`) and the
writer probe (`src/writer_scan.c`) among them, then the swaps
(`src/swap.c`, `src/swaps.c`) as [Concurrent writers](#concurrent-writers)
describes; the wrapper runs it. The engine reads no file beside
itself, and nothing it reads from its environment decides what it trusts, so a
build behaves the same wherever it is installed and whoever starts it; the
header of `src/main.c` names what it does read, and why. A path in one of its
messages is written by `src/quote.c`, which says how, escaped where it holds a
backslash, a control character, a byte that is not UTF-8 or a character that
reorders or breaks a line, so a name any account can
create cannot add a line to a log or reach a terminal raw. Every subcommand
keeps the signal dispositions it was started with but one: an apply ignores
`SIGPIPE`, so a reader that closes its standard output or standard error (an
apply piped into `head`) makes the write fail instead of ending the run with
swaps unsettled; the run settles every swap, then reports the failed write with
status 1, or 71 if it had stopped replacing files. A failed write to standard
error, where the warnings naming the files a swap kept go, is reported on
standard output, with the work directory to look in.

`make` builds it into `lib/` with every warning clang has but those the
`Makefile` lists with a reason each, since the engine reads input any account
can shape and a silent narrowing of a length is how a bounds check goes wrong.
A plain `make` shows warnings without stopping, so a newer compiler with a new
warning cannot stop an install; CI builds with `make WERROR=-Werror`, and the
suite's builds always make every warning an error. The `-O2` build adds the
hardening the `Makefile` names against a memory fault that a name, a file's
metadata or the report could steer. `make analyze` runs clang's static
analyzer over the engine's sources and fails on any report; CI runs it on the
newest runner.

`make` and `make test-build` compile everything every time they run, which
leaves no object files or header dependencies to track. It also means a
build is never older than its source, which the scripts rely on. Before they
run the engine (`lib/engine.sh`), in a checkout with `src/` beside them, they
build it with the checkout's `make` when it is missing or any of its build's
inputs, the `Makefile` and the `.c` and `.h` files under `src/`, is newer
than it (a `.DS_Store` or an editor's backup file there does not count): after
a clone, or a `git pull` that changed the source, the engine is not a build of
the source beside it. Without Apple's Command Line Tools they ask macOS to
install them and stop. `find -newer` compares to the nanosecond, and the
`make` macOS ships compares whole seconds, so a `make` that skipped an
up-to-date target could leave the scripts building an engine it calls current.
The linker removes its output and writes a new file, so `make` links under the
engine's own name in a directory of its own in `lib/` and renames it over the
engine, and a run starting the engine while another builds it starts the old
one or the new one, whole. A copy without
`src/` has nothing to build or compare with, and says in one line when its
engine is missing.

`make test-build` builds a second engine under `build/` with the address and
undefined-behaviour sanitizers, set to stop at the first report. It also
builds the programs in `test/helpers/` from the engine's own sources, with the
same sanitizers, for code a test needs to see more of than a subcommand
shows: `groups` reads `fclones`' report and the prefilter's shared file through
`src/report.c`, which says how it reads and merges them, and writes the groups
it read in the shared-groups form, so `test/test_report.sh` can check every
group the reader returns, where the apply's plan shows only the files it
would clone. `writers` runs one writer scan through `src/writer_scan.c` and
writes every file and blind spot it found and whether the scan can be relied
on, where the apply shows only what it decides from them, and `writer` is a
second process that holds a file open for writing or only for reading, or maps
one writable, for a scan to find or pass over, and can write through either
as it leaves. `fileops` runs one of the file operations a swap is made of
(`src/file_ops.c`) on files a test names, for `test/test_file_ops.sh`, and
`snapshot` writes everything about a tree an apply could change, so
`test/test_apply_trees.sh` can require the tree the engine leaves, and
`lock` holds a flock on a file or directory for as long as a test needs
another process to. The helpers run on that build in each of the suite's
runs. The engine itself carries no subcommand that only a test uses.
`test/test.sh` makes both, copies the scripts and `lib/` into a scratch tree
with the sanitizer engine in place of the one in `lib/`, and runs everything
from there. A sanitizer build is never installed: it is slower, and its runtime
takes options from the environment. `sh test/test.sh release` runs the same
suite on the `-O2` engine from `lib/` instead, the build users run, where a
miscompile that rests on undefined behaviour would show and the sanitizer build
could hide it. `sh test/test.sh tsan` builds the engine with the thread sanitizer,
which cannot share a build with the address sanitizer, and runs only the trees and
prefilter tests, which hold the cases written for the pool. Every other case that
does not load `files.c` runs the engine on its threads too, in each build, but was
written for something else, and would add the slower build's run time. CI runs all
three.

### How the tests make a system call fail

The engine has no test mode: no hidden option, no environment switch, no hook
compiled in. A test that needs a system call to fail, or to act at an exact
moment, loads a library from `test/inject/` into the engine with
`DYLD_INSERT_LIBRARIES`. The library's `__interpose` section tells dyld to send
the engine's calls to one libSystem function to the library's own, which can
fail, count calls, or change the filesystem before calling the real one. The
engine under test is the same build as the rest of the suite runs.

dyld honours the variable for the engine because `make` signs it ad hoc without
the hardened runtime, as the linker does by default. With System Integrity
Protection on, it does not reach the engine through `/bin/sh` or
`/usr/bin/env`: SIP removes `DYLD_` variables when it starts a protected system
binary, and so from everything that binary starts. A test therefore runs the
engine directly. A test that has to go through a script can set the variable on
the far side of the protected binary, as `/usr/bin/env DYLD_INSERT_LIBRARIES=...`
named as the command does. With SIP off the variable passes through, so no test
may depend on its being removed: a library is loaded only by the command a test
means it for, and a test must pass whether or not the variable would have
reached anything else. The libraries keep to that themselves: each removes the
variable as it starts (`test/inject/inject.h`), so nothing the engine starts or
becomes loads one.

A library reaches only calls the engine makes into a system library, not
functions inside the engine, so a test names its moment by the call underneath
it. `test/inject/statfs_eio.c` makes the `statfs` that `require-apfs` relies on
fail, for the case no volume in the test can produce on demand.

The other libraries are told what to do by files. Each reads its files in
the directory the variable `INJECT_STATE` names, at every call it replaces, so
a test, or a hook while the engine runs, can change them; a file that is
absent leaves the call as it is, and without the variable a library changes
nothing. `test/inject/inject.h` holds what they share: reading a state file,
and the hook, which runs the test's shell script just before and just after
each call to a function the test names, with the call's number and its path,
so a test can change the filesystem at an exact moment between two calls.
Each library replaces the calls of one area, is named for it, and lists in its
header comment the files it reads: `clock.c` moves the clock, `files.c` gives the hook for the file-system
calls a swap makes, a failure of any of them, and the file states no test can
make for real, such as a dataless file or a malformed attribute record, and
refuses the engine the threads its counts and hook do not allow for (see
[Inspecting files](#inspecting-files)), `listing.c` a directory listing's entry
without its type, `threads.c` a main thread that waits until the pool's threads
have taken work, so a case fails if they take none, and `procs.c` the
process table views no test can make, such as a failed process list or what
root sees. A state file is named for what it does, and one is added only
for a case no existing file can express: there is no general language for
describing faults, so a reader of a test finds what it injects in the files
the test writes and the headers of the libraries it loads.

## The apply, and why it differs from `fclones dedupe`

For each duplicate `dup` that should become a clone of the group's first file
`canonical`, the engine works on descriptors for `dup`'s parent directory
(`src/dedupe.c`), the work directory and the canonical, each opened once with no
symlink followed - see
[Symlink-safe, fd-anchored apply](#4-symlink-safe-fd-anchored-apply) for why
no step resolves a path again:

```
dirfd = open(dirname(dup), O_NOFOLLOW_ANY | O_DIRECTORY)  # no symlink in any component
cfd = open(canonical, O_NOFOLLOW_ANY | O_NONBLOCK)        # checked: regular, not locked
fclonefileat(cfd -> work:tmp)                             # tmp = shared extents
compare(tmp, dup)                                         # current bytes still match
fcopyfile(open(dirfd:dup) -> open(work:tmp), COPYFILE_METADATA)   # dup's own metadata
acl_set_fd_np(work:tmp, acl_get_fd_np(dirfd:dup))         # and its whole ACL
fsetattrlist(work:tmp, ATTR_CMN_CRTIME)                   # and its creation time
renameatx_np(work:tmp <-> dirfd:dup, RENAME_SWAP)         # atomic exchange
scan for writers                                          # once per batch
compare(work:tmp, dirfd:dup)                              # if the original passes checks and the path matches the clone
unlinkat(work:tmp)                                        # if the original passes settlement checks
```

`work` is a private directory under the scan scope (`src/work_dir.c`).
`src/swap.c` owns the order above, `src/file_ops.c` the fd-relative file
operations, and `src/writer_scan.c` process inspection and the startup probe.
See
[Concurrent writers](#concurrent-writers) for why the checks follow the swap.

Three properties fall out of this ordering that `fclones dedupe` does not have on
macOS:

### 1. Windowless and crash-safe

`fclones` routes its reflink through a generic `safe_remove` wrapper that renames
the original aside _first_, then clones the canonical into the original's name,
then deletes the saved-aside copy. Between the rename and the clone the path has
no file - observable by a concurrent reader, and left that way across a crash in
that interval (the data is stranded under a temp name).

Cloning into a temp and atomically exchanging it with the duplicate keeps the
live path present during the swap. A crash during a pending swap can leave the
displaced file in the work directory. Once settlement removes it, the swap no
longer has that recovery copy. `RENAME_SWAP` keeps the displaced file available
for settlement checks and possible rollback.

### 2. Copying the duplicate's metadata, including ACLs

`clonefile(2)` gives the clone the **source's** metadata, but we want the
duplicate's own (owner, mode, times, and - the part the other tools drop - its
ACL). macOS `fcopyfile(3)` with `COPYFILE_METADATA` (`= COPYFILE_ACL | COPYFILE_STAT
| COPYFILE_XATTR`, no `COPYFILE_DATA`) copies metadata between the open file
descriptors before the swap, without copying the data fork. Of the ACL it
copies only the entries not marked inherited, and keeps the destination's
inherited ones, as for a copy that belongs to its new directory. The clone is
made in the work directory, which has no ACL, so an entry the duplicate
inherited from its own directory would be lost. The engine then sets the
duplicate's ACL on the clone whole with `acl_set_fd_np(3)`, inherited entries
and their marks included, and a duplicate with no ACL leaves its clone with
none. See [Safety](../README.md#safety) for edits that can arrive after the
copy.

`COPYFILE_STAT` carries the access and modification times but not the creation
time, which the clone has from the canonical. The engine reads the duplicate's
with `fgetattrlist(2)` and sets it on the clone with `fsetattrlist(2)`, after
the copy: a modification time set earlier than a file's creation time moves
the creation time back to it. If the duplicate's ACL denies changing attributes
to the user running the apply, the ACL is on the clone by then and that call
fails, as the copy's own setting of the times silently has, so the duplicate
is skipped instead of taking the canonical's times, and counted as protected,
since no grant of disk access would change that. Root is not bound by the
entry.

`fcopyfile` reports success even when it could not set the clone's owner,
group or mode: a run without root cannot give a file another account's
ownership, or a group the user is not in. So after the copy the engine reads
the owner, the group, the permission bits and the ACL of both files back, and
a clone that differs in any of them is not swapped in; the duplicate is
skipped and counted as protected. A run as root, which can set the owner and
group, replaces such a duplicate. Flags and extended attributes are not read
back. `fcopyfile` gives the clone the duplicate's flags but for a few it leaves
out by design, and the flags that protect a file are checked before the clone
(see [Fail-safe](#3-fail-safe)). It replaces the clone's extended attributes
with the duplicate's, all but `com.apple.quarantine`: that record it rewrites,
or leaves as the canonical's when the duplicate has none, so the engine then
sets the duplicate's on the clone as its bytes are, or removes the clone's. By
then the clone has the duplicate's mode, and macOS refuses an attribute's set
or removal on a file without owner-write, so a clone without it has it for
that step and its mode back after it. An attribute the system keeps to itself is
not the engine's to carry: the clone has whatever the system gave it, and
`fcopyfile` reports success all the same, as for `com.apple.provenance` in a
run without root, which can be neither removed nor set.

No clone is made from a compressed canonical: its duplicate, compressed or
not, is left as it is, and counted. A compressed file has no extent map, so a
compressed clone made on an earlier run is not recognised as one (see
[Skipping files already cloned on an earlier run](#skipping-files-already-cloned-on-an-earlier-run)) and would be made again
on every run, its space reported again; and since the copy gives the clone the
duplicate's flags, a clone for a plain duplicate would have its compressed
flag cleared, and a compressed file holds its bytes apart from its data
stream, so it would read as empty. A compressed duplicate of a plain canonical
is cloned, and its clone is plain. The plan checks the inspection's flags, and
the swap checks again on the clone it made.

### 3. Fail-safe

A file the run cannot read, or a duplicate in a directory it cannot write, makes
the open, the clone or `renameatx_np` error; a read-only file of the user's own
is not in the way. The engine catches per file,
counts the skip by reason for the summary (`--verbose` adds a line per file),
tries to remove any temp it made (a removal that fails is named in a warning
whatever the verbosity, since it leaves a file behind), and moves on. It never clears a flag or overrides an ACL to force a
dedup.

A protected file is caught before any of that, because the temp would inherit its
protection and could not be removed: a duplicate that is immutable, append-only or
undeletable (`uchg`, `uappnd`, `schg`, `sappnd`, `sunlnk`), or whose ACL has an
entry denying delete (whoever it names, since resolving group membership is not
worth the risk), is skipped before a clone is made, and so is a duplicate whose
canonical carries one of those flags, since `clonefile` gives the clone the
source's flags. The check runs on the inspection; again just before the clone, on
the duplicate as opened and on the canonical's open descriptor, where a canonical
that is no longer a regular file (a directory would be cloned whole, past the
cleanup's reach) skips the duplicate as changed; and once more on the
duplicate's open descriptor just before its metadata is copied. A protection
set on the canonical between its check and the clone, or one set on the
duplicate after that last look, can still reach the temp and refuse its
removal; the run then names the temp in a
warning. The summary counts
protected files and `--verbose` names each with its reason.

### 4. Symlink-safe, fd-anchored apply

The apply runs as root over user-writable directories, so the duplicate's
parent directory is controlled by a potential attacker. `clonefile(2)` follows
symlinks in the _destination path_, including intermediate components: cloning
to `tmp/clone` where `tmp` is a symlink creates the file under the symlink's
target. A temp chosen by path is therefore not enough - even an unguessable
name in a freshly created `mkdtemp` directory, because a local user who owns the
parent can replace that directory with a symlink in the window between its
creation and the clone, redirecting a root clone (with bytes they also control,
since the "canonical" can be their file) into an arbitrary same-volume path such
as a LaunchDaemon plist. `/Users` and `/Library` share the data volume
`clonefile` is restricted to, so the same-volume limit is no barrier. `mkdtemp`
plus `CLONE_NOFOLLOW` stops a _pre-planted_ symlink and a _final-component_
symlink, but not this intermediate-component race.

The engine closes it by anchoring every privileged step on the descriptors of
the duplicate's parent directory, the work directory and the canonical, each
opened once with no symlink followed. The parent fd is acquired with
`O_NOFOLLOW_ANY` (macOS 11+), which fails if _any_ path component is a
symlink - not just `O_NOFOLLOW`, which guards only the final one and would let
an attacker who owns an ancestor swap an intermediate component to redirect the
open. (Firmlinks such as `/Users` are not symlinks, so they still resolve.) The
content re-verify and metadata copy (`openat` + `fcopyfile`), the atomic swap
(`renameatx_np`), and cleanup (`unlinkat`) all resolve names against that fd
or the work directory's - real directory inodes - so swapping a path component
after the fd is open
cannot redirect any of them either. The source side is closed the same way: the
canonical is opened once by its absolute path with `O_NOFOLLOW_ANY`, its type
and flags are checked on that descriptor, and the clone is made from it with
`fclonefileat(2)`, so the clone is of the file that was checked, whatever has
been put at its name since. Without that, a local user who owns an ancestor of
the canonical could race in an intermediate symlink to redirect the read onto
an arbitrary same-volume file and have its bytes cloned into a file they own.
The temp name is unguessable as a final layer of defense.

The fd-relative calls take a bare directory-relative component, while the
canonical is opened by a path that resolves on its own. In `src/file_ops.c` a
component is a `const char *` passed beside the descriptor it is relative to,
and a path is a `struct path` (`src/path.h`), so the compiler objects to
passing one where the other belongs.

The tool requires macOS 15+, the oldest release it is built and tested on;
releases 11 to 14 have every call the apply makes. The `Makefile` builds for
15 (`MACOSX_DEPLOYMENT_TARGET`), so a call to something newer than 15 is a
compile-time warning. The engine makes no check of its own: `apfs-dedupe.sh`
before a run and `install-daily.sh` before an install refuse an older release
in one line, and `--uninstall` makes no check, so a copy can be removed on any
release.

## Why we re-verify content before clobbering

Linux `FIDEDUPERANGE` is the gold standard because the kernel re-compares the byte
ranges under lock before sharing them, so a dedup can never merge mismatched data.
macOS has no such ioctl; `clonefile` shares whatever the canonical holds at clone
time. If a file changed between fclones' scan and our apply (a TOCTOU), blindly
cloning would destroy the changed bytes. So in `--apply` mode we clone canonical
into a temp first - a frozen copy-on-write snapshot - then re-compare _that
snapshot_ against `dup`'s current bytes immediately before the atomic swap
every time. Cloning first means a write to canonical after the snapshot cannot
change what we install; comparing right before the swap closes the scan-to-apply
window, which is seconds to minutes on a large run. That compare cannot be the
last word, because a write can land after it, which is the next section's subject.

## Concurrent writers

The apply runs over live trees, so another process may write to a duplicate at
any moment. The swap and the checks that follow reduce that risk.

**What a compare alone leaves open.** A compare followed by a plain rename has two
holes. A write or a replacement landing between the two is overwritten with old bytes,
which matters most for a `git` checkout replacing a tracked file. And a process holding
the file open across the rename keeps writing to an unlinked inode, for as long as it
keeps the file open. Either loss is silent.

**Why nothing simpler closes it.** Advisory locks (`flock`, `O_EXLOCK`) bind only
writers that take them, and `git` does not. `chflags uchg` blocks our own swap too, and
a descriptor opened before the flag was set writes straight through it. `exchangedata`
is unsupported on APFS. `F_SETLEASE` would be the right tool, because the kernel makes a
conflicting writer wait, but it requires the private
`com.apple.private.vfs.file-leases` entitlement and returns `EPERM` otherwise, root
included. A process scan before the swap is racy for the same reason a compare is.

**Swap, then check.** After the swap the original is in the private work
directory. A hard link created after the final link-count check can still give a
writer a name for the original, even after the writer scan has run.
Private means owned by the running user, mode 0700, and no ACL entries: an entry,
set on the directory or inherited from the one above when it was made, can let
another user into a 0700 directory, so a work directory with any is refused and
the run stops, leaving the ACL for the operator to deal with. The directory is
made and opened through its parent's descriptor, opened refusing a symlink
anywhere in its path, so a work directory under a symlinked directory is refused
before anything is made at the link's target. These checks rely
on the volume honouring ownership: on a volume set to "Ignore ownership on this
volume", the default for an external volume, macOS treats every local user as
the owner of every file, so they cannot keep another local user out of the work
directory, whoever runs the apply. That matters on a Mac with accounts the
operator would not trust with those files; the engine does not refuse such a
volume. The engine also holds an exclusive `flock` on the
work directory for the whole apply, so a second `--apply` over the same first
scope whose engine finds it held when it comes to apply (after its own listing
and hashing) stops before it looks inside, with a note and exit status 0. That keeps
out engines that take the lock, on the directory as it stands: an engine from
before the lock does not take it, and a directory replaced during a run is
another one to lock, so what a run finds there at startup is still reported as
possibly belonging to a run in progress.
Each pending swap settles against one scan after the swap:

| Original checks                              | Live path                      | Action                                      |
| -------------------------------------------- | ------------------------------ | ------------------------------------------- |
| No change or writer found, bytes match       | Matches the saved clone state  | Delete the original: success                |
| Changed, held, unverifiable, or bytes differ | Matches the saved clone state  | Swap back, then check the clone for cleanup |
| No change or writer found                    | Modified, replaced, or missing | Delete the original without a byte compare  |
| Written, held, or unverifiable               | Modified, replaced, or missing | Keep the original for recovery and warn     |

If the writer and file checks pass and the path still appears to hold the
unchanged clone, the engine compares data forks because a write through a
mapping reaches `mtime` late. A byte mismatch can come from either inode, and
settlement attempts to swap back in either case. Before it does, it reads the
path again, and if a file has been saved over it since, it leaves that file at
the path and keeps the original with a warning; a save in the instant between
that read and the swap, which goes by name, is still moved into the work
directory and kept there with a warning. When rolling back, the engine
keeps the clone in the work directory and warns if the batch's scan found a
process holding it open for writing: the recorded state shows only writes
already made, and that descriptor can write after the rollback. It keeps the
clone too whenever the scan could not be relied on (below): a scan that could
not list processes read none of them, and the process a root scan could not
read may be the one holding the clone. It keeps the clone as well after the
bytes differed, whatever its recorded state says: the compare cannot tell which
file was written, and a write to the clone through a mapping reaches its
`mtime` as late as one to the original. Otherwise, if the clone's recorded
inode, mtime and size still match, the engine removes its name. That can
discard changes already made to the clone, and it makes later writes
unreachable for a writer that scan did not find: a descriptor opened after the
scan, one held by a process a run without root could not read, or a writable
mapping whose descriptor is closed. A kept file's warning says why it was
kept: a writer seen on it, a scan that could not be relied on, or a change. See
[Safety](../README.md#safety) for the metadata and hard-link races these checks
can miss.

**Batching.** A scan reads the descriptors of every process on the machine, and a
first run over a large tree can swap millions of files, so swaps settle in batches
rather than one scan each, bounded in count (each holds a directory fd, and
launchd's default limit is low) and in time. The time bound is what keeps the
unverified window short. The run checks both bounds before each duplicate and before
it takes each file's inspection, so a batch settles once its time is up whether or
not another swap follows, but only between steps: the one in progress can add its
length. That is a duplicate's own steps, its clone and byte compares above all,
which for a large file can take longer than the bound, or one file's inspection. The
look before a swap adds nothing, since the batch is settled before it. All of that
bounds when settlement starts; the settlement itself then compares each swap's bytes
in turn, so in a batch of large files the last swap also waits for the compares
before it. The time bound also sets the cost: a run that is steadily swapping
settles several times a second.

**Writable mappings.** A process can map a file, close the descriptor, and keep
writing, which a descriptor scan cannot see. Walking every process's memory map takes
seconds, so it runs at the start and every few minutes, as the look before a swap,
and a duplicate found mapped writable is skipped. The batch waiting to settle is
settled first, so the look has nothing pending: every swap settles against a
descriptor scan made after it, and the look only decides what may be swapped. A
file mapped writable after one look, with its descriptor closed, goes unseen until
the next (see What remains). Private mappings count too: separating them gains
little and the only cost is leaving an in-use file for another night.

**Reported blind spots.** The structs `libproc` returns are read as the SDK the
engine was built with lays them out, and a layout change in a future macOS could
make the scan report nothing. Apply refuses to run if its startup writer-scan probe
fails. The mapping probe closes its file descriptor so descriptor detection cannot
mask a broken map walk. Without root other users' processes cannot be read at all,
and refusing would make per-user runs useless, so a run without root proceeds past
any process it could not read, whoever owns it, and the summary states how many.
Otherwise a scan cannot be relied on: one that could not list the processes read
none of them, the run's own user's included, so its empty answer is no evidence that
nothing is open, whoever runs it; and as root every process should be readable, so
one that is not may hold any file. The map walk of a process counts as unread unless
it ends where the kernel says the map ends or the process has gone.

The first scan that cannot be relied on, whether the look before a swap or the
scan made for a batch, ends swapping for the run. A look has nothing pending; the
swaps pending at a batch's scan are settled against it as unverified, which puts
each original back, or keeps it where the path has changed, and keeps each clone,
each with a warning. Whatever made the scan unusable is likely to last, so a later
swap could only be put back, and each swap and undo is a window in which a write to
the file can be lost. The run logs the stop on stderr when it happens, goes on to count the
duplicates it does not try, and leaves them for a later run. It does not scan
again to see whether the fault has gone: that would be a retry policy for a
fault that should not happen at all. The summary repeats the warning with the
reason, or the processes up to its reporting limit, and points to the per-file
warnings rather than saying what was or was not lost.

A run that stopped swapping still prints its summary, then exits with status
71 (`EX_OSERR` in `sysexits.h`) where a run that did not stop, and failed in
nothing else, exits 0, so a caller that reads only the status can tell the two
apart. `apfs-dedupe.sh`
passes it on as it does any engine failure, without the snapshot advice. The
scheduled job has no restart rule, so launchd records the status and the next
attempt is the next scheduled run. A run without root that listed the processes
and failed only to read some of them is not this case and exits 0.

**What remains.** Each of these can still lose a write:

- A holder the scan cannot see: a descriptor in flight between processes during the
  scan, or a kernel-side holder such as a mounted disk image.
- A file mapped writable after the last full scan with its descriptor already closed,
  if a write through the mapping lands after the byte compare or the live
  path stops matching the saved clone and settlement skips the comparison.
- Any process a non-root run could not inspect.

A reader of the path can also see the pre-write version until a swap is settled
and undone, which is as long as its batch waits and its settlement takes.
`--exclude` is the only complete protection, because it keeps a run away from
cloning a tree entirely. It does not cover `fclones`' hash cache, which a run writes
and clears past 4 GiB even inside a scope or an excluded tree; `--no-cache` does.

## Inspecting files

Most of a repeat run is reading: an `lstat` and an extent map for every file, to find
the few that are not already clones. A pool of threads (`src/pool.c`) does that
reading, at most a fixed number of files ahead of the main thread. The main thread
takes each file's inspection in report order, takes all of a group's inspections
before it plans or applies any of the group's duplicates, and does everything else.
Nothing it reads is kept beyond the group.

**Threads for reading, one thread for everything else.** The reading waits on the
kernel for file metadata, and on a tree whose metadata does not stay in memory each
read waits on the disk, so a few threads keep a few reads in flight. Every decision,
write and line printed stays on the main thread, which takes the inspections in
report order, so on a tree nothing else changes meanwhile the plan, skips and
summary are one thread's, but for a file named in two groups (see below);
progress lines go by elapsed time. The pool has four threads, fixed so that a run
does the same on every Mac. When no thread has taken the file the main thread needs
next, the main thread inspects it itself, so a pool whose threads could not be
started makes the one-thread run, call for call; the suite's library that counts
calls refuses the engine its threads for that reason. The prefilter's listing runs on
a pool in the same way (see [Re-runs](#re-runs-hashing-only-what-changed)).

**An inspection only ever decides to leave a file alone.** It can be minutes old when
the apply reaches its file: the whole group is inspected first, and the pool runs
up to a fixed count of files ahead of the apply, however long the swaps between
take.
That is harmless for the skip decisions: a file wrongly skipped is picked up on the
next run. It is not harmless for anything else, so what a swap rests on is read again
at the swap, and a file that fails is left for the next run:

- the duplicate: a fresh `lstat`, on which its checks run again, and which must still
  be the inode inspected, since the extent map of any other file at the path (one
  saved over it, or the clone an earlier swap in the run made) was never compared
  with the canonical's; `refuses` goes by that inode, and is the only check that sees
  a writer whose fd is closed; and the swap goes ahead only if the duplicate it opens
  is still that inode, and still not protected. A report that names one file in two
  groups can still have it counted both as reclaimed and as saved by an earlier
  clone, or swapped again when the second group names another canonical or the
  extent maps cannot be compared, each swap still checked byte for byte;
- the canonical: an `lstat` before it is opened, so that one its cloud provider has
  evicted since is not downloaded by the clone, then the regular-file, dataless and
  protection checks on the descriptor the clone is made from. An eviction between
  that descriptor's `fstat` and the clone call is the one the clone would still
  download.

Most duplicates never reach that line, so the second look costs little.

## Skipping files already cloned on an earlier run

A re-run finds the same duplicate groups as the first, but the duplicates are now
clones - so cloning them again would only churn inodes and reclaim nothing. The
engine detects this and leaves them alone, in `--apply` and dry-run alike.

The check walks each file's **full extent map** - `fcntl(F_LOG2PHYS_EXT)` from byte 0
to EOF - and trusts a match **only when the canonical and the duplicate have identical
maps on the same device**. Then every data extent sits at the same physical device
offset, which is _proof_ the two reference the same blocks (a clone), never a
coincidence, because a physical block belongs to exactly one allocation; and any holes
line up. The compared identity carries the device id, since an offset is meaningful only
within its device: the wrapper's `--one-fs` already keeps a group on one volume, but the
engine runs on arbitrary `fclones` JSON, so it reconfirms rather than assumes.

A _partial_ match is never enough, and the full-map walk is what rejects it: a clone
whose later range was CoW-broken by an identical-bytes rewrite still shares its first
extent and stays byte-identical (so `fclones` still groups it), yet its rewritten extent
now sits at a different device offset - so its map differs from the canonical's and it is
cloned normally, re-sharing the diverged range. The error is one-directional and safe:
the check only ever _fails to prove_ sharing (a missed reclaim - the file is cloned,
never corrupted); it never asserts sharing that isn't there. A fragmented or sparse
clone, by contrast, has the _same_ map as its source and is correctly recognized, so a
re-run reclaims nothing on it instead of re-cloning it and re-counting its size - which
is why re-running over an already-deduped tree is cheap whatever the file sizes.

"Unknown" - map nothing, clone normally - covers an empty file and any extent the kernel
will not map: a transparently compressed (decmpfs) file whose bytes live in an xattr
rather than the data fork (`ENOTSUP`; but a duplicate of a compressed canonical is
not cloned at all, see [Copying the duplicate's metadata](#2-copying-the-duplicates-metadata-including-acls)),
a SIP-protected file, `ERANGE`, etc. That
fail-safe is why the check is safe to run in a dry-run: it is `fcntl`-only - it never
`read()`s, so it will not fault a dataless iCloud file down from the cloud - opens
read-only, and falls back to "clone normally" on any error.

The space the recognized clones represent is reported on its own line -
`already saved by earlier clones: <allocated> allocated (<logical> logical) across <n> files`

- so a run shows both what it reclaimed this time and what earlier runs already
  saved, recomputed from the filesystem each scan rather than tracked in any state
  file.

## Re-runs: hashing only what changed

The extent-map check above keeps a re-run from re-cloning anything, but it runs
after `fclones`, and `fclones` reads every byte of every candidate to hash it. On a
tree an earlier run deduped, almost all of that reading is of files the apply then
leaves alone. Two things cut it.

**fclones' hash cache (`--cache`, on by default; `--no-cache` turns it off).**
`fclones` stores each hash it computes under its cache directory
(`~/Library/Caches/fclones`; `/var/root/Library/Caches/fclones` for the root
daemon), keyed by device and inode and validated by size and modification time,
and does not read a file again while those match. The apply swaps in a new inode,
so a file it cloned is hashed once more on the next run and then comes from the
cache. A stale entry (a file changed without its mtime moving) can only put a
file in the wrong group; the apply compares the bytes before it changes anything,
so the cost is a skipped file, and a dry-run could list it. `fclones` never
prunes the cache, so it grows with every file it has seen, and each file the
apply clones leaves a dead entry behind. Under the lock described next, before
`fclones` starts, the engine's `with-cache-lock` adds up the allocated size of
`fclones`' own cache files (`conf`, `db` and `snap.` plus 16 hex digits, the layout of the
pinned 0.35.0, which a test checks) and, past 4 GiB, removes them and the run
says so. The order is what keeps the cache usable: with 0.35.0 it still opens
with the snapshots gone, then `db`, then `conf`, while a snapshot left without
its `db` makes `fclones` exit 1, so the first file that cannot be removed stops
the rest, and so does anything `fclones` would take for a snapshot or its
database that clearing would not remove (a `snap.` name that is not a plain
file in sled's own form, a `db` that is not a plain file), since leaving it
behind without its `db` would break the cache. Each file is unlinked by the
name the directory listing gave, inside the locked directory and only if it is
a plain file, never following a link or recursing, and nothing else there is
touched, so nothing the tool cannot name is ever removed: no directory, not the
empty `blobs`, not an `.apfsdedupe-work` directory an interrupted apply left
there. A run of `fclones --cache` by hand does not take this lock but holds a
`flock` on `db` while the cache is open. Clearing takes that lock before it
looks at anything, leaves the cache as it is when it is held or when a `db` it
does not hold appears, and keeps it on the removed `db` for the rest of the
run, so an `fclones` that opened the old file just before cannot lock it while
the run lasts and write a snapshot for a database that is gone. One opened just
before the removal and stopped between its open and its lock for longer than
the run would still get the lock afterwards; that window is narrowed, not
closed. It is accepted rather than closed with more machinery: it needs the
user's own second process stalled between two adjacent system calls for a
whole run, and its worst outcome is a cache the next run cannot open, which
`fclones` reports and the user clears by hand, following the README's steps
under `--no-cache`, which apply the same checks and order as the clear. No user file is involved, and the cache is rebuilt from nothing by
design. The same cache serves that person, whose next run is cold too:
lost hashing time, never a file. `install-daily.sh --uninstall` removes the
same files under the same lock (the engine's `clear-cache`) and leaves the
emptied directory: the user's `~/Library/Caches/fclones` or root's
`/var/root/Library/Caches/fclones`. The installer uses the engine beside it
for cleanup even when it removes the daemon's own copy. The wrapper and the
installer refuse a first scope at or inside a cache (`lib/cache_scope.sh`): by
path, any account's `Library/Caches/fclones`, case ignored; by device and inode
of the scope and every directory above it, the cache of `$HOME`, of the running
account and of root, wherever links lead. A cache reached some other way, or one
this account cannot see (under a home it cannot enter), is not recognised; a
cache is throwaway by nature, which is why the first scope is kept out of it.
`fclones` also locks the cache's database when it opens it, so of two runs at
once the second would fail outright. The wrapper starts the cached `fclones`
through the engine's `with-cache-lock`, which takes an exclusive `flock` on the
cache directory and then becomes `fclones` by `exec`, so the lock is on a descriptor
`fclones` itself holds and lasts exactly as long as the database is open. A run
that finds it held when it reaches its hashing step, after the prefilter's
listing, stops there with a note on stderr, no plan or summary and exit status
0, having changed nothing: two runs over one scope would share its work
directory, where the second could take the first one's displaced originals for
leftovers. The lock is held only while `fclones` hashes. An `--apply` over the
same first scope whose engine finds another run holding the work directory when
it comes to apply is stopped by that directory's own lock, described under
[Concurrent writers](#concurrent-writers). A dry-run never takes that lock.
A run that cannot take the cache lock at all hashes without the cache. Locking
the directory rather than a file beside it adds nothing to the tree for a scan
to find. The lock follows the
directory it opened, so deleting or replacing the cache directory while a run
uses it would let the next run lock a new directory while the old database is
still open. That is why clearing unlinks files inside the directory it holds
and never removes or replaces the directory, and why the hand clearing above
leaves it too.

**The prefilter (`src/prefilter.c`; `--no-prefilter` turns it off).** Before
`fclones` runs, the wrapper runs the engine's `prefilter`. It lists the scope with
`getattrlistbulk(2)` (`src/bulk.c`), which returns a directory's metadata in a few
calls without reading any file, and reads each file's clone id
(`ATTR_CMNEXT_CLONEID`) and clone count (`ATTR_CMNEXT_CLONE_REFCNT`). The clone id
names the data stream a file's extents belong to. `clonefile(2)` gives the clone its
source's stream, and any change to either file moves the changed one to a new
stream: `test/test_prefilter.sh` checks a block rewritten with the same bytes or
other bytes, an append, a truncate and regrow, an extend with a hole, a write
through a mapping, and a punched hole, on both the clone and the source. So regular
files of the same size with the same clone id on one device read the same extents,
and their bytes are equal without being read; `getattrlist(2)` documents the id for
exactly this ("files that are pure clones of each other"). The prefilter gives
`fclones` one file of each such set and holds the rest back; the apply's reader
(`src/report.c`) adds them to the group that file lands in, or makes them a group of
their own. They then go through `dedupe_group` like any other duplicate: mapped, and
in `--apply` byte-compared before any change. So a wrong grouping could only make
the dry-run plan wrong or cost a skip, never change a file.

`ATTR_CMNEXT_PRIVATESIZE` is not used: it counts bytes a snapshot still holds as
shared, so a file can report no private bytes while no other file shares a block
with it. Nor is the volume capability `VOL_CAP_FMT_CLONE_MAPPING`, which the data
volumes this was built on do not set although they report both attributes as above.

A file is always hashed unless the clone id proves its bytes: one with no clone of
its size in the scope, a hard link (`fclones` treats links as one file), a
compressed file (decmpfs keeps the bytes outside the data stream), a dataless one,
one below `--min` under the larger of its two readings, and one whose path might
match an `--exclude`. A dirty page of a file mapped writable is not in either file's
stream until it is written back, the same blind spot the extent map has. See
[Concurrent writers](#concurrent-writers) for when apply checks writable mappings.

`fclones` still applies every filter (`--exclude`, `--min`, `--one-fs`) to what it
is given on `--stdin`; the prefilter only decides what to give it. The two places
it reads `--exclude` itself are deliberately one-sided, so a difference from
`fclones`' glob rules can only cost time. It prunes a directory only for the shape
`**/a/b/**` with literal or `*`/`?` segments, read narrowly, so it never skips a
directory `fclones` would walk. It withholds a file only if no pattern's literal
text appears in its path in order, a test that is wider than any reading of the
glob and its anchoring. That holds for the syntax it reads: literal text, `*`,
`?`, `**`, a character set, an escape, and one level of braces. `fclones` also
accepts extended groups (`@(a|b)` and its `?`, `*`, `+` and `!` forms) and nested
braces, and an `--exclude` using either turns the prefilter off for the run rather
than risk withholding a file the pattern excludes. Both readings are checked
against `fclones` itself in the tests.
On `--stdin` input `fclones` also drops a file whose path plus `/` an exclude ending
in `**` matches, so a file named, say, `target` under `--exclude '**/target/**'`
is left out of the scan; that only skips a file.

`fclones` is given directories wherever it can be: a directory whose subtree holds
no withheld file goes as the directory, which `fclones` walks itself, and only
the directories on the way to a withheld file are split into their files and
subdirectories. Each path `fclones` reads on `--stdin` costs it two `stat` calls
on one thread, so a list of every file costs more than the hashing it saves
(about a minute for a million paths). When nothing is withheld the prefilter
writes no list at all and the scan is the plain `fclones` walk.

What the prefilter cannot list or describe it hands to `fclones` as a directory,
which `fclones` walks itself: a directory it cannot open (so `fclones` meets the
denial, and the permission note counts it), one holding a name a line of `--stdin`
cannot carry (a newline or carriage return, or a name that is not UTF-8), one whose
listing holds a record that does not fit the layout asked for, one holding an entry
the listing reports an error for or no type, and a dataless one. Such an entry,
offered by its own path, would be a root of `fclones`' walk, which `fclones` treats
unlike the same entry met inside one: it follows a symlink it is handed on `--stdin`
and scans what is behind it. If the prefilter cannot run at all (status 3: an
unreadable `--min` or scope, an `--exclude` in syntax it does not read, a scope
whose own path a line of `--stdin` cannot carry, or scopes that overlap) or fails,
the scan is the plain `fclones` walk.

Scopes overlap when they are one directory, or one inside another, under any
spelling: the same text nested, a different case on a case-insensitive volume, or
a firmlink such as `/System/Volumes/Data/Users` for `/Users`, or a symlink above
one. Every spelling reaches the same directory, so the prefilter compares
identities: a scope overlaps another when its device and inode are those of the
other or of a directory above the other, found through `..`. It leaves
overlapping scopes to the plain walk, which gives `fclones` each as its own root.
On a case-sensitive volume, two directories whose names differ only in case are
two directories, and do not overlap.
The walk cannot take them: an inner scope reached only through the outer walk is
never reached when a directory between them can be entered but not listed;
walking both spellings records each file twice, so a file forms a clone set with
itself; and collapsing them to one spelling would let an `--exclude` that tells
the spellings apart select other files than `fclones` does from the scopes as
given.

The listing runs on the pool's threads, at most a fixed number of directories
ahead of the walk, which takes the listings in the order it queued the
directories: it records the candidates in that order, which decides the order of
the sets, so its output is one thread's. What it saves is the reading of every
withheld file. Until the walk ends the prefilter keeps a record of every directory it
lists, with the names of the files and subdirectories in it, and the path of
every clone candidate, so its memory grows with the number of entries under the
scopes. The apply keeps the withheld sets in memory until it has merged them
into the report, so its share grows with the number of files that already share
storage.

## Reclaim accounting

`fclones` reports logical duplicate bytes (`st_size`), but logical bytes are not
always the same as reclaimable disk blocks: sparse files and APFS-compressed files
can be much larger logically than the storage they occupy. The apply engine
therefore tracks both. Per-file and summary output lead with the duplicate's
allocated bytes (`st_blocks * 512`) and keep logical bytes as secondary context:
`reclaimed: <allocated> allocated (<logical> logical) across <n> files`.

For this run's fresh clones, allocated bytes come from the duplicate's stat record
before replacement, which is the closest estimate of the blocks the duplicate inode
stops owning. For duplicates already shared by an earlier clone, there is no
pre-dedupe state file; the already-saved allocated figure is recomputed from the
current clone's reported allocation and is best-effort, while the logical count
still reflects the duplicate byte payload represented by those paths.

## Reclaimed space and snapshots

Freeing a duplicate's blocks only returns them to the container's free space once
nothing else references them. An APFS **snapshot** - notably Time Machine's hourly
_local_ snapshots - is copy-on-write and pins the blocks it captured, so blocks freed
by a dedup run that a snapshot still references are retained for the snapshot rather
than returned. The allocated reclaim the tool reports is the best filesystem estimate
of freed duplicate blocks, but `df` lags until the snapshots holding the pre-dedup
state expire (local Time Machine snapshots auto-expire within ~24h, sooner under disk
pressure) or are thinned (`tmutil thinlocalsnapshots`). New snapshots capture the
deduped state, so they do not re-pin the freed blocks. The tool never touches snapshots
itself - deleting them is a data-retention decision left to the operator; the wrapper
only prints a reminder after `--apply` when local snapshots are present. See the
README ("Why didn't free space change? Snapshots") for the operator-facing steps.

## Defaults, and why

- **Dry-run unless `--apply`.** This modifies files, often as root across all of
  `/Users`. The default must show its work and clone or replace nothing; the
  hash cache, the tool's own working state, is still written and cleared (see
  "fclones' hash cache").
- **`fclones group --no-ignore --hidden`.** By default fclones honours `.gitignore`
  and skips dotfiles - which excludes exactly the build caches and `build/` trees
  where duplicates concentrate. Without these flags a sweep looks like it ran but
  reclaims almost nothing.
- **`--one-fs`.** Never group across volumes; `cp -c`/`clonefile` would otherwise
  silently fall back to a full copy with no error and no saving.
- **Excludes cloud-backed roots by default.** iCloud Drive (`~/Library/Mobile
Documents`), third-party File Providers (`~/Library/CloudStorage`), and Photos
  libraries (`*.photoslibrary`) can hold _dataless_ files - evicted to the cloud,
  reporting their full size but holding no local bytes. `fclones` hashes by
  reading, and reading a dataless file faults it back down from the cloud, so
  scanning these roots could silently re-download gigabytes of deliberately-evicted
  content - in a dry-run too, since the scan is `fclones`'. They are kept out of
  the scan unless `--include-cloud` is passed, and the apply (`src/dedupe.c`)
  skips any dataless file that still reaches it (a cached or standalone run). The
  download happens at scan time, so a scan-level exclude - not merely an apply-time
  skip - is what actually prevents it.
- **Excludes protected and machine-managed `~/Library` data by default.** Two
  classes, same rationale - TCC-protected _and_ poor dedup targets, re-included
  with `--include-app-data`. App-private stores (Mail, Messages, Safari, the
  per-app sandbox `Containers`/`Group Containers`) are live databases that churn,
  holding little duplicate data and much that is sensitive. OS-managed data
  (Spotlight's index, `Metadata/CoreSpotlight`; the on-device intelligence and
  proactive-suggestion stores `IntelligencePlatform`, `Biome`, `Trial`,
  `DuetExpertCenter`, `Suggestions`; media-services and Focus state
  `AppleMediaServices`, `DoNotDisturb`; the Siri, identity, and home-automation
  stores `Assistant`, `IdentityServices`, `HomeKit`; and sandboxed
  `Daemon Containers`) is machine-generated, constantly rewritten, and worth
  nothing deduped. Scanning either makes macOS prompt on an interactive run
  or deny access (`Operation not permitted`) on the scheduled job; the denial lands
  at `fclones`' scan (a denied folder never enters the report), so the _wrapper_ -
  not the engine - folds those scan-time denials into one counted note rather than
  a per-folder warning (see "Skips are summarized by reason" below). The list is
  best-effort noise reduction for the largest such trees, not exhaustive - a missed
  one only costs a counted skip, never safety.
- **Excludes the Trash always.** `~/.Trash` and the volume `.Trashes` hold files
  pending deletion - cloning shares storage about to be freed anyway - and are
  TCC-protected too. There is no case for deduping them, so this exclude has no
  opt-in.
- **Full Disk Access is the boundary for the user-document folders.** Desktop,
  Documents, and Downloads are TCC-protected, so neither the excludes above nor
  `--include-app-data` reaches them; only **Full Disk Access** does, and the tool
  cannot grant TCC itself. An interactive run inherits the TCC access of the
  terminal it runs from, so granting Terminal/iTerm Full Disk Access lets a
  hands-on `apfs-dedupe` reach those folders. The scheduled `LaunchDaemon` cannot:
  it runs via `/bin/sh`, so the only binary to grant would be the system shell -
  Full Disk Access for _every_ shell script, which the tool will not recommend -
  and a background job receives no TCC prompt regardless. So the division of labor
  is: the daemon covers everything outside the TCC-protected user folders, and a
  periodic interactive run from an FDA-granted terminal covers those. (Granting a
  dedicated, signed helper binary Full Disk Access would let the daemon reach them
  too, but signing/notarizing one is out of scope; see "Out of scope".)
- **Skips are summarized by reason, not streamed.** A broad run leaves many files
  untouched - privacy-protected paths above all - and a per-item warning for each
  buries the result. Denials occur at two layers, and each is folded into a count.
  At **scan** time, a folder the run cannot read (a TCC-protected user folder
  without Full Disk Access) fails in `fclones` at `readdir`, so its files never
  reach the engine; the wrapper captures `fclones`' stderr and collapses those
  per-folder permission denials (matched by the OS `strerror` text, stable across
  `fclones` versions) into one counted note, passing `fclones`' own progress and
  any non-permission warning straight through. At **apply/examine** time, the
  engine classifies each skip on a file that _did_ enter the report (permission,
  symlinked component, hard-linked, changed-since-scan, cloud-evicted, unreadable)
  and prints a counted breakdown at the end of the summary. Both advise on the one
  reason a user can act on: granting Full Disk Access. `--verbose` restores the raw
  `fclones` lines and the engine's per-file skip line (with the full path) on
  stderr for debugging.
- **The apply says it is working.** It prints a line when it starts and another
  every minute, to stderr. It runs for a long time after `fclones` has stopped
  logging, and a log that goes quiet for an hour looks the same whether the run is
  healthy or hung. The lines give a percentage rather than a time remaining, since a
  report starts with its biggest files and the early rate says little about the rest.
- **A run that finds another run holding the hash cache prints one note.** It
  stops before the apply engine starts, so there is no plan and no summary: one
  stderr line and exit status 0 (see "fclones' hash cache" above).
- **An `--apply` run prints a summary, not a line per clone.** A nightly `/Users`
  sweep can clone tens of thousands of files, and one `cloned ...` line each would
  bury the log. So `--apply` emits only the run summary by default, and `--verbose`
  restores the per-file `cloned` audit line on stdout. A dry-run is the exception -
  its per-file plan is the whole deliverable, so it always prints. The summary
  leads with the files scanned and the scan duration (the wrapper times the
  `fclones` scan and passes both into the engine via `--scan-seconds` /
  `--files-scanned`), then duplicates found, space already saved by earlier clones,
  space reclaimed, and the skip breakdown. The files-scanned count is read
  best-effort from `fclones`' own scan log and is simply dropped if a future
  `fclones` rewords that line - informational only, unlike the permission fold
  above, which matches the stable `strerror` text because getting it wrong would
  hide real denials.
- **`--min 1M`, with a `--git` preset that drops to `1`.** APFS allocates ordinary
  file data in 4 KiB blocks and does not inline regular-file data, so cloning any
  ordinary allocated duplicate frees at least one whole block (4 KiB) regardless
  of its logical size - there is **no size threshold below which dedup is futile**
  for those files (a 1-byte and a 4096-byte allocated file each save exactly one
  block; `4096`/`4097` are not principled floors). Sparse or compressed files can
  occupy fewer blocks than their logical size, which is why the report separates
  allocated and logical bytes. The 1 MiB default is therefore not about _where_
  savings are - it bounds _work_ (files scanned and
  cloned) for the common case, where chasing the long tail of tiny files costs more
  inode churn than it returns. A git- or CI-heavy machine inverts that: its savings
  concentrate in a large number of small, content-addressed files (git loose
  objects, build caches) that 1 MiB skips entirely. `--git` lowers `--min` to `1`
  (every non-empty file; 0-byte files save nothing and are excluded) to capture
  them, trading a much larger scan-and-clone count for that reclaim. An explicit
  `--min` always overrides the preset.
- **Whole-`/Users`, across users, in one pass - the intended default.** It is
  subject to the [Safety](../README.md#safety) limits. Apply copies the
  duplicate's owner, mode, and ACL before swapping and leaves the canonical
  alone. The replacement uses the permissions copied before the swap, so a later
  ACL edit can be lost. The already byte-identical files share only physical
  extents. Copy-on-write means a later write diverges rather than corrupting a twin.
  `clonefile` is same-volume only and `/Users` is one APFS volume, so there is no
  cross-volume hazard either.
- **Refuses whole-machine roots.** `--scope /` and the data-volume root
  (`/System/Volumes/Data`) are rejected unless `--allow-root`, to keep the tool
  aimed at user data. A scope is matched to them by device and inode, so a case
  variant such as `/system/volumes/data` is refused too. The system volume is a sealed read-only snapshot, so Apple's
  system files cannot be modified in any case - they would error and be skipped.

## System job files

The administrator trusts the sources when running the installer with `sudo`.
The system job runs the copy under `/Library/Application Support/apfs-dedupe`,
so edits to the checkout or Homebrew's replacement of a symlink do not change a
scheduled run. Before loading the daemon, the installer checks the copy and its
ancestors for root ownership, startup volume membership, and the absence of ACLs
or group or other writes. The job uses the system PATH and the copied scanner's
absolute path. The wrapper uses that path to start the scanner with or without
the hash cache.

Both install and uninstall confirm the previous system job is unloaded before
changing its files. Install replaces the whole runtime directory so helpers
removed by a new release do not survive. The new job is loaded after the copied
engine runs and the plist passes lint. A failed install after unload can be
retried with the same command.

## Bounding the scheduled-run log

The principle that shapes the rest of the tool decides this too: **lean on the OS's
proven, trusted primitives wherever they reach, and write our own code only where
they can't.** `apfs-dedupe` already delegates detection to `fclones` and scheduling
to launchd rather than reimplement either; log rotation is the same call. A
scheduled run (see `install-daily.sh`) has launchd redirect the job's stdout and
stderr to a single append-only log. What cuts _per-run_ volume - skipping
already-cloned files, summarizing instead of streaming a line per file - does not
bound the _total_: a once-a-day append still grows without limit. The two install
modes bound it differently, because the trusted primitive reaches one and not the
other.

**System daemon -> `newsyslog`.** macOS ships a log rotator that runs as root on its
own schedule and reads `/etc/newsyslog.d/*`. For the all-users daemon this is the
native fit: the install already runs as root, so it drops a rule there
(`com.curlewlabs.apfs-dedupe.conf`), and an operator auditing rotation policy finds
it where they expect - not buried in a shell script. The rule recreates each
rotated archive `root:wheel 0600`, matching the live log (which names paths under
every user's home), so compression never widens read access. Rotation is
size-triggered (1 MiB, keep 7 gzipped), not time-triggered, so a near-empty log is
never churned on a clock. `newsyslog` rotates by renaming the log aside and
starting a fresh one - safe here precisely because the daemon is a _periodic_ job:
launchd opens the log only for the seconds the daily run takes and closes it on
exit, so `newsyslog` (waking every ~30 min) almost always rotates while no fd is
open, and the next run's launchd open lands on the fresh file.

**Per-user agent -> self-rotation in `apfs-dedupe.sh`.** This is the one place the
trusted primitive can't reach: registering a `newsyslog` rule writes
`/etc/newsyslog.d`, which needs root - and the agent install deliberately runs as
you, unprivileged. Rather than break that (a "rootless install, now run `sudo` to
bound the log" is a worse contract - the safe outcome must not be opt-in), the
agent caps its own log. When launchd sets `APFS_DEDUPE_LOGFILE` in the agent plist,
the run, at startup, gzips the log aside and **truncates it in place** if it is over
the cap (`rotate_log`, 1 MiB, keep 3). Truncating in place matters here in a way it
does not for the daemon: the agent rotates its _own_ log at the very moment launchd
is holding that file open as the run's stdout, so a rename would divert the rest of
this run's output into the archive and lose it until the next launch - truncating
keeps that open fd writing to the live inode (`O_APPEND` resumes from offset zero).
This is logrotate's `copytruncate`, correct because the scheduled run is the file's
only writer. It archives outward (`.1.gz` -> `.keep.gz`, dropping the oldest) so the
archives stay bounded too, is size-gated rather than age-gated (deterministic,
testable without a clock), and is best-effort: a rotation failure warns and never
aborts the sweep.

The split is not two ad-hoc mechanisms; it is the root/rootless boundary the
installer already draws everywhere else - launchd domain, plist location, default
scope, work floor, file ownership - applied once more, each mode using the most
trusted tool its privilege level can reach.

## AC-gating the scheduled run

The scheduled jobs (`install-daily.sh`, both modes) pass `--require-ac`, so a run
that begins on battery power skips and exits cleanly, deferring to the next run on
AC. This follows the same best-effort principle as the rest of the tool: reclaiming
yesterday's duplicates is not critical work, so on a laptop it should not spin the
disk and drain the battery - most acutely during a power outage, when the machine
is running on its reserve. Detection reuses the idiom the nightly Time Machine job
uses - `pmset -g ps` reports `AC Power` or `Battery Power` - and a desktop with no
battery always reads as AC, so it never skips. The gate is opt-in via the flag and
off for a manual invocation: running the CLI by hand on battery is a deliberate act,
not the unattended sweep the gate governs.

Deferral is cheap because the apply is idempotent: the next run re-scans, skips
everything already cloned (see "Skipping files already cloned on an earlier run"),
and reclaims only what has accumulated since - so a skipped night costs a day's
delay on a non-urgent cleanup, nothing more. Only the run's _start_ is gated; a
sweep already in progress when AC is lost runs to completion.

## Out of scope (for now)

### Non-APFS / Linux

This is APFS-only by construction. The portable equivalent on Linux is reflink
(`FICLONE`) on btrfs/XFS/bcachefs/ZFS - and `FIDEDUPERANGE` there is both in-place
(no window) and kernel-verified, so a Linux build would look quite different. ext4
has no copy-on-write primitive at all.

### Full Disk Access for the scheduled daemon

The `LaunchDaemon` runs via `/bin/sh`, and TCC attributes a grant to the
executable that runs - the system shell here, not the script - so there is no
narrow binary to grant Full Disk Access; granting `/bin/sh` would extend it to
every shell script on the machine. The clean fix is a dedicated, code-signed
helper binary that performs the file I/O itself and is granted Full Disk Access
specifically, but signing and notarizing a distributable binary (a Developer ID
account, and a stable Designated Requirement so the grant survives updates) is a
disproportionate amount of machinery for the payoff. Until then the daemon
deliberately does not reach the TCC-protected user folders; a periodic
interactive run from a Full-Disk-Access terminal covers them (see "Full Disk
Access is the boundary for the user-document folders" above).
