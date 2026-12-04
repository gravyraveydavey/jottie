import SwiftUI
import AppKit
import EventKit
import JottieModels
import JottieLibrary
import JottieKnowledge

@MainActor struct LibrarySettingsView: View {
    @ObservedObject var model: LibraryViewModel
    @ViewState private var preview = false
    @ViewState private var confirmingVoiceErase = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 24)).foregroundStyle(JottieStyle.accent)
                    HStack {
                        Text("Settings").font(JottieStyle.font(30, .semibold)).tracking(-0.7)
                        Spacer()
                        Toggle("Advanced", isOn: $model.advancedSettings).toggleStyle(.switch).font(JottieStyle.font(12))
                            .help("Show detailed tuning, custom prompts, automation and voice diagnostics across Jottie. Hidden values are preserved.")
                    }
                    Text("Shape how Jottie brings your conversations together.").foregroundStyle(JottieStyle.muted)
                }
                HStack(spacing: 12) {
                    ForEach([("General", "gearshape"), ("Summaries", "text.alignleft"), ("Recording", "mic"), ("Integrations", "link")], id: \.0) { name, icon in
                        DocumentTab(title: name, icon: icon, selected: model.settingsTab == name) { model.settingsTab = name }
                    }
                }
                Group {
                    switch model.settingsTab {
                    case "Summaries": prompts
                    case "General": general
                    case "Recording": recording
                    case "Integrations": integrations
                    default: general
                    }
                }.task { await model.loadDirectoryPeople(); model.captureSettings?.refresh() }
                if model.advancedSettings {
                    Button("Export performance diagnostics…") { model.exportPerformanceDiagnostics() }
                        .help("Export bounded local timings and counts. Meeting content and identities are excluded.")
                }
                JottieRule()
                HStack(spacing: 12) {
                    Button {
                        Task { if await model.saveSettings() { model.configurePublisher() } }
                    } label: { Label("Save settings", systemImage: "checkmark") }
                        .buttonStyle(JottieButtonStyle(kind: .primary)).disabled(!model.settingsDirty || model.settings.summaryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.settings.folderContextPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut("s", modifiers: .command)
                    Text(model.settingsDirty ? "You have unsaved changes." : "Settings saved on this Mac.").font(JottieStyle.font(11)).foregroundStyle(JottieStyle.muted)
                    Spacer()
                }
            }.padding(.horizontal, 48).padding(.vertical, 40).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }.id(model.settingsTab).font(JottieStyle.font(14)).background(JottieStyle.background)
            .textFieldStyle(JottieInputStyle()).buttonStyle(JottieButtonStyle(kind: .outline))
            .task { if model.codexStatus == nil { await model.checkCodex() }; await model.refreshBambooStatus() }
    }
    private var prompts: some View {
        VStack(alignment: .leading, spacing: 24) {
            if model.advancedSettings {
                subsections(["Automation", "Prompts"], selection: $model.summarySettingsSection)
            }
            if model.advancedSettings && model.summarySettingsSection == "Prompts" { promptSettings }
            else { automation }
        }
    }
    private var promptSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            JottieSection(title: "Summary prompts") {
                description("When a prompt changes, existing summaries can be updated explicitly. Regenerate one summary or use Update summaries to refresh the library.")
            }
            Toggle("Preview prompts", isOn: $preview).toggleStyle(.checkbox).font(JottieStyle.font(12))
            promptEditor("Meeting summary prompt", text: $model.settings.summaryPrompt,
                         hint: "Used for each meeting’s overview, topics, decisions and next steps.", defaultValue: Prompts.summary)
            promptEditor("Folder summary prompt", text: $model.settings.folderContextPrompt,
                         hint: "Combines structured meeting summaries across this folder and all subfolders. Transcripts are not read.", defaultValue: Prompts.folderContext)
            JottieRule()
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Keep your library up to date").font(JottieStyle.font(14, .semibold))
                    Text("\(model.updateCount) summaries are missing or use earlier inputs.").font(JottieStyle.font(12)).foregroundStyle(JottieStyle.muted)
                }
                Spacer()
                Button("Update summaries") { Task { await model.updateSummaries() } }
                    .disabled(model.settingsDirty || model.working)
            }
            description("Evidence and publication rules always apply. Existing revisions remain available; saving a prompt does not overwrite meeting history.")
        }
    }
    private func promptEditor(_ title: String, text: Binding<String>, hint: String, defaultValue: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(JottieStyle.font(13, .medium))
                Spacer()
                Button("Reset default") { text.wrappedValue = defaultValue }.buttonStyle(JottieButtonStyle(compact: true))
            }
            if preview {
                Text(text.wrappedValue).font(JottieStyle.font(13)).textSelection(.enabled).padding(12).frame(maxWidth: .infinity, minHeight: 130, alignment: .topLeading)
                    .background(JottieStyle.surface, in: RoundedRectangle(cornerRadius: 8))
            } else {
                TextEditor(text: text).font(JottieStyle.font(13)).scrollContentBackground(.hidden).padding(8).frame(height: 145)
                    .background(JottieStyle.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).stroke(JottieStyle.border, lineWidth: 1) }.accessibilityLabel(title)
            }
            description(hint)
        }
    }
    private var general: some View {
        VStack(alignment: .leading, spacing: 24) {
            LabeledContent("Jottie version") {
                Text(verbatim: AppBuild.current.displayValue).textSelection(.enabled)
            }
            JottieSection(title: "Appearance") {
                Picker("Theme", selection: $model.appearance) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }.frame(maxWidth: 300)
            }
            JottieSection(title: "Your name") {
                TextField("Your name", text: $model.settings.microphoneOwnerName).textFieldStyle(JottieInputStyle())
                    .onChange(of: model.settings.microphoneOwnerName) { model.settings.microphoneNameMigrated = true }
                description("Used for recordings you confirm use a personal microphone. Set microphone use under Recording → Capture; this name alone does not identify shared-room speech or enroll your voice.")
            }
            if let controller = model.captureSettings {
                CaptureSettingsPane(controller: controller, people: model.directoryPeople, area: .general, advanced: model.advancedSettings)
            }
        }
    }
    private var automation: some View {
        VStack(alignment: .leading, spacing: 24) {
            JottieSection(title: "Codex summaries and organisation") {
                Toggle("Prepare and summarise meetings with my signed-in Codex CLI", isOn: $model.settings.analysisEnabled).toggleStyle(.switch)
                Text("For new Parakeet recordings, Codex edits the transcript and reconciles speakers, then writes a summary from the edited transcript. You can view the original in Transcript.")
                    .font(JottieStyle.font(12)).foregroundStyle(JottieStyle.muted)
                description("Transcription stays on this Mac. Codex receives meeting text using your subscription; usage limits apply. There is no API fallback.")
                HStack(alignment: .top, spacing: 24) {
                    field("Model") {
                        Picker("Model", selection: $model.settings.codexModel) {
                            Text("CLI default").tag("")
                            ForEach(model.codexModels) { Text($0.name).tag($0.id) }
                            if !model.settings.codexModel.isEmpty && !model.codexModels.contains(where: { $0.id == model.settings.codexModel }) { Text(model.settings.codexModel).tag(model.settings.codexModel) }
                        }.labelsHidden()
                    }
                    field("Reasoning effort") {
                        Picker("Reasoning effort", selection: $model.settings.codexEffort) {
                            ForEach(model.codexEfforts, id: \.self) { Text($0.isEmpty ? "Model default" : $0.capitalized).tag($0) }
                        }.labelsHidden()
                    }
                }
                if model.advancedSettings {
                    field("Model ID", hint: "Optional: enter a model absent from the CLI catalog.") {
                        TextField("CLI default", text: $model.settings.codexModel)
                            .onChange(of: model.settings.codexModel) { _, _ in if !model.codexEfforts.contains(model.settings.codexEffort) { model.settings.codexEffort = "" } }
                    }
                }
                description("The same choices apply to meeting summaries, tags, folder context and connection tests. Model access depends on your account.")
                if model.advancedSettings { Stepper("Folder context check: \(model.settings.refreshMinutes) minutes", value: $model.settings.refreshMinutes, in: 180...10080, step: 60) }
                HStack {
                    Button("Update summaries") { Task { await model.updateSummaries() } }
                        .disabled(model.settingsDirty || model.working)
                    description("\(model.updateCount) summaries are missing or use earlier inputs.")
                }
                Button("Update folder contexts now") { Task { if await model.saveSettings(processPending: false) { await model.updateNow() } } }.disabled(model.working)
            }
        }
    }
    private var codex: some View {
        JottieSection(title: "Codex connection", icon: "terminal") {
            if model.advancedSettings {
                field("Codex executable", hint: "Automatic discovery if blank") {
                    TextField("Automatic", text: $model.settings.codexPath)
                        .onChange(of: model.settings.codexPath) { _, _ in model.codexStatus = nil; model.codexTestMessage = nil }
                }
            }
            if let status = model.codexStatus {
                VStack(alignment: .leading, spacing: 8) {
                    Label(status.message, systemImage: status.ready ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(status.ready ? Color.green : .orange)
                    if let version = status.version { description(version) }
                    if !status.executable.isEmpty { Text(status.executable).font(JottieStyle.mono(10)).foregroundStyle(JottieStyle.muted).textSelection(.enabled) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(JottieStyle.surface, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Button(model.checkingCodex ? "Checking…" : "Check Codex") { Task { await model.checkCodex() } }.disabled(model.checkingCodex || model.testingCodex)
                Button(model.testingCodex ? "Testing…" : "Test connection") { Task { await model.testCodex() } }.disabled(model.checkingCodex || model.testingCodex)
            }
            description("Check verifies installation and sign-in. Test submits a small invented prompt using your Codex allowance.")
            if let message = model.codexTestMessage { description(message) }
            description("Summary automation and model choices are in Summaries.")
        }
    }
    private func subsections(_ titles: [String], selection: Binding<String>) -> some View {
        Picker("Section", selection: selection) { ForEach(titles, id: \.self) { Text($0).tag($0) } }
            .pickerStyle(.segmented).labelsHidden()
    }
    private var recording: some View {
        VStack(alignment: .leading, spacing: 24) {
            subsections(["Capture", "Transcription", "Voice learning", "Models"], selection: $model.recordingSettingsSection)
            if model.recordingSettingsSection == "Capture" {
                JottieSection(title: "Meeting setup") {
                    Picker("Who uses your microphone?", selection: $model.settings.microphoneUsage) {
                        ForEach(MicrophoneUsage.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    if model.settings.microphoneUsage == .personal {
                        TextField("Your name", text: $model.settings.microphoneOwnerName).textFieldStyle(JottieInputStyle())
                    .onChange(of: model.settings.microphoneOwnerName) { model.settings.microphoneNameMigrated = true }
                    }
                    description("A personal microphone identifies your local speech independently of voice matching. Shared or varying setups keep speakers unresolved until evidence supports a name. You can override this for each recording in Recording context. This does not enroll a voiceprint.")
                }
            }
            if model.recordingSettingsSection == "Voice learning" { voiceLearning }
            else if let controller = model.captureSettings {
                if model.recordingSettingsSection == "Capture" {
                    CaptureSettingsPane(controller: controller, people: model.directoryPeople, area: .recording, advanced: model.advancedSettings)
                } else if model.recordingSettingsSection == "Models" {
                    CaptureSettingsPane(controller: controller, area: .transcription, advanced: model.advancedSettings, modelsOnly: true)
                } else {
                    CaptureSettingsPane(controller: controller, area: .transcription, advanced: model.advancedSettings)
                }
            } else { description("Capture controls are available in the full Jottie app.") }
        }
    }
    private var integrations: some View {
        VStack(alignment: .leading, spacing: 24) {
            subsections(["Calendars", "Google", "BambooHR", "Codex", "Microsoft", "MCP"], selection: $model.integrationSettingsSection)
            switch model.integrationSettingsSection {
            case "BambooHR":
                bamboo
                if model.advancedSettings { DirectoryAliasSettings(model: model) }
            case "Codex": codex
            case "Google": google
            case "Microsoft": microsoft
            case "MCP": mcp
            default:
                calendars
                if let controller = model.captureSettings {
                    CaptureSettingsPane(controller: controller, area: .calendar, advanced: model.advancedSettings)
                }
            }
        }
    }
    private var calendars: some View {
        JottieSection(title: "Calendar context", icon: "calendar") {
            description("Jottie lists all calendars synced to this Mac. Use the account headings to find your Google Workspace and Microsoft Exchange calendars. You can select calendars from both accounts.")
            HStack(spacing: 10) {
                Button(EKEventStore.authorizationStatus(for: .event) == .fullAccess || EventKitCalendars.grantedDuringProcess
                       ? "Refresh calendars" : "Allow calendar access…") {
                    Task { do { model.calendars = try await EventKitCalendars().choices() } catch { model.message = error.localizedDescription } }
                }
                if let calendarApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
                    Button("Open Apple Calendar") { NSWorkspace.shared.open(calendarApp) }
                }
            }
            let accounts = Dictionary(grouping: model.calendars, by: \.account)
            ForEach(accounts.keys.sorted(using: [KeyPathComparator(\.title), KeyPathComparator(\.kind), KeyPathComparator(\.id)])) { account in
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(account.title) · \(account.kind)").font(JottieStyle.font(13, .semibold)).accessibilityAddTraits(.isHeader)
                    ForEach(accounts[account] ?? []) { choice in
                        Toggle(choice.title, isOn: Binding(get: { model.settings.selectedCalendarIDs.contains(choice.id) }, set: { selected in
                            model.settings.selectedCalendarIDs.removeAll { $0 == choice.id }
                            if selected { model.settings.selectedCalendarIDs.append(choice.id) }
                        })).toggleStyle(.checkbox)
                        .accessibilityLabel("\(choice.title), \(account.title), \(account.kind)")
                    }
                }.padding(.vertical, 4)
            }
            let availableIDs = Set(model.calendars.map(\.id))
            if !model.calendars.isEmpty && !Set(model.settings.selectedCalendarIDs).isSubset(of: availableIDs) {
                description("Some saved calendars are unavailable. Refresh after syncing in Apple Calendar, then select the calendars you want to use.")
            }
            if model.calendars.isEmpty && (EKEventStore.authorizationStatus(for: .event) == .fullAccess || EventKitCalendars.grantedDuringProcess) {
                description("No calendars found. Open Apple Calendar to check which accounts are syncing.")
            }
            description("Google Workspace can appear under your email address with a CalDAV / iCloud label. If you’re unsure, find a known Google invitation in Apple Calendar and check which account it belongs to. If it’s missing there, enable Calendars for your Google account in macOS System Settings → Internet Accounts, then refresh here.")
            description("Select the calendars that contain your invitations and save. Enable Read the calendar below and relaunch if it was off. Use a meeting’s Speakers tab to attach an earlier invitation.")
        }.task {
            if model.calendars.isEmpty && EKEventStore.authorizationStatus(for: .event) == .fullAccess {
                do { model.calendars = try await EventKitCalendars().choices() }
                catch { model.message = error.localizedDescription }
            }
        }
    }
    private var bamboo: some View {
        JottieSection(title: "BambooHR directory", icon: "person.2") {
            description("Match calendar invite names and work emails against your company directory. Job titles help frame meeting context; they never prove who spoke. Only names, work emails, employee IDs and job titles are cached locally.")
            field("Company address", hint: "BambooHR requires your company subdomain as well as the API key, for example acme.bamboohr.com.") {
                TextField("company.bamboohr.com", text: $model.settings.bambooCompany).disabled(model.syncingBamboo)
                    .onChange(of: model.settings.bambooCompany) { _, _ in Task { await model.refreshBambooStatus() } }
            }
            field("API key", hint: "Stored in Jottie's Keychain after a successful sync. Leave blank to reuse the saved key for this company.") {
                HStack(spacing: 10) {
                    SecureField("API key or saved key", text: $model.bambooKey).disabled(model.syncingBamboo)
                    Button { Task { await model.syncBamboo() } } label: {
                        Label(model.syncingBamboo ? "Syncing…" : "Sync directory", systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(model.syncingBamboo || model.settings.bambooCompany.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Toggle("Enrich meeting analysis with the local directory", isOn: $model.settings.bambooEnabled).toggleStyle(.switch).disabled(model.syncingBamboo)
            description(model.bambooStatus)
            description("After connecting, Jottie refreshes the directory daily while running. Sync directory fetches the latest directory now. Your key's BambooHR permissions determine which people and fields are visible. Existing summaries change only when explicitly regenerated.")
            Button("Disconnect and remove local directory", role: .destructive) { Task { await model.disconnectBamboo() } }.disabled(model.syncingBamboo)
        }
    }
    private var voiceLearning: some View {
        JottieSection(title: "Voice learning · experimental", icon: "waveform") {
            Toggle("Remember voices on this Mac", isOn: $model.settings.voiceLearningEnabled)
                .toggleStyle(.switch).disabled(!model.settings.bambooEnabled)
            description("Save encrypted voice evidence from future recordings. Manually assigning clean passages to a BambooHR person teaches recognition in other saved recordings. Requires local speaker separation and Parakeet. Save settings before recording.")
            Toggle("Automatically assign strong voice matches", isOn: $model.settings.voiceAutoAssign)
                .toggleStyle(.switch).disabled(!model.settings.voiceLearningEnabled)
            description("Suggestions are the default. Automatic assignment uses experimental similarity thresholds; scores are not probabilities. Only manual directory assignments teach a voice.")
            if model.advancedSettings { VoiceTuningControls(tuning: $model.settings.voiceTuning, advanced: true) }
            if model.advancedSettings { description(model.voiceStatus) }
            HStack {
                Button(model.updatingVoices ? "Re-evaluating…" : "Re-evaluate saved voices") { Task { await model.reevaluateVoices() } }
                    .disabled(model.updatingVoices || model.settingsDirty)
                Button("Erase all voice evidence…", role: .destructive) { confirmingVoiceErase = true }
                    .disabled(model.updatingVoices)
            }
            .confirmationDialog("Erase all local voice evidence and profiles?", isPresented: $confirmingVoiceErase) {
                Button("Erase voice evidence", role: .destructive) { Task { await model.eraseVoices() } }
            } message: { Text("Voice learning will switch off. Manual speaker corrections remain. New recordings are required to learn these voices again.") }
        }
    }
    private var google: some View {
        VStack(alignment: .leading, spacing: 24) {
            JottieSection(title: "Google Calendar", icon: "calendar") {
                description("Jottie reads Google Workspace invitations through macOS Calendar sync. Enable Calendars for your Google account in macOS System Settings → Internet Accounts. The shared calendar list includes Google and Microsoft accounts.")
                Button("Open synced calendar list…") { model.integrationSettingsSection = "Calendars" }
            }
            JottieSection(title: "Google Meet recording notice", icon: "bubble.left") {
                googleMeetBrowserSetup
                Toggle("Automatically announce recording in Google Meet chat", isOn: $model.settings.googleMeetAnnouncement.enabled).toggleStyle(.switch)
                description("For a scheduled Meet, join the call and start recording. For an instant meeting such as meet.new, join and start recording, then choose Link this Meet in Jottie’s recording bar and paste the call’s meet.google.com address.")
                HStack {
                    Text("Announcement message").font(JottieStyle.font(13, .medium))
                    Spacer()
                    Button("Reset default") { model.settings.googleMeetAnnouncement.message = GoogleMeetAnnouncementSettings.defaultMessage }
                        .buttonStyle(JottieButtonStyle(compact: true))
                }
                TextEditor(text: $model.settings.googleMeetAnnouncement.message).font(JottieStyle.font(13)).scrollContentBackground(.hidden)
                    .padding(8).frame(height: 100).background(JottieStyle.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).stroke(JottieStyle.border, lineWidth: 1) }
                    .accessibilityLabel("Google Meet announcement message")
                Text("\(model.settings.googleMeetAnnouncement.message.count) / \(GoogleMeetAnnouncementSettings.messageLimit) characters · sent as plain text")
                    .font(JottieStyle.font(11)).foregroundStyle(model.settings.googleMeetAnnouncement.isValid ? JottieStyle.muted : .red)
                if !model.settings.googleMeetAnnouncement.isValid {
                    Text("Enter a message of 1–\(GoogleMeetAnnouncementSettings.messageLimit) characters when notices are enabled.")
                        .font(JottieStyle.font(12)).foregroundStyle(.red)
                }
                description("The companion uses the Google account signed into the joined tab. If chat is unavailable or delivery is uncertain, check the chat and use Copy Meet notice in the recording bar.")
            }
        }
    }
    private var googleMeetBrowserSetup: some View {
        let browsers = GoogleMeetCompanionSetup.Browser.allCases.filter { browser in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) != nil
        }
        return VStack(alignment: .leading, spacing: 8) {
            if browsers.isEmpty {
                description("Install Brave, Chrome or Edge to set up the browser companion.")
            } else {
                HStack(spacing: 10) {
                    Menu("Set up browser companion…") {
                        ForEach(browsers) { browser in
                            Button("Set up in \(browser.rawValue)") {
                                model.setUpGoogleMeetCompanion(in: browser)
                            }
                        }
                    }.fixedSize()
                    if model.googleMeetCompanionFolder != nil {
                        Button("Copy companion folder path") { model.copyGoogleMeetCompanionPath() }
                    }
                }
                if let browser = model.googleMeetCompanionBrowser {
                    description("\(browser.rawValue) connector prepared. The companion folder path is on your clipboard.")
                }
                description("1. Choose the browser you use for Meet above. Jottie prepares its connector and copies the companion folder path.")
                let addresses = model.googleMeetCompanionBrowser.map { [$0.extensionsAddress] } ?? browsers.map(\.extensionsAddress)
                description("2. In your Meet browser profile, type \(addresses.joined(separator: " or ")) into the address bar and press Return.")
                    .textSelection(.enabled)
                description("3. Turn on Developer mode and choose Load unpacked. Press ⇧⌘G, paste the folder path, press Return, then choose Open. If Jottie’s companion is already listed and enabled, skip this step.")
                description("4. Reload open Meet tabs. Turn on automatic notices below and choose Save settings.")
            }
        }
    }
    private var microsoft: some View {
        VStack(alignment: .leading, spacing: 24) {
            microsoftAccount
            teamsNoticeSettings
        }
    }
    private var microsoftAccount: some View {
        JottieSection(title: "Microsoft account", icon: "cloud") {
            description("Register Jottie as a public macOS client in your Microsoft tenant. Tokens stay in the Microsoft Keychain cache. Publishing requires explicit folder and destination configuration.")
            field("Application (client) ID") { TextField("Client UUID", text: $model.settings.microsoftClientID) }
            field("Tenant ID") { TextField("Tenant UUID", text: $model.settings.microsoftTenantID) }
            Text("Redirect URI: msauth.com.gravyraveydavey.jottie://auth").font(JottieStyle.mono(11)).textSelection(.enabled)
            Button("Save and sign into Microsoft…") { Task { if await model.saveSettings() { await model.signIn() } } }
            description(model.accountID.isEmpty ? "Sign in, then edit a folder to choose its publication destination." : "Connected. Folder destinations can now be selected.")
            description("Publishing is one-way. Remote revisions remain after local moves or deletion. Audio is never published.")
        }
    }
    private var teamsNoticeSettings: some View {
        JottieSection(title: "Teams recording notice", icon: "bubble.left") {
            Toggle("Automatically announce recording in Teams chat", isOn: $model.settings.teamsAnnouncement.enabled).toggleStyle(.switch)
            description("Send your message once per scheduled meeting when recording has started and the Teams Mac app is using the microphone (macOS 14.4 or later). Jottie needs one matching invitation from your selected calendars. Browser meetings can use Copy notice instead.")
            Button("Choose meeting calendars…") { model.integrationSettingsSection = "Calendars" }
            HStack {
                Text("Announcement message").font(JottieStyle.font(13, .medium))
                Spacer()
                Button("Reset default") { model.settings.teamsAnnouncement.message = TeamsAnnouncementSettings.defaultMessage }
                    .buttonStyle(JottieButtonStyle(compact: true))
            }
            TextEditor(text: $model.settings.teamsAnnouncement.message).font(JottieStyle.font(13)).scrollContentBackground(.hidden)
                .padding(8).frame(height: 100).background(JottieStyle.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(JottieStyle.border, lineWidth: 1) }
                .accessibilityLabel("Teams announcement message")
            Text("\(model.settings.teamsAnnouncement.message.count) / \(TeamsAnnouncementSettings.messageLimit) characters · sent as plain text")
                .font(JottieStyle.font(11)).foregroundStyle(model.settings.teamsAnnouncement.isValid ? JottieStyle.muted : .red)
            if !model.settings.teamsAnnouncement.isValid {
                Text("Enter a message of 1–\(TeamsAnnouncementSettings.messageLimit) characters when notices are enabled.")
                    .font(JottieStyle.font(12)).foregroundStyle(.red)
            }
            Button(model.connectingTeams ? "Connecting…" : "Save and connect Teams notices…") {
                Task { if await model.saveSettings(processPending: false) { await model.connectTeamsNotices() } }
            }.disabled(model.connectingTeams || !model.settings.teamsAnnouncement.isValid)
            description(model.settings.teamsAnnouncement.accountID.isEmpty
                        ? "Connect a work or school Microsoft account and approve meeting-read and chat-send permissions. Your organisation may require administrator approval."
                        : "Connected for Teams notices. Messages appear under the connected account’s name, with the text above.")
            if !model.settings.teamsAnnouncement.accountID.isEmpty {
                Button("Disconnect Teams notices") {
                    model.settings.teamsAnnouncement.enabled = false
                    model.settings.teamsAnnouncement.accountID = ""
                    Task { _ = await model.saveSettings(processPending: false) }
                }.disabled(model.connectingTeams)
            }
            description("Save changes to use this message for future notices. Unknown delivery results are never automatically retried; check the chat before sending manually. Teams notices do not enable transcript or summary publishing.")
        }
    }
    private var mcp: some View {
        JottieSection(title: "Assistant access", icon: "link") {
            description("One local connection exposes read-only meeting search, transcripts and folder context. Retrieval works without the GUI or Codex sign-in.")
            VStack(spacing: 0) {
                mcpRow("Name", "Jottie")
                mcpRow("Description", "Search local meeting summaries, transcripts and folder knowledge")
                mcpRow("Connection", "Local command · stdio")
                mcpRow("Server URL / Tunnel", "Not used by this local service")
                mcpRow("Authentication", "None · your macOS account controls access")
            }.overlay { RoundedRectangle(cornerRadius: 10).stroke(JottieStyle.border, lineWidth: 1) }
            description("If Codex's connection window only offers Server URL or Tunnel, paste the copied configuration into Codex Settings → Configuration → config.toml. Jottie does not expose an HTTP endpoint or create a tunnel.")
            Button { model.copyMCPConfig() } label: { Label("Copy Codex MCP configuration", systemImage: "square.on.square") }
            description("Meeting edits are optional. The editing connection can import a transcript, replace a meeting's transcript with retained history, and attach a calendar invitation. It does not run AI or publish content. Restart the Jottie connection in Codex after changing configuration.")
            Button { model.copyMCPConfig(allowWrites: true) } label: { Label("Copy configuration with meeting edits", systemImage: "square.on.square") }
        }
    }
    private func mcpRow(_ label: String, _ value: String) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) { Text(label).font(JottieStyle.font(12, .medium)).frame(width: 155, alignment: .leading); Text(value).font(JottieStyle.font(12)).foregroundStyle(JottieStyle.muted).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.padding(14)
            JottieRule()
        }
    }
    private func field<Content: View>(_ title: String, hint: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(JottieStyle.font(13, .medium))
            content()
            if let hint { description(hint) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func description(_ text: String) -> some View { Text(text).font(JottieStyle.font(12)).foregroundStyle(JottieStyle.muted).lineSpacing(6).fixedSize(horizontal: false, vertical: true) }
}

@MainActor struct FolderEditor: View {
    @ObservedObject var model: LibraryViewModel
    @ViewState var folder: Folder
    @Environment(\.dismiss) var dismiss
    @ViewState private var aliases = ""
    @ViewState private var remoteURL = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Folder").font(.title2)
            TextField("Name", text: $folder.name)
            TextField("Tag aliases (comma separated)", text: $aliases)
            Picker("Parent", selection: Binding(get: { folder.parentID?.uuidString ?? "" }, set: { folder.parentID = UUID(uuidString: $0) })) {
                Text("Root").tag("")
                ForEach(model.flatFolders.filter {
                    !LibraryStore.descendants(folder.id, in: model.folders).contains($0.folder.id)
                }, id: \.folder.id) { item in Text(String(repeating: "  ", count: item.depth) + item.folder.name).tag(item.folder.id.uuidString) }
            }
            Divider()
            Text("SharePoint / OneDrive publishing").font(.headline)
            if let destination = folder.destination {
                Text(destination.webURL).font(.caption).textSelection(.enabled)
                Button("Disable publishing for this folder") { folder.destination = nil }
            }
            TextField("Destination folder sharing URL", text: $remoteURL)
            Button("Connect destination and enable publication") {
                Task {
                    folder.aliases = aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    if await model.saveFolder(folder) { await model.connect(folder, url: remoteURL) }
                    if let updated = model.folders.first(where: { $0.id == folder.id }) { folder = updated }
                }
            }.disabled(remoteURL.isEmpty || folder.name.isEmpty)
            Text("Applies to this folder and descendants unless a subfolder has its own destination. Unfiled meetings in Import stay local.").font(.caption).foregroundStyle(.secondary)
            if let message = model.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            HStack {
                if model.folders.contains(where: { $0.id == folder.id }) {
                    Button("Delete empty folder", role: .destructive) {
                        Task {
                            do { try await model.store.deleteFolder(folder.id); await model.reload(); dismiss() }
                            catch { model.message = error.localizedDescription }
                        }
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    folder.aliases = aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    Task { if await model.saveFolder(folder) { dismiss() } }
                }.disabled(folder.name.trimmingCharacters(in: .whitespaces).isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 580)
            .font(JottieStyle.font()).foregroundStyle(JottieStyle.foreground).background(JottieStyle.background)
            .textFieldStyle(JottieInputStyle()).buttonStyle(JottieButtonStyle(kind: .outline))
            .onAppear { aliases = folder.aliases.joined(separator: ", ") }
    }
}

@MainActor struct SpeakerEditor: View {
    @ObservedObject var model: LibraryViewModel
    let meeting: Meeting
    @ViewState private var names: [String: String] = [:]
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Speaker corrections").font(.title2)
            Text("Only name a channel when you know who spoke. A shared remote channel may contain several people.").font(.callout).foregroundStyle(.secondary)
            ForEach(Array(Set(meeting.segments.map(\.speaker))).sorted(), id: \.self) { label in
                TextField(label, text: Binding(get: { names[label] ?? "" }, set: { names[label] = $0 }))
                ForEach(Array((meeting.analysis?.analysis.speakerCandidates ?? []).filter { $0.label == label }.enumerated()), id: \.offset) { _, candidate in
                    HStack {
                        Text("Unconfirmed: \(candidate.name) · \(candidate.evidence.map(\.quote).joined(separator: " "))").font(.caption)
                        Button("Use name") { names[label] = candidate.name }
                    }
                }
            }
            Text("Source utterances stay unchanged. Regenerate analysis to apply corrected names to a new summary revision.").font(.caption)
            HStack {
                Spacer(); Button("Cancel") { dismiss() }
                Button("Save") {
                    Task {
                        do {
                            for (label, name) in names { try await model.store.setSpeaker(label, name: name, meetingID: meeting.id) }
                            await model.reload(); dismiss()
                        } catch { model.message = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 520).onAppear { names = meeting.speakerNames }
    }
}
