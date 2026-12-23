# PositronicKit development

This guide covers contributor and agent setup. Application configuration belongs in
[Setup.md](Setup.md). Release procedure belongs in [Releasing.md](Releasing.md).

## Platform gates

Use native Swift/Xcode on macOS. The canonical macOS gate is `make verify`, which includes the
iOS Simulator lane. Run only the iOS lane with `make verify-ios`; it builds every library product
`Package.swift` declares for `generic/platform=iOS Simulator`, then builds and tests `PKObservable`
on an available iOS Simulator, so an Apple-platform-only availability regression cannot hide behind
the native macOS build. CI runs the same script in its `ios-verify` job.

Linux verification runs only through the repository-owned container runner, which accepts Podman
(preferred) or Docker:

```bash
make doctor
make agent-verify
make agent-test FILTER='MessageContentTests'
make linux-coverage
```

The runner owns image selection, rootless identity, checkout mounts, logs, and resource locks. It
reuses the Linux development image while its toolchain, architecture, and Dockerfile fingerprint
match. Focused test runs mount the source checkout read-only and write build products to their
dedicated SwiftPM scratch directory. Full gates mount the checkout writable because their generated
artifacts are part of the verification process. If a sandbox blocks the container runtime, rerun the
same Make target with container-runtime permission rather than composing a different container
command.

Podman is preferred when both runtimes are installed. Set
`CONTAINER_RUNTIME=/absolute/path/to/runtime` to pin one explicitly; `make doctor` reports which
runtime resolved.

## Supported Swift toolchains

`Package.swift` sets the consumer floor at Swift 6.4 (`swift-tools-version: 6.4`). Linux CI runs
the `make verify-linux-agent` contract on Swift 6.4.0 installed from swift.org. The macOS CI lane
runs `make verify-macos-ci` on the `xcode-27` runner image, whose bundled Xcode 27 toolchain is
Swift 6.4 and whose Testing library declares `CustomTestReflectable`; the Xcode 26 SDK on
`macos-latest` ships Testing 6.3 without it. That lane runs the Apple-platform gates and the
public-consumer fixture; the platform-neutral gates (lint, doc snippets, and release-mode consumer
builds) also run on Linux, so the two lanes together cover `make verify`, which remains the full
local macOS gate. A preflight job runs
`make verify-static`, the gates that need no Swift toolchain, before either lane starts.
`make doctor` reports the required toolchain.

## Nix dev shell

[`flake.nix`](../flake.nix) plus the pinned [`flake.lock`](../flake.lock) are a supported second
development path next to the container. On Linux the flake fetches the official swift.org 6.4.0
toolchain, patches it with `autoPatchelfHook`, and exposes `swift`, `swiftc`, `sourcekit-lsp`,
Python 3, Make, and Git. On macOS it uses Xcode's toolchain, matching the `xcode-27` CI lane, and
fails the shell when `xcrun swift --version` is not 6.4.x.

```bash
nix develop                        # enter the dev shell
nix develop -c make doctor         # validate the toolchain and its patched libraries
nix develop -c make verify-products
nix develop -c swift test --build-system native --filter MessageContentTests
```

On Linux the shell exports `SWIFT_BUILD_FLAGS` with `--build-system native`, so Make targets need no
extra option. Pass that option to a direct `swift build` or `swift test`: the default engine, Swift
Build, does not accept the flake's sysroot.

Inside the shell, `make doctor` reports the Nix backend and validates the toolchain instead of
requiring a container runtime. The container stays canonical for CI and `make agent-verify`;
the flake is the supported path for a contributor without Podman or Docker. The `nix-verify-products`
job in `.github/workflows/nightly-live.yml` runs `nix develop -c make verify-products` nightly so
the flake cannot rot. Refresh the pinned toolchain with
`Scripts/update-flake-swift.sh <version>`, which rewrites the swift.org URLs and their SHA-256
hashes in `flake.nix`.

## Linux image and prerequisites

The development image supplies Swift 6.4.0 and Python 3 for the documentation catalog gates on
Ubuntu 24.04. Its base image is `swift:6.4.0-noble`:

```bash
make linux-image   # Build the Swift 6.4.0 image
make agent-verify  # Run the full gate in the Swift 6.4.0 image
```

The image uses the `swift:6.4.0-noble` base and the `positronickit-linux-dev-6.4.0` tag. Build or
refresh it with `make linux-image`. Compile in it with `make linux-build`.

The supported lane uses one Swift 6.4.0 build state; remove `.build` after changing build options
or dependencies so stale modules cannot survive a rebuild.

The supported toolchain is the version declared by `swift-tools-version` in `Package.swift`, which
`make doctor` reads. CI keeps one lane per platform at that version, and
[ADR 0011](adr/0011-swift-6-4-toolchain-floor.md) governs when the floor moves and why guarded
`#if compiler` fallbacks are not used.

## Public API baselines

The `api/` public-symbol baselines are keyed by release and platform and are generated with the
supported Swift 6.4 toolchain. On `main`, `make verify-public-api` compares against
`api/next-public-api-<platform>.json`, the unreleased Next baseline, and
`make update-public-api-baseline` records an intentional change in that file. A release freezes the
Next graph as `api/<major>.<minor>-public-api-<platform>.json` with
`python3 Scripts/promote-public-api-baselines.py --to <version>`; those release-named files are
immutable and `make verify-public-api-immutability` fails when one no longer matches its tag.

The macOS baseline must be generated on macOS; a Linux host cannot extract the Apple-only symbol
graph. When `make verify-public-api` fails in the macOS CI lane, that lane regenerates the Next
baseline and publishes it as the `macos-public-api-baseline` artifact. A Linux contributor retrieves
the exact file macOS would produce instead of hand-editing the baseline:

```bash
gh run download <run-id> -n macos-public-api-baseline
cp macos-public-api-baseline/next-public-api-macos.json api/
```

The macOS lane publishes the artifact only when `make verify-public-api` is the failing step.
Another macOS gate failure publishes no baseline. The workflow keeps
`permissions: contents: read` and never pushes a commit, so the contributor reviews and commits
the downloaded file.

The separate-package public-consumer check is part of `verify-public-consumers` on both platform
gates. It compiles an exhaustive `TurnOutcome` switch to confirm the Swift 6 `@unknown default`
requirement and runs the resulting executable.

## Focused checks

Use `make agent-test FILTER='…'` for a focused Linux test. The test layers,
tagging taxonomy, determinism rules, and the `make test-fast` inner loop are
defined in [Testing.md](Testing.md).

Focused runs default to warm scratch: each worktree and Swift toolchain has its own stable scratch
directory, and runs using that directory serialize through its resource lock. Use isolated scratch
when focused runs must execute together:

```bash
make agent-test FILTER='MessageContentTests'
make agent-test AGENT_TEST_MODE=isolated FILTER='MessageContentTests'
make agent-test-repeat AGENT_TEST_MODE=isolated FILTER='AgentAuthorityCoordinatorTests' N=5
```

Each invocation has a unique execution ID, log, and metadata file under `.build/agent-logs/` and
`.build/agent-metadata/`. Metadata records image setup, lock wait, compile and test times, total
runtime, sampled peak container memory, toolchain, scratch path, and exit status. Memory is marked
unavailable if the selected runtime cannot report it. `AGENT_SWIFT_JOBS` defaults to `1` to limit
compiler pressure; `AGENT_MAX_CONCURRENT_RUNS` defaults to `3`; `AGENT_RUN_TIMEOUT` defaults to
`7200` seconds; `AGENT_IMAGE_BUILD_TIMEOUT` defaults to `1200` seconds;
`AGENT_LOCK_TIMEOUT` defaults to `7200` seconds; and `AGENT_MEMORY_SAMPLE_INTERVAL` defaults to
`2` seconds between retries when container stats are not yet available. Override these Make
variables to adjust the host budget. Use
`AGENT_RESOURCE_LOCK=/path/to/resource.lock` when multiple worktrees or selected suites share a
writable fixture. Do not disable a lock while a run uses shared writable state. Warm mode preserves
incremental SwiftPM builds; isolated mode does not reuse another run's scratch.

Provider conformance tests use the package-scoped `ScriptedProviderHTTPTransport` for Anthropic,
OpenRouter, Ollama, and runtime transport checks. OpenAI tests use `TestHTTPServer`. Foundation
Models tests use a scripted session. Run the provider suites with:

```bash
make agent-test FILTER='StreamDecodingConformanceTests|ProviderCancellationConformanceTests'
```

The executable provider capability matrix runs with:

```bash
make agent-test FILTER='ProviderCapabilityMatrixTests'
```

`make verify-documentation` validates documentation currency, the machine-readable matrix, its published table, malformed
input handling, and registration of every executable case.

These fixtures are internal to the package. Downstream tests should use public provider APIs or
`TestHTTPServer`, not the provider injection seams.

The shared fixture records requests and exposes an event-driven termination signal, so cancellation
tests do not depend on sleeps, polling, or live provider services.

## Linux coverage reports

Run `make linux-coverage` in the pinned Linux environment to execute the tests with
`--enable-code-coverage` and write the reports to `.build/linux-coverage/`.

The target writes the raw `llvm-cov` JSON, a normalized summary for `PositronicKit`,
`PKContracts`, `PKPrompt`, `PKUtilities`, and `PKObservable`, and a platform-asymmetry report.
Provider targets, `PKTestSupport`, executables, and test targets are excluded. Swift Build creates
one test runner per test target and exports each runner's coverage to the same file, so the target
re-exports the merged profile across every test product bundle in one `llvm-cov` invocation. Without
that merge, a module linked into a single test product, such as `PKObservable`, would be dropped.

This milestone reports Linux coverage only. It does not set floors, compare changed lines,
commit a baseline, or enforce macOS parity. A follow-up issue owns those decisions.

## Target boundaries

`PKContracts` owns runtime-neutral provider, tool, structured-output, and diagnostic
contracts. Providers depend on it without importing `PositronicKit`. Runtime dependencies stay
inward: `PKContracts` imports no project target. `make verify-dependency-direction` enforces this
boundary.
