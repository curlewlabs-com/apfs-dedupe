# Builds the engine, lib/apfs-dedupe-engine, which apfs-dedupe.sh and
# install-daily.sh run, with Apple's clang and nothing but the system libraries.
#
#   make               the engine, with every warning an error
#   make test-build    what test/test.sh runs: the engine built with the address
#                      and undefined-behaviour sanitizers, and the libraries in
#                      test/inject that make its system calls fail
#   make format        reformat the C sources; make format-check only reports
#   make clean         remove everything make built
#
# Every target compiles all of the sources in one command. The engine is small
# enough that this takes about a second, and it leaves no object files or
# header dependencies to keep track of.

# Apple's tools by their system paths, not whichever clang a package manager
# puts first on PATH: the warning set and the formatting are checked against
# these.
CC = /usr/bin/clang
CLANG_FORMAT = /usr/bin/xcrun clang-format

CFLAGS = -std=c17 -Wall -Wextra -Wpedantic -Wconversion -Wshadow \
	-Wstrict-prototypes -Wmissing-prototypes -Wvla -Wformat=2 -Werror
RELEASE = -O2
# The test build stops at the first report, so a sanitizer finding fails the
# test that caused it rather than scrolling past in its output.
SANITIZE = -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined \
	-fno-sanitize-recover=all

SOURCES = src/main.c src/quote.c src/require_apfs.c
HEADERS = src/commands.h src/quote.h
INJECT = build/test/statfs_eio.dylib

all: lib/apfs-dedupe-engine

lib/apfs-dedupe-engine: $(SOURCES) $(HEADERS)
	$(CC) $(CFLAGS) $(RELEASE) -o $@ $(SOURCES)

# Never copied into lib/: a sanitizer build is slower, and its runtime takes
# options from the environment, so it is not a build to install.
build/sanitize/apfs-dedupe-engine: $(SOURCES) $(HEADERS)
	mkdir -p build/sanitize
	$(CC) $(CFLAGS) $(SANITIZE) -o $@ $(SOURCES)

build/test/%.dylib: test/inject/%.c
	mkdir -p build/test
	$(CC) $(CFLAGS) -dynamiclib -o $@ $<

test-build: build/sanitize/apfs-dedupe-engine $(INJECT)

format:
	$(CLANG_FORMAT) -i $(SOURCES) $(HEADERS) test/inject/*.c

format-check:
	$(CLANG_FORMAT) --dry-run --Werror $(SOURCES) $(HEADERS) test/inject/*.c

clean:
	rm -rf build lib/apfs-dedupe-engine

.PHONY: all test-build format format-check clean
