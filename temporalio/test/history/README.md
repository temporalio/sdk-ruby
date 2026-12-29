# Ruby test history corpus

This test-only infrastructure exports histories from explicitly selected passing
Minitest tests and replays their **original committed workflow implementations**
against the SDK under test. Normal test runs do not install capture hooks.

## Required fresh-history PR gate

From `temporalio/`, after `bundle exec rake compile`, with committed sources:

```sh
bundle exec ruby -Ilib test/history/fresh.rb ../build/history-corpus/pr-fresh
```

The work directory must not exist. This is the same `HistoryCorpus::Fresh.run`
capture and strict pre-dedup replay used by release collection. Both paths use
`HistoryTests::Selection` and every available `history_test` declaration, including
fiber parameter instances. The PR path loads the checkout Ruby SDK and its built
bridge; release collection loads the verified installed gem. Both verify the actual
native runtime and preserve every fresh variant until strict replay completes.
Checkout revision and released SDK revision remain separate identities.
Both use the release preflight's tracked-file clean-HEAD check; the existing scoped
source-archive check also rejects untracked test/configuration files. Untracked
installed dependencies and build products outside those source inputs are allowed.

Each selected test must run and pass without skips. Its capture report must match
the exact set of retained histories. Empty captures, missing/duplicate reports,
missing expected producers, changed runtime identity and incomplete/failed replay
fail the gate. A test that cannot guarantee a completed workflow task must explicitly
declare `produces_history: false, reason: '...'` beside its `history_test`; it still
runs, and any durable histories it produces are strictly replayed. Reasons explain
the test's behavior, not a replay failure. New tests default to requiring histories.

CI builds the PR checkout in a dedicated read-only, fork-safe job and requires
that job's result to be `success` in Required PR Checks, including when the job is
skipped or cancelled. Fresh replay uses no corpus/comparator pin, credentials,
publication, deduplication or artifact upload. Raw histories, sidecars and logs stay
in the local ignored work directory. Pinned historical replay remains a separate
required job; passing fresh replay does not bypass its approval gate.

## Local collection

From `temporalio/`, with the normal development dependencies and bridge built:

```sh
bundle exec rake test TESTOPTS="--export-histories=$PWD/../build/history-corpus/fresh"
# Or:
TEMPORAL_TEST_HISTORY_DIR="$PWD/../build/history-corpus/fresh" bundle exec rake test
```

Commit test sources and configuration first. Collection refuses dirty tests,
including untracked files. SDK implementation changes are allowed.
`--export-histories=...` takes precedence over `TEMPORAL_TEST_HISTORY_DIR`.
Only test methods explicitly enrolled with `history_test` contribute cases.
Factories are test-owned zero-argument class methods returning a `WorkflowReplayer`;
register every possible child and successor workflow and reproduce all converters,
codecs, interceptors, executors and workflow failure settings.
Configuration belongs to the declaring test suite, not a harness profile registry.

Capture observes successful start, signal-with-start, reset and multi-operation
start RPCs, including RPCs from test background threads. It fetches complete
paginated histories, follows children (with their namespaces), and follows
continue-as-new, retry and cron successor runs. It never waits for an abandoned
execution to complete. Open histories are valid replay prefixes. Executions without
a completed workflow task are counted and omitted.

Setup, body and teardown must all pass. A skipped or failed test publishes nothing.
Per-test environments are snapshotted before shutdown; the suite's shared server
stays available through collection. Collection errors fail the test.

Only servers created through `WorkflowEnvironment.start_local` are accepted.
External targets, Cloud/envconfig mode, TLS/API-key connections and time-skipping
environments cannot contribute histories. No cloud credentials, S3 or GCS are
required. Concurrent Minitest test bodies within one process are unsupported;
separate producers can write immutable case directories concurrently.
Each process writes its own `export-report-VERSION-PID.json`.

## Released producers

Never substitute current workflow bodies or a current native bridge for an older
producer. Use a verified platform release gem in a workspace-local `GEM_HOME`,
with that release's original tests. `prepare_release.rb` creates a local commit
whose parent is the release commit and changes only collection plumbing and the
test-helper require. It archives the sources within the workspace; it does not
create another editable Git checkout, change Core, or create a Git bundle.

From the repository root:

```sh
# First download and verify the platform gem's SHA-256 against RubyGems metadata,
# then install it into build/history-corpus/gems (never a global GEM_HOME).
GEM_HOME="$PWD/build/history-corpus/gems" gem install --local \
  build/history-corpus/packages/temporalio-VERSION-PLATFORM.gem --no-document

ruby temporalio/test/history/prepare_release.rb vVERSION \
  build/history-corpus/sources/VERSION

GEM_HOME="$PWD/build/history-corpus/gems" \
TEMPORAL_TEST_HISTORY_DIR="$PWD/build/history-corpus/fresh" \
ruby temporalio/test/history/release_test.rb VERSION \
  build/history-corpus/sources/VERSION --history-only
```

The launcher activates the exact gem version and checks Ruby/native module paths.
It never adds historical SDK `lib/` to the load path. Base64 is preloaded because
the original test codec assumes the full suite has loaded it.
`--history-only` selects available original test methods with declared recipes;
otherwise ordinary Minitest options can select a subset.
For the maximum declared selection without repeating the large fan-out test, use
one launcher invocation with:

```sh
ruby temporalio/test/history/release_test.rb VERSION SOURCE_DIRECTORY \
  --history-only '--exclude=/\AWorkerWorkflowChildTest#test_many_children(?:_in_fiber)?\z/'
```

Set the workspace-local `GEM_HOME` and capture destination as above. For a focused
addition-only run, pass an anchored Minitest `--name=/.../` pattern instead of
`--history-only`. Use a new source-archive destination when collection plumbing
changes; do not overlay an older archived source snapshot.
Source archives are verified against their full Git commit before capture.
The source commit, SDK release commit, package checksum and actual runtime paths
are distinct provenance fields. Fetch/save all recorded source commits before
moving the corpus to another checkout. Local `history-corpus-source/*` branches
keep these objects reachable. Plain `source.tar` archives and `source.json`
metadata are also retained for reproducibility; they are not Git bundles.

## Replay and publication

From `temporalio/`:

```sh
bundle exec ruby test/history/replay.rb ../build/history-corpus/fresh
# Optional second argument: another SDK Git repository containing source commits.

# Producing-version diagnosis with workspace-installed gems:
GEM_HOME="$PWD/../build/history-corpus/gems" \
TEMPORAL_HISTORY_REPLAY_SDK_VERSION=VERSION \
ruby test/history/replay.rb ../build/history-corpus/fresh/VERSION
```

Replay needs no server. It extracts committed tests, not historical SDK libraries,
and uses a separate Ruby process for each source/factory session. Source extraction
is shared by a commit's sessions. Historical test autorun is disabled. A factory's
histories share one replay worker. Every case is attempted;
load/configuration/session failures and nondeterminism fail the command.
There is no expected-failure whitelist. Empty corpora fail validation.
Each session worker has a 180-second deadline, including shutdown. Override it
with `TEMPORAL_HISTORY_REPLAY_TIMEOUT_SECONDS` when diagnosing large groups.
A timeout fails validation and the runner continues with other source groups;
it is not an accepted replay failure. Set `TEMPORAL_HISTORY_REPLAY_REPORT` to a
JSON output path for per-session status and case lists. A failed session makes
all of its cases ineligible for strict publication even if individual replay
calls returned before a shutdown failure.
Only replay trusted corpora: factories execute committed Ruby code.
Historical test dependencies must exist in the replay environment.

The format is `<sdk-version>/<recipe-digest>/<case-digest>/` containing
`manifest.json` and unchanged `history.json`. Ruby schema version 1 records test
identity, factory, source revision, runtime identity, namespace, concrete workflow
and run IDs, workflow type, closed/open status and the history checksum.
It is a Ruby-specific schema, not the Python manifest schema. The case digest is
the original history SHA-256 for ordinary histories; storage-backed cases also
bind the exact archived payload index.

Capture retains fresh variants until replay; it only coalesces byte-identical
histories for the same recipe. To produce a nonmutating publication plan:

```sh
bundle exec ruby test/history/dedup.rb ../build/history-corpus/fresh \
  ../build/history-corpus/core-deduplication.json \
  --core-history /absolute/path/to/prebuilt/core-history \
  --receipts ../build/history-corpus/validation/eligibility.json
ruby test/history/report.rb ../build/history-corpus/fresh \
  ../build/history-corpus/coverage.json
```

Publication uses the shared, independently built Core `core-history` executable.
Its `fingerprint HISTORY.json ...` command returns one JSONL row per input path,
containing either `fingerprint` or `error`. Ruby does not implement history
normalization and never builds, downloads or substitutes a comparator. Invocation
uses argument arrays, including executable paths containing spaces, and bounded
batches. The plan records the executable SHA-256; results are not cached across
binary revisions. CLI errors, malformed/missing rows or a changed executable
retain affected cases as unresolved.

Ruby additionally requires the same factory/workflow type/environment and an
identical **complete test/configuration source snapshot**. Different source
snapshots remain unproven and retained, rather than interpreting dynamic Ruby.
Only cases listed in explicit clean producing/current replay receipts can enter
the plan. Receipts must bind the exact history and manifest checksums, source
revision and test ID; other raw cases are reported as excluded from the plan,
not removed. For baseline comparisons, add `--against DIRECTORY` and
`--against-receipts JSON`. Both inputs must have strict replay receipts.

The shared Core normalization policy is a publication coverage comparison, not a
proof of semantic equivalence for workflows that observe normalized values.
Saved histories are never rewritten or pruned. Review normalization changes in
the shared comparator, not in Ruby-specific forks.
The plan changes neither fresh cases nor the baseline. Corpus publication and
approved snapshot pinning are separate, reviewed operations.

## Coverage boundaries

### Pinned corpus CI

The independent `history-replay` job builds the SDK checkout and replays only
the trusted `temporalio/sdk-history-corpus` revision in
`.github/history-corpus.json`. It does not start a server or export histories.
An empty or moving pin fails closed. First import the reviewed Ruby corpus and
publish its exact recorded SDK source refs, then fill the immutable corpus SHA;
the SDK CI change cannot become green before that sequencing is complete.

From `temporalio/`, the local equivalent after `bundle install` and
`bundle exec rake compile` is:

```sh
ruby test/history/approved.rb check /path/to/trusted-corpus/ruby
ruby test/history/approved.rb fetch-sources /path/to/trusted-corpus/ruby
TEMPORAL_HISTORY_REPLAY_STRICT=1 \
  bundle exec ruby -Ilib test/history/replay.rb /path/to/trusted-corpus/ruby
```

The checker verifies the exact indexed case set, histories, sidecars, checksums,
producer release and source commits. It accepts the initial single-cohort
schema 1 and the append-only multi-cohort schema 2. Every cohort has an exact
case count and SDK release revision; every source entry identifies its release.
Unindexed cases in other version directories, symlinks and missing sidecars fail.
Fetching uses only recorded history-source branch refs or stable release tag
refs in the fixed SDK repository. It rejects moved refs and requires either the
release commit itself or a collection-only commit directly descending from it.
Strict mode rejects nondurable histories instead of skipping them. There is no
expected-failure list or broad skip policy. Replay reports bind the complete
case-file checksum map, including payload sidecars, and fail if those bytes
change during replay. CI rechecks the index afterwards and uploads diagnostics
even when replay fails.

### Release collection and append-only review

`release-publish.yml` has a separate `history_cases` job, depending only on
artifact verification. No gem publication job depends on it. It has read-only
permissions: it does not publish gems, push branches, open corpus PRs, merge or
change pins. The output is a review artifact, not automatic approval.

Two immutable pins must be configured before enabling a successful run:

1. `.github/history-corpus.json`: the actual **merged approved corpus commit**,
   never a PR head or a local stand-in.
2. `.github/history-comparator.json`: a real public SDK Core commit containing
   the shared `core-history` executable and a buildable locked dependency graph.
   The job builds that checkout with `cargo build --locked --release --bin
   core-history`. A missing/unpublished comparator pin fails closed; there is no
   Ruby-specific normalization fallback.

Both pins remain pending until their respective prerequisites exist.

The release job downloads the verified native gem from **this workflow run**.
`history_release.rb install` selects exactly one compatible platform gem, records
its checksum and release SHA, and installs it into a new isolated `GEM_HOME`.
All dependency and Bundler versions come from the release's `Gemfile.lock`.
An artifact-only Gemfile, resolved locally with every version fixed, prevents
Bundler from loading the checkout's path gem. No checkout SDK/native build is
substituted for the release artifact. Missing or incompatible locked dependencies
are errors, not permission to upgrade the SDK or lockfile.

The release command then:

1. Verifies the pinned baseline's complete index and fetches its exact public SDK
   source refs. It strictly replays **all cohorts** with the release artifact.
2. Runs `release_test.rb VERSION CHECKOUT --history-only --verbose` without a
   name/exclusion override. The inventory records every selected concrete/fiber
   instance; the run must complete that full selection with no failures,
   errors or skips. The original Go fixture is built with `-mod=readonly`,
   normal checksum verification and workspace-local caches. Test helpers pin
   the real local Temporal server; loopback ports are assigned automatically.
3. Checks every fresh case's SDK version, source/release commits, package
   checksum and local-server topology. New release sources already contain the
   wrapper declarations: their source revision is the release SHA, not a
   synthetic source commit or a historical release label.
4. Strictly replays every fresh case **before** structural comparison. A single
   replay error, timeout or incomplete shutdown blocks a publishable candidate.
   Logs and session statuses remain intact. There is no clean-case filtering,
   timeout acceptance policy or exception whitelist in this release path.
5. Compares against the approved baseline and within the fresh release using
   the shared Core fingerprint plus the existing complete-source,
   factory/configuration and payload-storage gate. Uncertain comparisons are
   retained and reported; neither SDK control data nor payloads are rewritten.
   Baseline producing evidence must still match every original case. The new
   release replay supplies only its current-SDK role for those older cohorts.
6. Copies all existing cohorts unchanged, appends retained original cases and
   sidecars, and updates only the aggregate index/eligibility metadata. It
   strictly replays the **exact staged union** with the release artifact and
   rechecks indexed bytes. A new case's producer and SDK-under-test are this
   same release artifact; this is one clean replay, not two independent runs.

The uploaded `ruby-history-review-VERSION` artifact contains:

- `candidate/ruby/`: complete proposed Ruby tree, including unchanged cohorts.
- `candidate/append.json`: exact added case files/checksums, baseline index
  checksum and metadata-update allowlist.
- `candidate/summary.json`: baseline, fresh, duplicate, retained and unresolved
  counts, release identities, and `exact_staged_replay: passed` on success.
- Deduplication plan, selected-test inventory, original fresh histories,
  sidecars, capture log, strict baseline/fresh/staged replay reports and logs,
  dependency installation checksums and Go fixture provenance.
- `publication.json`: checksum-bound inventory of the successful staged replay,
  candidate index/eligibility, counts, original source and release-artifact identity.

No-new output is explicit: `state: no_new_cases` requires no corpus PR.
`empty_fresh: true` separately distinguishes a completed eligible test selection
that produced no histories; it does not bypass baseline/staged replay or the
full-selection check. Never import an artifact containing `failure.json`, a
pending exact-staged replay, or missing reports, even if a partial candidate
directory exists. Workflow failure diagnostics are uploaded for inspection,
not acceptance.

To reproduce from the repository root, using verified release-dist files and a
built, checksum-reviewed shared comparator:

```sh
SHA=$(git rev-parse HEAD)
ruby .github/scripts/history_release.rb install \
  --dist "$PWD/release-dist" --version VERSION --revision "$SHA" \
  --gem-home "$PWD/build/history-gems" --output "$PWD/build/history-installation"
ruby .github/scripts/history_release.rb run \
  --baseline "$PWD/history-corpus/ruby" --version VERSION --revision "$SHA" \
  --work "$PWD/build/release-histories" \
  --installation "$PWD/build/history-installation" \
  --core-history /absolute/path/to/core-history
```

The SDK checkout must be clean at that release SHA. Use fresh output directories;
the command does not overwrite prior experiments. Review before importing:

1. Require successful exact-staged replay; inspect counts, exclusions, unresolved
   comparisons and all failed-session diagnostics. Do not narrow the selection
   or whitelist failures to make a release candidate pass.
2. Require successful `publish` and `smoke_published` jobs and verify the
   published gem's checksum against the installation record. Verify the exact
   public `refs/tags/vVERSION` resolves to its recorded source commit. If the
   gem or tag is not public yet, wait; the artifact can be prepared beforehand
   but cannot become an approved corpus dependency.
3. In a separate corpus checkout, require the current Ruby index checksum to
   equal `append.json`'s baseline checksum. If the corpus advanced, rerun against
   the new approved baseline instead of overwriting newer cohorts.
4. Copy only the listed new case files and metadata updates from `candidate/ruby`.
   Verify every old indexed file remains byte-identical, run `approved.rb check`
   and `fetch-sources`, and strictly replay the exact proposed tree. Review the
   append-only corpus diff and submit it through normal corpus review.
5. After that corpus change **merges**, separately review an SDK pin update to
   the real merged commit. Do not use the candidate PR head as a final pin.

### Optional guarded corpus PR creation

Configure `HISTORY_CORPUS_APP_ID` and `HISTORY_CORPUS_APP_PRIVATE_KEY` for a
GitHub App installed **only** on `temporalio/sdk-history-corpus`, with contents
and pull-request write permissions. No SDK write token is needed. Tokens stay
in `GH_TOKEN`, never remote URLs, Git configuration or committed files.

The separate `publish_history_corpus` job requires successful collection,
published-gem smoke checks and draft-release creation. It downloads only this
run's successful artifact and preflights it before minting the App token.
No-new output, including an already merged identical proposal, creates no commit,
push or PR. Missing App configuration leaves review artifacts available without
enabling publication.

The publisher independently checks the sealed evidence, strict producing
receipts and exact staged replay; every old case, cohort and source identity;
the baseline index; and exactly the allowed new files and metadata changes.
Before write APIs it verifies the public SDK refs and downloads the published
platform gem to check its producing-artifact checksum. Unpublished tags/gems,
stale baselines, changed evidence, conflicting branches and previously closed
proposals fail closed. Existing open proposals are reused; there is no
force-push, merge or automatic SDK pin update.

The CLI defaults to a read-only dry run. This does not alter the corpus checkout,
require write credentials, push, or open a PR:

```sh
ruby .github/scripts/publish_history_corpus.rb --dry-run \
  --source "$PWD/build/release-histories" --checkout /path/to/corpus-checkout \
  --version VERSION --revision RELEASE_SHA \
  --run-url https://github.com/temporalio/sdk-ruby/actions/runs/RUN_ID
```

`--publish` is accepted only inside the canonical release workflow, with its
matching release SHA and corpus-only token. It creates an ordinary review PR,
not an approved corpus snapshot. A release whose public tag is not yet available
must wait and rerun the proposal job after publication; do not weaken the ref
check. Pin updates remain a separate human-reviewed SDK PR after corpus merge.

### Enrolling a test

Declare a normal Minitest method and explicitly select its test-owned factory:

```ruby
def self.replay_example
  Temporalio::Worker::WorkflowReplayer.new(
    workflows: [ExampleWorkflow, ChildWorkflow],
    data_converter: example_data_converter
  )
end

history_test :test_example, replay: :replay_example do
  execute_workflow(ExampleWorkflow) { |handle| assert_equal 'done', handle.result }
end
```

The name is written once and remains `Suite#test_example` for Minitest filters.
`replay` is required and names a public `replay_` class method on the declaring
suite. That factory constructs the complete replayer: workflows, converters,
interceptors, plugins, storage and all other options. There is no implicit
default, profile switch, duplicated `workflows:` enrollment list or harness-owned
configuration. A factory must take exactly zero arguments and return a
`WorkflowReplayer`; missing factories and incorrect return types fail closed.

Tests may deliberately name the same factory, or explicitly extend a shared
support module. Sharing is ordinary Ruby chosen by those tests, not a centrally
assigned profile. Construct fresh mutable converters, interceptors and storage
drivers on every call; do not retain live test/environment fixtures.

`Test.history_test` is available with export disabled and only defines the
ordinary method plus metadata. Setup, teardown, return/ensure behavior, Cloud
annotations and the harness's generated fiber variants still use the ordinary
Minitest lifecycle. Inherited methods retain their declaring recipe; an
ordinary override does not inherit enrollment.

Manifests name the selected factory directly, for example
`WorkerWorkflowTest.replay_payload_codec`. The generic `history/replayers.rb`
loader only discovers declared methods and validates/invokes them. It contains
no replayer construction, workflow list, options, profile registry or legacy
factory adapters. The unmerged SDK/corpus changes use this one reference format.
The syntax scanner requires Prism, as does whole-suite static discovery;
ordinary export-disabled tests only load the pure-Ruby enrollment helper.

`prepare_release.rb` replaces matching released method headers and adds only
their explicitly selected test-owned factory methods to a fresh source snapshot.
Released workflow/test bodies and release tags are never replaced with current
implementations. Missing released methods are not backported. A factory supplied
by a shared module must have its support explicitly backported; the preparer
rejects missing factory source rather than guessing its dependencies. Every
snapshot carries the exact factory implementation used to collect/replay it.

### Whole-suite discovery and nondefault configuration

Generate a syntax-tree inventory independently of the opt-in registry:

```sh
ruby test/history/discover.rb "$PWD/.." ../build/history-corpus/discovery.json
```

Run this command from `temporalio/`. It enumerates literal Minitest
definitions, the harness's generated fiber variants, setup/indirect helper
paths, root RPC/schedule calls, explicit replay options, and parameter-driving
loops. This is conservative static discovery, not proof of execution or source
equivalence. Cross-check runtime runnable IDs without executing test bodies and
record every excluded ID with its actual source/call/configuration reason.

Schedule roots are not ordinary client starts. Collection observes successful
schedule descriptions and snapshots recent actions before deletion. The two
`ClientTest` last-completion-result recipes additionally require exactly two
distinct concrete runs, matching their two observed triggers. This does not
claim complete capture of backfills or unobserved actions beyond the server's
bounded recent-action list.

The original Go kitchen-sink fixture may be supplied with
`TEMPORAL_TEST_KITCHEN_SINK_PATH` and
`TEMPORAL_TEST_KITCHEN_SINK_PROVENANCE`. The latter records `binary_sha256` and
`source_sha256` for the original `main.go`, `go.mod`, and `go.sum`; both binary
and archived-source checksums must match before use. This avoids rebuilding in
each archive. Go-implemented workflow roots/children do not become Ruby replay
cases merely because Ruby started them. Ruby Nexus roots can use the original
Go operation backend, with queue-derived endpoint arguments left in history.

In-memory external storage is archived as exact protobuf payload bytes under
`payloads/<sha256>.payload`, indexed by original driver name/type/claim key in
`in_memory_storage`. Every history keeps its original external references.
The factory recreates the driver's converter, codec and threshold. Before each
replay, archived claims replace previous driver contents under the original
keys; missing drivers, payloads or checksum mismatches fail validation. Payload
indexes distinguish otherwise identical histories and are part of the local
publication gate. No S3/GCS storage capture or restoration is supported.

Recipes cover workflow initialization, raw values, workflow info, history info,
conditions/timers, memo/search attributes, continue-as-new, cancellation, futures,
fiber yield, queues/mutexes, payload codecs, remote/local activities and failures,
activity cancellation/backoff, children and parent-close policies, external
signals/cancellation, queries, updates, validators and signal/update-with-start.
Ruby's test loops remain unchanged; the coverage report distinguishes test
definitions, Minitest instances, distinct recorded workflow start inputs,
workflow types, histories and source revisions.

Tests intentionally causing nondeterminism, deadlocks, incompatible workflow
definitions, mutable process-global state or unreconstructed configurations
require individual review. Cloud, S3/GCS, time-skipping-only and Go-owned
workflow histories are not eligible. Ruby Nexus roots and original in-memory
test storage are supported by explicit recipes. Transient storage fault
injection that returns replay `LANG_FAIL` is retained as failed experimental
evidence, not added to normal export selection. No failure is automatically
whitelisted.

Additional default-config recipes are declared for event-group scopes, handlers,
timers, local/remote activities, children, memo/search attributes, patches and
continue-as-new; workflow/activity priorities and fairness; simple build-ID
metadata; handler/start user metadata; and workflow retries/last-failure info.
Declaring or constructing a recipe is not integration coverage: these require
coordinated real-local-server capture and
clean producing/current replay receipts before publication. Historical releases
without a suite or test method report unavailable declarations in their inventory.
