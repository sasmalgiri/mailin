@testable import ArchiveCore
//
//  mailinApp.swift
//  mailin
//
//  Created by administrator on 12/07/2025.
//
//  A professional email archive analyzer for Apple platforms.
//  Parses .mbox and .eml files with advanced filtering and AI insights.
//

import SwiftUI
import Observation
import os
import CoreSpotlight
import TipKit
#if os(macOS)
import AppKit
#endif

#if os(macOS)
class MailinAppDelegate: NSObject, NSApplicationDelegate {
    @objc func printDocument(_ sender: Any?) {
        NotificationCenter.default.post(name: .printCurrentEmail, object: nil)
    }
}
#endif

/// One-of-N enum for the launch-time gating sheets. Used with
/// `.sheet(item:)` so SwiftUI presents exactly one at a time, in priority
/// order (terms first, then persona onboarding).
private enum LaunchSheet: String, Identifiable {
    case terms, persona
    var id: String { rawValue }
}

@main
struct mailinApp: App {
    // MARK: - App State
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MailinAppDelegate.self) var appDelegate
    #endif
    @State private var appState = AppStateManager()
    /// v3.0 §3.3: the one authority for which pages are active. Everything
    /// optional is gated on this, so a Page-1-only user runs nothing else.
    /// Created in `init`, after the launch's engine trips are written to the
    /// switch file (review C23), so it loads the decided positions.
    @State private var modules: ModuleRegistry
    @StateObject private var storeManager = StoreManager()
    @ObservedObject private var forensicManager = ForensicManager.shared
    @ObservedObject private var personaManager = PersonaManager.shared
    @ObservedObject private var compliance = LegalComplianceManager.shared
    @ObservedObject private var biometricLock = BiometricLockManager.shared
    @AppStorage("enableAIFeatures") private var enableAIFeatures = true

    /// §3.3 R1 for menu items: true when the page that owns `dest` is off, so
    /// the item is disabled rather than opening a tool of an inactive page.
    private func pageOff(_ dest: HubDestination) -> Bool {
        dest.owner != .archive && !modules.isEnabled(dest.owner)
    }
    @AppStorage("hasSeenLaunchAnimation") private var hasSeenLaunchAnimation = false
    #if os(macOS)
    @AppStorage("menuBarSearchEnabled") private var menuBarSearchEnabled = true
    #endif
    @State private var showLaunchAnimation = false
    /// 3.1: a .mailinpack / .mailinresponse / .mailinscript opened from Finder or Files.
    @State private var incomingDocument: IncomingMailinDocument?
    /// E2: why a mailin://email link could not open its email.
    @State private var emailLinkMessage: String?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // C-1: the engine lives in the ArchiveCore package; hand it the app's
        // store, storage authority and memory-pressure reader before any
        // property wrapper above touches a repository.
        ArchiveCoreBridge.install()
        // §3-M2 / §3-S6: mark this launch's start before anything can run, so
        // crash breadcrumbs and the Safe Mode counter see the right boundary.
        _ = EngineGuard.launchDate
        SafeMode.recordLaunchStart()
        // Review C23 (rule 15): an engine the previous process stopped inside is
        // switched off in the switch file BEFORE anything reads it — the
        // registry below and the store-level arming after it.
        EngineTripCenter.decideAtLaunch()
        _modules = State(initialValue: ModuleRegistry())
        CapabilityWiring.applyStoreLevelEarly()
        // Enterprise: the person's role guards permanent deletion and legal
        // holds in the archive itself (OrgPolicy).
        OrgPolicy.installStoreGate()
        // 5.0 C-01: the managed cloud-AI hard off reaches the AI policy.
        AIScaffoldRuntime.installOrganizationPolicy()
        DiagnosticsCenter.start()
        // §3-S4: the continued-processing handler must be registered exactly
        // once, before launch finishes (a second registration terminates).
        ContinuedProcessing.register()
        // The background-analysis task handler, likewise before launch
        // finishes (it is scheduled later, only when the analysis is wanted).
        BackgroundAnalysisManager.shared.registerLaunchHandler()
    }

    // MARK: - Scene Configuration
    var body: some Scene {
        // Main window with proper sizing and controls. The id lets File ▸
        // New Window reopen it after the user closes it (the standard New
        // command is replaced by New Import below).
        WindowGroup(id: "main") {
            ZStack {
                // A1/A2: the four-page frame. For a Page-1-only install this
                // renders ContentView with no added chrome; a switcher appears
                // only once a second page is enabled.
                // 5.0 test isolation: the unit-test host does not open the
                // owner's archive in its window (`LaunchJobs.runsAtLaunch`);
                // every launch modifier below still runs.
                Group {
                    if LaunchJobs.runsAtLaunch(environment: ProcessInfo.processInfo.environment,
                                               arguments: ProcessInfo.processInfo.arguments) {
                        FourPageShell()
                    } else {
                        Color.clear
                    }
                }
                    .environment(appState)
                    .environment(modules)
                    .environmentObject(storeManager)
                    .adaptiveLayout()
                    #if os(macOS)
                    .frame(minWidth: 520, idealWidth: 1100, minHeight: 400, idealHeight: 750)
                    #endif
                    // Single sheet attachment for the launch gating flow.
                    // Stacking two separate .sheet modifiers on the same view
                    // causes SwiftUI to log "Currently, only presenting a
                    // single sheet is supported" faults when both bindings
                    // briefly evaluate true during launch — even if one is
                    // guarded against the other. Using .sheet(item:) with an
                    // enum produces exactly one presentation at a time.
                    .sheet(item: Binding<LaunchSheet?>(
                        get: {
                            if compliance.needsTermsAcceptance { return .terms }
                            // §3.3 R2: the persona picker belongs to Page 3.
                            // A new customer lands in Archive and is never asked
                            // to choose a persona (directive §0), so this sheet
                            // only appears once Professional Workflows is on.
                            if modules.isEnabled(.professional),
                               !personaManager.hasCompletedPersonaSelection { return .persona }
                            return nil
                        },
                        set: { newValue in
                            // Dismissing the persona sheet completes selection.
                            // Terms acceptance is dismissed only by accepting
                            // inside the sheet (interactiveDismissDisabled), so
                            // we never observe a nil set for .terms.
                            if newValue == nil && !personaManager.hasCompletedPersonaSelection {
                                personaManager.completePersonaSelection()
                            }
                        }
                    )) { sheet in
                        switch sheet {
                        case .terms:
                            TermsAcceptanceView()
                                .interactiveDismissDisabled()
                        case .persona:
                            PersonaOnboardingView()
                                .interactiveDismissDisabled()
                        }
                    }
                    .onAppear {
                        StoreManager.resetDailyCountersIfNeeded()
                        configureAppearance()
                        // §3.3 R1: install the page gate before any surface can
                        // try to open a foreign page's feature.
                        appState.isModuleEnabled = { [modules] module in
                            modules.isEnabled(module)
                        }
                        // The second gate: the per-capability matrix switch.
                        appState.isCapabilityOn = { [modules] capability in
                            modules.isOn(capability)
                        }
                        // The third gate (review D1): the purchase.
                        appState.isPurchased = AppStateManager.purchaseGate(storeManager)
                        // §3.3: map 2.x state forward exactly once, before any
                        // gate is read. An existing install keeps what it was
                        // already using; a fresh install gets Page 1 only.
                        modules.mapLegacyStateIfNeeded(
                            isExistingInstall: personaManager.hasCompletedPersonaSelection
                                || UserDefaults.standard.bool(forKey: "hasSeenLaunchAnimation"),
                            legacyAIEnabled: enableAIFeatures,
                            legacyPersonaCompleted: personaManager.hasCompletedPersonaSelection
                        )
                        // AFTER the legacy mapping, so the initial arming sees
                        // final page state: push every capability into the
                        // machinery that reads a plain flag rather than the
                        // registry (the synchronous attachment and export
                        // readers). The registry re-pushes on every later
                        // change, so this is only the initial arming.
                        CapabilityWiring.applyAll(modules)
                        CapabilityWiring.markLaunchArmingDone()
                        // Notification permission is opt-in via Settings → General
                        // → Notifications, not auto-prompted at launch.
                        // §3.3 R2: background analysis belongs to AI Insights,
                        // and within it to the capabilities that consume it —
                        // if the user has switched all of them off there is
                        // nothing for the background pass to produce.
                        // §3-S6: a Safe Mode launch runs no background work.
                        // 5.0: not in the unit-test host either (`LaunchJobs.runsAtLaunch`).
                        if SafeMode.shared.allowsBackgroundWork,
                           LaunchJobs.runsAtLaunch(environment: ProcessInfo.processInfo.environment,
                                                   arguments: ProcessInfo.processInfo.arguments),
                           modules.isEnabled(.aiInsights),
                           [Capability.anomalyDetection, .smartAutoTagger,
                            .topicClusters, .threadSummarizer, .smartAlerts,
                            .keywordMonitor, .aiDigest].contains(where: { modules.isOn($0) }) {
                            BackgroundAnalysisManager.shared.scheduleBackgroundAnalysis()
                        }
                        try? Tips.configure([
                            .displayFrequency(.weekly)
                        ])
                        if !hasSeenLaunchAnimation {
                            showLaunchAnimation = true
                        }
                    }
                    .task {
                        // Privacy / robustness wiring.
                        MemoryPressureHandler.shared.start()
                        // Under memory pressure, ask FTS5 to close all but
                        // the two most-recently-used shard handles. The
                        // shards re-open lazily on next access — no data
                        // loss, just dropped SQLite page caches (typically
                        // tens of MB per shard).
                        MemoryPressureHandler.shared.register { level in
                            let keep = level == .warning ? 4 : 2
                            Task { await FTSSearchIndex.shared.evictIdleShards(keep: keep) }
                        }
                        // Drop FoundationModels caches under pressure.
                        // The answer cache and conversation memory are
                        // optional speedups — losing them costs us a
                        // re-prompt, not a feature. On critical pressure,
                        // also drop the profile cache and precomputation
                        // state.
                        //
                        // §3.3 R2: registering these hooks at all would pull
                        // the AI types in on a Page-1-only launch, so both AI
                        // hooks are registered only while AI Insights is on.
                        if modules.isEnabled(.aiInsights) {
                        MemoryPressureHandler.shared.register { level in
                            #if canImport(FoundationModels)
                            if #available(macOS 26, iOS 26, *) {
                                FoundationModelEngine.invalidateAnswerCache()
                                if level != .warning {
                                    FoundationModelEngine.invalidateProfileCache()
                                    FoundationModelEngine.invalidatePrecomputation()
                                    FoundationModelEngine.clearConversationMemory()
                                }
                            }
                            #endif
                        }
                        // Drop NLP / AIAssistantView caches under pressure.
                        // These hold tokenised text and pre-computed
                        // analysis that can be rebuilt on demand.
                        MemoryPressureHandler.shared.register { level in
                            Task { @MainActor in
                                AIAssistantView.invalidateNLPCache()
                                if level != .warning {
                                    AIAssistantView.invalidateNLPPrecomputation()
                                }
                            }
                        }
                        }   // end AI Insights pressure hooks
                        // (Part F: the legacy in-RAM EmailSearchIndex is no
                        // longer built in production, so its dedicated
                        // memory-pressure drop hook was removed with it.)
                        await AppSelfAttestation.shared.compute()

                        // §10.1: migrate any legacy JSON archive from public
                        // mailin v1 DIRECTLY into the canonical SQLite store
                        // (full fidelity, preserveAll, exact-ID-coverage gate).
                        // Idempotent — only runs once per archive version,
                        // immediately returns on subsequent launches.
                        await MigrationService.shared.migrateIfNeeded()

                        // Stage 5A: establish SQLite as the production storage
                        // authority BEFORE any archive read/write. On an
                        // existing SwiftData install this migrates it (non-
                        // destructively) into SQLite and only marks `.active`
                        // after the count + reopen integrity gate passes. Import
                        // and the read cutover gate on `isActive`. Idempotent —
                        // a fast no-op once active.
                        let storageState = await StorageActivationCoordinator.shared.activate()
                        // UI-test harness: "--uitest" launches into a clean,
                        // deterministic state — onboarding suppressed, demo
                        // archive imported — so XCUITests can click through
                        // every surface against real data.
                        // Debug builds only (D2): a Release binary ignores it.
                        if storageState == .active, UITestLaunch.isHonoured() {
                            UITestSupport.prepareForUITests(modules: modules)
                        }
                        // C-2: every launch-time job — fidelity repair,
                        // attachment-text index, store↔FTS reconcile, weekly
                        // digest, workflow seed, audit-chain launch entry —
                        // runs through ONE inventory, gated by its owning page
                        // and registered in `modules.jobs` while it runs
                        // (§3.3 R2/R6). See `LaunchJobs.inventory`.
                        // 5.0: not in the unit-test host (see `runsAtLaunch`).
                        if LaunchJobs.runsAtLaunch(environment: ProcessInfo.processInfo.environment,
                                                   arguments: ProcessInfo.processInfo.arguments) {
                            LaunchJobs.run(modules: modules,
                                           storageActive: storageState == .active,
                                           storageStateLabel: storageState.rawValue)
                        }

                        // Self-test exercises the v2 storage + search +
                        // import pipeline against the bundled sample once
                        // per install. Logs via os.log "SelfTest".
                        // Debug-only: skipped in App Store / TestFlight builds.
                        #if DEBUG
                        let selfTestResult = await MaxmailinSelfTest.shared.runIfNeeded()
                        #else
                        let selfTestResult: MaxmailinSelfTest.Result = .skipped
                        #endif

                        // Tamper-evident HMAC chain: a launch event so the chain
                        // shows continuous operation *while Professional is on*.
                        //
                        // §3.3 R6: no append and no verification on a launch
                        // where Professional is off — which also takes a
                        // whole-chain walk off every cold launch, a cost that
                        // grew with archive age. Verification now runs on demand
                        // and when Page 3 opens.
                        if modules.isEnabled(.professional) {
                            switch selfTestResult {
                            case .passed:
                                _ = try? HMACChainAuditLog.shared.append(
                                    action: "v2.selfTest.passed",
                                    detail: String(localized: "Maxmailin v2 self-test passed")
                                )
                            case .failed(let msg):
                                _ = try? HMACChainAuditLog.shared.append(
                                    action: "v2.selfTest.failed",
                                    detail: msg
                                )
                            case .skipped:
                                _ = try? HMACChainAuditLog.shared.append(
                                    action: "v2.launch",
                                    detail: String(localized: "maxmailin launched")
                                )
                            }
                        }
                    }
                    .onChange(of: scenePhase) { _, newPhase in
                        biometricLock.handleScenePhaseChange(newPhase)
                        #if !ENTERPRISE_EDITION
                        if newPhase == .active {
                            Task { await storeManager.checkEntitlements() }
                        }
                        #endif
                        #if os(iOS)
                        if newPhase == .background {
                            EmailPersistence.flushPendingSaves()
                        }
                        #endif
                    }
                    .onOpenURL { url in
                        handleIncomingURL(url)
                    }
                    .onContinueUserActivity(CSSearchableItemActionType) { activity in
                        if let emailID = SpotlightIndexer.shared.handleSpotlightActivity(activity) {
                            NotificationCenter.default.post(name: .spotlightEmailSelected, object: emailID)
                        }
                    }

                // 3.1: opened .mailinpack / .mailinresponse / .mailinscript. Its own
                // host view, so it never stacks a second sheet on the shell
                // (the shell's launch flow presents exactly one sheet).
                Color.clear
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .sheet(item: $incomingDocument) { doc in
                        IncomingDocumentView(document: doc)
                            .environment(modules)
                            #if os(macOS)
                            .frame(minWidth: 680, minHeight: 520)
                            #endif
                    }
                    .alert("Email Link", isPresented: Binding(get: { emailLinkMessage != nil },
                                                             set: { if !$0 { emailLinkMessage = nil } })) {
                        Button("OK") { emailLinkMessage = nil }
                    } message: {
                        Text(emailLinkMessage ?? "")
                    }

                if showLaunchAnimation {
                    LaunchAnimationView {
                        showLaunchAnimation = false
                        hasSeenLaunchAnimation = true
                    }
                    .zIndex(999)
                }

                // Biometric lock gate. Topmost overlay so the archive is never
                // visible until the user authenticates (Touch ID / Face ID /
                // passcode). Driven by the "biometricLockEnabled" setting; the
                // manager starts locked at launch when the setting is on.
                if biometricLock.isLocked {
                    BiometricLockView(manager: biometricLock)
                        .zIndex(1000)
                        .transition(.opacity)
                }
            }
            // The window's content is announced by name (audit, 2026-10-13).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: "mailin"))
        }
        #if os(macOS)
        .windowResizability(.contentMinSize)
        #endif
        .commands {
            appCommands
        }

        #if os(macOS)
        // Settings window (Apple standard)
        Settings {
            SettingsView()
                .environment(appState)
                // Same registry instance as the main window: Settings ▸ Modules
                // must switch the live state, not a copy.
                .environment(modules)
                .environmentObject(storeManager)
        }

        // Import receipt window (A5): what the last import actually did, read
        // from the durable receipt on disk rather than from in-memory state.
        Window("Import Receipt", id: "import-receipt") {
            LatestImportReceiptView()
                .frame(minWidth: 520, idealWidth: 700, minHeight: 420, idealHeight: 760)
        }

        // About window
        Window("About mailin", id: "about") {
            AboutView()
                .environmentObject(storeManager)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 400, height: 500)

        // Menu-bar quick search: search the whole archive without switching
        // apps (minimum-touch). Removable via Settings ▸ Display.
        MenuBarExtra("Search mailin", systemImage: "envelope.badge.person.crop",
                     isInserted: $menuBarSearchEnabled) {
            MenuBarSearchView()
        }
        .menuBarExtraStyle(.window)
        #endif
    }
    
    // MARK: - Menu Commands (Apple Standard)
    @CommandsBuilder
    private var appCommands: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About mailin") {
                #if os(macOS)
                openWindow(id: "about")
                #endif
            }
        }
        
        CommandGroup(replacing: .newItem) {
            #if os(macOS)
            Button("New Window") {
                openWindow(id: "main")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            #endif

            Button("New Import") {
                appState.triggerNewImport = true
            }
            .keyboardShortcut("n", modifiers: .command)

            // WORD-04 (owner 2026-11-21): compose from any page, not only the
            // Mail toolbar. Not offered where the build has no Mail page.
            if modules.shippedModules.contains(.liveMail) {
                Button("New Message") {
                    appState.triggerCompose = true
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
            }

            Button("Open Email Archive...") {
                appState.triggerFileImport = true
            }
            .menuShortcut(MenuShortcutPolicy.openArchive)   // IPAD-10: iPadOS owns ⌘O

            // H3: the guided route from a mail client's own export.
            Button("Import from Apple Mail or Thunderbird...") {
                appState.showHandoffImport = true
            }

            Divider()

            // A5: the receipt is the answer to "did that import actually get
            // everything?", so it needs a way in that does not depend on
            // catching a banner right after the import finishes.
            Button("Last Import Receipt...") {
                #if os(macOS)
                openWindow(id: "import-receipt")
                #else
                ImportReceiptPresenter.shared.show()   // IPAD-06: a sheet on iPad
                #endif
            }

            Divider()

            Button("Export Filtered Emails (Pro)...") {
                if storeManager.requirePremium() {
                    appState.triggerExport = true
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!appState.hasFilteredEmails)

            Divider()

            Button("Export Contacts (vCard)...") {
                appState.triggerExportVCard = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Export Calendar Events (ICS)...") {
                appState.triggerExportICS = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Export Headers Only (CSV)...") {
                appState.triggerExportHeadersCSV = true
            }
            .disabled(!appState.hasParsedEmails)

            // H4: verified mbox handoff with the client's import steps.
            Button("Export to Apple Mail or Thunderbird...") {
                appState.showHandoffExport = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Save All Filtered for Printing...") {
                appState.triggerBatchPrint = true
            }
            .disabled(!appState.hasFilteredEmails)
        }
        
        CommandGroup(replacing: .textEditing) {
            Button("Find...") {
                appState.triggerSearch = true
            }
            .menuShortcut(MenuShortcutPolicy.find)   // IPAD-10: iPadOS owns ⌘F
            .disabled(!appState.hasParsedEmails)

            // WORD-01 (owner 2026-11-21): Advanced Search was reachable only
            // from the Simple list's toolbar; now from every list.
            Button("Advanced Search…") {
                appState.triggerAdvancedSearch = true
            }
            .keyboardShortcut("f", modifiers: [.command, .option, .shift])
            .disabled(!appState.hasParsedEmails)

            Button("Select All") {
                appState.triggerSelectAll = true
            }
            .menuShortcut(MenuShortcutPolicy.selectAll)   // IPAD-10: iPadOS owns ⌘A
            .disabled(!appState.hasParsedEmails)

            #if os(macOS)
            // 5.0 A-02: the system text submenus this replacement removed.
            Divider()
            TextServicesCommands.menus
            #endif
        }

        CommandGroup(replacing: .printItem) {
            Button("Print Email...") {
                appState.triggerPrint = true
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(!appState.hasParsedEmails)
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle Sidebar") {
                appState.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            Divider()

            Button("Command Palette...") {
                appState.showCommandPalette = true
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])

            Button("Keyboard Shortcuts...") {
                appState.showKeyboardShortcuts = true
            }

            Divider()

            Button("Workspaces...") {
                appState.showWorkspaceManager = true
            }
        }

        // Mail menu (Compose / Connect / Fetch) removed in v2 — mailin is
        // strictly offline by design.

        // §3.3 R1: a menu item whose tool belongs to a page that is off is
        // disabled (owner, 2026-09-28 — Visual Analytics opened with AI
        // Insights off). Archive-owned items only need an open archive.
        CommandMenu("Analysis") {
            Button("Reply Statistics...") {
                appState.showReplyStats = true
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!appState.hasParsedEmails)

            Button("Ask AI...") {
                appState.showAIAssistant = true
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!appState.hasParsedEmails || !enableAIFeatures || pageOff(.aiAssistant))

            Button("Visual Analytics...") {
                appState.showAnalytics = true
            }
            .menuShortcut(MenuShortcutPolicy.visualAnalytics)   // IPAD-10: iPadOS owns ⇧⌘G
            .disabled(!appState.hasParsedEmails || pageOff(.emailAnalytics))

            Divider()

            Button("Detect Metadata") {
                appState.detectMetadata()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!appState.hasParsedEmails)

            Divider()

            Button("Topic Clusters") {
                withAnimation { appState.dockedBottomPanel = appState.dockedBottomPanel == .topics ? nil : .topics }
            }
            .disabled(!appState.hasParsedEmails || pageOff(.topicClusters))

            Button("Email Subjects") {
                withAnimation { appState.dockedBottomPanel = appState.dockedBottomPanel == .subjects ? nil : .subjects }
            }
            .disabled(!appState.hasParsedEmails)

            Button("Find Duplicates...") {
                appState.showDuplicateManager = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Predictive Coding (TAR)...") {
                appState.showPredictiveCoding = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.predictiveCoding))

            Button("Attachment Browser...") {
                appState.showAttachmentGrid = true
            }
            .disabled(!appState.hasParsedEmails)

            Divider()

            Button("Email Timeline...") {
                appState.showTimeline = true
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!appState.hasParsedEmails)

            Button("Relationship Graph...") {
                appState.showRelationshipGraph = true
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])
            .disabled(!appState.hasParsedEmails)

            Divider()

            Button("Archive Comparison...") {
                appState.showArchiveComparison = true
            }
            .disabled(!appState.hasParsedEmails)

            Divider()

            Button("Automation Rules...") {
                appState.showAutomationRules = true
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(!appState.hasParsedEmails)

            Button("Batch Operations...") {
                appState.showBatchOperations = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("All Attachments...") {
                appState.showAllAttachmentsGallery = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("IOC Extractor...") {
                appState.showIOCExtractor = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.iocExtractor))

            Button("Guided Search...") {
                appState.showGuidedSearch = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Thread Summary...") {
                appState.showThreadSummarizer = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.threadSummarizer))

            Button("Smart Alerts...") {
                appState.showSmartAlerts = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.smartAlerts))

            Divider()

            Button("Near-Duplicate Detection...") {
                appState.showNearDuplicates = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Anomaly Detection...") {
                appState.showAnomalyDetection = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.anomalyDetection))

            Button("Smart Auto-Tagger...") {
                appState.showSmartAutoTagger = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.smartAutoTagger))

            Button("Email Digest...") {
                appState.showAIDigest = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.aiDigest))

            Divider()

            Button("Executive Dashboard...") {
                appState.showExecutiveDashboard = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Communication Patterns...") {
                appState.showCommunicationPatterns = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Keyword Monitor...") {
                appState.showKeywordMonitor = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.keywordMonitor))

            Button("Report Builder...") {
                appState.showReportBuilder = true
            }
            .disabled(!appState.hasParsedEmails || pageOff(.reportBuilder))
        }

        CommandMenu("Export") {
            Button("Export as MSG...") {
                appState.triggerExportMSG = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Export as PST...") {
                appState.triggerExportPST = true
            }
            .disabled(!appState.hasParsedEmails)

            Button("Export Relativity Load File...") {
                appState.triggerExportRelativity = true
            }
            .disabled(!appState.hasParsedEmails)
        }

        CommandMenu("Forensic") {
            Toggle("Forensic Mode", isOn: $forensicManager.isEnabled)
                .keyboardShortcut("f", modifiers: [.command, .shift])

            Divider()

            Button("Export Audit Log...") {
                appState.triggerAuditLogExport = true
            }
            .disabled(!forensicManager.isEnabled || forensicManager.auditLog.isEmpty)

            Button("Export Forensic CSV...") {
                appState.triggerForensicCSVExport = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Export Hash Manifest...") {
                appState.triggerExportHashManifest = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Verify All Email Integrity") {
                appState.triggerVerifyIntegrity = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Divider()

            Button("Custodian Manager...") {
                appState.showCustodianPanel = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Review Batches...") {
                appState.showReviewBatches = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Generate Investigation Report...") {
                appState.showInvestigationReport = true
            }
            .disabled(!appState.hasParsedEmails)

            Divider()

            Button("E-Discovery Workflow...") {
                appState.showEDiscovery = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Bates Numbering...") {
                appState.showBatesNumbering = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("PII Redaction...") {
                appState.showRedaction = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("GDPR Compliance Report...") {
                appState.showGDPRReport = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Button("Chain of Custody...") {
                appState.showChainOfCustody = true
            }
            .disabled(!forensicManager.isEnabled || !appState.hasParsedEmails)

            Divider()

            Section("Evidence Tags") {
                Button("Tag: Relevant") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.relevant)
                }
                .keyboardShortcut("1", modifiers: [.command])
                .disabled(!appState.hasParsedEmails)

                Button("Tag: Privileged") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.privileged)
                }
                .keyboardShortcut("2", modifiers: [.command])
                .disabled(!appState.hasParsedEmails)

                Button("Tag: Irrelevant") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.irrelevant)
                }
                .keyboardShortcut("3", modifiers: [.command])
                .disabled(!appState.hasParsedEmails)

                Button("Tag: Flagged") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.flagged)
                }
                .keyboardShortcut("4", modifiers: [.command])
                .disabled(!appState.hasParsedEmails)

                Button("Tag: Suspicious") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.suspicious)
                }
                .keyboardShortcut("5", modifiers: [.command, .shift])
                .disabled(!appState.hasParsedEmails)

                Button("Clear Tag") {
                    NotificationCenter.default.post(name: .tagCurrentEmail, object: ForensicManager.EvidenceTag.none)
                }
                .keyboardShortcut("0", modifiers: [.command])
                .disabled(!appState.hasParsedEmails)
            }
        }

        CommandGroup(replacing: .help) {
            Button("What's New...") {
                appState.showWhatsNew = true
            }

            // No ⌘? here: macOS reserves it for the Help menu's search field.
            Button("Keyboard Shortcuts") {
                appState.showKeyboardShortcuts = true
            }

            Button("Search Help...") {
                appState.showGuidedSearch = true
            }

            Divider()

            if let supportURL = URL(string: "https://sasmalgiri.github.io/mailin/support") {
                Link("mailin Support", destination: supportURL)
            }
            if let privacyURL = URL(string: "https://sasmalgiri.github.io/mailin/privacy") {
                Link("Privacy Policy", destination: privacyURL)
            }
        }
    }
    
    private static var terminationObserverRegistered = false

    private func handleIncomingURL(_ url: URL) {
        // OAuth callback schemes were removed in v2 — mailin is strictly
        // offline. The incoming URLs we honour are file imports and, E2,
        // mailin://email/<id> links (offline: they only select an email).
        if let linked = EmailLink.emailID(from: url) {
            Task { @MainActor in
                let exists = DEVONthinkHandOff.isEnabled
                    ? ((try? await SQLiteEmailStore.shared.summaries(ids: [linked]))?.isEmpty == false)
                    : false
                switch EmailLink.resolve(url, isEnabled: DEVONthinkHandOff.isEnabled, exists: { _ in exists }) {
                case .open(let emailID):
                    NotificationCenter.default.post(name: .spotlightEmailSelected, object: emailID)
                case .switchedOff:
                    emailLinkMessage = String(localized: "Email links are turned off. Turn on “Send to DEVONthink and email links” in Settings ▸ Modules to open them.")
                case .missing:
                    emailLinkMessage = String(localized: "The linked email is not in this archive.")
                case .notALink:
                    break
                }
            }
            return
        }
        let ext = url.pathExtension.lowercased()
        if IncomingMailinDocument.extensions.contains(ext) {
            incomingDocument = IncomingMailinDocument(url: url)
            return
        }
        if ParserFactory.allSupportedExtensions.contains(ext) {
            NotificationCenter.default.post(name: .importFileFromURL, object: url)
        }
    }

    // MARK: - Appearance Configuration
    private func configureAppearance() {
        #if os(macOS)
        if !Self.terminationObserverRegistered {
            Self.terminationObserverRegistered = true
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { _ in
                EmailPersistence.flushPendingSaves()
            }
        }
        #endif
    }
}
// MARK: - App State Manager
@Observable
@MainActor
class AppStateManager {

    // MARK: - Page ownership (v3.0 §3.3 R1)
    //
    // Every cross-page surface in the app opens through one of these flags, so
    // gating the FLAG - rather than ~90 individual buttons - is what actually
    // guarantees that Archive contains no AI or Professional features. A flag
    // whose owning page is off refuses to be set, wherever it is set from:
    // sidebar, toolbar, command palette, keyboard shortcut or menu.

    /// Features that belong to an optional page.
    enum OwnedFeature: String, CaseIterable, Sendable {
        // AI Insights
        case aiAssistant, aiDigest, anomalyDetection, smartAutoTagger
        case predictiveCoding, topicClusters, threadSummarizer, smartAlerts
        case keywordMonitor
        // Professional Workflows
        case custodianPanel, reviewBatches, auditTrail, eDiscovery
        case batesNumbering, redaction, gdprReport, chainOfCustody
        case investigationReport, reportBuilder

        var module: AppModule {
            switch self {
            case .aiAssistant, .aiDigest, .anomalyDetection, .smartAutoTagger,
                 .predictiveCoding, .topicClusters, .threadSummarizer,
                 .smartAlerts, .keywordMonitor:
                return .aiInsights
            case .custodianPanel, .reviewBatches, .auditTrail, .eDiscovery,
                 .batesNumbering, .redaction, .gdprReport, .chainOfCustody,
                 .investigationReport, .reportBuilder:
                return .professional
            }
        }

        /// Review D1: the purchase this surface needs. The Professional tools
        /// need Professional on every path (menu, ⌘K, persona toolbar,
        /// sidebar); the audit trail has a Free view and the AI page's own
        /// tools keep the page gate only.
        var requiredTier: PurchaseTier {
            switch self {
            case .custodianPanel, .reviewBatches, .eDiscovery, .batesNumbering, .redaction,
                 .gdprReport, .chainOfCustody, .investigationReport, .predictiveCoding:
                return .professional
            case .auditTrail, .reportBuilder,
                 .aiAssistant, .aiDigest, .anomalyDetection, .smartAutoTagger,
                 .topicClusters, .threadSummarizer, .smartAlerts, .keywordMonitor:
                return .free
            }
        }

        /// The name the purchase prompt shows.
        var purchaseName: String {
            switch self {
            case .custodianPanel: return String(localized: "Custodian Manager")
            case .reviewBatches: return String(localized: "Review Batches")
            case .eDiscovery: return String(localized: "eDiscovery Workflow")
            case .batesNumbering: return String(localized: "Bates Numbering")
            case .redaction: return String(localized: "PII Redaction")
            case .gdprReport: return String(localized: "GDPR Compliance Report")
            case .chainOfCustody: return String(localized: "Chain of Custody")
            case .investigationReport: return String(localized: "Investigation Report")
            case .predictiveCoding: return String(localized: "Predictive Coding")
            default: return String(localized: "Professional Workflows")
            }
        }

        /// The matrix switch that governs this surface. Matched by raw value,
        /// so the two enums cannot drift into disagreement without the
        /// `ownedFeaturesAllMapToACapability` test noticing.
        var capability: Capability? { Capability(rawValue: rawValue) }
    }

    /// Set once at launch by the app shell. Until then nothing is gated, which
    /// keeps previews and tests that never install a registry working.
    var isModuleEnabled: (@MainActor (AppModule) -> Bool)?

    /// Second gate, also installed by the shell: the per-capability switch
    /// from the on/off matrix. The page gate above answers "is this page on?";
    /// this one answers "has the user switched this particular feature off?".
    /// Both must pass, and the page gate is checked first so a capability can
    /// never outlive its page.
    var isCapabilityOn: (@MainActor (Capability) -> Bool)?

    /// Third gate (review D1): the purchase. Installed by the shell with
    /// `purchaseGate(_:)`; a feature whose tier is not owned is refused here
    /// and the existing purchase prompt is shown, whichever path asked.
    var isPurchased: (@MainActor (OwnedFeature) -> Bool)?

    /// The purchase gate the shell installs: true when the effective tier
    /// covers the feature, otherwise raises the shared paywall and refuses.
    static func purchaseGate(_ store: StoreManager) -> @MainActor (OwnedFeature) -> Bool {
        { [weak store] feature in
            guard feature.requiredTier > .free else { return true }
            guard let store else { return TierAccess.allows(feature.requiredTier) }
            return store.require(feature.requiredTier, feature: feature.purchaseName,
                                 reason: String(localized: "\(feature.purchaseName) is part of \(feature.requiredTier.displayName)."))
        }
    }

    private var openFeatures: Set<OwnedFeature> = []

    private func isOpen(_ feature: OwnedFeature) -> Bool {
        openFeatures.contains(feature)
    }

    private func setOpen(_ feature: OwnedFeature, _ newValue: Bool) {
        guard newValue else { openFeatures.remove(feature); return }
        if let gate = isModuleEnabled, !gate(feature.module) {
            // Refused and recorded. Deliberately NOT an assertion: a stale
            // restored sheet or an old keyboard shortcut can legitimately
            // arrive here, and crashing a Debug build for that would be worse
            // than declining it. The visible surfaces are filtered separately;
            // this is the backstop that makes the rule true regardless.
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "mailin", category: "PageIsolation")
                .fault("refused \(feature.rawValue, privacy: .public) — \(feature.module.rawValue, privacy: .public) is disabled")
            return
        }
        // Every `OwnedFeature` has a same-named `Capability`, so the matrix
        // switch governs this surface with no second table to keep in step.
        // A future `OwnedFeature` with no matching capability is ungated here
        // rather than silently blocked — the page gate above still applies.
        if let capability = feature.capability, let gate = isCapabilityOn, !gate(capability) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "mailin", category: "PageIsolation")
                .info("declined \(feature.rawValue, privacy: .public) — capability switched off")
            return
        }
        // Review D1: the purchase, last — after the page and the switch, so
        // a page that is off never shows a paywall for its tools.
        if let gate = isPurchased, !gate(feature) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "mailin", category: "PageIsolation")
                .info("declined \(feature.rawValue, privacy: .public) — needs \(feature.requiredTier.displayName, privacy: .public)")
            return
        }
        openFeatures.insert(feature)
    }

    var triggerFileImport = false
    var triggerExport = false
    var showReplyStats = false
    var showAIAssistant: Bool {
        get { isOpen(.aiAssistant) }
        set { setOpen(.aiAssistant, newValue) }
    }
    var showAnalytics = false
    var showReplyStatsSheet = false
    var hasFilteredEmails = false
    var hasParsedEmails = false
    var sidebarVisible = true
    var triggerAuditLogExport = false
    var triggerForensicCSVExport = false
    var triggerSearch = false
    /// WORD-01: Edit ▸ Advanced Search… / ⌘K — the list on screen opens its builder.
    var triggerAdvancedSearch = false
    /// WORD-04: File ▸ New Message / ⌘K — the shell opens Mail, Mail opens a draft.
    var triggerCompose = false
    var triggerSelectAll = false
    var triggerPrint = false
    var triggerNewImport = false
    var showDuplicateManager = false
    var showTopicClusters: Bool {
        get { isOpen(.topicClusters) }
        set { setOpen(.topicClusters, newValue) }
    }
    var showPredictiveCoding: Bool {
        get { isOpen(.predictiveCoding) }
        set { setOpen(.predictiveCoding, newValue) }
    }
    var showCustodianPanel: Bool {
        get { isOpen(.custodianPanel) }
        set { setOpen(.custodianPanel, newValue) }
    }
    var showReviewBatches: Bool {
        get { isOpen(.reviewBatches) }
        set { setOpen(.reviewBatches, newValue) }
    }
    var triggerExportVCard = false
    var triggerExportICS = false
    var triggerExportHashManifest = false
    var triggerExportHeadersCSV = false
    var triggerBatchPrint = false
    var triggerVerifyIntegrity = false
    var showAttachmentGrid = false
    var triggerExportMSG = false
    var triggerExportPST = false
    var triggerExportRelativity = false
    var showTimeline = false
    var showRelationshipGraph = false
    var showArchiveComparison = false
    var showInvestigationReport: Bool {
        get { isOpen(.investigationReport) }
        set { setOpen(.investigationReport, newValue) }
    }
    var showAuditTrail: Bool {
        get { isOpen(.auditTrail) }
        set { setOpen(.auditTrail, newValue) }
    }
    // v7: Intelligence & Automation
    var showAutomationRules = false
    var showBatchOperations = false
    var showThreadSummarizer: Bool {
        get { isOpen(.threadSummarizer) }
        set { setOpen(.threadSummarizer, newValue) }
    }
    var showSmartAlerts: Bool {
        get { isOpen(.smartAlerts) }
        set { setOpen(.smartAlerts, newValue) }
    }
    // v7: Forensics & Compliance
    var showEDiscovery: Bool {
        get { isOpen(.eDiscovery) }
        set { setOpen(.eDiscovery, newValue) }
    }
    var showBatesNumbering: Bool {
        get { isOpen(.batesNumbering) }
        set { setOpen(.batesNumbering, newValue) }
    }
    var showRedaction: Bool {
        get { isOpen(.redaction) }
        set { setOpen(.redaction, newValue) }
    }
    var showGDPRReport: Bool {
        get { isOpen(.gdprReport) }
        set { setOpen(.gdprReport, newValue) }
    }
    var showChainOfCustody: Bool {
        get { isOpen(.chainOfCustody) }
        set { setOpen(.chainOfCustody, newValue) }
    }
    // v8: Intelligence & Polish
    var showNearDuplicates = false
    var showAnomalyDetection: Bool {
        get { isOpen(.anomalyDetection) }
        set { setOpen(.anomalyDetection, newValue) }
    }
    var showSmartAutoTagger: Bool {
        get { isOpen(.smartAutoTagger) }
        set { setOpen(.smartAutoTagger, newValue) }
    }
    var showAIDigest: Bool {
        get { isOpen(.aiDigest) }
        set { setOpen(.aiDigest, newValue) }
    }
    // v9: Dashboard & Reporting
    var showExecutiveDashboard = false
    var showReportBuilder: Bool {
        get { isOpen(.reportBuilder) }
        set { setOpen(.reportBuilder, newValue) }
    }
    var showKeywordMonitor: Bool {
        get { isOpen(.keywordMonitor) }
        set { setOpen(.keywordMonitor, newValue) }
    }
    var showCommunicationPatterns = false
    // v9: Security & Workspaces
    var showWorkspaceManager = false
    var showCommandPalette = false
    var showKeyboardShortcuts = false
    var showWhatsNew = false
    // v10: User-requested features
    var showAllAttachmentsGallery = false
    var showIOCExtractor = false
    var showGuidedSearch = false
    /// H3/H4: guided handoff to and from Apple Mail / Thunderbird.
    var showHandoffImport = false
    var showHandoffExport = false
    var showExportProgress = false
    var exportProgressValue: Double = 0
    var exportProgressMessage: String = ""
    /// Owner, 2026-09-30: the Subjects panel is always on; the panel is never
    /// nil while an archive is open (Topics takes its place only while the
    /// AI Insights page is on).
    var dockedBottomPanel: DockedPanel? = .subjects
    // (Send/Receive & Cloud-Connect flags removed in v2 — mailin is
    // strictly offline.)

    enum DockedPanel: String {
        case topics, subjects
    }

    func toggleSidebar() {
        sidebarVisible.toggle()
    }

    func detectMetadata() {
        NotificationCenter.default.post(name: .detectMetadata, object: nil)
    }
}

// MARK: - Persona Onboarding

struct PersonaOnboardingView: View {
    @ObservedObject private var personaManager = PersonaManager.shared
    @State private var selected: PersonaManager.Persona = .general
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: Spacing.small) {
                Image(systemName: "envelope.open.badge.clock")
                    .font(.largeTitle)
                    .foregroundStyle(.linearGradient(
                        colors: [selected.accentColor, selected.accentColor.opacity(0.6)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))

                Text("Welcome to mailin")
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.bold)

                Text("How will you use mailin? This sets your default layout, visible tools, and AI suggestions. You can change it anytime in Settings.")
                    .font(Typography.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, Spacing.large)
            .padding(.bottom, Spacing.medium)

            ScrollView {
                VStack(spacing: Spacing.xSmall) {
                    ForEach(PersonaManager.Persona.pickableCases, id: \.rawValue) { persona in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { selected = persona }
                        } label: {
                            HStack(spacing: Spacing.small) {
                                Image(systemName: persona.icon)
                                    .font(.title3)
                                    .foregroundColor(persona.accentColor)
                                    .frame(width: 32, height: 32)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(persona.displayName)
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.primary)
                                    Text(persona.tagline)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                    if selected == persona {
                                        Text(persona.impactDescription)
                                            .font(.caption2)
                                            .foregroundColor(persona.accentColor.opacity(0.8))
                                            .lineLimit(2)
                                            .transition(.opacity)
                                    }
                                }

                                Spacer()

                                if selected == persona {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(persona.accentColor)
                                        .font(.headline)
                                }
                            }
                            .padding(Spacing.small)
                            .background(
                                RoundedRectangle(cornerRadius: CornerRadius.medium)
                                    .fill(selected == persona
                                          ? persona.accentColor.opacity(0.08)
                                          : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: CornerRadius.medium)
                                    .stroke(selected == persona
                                            ? persona.accentColor.opacity(0.4)
                                            : Color.gray.opacity(0.15), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Spacing.medium)
            }

            Divider()
                .padding(.top, Spacing.small)

            HStack {
                Button("Skip") {
                    personaManager.completePersonaSelection()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Skip persona selection")

                Spacer()

                Text("You can change this anytime in Settings.")
                    .font(Typography.caption1)
                    .foregroundColor(.secondary)

                Spacer()

                Button("Get Started") {
                    personaManager.switchPersona(to: selected)
                    personaManager.completePersonaSelection()
                    dismiss()
                }
                .buttonStyle(CompactPrimaryButtonStyle())
                .tint(selected.accentColor)
            }
            .padding(Spacing.medium)
        }
        .adaptiveHeroBackground(colors: [selected.accentColor, .purple, .indigo, .teal])
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 460, minHeight: 380, idealHeight: 480)
        #endif
    }
}

// MARK: - Notification Names
extension Notification.Name {
    static let detectMetadata = Notification.Name("detectMetadata")
    static let dataClearedByUser = Notification.Name("dataClearedByUser")
    static let tagCurrentEmail = Notification.Name("tagCurrentEmail")
    static let printCurrentEmail = Notification.Name("printCurrentEmail")
    static let oauthCallback = Notification.Name("oauthCallback")
    static let importFileFromURL = Notification.Name("importFileFromURL")
    static let triggerFileImportFromShortcut = Notification.Name("triggerFileImportFromShortcut")
    static let spotlightEmailSelected = Notification.Name("spotlightEmailSelected")
    /// The plan's reach changed (Free ↔ paid): views that load once read their data again.
    static let accessScopeChanged = Notification.Name("mailin.accessScopeChanged")
    static let togglePinEmail = Notification.Name("togglePinEmail")
    static let addTagToEmail = Notification.Name("addTagToEmail")
    static let composeEmailSent = Notification.Name("composeEmailSent")
    static let deleteCurrentEmail = Notification.Name("deleteCurrentEmail")
    static let archiveCurrentEmail = Notification.Name("archiveCurrentEmail")
    static let toggleReadCurrentEmail = Notification.Name("toggleReadCurrentEmail")
}

