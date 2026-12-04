# Jottie responsiveness benchmark

4 December 2026 · macOS · `codex/deslop-performance` compared with `master` at `28cfe97`

Opening a long meeting while other jobs were queued went from **1.67 seconds to 11.6 milliseconds** at the median. The p95 went from 2.34 seconds to 13.1 milliseconds. With a quiet queue, the same view went from 32.3 to 10.8 milliseconds. Loading the selected meeting into the view model alone already took about 2.6 milliseconds on both builds. Most of the visible delay came after the data arrived.

Jottie returned 50 meeting search results through MCP in **19.2 milliseconds**, down from **80.9 milliseconds** at baseline. Preparing and durably saving a 1,000-passage summary with a mocked provider fell from **605 to 95.9 milliseconds**. On-device transcription of the same generated clip took 182 and 179 milliseconds with the model warm. The clearest regression was the first read of a 50-meeting catalog, up **0.86 milliseconds**.

## Opening a meeting and seeing changes

The native test selects one of two 600-passage meetings, loads the saved transcript, lays out the real detail pane on its default Summary tab and draws it into a 760 × 720 off-screen window. The busy case has 24 summary jobs for other meetings, one running and 23 pending. The quiet case clears the queue shown to the view. “Save a star” includes the durable write and the updated state in both the list and the selected meeting. Display refresh and physical input latency are outside these intervals.

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base p95 (ms) | Branch p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Open the library on a new connection | 27 | 62.0 | 18.8 | −69.7% | 74.4 | 21.1 |
| Open another window on the same store | 27 | 6.00 | 4.41 | −26.5% | 6.36 | 5.00 |
| Load selected meeting into the view model | 27 | 2.66 | 2.53 | −4.7% | 2.89 | 2.74 |
| Select and draw meeting, 24 other jobs | 27 | 1,672 | 11.6 | −99.3% | 2,342 | 13.1 |
| Select and draw meeting, quiet queue | 27 | 32.3 | 10.8 | −66.5% | 35.4 | 13.2 |
| Save a star and update list and detail | 27 | 35.5 | 25.7 | −27.7% | 41.1 | 27.1 |
| Resolve job status for 100 list cards | 27 | 1.50 | 0.108 | −92.8% | 1.56 | 0.117 |
| Resolve selected meeting’s summary status | 27 | 88.6 | 0.0011 | −99.999% | 98.5 | 0.0026 |
| Poll an idle window | 27 | 0.221 | 0.196 | −11.2% | 0.430 | 0.244 |

## Searching and reading meeting history

Jottie exposes meeting history to chat clients through its local Model Context Protocol (MCP) server. The three MCP timings include the Swift server handler and response serialization. The search returns 50 results, the transcript returns 50 passages from a 600-passage meeting, and the folder lookup verifies the freshness of a saved context covering 180 meetings. The client, network transport and answer generation are outside these timings.

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base p95 (ms) | Branch p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Read all 182 cached overview rows | 27 | 1.45 | 0.045 | −96.9% | 2.34 | 0.256 |
| Full-text search, 50 common-term hits | 27 | 10.6 | 6.37 | −40.1% | 11.8 | 7.27 |
| Full-text search, one rare-term hit | 27 | 0.183 | 0.197 | +7.5% | 0.281 | 0.216 |
| MCP search, 50 hits | 27 | 80.9 | 19.2 | −76.2% | 88.8 | 21.2 |
| MCP transcript, 50 passages | 27 | 5.21 | 4.72 | −9.5% | 6.08 | 5.07 |
| MCP saved folder context | 27 | 40.4 | 12.4 | −69.3% | 46.8 | 12.9 |

## Finishing processing

The 2,000-passage timing covers prompt construction, a fixed in-process Codex response and validation. The 1,000-passage timing starts at the coordinator’s run, includes job discovery, preparation, summary processing and persistence, and ends when the coordinator returns. Each iteration verifies the saved evidence, the original transcript and an empty queue. The provider and identity runner use fixed responses to make local costs comparable.

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base p95 (ms) | Branch p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Discover jobs across 182 imported meetings | 27 | 9.18 | 0.472 | −94.9% | 11.8 | 0.742 |
| Analyze 2,000 passages with mocked Codex | 27 | 107 | 3.31 | −96.9% | 149 | 3.55 |
| Process and durably save a 1,000-passage summary | 27 | 605 | 95.9 | −84.1% | 798 | 113 |

The first branch comparison had placed the complete job at 661 ms on the baseline and 633 ms on the branch, with a worse branch p95. A follow-up found that preparation compiled the same Unicode filler-word expression for every passage. Reusing that expression preserved the matching rules and brought the final median to 95.9 ms. Batching job discovery and resolving each transcript’s speaker labels once reduced the time spent in those steps. The raw file retains the earlier comparison as well as the final trials.

The speech fixture used the cached Parakeet v3 model and one 12.91-second, mono English clip generated by the macOS Samantha voice. Model preparation ran once per new process. Each process then transcribed the file once to warm the engine and three more times for measurement. Every transcription had to contain “meeting” and “Friday”. The final two columns give the observed ranges.

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base range (ms) | Branch range (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Load local Parakeet model | 3 | 439 | 351 | −20.1% | 341–22,999 | 112–442 |
| Transcribe the generated clip | 9 | 182 | 179 | −1.7% | 173–192 | 166–202 |

The first model load of the entire experiment took 23.0 seconds. The other five loads took 0.11–0.44 seconds. The speech engine and its dependency versions are identical across these revisions. Treat those load times as observations about cache state. Live Codex turnaround still depends on the provider.

## Larger libraries

Each synthetic meeting has 100 passages. Every timed operation loads all overview metadata and a 50-hit full-text page for a term present in every meeting. The first read follows reconciliation of a freshly seeded library. Repeat reads reuse the same store and operating-system caches. Both paths check result counts and verify zero canonical meeting-body reads.

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base range (ms) | Branch range (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 50 meetings, first read | 5 | 5.52 | 6.38 | +15.7% | 5.30–6.32 | 5.78–6.55 |
| 500 meetings, first read | 5 | 19.9 | 11.3 | −43.4% | 18.3–21.7 | 9.67–20.9 |
| 5,000 meetings, first read | 5 | 285 | 207 | −27.5% | 210–503 | 173–218 |

| Workload | Samples per build | Base median (ms) | Branch median (ms) | Change | Base p95 (ms) | Branch p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 50 meetings, repeat read | 18 | 5.32 | 5.46 | +2.7% | 5.62 | 5.98 |
| 500 meetings, repeat read | 18 | 20.4 | 8.68 | −57.4% | 22.2 | 14.2 |
| 5,000 meetings, repeat read | 18 | 74.7 | 11.4 | −84.7% | 78.6 | 15.1 |

At 5,000 meetings, the first read fell by 78 ms and a repeat read by 63 ms. At 50 meetings, the first read cost an extra 0.86 ms and a repeat read cost an extra 0.15 ms. The one-hit search in the 182-meeting fixture also had a 0.014 ms higher median, with a lower p95.

## Whole-run resources

The median of three full primary test processes per build includes seeding, reconciliation, native rendering, all measured operations and fixture cleanup. Peak memory is the process high-water mark, including synthetic setup. The normal app’s idle memory was unmeasured.

| Whole process | Base median | Branch median | Change |
| --- | ---: | ---: | ---: |
| Wall time (s) | 67.6 | 33.4 | −50.6% |
| User CPU (s) | 41.8 | 12.3 | −70.5% |
| System CPU (s) | 17.5 | 15.5 | −11.4% |
| Peak resident memory (MiB) | 395.5 | 308.9 | −21.9% |
| CPU instructions (billions) | 767.5 | 323.4 | −57.9% |

## Architecture and stability

| Area | What used to happen | What the branch does | Where to start in the code |
| --- | --- | --- | --- |
| Queue status | Every visible meeting checked unrelated jobs. The detail and list could disagree about the current summary revision. | Indexes each published job list by meeting. The UI and coordinator use the same key for the meeting, processing revision and prompt revision. | [Meeting work status](../../Sources/JottieUI/MeetingWorkStatus.swift) · [Work ledger](../../Sources/JottieLibrary/WorkLedger.swift) |
| Speaker names | Rendering and prompt construction repeatedly resolved the same source labels. The header built a full evidence roster to count participants. | Resolves labels once per transcript, including explicit manual unknowns. The header counts reconciled identities directly. | [Transcript speakers](../../Sources/JottieModels/TranscriptSpeakers.swift) · [Speaker identities](../../Sources/JottieModels/SpeakerIdentity.swift) |
| Catalog and MCP | Readers repeatedly decoded overview rows. MCP opened canonical meeting bodies for metadata, and SQLite formatted snippets while sorting candidates. | Reuses a complete revision’s overview rows, checks external file changes for MCP, and formats snippets for the requested page. File stamps use one filesystem call. | [Library projection](../../Sources/JottieLibrary/LibraryProjection.swift) · [MCP server](../../Sources/JottieMCP/JottieServer.swift) |
| Background processing | Discovery scanned retired cleanup jobs once per imported meeting. An unchanged participant list could still trigger a canonical save and reindex. | Batches cleanup retirement, checks participant changes under the library lock, and reuses the compiled filler matcher for each passage. | [Knowledge coordinator](../../Sources/JottieKnowledge/FolderKnowledge.swift) · [Library store](../../Sources/JottieLibrary/LibraryStore.swift) · [Transcript cleanup](../../Sources/JottieModels/TranscriptCleanup.swift) |

Regression tests cover a prepared meeting showing the wrong job, a redundant write invalidating the catalog, interrupted repair and cross-connection changes, external edits visible to read-only and writable MCP, filtered full-text pagination in both directions, speaker aliases, and durable queue state. Compatibility tests also compare the faster file stamp with the representation stored by previous builds. Nine places in production Swift used to construct the full summary job identifier independently. One implementation now defines it. The agent guide names the entry points for selection, search and processing. LLM task accuracy and time to make a code change were unmeasured. [Agent guide](../../AGENTS.md)

## What deslop-please checked

The installed deslop-please 0.2.0 reported **zero findings on both revisions**. Its supported languages are Rust, TypeScript/JavaScript, Go and Python. The runner supplies temporary manifest files for Jottie’s tracked scripts because the Swift package root is outside the linter’s supported project layouts. Five JavaScript/CommonJS files and 21 Python files were in scope at baseline. The branch adds the Python comparison script. A deliberately oversized copy of a JS, CommonJS and Python file triggered the long-file rule in all three cases. The Swift changes came from tracing repeated work and testing the shared interfaces. [Linter documentation](https://github.com/deterministic-machines/deslop-please#readme) · [Jottie runner](../../scripts/lint-architecture.sh)

## Measurement conditions

- Apple M2 MacBook Air (Mac14,2), eight CPU cores, 16 GB memory, arm64 macOS 27.2.1 (26B131), Apple Swift 6.4 (swiftlang-6.4.0.34.1). Both application revisions used release optimization and the same resolved dependencies.
- The baseline test commit `0de2af3` has byte-identical application sources to `28cfe97`. The measured branch application is `382b965`. Commit `4e24741` adds only the supplemental harness, which was also applied to the baseline.
- Three processes per revision ran the primary benchmarks in order A, B, B, A, A, B. A is the baseline. Each operation had one warm-up followed by nine timed iterations per process, apart from the once-per-size catalog read. Tables report pooled medians and nearest-rank p95. A negative change means less elapsed time. At these sample sizes, small differences and tail estimates depend on machine load.
- The primary library held 180 meetings with 60 passages each, plus two prepared meetings with 600 manually attributed passages each. Opening a new connection includes a new store, coordinator and window model with the OS file cache already warm. A second window reuses the store. “Load selected meeting” ends at delivery to the view model.
- The speech runs used the same file in the same A, B, B, A, A, B order. Two supplemental catalog runs per revision added nine repeat reads per size and two more first-read observations. All runs were serial with builds outside the timed intervals.
- The measurements cover generated meetings and speech on one Mac. Long-recording diarization, microphone permissions, live Codex and Graph latency, publication, a third-party chat client and Windows require separate measurement. [Raw timings and process resources](deslop-performance-samples.json)

## Verification

| Check on the Mac | Result |
| --- | --- |
| Full debug capture and backend suite | Passed, 804 reported tests across 108 suites, 15 skipped. LocalVQE assets were required and the echo-canceller check passed. |
| Full debug Jottie suite | Passed, 230 reported tests, 13 opted-out fixtures skipped. |
| Optimized Jottie suite | Passed, 230 reported tests, 13 opted-out fixtures skipped. |
| Native window | The eight-meeting fixture exported and rendered in debug and release. The rendered window showed the selected meeting, its two speaker entries, summary, decisions and next steps. |
| Opt-in performance fixtures | All six primary processes, four additional catalog processes and six speech processes passed their output checks. All 26 workload comparisons regenerated from the checked-in samples. |
| Python and browser scripts | Python reported 30 tests with two optional skips. All 15 synthetic Brave companion scenarios passed. |
| Architecture lint | Zero diagnostics on both revisions. The JS, CommonJS and Python positive controls each triggered the expected rule. |

These runs used temporary libraries, generated audio and mocked external responses. Live recording permission, provider authentication, Teams/Meet message delivery and Microsoft publication remain live integration checks.

## Reproduce the comparison

Create two local worktrees. The test-only cherry-pick gives the reference checkout the speech and repeat-read measurements.

```sh
git worktree add --detach /tmp/jottie-perf-base 0de2af3
git -C /tmp/jottie-perf-base cherry-pick --no-commit 4e24741
git worktree add --detach /tmp/jottie-perf-branch 382b965
```

Run this once per checkout to build the release tests. On this Mac, Swift Testing requires the macro plugin distributed with the active standalone Command Line Tools.

```sh
swift test -c release --disable-automatic-resolution --no-parallel \
  -Xswiftc -load-plugin-library \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib \
  --filter warmCatalogReadsNoMeetingBodiesAndSaveKeepsIndexUsable
```

From each checkout, run the following primary command three times in the order above. Give each invocation its own log file. SwiftPM’s test helper can also run the compiled bundle directly, which is how the recorded trials excluded builds from process-resource measurements.

```sh
JOTTIE_RESPONSIVENESS_BENCH=1 JOTTIE_PERFORMANCE_SCALE=1 \
  swift test -c release --skip-build --no-parallel \
  --filter 'syntheticCatalogScaleMeasurements|synthetic(Library|Processing)Responsiveness' > /tmp/base-1.log 2>&1
```

For repeat catalog reads, use `JOTTIE_PERFORMANCE_SCALE=1 JOTTIE_REPEAT_SCALE=1` and filter on `syntheticCatalogScaleMeasurements`. To reproduce local speech timing, generate the fixture once, use the installed English voice and cached Parakeet v3 model, then run the speech test in both checkouts.

```sh
say -v Samantha -r 160 -o /tmp/jottie-synthetic.aiff \
  'The design meeting starts on Friday. We reviewed the latest plans and agreed to test the new library with a small group. Please send the revised notes after lunch, so everyone can check the details before the next meeting on Friday.'
JOTTIE_BENCH_SYNTHETIC_SPEECH=/tmp/jottie-synthetic.aiff \
  swift test -c release --skip-build --no-parallel --filter syntheticParakeetResponsiveness
```

Recreate the tables directly from the checked-in samples, or compare matching log sets from the experiment branch. Supply the supplemental logs on both sides to include those workloads. [UI and processing fixtures](../../Tests/JottieTests/ResponsivenessBenchmarks.swift) · [Catalog fixture](../../Tests/JottieTests/PerformanceTests.swift) · [Speech fixture](../../Tests/amanuTests/Transcription/ParakeetResponsivenessTests.swift)

```sh
python3 scripts/compare-responsiveness.py --samples docs/benchmarks/deslop-performance-samples.json
python3 scripts/compare-responsiveness.py \
  --baseline /tmp/base-{1,2,3}.log --branch /tmp/branch-{1,2,3}.log
scripts/lint-architecture.sh --json
```
