# Ruby test history corpus

This test-only infrastructure exports histories from explicitly selected passing
Minitest tests and replays their **original committed workflow implementations**
against the SDK under test. Normal test runs do not install capture hooks.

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
Only explicitly listed test methods in `history/factories.rb` contribute cases.
Factories are zero-argument module methods returning a `WorkflowReplayer`;
register every possible child and successor workflow and reproduce all converters,
codecs, interceptors, executors and workflow failure settings.
The codec recipe demonstrates nondefault configuration.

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

The format is `<sdk-version>/<recipe-digest>/<original-history-sha256>/` containing
`manifest.json` and unchanged `history.json`. Ruby schema version 1 records test
identity, factory, source revision, runtime identity, namespace, concrete workflow
and run IDs, workflow type, closed/open status and the history checksum.
It is a Ruby-specific schema, not the Python manifest schema.

Capture retains fresh variants until replay; it only coalesces byte-identical
histories for the same recipe. To produce a nonmutating publication plan:

```sh
bundle exec ruby test/history/dedup.rb ../build/history-corpus/fresh \
  ../build/history-corpus/deduplication.json /path/to/approved/ruby
ruby test/history/report.rb ../build/history-corpus/fresh \
  ../build/history-corpus/coverage.json
```

Publication deduplication requires matching typed history structure, the same
factory/workflow type/environment, and an identical **complete test/configuration
source snapshot**. The fingerprint normalizes known incidental server IDs,
timestamps and ordinary application payload values, retaining payload counts and
encoding metadata. SDK flags, event references, marker details, unknown encodings
and external-storage payloads remain intact. Saved histories are never rewritten.
Other comparisons remain unproven and are retained/reported. This misses
equivalents Python's source analyzer can prove, rather than interpreting dynamic
Ruby. In particular, distinct foreign parent event references can retain otherwise
similar children in the 500-child test; the tool does not claim those are equivalent.
Structural comparison is a publication coverage policy, not a proof of semantic
equivalence for workflows that observe normalized IDs, time or payload values.
The plan changes neither fresh cases nor the baseline. Corpus publication and
approved snapshot pinning are separate, reviewed operations.

## Coverage boundaries

Recipes cover workflow initialization, raw values, workflow info, history info,
conditions/timers, memo/search attributes, continue-as-new, cancellation, futures,
fiber yield, queues/mutexes, payload codecs, remote/local activities and failures,
activity cancellation/backoff, children and parent-close policies, external
signals/cancellation, queries, updates, validators and signal/update-with-start.
Ruby's test loops remain unchanged; the coverage report distinguishes test
definitions, Minitest instances, distinct recorded workflow start inputs,
workflow types, histories and source revisions.

Tests intentionally causing nondeterminism, deadlocks, incompatible workflow
definitions, mutable process-global state, custom storage or unreconstructed
interceptor/executor configuration are not opted in. Neither are Cloud, S3/GCS,
time-skipping-only tests or foreign-worker/Nexus tests. These need explicit
compatible recipes before collection; no failure is automatically whitelisted.
