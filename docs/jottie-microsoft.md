# Microsoft pilot onboarding

Microsoft tenant registration and sign-in are external prerequisites. Jottie never copies another project's tokens, credentials or connected-app sessions.

1. In the approved Entra tenant, register a public native application for Jottie.
2. Configure the iOS/macOS platform with bundle identifier com.gravyraveydavey.jottie and redirect URI msauth.com.gravyraveydavey.jottie://auth.
3. Enable delegated Microsoft Graph User.Read and Files.ReadWrite, obtaining tenant approval where required. Do not configure a client secret in this native app.
4. Build/sign and open Jottie. Under Settings → Integrations → Microsoft, enter the application/client and tenant UUIDs, then choose Save and sign in.
5. Review Microsoft's consent screen. MSAL stores its cache in Jottie's private Keychain group.
6. Select an existing test folder in SharePoint/OneDrive. Copy its folder sharing link; Jottie resolves it using the signed-in account's granted access.
7. Edit a local folder, paste the remote folder link and connect it. This explicitly enables publishing for that subtree. A child with its own destination overrides inheritance.

Some SharePoint link-resolution or library configurations require permissions beyond this pilot's delegated scopes. Those requests fail visibly; Jottie does not escalate permissions or grant sharing links. Resolve the intended application permissions with the tenant administrator before using that destination.

Publication verifies the pinned destination's drive ID, item ID and URL before writing. AI tags only affect local filing; they cannot choose remote roots or grant access. Sensitive or uncertain analysis is held. Aggregate context is publishable only when every referenced source is within the same configured destination and is eligible for publication.

## Remote layout

Under the chosen remote parent:

- Meetings/<meeting UUID>/<content hash>/ contains transcript.md, transcript.txt, meeting.md, meeting.txt and metadata.json.
- Meetings/<meeting UUID>/current.json identifies the current published revision.
- Folders/<folder UUID>/<input hash>/ contains context.md, context.txt, context.json and folder.json.
- Folders/<folder UUID>/Current Context.txt and current.json provide the current folder knowledge.

Immutable revisions use fail-on-conflict upload sessions. Retries verify stored receipts or recover them by checking exact remote bytes. Current projections use ETags and If-Match, preserving remote edits as conflicts. No Graph bearer token is forwarded to an upload/download URL.

Local deletion, moves and disabling publishing do not revoke access to existing remote copies. Remove those copies separately if required. This is one-way publication; remote content is not an editable source of truth for Jottie.

## Teams recording announcements

The macOS app can announce a recording in an ordinary Teams meeting chat through the connected user's account. This is opt-in and independent of SharePoint/OneDrive publishing. The sender is the Microsoft user, rather than a Jottie bot.

1. In the Jottie Entra app registration, add delegated **OnlineMeetings.Read** and **ChatMessage.Send**, with **User.Read**. Obtain tenant approval where required. File-publication permissions are unchanged; chat notices do not require Files.ReadWrite or permission to read chat history.
2. Under **Settings → Integrations → Calendars**, grant access, select the calendar containing the invitations and save. Enable **Read the calendar** and relaunch if it was disabled.
3. Under **Settings → Integrations → Microsoft**, enter/save the client and tenant IDs. Enable **Automatically announce recording in Teams chat** and edit the announcement. **Reset default** restores Jottie's suggested wording. Messages are plain text, support newlines and emoji, and may contain up to 2,000 characters; enabled notices cannot be blank.
4. Choose **Save and connect Teams notices…**, then review Microsoft's consent screen. This connection is saved separately from a folder-publication connection and survives app restarts. Changing the client or tenant clears the notice-account connection and requires connecting again.
5. Join a scheduled meeting in the native Teams Mac app and start recording, or allow Jottie's auto-recording to start. The recording bar shows waiting, sending, sent, not-sent or uncertain delivery, with **Copy notice** when manual sending is appropriate. Copying stops automatic posting for that recording; copying alone does not confirm that a message was sent.

The default message is:

> 👋 Jottie: I’m recording this meeting for transcription. Audio transcription runs locally on my device.

Saved message changes apply to future notices. Changing a message, account, calendar selection or Microsoft registration during a send cancels the write if it has not started. Disconnecting Teams notices disables automatic announcements without disconnecting file publication or removing previously sent messages. Notices never contain transcript or summary content unless the user explicitly writes such content into their message.

### Matching and duplicate prevention

A successful recording start, one unambiguous current invitation from selected calendars, one Teams join link, and native Teams microphone activity are all required. The join link is extracted from the event URL, location or notes; Graph must resolve it to exactly one meeting and chat. Calendar-triggered capture may start before joining, but its notice waits for Teams activity. A paused or ended recording cannot start a new chat write. Simultaneous non-Teams call-app activity prevents automatic posting.

Jottie reserves the notice in a separate `teams_notices` table in durable `work.sqlite` before sending. The key includes the Microsoft tenant/account, chat and scheduled occurrence start: a restarted recording does not repeat a notice, while the next occurrence of a recurring meeting can announce again. The custom message is not part of the key, so editing it does not post another notice for the same occurrence. Search-index rebuilds do not clear reservations.

A timeout, interrupted send, unknown HTTP result or crash after reservation may leave delivery uncertain. Jottie retains that reservation and does not automatically resend. Check the chat before using Copy notice. A confirmed rejection is shown as not sent and can be attempted on a later recording start; there is no background retry queue that could post after the meeting ends.

### Scope and live checks

This first version supports the **native Teams app on macOS 14.4 or later with scheduled calendar invitations**. Browser calls, ad-hoc calls, older macOS versions and Zoom use manual copying. Google Meet has a separate opt-in browser companion; see [Google Workspace setup](jottie-google.md). Channel meetings and meetings where this account cannot access the chat are not automatically supported by this route. External/guest meetings, restricted chat, tenant policy and personal Microsoft accounts can prevent lookup or sending. Microphone activity is a local signal, not authoritative proof that the user has joined the specific invitation; avoid enabling automatic notices where the selected calendar does not describe the calls being joined.

Development checks use synthetic meetings and mocked Graph responses. Live Entra consent, Keychain persistence across a signed-app relaunch, native Teams microphone detection, invitation URL resolution (including modern join links), external-tenant access and actual chat delivery require a separate human-run check in a test meeting. No live message is sent by automated tests. Windows implementation and Windows-host validation are separate work.
