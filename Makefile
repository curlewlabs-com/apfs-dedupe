# Builds the engine, lib/apfs-dedupe-engine, which apfs-dedupe.sh and
# install-daily.sh run, with Apple's clang and nothing but the system libraries.
#
#   make                   the engine; warnings are shown but do not stop it
#   make WERROR=-Werror    the same, with every warning an error, as CI builds it
#   make test-build        what test/test.sh runs: the engine built with the
#                          address and undefined-behaviour sanitizers, the
#                          libraries in test/inject that make its system calls
#                          fail or act at a moment a test chooses, and the programs in test/helpers built from
#                          the engine's sources with the sanitizers, with every
#                          warning an error
#   make test-tsan         the engine built with the thread sanitizer, which
#                          sh test/test.sh tsan runs
#   make format            reformat the C sources; make format-check only reports
#   make clean             remove everything make built
#
# make and make test-build compile everything, every time they run, so a
# build is never older than its source. That matters because the scripts
# refuse an engine older than this Makefile or any .c or .h file under src/,
# comparing to the nanosecond, while this make compares whole seconds and could
# take a file saved in the same second as a build for built.

# Apple's tools by their system paths, not whichever clang a package manager
# puts first on PATH: the warning set and the formatting are checked against
# these.
CC = /usr/bin/clang
CLANG_FORMAT = /usr/bin/xcrun clang-format

WARNINGS = -std=c17 -Wall -Wextra -Wpedantic -Wconversion -Wshadow \
	-Wstrict-prototypes -Wmissing-prototypes -Wvla -Wformat=2
# Empty for a user's or a packager's build, so that a newer compiler with a new
# warning cannot stop an install.
WERROR =
RELEASE = -O2
# The test build stops at the first report, so a sanitizer finding fails the
# test that caused it rather than scrolling past in its output.
SANITIZE = -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined \
	-fno-sanitize-recover=all
# A build of its own, since the thread sanitizer cannot be combined with the
# address sanitizer.
TSAN = -O1 -g -fno-omit-frame-pointer -fsanitize=thread

SOURCES = src/main.c src/cache_lock.c src/errno_name.c src/failure.c src/human.c src/json.c \
	src/machine.c src/memory.c src/quote.c src/report.c src/require_apfs.c src/utf8.c \
	src/apply.c src/dedupe.c src/inspect.c src/progress.c src/protect.c src/skips.c \
	src/work_dir.c src/writer_scan.c src/file_ops.c src/swap.c src/swaps.c \
	src/prefilter.c src/bulk.c src/exclude.c src/scopes.c src/walk.c src/pool.c
HEADERS = src/commands.h src/errno_name.h src/failure.h src/human.h src/json.h src/machine.h \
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

all:
	$(CC) $(WARNINGS) $(WERROR) $(RELEASE) -o lib/apfs-dedupe-engine $(SOURCES)

# The sanitizer build is never copied into lib/: it is slower, and its runtime
# takes options from the environment, so it is not a build to install.
test-build:
	mkdir -p build/sanitize build/test
	$(CC) $(WARNINGS) -Werror $(SANITIZE) -o build/sanitize/apfs-dedupe-engine $(SOURCES)
	$(CC) $(WARNINGS) -Werror -dynamiclib -o build/test/statfs_eio.dylib test/inject/statfs_eio.c
	for lib in clock files listing procs sysctl threads; do \
		$(CC) $(WARNINGS) -Werror -dynamiclib -o build/test/$$lib.dylib test/inject/$$lib.c || exit 1; \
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

format:
	$(CLANG_FORMAT) -i $(SOURCES) $(HEADERS) test/inject/*.[ch] test/helpers/*.c

format-check:
	$(CLANG_FORMAT) --dry-run --Werror $(SOURCES) $(HEADERS) test/inject/*.[ch] test/helpers/*.c

clean:
	rm -rf build lib/apfs-dedupe-engine

.PHONY: all test-build test-tsan format format-check clean
