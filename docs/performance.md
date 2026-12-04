# Library performance

See the [deslop-please branch benchmark report](benchmarks/deslop-performance.md) for release timings of meeting selection, native rendering, MCP search, and local processing.

Jottie retains canonical meeting JSON and immutable histories. `search.sqlite` is a disposable browse/search projection. `work.sqlite`, publication receipts, local directory aliases and encrypted voice evidence must not be deleted to repair search. SQLite/GRDB remain the local storage stack; this change does not enable WAL or introduce a server dependency.

## Interactive reads and maintenance

The manager reads `MeetingOverview` metadata for browsing, sidebar counts, summary status and folder membership. The metadata type cannot be saved as a `Meeting`. Search and browse pages use the catalog and FTS index, with stable integer row IDs for FTS updates. Full canonical transcripts load asynchronously on selection. Superseded selection/search results cannot replace the current selection, and failed detail reads can be retried.

A speaker/text save refreshes the committed meeting and its browse row. It does not wait for Trash maintenance, whole-library voice matching, job discovery or context loading. Changed speaker inputs schedule voice work independently when learning is enabled. The five-second window poll reads the projection revision and job progress, publishing only changed values. The existing background processing bridge owns capture discovery, Trash expiry, directory refresh and reconciliation. Background job discovery and unchanged context checks also use catalog metadata; discovery batches job registration into one transaction. Canonical source meetings are loaded only when analysis, cleanup, changed context or configured publication needs them.

Voice matching fingerprints current transcript/attribution inputs, settings, directory identities and evidence-file revisions. Unchanged inputs reuse the previous report. Evidence decryption and scoring run outside the library actor and exclusive file lock. Before committing, input revisions/settings are checked again, and current analysis and filing state are preserved. Manual corrections, consent revocation and evidence erasure retain their existing semantics.

Directory connections are opened off the main actor and shared per canonical root across library owners. A snapshot fetches all aliases together. Speaker candidate search prepares normalized names/aliases once per directory revision.

## Projection recovery

GRDB migrations version the disposable search schema. Catalog rows store individual canonical/readable-file stamps. Reconciliation scans metadata but decodes and repairs only changed meetings; it also discovers removals and legacy/external edits. New/changed normal commits update catalog/FTS rows immediately. Each incremental repair has an incomplete marker until the final revision is published, allowing recovery after interruption. Folder/context changes advance the same UI invalidation token.

The GUI uses the initialized projection directly. Legacy `search`/MCP calls additionally validate source stamps before trusting it. Raw file edits by external tools become visible in the GUI after reconciliation; they do not generate application notifications themselves. Explicit full rebuild remains available. An unusable or locked on-disk projection is never unlinked automatically; a temporary in-memory projection preserves canonical access without risking another connection's files.

Newest-first, folder/date and action/meeting indexes serve the actual queries. UI “Load more” uses a date/ID cursor; existing offset-based library/MCP queries remain compatible. Equal-date ordering and deletion of cursor rows are tested.

## Local diagnostics

Settings → Advanced exposes **Export performance diagnostics…**. The JSON export contains bounded timing samples, lifetime counts/totals/maxima, recent p50/p95/p99 durations, the app version/build and the OS version. It includes no transcript text, search terms, meeting titles, speaker names, emails, paths, tokens, voice vectors or permanent device identifier. Nothing is uploaded and upstream analytics remain disabled.

`PerformanceDiagnostics` keeps at most 256 recent samples and 64 durations per named operation. `OSSignposter` emits correlated `LibraryOperation` intervals under subsystem `com.gravyraveydavey.jottie`, category `Performance`. The operation name is the only public interval metadata. Observe overview/detail load, speaker assignment, meeting reads/scans, library lock wait/hold, projection reconciliation/rebuild/fallback and voice/directory work.

For an end-to-end diagnosis, record Instruments Time Profiler, Hangs, Swift Concurrency and signposts while opening All meetings and opening/selecting a speaker. Compare idle and synthetic background processing. An asynchronous operation taking time is distinct from a blocked main thread. Structural tests enforce bounded content reads; tight timing thresholds are deliberately not asserted on arbitrary CI hardware.

Suggested initial budgets on named reference hardware: warm first page under 200 ms, candidate search under 100 ms, speaker save plus visible update under 300 ms, and no synchronous main-thread stall above 100 ms. These are goals to calibrate, not universal guarantees.

## Regression checks

Run the Jottie suite:

```sh
swift test --no-parallel --filter JottieTests
```

On this machine the standalone Command Line Tools require their matching Testing macro plugin:

```sh
swift test --no-parallel \
  -Xswiftc -load-plugin-library \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib \
  --filter JottieTests
```

Use that same compiler flag for opt-in fixtures if required. Never mix the older Xcode plugin with the active Command Line Tools compiler.

`PerformanceTests.swift` verifies zero canonical meeting-body reads for warm browse/search, one selected detail load, no voice work/full scans during idle polls, direct indexed use after saves, incremental external-change recovery, incomplete-repair notification, retry after failed detail load, Trash invalidation, directory reuse and legacy-schema migration preserving content and job tombstones.

The opt-in scale workload seeds 50, 500 and 5,000 synthetic meetings with 100 passages each:

```sh
JOTTIE_PERFORMANCE_SCALE=1 swift test --no-parallel --filter syntheticCatalogScaleMeasurements
```

Use `-c release` for representative performance measurement. Record hardware, configuration, cache state and concurrent workload. All fixtures use temporary roots; no live meetings or provider calls are required. GUI fixtures remain available through `JOTTIE_EDITING_QA=1` and `JOTTIE_RENDER_DESIGN=1`. Build/test without `make app` while the installed Jottie is processing: packaging replaces the installed bundle and should happen separately when it is idle.

## Verification — 5 November 2026

The final full debug run passed with 795 reported capture/backend tests and 160 reported Jottie tests, with `AMANU_REQUIRE_LOCALVQE=1`. The final optimized Jottie run also passed all 160 reported tests, with the synthetic scale workload enabled. Opt-in/live checks remain separate from these counts.

Single warm release measurements for loading **all overview metadata plus one 50-hit FTS page** on this Mac:

| Synthetic meetings | Passages | Elapsed |
| --- | --- | --- |
| 50 | 5,000 | 6.1 ms |
| 500 | 50,000 | 26.8 ms |
| 5,000 | 500,000 | 154.8 ms |

These are component measurements, not GUI or p95 guarantees. The structural assertions verified no canonical meeting-body reads during these warm operations. The earlier optimized run measured 7.5 / 33.5 / 141.2 ms respectively.

The isolated eight-meeting native fixture exported and rendered successfully; the rendered overview and selected summary were visually inspected. Computer Use timed out twice, so clicking through the final native speaker picker and measuring the live application's end-to-end hang remain unverified. No live recording, Codex, BambooHR or Microsoft requests were used for this verification.

The inherited capture suite includes two assertion-exit tests that are valid in debug mode and fail when assertions are compiled out in release mode. Those tests passed in the full debug run; optimized validation used the Jottie suite. No assertion-test implementation was changed.

At the initial verification checkpoint the installed app had not been replaced. See the completed installation and interactive verification below. The synthetic UI preview is `.build/qa/native-design-summary.png`.


## Installed build and interactive verification — 5 November 2026

After Jottie was quit, the tested arm64 executable was packaged and installed in place as **0.6.5 build 464**, retaining the existing ad-hoc signing configuration. Strict code-signature, embedded-framework launch, macOS 14.2 compatibility and LocalVQE model/runtime checks passed. The installer retained the existing settings and library directories. Opening the updated manager successfully displayed the existing 53-meeting library and its queue; it was then quit before synthetic editing checks.

Computer Use app inventory continued to time out, but a direct connection to the packaged application succeeded after reconnection. The packaged-app editing fixture passed with **2,000 synthetic passages and 244 invented directory entries**. Interactive checks verified calendar guests in the picker, alias filtering, one-click reassignment of both passages sharing the selected speaker, unchanged unrelated speaker labels, saved attribution surviving navigation, inline text editing and save-on-leaving-the-field. The fixture independently verified durable saved text, both speaker assignments and preservation of the original transcript.

Settings → Advanced → Export performance diagnostics was exercised through the native Save dialog. The exported JSON reported build 464, and contained no synthetic transcript text, speaker names, email addresses or alias strings. Its measured speaker assignment interval was **98.3 ms**, including a **39.3 ms canonical commit** and **10.9 ms projection write**; directory opening took **0.66 ms**. These are individual in-app observations on the synthetic workload, not population percentiles or a guarantee under all background loads.

The original Computer Use blocker for the editing flow is resolved. New recording permissions, provider sign-in and actual publication remain outside this performance verification. Interactive changes used only the isolated synthetic library; no real transcript was edited by the test.

To repeat the packaged-app check, quit the normal Jottie instance first, then run:

```sh
JOTTIE_EDITING_QA=1 JOTTIE_EDITING_QA_STRESS=1 \
JOTTIE_EDITING_QA_APP="$PWD/.build/Jottie.app" \
swift test --no-parallel \
  -Xswiftc -load-plugin-library \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib \
  --filter interactiveTranscriptEditingFixture
```

The fixture launches `library --library <temporary root>` in the chosen bundle, watches for the specified synthetic edits, verifies the canonical results, and shuts down its owned test process. It does not start capture or enable providers. `JOTTIE_EDITING_QA_STRESS` is optional; without it the fixture uses the original small workload.


## Processing diagnostics — 6 November 2026

Diagnostics export now includes a `work` aggregate from the durable operational
ledger: up to 256 recent job states, controlled phase/failure categories, bounded
stage durations, expired leases and lifetime validation rejection counts by stage.
Job IDs, error messages and validated checkpoint contents stay local and are
excluded from export. Preparation, identity inference, summary generation and
validation failures also have named performance spans. See
[the pipeline and recovery contract](processing-pipeline.md).

The processing update was installed as 0.6.5 build 465 after full debug and optimized
validation. The packaged 2,000-passage/244-person native fixture passed again,
including settings and per-recording setup overrides plus durable speaker/text
edits. The new durable-work export fields were checked with synthetic failures and
redaction assertions. No new end-to-end latency percentile or live-provider
performance claim is made for this update.
