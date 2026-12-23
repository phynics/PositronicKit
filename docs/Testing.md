# Testing PositronicKit

This guide defines the repository's test layers, the tagging taxonomy, the
determinism rules every suite follows, and the inner-loop commands. The
development environments and the full platform gates are covered in
[Development](Development.md); the module boundaries the tests respect are
covered in [Architecture](Architecture.md).

## Test targets

The runtime suites are split so the test graph respects the same dependency
boundaries as the source graph. `make verify-dependency-direction` enforces
this; a provider dependency reintroduced into the runtime target fails the
gate.

| Target | Holds | May depend on |
| --- | --- | --- |
| `PositronicKitTests` | Runtime suites only: Turns, Timelines, Workspaces, Agents, assembly, prompts, errors, policies, structured output, sidecar, streaming, tools, services, models, stories | `PositronicKit`, `PKContracts`, `PKUtilities`, `PKPrompt`, `PKTestSupport` |
| `PKProviderIntegrationTests` | Provider-touching suites: TurnEngine behavior, provider transport/initialization/failure/cancellation conformance, the capability matrix, request encoding, example stories | Everything the runtime target takes, plus the five provider adapters and `PositronicKitExamples` |
| `PKOpenAIProviderTests`, `PKOpenRouterProviderTests`, `PKOllamaProviderTests`, `PKAnthropicProviderTests`, `PKFoundationModelsProviderTests` | Per-adapter unit suites | Their adapter, contracts, utilities, support |
| `PKContractsTests`, `PKPromptTests`, `PKUtilitiesTests`, `PKObservableTests`, `PKAgentFilesTests`, `PKMCPTests`, `PKTestSupportTests` | Module unit suites | Their module plus support |

Shared doubles and fixtures (`TestRuntime`, `MockLLMService`, scripted
transports, `ManualClock`) live in `Tests/PKTestSupport`, which every test
target already depends on. Put a new shared helper there, not in a test
target, so both runtime targets can use it.

Large public domain values compared in `#expect` (`Message`, `TurnEvent`,
`TurnOutcome`) adopt Swift Testing's `CustomTestReflectable` in
`Tests/PKTestSupport/TestReflection.swift`. A failure then prints the fields
that identify the value instead of recursively expanding every stored
property. Keep these conformances in test support, never in the runtime
targets: the runtime must not depend on Swift Testing.

## Test layers

- **Contract.** Store, model, and protocol contracts, including the
  conformance suites under `Tests/PKTestSupport/Conformance` and the
  `*ContractTests` suites. A conformance suite must pass against every store
  implementation it covers. A downstream Timeline repository can run
  `TimelineRuntimeRepositoryConformanceSuite` with a fresh repository for each
  scenario. The suite checks request replay, tool-intent barriers, terminal
  outcomes, and quarantine release.
- **Unit.** Fast, deterministic single-type behavior, tagged `.unit` (see
  below). Pure functions, Codable shapes, policy validation, prompt assembly.
- **Story.** User-visible behavior told as stories under
  `Tests/PositronicKitTests/Stories/`, mechanism variants under
  `Tests/PositronicKitTests/InternalStories/`, and example stories under
  `Tests/PKProviderIntegrationTests/Stories/`. Stories import package products
  normally, exercising the same visibility downstream consumers get. Every
  story suite must be mapped by
  `Tests/PositronicKitTests/Stories/StoryCoverageIndex.swift`;
  `make verify-story-coverage` enforces the mapping.
- **Conformance.** Provider behavior contracts: stream decoding,
  initialization, HTTP failure, cancellation, and transport suites in the
  provider-integration target, plus the executable capability matrix
  (`Tests/PKProviderIntegrationTests/Services/LLM/Providers/ProviderCapabilityMatrixTests.swift`
  registered against `Tests/PKTestSupport/Fixtures/ProviderCapabilityMatrix.json`).
- **Gate.** The executable checks in `Scripts/` and their fixture tests in
  `Tests/Scripts/`. Gate scripts fail closed: a pattern that silently stops
  matching must read as a violation, never as success.

## Tags and the fast loop

The canonical tags are defined per runtime test target, in
`Tests/PositronicKitTests/Support/TestTags.swift` and
`Tests/PKProviderIntegrationTests/Support/TestTags.swift`, so both targets
share one vocabulary. (They cannot live in `PKTestSupport`: that module
deliberately uses `internal import Testing`, while tags must be visible to
their consumers. Keep the two definitions in sync.)

| Tag | Meaning |
| --- | --- |
| `.unit` | Fast, deterministic single-type contracts. This is the inner-loop subset. |
| `.integration` | Multi-component runtime behavior: Turns, Timelines, Workspaces, stores, stories, providers, examples. |
| `.slow` | Long-running stress and concurrency suites. |
| `.platformSpecific` | Behavior that differs by platform, such as conditional FoundationNetworking imports. |
| `.generative` | Bounded, seeded property suites for adversarial surfaces. Excluded from the fast loop and the default gate's critical path; run explicitly or on the nightly flake-detection job. |

Annotate every suite: `@Suite("Name", .tags(.unit))`, or a bare
`@Suite(.tags(.unit))` when the suite keeps its default name. Tags are
orthogonal to targets: a pure unit suite that must import a provider (for
example message-mapping conformance) lives in the provider-integration target
but still carries `.unit`.

Run the fast subset with:

```bash
make test-fast
```

`FAST_FILTER` overrides the generated name filter. The default is generated by
`Scripts/generate-test-fast-filter.py` from the taxonomy tags. The generator
selects per suite, not per file: a file holding one
`.unit` suite and one `.integration` suite contributes only the `.unit` suite,
and a helper type whose name happens to contain "Test" never reaches the
filter. Untagged module test targets are taken wholesale, because they carry no
taxonomy to select from. Both the generator and `test-fast` fail if the filter
comes out empty, rather than silently running the full suite or no tests. The Linux equivalent runs through
the repository-owned runner:

```bash
make agent-test FILTER='tag:unit'
```

The focused runner compiles test products with the repository's strict Swift flags before running
the selected tests. A filter that matches no tests fails. Warm scratch serializes writers to the
same worktree/toolchain cache; `AGENT_TEST_MODE=isolated` gives each invocation a unique scratch
directory so independent focused runs can proceed at the same time. Run-level logs and metadata are
unique even when invocations start together. See [Development.md](Development.md#focused-checks)
for compiler-job, concurrency, timeout, and resource-lock settings.

The full gates (`make verify` on macOS, `make agent-verify` on Linux) exercise
`make test-fast` before the complete test run and always run every suite. Every
runtime suite uses Swift Testing and carries a taxonomy tag; the last XCTest
classes were migrated in #196, so `swift test` no longer discovers any XCTest
case in this package.

## Determinism rules

- No live network and no live provider services. Provider suites use the
  scripted HTTP transport; OpenAI suites use `TestHTTPServer`.
- No wall-clock sleeps or polling. Advance the actor-owned `ManualClock`
  instead; cancellation suites use the shared fixture's event-driven
  termination signal.
- Filesystem access goes through a unique temporary directory per suite.
- Randomness is seeded or scripted; concurrency suites synchronize on events,
  not on timeouts, wherever the API allows it.

## Generative suites

Adversarial parser surfaces (streaming decoders, `PartialJSON` recovery, prompt token
budgeting, `PathSanitizer`) are tested generatively with a small in-repo generator in
`Tests/PKTestSupport/Generative/` (`SeededRNG`, `ChunkBoundaryGenerator`,
`AdversarialPathGenerator`) rather than a package dependency:

- Every generative suite runs bounded (`GenerativeConfig.defaultCaseCount` cases per
  corpus entry) and deterministic under a fixed default seed. `PK_GENERATIVE_SEED`
  overrides the seed for exploration; the effective seed is reported with every
  failure so a failure reproduces from the log alone.
- A discovered counterexample is committed to `GenerativeRegressionCorpus` as a
  regression fixture, not left to be rediscovered.
- Generative suites carry `.tags(.generative)` and never appear on the default gate's
  critical path: `Scripts/generate-test-fast-filter.py` excludes them from
  `make test-fast`, and the full gates run them only inside the complete `test` pass.
  Module targets (`PKContractsTests`, `PKPromptTests`, `PKUtilitiesTests`) define only
  the `.generative` tag locally; the canonical taxonomy still lives in the two runtime
  `TestTags.swift` files.

## Nightly flake detection

`.github/workflows/nightly-flake-detection.yml` runs on a schedule (plus manual
dispatch) — never on pull requests. It runs the full suite N times (default 5)
through `make detect-flakes-run ITERATIONS=…`, which applies the same
`$(SWIFT_BUILD_FLAGS)` (`-warnings-as-errors`) as the PR gate and records one xUnit
file per iteration via `swift test --xunit-output`. The job then runs
`Scripts/detect-flaky-tests.py --report iteration-*.xml`, which reports every test
that did not pass every run by name with the failing iteration count
(`make detect-flakes XUNIT_FILES='...'` runs the report locally, and
`make detect-flakes-run ITERATIONS=5` reproduces the loop). Each iteration
runs under its own `PK_GENERATIVE_SEED` (derived from the run ID) and echoes it, so the
nightly job explores generative cases beyond the fixed seed the PR gate pins while any
failure still reproduces from the log. A failing iteration does not stop the loop: all N
iterations always run, because a test that fails only sometimes is the signal being
collected.

The daily lane runs on Linux. A second schedule fires the same repetition weekly on
the `xcode-27` macOS runner, so the Apple-only paths (Foundation Models,
NaturalLanguage embeddings) get the flake signal the Linux lane cannot produce.
A `.serialized`
marker is kept only for a real ordering requirement (loopback-listener churn,
process-global protocol registration, wall-clock timing sensitivity, or contained
stress load); each remaining marker carries a comment stating that requirement.

SwiftPM 6.4 repeats individual test cases instead of the whole suite. To stress a
concurrency-heavy suite directly, use the repeat target:

```bash
make agent-test-repeat FILTER='AgentAuthorityCoordinatorTests' N=50
```

`N` maps to `--maximum-repetitions`, so each matching test case runs up to `N`
times. This complements the nightly whole-suite loop: the nightly job reports
flakes by name across iterations, while `agent-test-repeat` reproduces one suite
on demand.

## Live provider checks

The prompt-cache adapters have opt-in live suites that call a real provider and assert
the property the runtime depends on: a repeated stable prefix reports
`cachedTokens > 0`. They live next to the adapter fixtures:

- `Tests/PKAnthropicProviderTests/LivePromptCacheChecks.swift`
- `Tests/PKOpenAIProviderTests/LivePromptCacheChecks.swift`
- `Tests/PKOpenRouterProviderTests/LivePromptCacheChecks.swift`

Each suite is disabled unless both opt-ins are set, so the default gate and every fork
pull request stay network-free and deterministic. Run the matching Make target, which
refuses to start without both variables and applies the gate's `$(SWIFT_BUILD_FLAGS)`:

```bash
POSITRONICKIT_LIVE_TESTS=1 \
ANTHROPIC_API_KEY=… \
  make verify-live-anthropic-cache
```

`make verify-live-openai-cache` and `make verify-live-openrouter-cache` are the
counterparts for the other providers. `.github/workflows/nightly-live.yml` runs them
on a schedule (plus manual dispatch) only. It reads the secrets once in a `gating` job
and skips a provider's job when its key is absent, so a repository without keys runs
nothing. Every job is report-only (`continue-on-error: true`) and never gates a pull
request. The same workflow owns `make verify-openai-contract` (the recorded transport
contract, which needs no secret), the Nix flake build, and report-only downstream
builds of Gnostic and Yakamoz against this checkout via a local-path override. The
Yakamoz override also rewrites its exact `swift-json-schema` pin to match this checkout.

## iOS Simulator lane

`Scripts/run-ios-verify.sh` builds every library product `Package.swift` declares for
`generic/platform=iOS Simulator` (the product list comes from
`Scripts/list-library-products.swift`, not a hard-coded scheme list), then builds and
tests `PKObservableTests` on a booted simulator. `make verify-ios` runs it locally on
macOS, and the `ios-verify` CI job runs the same target, so a product added later is
covered on iOS without editing the script. An empty product list fails the gate rather
than reporting a green lane.

## File layout rules

- No `.swift` file sits directly in `Tests/PositronicKitTests/`. Put each
  suite in its domain subtree (`Turns/`, `Timelines/`, `Workspaces/`, `Agents/`,
  `Assembly/`, `Prompts/`, `Errors/`, `Policies/`, `StructuredOutput/`,
  `Sidecar/`, `Streaming/`, `Tools/`, `Services/`, `Models/`, `Stories/`,
  `InternalStories/`).
- No test filename contains a ticket identifier. Name files for the behavior
  they cover.
- `make verify-test-layout` enforces both rules via
  [check-test-layout.sh](../Scripts/check-test-layout.sh).

## Gate scripts

Every script in `Scripts/` is either wired into a Make gate (and CI through
it) or removed. `check-canonical-turn-api.sh` and the unused
`annotate-guardrail-exceptions.py` helper were removed for this reason;
`validate-docc.sh` runs inside `validate-docs.sh` on the macOS gate because
its later stages need an Apple toolchain. It also accepts `--stories-only`,
which runs the public-Stories import rule and stops before those stages, so
its fixture test can assert a real exit 0 on any platform rather than
whitelisting whichever tool is missing on the host. The flag runs the rule; it
does not skip it, and a violating tree still exits non-zero under it.

Every gate script has a fixture test in `Tests/Scripts/` that feeds it a
violating input and asserts a non-zero exit. Shell harnesses end in
`_test.sh`, Python harnesses in `_test.py`, and all of them run in
`make verify-agent-harness`, which both platform gates execute.

That coverage is itself gate-checked. `make verify-gate-script-coverage` runs
[check-gate-script-coverage.sh](../Scripts/check-gate-script-coverage.sh),
which fails when a script in `Scripts/` has no test under `Tests/Scripts/`,
when a test is not run by `verify-agent-harness`, or when the target names a
test file that no longer exists. So adding a gate script without its fixture
test breaks the build rather than depending on review to catch it.

Three scripts are wrappers rather than pattern-matching gates, and their tests
target the failure modes a wrapper actually has. `validate-docs.sh` and
`run-linux-coverage.sh` run under a `swift` shim on `PATH`, asserting that each
stage's non-zero exit propagates and that a missing or empty coverage report
stops before the normalizer. `list-library-products.swift` needs a toolchain to
interpret, so its test skips on hosts without one, the same way
`compile-doc-snippets.sh` does.

### Docs snippet gate

`Scripts/compile-doc-snippets.sh` extracts every ` ```swift ` block under `docs/`
and in `README.md` and type-checks it against the real modules. It writes each
block into the compile-only `DocSnippetConsumer` target — a wrapper that imports
the modules the guides use and binds placeholder identifiers from a generated
prelude — then runs one `swift build --target DocSnippetConsumer`. A stale
argument label, a removed symbol, or a wrong argument type in a guide or the
README fails `make verify-documentation` (and the standalone
`make verify-doc-snippets`).

Placeholder identifiers (`kit`, `myLanguageModel`, `myRuntimeRepository`, ...)
come from the prelude, so a guide or README snippet can stay short without
becoming uncompilable. Add a new placeholder to
`Scripts/generate-doc-snippets.py` when a guide or the README introduces one. A
block that is deliberately illustrative rather than compilable opts out with a
fence marker:

    ```swift skip

Skipped blocks still pass the cheap `swiftc -parse` syntax check. The marker is
greppable, so `grep -rn '```swift skip' docs/ README.md` lists every block outside
the type-check gate. Generated wrappers live under
`Tests/DocSnippetConsumer/Generated/` and the parse scratch under
`.build/doc-snippet-parse/`; neither is committed.
