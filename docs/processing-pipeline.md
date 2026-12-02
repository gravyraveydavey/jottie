# Processing pipeline — 6 November 2026

## Current implementation

With Codex analysis enabled, Parakeet captures get an automatic edited transcript
followed by a summary. The raw transcript remains available in Transcript. The
pipeline is:

1. Local Parakeet transcription and provisional speaker separation run on both
   captured tracks. Track origin and acoustic labels are retained as evidence,
   not treated as a count of people.
2. Import commits canonical text, applies explicitly captured microphone ownership
   and refreshes compatible local voice matches. Manual assignments, including
   explicit unknowns, have priority. Source ownership and AI identity guesses
   cannot enroll voice profiles; enrollment still requires manual confirmation.
3. An unambiguous local invitation can supply missing participant context from a
   selected calendar. Codex then edits wording and reconciles speakers together,
   using the timed transcript, local match hints and the invitation. It reads an
   ordinary meeting in one section and splits longer inputs. Manual and named
   source assignments are protected. Provider requests use the existing opt-in.
4. Preparation commits the edited transcript and its source mappings before
   summary. Unmapped or rejected source speech is retained and flagged. A
   speaker guess remains inferred and cannot train a voice profile.
5. The summary request receives the prepared transcript and resolved names. It
   cannot propose speaker assignments or edit transcript text. Codex cites the
   supporting passage IDs. Jottie copies their text from the saved transcript and
   validates all references before saving the summary.
6. Committing a meeting summary changes folder freshness. Pending transcripts and
   intermediate preparation do not invalidate folder context. Folder work enters
   the queue at a persistent interval of at least three hours; Update now is the
   explicit override.

The coordinator owns this ordering. UI, bulk generation and queue retry use it;
independent Reconcile speakers updates identity without replacing a saved summary.
Completed summaries retain their selected revisions. Explicitly edited, restored,
or reviewed transcripts and imported written documents use the existing preparation
route. Manual wording review remains available.

## Capture setup and conservative preparation

Settings → Recording → Capture asks whether the microphone is just yours, a shared
room source, or varies/not confirmed. The name is shared with General → Your name.
An existing explicit Jottie configured name is migrated once, but microphone
ownership defaults to unconfirmed. USB/Bluetooth/built-in transport never proves
ownership. New sessions snapshot setup into both the live manifest and final
metadata; crash recovery preserves it. A recording-level override supports
exceptions and older recordings.

Personal setup covers numbered and unresolved microphone labels. Manual unknowns
and corrections survive. Conflicting saved voice evidence produces a visible
unknown plus the retained voice suggestion, rather than silently replacing either
claim. Correcting the setup can resolve that conflict. System playback copies are
not assigned to the owner.

Local cleanup removes clear hesitation tokens, preserves uppercase acronyms and
backchannels, and joins nearby fragments only when their resolved identity agrees.
It removes only sufficiently long, normalized-exact microphone/system echoes with
nearby timings. Explicit manual speech and conflicting confirmed identities are
protected. Substantive wording is never rewritten automatically. Originals and
flattened source mappings remain durable. Written documents, manually edited or
restored transcripts, and previously analysed/actively reviewed transcripts are
excluded from automatic text cleanup.

Identity inference separates attribution targets from supporting question passages.
Whole-passage sections and adjacent context have count/byte limits. A unique
introduction or named question/response can anchor an identity. Propagation requires
an identified numbered acoustic cluster, supporting evidence and no conflicting
person; generic unknown/shared labels cannot propagate an identity across a channel.
Aliases must be unambiguous within supplied directory/invitation context.

## Optional AI wording review

Manual wording review remains a preview until selected edits are applied. Its new
schema has distinct wording and duplicate-removal operations. Wording requires
nonempty replacement text and a null duplicate reference; deletion requires an
empty replacement and an eligible retained passage. Targets are restricted to the
current editable section. Speaker suggestions are disabled in new wording requests.

The application computes eligible nearby duplicate targets and validates the full
prepared time range, including all joined source fragments. It then projects the
combined proposal after each section, preventing cycles and deletions of both
copies across section boundaries. This fixes the original merged-range rejection
and contradictory edit-field failure modes at their source.

Nested operation alternatives and bounded enums follow the official
[structured output schema guidance](https://developers.openai.com/api/docs/guides/structured-outputs).
Mocked requests verify the contract; this is not a live-provider acceptance test.

## Recovery, scheduling and diagnostics

Preparation, summary and optional wording sections receive at most one validation
repair each. Only validated section outputs are checkpointed in `work.sqlite`.
Ordinary retries resume them; a completed explicit regeneration starts a new run.
Successful, cancelled or superseded work purges its checkpoints. Operational state
is migrated in place, independently of the disposable search projection.

Each provider/validation/save phase records durable timing and refreshes its lease;
preparation also renews the dependent summary lease. Every fresh provider request
checks current analysis consent/configuration. Opt-out stops subsequent repairs,
sections, summaries and folder requests. Canonical commits recheck transcript,
identity and selected-summary inputs to protect concurrent corrections.

The scheduler re-discovers work between items. Fresh meetings take priority over
old retries; only one deferred retry is attempted per pass, including independent
speaker reconciliation. Removing or retrying a meeting task handles its preparation
and summary dependencies together. Removed work stays removed across discovery.
Legacy automatic AI cleanup jobs are retired without interrupting running/manual
previews. Held failures show Needs attention and no completed running progress bar.

Native diagnostics export adds controlled rejection categories and stage totals,
recent work state/phase counts, expired leases and bounded stage durations. It
exports no job IDs, names, messages, prompts, response bodies or checkpoint content.
No diagnostics are uploaded. Existing performance spans cover preparation, identity,
summary, validation, canonical writes and UI operations.

## Verification

The final full debug run passed **796 capture/backend tests and 182 Jottie tests**
with `AMANU_REQUIRE_LOCALVQE=1`. The optimized Jottie run passed all 182 reported
tests. Opt-in/live checks remain separate from these counts.

The tested arm64 pilot was packaged and installed in place as **0.6.5 build 465**.
Strict signatures, embedded-framework launch, macOS 14.2 compatibility and pinned
LocalVQE checks passed. The existing ad-hoc signing configuration and library
location were retained.

The packaged native fixture passed with **2,000 synthetic passages and 244 directory
entries**. Interactive checks covered personal microphone settings/name persistence,
per-recording personal override, preparation status and unknown reasons, directory
alias lookup, reassignment of both passages sharing a label, unchanged unrelated
speakers, inline text save and original retention. The fixture verified canonical
saved text and attribution, then shut down its owned process.

During native connection, the normal library opened briefly before it was closed
and the isolated fixture was selected. Startup discovery retired the eight obsolete
automatic-cleanup jobs and registered new summary-pipeline work. A final read-only
check showed no active live job. No real transcript was manually edited or retried;
no live provider, recording-permission, authentication or publication check was used
as validation. Jottie is left closed after the fixture.

The regression suite covers the original full merged-range duplicate rejection,
contradictory wording references with one repair, chunk recovery across ledger
restart, checkpoint cleanup, fresh-run tokens, diagnostic redaction, opt-out between
requests and before folder processing, fresh work arriving mid-summary, microphone
setup conflicts/corrections, unknown-channel propagation, technical acronyms,
fragmented introductions, split named questions and independent identity refresh
preserving a selected summary. Capture tests verify frozen setup in manifest,
clean-stop metadata and crash recovery.

## Historical audit: installed build 464

The following records the pre-change behaviour and evidence that motivated this
implementation. References to “currently” or “proposed” below describe that audit,
not the implementation above.

## Installed path (build 464)

1. The per-track Parakeet path optionally cancels microphone playback echo before
   ASR. ASR runs on microphone/system tracks; local speaker separation then maps
   timed words to provisional clusters on **both** tracks. Output can contain
   `me`, `me 1`, `me 2`, `me unknown`, `them 1`, etc. The microphone is not
   guaranteed to remain a single speaker. Anonymous clusters are not people.
2. Programmatic transcript echo filtering runs before transcript commit. With
   voice learning enabled, usable non-overlapping embedding windows are retained
   as encrypted local evidence before audio is settled/deleted.
3. Import commits the canonical meeting. The knowledge coordinator discovers
   separate cleanup-preview and summary jobs, then refreshes voice matches.
   Enrollment uses user-confirmed manual assignments to directory identities,
   not model guesses. Unknown windows can be retained without becoming named
   reusable profiles. Voice matching requires compatible evidence and sufficient
   independent windows, similarity, margin and coverage.
4. Automatic cleanup prepares deterministic filler/fragment proposals and asks
   Codex for additional edits and speaker suggestions. It saves a **draft**.
   It does not apply that draft before continuing. A failed cleanup does not
   prevent summary generation.
5. `CodexAnalyzer` combines summary generation, tags and text-based identity
   inference in one request. Validated candidates are reconciled only when the
   whole analysis is accepted. Thus there is no independent text-identity stage
   before the summary. Cleanup's speaker suggestions require manual acceptance.
6. Summary uses the current saved transcript, not the unapplied cleanup draft.
   Applying cleanup later changes the transcript revision, clears its selected
   analysis and sets `cleanupNeedsSummary`; regeneration is explicit. Manual or
   voice identity changes can make an existing summary visibly stale instead.
7. Folder freshness derives from a fingerprint rather than a queue-time flag.
   That fingerprint currently includes member transcript revisions and pending
   analyses as well as completed summaries. It can become stale before a new
   meeting summary exists. Context generation itself consumes only saved meeting
   summaries. The source change below removes pending transcripts from that fingerprint.

## Why the microphone loses the owner's name

`importAmanu` initially names the exact `me` label from the configured owner, then
removes that fallback when voice learning is enabled. `enrichedMeeting` also
applies the fallback only when voice learning is **off**, and only to exact
`me`, not numbered or unresolved microphone labels. This avoids trusting a shared
room microphone as one person, but it has no explicit personal/shared microphone
policy to replace the old assumption. The current settings have voice learning
and automatic matching enabled.

The recent 09:29 recording had 702 microphone passages: 99 voice-attributed and
603 without passage attribution at inspection. That does not establish that all
603 belong to the owner. It does establish that the current path leaves a large
gap between acoustic matching and usable identity presentation.

Audio device metadata records transport and terminal type; USB/Bluetooth/built-in
is not an ownership assertion. Cleanup receives recording context, but the summary
inference prompt does not receive it. The inherited `SpeakerNamer` is bypassed by
the production Jottie `PostProcessor.finish` route, which imports into the native
knowledge pipeline instead. Reading that inherited naming code alone would give
an incorrect picture of the active flow.

## Prompt audit

The cleanup prompt currently states: “Multiple acoustic labels can be the SAME
confirmed person. Do not split that person into extra speakers.” It does not
explicitly describe diarization under-segmentation/over-segmentation for unresolved
identities. The summary prompt permits within-label propagation and explains
shared channels, but does not clearly tell the model that different separated
labels may represent one person or supply recording setup as evidence.

The revised attribution contract should state that acoustic labels are provisional:
one person can span labels, and one unresolved channel can contain multiple people.
Do not infer attendee count from label count. Source track and identity are separate.
Use explicit microphone-usage settings, original timed passages, local match evidence
and introductions/question-response evidence; retain uncertainty when they conflict.
Target passage IDs must remain distinct from supporting evidence IDs.

The local acceptance logic is also brittle with fragmentation. Self-introduction
matching expects the introduction/name pattern inside one evidence quote. Named
question/response anchoring checks only the immediately preceding original segment,
which must contain both a question pattern and the addressed name. A question split
across short ASR passages, an interjection or residual echo can therefore prevent
acceptance despite broader conversational evidence. A separate attribution stage
needs a bounded conversation-turn view with exact mappings back to original
passage IDs, and validation across the cited adjacent evidence span. Changing the
prompt alone will not remove that code-level restriction.

## Proposed ordered pipeline

1. Capture recording setup, routes and original timed speech. Perform acoustic
   echo cancellation and ASR/separation locally. Preserve immutable source passage
   IDs and provenance. Retain qualifying unknown voice evidence only under the
   existing opt-in.
2. Apply conservative programmatic echo/filler handling without changing names,
   meaning or source IDs. Retain original text. Do not blindly remove repetitions,
   negatives or short answers.
3. Resolve identities on original timed passages: explicit manual corrections,
   confirmed recording setup, compatible local fingerprints, then a dedicated
   text-based inference stage for unresolved passages, using adjacent-turn evidence
   with explicit original passage mappings. Record source/confidence
   and conflicts separately. Never train voice profiles from AI-only guesses.
4. Consolidate readable turns only after identity boundaries are available. Permit
   confirmed same-person joins across acoustic labels; forbid joins across
   conflicting identities. Unresolved labels alone are insufficient evidence to
   join people. Validate the same logical passage/source representation shown
   to the model, fixing the merged-duplicate mapping defect.
5. Commit a prepared transcript/identity snapshot. Classify it as ready, ready
   with unresolved identities, or failed. Missing names must have a visible reason;
   they should not cause invented identities or an indefinite queue barrier.
6. Generate the user-prompt summary once from that committed snapshot. No identity
   discovery or transcript rewriting inside this request. Optional AI wording
   corrections remain separately reviewable and do not delay the first summary.
   The user confirmed this policy on 6 November 2026: conservative cleanup runs
   automatically; AI wording review stays optional. A later approved change marks
   the existing summary outdated and invalidates the appropriate downstream snapshot
   instead of silently mutating it or automatically launching another summary call.
7. Mark affected folders dirty after a new selected summary is committed, or a
   previously included summary is removed/moved/invalidated. Folder input should
   depend on eligible selected summary revisions, not intermediate processing
   counters or raw fragment changes that add no summary evidence.
8. At the scheduled folder interval, enqueue only changed folders, coalescing all
   new summaries since the prior interval. Consume committed summaries only.
   Explicit manual folder refresh remains available.

This makes conservative cleanup programmatic by default. AI remains useful for
ambiguous wording, incomplete sentences and nuanced duplication, but those changes
need a reviewable proposal rather than blocking every initial summary. A settings
choice should distinguish personal microphone, shared room microphone, and varying
setup, with a per-recording override retained in metadata. Device changes may
suggest a setup choice but must not silently assert who is speaking. Source-owner
attribution and biometric enrollment must remain separate decisions.

Each stage needs durable input/output revision stamps and states distinguishing
not attempted, deliberately skipped, completed with uncertainty and failed.
Only invalidate dependent stages; a naming correction must not restart ASR.
Persist validated section work and use bounded targeted repair, with no identical
whole-meeting retry loop. These are required parts of the redesign, not completed
features of the current queue.

## Folder cadence change implemented in source

- Default/minimum interval is three hours. Older shorter settings decode to three
  hours; longer custom intervals remain intact.
- A small schedule table in durable `work.sqlite` remembers the last check across
  restarts and coordinates multiple connections. The first automatic pass seeds
  the interval rather than immediately generating contexts.
- Queue processing, individual retries and bulk meeting-summary updates no longer
  force a folder refresh. Folder Update now is the explicit override.
- Folder fingerprints include only committed analysis revisions. A pending new
  transcript or its intermediate edits do not invalidate an existing context;
  committing its summary does. Removing or invalidating a previously included
  summary still invalidates the context. Both canonical and lightweight overview
  calculations use the same inputs.
- Existing folder fingerprints still prevent unchanged contexts being regenerated.
  Deferred folder jobs are attempted only during eligible folder passes; the normal
  job lease/retry protections still apply.

Validation: the full Jottie run passed with 166 reported tests, including the usual
opt-in skips. Four new tests cover default/legacy intervals, persistent/atomic
schedule claims, no early folder jobs across coordinator restart, stale-context
retention, explicit refresh and invalidation only when summary evidence changes.
The running app and live library settings were
not changed, no real transcript was edited or submitted, and no live provider
check was performed.
