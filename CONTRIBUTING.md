# Contributing

Thanks for your interest in improving `apfs-dedupe`. It is a focused tool, so the
bar for a change is "does this make safe, correct APFS deduplication better" -
bug fixes, safety hardening, and clearer docs are all welcome.

## Before a large change

Open an issue describing the problem first. The apply path carries a lot of
load-bearing safety invariants, including fd-anchored swaps and content
re-verification against a frozen clone. The
[architecture guide](docs/architecture.md#concurrent-writers) describes the
settlement checks and their limits, so a short discussion up front saves rework.

## Running the checks

These are the checks CI runs on every push and PR that are this repository's
own (see the README "Development" section):

```sh
make WERROR=-Werror                          # the engine, with every compiler warning an error
make format-check                            # the C sources against .clang-format
make analyze                                 # clang's static analyzer; any report fails it
sh test/test.sh                              # integration tests - macOS 15+, real clonefile + fclones
sh test/test.sh release                      # the same, on the -O2 engine users run
sh test/test.sh tsan                         # the pool's tests, on a thread-sanitizer engine
```

`make format` rewrites the C sources in the style `.clang-format` sets, with
the `clang-format` Apple's developer tools ship. `test/test.sh` builds its own
engine with the address and undefined-behaviour sanitizers and runs that one,
with `release` the engine in `lib/`, or with `tsan` the pool's tests on an
engine built with the thread sanitizer;
[the architecture guide](docs/architecture.md#the-engine-and-how-it-is-built)
says how. A test that needs a system call to fail adds a library under
`test/inject/` rather than anything in the engine; see
[How the tests make a system call fail](docs/architecture.md#how-the-tests-make-a-system-call-fail).

CI also runs the checks every Curlew Labs repository shares
([ci-baseline](https://github.com/curlewlabs-com/ci-baseline)), among them
shellcheck, shfmt and prettier, with shfmt reading `.editorconfig`.

`test/test.sh` also runs each `test/test_*.sh` script beside it, by name, so a
new one is added there; each script's header says what it covers. The
integration test needs **macOS 15+**
(the oldest release the apply runs on; it exercises real `clonefile`),
`fclones` on `PATH`
(`brew install fclones`), and Apple's Command Line Tools
(`xcode-select --install`).

## Conventions

- **Tests ship with the change.** A bug fix or feature includes a test that
  covers it in the same pull request. CI runs the integration suite on macOS, so
  you do not need a Mac to have your change verified - but you do need to add the
  test.
- **Pin dependencies exactly.** A GitHub Action is pinned to its release's
  commit SHA with the version beside it, since a tag can be moved, and tools
  are pinned to exact versions, so a resolver cannot silently move them.
  Match that when adding any. That includes the Rust release CI builds
  `fclones` with, and `fclones` itself
  (`cargo install fclones --version <version> --locked`). Renovate proposes
  updates to these pins; the `# renovate:` comment above an inline pin tells
  it what the literal is, so a new inline pin needs one.
- **Comments explain _why_, not _what_.**
- **File operations stay fd-anchored.** A swap reaches the duplicate and its
  clone by name in their directories' descriptors, and the canonical by the
  descriptor of its one open, never by a path resolved again
  (`src/file_ops.h`); keep new file handling within that.
- **Safe by default stays the default.** Dry-run is the default; cloning or
  replacing any file stays gated behind `--apply` and the existing safety
  checks. `fclones`' hash cache is the tool's working state: any run writes it
  and clears it past 4 GiB, wherever it lies, unless `--no-cache`.
- **Keep tracked text ASCII.** Use plain hyphens, `->`, and words instead of
  Unicode punctuation or decorative symbols.

## Submitting

Keep each pull request focused on one change, make sure the checks above pass,
and describe the _why_ in the PR body. CI must be green before merge.

## Releasing

A patch or minor release needs no approval: whoever cuts it follows the steps
below in order, on a `main` commit whose required checks have passed. A major
version, a 1.0, or a minor before 1.0 that changes an interface consumers use
needs the maintainer's explicit approval before its tag is pushed.

Releases use fixed `vMAJOR.MINOR.PATCH` tags. The repository blocks updates and
deletions of those tags, and publishing the GitHub Release makes its tag and
release assets immutable. After merging the release commit to `main`, create
and push the version tag, then publish that same tag with `gh release create`.
Do not create a moving version alias unless the release contract is explicitly
expanded to support one.

## License

By submitting a contribution for inclusion in this project, you agree that it
is licensed under the MIT and Apache-2.0 licenses, as the README's License
section describes, without any additional terms or conditions.
