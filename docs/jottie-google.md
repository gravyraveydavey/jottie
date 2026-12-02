# Google Workspace on macOS

Google Calendar and Google Meet are supported alongside the existing Microsoft
calendar, Teams notice and SharePoint/OneDrive publication integrations. Each
notice integration has its own opt-in and message. Connecting Google does not
disconnect Microsoft or enable publication. This implementation is for macOS;
Windows and Safari browser-companion support are separate work.

## Google Calendar

1. Add the Google Workspace account in **macOS System Settings → Internet
   Accounts**, and enable **Calendars**. Check that invitations appear in Apple's
   Calendar app. A workspace administrator may restrict account access.
2. In **Jottie Settings → Integrations → Calendars**, grant access and select the
   calendars containing your invitations. The list is shared across accounts and
   groups calendars by their macOS account names and types. Microsoft Exchange has
   its own label. A Google Workspace account may show its email address under
   **CalDAV / iCloud**, a type macOS also uses for other accounts. To confirm a
   calendar, find a known Google invitation in Apple Calendar and check its account.
   You can keep Microsoft calendars selected. If both copies of the same invite
   appear, select the calendar that should drive recording for those meetings.
3. Save settings and enable **Read the calendar**. Relaunch if calendar reading
   was disabled. Enable calendar-triggered automatic recording if desired.

Jottie uses EventKit to read the selected calendars, including names, scheduled
times and invitees. It does not need a separate Google OAuth client or calendar
write permissions. Calendar selection also applies to attaching earlier events and speaker
candidates. Invitees remain context rather than
proof of who spoke. Events not synced into macOS are unavailable to this route.

Meet URLs are extracted from the invitation's URL, location and notes. Account
selection query parameters are removed when matching a joined tab. Multiple
different Meet links or overlapping call invitations prevent automatic posting.
The pilot supports standard `https://meet.google.com/abc-defg-hij` links; nickname
links and redirects require manual copying.

## Google Meet recording notices

Google's documented [Meet REST API](https://developers.google.com/workspace/meet/api/guides/overview)
does not expose a chat-message send operation. A Google Chat space is not a
verified mapping to a particular Meet call. Jottie's companion therefore uses
the chat controls in the actual joined Meet tab, through a Chromium extension
and a local [native messaging host](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging).
No separate bot joins the call and no Google token is copied into Jottie.

1. In **Settings → Integrations → Google**, choose **Set up browser companion…**
   and select the browser you use for Meet. Jottie registers its local connector
   for that browser and copies the folder path.
2. In your Meet browser profile, type `brave://extensions`, `chrome://extensions`
   or `edge://extensions` into the address bar. Enable **Developer mode** and
   choose **Load unpacked**. Press **Shift–Command–G**, paste the copied path,
   press Return and choose **Open**. If the companion is already listed and enabled,
   skip loading it again.
   **Copy companion folder path** in Jottie can copy it again. Organisation policy
   may block unpacked extensions or native messaging.
3. Enable **Automatically announce recording in Google Meet chat**, edit the
   plain-text message if desired and save. The default is the same local
   transcription notice suggested for Teams. Messages may contain newlines and
   emoji, must be nonblank when enabled, and are limited to 2,000 characters.
4. Reload already-open Meet tabs. Join a test call and start recording. In a
   scheduled call, Jottie matches the invitation from a selected calendar. In an
   instant call started from `meet.new`, copy the actual `meet.google.com` address
   after joining. Choose **Link this Meet…** in Jottie's recording bar and confirm
   **Announce in this Meet**. Check the recording bar and the actual chat.

Messages use the Google identity already signed into that Meet tab. Use the
correct browser profile/account for the meeting. The companion receives only
the custom notice, the matching call URL and short-lived send identifiers. It
receives no audio, transcript, summary, invitee list, account token or library
search capability. It has no network client or external-message listener and
handles only `meet.google.com` calls and their embedded `chat.google.com` frames.
Standalone Google Chat pages cannot request a notice. Each embedded-frame request
requires a fresh joined-call check and a unique visible iframe URL match from
the companion in the parent Meet tab.

Recognizable English Meet or embedded Google Chat controls are required.
Google Chat composers in a visible iframe inside the joined call are supported
when their URL and controls can be verified. Non-English, redirected or changed
controls and disabled chat fall back to **Copy Meet notice**. The companion never
overwrites an existing draft or sends while the user is editing. If it cannot
recognize the chat, the recording bar remains waiting with copying available;
recording itself continues. This DOM integration needs a separate live check
whenever Google's chat layout changes. Continuous meeting chat is checked through its own embedded composer; the
companion does not assume it shares the legacy in-call chat DOM.

## Send lifecycle and recovery

The recorder publishes a private, atomic heartbeat after capture starts and it
has either one unambiguous Meet invitation or a user-confirmed instant call URL.
Both routes withdraw authorization when recording pauses, ends or switches to
manual copying. The host requires a heartbeat at most three seconds old, a live
recorder process and unchanged Google notice settings. Scheduled notices also
require current calendar access, a current occurrence and unchanged selected
calendars. For either route the browser checks for visible in-call controls and
an exact match between the authorized URL and its tab.

The companion checks eligibility before opening chat, reserves durably before
drafting, then rechecks recording/consent immediately before clicking Send. A
final permission expires after one second. No system keyboard shortcut or
generic page-wide Send action is used. User drafts and trusted editing cancel
the automatic attempt. Copying the notice removes the recording's heartbeat and
stops further automatic posting for that recording; copying does not send it.

Reservations live in `google_meet_notices` in durable `work.sqlite`, separate
from `teams_notices` and the disposable search index. The key contains the
canonical Meet URL and, for scheduled calls, the occurrence start. Instant calls
reserve once per meeting code, including across recording restarts. Reservations
are shared across tabs and browser profiles on this Mac. Scheduled recurring
occurrences can announce again. The message text is omitted from the key.

An unacknowledged click, crash, disconnected host or incomplete receipt retains
its reservation as uncertain. Jottie never retries automatically. A browser
attempt known to have stopped before clicking is held for manual sending too.
Check the chat before copying. The browser checks for a new rendered message
and a cleared composer before reporting success; that is a browser observation,
not a server-side delivery receipt. A late receipt after recording ends may be
lost, leaving the safe uncertain state.

Run **Set up browser companion…** again if Jottie.app moves or the companion
changes; then Reload the extension in the browser. To disconnect, disable/save
Google Meet notices and remove the extension. Existing notices and Microsoft
connections remain. Local connector files can be removed from each browser's
`NativeMessagingHosts` directory and Jottie's companion directory after removal.

## Development validation

Swift regression tests cover old settings, independent Microsoft state, message
validation, invitation parsing and ambiguity, recording heartbeat expiry,
pause/stop/consent changes, cross-process reservations, index rebuilds, recurring
occurrences, native-message framing and setup against temporary home directories.

`scripts/test-google-meet-companion.cjs` uses Playwright with an isolated Brave
profile and intercepted synthetic Meet pages. Install Playwright outside the
repository and run with its `node_modules` directory on `NODE_PATH`. Override
`JOTTIE_TEST_BROWSER` for another Chromium executable. It checks textarea and
contenteditable posting, chat opening, duplicate polling, pre-join pages,
existing drafts, disabled controls, cancellation, expired permission, call
departure, concurrent user editing, uncertain delivery, embedded Chat gating and sender validation.
It never contacts Google or sends a live notice.

Live Google/macOS calendar consent and sync, managed Brave extension loading,
native-host discovery in the installed app, the current production Meet layout,
actual account identity, external meetings and chat delivery require a separate
human-run test meeting. Automated checks do not establish those live outcomes.

### Validation record — 2 December 2026

The focused Google/Teams notice run passed with 27 reported tests (the opt-in
render check was skipped in that run). A separate run enabled the render check
and passed all 39 reported recording-trigger, Teams-coordinator and Google
settings-render tests. The rendered settings pane was visually inspected.
All 15 synthetic Brave browser checks passed, including the embedded Google
Chat flow and rejection of hidden frames, standalone Chat and ended parent calls.
`git diff --check` passed.

Native validation used a source snapshot under `/tmp` because other work was
changing the same checkout during compilation. No Microsoft/Google account,
calendar permission, browser extension installation or live notice was changed
or tested. This work did not replace the installed Jottie app or validate Windows.

Before committing, a second isolated tree containing only the selected Google
and dependent Teams integration changes on top of HEAD built successfully and
passed all 66 reported focused tests, including Google settings rendering. The
separate Teams render was not included. Unrelated uncommitted
transcription, queue, MCP and library-performance work was excluded from that
commit-tree check.
