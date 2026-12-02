# Queue investigation — 6 November 2026

The live queue contained ten held jobs, all at five attempts. No job was pending,
deferred or running. Computer Use confirmed the queue displayed fully filled
cleanup bars and “Preparing review…” alongside the failure messages and Held
badges. The application was running; no analysis subprocess was active at the
process inspection.

| Outstanding work | Count | Saved failure |
| --- | ---: | --- |
| Cleanup preview | 5 | Only duplicates or hesitation-only passages may be removed. |
| Cleanup preview | 2 | A removed duplicate must reference nearby retained speech. |
| Meeting analysis | 3 | Invalid speaker attribution scope or confidence. |

This is exhausted retries with misleading progress, rather than evidence of a
SQLite lock or a process hanging during finalization. `WorkLedger.begin` refuses
held jobs; the runner continues past them. The last cleanup failure's retry
timestamp was 5 November at 23:01 UTC. A held job does not automatically resume
at that timestamp. The timestamp represents backoff scheduling and is unused
once the retry limit holds the job.

All 48 completed capture folders were accounted for: 45 had canonical imported
meetings, three were in the retired-source set, and zero were awaiting import.
The library contained 53 meetings. The newest meeting had a saved summary after
three attempts and a held cleanup preview; the next newest had both a saved
summary and cleanup preview. Thus the remaining jobs had not prevented all newer
work from completing. Four meetings lacked generated analysis: three held
summary jobs and one record with the explicit cleanup-needs-summary flag.

## Why it looks stuck

`WorkStatus.sectionProgress` derived a label entirely from retained section
counters, without checking job state. Completing model calls sets every section
counter before final validation and canonical save. When validation fails,
`fail` retains those counters for diagnostics. Queue then displays “Preparing
review…” and 100% even though the job is held. It also calls the entire set
“pending”, including held jobs. Process queue cannot revive held jobs; an explicit
retry is required. Cleanup's existing action opens cleanup options rather than
silently resubmitting a transcript.

## Why the attempts fail and consume time

Cleanup's model schema permits an empty wording replacement or a duplicate
reference that the final safety validator rejects. The prompt asks for nearby
duplicates without stating the validator's exact two-second timing bound.
Validation runs on the combined proposal after all model sections return. One
bad deletion or duplicate can therefore invalidate all sections' work.

Summary output includes optional speaker candidates. One candidate with a
nonexistent acoustic label, a passage assigned to the wrong label, an invalid
confidence, or an unsupported basis rejects the whole analysis. The ledger's
combined error does not distinguish those fields. There is insufficient retained
evidence to identify which particular field failed in the three real responses:
the runner intentionally removes temporary model output after each call.

Automatic retries rerun the same inputs without validation feedback or saved
successful section checkpoints. A single runner handles each batch sequentially;
each Codex call has a 30-minute timeout and these settings use high reasoning
effort. New arrivals can wait for the current batch, and failed full reruns can
consume substantial time. The existing ledger lacks start/finish/duration history,
so the exact overnight allocation cannot be reconstructed. This is a plausible
explanation for the time taken, not a measured duration for these individual jobs.

## Immediate correction

Show section progress only while the job is running, retaining counters for
diagnostics. Label held work “Needs attention”, report the count as outstanding,
and make it explicit that exhausted retries do not prevent new work. Preserve
failed jobs and transcripts. Do not automatically revive or discard the ten
held jobs as part of diagnosis.

Synthetic regression checks cover the misleading label and processing a fresh
capture through cleanup and summary while old cleanup and summary jobs remain
held after five attempts. See `Tests/JottieTests/BackgroundQueueTests.swift`.
The label test failed with “Preparing review…” before the state guard was added;
the pipeline test passed with the existing scheduler. After the display correction,
the full Jottie run passed with 162 reported tests, including the usual opt-in
skips. The correction is in source only; the running build has not been replaced.

## Recommended follow-up

1. Validate cleanup per section against the canonical sources, including
   cross-section duplicate dependencies. Return precise, content-free rejection
   codes. Permit one bounded repair call with the specific validation feedback;
   keep the original transcript and reject the result if validation still fails.
   State the exact deletion, timing and acoustic-label constraints in prompts
   and constrain response schemas to IDs/labels from the submitted input.
2. Persist validated section checkpoints, keyed by transcript, cleanup context,
   prompt, model and settings revisions. Resume only the failed section after a
   restart or retry. Revalidate the combined proposal before making it reviewable;
   do not relax deletion or evidence validation.
3. Validate summary content and speaker inference independently. A rejected
   optional identity suggestion should be repairable or omitted with an explicit
   warning while a fully evidence-validated summary can still finish. Preserve
   manual/voice assignments and never accept unsupported identity claims.
4. Schedule individual eligible jobs between maintenance/import passes, with fresh
   work ahead of deferred retries and a bounded retry budget. This prevents an
   expensive retry batch delaying new work without immediately increasing provider
   concurrency.
5. Record local enqueue/start/finish timestamps, next retry, lease expiry,
   section number, provider/validation/commit phase, elapsed time, outcome and
   validation reason codes. Export bounded aggregates without prompts, responses,
   names or transcript text. Show “waiting for provider”, “validating”, “saving”,
   “retry scheduled” and “needs attention” distinctly. Warn on elapsed running
   time or an expired lease rather than interpreting a complete section bar as
   success.

This investigation used read-only inspection of the live library and native
queue, plus mocked providers and temporary synthetic libraries. No real transcript
was edited, retried, sent to a provider or removed. The running installed app was
not replaced or restarted.

## Source-contract follow-up

Two temporary Swift probes passed on 6 November, reproducing the following
behaviour in the actual cleanup service/validator. Their log is
`/tmp/jottie-queue-contract-probes.log`; the throwaway probes were removed after
the investigation. These observations refine the earlier diagnosis; they do not
establish the exact malformed output in each historical failed attempt.

**Merged duplicate targets have inconsistent timing representations.** The
service assembles original a (0–1 seconds) and b (1–4 seconds) into prepared
passage a (0–4 seconds). An echo at 3.5–4.5 seconds can legitimately reference
that prepared passage. The service maps the removal back to canonical originals
but preserves `duplicateOf = a`. The final validator reads original a.endMS,
which is one second, so the echo appears too distant under the two-second rule.
The probe reproduced the exact nearby-retained-speech error. With assembly off,
the same speech and times succeed when b is referenced directly. This is an app
mapping defect: input, proposal translation and validation must use the same
logical passage ranges and source mapping. Merely increasing the timing limit
would hide the inconsistency.

**The deletion error can describe a non-deletion.** A punctuation-only wording
edit with a non-null `duplicateOf` passes the response field types, then produces
“Only duplicates or hesitation-only passages may be removed”, even when its
replacement contains all original speech. The second probe reproduced this.
The five historical jobs with that error therefore cannot all be described as
proven unsafe deletion attempts. An empty wording replacement is the other
branch of that combined error. Separate typed wording and duplicate-removal
operations would prevent contradictory fields; local filler removal can remain
deterministic. Constrain editable IDs and duplicate targets to eligible input
passages, and publish exact timing/retention rules rather than the word “nearby”.

**Speaker scope is redundantly supplied and under-specified.** The model returns
both `label` and `segmentIDs`; the validator requires every target ID to have
that exact original acoustic label. The prompt also supplies resolved names,
asks for canonical names, and requests question-and-response evidence spanning
different voices, without explicitly distinguishing target IDs from evidence
IDs. The static schema permits arbitrary strings for both labels and IDs.
Consequently a real name in `label`, target IDs copied from the evidence list,
or one person's passages spanning two acoustic labels all pass the field types
but fail the scope check. Confidence bounds and basis enum values are already
schema-constrained; inability to identify someone or low confidence alone is
not what this particular error means.

In the current canonical records, two of the three held-summary meetings contain
confirmed identities spanning multiple acoustic labels. One currently has manual
assignments for all 992 passages. The summary prompt still asks for speaker
inference and serializes the entire manual assignment map (approximately 135 KB
with compact JSON) separately from the speech. These observations demonstrate
unnecessary inference and confusing representation; they do not prove those
assignments were present at the time of the historical failures.

The source-level repair should make target passage IDs authoritative and derive
acoustic labels locally. Put resolved identity/confirmation on each submitted
passage, request claims only for unresolved targets, and keep evidence references
separate from attribution targets. Constrain IDs to the submitted set. Preserve
manual assignments. Validate identities separately from summary content, with
explicit partial-result warnings when identity inference is rejected. Add precise
failure codes for unknown label, unknown target, label/target mismatch, invalid
confidence, unsupported basis, empty wording replacement and contradictory
duplicate fields. Bounded section repair/checkpoints then handle residual model
errors; they are not a substitute for fixing these contracts.
