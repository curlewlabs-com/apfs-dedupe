# apfs-dedupe

[![CI](https://github.com/curlewlabs-com/apfs-dedupe/actions/workflows/ci.yml/badge.svg)](https://github.com/curlewlabs-com/apfs-dedupe/actions/workflows/ci.yml)

Reclaim disk on macOS by replacing byte-identical duplicate files with **APFS
clones** - independent files that share storage copy-on-write until one is modified.

Finding duplicates is a solved problem - [`fclones`](https://github.com/pkolaczk/fclones)
does it well, so this tool delegates detection to it. The hard part is the **apply**,
and that's the point of `apfs-dedupe`: it is **crash-safe** (no instant where the file
is missing, even if the process dies mid-swap), **re-verifies the bytes** against a
frozen clone immediately before replacing, protects against **symlink races** when
run as root over user-writable directories, and copies the duplicate's metadata,
**including its ACLs**, before the swap. See [Safety](#safety) for metadata edits
that can arrive after the copy.

**Dry-run is the default. It shows what it would reclaim and clones nothing -
you opt into changes with `--apply`.**

## Quick start

### Homebrew

```sh
brew install curlewlabs-com/tap/apfs-dedupe
apfs-dedupe --scope ~/Projects
```

Use `apfs-dedupe-install-daily` for [scheduled runs](#schedule-a-daily-run).
Upgrade with `brew upgrade apfs-dedupe`. If an upgrade or cleanup removes the
keg during a scan, that run can fail. The next run uses the active keg.

`sudo apfs-dedupe` runs the tool as root from Homebrew's prefix, and
`--system` is for installing a root job.

### Source checkout

```sh
brew install fclones
git clone https://github.com/curlewlabs-com/apfs-dedupe.git
cd apfs-dedupe
./apfs-dedupe.sh --scope ~/Projects       # dry-run: shows what it would reclaim
```

The first run builds the engine, `lib/apfs-dedupe-engine`, with `make`, and so
does the first run after a `git pull` that changed its source (the `Makefile`
and the `.c` and `.h` files under `src/`), so the scripts and the engine come
from the same commit. Building needs Apple's Command Line Tools (Xcode includes
them). Without them, the run asks macOS to install them, which opens Apple's
installer (`xcode-select --install`), and stops; run it again once they are
installed. Where no installer can open, as over SSH, run
`xcode-select --install` in a session at the Mac.

```
Scanning /Users/you/Projects (files >= 1M) with fclones...
fclones: Found 3 (7.3 MB) redundant files

DRY RUN -- nothing was cloned. Re-run with --apply to reclaim the space below.

would clone /Users/you/Projects/webapp/node_modules/ui-kit/bundle.js -> /Users/you/Projects/webapp-backup/node_modules/ui-kit/bundle.js  (4.0 MiB allocated (4.0 MiB logical))
would clone /Users/you/Projects/webapp/assets.tar -> /Users/you/Projects/webapp-backup/assets.tar  (2.0 MiB allocated (2.0 MiB logical))
would clone /Users/you/Projects/webapp/icon.png -> /Users/you/Projects/webapp-backup/icon.png  (1.0 MiB allocated (1.0 MiB logical))
scanned: 412 files in 2s
would reclaim: 7.0 MiB allocated (7.0 MiB logical) across 3 files
```

Like the plan? Add `--apply` to do it:

```sh
./apfs-dedupe.sh --apply --scope ~/Projects
```

To sweep every account on the machine, run it as root over the default `/Users`
scope: `sudo ./apfs-dedupe.sh` (still a dry-run), then `sudo ./apfs-dedupe.sh --apply`.
A run under `sudo` trusts the checkout and every command the `PATH` it runs
with finds, `fclones` among them unless `APFS_DEDUPE_FCLONES` names one, where
the installed system job runs its own root-owned copies.

## Why not just `fclones dedupe`?

[`fclones`](https://github.com/pkolaczk/fclones) can do the dedupe apply too
(`fclones dedupe`); on macOS that path has two gaps:

- **A vanishing-file window.** `fclones dedupe` renames the original aside, _then_
  clones over it - so the path briefly has no file, and stays that way if the
  process dies between the two steps.
- **Dropped ACLs.** `clonefile` copies the _source's_ metadata; dedupers restore
  POSIX bits / owner / times / xattrs but lose the file's ACLs.

`apfs-dedupe` does the apply itself, correctly - every step anchored on a file
descriptor opened once (the duplicate's parent directory, the work directory,
the canonical), so no path is re-resolved mid-apply (see [Safety](#safety)
for why):

```
dirfd = open(dirname(dup), O_NOFOLLOW_ANY)        # no symlink in any component
fclonefileat(open(canonical) -> work:tmp)         # shared extents; O_NOFOLLOW_ANY
compare(tmp, dup)                                  # current bytes still match
fcopyfile(dup_fd -> tmp_fd, COPYFILE_METADATA)    # dup's mode/owner/times/xattrs/ACLs
acl_set_fd_np(tmp_fd, dup's ACL)                  # whole, with the entries it inherited
fsetattrlist(tmp_fd, ATTR_CMN_CRTIME)             # dup's creation time, which that leaves out
renameatx_np(work:tmp <-> dirfd:dup, RENAME_SWAP) # atomic: dup's path is never absent
scan for writers                                  # after the swap, once per batch
compare(displaced original, clone)                # if the original passes checks and the path matches the clone
unlink(work:tmp)                                  # if the original passes settlement checks
```

That `fcopyfile(COPYFILE_METADATA)`, with the ACL set whole after it, is what
carries ACLs across; the
atomic swap keeps the live path present. If a crash interrupts a pending swap
while both files are still present, the displaced file remains in the work
directory. `work` is private and inside the scan scope, so temporary files stay
out of the directories being deduplicated.

## Deduping all of /Users, across every user

Running as root over all of `/Users` is an intended use, subject to the
[Safety](#safety) limits. Apply copies the duplicate's owner, group, mode, and
ACL before swapping and leaves the canonical file alone. The replacement uses
the permissions copied before the swap, so a later ACL edit can be lost. Files
share only their already identical data. Because the clone is copy-on-write, a
later write by any user diverges that file instead of touching anyone else's.
`clonefile` is same-volume only, and all of `/Users` lives on one APFS volume.

`/` and the writable data-volume root are refused unless you pass `--allow-root`,
and the macOS system volume is a sealed read-only snapshot - so Apple's system
files can't be modified in any case (they would simply error and be skipped).

## Safety

- **Dry-run by default.** No file is cloned or replaced until you pass
  `--apply`. Any run does write `fclones`' hash cache, and clears it past 4 GiB,
  whether or not it lies inside a scope or an excluded tree (the default scope
  holds it); `--no-cache` leaves it alone.
- **Content re-verify against a frozen clone, right before the swap.** `clonefile`
  is not content-verified by the kernel (unlike Linux `FIDEDUPERANGE`), so we clone
  first - a copy-on-write snapshot - then re-compare _that_ against the duplicate
  immediately before replacing. This catches byte changes since the duplicate
  scan (seconds to minutes earlier on a large run). A later write to the canonical
  cannot change the snapshot, and this check is always on.
- **Checks the displaced original before deleting it.** See
  [Concurrent writers](#concurrent-writers) for what those checks cover and when
  the original is restored or kept for recovery.
- **Windowless, crash-safe** apply (above).
- **Symlink-safe, fd-anchored apply.** Running as root over user-writable
  directories, the content re-verify, metadata copy, and atomic swap reach the
  duplicate relative to a file descriptor for its parent - acquired with
  `O_NOFOLLOW_ANY` (no symlink in any path component) and then used via
  `openat`/`renameatx_np` - and the clone by its name in the work directory's
  descriptor, so a local user can't swap a path component to
  redirect a root clone into an arbitrary location. The canonical is opened the
  same way, checked, and cloned from that descriptor with `fclonefileat`.
- **Fails safe.** Immutable, append-only or undeletable files, files whose ACL
  denies deleting them, or denies the user running the apply (never root)
  changing their attributes, and files the run cannot read or whose directory
  it cannot write are skipped, never forced: the
  summary counts them by reason, and `--verbose` names each. So is a duplicate
  whose owner, group, mode or ACL its clone did not take, as happens without
  root for a file another account owns, and one whose canonical is
  compressed, since a clone of that would be made again on every run, and
  given a plain duplicate's flags would read as empty.
- **`--one-fs`** so it never crosses volumes into a silent full copy.
- Apply can lose a metadata edit (including changes to extended attributes,
  ACLs, and resource forks) made between the metadata copy and the swap, or
  split a hard link created between the last link-count check and the swap. A
  metadata edit made by path while a swap is pending lands on the clone, and is
  lost if the swap is then undone and the clone removed, since the clone's
  recorded inode, modification time and size do not show it.
- **Reports allocated space separately from logical bytes.** Sparse and
  APFS-compressed files can be much larger logically than the blocks they occupy,
  so summaries lead with the estimated allocated bytes reclaimed and keep the
  logical duplicate byte count in parentheses.
- **Skips files already cloned on a re-run.** A second sweep compares physical
  extents to detect duplicates that already share storage, leaves them untouched
  instead of rebuilding the same clone, and reports the space earlier runs already
  saved (`already saved by earlier clones: ...`). Re-running is cheap and changes
  nothing once a tree is deduped - see
  [docs/architecture.md](docs/architecture.md).
- **Does not re-read clones on a re-run.** Before hashing, the scope is listed and
  files that already share one APFS data stream with an identical file (the clone
  id, read from metadata alone) are not given to `fclones`; one file of each set
  is, and the rest rejoin its group for the apply's usual checks. Scopes that
  overlap (one inside another, under any spelling) are hashed in full instead,
  since the listing cannot cover them as given. `fclones` also
  keeps a hash cache, so an unchanged file is not read twice. See
  [docs/architecture.md](docs/architecture.md#re-runs-hashing-only-what-changed).
- **Won't re-download cloud files.** iCloud Drive, third-party File Provider, and
  Photos library roots are excluded from the scan by default: reading an evicted
  (dataless) file would fault it back down from the cloud - the opposite of
  reclaiming space. Pass `--include-cloud` to scan them when they are fully local.
- **Stays out of app-private and machine-managed data.** App-private stores (Mail,
  Messages, Safari, per-app sandbox containers) and OS-managed `~/Library` trees
  (the Spotlight index, on-device intelligence, daemon containers) are excluded by
  default - TCC-protected and poor dedup targets; the **Trash** is excluded
  unconditionally. Pass `--include-app-data` to include the `~/Library` set. The
  TCC-protected user folders (Desktop/Documents/Downloads) stay in scope but are
  reachable only with **Full Disk Access** - grant it to your terminal for an
  interactive run; a scheduled run via `/bin/sh` cannot get it (see [Usage](#usage)).

### Concurrent writers

**`--apply` reduces the risk of concurrent writes on live trees.** macOS has no
kernel-verified compare-and-replace like Linux's `FIDEDUPERANGE`, file locks are
advisory so a writer that does not take them is not stopped, and the kernel's file
leases are private to Apple.

What the apply does:

- Skips files the scan finds open for writing or mapped writable.
- Swaps first and checks afterwards. The original moves into the work directory,
  but a hard link created after the final link-count check can still reach it.
- Scans for writers after the swap. If the writer and file checks pass and the
  path still appears to hold the unchanged clone, it compares the data forks.
  A byte mismatch can come from either file. A failed check can restore the
  original or leave it in the work directory for recovery. Restoring it keeps
  the clone in the work directory, with a warning, when that scan found a
  process holding the clone open for writing or could not be relied on (see
  below), or when the data forks differed, since either file may hold the
  write. Otherwise it can discard changes to the clone if its recorded file
  state still matches, or unlink it while a writer that scan did not find
  still uses it: one that opened it after the scan, one in a process a run
  without root could not read, or one writing through a
  mapping after closing its descriptor. If the live path changed, was
  replaced or is missing, settlement deletes a displaced original that passes
  the sampled checks without comparing its data fork.
- Refuses to apply if the startup writer-scan probe fails.

What can still go wrong:

- **A writer the scan cannot see.** A descriptor passed between processes while the
  scan runs, or a kernel-side holder such as a mounted disk image. A write through
  either after the swap is lost.
- **A file mapped writable, with its descriptor closed, after the last full scan.**
  Open descriptors are checked for every batch, but walking memory maps takes seconds,
  so that runs every few minutes. A write through such a mapping after the swap
  can be lost after a byte compare, or without a comparison if the live path
  no longer matches the saved clone and the scan and file checks miss the write.
- **Running without root.** A run can miss writes from any process it cannot
  read, whoever owns it, which includes other users' and system processes.
  Root is expected to read every process, and a root run that cannot read one
  stops and says so. The scan at settlement still checks only open
  descriptors.
- **Reads during a swap.** Until a swap is settled, a reader of the path can see the
  version from before a concurrent write. That is normally a fraction of a
  second, but the run checks only between steps. Cloning and comparing a large
  file, or inspecting one, can add its own length.
  Settling a batch compares each swap's bytes in turn, so large files settled
  first add theirs.

Three outcomes need your attention, and the run reports each, with or without
`--verbose`. The plan and engine diagnostics display literal backslashes as
`\\`, and control characters, bytes that are not UTF-8 and the few characters
that reorder or break a line as escapes such as `\n` and `\xNN`. Use the
actual filename when opening a path from a diagnostic. Save stderr for these
recovery paths when recording any apply, even if the command exits
successfully.

- **`warning: ... Check <path>`**: a swap could not be settled or cleaned up.
  Check the named file in the work directory (`<scope>/.apfsdedupe-work`) for
  data that may be missing from the live path. Startup also reports leftover
  files in that directory. Check that directory only once no run is using
  it: a run in progress keeps its displaced originals there. A run also holds
  the directory while it applies, so a second `--apply` over the same scope whose
  engine finds it held, when it comes to apply, stops with a note and changes
  nothing; leave the directory in place while runs are going, since a replaced
  one is not the one they hold. A kept file can still be open in the process
  that was writing it, whether you learn of the file from its warning or from
  the startup report, and that process can go on writing to it: wait until it
  has released the file before relying on its contents or removing it.
  `lsof <path>`, run as the user the apply ran as, is one way to look for
  holders.
- **`warning: ... could not remove the unused clone <path>`**: a copy made for a
  swap that did not happen, which something prevented the run from deleting. It
  never replaced your file, but may hold metadata copied from the duplicate.
  With no run using the work directory, confirm that any data and metadata you
  need are available elsewhere before clearing protections or removing it.
- **`warning: a scan for open files could not be relied on`**: this should not
  happen. The scan could not list processes, which leaves every file unchecked
  whoever runs it, or a run as root could not read a process. The run replaces
  no more files from then on and says so on stderr at that point. Each swap it
  could not verify is put back or kept, with its own `warning: ... Check <path>`
  line, and the files it did not try are left as they were for a later run.
  The summary repeats the warning with the reason, or the affected processes
  up to a reporting limit. Check every reported work path, and please report
  the warning. The engine exits with status 71 and `apfs-dedupe.sh` passes it
  through, so a script can tell that swapping stopped. A scheduled job ends
  with that status too, and launchd runs it again at its next scheduled time.

`--exclude` is the only complete protection for a tree: a file a run does not touch
cannot be affected. For most trees that should not be necessary. It decides what a
run may clone, and does not cover `fclones`' hash cache, which a run writes and
clears past 4 GiB even inside an excluded tree; `--no-cache` does.

## Requirements

The Homebrew package requires macOS 15 or newer on Apple silicon.

Requires macOS on Apple silicon (APFS), `fclones`, and Apple's Command Line
Tools to build the engine in a source checkout (see
[Source checkout](#source-checkout)); every run uses the engine, dry-run
included. The tool requires
**macOS 15+**, the oldest release it is built and tested on, and refuses to run
on an older one. Every scope must be on an APFS volume, including in dry-run
mode.

## Usage

```
apfs-dedupe.sh [--apply] [--scope PATH] [--min SIZE] [--exclude GLOB] [--verbose]
               [--no-cache] [--no-prefilter]
```

- `--scope PATH` - narrow the scan if you want (default `/Users`, which covers
  every user; see [Safety](#safety) for apply limits). Repeatable to dedupe
  across multiple directories on the same APFS volume (the work directory sits
  under the first scope, and an `--apply` run refuses one that carries ACL
  entries, which it can inherit from an inheritable entry on that scope). A
  first scope recognised as `fclones`' hash cache, or inside it, is refused,
  since a cache is throwaway by nature, no place for the originals an `--apply`
  keeps there while it swaps. On a volume set to "Ignore ownership on this
  volume" (the default for an external volume), macOS treats every local user
  as the owner of every file, so no `--apply` can keep other local users out of
  its work directory; that matters on a Mac with accounts you would not trust
  with those files. On case-insensitive APFS, pass the target directory with its
  on-disk capitalization so the prefilter can match case-sensitive exclusions.
- `--min SIZE` - ignore files smaller than this (default `1M`). A bare number is
  **bytes** (`--min 100000` ~ 98 KiB); add a suffix for units - `500K`, `1M`,
  `2G` (decimal) or `KiB`/`MiB`/`GiB` (binary). The default bounds _work_, not
  savings: cloning any ordinary allocated duplicate frees at least one 4 KiB block
  whatever its size, so on git-/CI-heavy trees - where savings hide in many small
  files - use a low `--min` or the `--git` preset below.
- `--git` - preset for git-/CI-heavy machines: lowers `--min` to `1` so the many
  small content-addressed files (git objects, build caches) where savings
  concentrate there get deduped too. Scans and clones far more files; an explicit
  `--min` overrides it.
- `--exclude GLOB` - pass a path glob to `fclones`. A bare `*.iso` starts at the
  working directory. Use `--exclude '**/*.iso'` to match nested ISO paths.
  `fclones` also checks prefixes when opening a directory or an individual
  path supplied by the prefilter. For example, it can skip `archive.iso.bak`
  in those cases. Quote the glob so your shell doesn't expand it first.
  For an absolute glob, use the target's on-disk path directly, including
  when you normally reach it through a symlink. Escape any literal glob
  characters in its prefix, for example
  `--exclude '/Users/me/Projects \[Old\]/protected/**'`. Repeatable.
- `--allow-root` - permit scanning `/` or the data-volume root (refused by default;
  the tool is meant for `/Users`).
- `--include-cloud` - also scan cloud-backed roots (iCloud Drive,
  `~/Library/CloudStorage`, Photos libraries) that are excluded by default.
  **Warning:** reading an evicted file re-downloads it; only safe when those roots
  are fully downloaded locally.
- `--include-app-data` - also scan the app-private and OS-managed `~/Library` data
  excluded by default (Mail, Messages, Safari, per-app sandbox containers; the
  Spotlight index, on-device intelligence and daemon-container stores) - all
  TCC-protected and poor dedup targets. This flag does **not** grant access: the
  TCC-protected user folders that stay in scope (Desktop, Documents, Downloads) are
  reachable only with **Full Disk Access**, which can't be granted from a CLI.
  Grant it to your terminal app in System Settings -> Privacy & Security for an
  interactive run. A scheduled LaunchAgent/LaunchDaemon runs via `/bin/sh`, so the
  only thing to grant would be the system shell - Full Disk Access for _every_
  shell script, which this tool won't recommend; the daemon therefore stays out of
  those folders, and a periodic interactive run covers them.
- `--verbose` - print a line per cloned file (in `--apply`) and per skipped file.
  By default an `--apply` run prints just the summary and skips are summarized by
  reason (see [Output](#output)); `--verbose` restores the per-file `cloned` line on
  stdout, adds a per-file skip line on stderr, and surfaces the raw `fclones`
  diagnostics for the folders it couldn't read. A dry-run always prints its full plan.
- `--no-cache` - do not use `fclones`' hash cache. By default `fclones` keeps
  the hashes it computes in `~/Library/Caches/fclones`
  (`/var/root/Library/Caches/fclones` when run as root), keyed by inode, size
  and mtime, so an unchanged file is not read again on the next run. `fclones`
  never prunes it, so it grows with every file it has seen; one cold run over
  4.35M entries left about 1.1 GB. Once it passes **4 GiB**, a run clears it
  before hashing and says so, and that run hashes from scratch. Clearing removes
  only `fclones`' own files there: its snapshots (`snap.` plus 16 hex digits,
  with or without `.generating`), then `db`, then `conf`, never following a
  link and never anything else in the directory. The same cache
  serves anyone who runs `fclones --cache` by hand, so their next run is cold
  too. Uninstall, with the engine built, removes the same files and leaves the
  emptied directory. A run or an uninstall that finds the cache in use, or
  finds something there it would not remove where `fclones` expects its own
  files, leaves the cache as it is. One case is not ruled out: an
  `fclones --cache` of your own that opens the cache just as a run clears it,
  and then stalls at exactly the wrong point for as long as that run lasts, can
  leave a cache the next run cannot open, and `fclones` then says it failed to
  open its hash database. Clearing it by hand is safe once nothing is using it,
  since it holds only hashes and is rebuilt from nothing. First check that
  every entry whose name starts with `snap.` is a plain file named `snap.` plus
  16 hex digits (with or without `.generating`), and that `db` and `conf` are
  plain files; if anything else starts with `snap.`, leave everything, since
  `fclones` would still read it. Then remove those snapshots, then `db`, then
  `conf`, stopping if one cannot be removed, and leave the directory and
  anything else in it. No file of yours is touched. When a run reaches its hashing step (after
  the listing) and another run holds the cache, it stops there and changes
  nothing: one note on stderr saying another run is in progress, no plan or
  summary, exit status 0.
- `--no-prefilter` - hash every file. By default the scope is listed first and
  files that already share all their storage with an identical file are not hashed
  (see "Does not re-read clones on a re-run" above); overlapping scopes are always
  hashed in full.
- `--require-ac` - skip the run (exit 0, changing nothing) if not on AC power. For
  unattended/scheduled use: a laptop on battery - e.g. during a power outage -
  defers this best-effort sweep to the next run on AC rather than draining the
  battery. A desktop (always on AC) never skips. Off by default; a manual run is
  never gated, and `install-daily.sh` sets it automatically.

### Output

The dry-run plan **and** the savings summary go to **stdout**; progress
(`Scanning...`, fclones's own logs, and a line a minute from the apply with the
share of files checked so far) goes to **stderr**. The summary leads with the
files scanned and how long the scan took, then the reclaim; files left untouched
are **summarized by reason** at the end, not streamed one per line - and folders an
un-granted run couldn't read are folded into a single counted note on stderr with
Full Disk Access advice, rather than one line each. An `--apply` run prints just
that summary by default - the per-file `cloned` lines are **opt-in** under
`--verbose`, since a nightly `/Users` sweep can clone tens of thousands of files
and one line each would bury the log. Reclaim figures lead with estimated allocated
bytes and show logical duplicate bytes in parentheses, because sparse or compressed
files can occupy fewer blocks than their logical size. So a plain redirect saves
just the report while progress still shows on screen. A run that stops because
another run holds the hash cache, or an `--apply` whose engine finds another run
applying with the same work directory, prints only its note on stderr, with no
summary or snapshot advice, and exits 0 (see `--no-cache`):

```sh
./apfs-dedupe.sh > plan.txt                      # dry-run plan + summary saved; progress on screen
./apfs-dedupe.sh --apply --verbose > clones.txt 2> apply-diagnostics.txt
./apfs-dedupe.sh --verbose ...                    # also list every skipped file (else summarized)
```

## Why didn't free space change? Snapshots

If `--apply` reports gigabytes of allocated space reclaimed but `df` shows little
or no change, the space is almost certainly pinned by **APFS snapshots** - most
often Time Machine's **local** snapshots, which macOS takes hourly. Snapshots are
copy-on-write: one taken while a duplicate still held its own blocks keeps
referencing those blocks, so the blocks dedup frees stay attached to the snapshot
instead of returning to free space. The allocated figure is the best filesystem
estimate of block reclaim; the _realized_ free space lags until the snapshots
holding the pre-dedup state are gone.

Local Time Machine snapshots expire on their own (~24 hours, sooner under disk
pressure), so the space comes back by itself. To reclaim it now:

```sh
# purge up to ~20 GiB of snapshot-pinned space (bytes, then urgency 1-4); raise as needed
sudo tmutil thinlocalsnapshots /System/Volumes/Data 21474836480 4
df -h /System/Volumes/Data        # confirm
```

This removes only **local** snapshots - your actual Time Machine backups on the
external/network destination are untouched; the only cost is local hourly rollback
points. New snapshots capture the _deduped_ state, so they don't re-pin the freed
blocks: once the old snapshots clear, the reclaim sticks. After an `--apply`, the
tool prints this reminder when local snapshots are present (a note only - it never
deletes snapshots; that's your call).

## Schedule a daily run

If launchd fails to unload an existing job, `--uninstall` keeps its plist and
reports the error so you can retry. An already absent job can still be cleaned up.
Run a per-user uninstall as the account that installed the agent. If launchd
cannot inspect the agent from an SSH session, retry after logging in at the GUI.

Installation and `--print` require macOS 15 or newer, APFS scopes, and
`fclones`; from a source checkout they build the engine first when it needs
it, as a run does.

With Homebrew, use `apfs-dedupe-install-daily` in the commands below. For a
system install, use the absolute path:
`sudo "$(brew --prefix apfs-dedupe)/bin/apfs-dedupe-install-daily" --system`.

Both modes are **AC-gated**: a scheduled run that lands on battery - e.g. a laptop
during a power outage - skips and defers to the next run on AC, so this best-effort
cleanup never drains the battery (a desktop always reads as AC and so never skips).
Only the run's _start_ is gated: a sweep already in progress when AC is lost runs to
completion.

**Per-user (default)** - a **LaunchAgent** that runs as you, every day at 02:00,
over your home directory:

```sh
./install-daily.sh                  # scope defaults to $HOME
./install-daily.sh --scope ~/code   # or narrower scope(s); repeatable
./install-daily.sh --min 1M         # override the default --git / --min 1 preset
./install-daily.sh --print          # preview what would be installed; install nothing
./install-daily.sh --uninstall      # remove it
```

It runs **as you, no root**, with the same safe defaults as the CLI - cloud-backed
roots, app-private and OS-managed `~/Library` data, and the Trash excluded, and
`--git` (`--min 1`) so small duplicates are caught too. It runs via `/bin/sh`, so
it cannot get Full Disk Access and does not reach Desktop/Documents/Downloads - run
the CLI by hand from a Full-Disk-Access terminal for those. The first run does the
real work; later runs are cheap, because already-cloned files are detected and
skipped. Output is appended to `~/Library/Logs/apfs-dedupe.log`, which the daily
run keeps size-capped - gzipping older logs beside it - so it can't grow without
bound (it self-rotates because a `newsyslog` rule would need root, which this
install doesn't use).

A LaunchAgent runs only while you're logged in, so if the Mac is asleep at 02:00
the run happens at the next wake. A Homebrew job follows the active keg. A job
installed from source uses its checkout, and builds its engine on the first
run after a pull that changed the engine's source.

**All users (`--system`)** - a root **LaunchDaemon** that runs every day at 02:00
over all of `/Users`, covering every account:

```sh
./install-daily.sh --system --print
sudo ./install-daily.sh --system
sudo ./install-daily.sh --system --uninstall
```

It runs **as root** whether or not anyone is logged in, writes
`/Library/LaunchDaemons/com.curlewlabs.apfs-dedupe.system.plist`, and appends to
`/Library/Logs/apfs-dedupe.log` (created `root:wheel` `0600`, because it can name
paths under every user's home). A `newsyslog` rule
(`/etc/newsyslog.d/com.curlewlabs.apfs-dedupe.conf`, removed by `--uninstall`) keeps
that log size-capped and gzipped - macOS's own rotator, with archives kept
`root:wheel 0600` like the log itself. `--uninstall` leaves the log and its
archives in place. The default system floor is `--min 1M` for
whole-machine recurring runs; pass `--min 1` if you want the daemon to scan every
non-empty file daily. If a [writer scan cannot be relied on](#concurrent-writers),
launchd records 71 as the daemon's exit status for that run.

The installer copies the wrapper, built engine, shell helpers, and `fclones`
to `/Library/Application Support/apfs-dedupe`. Keep the checkout elsewhere.
Install replaces this directory, and uninstall removes it. The installer uses
the first scanner in `/opt/homebrew/bin` or `/usr/local/bin` by default. To use a
different native binary, pass its path as `APFS_DEDUPE_FCLONES`, for example
`sudo APFS_DEDUPE_FCLONES=/path/to/fclones ./install-daily.sh --system`.
The installer follows a Homebrew symlink and copies the executable it points to.

Trust the checkout and the scanner you supply when you invoke the installer
with `sudo`, including any libraries the scanner loads. The nightly job uses
the checked root-owned copy on the startup disk. After pulling the checkout,
upgrading the Homebrew package, or updating `fclones`, run the same system
install command again. A preflight refusal leaves the existing job in place.
If installation fails after stopping the old job, the installer removes the
plist and the incomplete copy; retry the install command.

System uninstall removes the job and its installed copy. It uses the engine
beside the installer to clear root's hash cache, building it first from a
checkout as a run does. If that engine is missing and cannot be built, or the
cache is busy, the cache stays in place.

**Leaving a tree alone** - `--exclude GLOB` (either mode, repeatable) is written
into the job and passed to the CLI's own `--exclude`, on top of the defaults
above. Follow the [scope spelling and absolute glob guidance](#usage) for
scheduled scopes too.
It is the one complete protection against [concurrent writers](#concurrent-writers),
and the fix for a tree another process reads while a scheduled run is still going. A
clone replaces each duplicate with a new inode and a fresh ctime, so a tool that
compares inode or ctime to spot edits reads a replacement as an edit even when
its bytes and mtime are unchanged. Bazel is one: its
`--guard_against_concurrent_changes` check refuses to upload an action's result
to a cache when a source file among the action's inputs was replaced during the
build, so a sweep that overlaps a build costs that build its cache writes.
Exclude such a tool's working trees, for example a CI runner's checkouts.

## What it does not do (yet)

- **Non-APFS / Linux.** APFS `clonefile` only.
- **Count a file once when the scopes reach it under two names.** A file
  reachable by two paths within the scopes, such as a directory given once under
  `/Users` and once through its firmlink under `/System/Volumes/Data`, can be
  listed and counted twice in the plan. Under `--apply` it is replaced once: after
  one name is swapped, the other no longer holds the file inspected, and is
  counted as "changed between the scan and the clone" though nothing wrote to
  the file.

## Development

```sh
make WERROR=-Werror                          # the engine, with every compiler warning an error, as CI builds it
make format-check                            # the C sources against .clang-format (make format fixes)
make analyze                                 # clang's static analyzer; any report fails it
sh test/test.sh                              # integration tests (macOS 15+, real clonefile, fclones)
sh test/test.sh release                      # the same, on the engine users run
sh test/test.sh tsan                         # the pool's tests, on a thread-sanitizer engine
```

The engine's C source is in `src/`; see
[docs/architecture.md](docs/architecture.md#the-engine-and-how-it-is-built).
`test/test.sh` builds and runs a second build of the engine with the address
and undefined-behaviour sanitizers; `sh test/test.sh release` runs the one
`make` puts in `lib/` instead, and `sh test/test.sh tsan` the pool's tests on
one built with the thread sanitizer. CI runs all three.

CI also runs the checks every Curlew Labs repository shares
([ci-baseline](https://github.com/curlewlabs-com/ci-baseline)): among them
shellcheck, shfmt and prettier, with shfmt reading `.editorconfig`.

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT license ([LICENSE-MIT](LICENSE-MIT))

at your option. Releases published under the MIT license alone may also be used
under either license.

### Contribution

By submitting a contribution for inclusion in this project, you agree that it
is dual licensed as above, without any additional terms or conditions.

Duplicate detection is performed by
[fclones](https://github.com/pkolaczk/fclones) (MIT).
