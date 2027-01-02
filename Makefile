# Builds the engine, lib/apfs-dedupe-engine, which apfs-dedupe.sh and
# install-daily.sh run, with Apple's clang and nothing but the system libraries.
#
#   make                   the engine; warnings are shown but do not stop it
#   make WERROR=-Werror    the same, with every warning an error, as CI builds it
#   make test-build        what test/test.sh runs: the engine built with the
#                          address and undefined-behaviour sanitizers, the
#                          libraries in test/inject that make its system calls
#                          fail or act at a moment a test chooses, and the
#                          programs in test/helpers built from the engine's
#                          sources with the sanitizers, with every warning an
#                          error
#   make test-tsan         the engine built with the thread sanitizer, which
#                          sh test/test.sh tsan runs
#   make analyze           run the static analyzer, failing on any report
#   make format            reformat the C sources; make format-check only reports
#   make clean             remove everything make built
#
# make and make test-build compile everything, every time they run, so a
# build is never older than its source. That matters because the scripts
# build an engine older than this Makefile or any .c or .h file under src/
# again (lib/engine.sh), comparing to the nanosecond, while this make compares
# whole seconds and could take a file saved in the same second as a build for
# built.

# Apple's tools by their system paths, not whichever clang a package manager
# puts first on PATH: the warning set and the formatting are checked against
# these.
CC = /usr/bin/clang
CLANG_FORMAT = /usr/bin/xcrun clang-format

# The oldest macOS the tool is built and tested on. Every compile and link
# builds for it, so a call to something newer than it is a compile-time
# warning. The engine makes no check of its own: apfs-dedupe.sh before a run
# and install-daily.sh before an install refuse an older release.
export MACOSX_DEPLOYMENT_TARGET = 15.0

# Every warning clang has, but for these, which are about something the code
# is not or does not do:
#   -Wno-padded                   padding, which almost every struct has; a
#                                 struct's fields are in the order it reads best
#   -Wno-declaration-after-statement, -Wno-pre-c11-compat
#                                 C before C17, which the engine is not written in
#   -Wno-implicit-void-ptr-cast, -Wno-c++-keyword, -Wno-jump-misses-init
#                                 C++, which it is not either
#   -Wno-nrvo                     a note that a returned struct is copied
#   -Wno-switch-default           a switch names every value of its enum, and
#                                 -Wswitch-enum reports one it leaves out, which
#                                 a default would hide
#   -Wno-allocator-wrappers       asks, of alloc_array by its name, for Apple's
#                                 typed-allocation annotation, which needs a
#                                 typed variant of each allocator
#   -Wno-poison-system-directories
#                                 Apple's clang names /usr/local/include in its
#                                 own search path, then warns that it does
#   -Wno-unknown-warning-option   an older clang, such as the macOS 15 runner's,
#                                 does not know some of these names
# With them, in every compile, -fstrict-flex-arrays=3: clang otherwise takes
# any array that ends a struct for one that may run past it, so
# _FORTIFY_SOURCE and the bounds sanitizer leave it unchecked. The engine has
# no flexible array member, so each such array is held to its declared size.
WARNINGS = -std=c17 -Weverything -Wno-padded -Wno-declaration-after-statement \
	-Wno-pre-c11-compat -Wno-implicit-void-ptr-cast -Wno-c++-keyword -Wno-jump-misses-init \
	-Wno-nrvo -Wno-switch-default -Wno-allocator-wrappers \
	-Wno-poison-system-directories -Wno-unknown-warning-option -fstrict-flex-arrays=3
# For the libraries in test/inject only, which start in a constructor, since
# that is how a library dyld inserts runs first.
INJECT_WARNINGS = -Wno-global-constructors
# Empty for a user's or a packager's build, so that a newer compiler with a new
# warning cannot stop an install.
WERROR =
# Against a memory fault that a name, a file's metadata or the report could
# steer, in a run that may be root's over every home folder: a stack canary in
# each function with a local array or a local whose address is taken, not
# only those with a large char array as by default, and locals zeroed where
# the compiler cannot see them set, so a read of one before it is set gets 0
# rather than what an earlier call left. _FORTIFY_SOURCE=2 and a
# position-independent executable are on by default.
RELEASE = -O2 -fstack-protector-strong -ftrivial-auto-var-init=zero
# The test build stops at the first report, so a sanitizer finding fails the
# test that caused it rather than scrolling past in its output. Beside the
# address and undefined-behaviour checks: an implicit conversion that changes
# a value, a NULL passed where a declaration says it never is, and an index
# past a local array. The integer group is left out: all it adds to those is
# checks on unsigned arithmetic, which is defined to wrap and which the code
# wraps on purpose (a hash, a negation, a count down past zero).
SANITIZE = -O1 -g -fno-omit-frame-pointer \
	-fsanitize=address,undefined,implicit-conversion,nullability,local-bounds \
	-fno-sanitize-recover=all
# A build of its own, since the thread sanitizer cannot be combined with the
# address sanitizer.
TSAN = -O1 -g -fno-omit-frame-pointer -fsanitize=thread

SOURCES = src/main.c src/cache_lock.c src/failure.c src/human.c src/json.c \
	src/machine.c src/memory.c src/quote.c src/report.c src/require_apfs.c src/utf8.c \
	src/apply.c src/dedupe.c src/inspect.c src/progress.c src/protect.c src/skips.c \
	src/work_dir.c src/writer_scan.c src/file_ops.c src/swap.c src/swaps.c \
	src/prefilter.c src/bulk.c src/exclude.c src/scopes.c src/walk.c src/pool.c
HEADERS = src/commands.h src/failure.h src/human.h src/json.h src/machine.h \
	src/memory.h src/path.h src/quote.h src/report.h src/utf8.h \
	src/dedupe.h src/inspect.h src/progress.h src/protect.h src/skips.h src/work_dir.h \
	src/writer_scan.h src/file_ops.h src/swap.h src/swaps.h \
	src/bulk.h src/exclude.h src/scopes.h src/walk.h src/pool.h
# What test/helpers/groups.c needs of the engine's sources.
READER = src/failure.c src/json.c src/memory.c src/quote.c src/report.c src/utf8.c
# What test/helpers/writers.c needs of them.
SCAN = src/failure.c src/file_ops.c src/memory.c src/quote.c src/utf8.c src/work_dir.c \
	src/writer_scan.c
# What test/helpers/fileops.c needs of them.
FILE_OPS = src/failure.c src/file_ops.c src/inspect.c src/memory.c src/protect.c src/quote.c \
	src/utf8.c

# The linker removes its output and writes a new file at the same name, so a
# run starting the engine meanwhile could find it absent or part-written: the
# build is linked in a directory of its own and renamed over the engine, which
# replaces it whole. It keeps the engine's file name there, since the linker
# signs the binary under its output's file name. The directory is in lib/, on
# the engine's volume for the rename, so a build as root leaves nothing
# root-owned in a user's checkout but the engine; mktemp makes it under a
# prefix of its own, and it is removed only if it was made.
#
# An engine is built from one state of the source or not at all: the run that
# started a build goes on to use it, and the installer copies it where there
# is no source to compare it with, so a build whose inputs changed while it
# compiled, as a pull can change them, is refused. Its inputs are the Makefile
# and SOURCES and HEADERS, every file of the checkout the compile reads,
# compared with the find lib/engine.sh compares them with.
all:
	stage=$$(mktemp -d lib/.engine-build.XXXXXX) || exit 1; \
		touch "$$stage/started" \
		&& $(CC) $(WARNINGS) $(WERROR) $(RELEASE) -o "$$stage/apfs-dedupe-engine" $(SOURCES) \
		&& changed=$$(/usr/bin/find Makefile $(SOURCES) $(HEADERS) -newer "$$stage/started") \
		&& if [ -n "$$changed" ]; then \
			echo "error: a source file changed while the engine was building; run again." >&2; \
			false; \
		fi \
		&& mv -f "$$stage/apfs-dedupe-engine" lib/apfs-dedupe-engine; \
		status=$$?; rm -rf "$$stage"; exit $$status

# The sanitizer build is never copied into lib/: it is slower, and its runtime
# takes options from the environment, so it is not a build to install.
test-build:
	mkdir -p build/sanitize build/test
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -o build/sanitize/apfs-dedupe-engine $(SOURCES)
	$(CC) $(WARNINGS) $(INJECT_WARNINGS) -Werror -dynamiclib -o build/test/statfs_eio.dylib \
		test/inject/statfs_eio.c
	for lib in clock files listing procs threads; do \
		$(CC) $(WARNINGS) $(INJECT_WARNINGS) -Werror -dynamiclib -o build/test/$$lib.dylib \
			test/inject/$$lib.c || exit 1; \
	done
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -Isrc -o build/test/groups test/helpers/groups.c $(READER)
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -Isrc -o build/test/writers test/helpers/writers.c \
		$(SCAN)
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -o build/test/writer test/helpers/writer.c
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -o build/test/stdfds test/helpers/stdfds.c
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -o build/test/lock test/helpers/lock.c
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -Isrc -o build/test/fileops test/helpers/fileops.c \
		$(FILE_OPS)
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -Isrc -o build/test/snapshot test/helpers/snapshot.c \
		src/inspect.c src/memory.c src/quote.c src/utf8.c
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -Isrc -o build/test/fs_probe test/helpers/fs_probe.c \
		src/bulk.c src/memory.c

test-tsan:
	mkdir -p build/tsan
	$(CC) $(WARNINGS) -Werror $(TSAN) -o build/tsan/apfs-dedupe-engine $(SOURCES)

# The static analyzer over the engine's sources, failing on any report. The
# checker left out flags every memcpy and fprintf for not being C11's Annex K
# function, which the macOS C library does not have.
analyze:
	$(CC) -std=c17 --analyze -Xclang -analyzer-output=text -Xclang -analyzer-werror \
		-Xanalyzer -analyzer-disable-checker=security.insecureAPI.DeprecatedOrUnsafeBufferHandling \
		$(SOURCES)

format:
	$(CLANG_FORMAT) -i $(SOURCES) $(HEADERS) test/inject/*.[ch] test/helpers/*.c

format-check:
	$(CLANG_FORMAT) --dry-run --Werror $(SOURCES) $(HEADERS) test/inject/*.[ch] test/helpers/*.c

clean:
	rm -rf build lib/apfs-dedupe-engine lib/.engine-build.*

.PHONY: all test-build test-tsan analyze format format-check clean
