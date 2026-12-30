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
sh test/test.sh                              # integration tests - macOS 15+, real clonefile + fclones
sh test/test.sh release                      # the same, on the -O2 engine users run
pip install -r requirements-dev.txt && mypy  # strict type check of lib/
```

`make format` rewrites the C sources in the style `.clang-format` sets, with
the `clang-format` Apple's developer tools ship. `test/test.sh` builds its own
engine with the address and undefined-behaviour sanitizers and runs that one,
or with `release` the engine in `lib/`;
[the architecture guide](docs/architecture.md#the-engine-and-how-it-is-built)
says how. A test that needs a system call to fail adds a library under
`test/inject/` rather than anything in the engine; see
[How the tests make a system call fail](docs/architecture.md#how-the-tests-make-a-system-call-fail).

CI also runs the checks every Curlew Labs repository shares
([ci-baseline](https://github.com/curlewlabs-com/ci-baseline)), among them
shellcheck, shfmt, ruff, prettier and strict pyright, under this repository's `pyproject.toml`
and `.editorconfig`.

`test/test.sh` also runs `test/test_concurrent_writers.py`, which races the apply
against real writers, `test/test_inspect.py`, which covers the threaded
inspection, `test/test_prefilter.py`, which covers the clone-id prefilter, and
`test/test_report.sh`, which covers how the engine's reader takes `fclones`'
report and the prefilter's shared file, `test/test_apply.sh`, which checks
the engine's dry-run against `lib/apply.py`, `test/test_apply_start.sh`,
which covers the checks the engine's apply makes before its first swap,
`test/test_file_ops.sh`, which covers the file operations a swap is made of,
`test/test_apply_paired.sh`, which applies the engine and `lib/apply.py` to
two identical trees and compares what each prints and leaves, and
`test/test_apply_swap.sh`, which covers the engine's swaps with a call
failing at each step, writers arriving at each moment, scans that cannot be
relied on, and the bounds of a batch.
The integration test needs **macOS 15+** (it exercises real `clonefile` /
`CLONE_NOFOLLOW_ANY`), `fclones` on `PATH` (`brew install fclones`), Python
3.12 or newer as `python3` (`brew install python`), and Apple's Command Line
Tools (`xcode-select --install`). The type checks run anywhere.

## Conventions

- **Tests ship with the change.** A bug fix or feature includes a test that
  covers it in the same pull request. CI runs the integration suite on macOS, so
  you do not need a Mac to have your change verified - but you do need to add the
  test.
- **Pin dependencies exactly.** A GitHub Action is pinned to its release's
  commit SHA with the version beside it, since a tag can be moved, and tools
  are pinned to exact versions (`requirements-dev.txt`), so a
  resolver cannot silently move them. Match that when adding any. That
  includes the Rust release CI builds `fclones` with, and `fclones` itself
  (`cargo install fclones --version <version> --locked`). Renovate proposes
  updates to these pins; the `# renovate:` comment above an inline pin tells
  it what the literal is, so a new inline pin needs one.
- **Comments explain _why_, not _what_.** `lib/apply.py` brands path strings as
  `FullPath` vs `Basename` (`NewType`s that mypy and pyright enforce in strict
  mode) so a
  directory-relative component cannot be passed where a resolvable path belongs;
  keep new path handling within that scheme.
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
