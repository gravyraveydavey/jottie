# Jottie macOS pilot

## Automatic edited transcripts

With Codex analysis enabled, new Parakeet captures use one AI pass to reconstruct
readable, speaker-attributed turns and a second to summarise the saved edit. The
recorded source remains available. Queue shows section progress and distinguishes
summary reference failures from provider failures. See [Processing pipeline](processing-pipeline.md).

## Google Workspace compatibility

Google Calendar uses the existing selected-calendar EventKit integration after the Google account is synced through macOS Internet Accounts. A separate opt-in Google Meet notice and bundled Brave/Chrome/Edge companion can post the saved plain-text notice into a matching joined call after recording starts. Microsoft calendars, Teams notices and file publishing remain independent. The companion uses short-lived recording authorization and durable per-occurrence reservations; unsupported chat controls and uncertain delivery use manual copying. See [Google setup, scope and validation](jottie-google.md). Live Google consent, installed browser-host discovery and actual Meet chat delivery remain separate checks.

## Teams recording announcements — 18 November 2026

Settings → Integrations → Microsoft now offers an opt-in Teams recording notice with a custom plain-text message, a 2,000-character limit and Reset default. Teams chat access has a separate explicit connection using delegated meeting-read and chat-send scopes; it does not broaden file-publication permissions. Messages appear under the connected user's Microsoft identity.

Only a successfully started recording, an unambiguous current invitation from selected calendars and native Teams microphone activity can initiate automatic posting. Browser calls use Copy notice. Recording pause/stop, changes to message/account/registration/calendar consent and ambiguous invitations are checked before the write. Copying switches that recording to manual sending. Durable reservations in work.sqlite prevent repeated notices across recordings, restarts and index rebuilds, while recurring occurrences get separate notices. Unknown send results retain their reservations and require checking the chat before sending manually.

Validation: the Jottie library suite passed with 211 reported tests; all 45 focused auto-recording, recording-session and Teams capture tests passed. Synthetic Graph tests cover custom Unicode/multiline content, opt-out, membership/lookup failures, concurrent writers, recurring meetings, cancellation and uncertain delivery. The native message-editor/settings layout was rendered and visually inspected. Capture-wide attempts exited without a completion summary during inherited AppKit suites, so those attempts are not counted as a full capture-suite pass.

The optimized arm64 local pilot was packaged and replaced in place as 0.6.5 build 466 using the existing ad-hoc signing configuration. Signature, embedded-framework CLI launch and macOS 14.2 compatibility checks passed. Automatic Teams activity detection requires macOS 14.4 or later. Jottie is left closed; the feature remains off until configured. Live Microsoft consent, Keychain recovery and actual Teams chat delivery were not exercised. See [Microsoft setup and limitations](jottie-microsoft.md#teams-recording-announcements).

## Background queue and context consolidation — 4 November 2026

Manual speaker correction filters calendar invitees, including external guests, alongside the cached BambooHR directory. Both the correction sheet and inline picker search names, email addresses and matched directory aliases/job titles, without duplicating a directory match already shown under Calendar.

Folder context is an edited snapshot of the project: each new summary rewrites the previous snapshot and may remove obsolete actions, questions, decisions and updates. Omitted entries are no longer automatically appended again. Processed meeting revisions are tracked separately from retained evidence so deliberately pruned material does not get replayed on the next update. Retained claims still require valid summary evidence. Context uses neutral project prose without speaker quotations or speech attribution. The folder view leads with the current position and relevant outcomes; it no longer repeats the latest three meeting summaries. Copy/export keeps readable prose, with structured provenance retained in canonical context JSON and source meetings linked separately in the UI. Existing contexts refresh under the revised context policy.

Summary generation requested during other processing is durably queued and acknowledged in the manager. Repeated requests coalesce, and queued work is picked up after the active operation. Meetings without generated analysis use “Generate summary” and a sparkle icon; existing generated summaries use “Regenerate summary”. Previous summaries remain available during processing.

With Codex analysis enabled, newly imported or processed transcripts register separate cleanup-preview and summary jobs before execution. Cleanup suggestions are prepared first; the summary uses the saved transcript. Cleanup changes still require review and application, followed by explicit summary regeneration when text changes. Automatic cleanup failures retain retry state. The analysis toggle describes both background tasks, and disabling analysis prevents automatic text processing.

Pending, deferred and held background jobs can be removed from Queue. Removal persists in the work ledger and survives discovery, restart and search-index rebuild; an explicit generation/cleanup request can revive that work. Active jobs retain their leases. Pending transcription jobs can also be removed: their audio stays on disk, removal survives rescan/restart, and an explicit re-transcription request restores eligibility. Removal acquires the capture claim and cannot interrupt active transcription.

Validation: the full macOS capture/backend suite passed with 795 reported tests and LocalVQE required. The final Jottie run passed with 146 reported tests, including the new queue, context-pruning and calendar-search regressions; the six focused capture queue/transcription checks also passed. Synthetic native UI checks verified first-generation wording/icon, queue confirmation during active processing, removal, calendar-guest filtering and the consolidated folder layout. No live Codex, calendar, BambooHR or Microsoft requests were used.

The local arm64 pilot was packaged and replaced in place as 0.6.5 build 463. Code-signature verification, embedded-framework launch and macOS 14.2 compatibility checks passed. This remains a local ad-hoc-signed build.

The capture pipeline remains in the inherited executable target. New work is isolated into models, library persistence, knowledge processing, SwiftUI and MCP targets. JSON contracts are version 1; Windows should implement these contracts rather than sharing macOS view code.

## Voice fingerprinting pilot

See [Local voice fingerprinting roadmap](voice-fingerprinting-roadmap.md) for the opt-in capture/enrollment pipeline, correction-driven re-evaluation and staged human testing. This adds reusable encrypted local voice evidence; it is separate from text-only speaker reconciliation.

## Persistence contract

The meeting.json file is the meeting commit marker and includes complete source text, speaker corrections, logical assignment and selected analysis revision. Analysis files and readable projections are written before that marker. Folder IDs never derive from names. A manually filed meeting remains manually filed on re-analysis.

The library actor serializes in-process writers; a filesystem lock coordinates writers in different processes. SQLite transactions protect durable job leases. A missing or corrupt search index is rebuildable; never delete work.sqlite to repair search. An interrupted revision can leave an unused analysis file, which is harmless because meeting.json selects the current revision.

Folder knowledge fingerprints the current subtree and meeting revisions. Source removal or a changed revision invalidates incremental context, forcing reconstruction from current evidence. Current context remains readable and visibly stale until replacement succeeds. Empty folders get an explicit empty context. Historical context remains local.

Codex uses ChatGPT authentication, an isolated temporary working directory, ephemeral sessions, schema-constrained output and disabled tools/integrations. Invalid evidence or tool calls reject the result. Prompts contain only prepared meeting content and folder labels. No fallback to APIs or other providers is performed.

## Codex summary settings and checks

The app menu's Settings command and the library's gear open the same Jottie settings. General contains appearance, identity and startup preferences. Recording groups capture, transcription, voice learning and models. Summaries contains analysis/model choices and advanced prompts. Integrations groups calendar, BambooHR, Codex, Microsoft and MCP connections. The shared Advanced switch reveals specialist controls and voice diagnostics. See [settings layout](settings-layout.md). See [directory, Trash and settings details](bamboohr-and-trash.md). The old Amanu provider-chain controls are hidden because they do not configure Jottie's native workflow.

Check Codex performs local version and sign-in checks without submitting a transcript. Test connection submits one small invented prompt and validates a structured response using the same runner as summaries. The equivalent CLI commands are `jottie codex` and `jottie codex --test`. Authentication checks use the CLI's `login status` command; see the [official CLI reference](https://learn.chatgpt.com/docs/cli/reference).

Discovery is shared by the recorder diagnostics and the analysis pipeline. It checks PATH, common installer locations, current and older ChatGPT/Codex desktop bundle layouts under both Applications directories, then the login shell. An explicit executable overrides automatic discovery. Processes preserve the Codex authentication location while removing inherited API keys.

On upgrade, an explicit `summary.backend: codex-cli` in Jottie's capture config enables native analysis only if summaries were not disabled and library settings have never been saved. Existing library settings, including an opt-out or edited prompt, always take precedence. Saving Jottie settings immediately schedules outstanding analysis; existing completed analyses regenerate only on request.

General settings now offer model and reasoning-effort selection. The model menu comes from the selected CLI's bundled catalog; account availability is still checked by Codex. A model-ID field supports models absent from that catalog. Blank choices use the isolated CLI/model defaults. The same choices apply to meeting summaries, tags, connection tests and folder context; completed meeting analysis is regenerated only explicitly. See the [official per-run configuration reference](https://learn.chatgpt.com/docs/developer-settings).

The Summary tab edits separate meeting-summary and folder-context prompts, each with preview/reset. Folder prompt/model changes mark context stale and rebuild it from the current subtree's structured meeting summaries. The reducer accepts `MeetingSummary` inputs, which contain no transcript field, and may cite only evidence already present in those summaries. Its prompt payload carries summary prose and source IDs, without transcript evidence quotations. Removals and changed source revisions continue to force reconstruction. Tags are capped at ten including the primary tag; analysis receives the existing tag catalog and normalises equivalent labels before saving. Existing over-limit records receive a local capped revision during reconciliation; the original revision stays in history and no Codex call is required.

## Import and processing

The top Import button accepts individual audio/video files as well as transcripts; the duplicate Import navigation item has been removed. All meetings includes unfiled meetings, and recording and AI filing behaviour are unchanged. Trash is a separate recoverable collection with 48-hour retention. Import accepts folders recursively and individual `.md`, `.markdown`, `.txt`, `.doc` and `.docx` documents, with one document per meeting. Word conversion runs locally using macOS textutil and only extracted text is retained. UTF-8/UTF-16 text and original Markdown content are preserved. Original files are untouched, repeated documents are deduplicated, updates retain manual filing, and unreadable files are reported while other documents continue. Legacy Amanu meeting bundles still import once with their existing summary/metadata, without also importing their Markdown projections or audio. Hidden files, symlinks, packages and Jottie's own library are excluded from scanning.

The expandable processing panel reports `Processing X of Y items (%)`, using successful completions from the current work set rather than unrelated historical jobs. Deferred/failed work stays in the expanded detail with retry controls; a failed item does not advance the completion percentage. Hover tooltips describe manager actions. The Queue page displays real outstanding work and its progress, including media conversion and unfinished transcription sessions with retry controls. See [Media import and speaker testing](media-import-and-speakers.md) for supported inputs and current diarization limits.

### Summary regeneration feedback — 30 October 2026

**Regenerate summary** in a meeting updates only that meeting using the saved prompt and Codex settings. The previous summary remains readable until the new revision is durably saved. Explicit regeneration now registers an analysis job in the same durable ledger as automatic analysis, refreshes Queue immediately, and retains failures for retry even when a previous summary exists. Prompt edits alone still do not regenerate completed summaries.

The summary button, Summary tab and meeting preview tile show a spinner for the meeting being updated. The tile also identifies summary generation or transcript cleanup in text. Summary status follows that meeting's job rather than the global busy flag, and failures direct the user to Queue. The top-bar **Update all summaries** action remains library-wide, refreshing missing/outdated meeting summaries and folder contexts. Its idle badge counts both types of outstanding updates; it is hidden during other operations so a single-meeting update does not appear to be processing the whole library.

## Transcript cleanup and recording context

Manual cleanup appears in Queue as a running **Transcript cleanup preview**, with completed-section progress shared through the durable work ledger. The Transcript and Cleanup suggestions tabs show spinners while that meeting is being cleaned; both transcript views show the current section and offer cancellation for this app's operation. Completed cleanup counts toward the current processing batch and opens its review. Failed or cancelled cleanup leaves the saved transcript unchanged and does not trigger automatic retries or another upload; start a fresh request from Cleanup suggestions.

The Transcript tab now provides nested Original transcript / Cleanup suggestions views, manual reviewable Codex cleanup and editable recording context. Cleanup joins fragments from the same confirmed person, removes hesitation fillers and repeated starts, and keeps the first timestamp plus links to every original fragment. Options include a confirmed speaker count and separate cleanup instructions; Overwrite transcript applies the reviewed preview without a modal dialog. Capture stores device names, connection/terminal types and route changes without changing audio routing or disabling local echo protection. User-confirmed playback and notes remain distinct from detected facts. Cleanup proposals cover wording, cross-track echo duplicates and separately selectable, evidence-backed speaker suggestions. The original transcript, applied cleanup revisions and earlier analyses are retained, while reviewed text becomes the selected transcript for search, exports and explicit summary regeneration. Automatic summaries remain paused for an applied/restored cleanup until explicitly requested. MCP can retrieve both current and original passages. See [Reviewed transcript cleanup](media-import-and-speakers.md#reviewed-transcript-cleanup--29-october-2026) for validation, privacy and recovery details.

## MCP connection fields

Use Name **Jottie** and Description **Search local meeting summaries, transcripts and folder knowledge**. Connection is a **local stdio command**, launched from the copied `mcp_servers.jottie` configuration. Authentication is **none** for this local connection: access is limited by the macOS account and file permissions. Codex sign-in is separate and used only for analysis.

The Codex dialog's **Server URL / Tunnel** choices describe other transports; neither is an address for this stdio service. When the dialog has no command transport, paste the copied block into Codex Settings → Configuration → config.toml. It includes the current executable and exact library directory. Jottie does not create a tunnel or expose an HTTP endpoint. [Codex configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference) documents the distinction between `command`/`args` and `url`. Remote/tunnel setup remains a later phase.

## Custom UI scope

See [Custom interface feasibility](custom-ui-feasibility.md). A custom component system is feasible in SwiftUI without replacing the backend or stack. The supplied prototype is now implemented natively; see [Native interface implementation](native-ui-design.md) for scope, interaction mapping and known differences.

## Feedback pass verification — 26 October 2026

The full suite passed with 767 inherited Swift tests and 32 Jottie tests; the optional offscreen UI preview was skipped. The Python suite ran 26 tests with two optional skips. New coverage includes settings migration/model arguments, CLI model catalog parsing, summary-only folder payloads, prompt invalidation, evidence restrictions, capped/reused tags and retained historical revisions, recursive text/Word imports, deduplication/manual filing and batch progress. A live invented connection-test prompt succeeded with explicit `gpt-6.1-sol` and `low` reasoning selections. No real transcript was submitted for this test. Interactive checks of the newly added controls and tooltips remain part of the pilot's manual QA.

Verified on 26 October 2026: the final packaged app discovered the ChatGPT-bundled Codex CLI 0.163.0-alpha.10.2 with a minimal `/usr/bin:/bin` PATH, confirmed ChatGPT sign-in and received a valid structured response to an invented connection-test prompt. The 767 inherited Swift tests and all 24 Jottie tests passed (the optional offscreen UI preview was skipped). Recording and transcription were idle before the previous development instance was closed and replaced. This check did not submit a real transcript.

## Menu bar placement — 29 October 2026

The menu bar uses Jottie's medium-weight waveform, with template rendering while idle and red/orange recording states. The inherited status window and About window use the same mark.

A missing icon on the development Mac was caused by placement outside the MacBook's usable status-icon region, despite both the app and macOS visibility switches being enabled. Temporary diagnostics found the item at x=604; the screen's auxiliary top-right region began at x=825. Giving the item a stable `JottieRecordingStatus` autosave name and seeding its initially unset preferred position from the right edge moved it to x=1260. The seed is applied only when no saved position exists, preserving subsequent user rearrangements. Tests skip real status-item preferences and check seeding/preservation in an isolated defaults suite.

All eight focused menu/setup tests passed, along with the native build, packaged launch, signature and macOS 14.2 compatibility checks. Temporary geometry diagnostics were removed after the live placement check. The user separately confirmed that the soundwave is visible in the menu bar and its menu opens correctly.

## Manual verification

Use invented meeting data for development. Confirm these flows before treating the pilot as ready for daily use:

1. Build/sign Jottie.app, launch through LaunchServices, complete its own permission prompts, and check Amanu's settings and grants are unaffected.
2. Record a synthetic conversation, stop it, and confirm transcript durability followed by audio deletion. Repeat with an interrupted recording and a deliberately unavailable transcription model.
3. Enable Codex explicitly. Verify analysis, primary-tag routing, unknown/duplicate aliases, manual drag filing and regeneration after a prompt change.
4. Import the same Amanu fixture twice. Verify one meeting, unchanged source bytes and no copied audio.
5. Search accented text, filter by tag/date/subtree, select multiple records and export Markdown.
6. Move an analysed meeting between folders. Force context refresh and check both ancestor chains, source links, open actions, pending decisions and old-folder removal.
7. Restart after a deferred job; check its retry status and use Retry. Disable analysis and confirm transcription still works.
8. Start the MCP service with the GUI closed. Use a real MCP client to initialise, list tools, search, fetch paginated transcripts and inspect context freshness.
9. Follow Microsoft onboarding with an approved test destination. Check immutable revisions/current projections, interruptions, offline retry, remote edit conflicts and destination/account mismatches. No audio or capture log should appear remotely.

Local automated tests do not establish that microphone/system-audio TCC grants, Codex account access or Microsoft tenant consent work on another machine. Windows changes require the connected Windows host, a verified source branch, native builds/tests and GUI checks per AGENTS.md.

## Pilot boundaries

- macOS Apple Silicon local transcription; no cloud-audio fallback.
- Single-user folder knowledge and publishing, not shared multi-writer project memory.
- Folder hierarchy is logical metadata. Exports and remote projections are portable views.
- Failed/sensitive publication stays local and visible in processing status. No remote deletion or two-way edit ingestion.
- No inherited analytics endpoint or updater feed. Public release automation must be configured for Jottie before publication.
- The standalone library command opens text data without starting capture; the default app starts the recorder as well.

## Initial verification — 26 October 2026

The macOS arm64 build and automated suites passed: 767 inherited Swift tests, 15 Jottie tests, and the Python packaging-script suite (23 tests, 3 optional skips). The full Swift pass required the pinned LocalVQE runtime/model; the model digest, universal native library and synthetic audio processing were verified.

A separate stdio client initialised MCP, listed all five tools, searched an empty synthetic library and confirmed no files were created there. The SwiftUI hierarchy also rendered with invented meeting data. This offscreen render does not reliably capture native controls and does not establish interactive GUI correctness.

The local bundle at .build/Jottie.app is ad-hoc signed, arm64, and passes the macOS 14.2 compatibility check. It is a development pilot, not a notarised public release. Local packaging reused the installed Amanu app's matching pinned LocalVQE runtime and SHA-verified model; the normal source-build route still needs CMake and the asset compiler.

The first bundle crashed before application startup: its ad-hoc signature enabled the hardened runtime, whose library validation rejected MSAL because ad-hoc code has no signing team identity. Local ad-hoc packaging now explicitly clears runtime flags; builds signed with a real identity retain the hardened runtime. The rebuilt app passed the executable launch check and started through LaunchServices, remaining running with its normal startup message. This verifies startup, not recording or interactive workflows.

Every `make app` now runs `scripts/verify-app-launch.py` against the finished signed bundle, from a temporary working directory without DYLD environment overrides. It requests CLI help, so it exercises framework loading without starting capture. Three macOS integration tests cover successful framework loading, the hardened/ad-hoc failure and corrected signature, and missing embedded frameworks masked by developer environment paths. The updated Python suite ran 26 tests with two optional skips.

The Computer Use connection timed out, so interactive GUI validation could not be completed. Real microphone/system-audio permission flows, live Codex analysis, Microsoft tenant consent/sign-in and actual SharePoint publication remain unverified. No real meeting content was submitted to providers during development.

On this machine, standalone Command Line Tools did not automatically discover Swift Testing's macro plugin. The test invocation supplied the installed testing/libTestingMacros.dylib through Swift's load-plugin-library compiler option. An ordinary configured Xcode toolchain should use the standard command in the README.

## One manager window and development rebuilds

The meeting/transcription manager is Jottie's only main window. It contains recording status, elapsed time, pause/resume, automatic recording and an expandable live transcript. Launch, Dock reopen, menu commands and second-instance activation reveal that same window; reopening never toggles it away. Closing it leaves recording/background work running. Settings and first-run permission dialogs remain auxiliary windows or sheets.

`make app` assembles and verifies a hidden staging bundle before replacing `.build/Jottie.app` at its existing path. `make run-app` then opens that bundle through LaunchServices. Use `APP=/absolute/path/Jottie.app` consistently if choosing another installation location. A failed verification leaves the installed bundle untouched; a failed replacement restores it. The installer checks capture claims and live work leases before gracefully closing a running development instance. If work is active, finish it or quit Jottie and rerun the build. It never force-kills a recording, creates a permanent backup app, or resets permissions. The obsolete sibling `Jottie-update.app` is removed after successful installation.

Keep the bundle identifier `com.gravyraveydavey.jottie` and use the same signing identity across builds (`make SIGN_ID="Apple Development: …"`, or the distribution identity). Library files, Keychain configuration and capture preferences remain outside the bundle and are not replaced. In-place replacement alone cannot guarantee TCC grant persistence with ad-hoc signatures: their code requirement can change when the executable changes. No valid code-signing certificate was available on the development Mac during this update, so local pilot builds remain ad-hoc signed. Configure a persistent Apple signing identity for dependable permission continuity. The installer refuses to replace an app signed by a team with an ad-hoc build or another team's signature.

Verification on 27 October 2026: 767 inherited Swift tests and the existing 32-test Jottie run passed (the optional preview was skipped), followed by the new manager close/reopen regression test. All 30 Python tests passed with two optional skips, including replacement rollback, active capture protection, signing-team protection and duplicate-bundle cleanup. The final arm64 pilot bundle passed signature, loader and macOS 14.2 checks. LaunchServices opened one canonical Jottie process; only `.build/Jottie.app` remains. Real recording permissions and capture were not re-tested in this pass.

## Prototype-based native workspace

The native manager now follows the supplied Jottie frontend prototype. Settings and Queue live within the same manager window. Stars and manual speaker job titles are stored in canonical meeting metadata; older records remain compatible. Existing summary revisions, local transcription, capture/recovery, filing, exports, evidence and MCP behaviour remain available. See [Native interface implementation](native-ui-design.md) for exact screen mappings, keyboard/drag interactions, provenance-related differences and verification.

## Manual transcript editing — 30 October 2026

Click a passage directly in the Transcript tab to edit its wording. Only that passage becomes a text field; leaving the field saves it. Escape cancels that edit. Failed edits stay in an in-memory draft with retry/discard controls. Click a speaker label to open an anchored candidate list; selecting a name reassigns every passage with that acoustic speaker label and closes the popup. Calendar invitees appear first, including external guests; typing searches the full synced BambooHR directory by name, alias, email or job title. A free-form name is also accepted. The Speakers tab retains its detailed passage-level correction tools.

The transcript toolbar contains Clean up transcript and an overflow menu. Cleanup opens a compact popover with fragment joining, filler removal, optional confirmed speaker count, additional instructions and a Clean up action. Progress, cancellation and reviewed cleanup suggestions use the existing work ledger. Recording context, original/current comparison, restoration and cleanup history remain available from the overflow menu. Summary, Transcript and Speakers share the same content width and padding.

Inline saves compare the edited passage's original text, allowing edits to different passages and speaker corrections to complete independently. Conflicting changes to the same passage are rejected. Text corrections retain timestamps, acoustic labels, passage IDs, original capture text and earlier transcript/analysis revisions. Speaker corrections also apply to the original fragments of merged passages. Search, copy, exports and MCP use saved corrections. Text changes clear the selected analysis and pause automatic summarisation until explicit regeneration; manual filing stays intact. Directory autocomplete uses the local cache without uploading transcript text.

Validation: the macOS Jottie suite passed with 109 reported tests, including eight skipped opt-in checks. Ten editing tests cover atomic persistence, history and original retention, search/export, conflicts, independent inline saves, merged-source attribution, explicit unknown speakers, reassignment of all instances of one acoustic label, calendar candidates and full-directory autocomplete. Interactive checks use synthetic meetings, a local directory and a mocked cleanup runner; no live calendar, BambooHR or Codex requests are needed.

Interactive verification passed for immediate typing, Escape cancellation, saving when clicking outside or moving to another passage, anchored alias lookup, one-click reassignment of all matching labels, unchanged unrelated speakers, original-text retention, and cleanup options reaching a mocked runner. Short and long detail tabs retain a scrollbar gutter, common padding and fixed-weight tab labels. The tested arm64 pilot was packaged and installed in place as 0.6.5 build 460; signature, embedded-framework launch and macOS 14.2 compatibility checks passed. The real app was reopened on the transcript tab without changing meeting content.

## Speaker, tree and summary refinements — 30 October 2026

Speakers now leads with the speaker cards; the detected-speaker introduction, shared-channel note and permanent regeneration instruction are removed. A compact regeneration notice appears when manual speaker identities, the calendar assignment or matched directory details differ from the selected summary's identity inputs. The basis is retained in meeting metadata, excludes directory sync timestamps, and is updated only when analysis is applied. Analysis started before an identity change does not incorrectly clear the notice. Successful calendar selection no longer adds a redundant global regeneration message.

The transcript toolbar uses a native vector broom icon and the small “click speaker label or text to edit” hint. Folder rows are 30 points high, with 18-point indentation, no inter-row gaps, and continuous branch lines aligned with the parent folder icons. Ancestor branches continue through nested descendants and stop at the final sibling; collapsed children do not leave stray connectors.

The main and imported summary bodies render CommonMark blocks natively. Nested unordered and ordered lists retain indentation, numbering, hanging wraps and continuation paragraphs, while inline bold text and links remain styled. This is a display change: existing summary text renders immediately without regeneration, and copying/exporting still preserves its original Markdown.

Validation: the Jottie suite passed with 114 reported tests, including eight skipped opt-in checks. Five new tests cover nested list formatting, continuation paragraphs and links, tree topology/collapse, durable notice lifecycle and directory timestamp stability. Synthetic GUI checks confirmed the rendered summary, connected condensed tree, removed speaker copy, broom/hint and notice appearing after reassignment then clearing after mocked regeneration. The arm64 pilot was installed in place as 0.6.5 build 461 and reopened; code signatures, embedded-framework launch and macOS 14.2 compatibility passed. No live Codex, calendar or BambooHR requests were used for validation.

## Library performance architecture — 5 November 2026

The manager now browses a lightweight SQLite catalog and loads canonical meeting detail on selection. Speaker saves refresh the committed meeting directly; changed voice inputs schedule independent reevaluation. Window polling reads revision/progress state without running maintenance. Voice scoring runs off the library actor/lock and unchanged inputs reuse its report. Directory access is shared and alias search is prepared per directory revision.

The disposable search projection has versioned migrations, individual source stamps, incremental reconciliation, indexed date/folder/action lookups, direct FTS row IDs and cursor paging. Recovery preserves canonical content and durable work/receipts. An unusable projection is served from memory without automatically deleting a potentially in-use database. Settings → Advanced can export bounded, content-free local performance measurements; upstream analytics remain disabled. See [performance architecture and validation](performance.md).


### Performance pilot installed and checked — 5 November 2026

The tested local arm64 app was installed in place as 0.6.5 build 464 after Jottie was quit. Signature, embedded-framework launch, macOS 14.2 compatibility and LocalVQE checks passed. Direct Computer Use verification of the packaged app passed against 2,000 synthetic passages and 244 directory entries: speaker alias lookup/reassignment, attribution persistence, inline text save/original retention and native diagnostics export. The speaker-save span measured 98.3 ms in this run. Settings and library directories were retained. See [the verification record](performance.md#installed-build-and-interactive-verification--5-november-2026).

### Prepared transcript pipeline — 6 November 2026

Automatic summaries now follow a durable preparation stage: explicit microphone
setup and local voice matches, separate evidence-based speaker reconciliation,
conservative local filler/echo handling and identity-aware fragment joining, then
summary from the committed prepared transcript. AI wording cleanup remains an
optional review. Existing summaries are retained until explicitly regenerated.

Recording settings support personal/shared/varies microphone use, a capture-time
snapshot and per-recording override. Source ownership is separate from biometric
enrollment. Unknowns, conflicting evidence and preparation status are visible in
Speakers. The prompt warns that speaker separation may split or merge people.

Validated AI sections checkpoint for recovery, get one bounded repair, and check
consent before every new request. Fresh work takes priority over deferred retries;
held jobs show Needs attention. Optional cleanup uses typed operations and full
merged-source time ranges. Diagnostics export controlled rejection counts and
work timings without transcript content or job identifiers.

Folder cadence has a persistent three-hour minimum/default. Queue/retry/bulk
summary processing respects it; folder Update now overrides it. Pending transcripts
do not invalidate folder context; committed summary evidence does.

The full debug run passed 796 capture/backend and 182 Jottie tests with LocalVQE
required; the optimized Jottie run passed all 182 reported tests. The tested arm64
pilot was installed in place as 0.6.5 build 465, preserving its signing configuration
and data locations. Signature, embedded-framework launch and macOS 14.2 checks
passed. The packaged native stress fixture passed settings/override, preparation
status, alias reassignment and durable text editing with 2,000 passages and 244
directory entries. No live provider or publication check was used as validation.
Jottie is left closed. See [the implementation and recovery contract](processing-pipeline.md).

### MCP meeting repair and Codex compatibility — 13 November 2026

The stdio adapter accepts structured experimental client capabilities from Codex.
The pinned SDK models these as string values; Jottie ignores unsupported experimental
values before SDK decoding, without changing standard capabilities or tool arguments.

Connections remain read-only by default. `--allow-writes` exposes transcript import,
transcript replacement and calendar assignment; Integrations → MCP can copy either
configuration. Restart the connection in Codex after changing its executable/arguments.
Imports use a caller-supplied UUID for retry safety. Edits compare the complete meeting
revision, including metadata, under the existing cross-process library lock.

Transcript replacement retains the combined original, source Markdown and complete
pre-edit meeting snapshots. It preserves the meeting UUID and logical filing, clears
obsolete summaries and passage/voice assignments, and pauses automatic analysis until
explicit summary generation. Capture rediscovery cannot overwrite an MCP replacement
or reinstate its obsolete imported summary. A timestamp offset supports correcting
split recordings without inventing passage end times or speaker identities.

Calendar lookup uses only selected calendars and existing macOS permissions, with no
permission prompt from MCP. Assignment uses an invitation returned on the same
connection or a verified connected-calendar snapshot for a selected calendar. It
stores participant context separately from speakers and optionally
adopts its title/start. No calendar event is modified. MCP edits do not invoke Codex,
change permissions, enable publishing or contact Microsoft Graph.

Validation: the macOS Jottie suite passed with 188 reported tests and 11 opt-in
checks skipped. Six new tests cover retained combined records, concurrent GUI
edits, retry/Trash-safe imports, timestamp shifts, selected-calendar assignment,
structured Codex handshakes and capture rediscovery. A separate stdio client
verified initialization with structured capabilities, tool discovery, import/retry,
replacement, original retention, pagination, connected-calendar snapshots and search
using only a temporary synthetic library. Default connections rejected writes.
Live EventKit access was unavailable to the standalone MCP process; a separately
connected calendar supplied the verified invitations for the requested local repair.
The main app remained running and its active recording was left intact.
The final focused MCP run passed all nine tests after the calendar scope check was
moved inside the library lock. Native UI verification showed both corrected titles,
12 November calendar times, 79 total meetings and the second transcript beginning
at 00:42. Codex's configured connection now points at the tested development CLI
with `--allow-writes`; the existing chat retains its failed client until the user
restarts that MCP connection in Codex settings.
