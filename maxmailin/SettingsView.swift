@testable import ArchiveCore
//
//  SettingsView.swift
//  mailin
//
//  Apple-grade Settings interface following Human Interface Guidelines
//

import SwiftUI
import TipKit
import UserNotifications

/// Part S: the List Mode preference is a PURE presentation choice — both modes
/// (Simple `ArchiveListView`, Advanced `ParsedEmailListView`) page the same
/// bounded repository-backed architecture. The old key `useV2ArchiveList`
/// carried rollback connotations from the cutover and is migrated once.
enum ListModePreference {
    static let key = "listModeSimple"
    /// §27 "no silent feature loss": the DEFAULT list is Advanced — the full
    /// v1-parity toolkit (sorts, filters, multi-select, tags, threads, bulk
    /// actions). Simple is an opt-in minimal mode, never the surprise a v1
    /// user upgrades into. Guarded by testDefaultListModeIsAdvanced.
    static let defaultSimple = false
    private static let legacyKey = "useV2ArchiveList"

    /// One-time preference migration: carry the user's stored choice over to
    /// the new key, then remove the legacy key so no rollback flag remains.
    static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: key) == nil,
           let legacy = defaults.object(forKey: legacyKey) as? Bool {
            defaults.set(legacy, forKey: key)
        }
        defaults.removeObject(forKey: legacyKey)
    }
}

struct SettingsView: View {
    @EnvironmentObject var storeManager: StoreManager
    @ObservedObject private var forensicManager = ForensicManager.shared
    @ObservedObject private var personaManager = PersonaManager.shared
    @ObservedObject private var collabManager = CollaborationManager.shared
    @AppStorage("defaultSenderEmail") private var defaultSenderEmail = ""
    @AppStorage("autoDetectSender") private var autoDetectSender = true
    @AppStorage("showInlineImages") private var showInlineImages = true
    @AppStorage("enableAIFeatures") private var enableAIFeatures = true
    @Environment(ModuleRegistry.self) private var modules
    @AppStorage("emailListDensity") private var emailListDensity = "comfortable"
    // Simple (true) = clean ArchiveListView; Advanced (false) = full-filter
    // toolkit list. Both are bounded + repository-backed (Part S).
    @AppStorage(ListModePreference.key) private var preferSimpleList = ListModePreference.defaultSimple
    @AppStorage("showEmailPreviews") private var showEmailPreviews = true
    @AppStorage("showBasicTagPills") private var showBasicTagPills = false
    @AppStorage("autoAdvanceAfterTag") private var autoAdvanceAfterTag = true
    @AppStorage(DocumentCapturePrefs.autoKey) private var autoCaptureDocs = true
    @AppStorage("wfAutoSave") private var wfAutoSave = true
    @AppStorage("wfAutoComplete") private var wfAutoComplete = true
    @State private var tombstoneCount = 0
    @State private var showForgetDeletedConfirm = false
    @AppStorage("hasConsentedToCloudAI") private var hasConsentedToCloudAI = false
    @AppStorage("customModelName") private var customModelName = ""
    @State private var savedDataCleared = false
    @State private var showClearConfirmation = false
    @State private var fidelityHealRunning = false
    @State private var fidelityHealReport: String?
    @State private var showSourceVerifyPicker = false
    @State private var sourceVerifyResult: (passed: Bool, detail: String)?

    /// Re-hash a picked original file and compare it to the values recorded at
    /// import. The verdict goes to the audit log either way — a failed
    /// integrity check is exactly the kind of event the log exists for.
    private func verifyPickedSourceFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let verdict = forensicManager.verifySourceFile(at: url)
        sourceVerifyResult = verdict
        forensicManager.logAction(
            verdict.passed ? "Source File Verified" : "Source File Verification FAILED",
            detail: verdict.detail)
    }

    /// Full Fidelity Restore: pick original archive files, re-parse, and
    /// heal matching rows in place (SQLiteEmailStore.healFidelity).
    private func runFidelityHeal() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose the ORIGINAL archive files (.mbox/.eml) you imported before"
        panel.prompt = "Restore"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        #else
        // iOS uses the standard import flow (full fidelity already).
        let urls: [URL] = []
        guard !urls.isEmpty else { return }
        #endif
        fidelityHealRunning = true
        fidelityHealReport = nil
        Task { @MainActor in
            var total = SQLiteEmailStore.FidelityHealResult()
            var failures: [String] = []
            for url in urls {
                do {
                    let emails = try await Task.detached(priority: .userInitiated) {
                        try MBOXParser.parse(fileURL: url, senderEmail: "")
                    }.value
                    let result = try await SQLiteEmailStore.shared.healFidelity(from: emails)
                    total.healed += result.healed
                    total.alreadyFull += result.alreadyFull
                    total.unmatched += result.unmatched
                } catch {
                    failures.append(url.lastPathComponent)
                }
            }
            fidelityHealRunning = false
            var report = "Restored full detail for \(total.healed) email(s); \(total.alreadyFull) already complete; \(total.unmatched) not in your archive."
            if !failures.isEmpty { report += " Could not read: \(failures.joined(separator: ", "))." }
            fidelityHealReport = report
            if total.healed > 0 {
                NotificationCenter.default.post(name: .fidelityBackfillCompleted, object: nil)
                AttachmentTextIndexJob.shared.kickIfNeeded()   // new raw → contents indexable
            }
        }
    }
    @State private var clearError: String?
    @AppStorage(DigestScheduler.enabledKey) private var weeklyDigestEnabled = false
    #if os(macOS)
    @AppStorage("menuBarSearchEnabled") private var menuBarSearchEnabled = true
    #endif
    /// B6 / rule 7: online-capable, off by default.
    @AppStorage(SpotlightIndexer.appleIntelligenceKey) private var spotlightAppleIntelligence = false
    @State private var showClearTempConfirmation = false
    @State private var showResetSettingsConfirmation = false
    @State private var showClearForensicConfirmation = false
    @State private var tempFilesCleared = false
    @State private var settingsReset = false
    @State private var forensicDataCleared = false
    @State private var showDeleteAllConfirmation = false
    @State private var deleteAllCounts = ClearArchiveConfirmation.Counts()
    @State private var allDataDeleted = false
    @ObservedObject private var compliance = LegalComplianceManager.shared
    #if MAILIN_CLOUD_AI && !NO_NETWORK_BUILD
    @ObservedObject private var cloudAI = CloudAIManager.shared
    #endif
    @State private var openAIKeyInput = ""
    @State private var anthropicKeyInput = ""
    @State private var showCloudAIConsentAlert = false
    @State private var showAPIKeyAlert = false
    @State private var apiKeyTestResult = ""
    @State private var isTestingAPIKey = false
    // Mail Account
    #if os(iOS)
    @State private var showFolderPicker = false
    #endif
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    var body: some View {
        TabView {
            // v3.0 §3.3: the one switchboard for the four pages. First tab so
            // "what is on, what is running" is the first thing Settings shows.
            ModulesSettingsView()
                .tabItem {
                    Label("Modules", systemImage: "square.grid.2x2")
                }

            // §3-S7: is the archive healthy and recoverable?
            ArchiveHealthView()
                .tabItem {
                    Label("Health", systemImage: "heart.text.square")
                }

            // 3.1 R10: deleted-email recovery (only while the switch is on).
            if modules.isOn(.v31Recovery) {
                TierGate(feature: .recovery) { NavigationStack { RecoveryCenterView() } }
                    .tabItem {
                        Label("Recovery", systemImage: "arrow.counterclockwise.circle")
                    }
            }

            // 3.1 T0: Review Pack (send a scope for review, merge responses).
            if modules.isOn(.v31ReviewPack) {
                NavigationStack { ReviewPackView() }
                    .tabItem {
                        Label("Review Pack", systemImage: "shippingbox")
                    }
            }

            // 3.1 S6: mailin Scripts.
            if modules.isOn(.v31Scripts) {
                TierGate(feature: .scripts) { ScriptsView() }
                    .tabItem {
                        Label("Scripts", systemImage: "curlybraces")
                    }
            }

            // 3.1/3.2 T1+: team review on a shared case folder.
            if modules.isOn(.v31TeamCase) {
                NavigationStack { TeamCaseView() }
                    .tabItem {
                        Label("Team", systemImage: "person.3")
                    }
            }

            profileSettings
                .tabItem {
                    Label("Profile", systemImage: personaManager.selectedPersona.icon)
                }

            generalSettings
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            parsingSettings
                .tabItem {
                    Label("Parsing", systemImage: "envelope.open")
                }
            
            displaySettings
                .tabItem {
                    Label("Display", systemImage: "eyeglasses")
                }
            
            aiSettings
                .tabItem {
                    Label("AI", systemImage: "brain")
                }

            advancedSettings
                .tabItem {
                    Label("Advanced", systemImage: "slider.horizontal.3")
                }

            forensicSettings
                .tabItem {
                    Label("Forensic", systemImage: "shield.checkered")
                }

            collaborationSettings
                .tabItem {
                    Label("Collaboration", systemImage: "person.2")
                }

            helpAndTipsSettings
                .tabItem {
                    Label("Help", systemImage: "questionmark.circle")
                }

        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 540, minHeight: 380, idealHeight: 520)
        #endif
        // Settings is its own window on macOS and its own sheet on iOS: it
        // hosts its own paywall, so Upgrade works here without returning to
        // the main window's current page.
        .purchasePresenter(target: .settings)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Settings"))
    }

    // MARK: - Profile / Persona Settings
    private var profileSettings: some View {
        Form {
            Section {
                ForEach(PersonaManager.Persona.pickableCases, id: \.rawValue) { persona in
                    Button {
                        personaManager.switchPersona(to: persona)
                    } label: {
                        HStack(spacing: Spacing.small) {
                            Image(systemName: persona.icon)
                                .font(.title3)
                                .foregroundColor(persona.accentColor)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(persona.displayName)
                                    .font(Typography.headline)
                                    .foregroundColor(.primary)
                                Text(persona.tagline)
                                    .font(Typography.caption1)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            if personaManager.selectedPersona == persona {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(persona.accentColor)
                                    .font(.body)
                            }
                        }
                        .padding(.vertical, Spacing.xxSmall)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Choose Your Role")
                    .font(.headline)
            } footer: {
                Text("Your role customizes the interface: sidebar layout, quick filters, export options, and AI suggestions are tailored to your workflow.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                HStack {
                    Text("Current Profile")
                    Spacer()
                    Label(personaManager.selectedPersona.displayName, systemImage: personaManager.selectedPersona.icon)
                        .foregroundColor(personaManager.selectedPersona.accentColor)
                        .fontWeight(.medium)
                }

                HStack {
                    Text("Default Density")
                    Spacer()
                    Text(personaManager.config.defaultDensity.capitalized)
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Forensic Mode")
                    Spacer()
                    Text(personaManager.config.showForensicByDefault ? String(localized: "Auto-enabled") : String(localized: "Manual"))
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("AI Features")
                    Spacer()
                    Text(personaManager.config.enableAIByDefault ? String(localized: "Enabled") : String(localized: "On Request"))
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("Active Configuration")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Interface language

    /// The language the interface is actually showing, named in that language
    /// (e.g. "Deutsch"). `Bundle.main.preferredLocalizations` is the OS's
    /// pick from the app's 11 localizations after the system and per-app
    /// language settings are applied, so it is the truth, not a guess.
    static var interfaceLanguageName: String {
        let identifier = Bundle.main.preferredLocalizations.first ?? "en"
        let name = Locale(identifier: identifier).localizedString(forIdentifier: identifier) ?? identifier
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// Opens the system setting that chooses mailin's language: the app's own
    /// page in the Settings app on iOS (which carries the Language row), the
    /// Language & Region pane on macOS.
    static func openSystemLanguageSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #else
        // Language & Region first; if that pane cannot be opened on this
        // system, the General pane it lives under; if even that fails, the
        // System Settings app itself.
        let candidates = [
            "x-apple.systempreferences:com.apple.Localization-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.general",
            "x-apple.systempreferences:"
        ].compactMap(URL.init(string:))
        for url in candidates where NSWorkspace.shared.open(url) {
            return
        }
        #endif
    }

    // MARK: - General Settings
    private var generalSettings: some View {
        Form {
            Section {
                TextField("Default Email Address", text: $defaultSenderEmail)
                    .help("Your primary email address for automatic filtering")
                    .accessibilityLabel("Default email address")
                    .accessibilityHint("Your primary email address for automatic filtering")

                Toggle("Auto-detect sender from emails", isOn: $autoDetectSender)
                    .help("Automatically identify your email from the most common sender")
                    .accessibilityLabel("Auto-detect sender")
                    .accessibilityHint("Automatically identify your email from the most common sender")
            } header: {
                Text("Email Identity")
                    .font(.headline)
            }

            Section {
                Toggle("Auto-save my work to Documents", isOn: $autoCaptureDocs)
                    .help("When on, using a tool records its result to Documents automatically — no need to press Save each time.")
                    .accessibilityLabel("Auto-save my work to Documents")
            } header: {
                Text("Documents & History")
                    .font(.headline)
            } footer: {
                Text("Every job you do is kept under a document number you can reopen, export to CSV, and pull into reports. Turn this off to save manually with a button instead.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                Toggle("Auto-save workflow steps as I go", isOn: $wfAutoSave)
                    .help("When on, your entries in a workflow save automatically as you type. Off = press Save on each step.")
                    .accessibilityLabel("Auto-save workflow steps")
                Toggle("Auto-complete a step when it's filled", isOn: $wfAutoComplete)
                    .help("When on, a workflow step marks itself done once its required fields are filled. Off = press Mark done / Sign off yourself.")
                    .accessibilityLabel("Auto-complete workflow steps")
            } header: {
                Text("Workflows")
                    .font(.headline)
            } footer: {
                Text("Controls the guided workflow runner. With both off, you save and finalize every step by hand — Forensic and Legal users who want an explicit sign-off on each step may prefer that. You can also flip these from the sliders menu in any workflow window.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                Button(role: .destructive) {
                    showForgetDeletedConfirm = true
                } label: {
                    Label("Forget deleted emails (allow re-import)", systemImage: "arrow.uturn.backward")
                }
                .disabled(tombstoneCount == 0)
                .help("Re-importing a file never brings back emails you deleted. Forget that history to allow re-importing them.")
                .alert("Forget deleted emails?", isPresented: $showForgetDeletedConfirm) {
                    Button("Cancel", role: .cancel) {}
                    Button("Forget", role: .destructive) {
                        Task {
                            try? await SQLiteEmailStore.shared.clearDeletionTombstones()
                            tombstoneCount = (try? await SQLiteEmailStore.shared.tombstoneCount()) ?? 0
                        }
                    }
                } message: {
                    Text("After this, re-importing a file that includes previously-deleted emails will add them back. It does not restore anything on its own.")
                }
            } header: {
                Text("Deleted Emails")
                    .font(.headline)
            } footer: {
                Text(tombstoneCount == 0
                     ? "mailin remembers emails you delete so re-importing the same file never silently brings them back."
                     : "mailin is remembering \(tombstoneCount) deleted email\(tombstoneCount == 1 ? "" : "s") so re-importing the same file won't bring them back. Forget them to allow re-importing.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .task {
                tombstoneCount = (try? await SQLiteEmailStore.shared.tombstoneCount()) ?? 0
            }

            // Interface language: the app follows the system (or per-app)
            // language the OS picks from its 11 localizations. There is no
            // in-app picker by design; this row names the language in use and
            // takes the user straight to the system setting that changes it.
            Section {
                HStack {
                    Text("Interface language")
                    Spacer()
                    Text(Self.interfaceLanguageName)
                        .foregroundColor(.secondary)
                        .accessibilityLabel(Text("Interface language: \(Self.interfaceLanguageName)"))
                }
                Button {
                    Self.openSystemLanguageSettings()
                } label: {
                    Label("Change Language…", systemImage: "globe")
                }
                .help("Opens the system setting where mailin's language is chosen")
            } header: {
                Text("Language")
                    .font(.headline)
            } footer: {
                #if os(iOS)
                Text("mailin follows your system language and is available in 11 languages. To use a different language for mailin only, open Settings ▸ mailin ▸ Language. The change applies the next time mailin opens.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                #else
                Text("mailin follows your system language and is available in 11 languages. To use a different language for mailin only, add mailin under System Settings ▸ General ▸ Language & Region ▸ Applications. The change applies the next time mailin opens.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                #endif
            }

            #if os(macOS)
            Section {
                Toggle("Menu Bar Quick Search", isOn: $menuBarSearchEnabled)
                    .help("Search your whole archive from the menu bar without opening the app")
                    .accessibilityLabel("Menu bar quick search")
            } header: {
                Text("Menu Bar")
                    .font(.headline)
            } footer: {
                Text("Adds a mailin icon to the menu bar — type to search, Return opens the top result.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            #endif

            Section {
                Toggle("Weekly Digest", isOn: $weeklyDigestEnabled)
                    .onChange(of: weeklyDigestEnabled) { _, enabled in
                        if enabled {
                            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                            DigestScheduler.shared.checkAndDeliver()
                        }
                    }
                    .help("Once a week, a notification summarizes how many new emails matched each of your saved searches")
                    .accessibilityLabel("Weekly digest notification")
            } header: {
                Text("Weekly Digest")
                    .font(.headline)
            } footer: {
                Text("One local notification per week with new-match counts for your saved searches. Computed entirely on-device; nothing leaves your device.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            #if os(iOS)
            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    Text(notificationStatusLabel)
                        .foregroundColor(.secondary)
                }

                switch notificationStatus {
                case .notDetermined:
                    Button("Enable Notifications") {
                        requestNotificationsOptIn()
                    }
                case .denied:
                    Button("Open System Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                default:
                    EmptyView()
                }
            } header: {
                Text("Notifications")
                    .font(.headline)
            } footer: {
                Text("Optional. Lets mailin alert you about import progress and high-severity findings (phishing, PII exposure, anomalies). The app works fully without notifications.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            #endif

            // CRASH-02: where crash reports are kept (no banner in the window).
            CrashReportsSection()

            // Plan & Purchases: the one purchase section in Settings (it used
            // to be duplicated here and under Advanced with no restore result).
            PlanAndPurchasesSection()

        }
        .formStyle(.grouped)
        .padding()
        #if os(iOS)
        .task { await refreshNotificationStatus() }
        #endif
    }

    #if os(iOS)
    private var notificationStatusLabel: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral: return String(localized: "Enabled")
        case .denied: return String(localized: "Blocked in System Settings")
        case .notDetermined: return String(localized: "Not Enabled")
        @unknown default: return String(localized: "Unknown")
        }
    }

    private func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        await MainActor.run { notificationStatus = settings.authorizationStatus }
    }

    private func requestNotificationsOptIn() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            Task { await refreshNotificationStatus() }
        }
    }
    #endif
    
    // MARK: - Parsing Settings
    private var parsingSettings: some View {
        Form {
            Section {
                Toggle("Enable inline images", isOn: $showInlineImages)
                    .help("Display embedded images in HTML emails")
            } header: {
                Text("Content Processing")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
    
    // MARK: - Display Settings
    private var displaySettings: some View {
        Form {
            Section {
                Picker("List Mode", selection: $preferSimpleList) {
                    Text("Simple").tag(true)
                    Text("Advanced").tag(false)
                }
                .pickerStyle(.segmented)
                .help("Simple: a fast, clean list (search + date filter). Advanced: the full filter/sort/smart-tag/saved-search toolkit. Both scale to any archive size.")

                Text(preferSimpleList
                     ? "Simple — fast, clean browsing. Search and date range cover the whole archive."
                     : "Advanced — sort, smart-tag, sender/domain and saved-search filters over the same paged archive.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } header: {
                Text("List Mode")
                    .font(.headline)
            }

            Section {
                Picker("Email List Density", selection: $emailListDensity) {
                    Text("Compact").tag("compact")
                    Text("Comfortable").tag("comfortable")
                    Text("Spacious").tag("spacious")
                }
                .help("Controls the spacing between emails in the list")

                Toggle("Show email previews", isOn: $showEmailPreviews)
                    .help("Show a snippet of the email body in the list view")

                Toggle("Show fact labels (advanced)", isOn: $showBasicTagPills)
                    .help("Advanced labels: gray pills for plain facts (Sent, Received, Has Attachment) on every row. They appear only when Pro mode is also on — off keeps the list clean; those facts are already visible elsewhere.")
            } header: {
                Text("Email List")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
    
    // MARK: - Advanced Settings
    private var advancedSettings: some View {
        Form {
            Section {
                // Full Fidelity Restore — heals archives migrated from v1
                // (labels/attachments/raw source restored IN PLACE from the
                // original files; no duplicates, review state untouched).
                Button(fidelityHealRunning ? String(localized: "Restoring…") : String(localized: "Restore Full Fidelity from Original Files…")) {
                    runFidelityHeal()
                }
                .disabled(fidelityHealRunning)
                .help("Re-read your original .mbox files and restore full detail (attachments, raw source) to already-imported emails — nothing is duplicated")
                if let report = fidelityHealReport {
                    Text(report)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Button("Clear saved email data") {
                    showClearConfirmation = true
                }
                .disabled(savedDataCleared || !EmailPersistence.hasSavedData)
                .alert("Clear Saved Data", isPresented: $showClearConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear", role: .destructive) {
                        // §11: canonical clear — SQLite + FTS + legacy stores +
                        // checkpoints + Spotlight + no-resurrection tombstone.
                        Task { @MainActor in
                            do {
                                _ = try await ArchiveLifecycleService.shared.clearArchive()
                                savedDataCleared = true
                                NotificationCenter.default.post(name: .dataClearedByUser, object: nil)
                            } catch {
                                clearError = error.localizedDescription
                            }
                        }
                    }
                } message: {
                    Text("This will permanently delete all saved email data. This action cannot be undone.")
                }

                if let clearError {
                    Text("Clear failed: \(clearError)")
                        .font(.caption)
                        .foregroundColor(.red)
                }
                if savedDataCleared {
                    Text("Saved data cleared successfully.")
                        .font(.caption)
                        .foregroundColor(.readableGreen)
                }

                Button("Clear all temporary files") {
                    showClearTempConfirmation = true
                }
                .alert("Clear Temporary Files", isPresented: $showClearTempConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear", role: .destructive) {
                        clearTempFiles()
                        tempFilesCleared = true
                    }
                } message: {
                    Text("This will delete all temporary files created by mailin. This is safe but cannot be undone.")
                }

                if tempFilesCleared {
                    Text("Temporary files cleared.")
                        .font(.caption)
                        .foregroundColor(.readableGreen)
                }

                Button("Reset all settings") {
                    showResetSettingsConfirmation = true
                }
                .foregroundColor(.red)
                .alert("Reset All Settings", isPresented: $showResetSettingsConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset", role: .destructive) {
                        resetSettings()
                        settingsReset = true
                    }
                } message: {
                    Text("This will restore all settings to their defaults. Your email data will not be affected.")
                }

                if settingsReset {
                    Text("Settings restored to defaults.")
                        .font(.caption)
                        .foregroundColor(.readableGreen)
                }
            } header: {
                Text("Maintenance")
                    .font(.headline)
            }
            
            Section {
                Picker("Auto-delete data after", selection: $compliance.dataRetentionDays) {
                    Text("Never").tag(0)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("180 days").tag(180)
                    Text("1 year").tag(365)
                }

                Toggle("Let Apple Intelligence summarise mail in Spotlight", isOn: $spotlightAppleIntelligence)
                    .onChange(of: spotlightAppleIntelligence) { _, _ in
                        // Every indexed email carries the current choice.
                        SpotlightIndexer.shared.indexAllFromArchive()
                    }
                Text("Off: mail is indexed for Spotlight on this device only. On: the system may summarise and rank indexed mail with Apple Intelligence, which can use Private Cloud Compute. Changing this indexes the archive again.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button("Delete All My Data", role: .destructive) {
                    // Rule 4: count first, then confirm with the number.
                    Task { @MainActor in
                        deleteAllCounts = await ClearArchiveConfirmation.count()
                        showDeleteAllConfirmation = true
                    }
                }
                .alert("Delete All Data", isPresented: $showDeleteAllConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Delete Everything", role: .destructive) {
                        // §11.2: canonical erase-all (clearArchive + forensic
                        // history + receipts + prefs/keychain/temp).
                        Task { @MainActor in
                            _ = await ArchiveLifecycleService.shared.eraseAllData()
                            allDataDeleted = true
                        }
                    }
                } message: {
                    Text(ClearArchiveConfirmation.deleteAllMessage(deleteAllCounts))
                }

                if allDataDeleted {
                    Text("All data has been deleted. Restart the app for a clean state.")
                        .font(.caption)
                        .foregroundColor(.readableGreen)
                }

                if !compliance.termsAcceptedDateString.isEmpty {
                    HStack {
                        Text("Terms accepted")
                        Spacer()
                        Text(compliance.acceptedTermsVersion)
                            .foregroundColor(.secondary)
                    }
                    .font(.caption)
                }
            } header: {
                Label("Data & Privacy", systemImage: "hand.raised.fill")
                    .font(.headline)
            } footer: {
                Text("mailin collects zero data. All processing is on-device. Use \"Delete All My Data\" to exercise your right to data deletion (GDPR Art. 17 / CCPA).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("Build")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: Spacing.medium) {
                    if let privacyURL = URL(string: "https://sasmalgiri.github.io/mailin/privacy") {
                        Link("Privacy Policy", destination: privacyURL)
                            .font(Typography.caption1)
                    }
                    if let termsURL = URL(string: "https://sasmalgiri.github.io/mailin/terms") {
                        Link("Terms of Use", destination: termsURL)
                            .font(Typography.caption1)
                    }
                }
            } header: {
                Text("About")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Help & Tips Settings
    @State private var showWhatsNewFromSettings = false
    @State private var tipsReset = false

    private var helpAndTipsSettings: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: Spacing.medium) {
                    helpCard(icon: "1.circle.fill", title: String(localized: "Import an Archive"), description: String(localized: "Use File > Open (⌘O) or drag-and-drop an .mbox, .eml, .msg, or .pst file into the window."), color: .blue)
                    helpCard(icon: "2.circle.fill", title: String(localized: "Browse & Filter"), description: String(localized: "Use the filter bar to narrow results by tag, date, sender, or attachment type. Toggle AI and Pro for more filters."), color: .purple)
                    helpCard(icon: "3.circle.fill", title: String(localized: "Analyze & Export"), description: String(localized: "Click any email to view details. Use the Analysis and Export menus for advanced tools."), color: .green)
                }
            } header: {
                Label("Quick Start", systemImage: "play.circle")
                    .font(.headline)
            }

            Section {
                helpRow(icon: "brain", title: String(localized: "AI Button"), description: String(localized: "Enables AI-powered tags: sentiment, priority, phishing detection, and email classification."), color: .purple)
                helpRow(icon: "gearshape", title: String(localized: "Pro Button"), description: String(localized: "Shows forensic, legal, and evidence features: Bates numbering, legal hold, chain of custody."), color: .orange)
                helpRow(icon: "tag", title: String(localized: "Tag Pills"), description: String(localized: "Click any tag on an email to see all applicable tags. Set manual tags to override AI suggestions."), color: .teal)
                helpRow(icon: "line.3.horizontal.decrease.circle", title: String(localized: "Filter Chips"), description: String(localized: "Add filter chips from the + menu. Active chips narrow the visible email list. Click × to remove."), color: .blue)
                helpRow(icon: "magnifyingglass", title: String(localized: "Search Syntax"), description: String(localized: "Use AND, OR, NOT for boolean search. Wrap regex in /slashes/. Use \"word1\" NEAR/5 \"word2\" for proximity.") + " " + AppLimits.regexWordStartNote, color: .green)
            } header: {
                Label("Feature Guide", systemImage: "lightbulb")
                    .font(.headline)
            }

            Section {
                HStack {
                    Label("Keyboard Shortcuts", systemImage: "keyboard")
                    Spacer()
                    Text("⌘⇧/")
                        .font(Typography.monoSmall)
                        .foregroundColor(AppColors.secondary)
                }
                .help("Press ⌘⇧/ to see all keyboard shortcuts")

                HStack {
                    Label("Command Palette", systemImage: "terminal")
                    Spacer()
                    Text("⌘⇧P")
                        .font(Typography.monoSmall)
                        .foregroundColor(AppColors.secondary)
                }
                .help("Press ⌘⇧P to open the command palette for quick access to all features")

                HStack {
                    Label("Guided Search", systemImage: "text.magnifyingglass")
                    Spacer()
                    Text("Help > Search Help")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }
            } header: {
                Label("Shortcuts", systemImage: "bolt")
                    .font(.headline)
            }

            Section {
                Button("Show What's New") {
                    showWhatsNewFromSettings = true
                }

                Button("Reset All Tips") {
                    try? Tips.resetDatastore()
                    tipsReset = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        tipsReset = false
                    }
                }

                if tipsReset {
                    Label("Tips reset — they will appear again as you use the app.", systemImage: "checkmark.circle")
                        .font(Typography.caption1)
                        .foregroundColor(.readableGreen)
                }
            } header: {
                Label("Tips & Updates", systemImage: "sparkles")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(isPresented: $showWhatsNewFromSettings) {
            WhatsNewView()
        }
    }

    private func helpCard(icon: String, title: String, description: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Image(systemName: icon)
                .scaledFont(size: 20)
                .foregroundColor(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Typography.callout)
                    .fontWeight(.semibold)
                Text(description)
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func helpRow(icon: String, title: String, description: String, color: Color) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: icon)
                .scaledFont(size: 14)
                .readableText(on: color)
                .frame(width: 26, height: 26)
                .background(color)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Typography.callout)
                    .fontWeight(.medium)
                Text(description)
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - AI Settings
    private var aiSettings: some View {
        Form {
            Section {
                // One switch for AI (owner, 2026-10-07): this toggle used to
                // drive only the 2.x "enableAIFeatures" flag (tags, one menu
                // item) while the AI Insights page kept working; turning AI
                // "off" here did not stop the assistant. It now turns the AI
                // Insights page on or off, and keeps the old flag in step.
                Toggle("Enable AI features", isOn: Binding(
                    get: { modules.isEnabled(.aiInsights) },
                    set: { on in
                        if on { try? modules.enable(.aiInsights) } else if OrgPolicy.confirmAllowed(.manageModules) { modules.disable(.aiInsights) }
                        enableAIFeatures = modules.isEnabled(.aiInsights)
                    }
                ))
                    .help("Turns on the AI Insights page and AI analysis")
                    .accessibilityIdentifier("settings.ai.enable")
                #if canImport(FoundationModels)
                if #available(macOS 26, iOS 26, *) {
                    AppleIntelligenceStatusRow()
                }
                #endif
            } header: {
                Text("On-Device AI")
                    .font(.headline)
            } footer: {
                Text("Uses Apple Intelligence (FoundationModels) when available. All processing stays on your device. The same switch is the AI Insights page in Settings ▸ Modules.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            #if MAILIN_CLOUD_AI && !NO_NETWORK_BUILD
            Section {
                Toggle("Enable Cloud AI", isOn: Binding(
                    get: { cloudAI.isEnabled },
                    set: { newValue in
                        if newValue && !hasConsentedToCloudAI {
                            showCloudAIConsentAlert = true
                        } else {
                            cloudAI.isEnabled = newValue
                        }
                    }
                ))
                    .help("Use cloud AI providers (OpenAI, Anthropic) for enhanced analysis")
                    .alert("Enable Cloud AI?", isPresented: $showCloudAIConsentAlert) {
                        Button("Enable Cloud AI") {
                            hasConsentedToCloudAI = true
                            cloudAI.isEnabled = true
                        }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("Cloud AI sends email excerpts and metadata to third-party AI providers (OpenAI or Anthropic) for analysis. Your data will leave this device and be processed on external servers.\n\nYou provide your own API key. mailin does not collect or store any data sent to these providers.\n\nDo not enable this for sensitive, privileged, or legally protected communications.")
                    }

                if cloudAI.isEnabled {
                    Toggle("Prefer Cloud AI over on-device", isOn: $cloudAI.preferCloudAI)
                        .help("When enabled, cloud AI is used as the primary engine; on-device AI is the fallback")

                    Picker("Provider", selection: $cloudAI.selectedProvider) {
                        ForEach(CloudAIProviderType.allCases, id: \.self) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }

                    Picker("Model", selection: $cloudAI.selectedModel) {
                        ForEach(cloudAI.selectedProvider.defaultModels, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                    .onChange(of: cloudAI.selectedProvider) { _, newProvider in
                        cloudAI.selectedModel = newProvider.defaultModel
                    }
                }
            } header: {
                Text("Cloud AI")
                    .font(.headline)
            } footer: {
                if forensicManager.isEnabled {
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: "shield.checkered")
                            .foregroundColor(.readableOrange)
                        Text("Forensic Mode is active — Cloud AI is blocked to maintain chain of custody.")
                            .font(.caption)
                            .foregroundColor(.readableOrange)
                    }
                } else {
                    Text("Cloud AI sends email content to external servers for analysis. Do not use with sensitive or privileged data.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if cloudAI.isEnabled {
                Section {
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Text("OpenAI API Key")
                            .font(Typography.callout)
                            .fontWeight(.medium)
                        HStack {
                            SecureField("sk-...", text: $openAIKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .onAppear { openAIKeyInput = cloudAI.apiKeyFor(.openAI) }
                            Button("Save") {
                                cloudAI.setAPIKey(openAIKeyInput, for: .openAI)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(openAIKeyInput.isEmpty)
                            if !cloudAI.apiKeyFor(.openAI).isEmpty {
                                Button(role: .destructive) {
                                    cloudAI.clearAPIKey(for: .openAI)
                                    openAIKeyInput = ""
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("Remove OpenAI key")
                                .controlSize(.small)
                            }
                        }
                        if !cloudAI.apiKeyFor(.openAI).isEmpty {
                            Label("Key saved", systemImage: "checkmark.circle.fill")
                                .font(Typography.caption2)
                                .foregroundColor(.readableGreen)
                        }
                    }

                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Text("Anthropic API Key")
                            .font(Typography.callout)
                            .fontWeight(.medium)
                        HStack {
                            SecureField("sk-ant-...", text: $anthropicKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .onAppear { anthropicKeyInput = cloudAI.apiKeyFor(.anthropic) }
                            Button("Save") {
                                cloudAI.setAPIKey(anthropicKeyInput, for: .anthropic)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(anthropicKeyInput.isEmpty)
                            if !cloudAI.apiKeyFor(.anthropic).isEmpty {
                                Button(role: .destructive) {
                                    cloudAI.clearAPIKey(for: .anthropic)
                                    anthropicKeyInput = ""
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("Remove Anthropic key")
                                .controlSize(.small)
                            }
                        }
                        if !cloudAI.apiKeyFor(.anthropic).isEmpty {
                            Label("Key saved", systemImage: "checkmark.circle.fill")
                                .font(Typography.caption2)
                                .foregroundColor(.readableGreen)
                        }
                    }
                } header: {
                    Text("API Keys")
                        .font(.headline)
                } footer: {
                    Text("API keys are stored securely in your device's Keychain. They are never sent anywhere except the selected AI provider.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section {
                    Button {
                        testAPIKey()
                    } label: {
                        HStack {
                            if isTestingAPIKey {
                                ProgressView()
                                    .scaleEffect(0.7)
                            }
                            Text(isTestingAPIKey ? "Testing..." : "Test Connection")
                        }
                    }
                    .disabled(isTestingAPIKey || !cloudAI.hasAPIKey)

                    if !apiKeyTestResult.isEmpty {
                        Text(apiKeyTestResult)
                            .font(Typography.caption1)
                            .foregroundColor(apiKeyTestResult.contains("Success") ? .readableGreen : .red)
                    }
                } header: {
                    Text("Connection Test")
                        .font(.headline)
                }
            }
            #endif
        }
        .formStyle(.grouped)
        .padding()
    }

    #if MAILIN_CLOUD_AI && !NO_NETWORK_BUILD
    private func testAPIKey() {
        isTestingAPIKey = true
        apiKeyTestResult = ""
        Task {
            do {
                let result = try await cloudAI.sendMessage(
                    systemPrompt: "You are a helpful assistant.",
                    userMessage: "Say 'Connection successful' in exactly those two words.",
                    maxTokens: 20
                )
                apiKeyTestResult = "Success: \(result.prefix(50))"
            } catch {
                apiKeyTestResult = "Failed: \(error.localizedDescription)"
            }
            isTestingAPIKey = false
        }
    }
    #endif

    // MARK: - Forensic Settings
    private var forensicSettings: some View {
        Form {
            Section {
                Toggle("Enable Forensic Mode", isOn: Binding(
                    get: { forensicManager.isEnabled },
                    set: { newValue in
                        forensicManager.setForensicMode(newValue, store: storeManager)
                    }
                ))
                    .help("Activates evidence integrity features: hash verification, audit logging and evidence tagging")
                    .accessibilityLabel("Forensic mode")

                Toggle("Auto-advance after tagging", isOn: $autoAdvanceAfterTag)
                    .help("Automatically move to the next unreviewed email after applying an evidence tag")
                    .accessibilityLabel("Auto-advance after tagging")

                if forensicManager.isEnabled {
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(.readableGreen)
                        Text("Active — hash checks, the audit log and evidence tags are on.")
                            .font(Typography.caption1)
                            .foregroundColor(.readableGreen)
                    }
                }
            } header: {
                Text("Forensic Mode")
                    .font(.headline)
            } footer: {
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
                    Text("Forensic mode enables hash verification of source files, a full audit log and evidence tagging, to maintain the chain of custody. All analysis runs on this device, as always.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Disclaimer: Forensic features are analytical tools and have NOT been independently validated for court admissibility. Verify all outputs independently before use in legal proceedings.")
                        .font(.caption)
                        .foregroundColor(.readableOrange)
                }
            }

            Section {
                TextField("Case Number", text: $forensicManager.caseNumber)
                    .help("Identifier for this forensic case (e.g., CASE-2026-0042)")
                    .accessibilityLabel("Case number")

                TextField("Examiner Name", text: $forensicManager.examinerName)
                    .help("Name of the forensic examiner")
                    .accessibilityLabel("Examiner name")

                TextField("Organization", text: $forensicManager.organization)
                    .help("Examiner's organization or agency")
                    .accessibilityLabel("Organization")
            } header: {
                Text("Case Information")
                    .font(.headline)
            } footer: {
                Text("This information is included in forensic exports and the audit log.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                if !forensicManager.sourceFileHashes.isEmpty {
                    ForEach(forensicManager.sourceFileHashes) { hash in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hash.filename)
                                .font(Typography.callout)
                                .fontWeight(.medium)
                            IdentifierText(String(localized: "SHA-256: \(hash.sha256.prefix(32))..."), style: .caption)
                            IdentifierText(String(localized: "SHA-1: \(hash.sha1)"), style: .caption)
                            IdentifierText(String(localized: "MD5: \(hash.md5)"), style: .caption)
                            Text("\(formatFileSize(hash.fileSize)) — Imported \(hash.importDate.formatted(date: .abbreviated, time: .shortened))")
                                .font(Typography.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    Button("Check a Source File Against Its Hash…") { showSourceVerifyPicker = true }
                        .controlSize(.small)
                        .fileImporter(isPresented: $showSourceVerifyPicker,
                                      allowedContentTypes: [.data],
                                      allowsMultipleSelection: false) { result in
                            verifyPickedSourceFile(result)
                        }
                    if let sourceVerifyResult {
                        Label(sourceVerifyResult.detail, systemImage: sourceVerifyResult.passed
                              ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(Typography.caption1)
                            .foregroundColor(sourceVerifyResult.passed ? .readableGreen : .red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("No source files imported yet.")
                        .font(Typography.caption1)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("Source File Integrity (MD5 + SHA-1 + SHA-256)")
                    .font(.headline)
            } footer: {
                // The eDiscovery preservation checklist tells the examiner to
                // "Verify source file integrity". `verifySourceFile` has always
                // been able to do it — nothing called it, so the instruction
                // had no button behind it. Matched by filename, so the file can
                // have been moved since the import.
                Text("Pick an original file to re-hash it and compare against the values recorded at import. Matched by filename.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                HStack {
                    Text("Audit log integrity")
                    Spacer()
                    switch forensicManager.integrityStatus {
                    case .verified:
                        Label("Verified", systemImage: "checkmark.seal.fill")
                            .foregroundColor(.readableGreen)
                            .font(.caption)
                    case .tampered(let detail):
                        Label("TAMPERED", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                            .font(.caption)
                            .help(Text(verbatim: detail))
                    case .noData:
                        Text("No entries")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    case .unknown:
                        Text("Not checked")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }

                Button("Verify Audit Log Integrity") {
                    _ = forensicManager.verifyAuditLogIntegrity()
                }
                .disabled(forensicManager.auditLog.isEmpty)

                HStack {
                    Text("Audit log entries")
                    Spacer()
                    Text("\(forensicManager.auditLog.count)")
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Per-email hashes stored")
                    Spacer()
                    Text("\(forensicManager.perEmailHashes.count)")
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Tagged emails")
                    Spacer()
                    Text("\(forensicManager.evidenceTags.count)")
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Annotations")
                    Spacer()
                    Text("\(forensicManager.annotations.count)")
                        .foregroundColor(.secondary)
                }

                Button("Clear all forensic data") {
                    showClearForensicConfirmation = true
                }
                .foregroundColor(.red)
                .alert("Clear Forensic Data", isPresented: $showClearForensicConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear", role: .destructive) {
                        forensicManager.clearForensicData()
                        forensicDataCleared = true
                    }
                } message: {
                    Text("This will permanently delete the audit log, file hashes, and all evidence tags. This cannot be undone.")
                }

                if forensicDataCleared {
                    Text("Forensic data cleared.")
                        .font(.caption)
                        .foregroundColor(.readableGreen)
                }
            } header: {
                Text("Forensic Data")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Collaboration Settings

    private var collaborationSettings: some View {
        Form {
            Section {
                if !storeManager.isProfessional {
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: "lock.fill")
                            .foregroundColor(.purple)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Professional Feature")
                                .font(Typography.headline)
                            Text("Review sharing requires the Professional tier.")
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                        }
                        Spacer()
                        Button("Upgrade") {
                            storeManager.showPaywall = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, Spacing.xxSmall)
                } else {
                    Toggle("Enable Review Sharing", isOn: $collabManager.isEnabled)
                        .help("Share review state with other reviewers via a shared folder (iCloud Drive, Dropbox, etc.)")
                        .onChange(of: collabManager.isEnabled) { _, enabled in
                            if enabled {
                                collabManager.startMonitoring()
                                collabManager.scanForReviewFiles()
                            } else {
                                collabManager.stopMonitoring()
                            }
                        }

                    if collabManager.isEnabled {
                        HStack {
                            Text("Your reviewer ID")
                            Spacer()
                            TextField("Reviewer ID", text: $collabManager.examinerID)
                                .frame(maxWidth: 200)
                                .textFieldStyle(.roundedBorder)
                        }
                        .help("Identifies your review state files. Other reviewers will see this name.")
                    }
                }
            } header: {
                Text("Review State Sharing")
                    .font(.headline)
            } footer: {
                Text("Share review progress (tags, annotations, custodians, legal holds) with other reviewers through a shared folder. Email content stays on each device — only review metadata is shared.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if collabManager.isEnabled {
                Section {
                    if let folder = collabManager.sharedFolderURL {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundColor(.blue)
                            VStack(alignment: .leading) {
                                Text(folder.lastPathComponent)
                                    .font(Typography.callout)
                                Text(folder.path)
                                    .font(Typography.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button("Change") {
                                chooseSharedFolder()
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Button {
                            chooseSharedFolder()
                        } label: {
                            Label("Choose Shared Folder", systemImage: "folder.badge.plus")
                        }
                        .help("Select a folder in iCloud Drive, Dropbox, or any shared location")
                    }

                    Toggle("Auto-export on changes", isOn: $collabManager.autoExport)
                        .help("Automatically save review state to the shared folder when you tag or annotate emails")
                } header: {
                    Text("Shared Folder")
                        .font(.headline)
                } footer: {
                    Text("Point this to a folder in iCloud Drive, Dropbox, Google Drive, or any shared location. mailin will watch for review state files from other reviewers.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section {
                    if collabManager.availableImports.isEmpty {
                        Text("No review state files from other reviewers found.")
                            .font(Typography.caption1)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(collabManager.availableImports) { file in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: Spacing.xxSmall) {
                                        if file.isNew {
                                            Circle()
                                                .fill(.blue)
                                                .frame(width: 8, height: 8)
                                        }
                                        Text(file.examiner)
                                            .font(Typography.callout)
                                            .fontWeight(file.isNew ? .semibold : .regular)
                                    }
                                    Text("\(file.age) \(file.caseNumber.isEmpty ? "" : "- Case: \(file.caseNumber)")")
                                        .font(Typography.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("Import") {
                                    importCollabFile(file)
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    Button {
                        collabManager.scanForReviewFiles()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                } header: {
                    HStack {
                        Text("Available from Others")
                            .font(.headline)
                        if collabManager.newImportCount > 0 {
                            Text("\(collabManager.newImportCount) new")
                                .font(Typography.caption2)
                                .foregroundColor(.white)
                                .padding(.horizontal, Spacing.xxSmall)
                                .padding(.vertical, 2)
                                .background(Color.blue)
                                .cornerRadius(CornerRadius.round)
                        }
                    }
                }

                if !collabManager.statusMessage.isEmpty {
                    Section {
                        Text(collabManager.statusMessage)
                            .font(Typography.caption1)
                            .foregroundColor(.readableGreen)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        #if os(iOS)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                collabManager.setSharedFolder(url)
            }
        }
        #endif
    }

    private func chooseSharedFolder() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Choose a shared folder (iCloud Drive, Dropbox, etc.) for collaboration"
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        collabManager.setSharedFolder(url)
        #else
        showFolderPicker = true
        #endif
    }

    private func importCollabFile(_ file: CollaborationManager.ReviewStateFile) {
        do {
            let result = try collabManager.importFile(file)
            collabManager.statusMessage = result.total > 0
                ? "Imported from \(file.examiner): \(result.summary)"
                : "Already up to date with \(file.examiner)'s review state."
        } catch {
            collabManager.statusMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let kb = Double(bytes) / 1024
        let mb = kb / 1024
        let gb = mb / 1024
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.1f KB", kb)
    }

    // MARK: - Actions
    private func clearTempFiles() {
        let tempDir = FileManager.default.temporaryDirectory
        try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("mailin") }
            .forEach { try? FileManager.default.removeItem(at: $0) }
    }
    
    private func resetSettings() {
        defaultSenderEmail = ""
        autoDetectSender = true
        showInlineImages = true
        enableAIFeatures = true
        emailListDensity = "comfortable"
        showEmailPreviews = true
        autoAdvanceAfterTag = true
        hasConsentedToCloudAI = false
        KeychainHelper.delete(key: "apiKey")
        #if MAILIN_CLOUD_AI && !NO_NETWORK_BUILD
        cloudAI.clearAPIKey(for: .openAI)
        cloudAI.clearAPIKey(for: .anthropic)
        cloudAI.isEnabled = false
        #endif
        customModelName = ""
    }
}

#Preview {
    SettingsView()
        .environmentObject(StoreManager())
}

#if canImport(FoundationModels)
/// Whether this device's Apple Intelligence can answer right now, in plain
/// words, with the way to fix it when it cannot.
@available(macOS 26, iOS 26, *)
private struct AppleIntelligenceStatusRow: View {
    @State private var status = FoundationModelEngine.availability

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: icon)
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Typography.callout)
                Text(detail)
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // One readable element for VoiceOver (and the UI test): combining
            // the whole row left its label empty on macOS.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(title). \(detail)"))   // both parts already localized
            .accessibilityIdentifier("settings.ai.appleIntelligenceStatus")
            Spacer()
            if status == .notEnabled {
                Button("Open System Settings") {
                    #if os(macOS)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
                        PlatformURLOpener.open(url)
                    }
                    #else
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        PlatformURLOpener.open(url)
                    }
                    #endif
                }
                .controlSize(.small)
            }
        }
        .task {
            // Re-read while the window is open: turning Apple Intelligence on
            // in System Settings, or the model finishing its download, shows
            // up here without reopening Settings.
            while !Task.isCancelled {
                status = FoundationModelEngine.availability
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var title: String {
        switch status {
        case .available: return String(localized: "Apple Intelligence is ready")
        case .notEnabled: return String(localized: "Apple Intelligence is turned off")
        case .notReady: return String(localized: "Apple Intelligence is downloading")
        case .notEligible: return String(localized: "Apple Intelligence isn't available on this device")
        case .unknown: return String(localized: "Apple Intelligence status unknown")
        }
    }

    private var detail: String {
        switch status {
        case .available: return String(localized: "Answers that need writing or summarizing use the on-device model.")
        case .notEnabled: return String(localized: "Turn it on in System Settings ▸ Apple Intelligence & Siri. Until then, answers use on-device analysis only.")
        case .notReady: return String(localized: "The on-device model is still being set up. Answers use on-device analysis until it is ready.")
        case .notEligible: return String(localized: "Answers use on-device analysis only — counts, search and lists still work.")
        case .unknown: return String(localized: "Answers use on-device analysis until the model reports it is ready.")
        }
    }

    private var icon: String {
        switch status {
        case .available: return "checkmark.circle.fill"
        case .notReady: return "arrow.down.circle"
        default: return "exclamationmark.circle"
        }
    }

    private var color: Color {
        switch status {
        case .available: return .green
        case .notReady: return .blue
        default: return .orange
        }
    }
}
#endif
