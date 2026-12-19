@testable import ArchiveCore
import SwiftUI
import UniformTypeIdentifiers
import TipKit
#if os(macOS)
import AppKit
#endif

struct ContentView: View {
    /// §3.3 R1: Archive shows only Archive. Any surface belonging to AI
    /// Insights or Professional Workflows is hidden unless that page is on —
    /// and `AppStateManager` refuses the flag even if a surface is missed.
    @Environment(ModuleRegistry.self) private var modules

    @Environment(AppStateManager.self) var appState
    @EnvironmentObject var storeManager: StoreManager
    @ObservedObject private var forensicManager = ForensicManager.shared
    @ObservedObject private var collabManager = CollaborationManager.shared
    @ObservedObject private var personaManager = PersonaManager.shared
    @Environment(\.windowSizeClass) private var sizeClass
    @AppStorage("defaultSenderEmail") private var defaultSenderEmail = ""
    @AppStorage("enableAIFeatures") private var enableAIFeatures = true
    @AppStorage("autoDetectSender") private var autoDetectSender = true
    @AppStorage("showAdvancedFeatures") private var showAdvancedFeatures = false
    @AppStorage("removeDuplicates") private var removeDuplicates = true
    // List mode, user-facing (Settings ▸ Display ▸ List Mode):
    //   true  = Simple   → clean ArchiveListView (default).
    //   false = Advanced → ParsedEmailListView with the full filter/sort/
    //           smart-tag/saved-search toolkit.
    // Part S: PURE presentation preference. Both modes page the same bounded
    // repository-backed architecture (ArchiveDataService); there is no
    // architectural fallback or rollback semantics behind this flag.
    @AppStorage(ListModePreference.key) private var preferSimpleList = ListModePreference.defaultSimple
    @StateObject private var viewModel = ContentViewModel()
    @StateObject private var modelVM: ParsedEmailListViewModel
    @State private var showSpinner = false
    @State private var parseFailed = false
    /// Gate 1 third follow-up: a sidebar place was just chosen (SidebarPlaceAnchor).
    @State private var sidebarPlaceJustChosen = false
    @State private var sidebarPlaceAnchorReset: Task<Void, Never>?
    @State private var parsingObserver: NSObjectProtocol?
    @State private var selectedEmailIDs = Set<UUID>()
    /// O1: true while a "Select All" is symbolic — bulk actions then consume
    /// `.query(currentArchiveQuery, exclusions:)` instead of a materialized set.
    @State private var selectAllMatching = false
    @State private var showNewImportConfirmation = false
    /// IPAD-08 (rule 4): what "Clear & Start Fresh" clears, counted before the confirmation shows.
    @State private var clearArchiveCounts = ClearArchiveConfirmation.Counts()
    @State private var selectedFolder: String?
    @State private var selectedClusterFilter: String?
    @State private var bottomPanelHeight: CGFloat = 250
    @State private var dragStartHeight: CGFloat = 250
    @State private var showRemovedDuplicates = false
    @State private var sidebarSelection: HubDestination?
    @State private var navigationHistory: [HubDestination] = []
    @State private var isNavigatingBack = false
    /// The window's Back / Forward history (the page strip's ‹ ›).
    @Environment(\.navigationHistory) private var pageHistory

    // Sidebar section expansion state. For the Personal persona we default
    // the advanced groups to collapsed; power personas keep them expanded.
    @State private var showGlossary: Bool = false
    @State private var showGettingStarted: Bool = false
    @State private var showImportErrorAlert: Bool = false
    @State private var importErrorMessage: String = ""

    @State private var browseExpanded: Bool = true
    @State private var analysisExpanded: Bool = !(PersonaManager.shared.selectedPersona == .personal)
    @State private var securityExpanded: Bool = !(PersonaManager.shared.selectedPersona == .personal)
    @State private var legalForensicExpanded: Bool = !(PersonaManager.shared.selectedPersona == .personal)
    @State private var exportReportsExpanded: Bool = !(PersonaManager.shared.selectedPersona == .personal)
    @State private var aiIntelligenceExpanded: Bool = !(PersonaManager.shared.selectedPersona == .personal)
    /// A3: files awaiting the guided-import sheet. Non-nil presents it; the
    /// import does not start until the sheet's Start button is pressed.
    @State private var pendingImportURLs: [URL]?
    /// A4: the session import queue window.
    @State private var showImportQueue = false
    #if os(iOS)
    @State private var showFileImporter = false
    @State private var showShareSheet = false
    @State private var shareItems: [Any] = []
    @State private var showIOSSettings = false
    @State private var showReviewImporter = false
    @State private var showFiltersSheet = false
    @State private var showWorkCenter = false
    @State private var iosToolDestination: HubDestination?
    @State private var iPadSelectedEmailID: UUID?
    @Environment(\.undoManager) private var undoManager
    /// iPad split view: which columns show (the system sidebar button changes it).
    @State private var iPadColumnVisibility: NavigationSplitViewVisibility = .all
    /// Rollback to the hand-built iPad panes (no UI; set by MDM/defaults only).
    @AppStorage("ipad.legacyPanes") private var useLegacyIPadPanes = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @ObservedObject private var predictiveEngine = PredictiveCodingEngine.shared
    @ObservedObject private var custodianManager = CustodianManager.shared
    @ObservedObject private var reviewBatchManager = ReviewBatchManager.shared

    init() {
        // Part S: one-time migration of the stored list-mode preference key.
        ListModePreference.migrateIfNeeded()
        let vm = ContentViewModel()
        _viewModel = StateObject(wrappedValue: vm)
        _modelVM = StateObject(wrappedValue: ParsedEmailListViewModel(viewModel: vm))
    }

    var body: some View {
        @Bindable var appState = appState
        bodyContent
            // Back / Forward: the Archive page's place is Home or the hub
            // destination on screen (the list is .emailInbox).
            .navigationSection(.archive, current: sidebarSelection?.rawValue ?? "home") { section in
                sidebarSelection = section.flatMap { $0 == "home" ? nil : HubDestination(rawValue: $0) }
            }
            // ONE sheet for the Feature Guide, at the root: attaching the
            // same isPresented binding to several nodes makes the sheets
            // suppress each other (observed on iOS).
            .sheet(isPresented: $showFeatureGuide) {
                FeatureGuideView(isPresented: $showFeatureGuide)
            }
            // §3-X1: tools opened outside the Archive page (Professional /
            // AI pages, tool windows) open on this same filter.
            .onChange(of: modelVM.currentArchiveQuery, initial: true) { _, query in
                CurrentArchiveFilter.shared.query = query
            }
            // Drag a file ANYWHERE in the window to import it (v2.1 backlog
            // #15). The pre-import hub has its own target; this one catches
            // drops on the list, detail and sidebar once an archive is open.
            .onDrop(of: [.fileURL, .emailMessage], isTargeted: nil) { providers in
                handleDroppedProviders(providers)
            }
            // Free input allowance refused an import: say exactly what and
            // why, with the way to lift it. Attached at the root so every
            // entry point (drop, picker, Shortcut, open-with) gets the same
            // alert.
            .alert("Import refused", isPresented: Binding(
                get: { importAllowanceDenial != nil },
                set: { if !$0 { importAllowanceDenial = nil } })) {
                Button("See Plans") {
                    storeManager.requestPurchase(.personal, feature: String(localized: "Import more than 100 MB"),
                                                 reason: importAllowanceDenial?.message)
                    importAllowanceDenial = nil
                }
                Button("OK", role: .cancel) { importAllowanceDenial = nil }
            } message: {
                Text(importAllowanceDenial?.message ?? "")
            }
            // A2: an open archive lands in the three-pane shell, not on a
            // picker. The hub stays one click away (Tools).
            .onChange(of: modelVM.showParsedList) { _, shown in
                if shown && sidebarSelection == nil { landOnInbox() }
            }
            .onAppear {
                if modelVM.showParsedList && sidebarSelection == nil { landOnInbox() }
            }
    }

    /// The automatic landing on the inbox replaces the Home entry in the
    /// Back / Forward history: the user did not go to Home, so Back must not
    /// stop there.
    private func landOnInbox() {
        pageHistory?.replaceCurrent(page: .archive, section: HubDestination.emailInbox.rawValue)
        sidebarSelection = .emailInbox
    }

    /// One handler for every drop target: a dragged message (from Mail) is
    /// saved as a temporary .eml and imported; a dragged file goes through the
    /// same funnel as File ▸ Import. ZIP / gzip are containers the funnel
    /// opens itself (ParserFactory → ZIPArchiveReader).
    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.emailMessage.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.emailMessage.identifier) { data, _ in
                    guard let data = data else { return }
                    Task { @MainActor in
                        let tempDir = FileManager.default.temporaryDirectory
                        let tempFile = tempDir.appendingPathComponent("dropped_\(UUID().uuidString).eml")
                        do {
                            try data.write(to: tempFile, options: .atomic)
                            resolveAndHandleSelectedFile(tempFile)
                        } catch {
                            viewModel.statusMessage = "Failed to save dropped email: \(error.localizedDescription)"
                            viewModel.statusColor = .red
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url = url else { return }
                    let ext = url.pathExtension.lowercased()
                    // Directories (Maildir, Apple Mail packages, .eml folders)
                    // have no extension worth checking; the classifier decides.
                    var isDirectory: ObjCBool = false
                    let directory = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
                    guard directory || ParserFactory.allSupportedExtensions.contains(ext) else { return }
                    Task { @MainActor in
                        resolveAndHandleSelectedFile(url)
                    }
                }
                return true
            }
        }
        return false
    }

    private var bodyContent: some View {
        @Bindable var appState = appState
        return ZStack {
            VStack(spacing: 0) {
                if forensicManager.isEnabled {
                    forensicModeBanner
                }
                mainLayout
            }

            if showSpinner || (viewModel.loadingProgress > 0 && viewModel.loadingProgress < 1) {
                overlaySpinner
            }

            VStack {
                if parseFailed {
                    InfoBanner(
                        text: "Could not parse this file. Supported formats: .mbox, .eml, .emlx, .msg, .pst, .ost, .nsf, .zip",
                        color: AppColors.error, systemImage: "exclamationmark.triangle.fill"
                    ).padding(.top, Spacing.large)
                }
                Spacer()
            }
        }
        .onDrop(of: [.fileURL, .emailMessage], isTargeted: nil) { providers in
            handleDroppedProviders(providers)
        }
        .onChange(of: modelVM.isParsed) { handleParseStateChange() }
        .onChange(of: storeManager.isPremium) { handlePremiumChange() }
        .onChange(of: modelVM.visibleEmails.count) { handleFilteredChange() }
        .onAppear { handleAppear() }
        // A3/A4 in one modifier: this body is already at the type-checker's
        // limit, and attaching the two sheets inline pushed it over ("unable
        // to type-check this expression in reasonable time").
        .modifier(ImportSurfacesModifier(
            pendingURLs: $pendingImportURLs,
            showQueue: $showImportQueue,
            dedupPolicy: removeDuplicates ? .messageID : .preserveAll,
            modules: modules,
            coordinator: viewModel.importCoordinator,
            onStart: { choices in startImport(choices) }))
        // H3/H4: mail-client handoff sheets, same type-checker reasoning.
        .modifier(HandoffSurfacesModifier(
            showImport: $appState.showHandoffImport,
            showExport: $appState.showHandoffExport,
            viewModel: viewModel,
            exportScope: { modelVM.showParsedList ? filteredScope : .query(.all, exclusions: []) },
            exportScopeLabel: { modelVM.showParsedList && !modelVM.searchText.isEmpty ? "The current filter" : "The whole archive" },
            onImport: { urls in handleMultipleFiles(urls) }))
        .onChange(of: viewModel.parseErrors) { _, errors in
            // Surface a friendly error sheet when parsing fails. Apple App
            // Review specifically tests corrupt/unsupported inputs.
            guard !errors.isEmpty, !viewModel.isParsed else { return }
            let combined = viewModel.statusMessage.isEmpty
                ? errors.prefix(3).joined(separator: "\n")
                : viewModel.statusMessage
            importErrorMessage = combined + "\n\nTry a different file, or check that the archive isn't corrupt."
            showImportErrorAlert = true
        }
        .onDisappear { handleDisappear() }
        .onReceive(NotificationCenter.default.publisher(for: .dataClearedByUser)) { _ in handleDataCleared() }
        .onReceive(NotificationCenter.default.publisher(for: .detectMetadata)) { _ in viewModel.autoDetectMetadata() }
        .onReceive(NotificationCenter.default.publisher(for: .triggerFileImportFromShortcut)) { _ in openPanelFallback() }
        .onReceive(NotificationCenter.default.publisher(for: .retryImportSources)) { notification in
            retryImportSources(notification.object as? [String] ?? [])
        }
        .onReceive(NotificationCenter.default.publisher(for: .importFileFromURL)) { notification in
            // "Open with mailin" from Finder/Files: mailinApp posts the file
            // URL here. Route it through the same handler as every other
            // entry point (previously this notification had no observer, so
            // opening a file with the app silently did nothing).
            if let url = notification.object as? URL {
                resolveAndHandleSelectedFile(url)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .spotlightEmailSelected)) { notification in
            if let emailID = notification.object as? UUID {
                selectedEmailIDs = [emailID]
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .togglePinEmail)) { notification in
            if let emailID = notification.object as? UUID {
                modelVM.togglePin(emailID)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .addTagToEmail)) { notification in
            if let (emailID, tag) = notification.object as? (UUID, String) {
                modelVM.addUserTag(tag, to: emailID)
            }
        }
        .modifier(EmailManagementModifier(modelVM: modelVM, selectedEmailIDs: $selectedEmailIDs))
        .modifier(MenuTriggerModifier(
            appState: appState,
            onFileImport: { openPanelFallback() },
            onExport: { exportFilteredEmailsAsEML() },
            onAuditLog: { exportAuditLog() },
            onForensicCSV: { exportBulkForensicCSV() },
            onSearch: { handleTriggerSearch() },
            onSelectAll: { handleTriggerSelectAll() },
            onPrint: { handleTriggerPrint() },
            onNewImport: { handleTriggerNewImport() }
        ))
        .sheet(isPresented: $appState.showAIAssistant) {
            AIAssistantView(
                archiveScope: currentAIScope,
                searchContext: modelVM.searchText,
                onSelectEmail: { emailID in
                    selectedEmailIDs = [emailID]
                },
                onFilterByIDs: { ids in
                    modelVM.aiPinnedIDs = Set(ids)
                    modelVM.applyFilters()
                }
            )
            .environmentObject(storeManager)
            #if os(macOS)
            .resizableSheet()
            #else
            .presentationDetents([.large])
            #endif
        }
        #if os(macOS)
        .onChange(of: appState.showReplyStatsSheet) { _, shown in
            guard shown else { return }
            appState.showReplyStatsSheet = false
            ToolWindowPresenter.shared.open(title: String(localized: "Reply Statistics")) { AnyView(Group {
            ReplyStatsView(senderEmail: viewModel.senderEmail)
                #if os(macOS)
                .toolWindowFrame()
                #else
                .presentationDetents([.large])
                #endif
                .resizableSheet()
        }) }
        }
        #else
        .sheet(isPresented: $appState.showReplyStatsSheet) {
            ReplyStatsView(senderEmail: viewModel.senderEmail)
                #if os(macOS)
                .toolWindowFrame()
                #else
                .presentationDetents([.large])
                #endif
                .resizableSheet()
        }
        #endif
        #if os(macOS)
        .onChange(of: appState.showAnalytics) { _, shown in
            guard shown else { return }
            appState.showAnalytics = false
            // §3.3 R1: Email Analytics is a Page 2 tool; a stale shortcut
            // (⇧⌘G) must not open it while AI Insights is off.
            guard modules.isEnabled(.aiInsights) else { return }
            ToolWindowPresenter.shared.open(title: String(localized: "Email Analytics")) { AnyView(Group {
            EmailAnalyticsView(query: modelVM.currentArchiveQuery)
                #if os(macOS)
                .resizableSheet()
                #else
                .presentationDetents([.large])
                #endif
        }) }
        }
        #else
        .sheet(isPresented: $appState.showAnalytics) {
            EmailAnalyticsView(query: modelVM.currentArchiveQuery)
                #if os(macOS)
                .resizableSheet()
                #else
                .presentationDetents([.large])
                #endif
        }
        #endif
        // The paywall sheet is attached once, at the four-page root
        // (`FourPageShell`), so a denied action on the AI Insights or
        // Professional page shows it too — not only on this page.
        .alert("Start New Import?", isPresented: $showNewImportConfirmation) {
            Button("Clear & Start Fresh", role: .destructive) {
                // Call the handler directly. On macOS, posting through
                // NotificationCenter from an alert button action proved
                // unreliable — onReceive sometimes drops the event during
                // alert dismissal. Direct invocation is synchronous and works
                // on all platforms. §11: the canonical clear (SQLite + FTS +
                // legacy stores + checkpoints + Spotlight + tombstone) runs
                // inside handleDataCleared via ArchiveLifecycleService.
                handleDataCleared()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ClearArchiveConfirmation.message(clearArchiveCounts))
        }
        // Friendly import-failure alert. The parsing pipeline sets
        // viewModel.statusMessage with a human-readable message and
        // viewModel.parseErrors with file-level details. We surface it once
        // parsing has finished without yielding any emails.
        .alert("Couldn't read that file", isPresented: $showImportErrorAlert) {
            Button("OK", role: .cancel) { viewModel.parseErrors = [] }
        } message: {
            Text(importErrorMessage)
        }
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: Spacing.xSmall) {
                if collabManager.isEnabled && collabManager.newImportCount > 0 {
                    collaborationBanner
                        .motionSafeTransition(.move(edge: .trailing).combined(with: .opacity))
                        .animation(.easeInOut, value: collabManager.newImportCount)
                }
            }
            .padding(.trailing, Spacing.large)
            .padding(.top, Spacing.small)
        }
        .modifier(AdvancedFeatureSheetsModifier(
            appState: appState,
            modelVM: modelVM,
            predictiveEngine: predictiveEngine,
            custodianManager: custodianManager,
            reviewBatchManager: reviewBatchManager,
            selectedClusterFilter: $selectedClusterFilter,
            selectedEmailIDs: $selectedEmailIDs,
            exportVCard: exportVCard,
            exportICS: exportICS,
            exportHashManifest: exportHashManifest,
            batchPrintFiltered: batchPrintFiltered,
            verifyAllEmailIntegrity: verifyAllEmailIntegrity,
            exportMSG: exportMSG,
            exportPST: exportPST,
            exportRelativity: exportRelativity,
            importFromCloud: importFromCloud,
            senderEmail: viewModel.senderEmail
        ))
        .modifier(V8SheetsModifier(appState: appState, modelVM: modelVM))
        .modifier(V9SheetsModifier(appState: appState, modelVM: modelVM, senderEmail: viewModel.senderEmail))
        .sheet(isPresented: $showRemovedDuplicates) {
            RemovedDuplicatesView(findings: viewModel.removedDuplicates)
                #if os(macOS)
                .toolWindowFrame()
                #else
                .presentationDetents([.large])
                #endif
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: archiveImporterTypes,
            allowsMultipleSelection: true,
            onCompletion: handleArchiveImportResult
        )
        // IPAD-06: the latest import receipt as a sheet, and its banner when an import ends.
        .modifier(ImportReceiptHost())
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: shareItems)
        }
        // The review-state importer is attached via a ViewModifier on a
        // sibling background view so it doesn't shadow the archive importer
        // above. SwiftUI on iOS only honors one .fileImporter per view.
        .modifier(ReviewImporterModifier(
            isPresented: $showReviewImporter,
            onCompletion: handleReviewImportResult
        ))
        #endif
    }

    #if os(iOS)
    private var archiveImporterTypes: [UTType] {
        [
            UTType(filenameExtension: "mbox"),
            UTType(filenameExtension: "eml"),
            UTType(filenameExtension: "emlx"),
            UTType(filenameExtension: "msg"),
            UTType(filenameExtension: "oft"),
            UTType(filenameExtension: "pst"),
            UTType(filenameExtension: "ost"),
            UTType(filenameExtension: "nsf"),
            UTType(filenameExtension: "zip"),
            UTType(filenameExtension: "gz"),
            UTType(filenameExtension: "olm"),
            UTType(filenameExtension: "tar"),
            UTType(filenameExtension: "tgz")
        ].compactMap { $0 }
    }

    private func handleArchiveImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let resolved = urls   // containers (zip/gz) are opened by the import funnel itself
            if resolved.count == 1, let url = resolved.first {
                resolveAndHandleSelectedFile(url)
            } else if resolved.count > 1 {
                handleMultipleFiles(resolved)
            }
        case .failure:
            parseFailed = true
        }
    }

    private func handleReviewImportResult(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        do {
            let data = try Data(contentsOf: url)
            let importResult = try ExportManager.importReviewState(from: data, strategy: .merge)
            if importResult.total > 0 {
                viewModel.statusMessage = "Imported: \(importResult.summary)"
                viewModel.statusColor = .green
            } else {
                viewModel.statusMessage = "Review state imported — no new data (already up to date)."
                viewModel.statusColor = .blue
            }
        } catch {
            viewModel.statusMessage = "Failed to import review state: \(error.localizedDescription)"
            viewModel.statusColor = .red
        }
    }
    #endif

    // MARK: - Layout
    @ViewBuilder
    private var mainLayout: some View {
        #if os(macOS)
        @Bindable var appState = appState
        if modelVM.showParsedList && sidebarSelection == .emailInbox {
            emailInboxDestination
                .liquidGlassToolbar()
                .onChange(of: appState.showAuditTrail) { _, shown in
                    guard shown else { return }
                    appState.showAuditTrail = false
                    openAuditTrailWindow()
                }
        } else {
        NavigationSplitView {
            Group {
                if modelVM.showParsedList {
                    hubSidebar
                } else {
                    // A named area filling the column (accessibility audit of
                    // a Release launch on an empty archive, CLOSE-06): the
                    // column's own wrapper was announced with no description.
                    // Color.clear sizes the named area to the whole column
                    // (a framed VStack reached AX at the text's own size).
                    ZStack {
                        Color.clear
                        Text("Import an archive to begin")
                            .foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(String(localized: "Folders"))
                }
            }
            // Wide enough that full labels ("Relationship Graph",
            // "Investigation Report") never truncate to "Relat…".
            .navigationSplitViewColumnWidth(min: 236, ideal: 264, max: 380)
        } detail: {
            Group {
                if !modelVM.showParsedList {
                    WelcomeHubView(onOpenArchive: { openPanelFallback() }, onBrowseFiles: { openPanelFallback() })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let dest = sidebarSelection,
                          dest != .personaHub || modules.isEnabled(.professional) {
                    hubDestinationView(for: dest)
                } else if modules.isEnabled(.professional) {
                    // §3.3 R1: the persona home belongs to Page 3, not Archive.
                    PersonaPickerHomeView(onSelectPersona: { persona in
                        personaManager.switchPersona(to: persona)
                        sidebarSelection = .personaHub
                    })
                } else {
                    // Archive-only: there is no persona home; the archive
                    // itself is home (owner, 2026-09-28).
                    emailInboxDestination
                }
            }
        }
        .onChange(of: sidebarSelection) { oldValue, _ in
            if isNavigatingBack {
                isNavigatingBack = false
                return
            }
            if let old = oldValue {
                navigationHistory.append(old)
                if navigationHistory.count > 20 { navigationHistory.removeFirst() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showFeatureGuide = true
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .help("Feature Guide — search any feature")
                .accessibilityLabel("Feature Guide")
                .keyboardShortcut("/", modifiers: [.command, .shift])
            }
            ToolbarItemGroup(placement: .navigation) {
                if modelVM.showParsedList && sidebarSelection != nil {
                    Button {
                        withAnimation {
                            isNavigatingBack = true
                            if let previous = navigationHistory.popLast() {
                                sidebarSelection = previous
                            } else {
                                sidebarSelection = nil
                            }
                        }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .help("Go back to the previous view (⌘[) — steps through your navigation history")
                    .keyboardShortcut("[", modifiers: .command)
                }
            }
            ToolbarItemGroup(placement: .automatic) {
                if modelVM.showParsedList {
                    // WORD-04 (owner 2026-11-21): the main list had no Import
                    // button — only File ▸ Open Email Archive… (⌘O).
                    Button { appState.triggerFileImport = true } label: {
                        Label("Import", systemImage: "square.and.arrow.down")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Import a mailbox file or folder (⌘O)")
                    .accessibilityIdentifier("archive.list.import")

                    Button { sidebarSelection = .emailInbox } label: {
                        Label("Inbox", systemImage: "envelope")
                    }
                    .help("Open the email list — browse, search and filter your whole archive")

                    Button {
                        forensicManager.setForensicMode(!forensicManager.isEnabled, store: storeManager)
                    } label: {
                        Label("Forensic", systemImage: forensicManager.isEnabled ? "shield.checkered" : "shield")
                    }
                }
            }
        }
        .liquidGlassToolbar()
        .onChange(of: appState.showAuditTrail) { _, shown in
            guard shown else { return }
            appState.showAuditTrail = false
            openAuditTrailWindow()
        }
        }
        #else
        if horizontalSizeClass == .compact {
            iPhoneLayout
                .liquidGlassToolbar()
        } else {
            iPadLayout
                .liquidGlassToolbar()
        }
        #endif
    }

    // MARK: - Hub Sidebar

    private var hubSidebar: some View {
        List(selection: $sidebarSelection) {
            // The persona home is a Professional Workflows surface; the
            // Archive-only page opens straight into the archive.
            if modules.isEnabled(.professional) {
                Section {
                    Button { sidebarSelection = nil } label: {
                        Label("Home", systemImage: "house")
                    }
                    .foregroundColor(sidebarSelection == nil ? personaManager.selectedPersona.accentColor : .primary)
                }
            }

            Section("Persona") {
                switch personaManager.selectedPersona {
                case .forensic:
                    sidebarRow(.forensicReview, "Forensic Review", "shield.checkered")
                case .legal:
                    sidebarRow(.legalWorkspace, "Legal Workspace", "building.columns")
                case .itAdmin:
                    sidebarRow(.itAdminDashboard, "IT Admin Analysis", "server.rack")
                case .journalist:
                    sidebarRow(.journalistWorkbench, "Investigation", "newspaper")
                case .personal:
                    sidebarRow(.personalOrganizer, "Personal Organizer", "tray.full")
                case .researcher:
                    sidebarRow(.reasoningStudio, "Reasoning Studio", "brain.head.profile")
                case .general:
                    sidebarRow(.generalExplorer, "Feature Explorer", "sparkles")
                }
            }

            let visibleGroups = PersonaManager.sidebarGroups(for: personaManager.selectedPersona)

            if visibleGroups.contains(.browse) {
                Section(isExpanded: $browseExpanded) {
                    sidebarRow(.emailInbox, "Email Inbox", "envelope")
                    sidebarRow(.attachmentGallery, "Attachments", "paperclip")
                    sidebarRow(.threadSummarizer, "Thread Summarizer", "text.bubble")
                    sidebarRow(.duplicateManager, "Duplicate Manager", "doc.on.doc")
                } header: {
                    Text("Browse")
                }
            }

            if visibleGroups.contains(.analysis) {
                Section(isExpanded: $analysisExpanded) {
                    sidebarRow(.emailAnalytics, "Email Analytics", "chart.bar")
                    sidebarRow(.topicClusters, "Topic Clusters", "circle.grid.3x3")
                    sidebarRow(.timeline, "Timeline", "calendar.day.timeline.left")
                    sidebarRow(.communicationPatterns, "Comm Patterns", "person.2")
                    sidebarRow(.relationshipGraph, "Relationship Graph", "point.3.connected.trianglepath.dotted")
                    sidebarRow(.executiveDashboard, "Executive Dashboard", "gauge.with.dots.needle.33percent")
                    // Journalists get source-protective redaction here (they
                    // don't show the Legal & Forensic group that hosts it).
                    if personaManager.selectedPersona == .journalist {
                        sidebarRow(.redaction, "Redaction", "eye.slash")
                    }
                } header: {
                    Text("Analysis")
                }
            }

            if visibleGroups.contains(.security) {
                Section(isExpanded: $securityExpanded) {
                    sidebarRow(.anomalyDetection, "Anomaly Detection", "waveform.path.ecg")
                    sidebarRow(.iocExtractor, "IOC Extractor", "exclamationmark.shield")
                    sidebarRow(.smartAlerts, "Smart Alerts", "bell.badge")
                    sidebarRow(.keywordMonitor, "Keyword Monitor", "text.magnifyingglass")
                    sidebarRow(.nearDuplicates, "Near Duplicates", "square.on.square.dashed")
                } header: {
                    Text("Security")
                }
            }

            if visibleGroups.contains(.legalForensic) {
                Section(isExpanded: $legalForensicExpanded) {
                    // Legal-only tools are hidden for the forensic persona so
                    // it isn't cluttered with eDiscovery/TAR/Bates/GDPR.
                    let forensicOnly = personaManager.selectedPersona == .forensic
                    if !forensicOnly {
                        sidebarRow(.eDiscovery, "eDiscovery", "checklist")
                        sidebarRow(.predictiveCoding, "Predictive Coding", "brain")
                    }
                    sidebarRow(.forensicReview, "Document Review", "doc.text.magnifyingglass")
                    sidebarRow(.chainOfCustody, "Chain of Custody", "link")
                    if !forensicOnly {
                        sidebarRow(.batesNumbering, "Bates Numbering", "number")
                        sidebarRow(.gdprCompliance, "GDPR Compliance", "hand.raised")
                        sidebarRow(.reviewBatches, "Review Batches", "list.bullet.rectangle")
                    }
                    sidebarRow(.custodianPanel, "Custodian Panel", "person.badge.key")
                    sidebarRow(.redaction, "Redaction", "eye.slash")
                } header: {
                    Text(personaManager.selectedPersona == .forensic ? "Forensic" : String(localized: "Legal & Forensic"))
                }
            }

            if visibleGroups.contains(.exportReports) {
                Section(isExpanded: $exportReportsExpanded) {
                    sidebarRow(.reportBuilder, "Report Builder", "doc.richtext")
                    sidebarRow(.batchOperations, "Batch Operations", "square.stack.3d.up")
                    sidebarRow(.archiveComparison, "Archive Compare", "rectangle.on.rectangle.angled")
                    sidebarRow(.investigationReport, "Investigation Report", "doc.text.magnifyingglass")
                    sidebarRow(.automationRules, "Automation Rules", "gearshape.2")
                } header: {
                    Text("Export & Reports")
                }
            }

            if visibleGroups.contains(.aiIntelligence) {
                Section(isExpanded: $aiIntelligenceExpanded) {
                    sidebarRow(.aiAssistant, "AI Assistant", "sparkles")
                    sidebarRow(.aiDigest, "AI Digest", "newspaper")
                    sidebarRow(.smartAutoTagger, "Auto-Tagger", "tag")
                    sidebarRow(.customExperts, "Custom Experts", "person.crop.rectangle.stack")
                    sidebarRow(.knowledgeGraphExplorer, "Knowledge Graph", "point.3.connected.trianglepath.dotted")
                    sidebarRow(.aiVisualizations, "AI Visualizations", "chart.bar.xaxis.ascending")
                    sidebarRow(.backgroundFindings, "Background Scan", "shield.lefthalf.filled.badge.checkmark")
                    sidebarRow(.predictiveInsights, "Predictions", "chart.line.uptrend.xyaxis")
                    sidebarRow(.pluginManager, "Plugins", "puzzlepiece.extension")
                } header: {
                    Text("AI Intelligence")
                }
            }

            Section("Help & Manage") {
                sidebarRow(.workspaceManager, "Workspaces", "square.grid.2x2")
                Button { showGlossary = true } label: {
                    Label("Glossary", systemImage: "book.closed")
                }
                .help("Plain-language definitions of legal, forensic, and technical terms.")
                .accessibilityHint("Plain-language definitions of legal, forensic, and technical terms.")
                Button { openSettingsAction() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("mailin")
        .sheet(isPresented: $showGlossary) {
            NavigationStack {
                GlossaryView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showGlossary = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 520)
            #endif
        }
        .sheet(isPresented: $showGettingStarted) {
            GettingStartedView(isPresented: $showGettingStarted)
        }
    }

    /// §3.3 R1: a tool row appears only while the page that owns the tool is
    /// on. Archive-owned rows always show. (Owner, 2026-09-28: the sidebar
    /// listed every tool regardless of page state, so Email Analytics was
    /// reachable with AI Insights off.)
    @ViewBuilder
    private func sidebarRow(_ dest: HubDestination, _ title: String, _ icon: String) -> some View {
        if dest.owner == .archive || modules.isEnabled(dest.owner) {
            let isLocked = storeManager.effectiveTier < dest.requiredTier
            NavigationLink(value: dest) {
                HStack(spacing: Spacing.xSmall) {
                    Label(title, systemImage: icon)
                    if isLocked {
                        Spacer()
                        Image(systemName: "lock.fill")
                            .scaledFont(size: 10)
                            .foregroundColor(.secondary)
                            .accessibilityLabel("Requires \(dest.requiredTier.displayName)")
                    }
                }
            }
            .help(dest.caption)
            .accessibilityHint(dest.caption)
        }
    }

    // MARK: - Hub Navigation

    /// Track the tools the user actually opens, so the hub can show a
    /// "Recently used" row (recognition over recall). Persisted, newest-first,
    /// unique, capped; the hub reads it via @AppStorage and refreshes live.
    private func recordRecentTool(_ dest: HubDestination) {
        switch dest {
        case .settings, .personaHub, .emailInbox: return   // not "tools"
        default: break
        }
        let key = "recentTools"
        var list = (UserDefaults.standard.string(forKey: key) ?? "")
            .split(separator: ",").map(String.init)
        list.removeAll { $0 == dest.rawValue }
        list.insert(dest.rawValue, at: 0)
        if list.count > 8 { list = Array(list.prefix(8)) }
        UserDefaults.standard.set(list.joined(separator: ","), forKey: key)
    }

    private func handleHubNavigation(_ destination: HubDestination) {
        // §3.3 R1: a tool whose page is off is not opened, whoever asked
        // (tile, workflow step, palette, shortcut).
        guard destination.owner == .archive || modules.isEnabled(destination.owner) else {
            viewModel.statusMessage = "\(destination.owner.displayName) is off. Turn it on in Settings ▸ Modules to use this tool."
            viewModel.statusColor = .orange
            return
        }
        recordRecentTool(destination)
        switch destination {
        case .settings:
            openSettingsAction()
        case .eDiscovery, .predictiveCoding, .gdprCompliance, .chainOfCustody,
             .forensicReview, .investigationReport, .batesNumbering,
             .reviewBatches, .custodianPanel, .legalWorkspace, .achMatrix, .factMatrix,
             .evidenceDesks:
            if storeManager.requireProfessional() { goToDestination(destination) }
        case .iocExtractor, .phishingTriage, .reviewDashboard:
            if storeManager.requireProfessional() { goToDestination(destination) }
        case .storyFile:
            if storeManager.requirePremium() { goToDestination(destination) }
        case .workCenter:
            goToDestination(destination)
        case .anomalyDetection, .smartAlerts, .keywordMonitor, .nearDuplicates,
             .emailAnalytics, .topicClusters, .timeline, .communicationPatterns,
             .relationshipGraph, .duplicateManager, .threadSummarizer,
             .attachmentGallery, .executiveDashboard, .reportBuilder,
             .batchOperations, .archiveComparison, .redaction, .automationRules,
             .aiAssistant, .aiDigest, .smartAutoTagger,
             .knowledgeGraphExplorer, .aiVisualizations, .backgroundFindings,
             .predictiveInsights, .pluginManager,
             .itAdminDashboard, .journalistWorkbench, .actionRegister, .reasoningStudio:
            if storeManager.requirePremium() { goToDestination(destination) }
        case .personaHub:
            if modules.isEnabled(.professional) { goToDestination(destination) }
        case .emailInbox, .customExperts, .workspaceManager,
             .personalOrganizer, .generalExplorer:
            goToDestination(destination)
        }
    }

    /// Present a hub destination: on macOS via the sidebar selection; on iOS
    /// as a sheet hosting the same destination view (the phone has no
    /// persistent sidebar, so this is how "Open tool" from a workflow reaches
    /// the tool).
    private func goToDestination(_ destination: HubDestination) {
        #if os(iOS)
        iosToolDestination = destination
        #else
        sidebarSelection = destination
        #endif
    }

    private func personaHubDestination(for persona: PersonaManager.Persona) -> HubDestination {
        switch persona {
        case .forensic: return .forensicReview
        case .legal: return .legalWorkspace
        case .itAdmin: return .itAdminDashboard
        case .journalist: return .journalistWorkbench
        case .personal: return .personalOrganizer
        case .researcher: return .generalExplorer
        case .general: return .generalExplorer
        }
    }

    /// Part G1: hub destinations that still take `[RawEmail]` are hosted over a
    /// bounded working set streamed from the store for the CURRENT query —
    /// never the resident preview arrays.
    private func hubWorkingSet<Content: View>(@ViewBuilder content: @escaping ([MBOXParser.RawEmail]) -> Content) -> some View {
        // §3-X1: the same scope rule as every other host — the current
        // filter, with the whole archive one tap away.
        ScopedWorkingSet(filter: modelVM.currentArchiveQuery, content: content)
    }

    /// §3.3 R1: a destination whose page is off is never built — not from a
    /// stale sidebar selection, a restored window, a workflow launch or a
    /// keyboard shortcut. It shows which page to turn on instead.
    @ViewBuilder
    private func hubDestinationView(for destination: HubDestination) -> some View {
        if destination.owner == .archive || modules.isEnabled(destination.owner) {
            hubDestinationContent(for: destination)
        } else {
            VStack(spacing: Spacing.small) {
                Image(systemName: "switch.2")
                    .font(.largeTitle)
                    .foregroundColor(AppColors.secondary)
                Text("\(destination.owner.displayName) is off")
                    .font(Typography.title3)
                Text("\(destination.caption) This tool belongs to the \(destination.owner.displayName) page. Turn the page on in Settings ▸ Modules to use it.")
                    .font(Typography.callout)
                    .foregroundColor(AppColors.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
            .accessibilityIdentifier("hub.destination.pageOff")
        }
    }

    @ViewBuilder
    private func hubDestinationContent(for destination: HubDestination) -> some View {
        switch destination {
        case .emailInbox:
            emailInboxDestination

        case .predictiveCoding:
            hubWorkingSet { PredictiveCodingView(emails: $0, engine: predictiveEngine) }
                .navigationTitle("Predictive Coding")
        case .gdprCompliance:
            hubWorkingSet { GDPRReportConfigView(emails: $0) }
                .navigationTitle("GDPR Compliance")

        case .anomalyDetection:
            AnomalyDetectionView()
                .navigationTitle("Anomaly Detection")
        case .iocExtractor:
            hubWorkingSet { IOCExtractorView(emails: $0) }
                .navigationTitle("IOC Extractor")
        case .workCenter:
            WorkCenterView(onOpenDestination: { destination in
                handleHubNavigation(destination)
            })
                .navigationTitle("Work Center")
        case .smartAlerts:
            hubWorkingSet { SmartAlertsView(emails: $0) }
                .navigationTitle("Smart Alerts")
        case .keywordMonitor:
            hubWorkingSet { KeywordMonitorView(emails: $0) }
                .navigationTitle("Keyword Monitor")
        case .nearDuplicates:
            hubWorkingSet { NearDuplicateDetectionView(emails: $0) }
                .navigationTitle("Near Duplicates")
        case .emailAnalytics:
            ToolScopeHost(filter: modelVM.currentArchiveQuery) { EmailAnalyticsView(query: $0) }
                .navigationTitle("Email Analytics")
        case .topicClusters:
            hubWorkingSet { emails in
                TopicClustersView(
                    emails: emails,
                    selectedClusterFilter: $selectedClusterFilter,
                    clusterFilterIDs: $modelVM.clusterFilterIDs
                )
            }
            .navigationTitle("Topic Clusters")
        case .timeline:
            EmailTimelineView()
                .navigationTitle("Timeline")
        case .communicationPatterns:
            CommunicationPatternsView(senderEmail: viewModel.senderEmail)
                .navigationTitle("Communication Patterns")
        case .relationshipGraph:
            hubWorkingSet { RelationshipGraphView(emails: $0, senderEmail: viewModel.senderEmail) }
                .navigationTitle("Relationship Graph")
        case .duplicateManager:
            DuplicateManagerView(model: modelVM)
                .navigationTitle("Duplicate Manager")
        case .threadSummarizer:
            hubWorkingSet { ThreadSummarizerView(threadEmails: $0) }
                .navigationTitle("Thread Summarizer")
        case .attachmentGallery:
            hubWorkingSet { AttachmentGridView(emails: $0) }
                .navigationTitle("Attachments")
        case .executiveDashboard:
            ExecutiveDashboardView()
                .navigationTitle("Executive Dashboard")

        case .reportBuilder:
            ToolScopeHost(filter: modelVM.currentArchiveQuery) { ReportBuilderView(scope: $0) }
                .navigationTitle("Report Builder")
        case .batchOperations:
            hubWorkingSet { emails in
                BatchOperationsView(
                    emails: emails,
                    selectedIDs: $selectedEmailIDs,
                    onTagApplied: { tag, ids in
                        let idArray = Array(ids)
                        if tag.isEmpty {
                            modelVM.review.clearAllTags(for: idArray)
                        } else {
                            modelVM.review.addTag(tag, to: idArray)
                        }
                    }
                )
            }
            .navigationTitle("Batch Operations")
        case .archiveComparison:
            hubWorkingSet { ArchiveComparisonSheetWrapper(archiveA: $0) }
                .navigationTitle("Archive Comparison")
        case .forensicReview:
            ForensicReviewView(selectedEmailIDs: $selectedEmailIDs)
                .navigationTitle("Forensic Review")
        case .automationRules:
            hubWorkingSet { AutomationRulesView(emails: $0) }
                .navigationTitle("Automation Rules")

        case .aiAssistant:
            AIAssistantView(
                archiveScope: currentAIScope,
                searchContext: modelVM.searchText,
                onSelectEmail: { emailID in
                    selectedEmailIDs = [emailID]
                    sidebarSelection = .emailInbox
                },
                onFilterByIDs: { ids in
                    modelVM.aiPinnedIDs = Set(ids)
                    modelVM.applyFilters()
                }
            )
            .environmentObject(storeManager)
            .navigationTitle("AI Assistant")
        case .aiDigest:
            // Zero-array digest: the generator streams a bounded working set
            // of the selected period from the store itself.
            ToolScopeHost(filter: modelVM.currentArchiveQuery) { AIDigestView(scope: $0) }
                .navigationTitle("AI Digest")
        case .smartAutoTagger:
            SmartAutoTaggerView()
                .navigationTitle("Smart Auto-Tagger")
        case .customExperts:
            CustomExpertConfigView()
                .navigationTitle("Custom Experts")
        case .knowledgeGraphExplorer:
            hubWorkingSet { KnowledgeGraphExplorerView(emails: $0) }
                .navigationTitle("Knowledge Graph")
        case .aiVisualizations:
            hubWorkingSet { AIVisualizationDashboardView(emails: $0) }
                .navigationTitle("AI Visualizations")
        case .backgroundFindings:
            hubWorkingSet { BackgroundFindingsView(emails: $0) }
                .navigationTitle("Background Scan")
        case .predictiveInsights:
            PredictiveInsightsView()
                .navigationTitle("Predictive Insights")
        case .pluginManager:
            hubWorkingSet { PluginManagerView(emails: $0) }
                .navigationTitle("Plugin Manager")
        case .personaHub:
            MainNavigationHubView(
                // Part G3: archive total from the store count; the visible
                // filtered count describes the preview-backed list.
                emailCount: modelVM.archiveTotalCount,
                filteredCount: modelVM.displayedEmailCount,
                persona: personaManager.selectedPersona,
                onNavigate: { destination in
                    handleHubNavigation(destination)
                },
                onOpenArchive: { openPanelFallback() },
                onNewImport: { askToClearArchive() },
                onSettings: { openSettingsAction() },
                isModuleEnabled: { modules.isEnabled($0) }
            )
            .navigationTitle("\(personaManager.selectedPersona.shortLabel) Hub")
        case .workspaceManager:
            WorkspaceManagerView()
                .navigationTitle("Workspaces")
        case .legalWorkspace:
            LegalReviewWorkspaceView(selectedEmailIDs: $selectedEmailIDs)
                .navigationTitle("Legal Review Workspace")
        case .itAdminDashboard:
            ITAdminAnalysisView()
                .navigationTitle("IT Admin Analysis")
        case .journalistWorkbench:
            JournalistInvestigationView()
                .navigationTitle("Investigation Workbench")
        case .personalOrganizer:
            PersonalEmailOrganizerView(
                onSkipToInbox: { sidebarSelection = .emailInbox }
            )
            .navigationTitle("Personal Organizer")
        case .generalExplorer:
            GeneralAnalysisView(onNavigate: { dest in
                sidebarSelection = dest
            })
            .navigationTitle("Feature Explorer")
        // §3-X1: Professional-page tools are built by the same view as on the
        // Professional page (one construction per tool), on the current filter.
        case .achMatrix, .factMatrix, .actionRegister, .evidenceDesks, .reasoningStudio, .eDiscovery, .custodianPanel, .chainOfCustody, .batesNumbering, .redaction, .reviewBatches, .investigationReport, .phishingTriage, .storyFile, .reviewDashboard:
            ProfessionalDestinationView(destination: destination, filter: modelVM.currentArchiveQuery,
                                        senderEmail: viewModel.senderEmail)

        case .settings:
            EmptyView()
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var emailInboxDestination: some View {
        if preferSimpleList {
            // A2: the three-pane archive shell — sidebar / list / detail, all
            // repository-paged. Import / Search / Export live in its chrome.
            ArchiveThreePaneView(onHome: modules.isEnabled(.professional) ? { sidebarSelection = nil } : nil,
                                 onImport: { openPanelFallback() },
                                 onSettings: { openSettingsAction() })
        } else {
            advancedInboxDestination
        }
    }

    private var advancedInboxDestination: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if modules.isEnabled(.professional) {
                        Button {
                            sidebarSelection = nil
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "house.fill")
                                    .scaledFont(size: 13)
                                Text("Home")
                                    .scaledFont(size: 12, weight: .semibold)
                            }
                            .foregroundColor(personaManager.selectedPersona.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Return to the home hub with all tools and settings")
                    }

                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(AppColors.backgroundSecondary.opacity(0.3))
                Divider()
                leftSidebar
            }
            .frame(minWidth: 200, idealWidth: 260, maxWidth: 360)
            // Each pane is announced by name (the Mac audit found three
            // unnamed groups, 2026-10-12).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Filters"))
            ParsedEmailListView(model: modelVM, selectedEmailIDs: $selectedEmailIDs)
                .frame(minWidth: 280, idealWidth: 400)
            VStack(spacing: 0) {
                detailContentView
                if appState.dockedBottomPanel != nil && modelVM.isParsed {
                    dockedBottomPanelView
                }
            }
            .frame(minWidth: 300)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Email"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Archive"))
    }
    #else
    private var emailInboxDestination: some View {
        Group {
            if preferSimpleList {
                // A2: iPad gets the three-pane shell; iPhone's compact layout
                // keeps the two-pane list (a split view inside a stack does
                // not collapse well).
                ArchiveThreePaneView(onImport: { showFileImporter = true },
                                     onSettings: { openSettingsAction() })
            } else {
                ParsedEmailListView(model: modelVM, selectedEmailIDs: $selectedEmailIDs)
            }
        }
        .navigationTitle("Email Inbox")
    }
    #endif

    // MARK: - iPhone Layout (Compact)
    #if os(iOS)
    /// Tools ▸ Topics on iPhone: shown while the Topics panel is chosen; closing it returns to
    /// the default panel.
    private var iPhoneTopicsSheet: Binding<Bool> {
        Binding(get: { appState.dockedBottomPanel == .topics },
                set: { if !$0 { appState.dockedBottomPanel = .subjects } })
    }

    private var iPhoneLayout: some View {
        @Bindable var appState = appState
        return NavigationStack {
            Group {
                if preferSimpleList {
                    ArchiveListView()
                } else if modelVM.showParsedList {
                    ParsedEmailListView(model: modelVM, selectedEmailIDs: $selectedEmailIDs)
                } else if modelVM.isParsing || viewModel.loadingProgress > 0 {
                    iPhoneLoadingView
                } else {
                    WelcomeHubView(onOpenArchive: { openPanelFallback() }, onBrowseFiles: { showFileImporter = true })
                }
            }
            .navigationTitle(modelVM.showParsedList ? "\(modelVM.displayedEmailCount) Emails" : "mailin")
            .navigationBarTitleDisplayMode(modelVM.showParsedList ? .inline : .large)
            .toolbar {
                if modelVM.showParsedList {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button {
                            showFiltersSheet = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel("Filters & Tools")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showFeatureGuide = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .accessibilityLabel("Feature Guide")
                    if viewModel.isParsed {
                        // §3.3 R1: these belong to Pages 3 and 2.
                        if modules.isEnabled(.professional) {
                            Button { showWorkCenter = true } label: {
                                Image(systemName: "briefcase")
                            }
                            .accessibilityLabel("Work Center")
                        }
                        if modules.isEnabled(.aiInsights) {
                            Button { appState.showAIAssistant = true } label: {
                                Image(systemName: "sparkles")
                            }
                            .accessibilityLabel("AI Assistant")
                        }

                        Menu {
                            if modules.isEnabled(.professional) {
                                Section("Work") {
                                    Button { showWorkCenter = true } label: {
                                        Label("Work Center — jobs, documents, reports", systemImage: "briefcase")
                                    }
                                }
                            }
                            Section("Tools") {
                                // Topic discovery is NLP clustering: an AI Insights tool
                                // (owner, 2026-09-30). Subjects grouping is plain text.
                                if modules.isEnabled(.aiInsights) {
                                    Button {
                                        if storeManager.requirePremium() {
                                            withAnimation { appState.dockedBottomPanel = appState.dockedBottomPanel == .topics ? .subjects : .topics }
                                        }
                                    } label: {
                                        Label("Topics", systemImage: "circle.grid.3x3")
                                    }
                                }
                                Button {
                                    if storeManager.requirePremium() {
                                        withAnimation { appState.dockedBottomPanel = .subjects }
                                    }
                                } label: {
                                    Label("Subjects", systemImage: "list.bullet.rectangle.portrait")
                                }
                                if modules.isEnabled(.aiInsights) {
                                    Button { appState.showAnalytics = true } label: {
                                        Label("Analytics", systemImage: "chart.bar")
                                    }
                                }
                                Button {
                                    forensicManager.setForensicMode(!forensicManager.isEnabled, store: storeManager)
                                } label: {
                                    Label(
                                        forensicManager.isEnabled ? "Disable Forensic" : "Forensic Mode",
                                        systemImage: forensicManager.isEnabled ? "shield.checkered" : "shield"
                                    )
                                }
                                Button { if storeManager.requirePremium() { appState.showDuplicateManager = true } } label: {
                                    Label("Duplicates", systemImage: "doc.on.doc")
                                }
                                if modules.isEnabled(.aiInsights) {
                                    Button { appState.showPredictiveCoding = true } label: {
                                        Label("Predictive", systemImage: "brain")
                                    }
                                }
                                Button { appState.showReplyStatsSheet = true } label: {
                                    Label("Replies", systemImage: "arrow.turn.up.left")
                                }
                                Button { appState.showArchiveComparison = true } label: {
                                    Label("Compare", systemImage: "doc.on.doc.fill")
                                }
                                Menu {
                                    filteredExportSections
                                } label: {
                                    Label("Export", systemImage: "square.and.arrow.up")
                                }
                            }
                            Section("Advanced") {
                                if modules.isEnabled(.professional) {
                                Button { appState.showAuditTrail = true } label: {
                                    Label("Audit Trail", systemImage: "clock.arrow.circlepath")
                                }
                                Button { appState.showInvestigationReport = true } label: {
                                    Label("Report", systemImage: "doc.text.magnifyingglass")
                                }
                                Button { if storeManager.requireProfessional() { appState.showCustodianPanel = true } } label: {
                                    Label("Custodian", systemImage: "person.badge.key")
                                }
                                Button { if storeManager.requireProfessional() { appState.showReviewBatches = true } } label: {
                                    Label("Review Batches", systemImage: "list.bullet.rectangle")
                                }
                                }   // end Professional-only Advanced section
                            }
                            Section {
                                Button { askToClearArchive() } label: {
                                    Label("New Import", systemImage: "house")
                                }
                                Button { openPanelFallback() } label: {
                                    Label("Add Files", systemImage: "plus")
                                }
                                Button { showIOSSettings = true } label: {
                                    Label("Settings", systemImage: "gearshape")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    } else {
                        Button { showIOSSettings = true } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Settings")
                    }
                }
            }
            .navigationDestination(for: UUID.self) { emailID in
                PhoneEmailDetailHost(initialID: emailID, modelVM: modelVM)
            }
            .sheet(isPresented: $showWorkCenter) {
                NavigationStack {
                    WorkCenterView(onOpenDestination: { destination in
                        // Close Work Center first, then present the tool at the
                        // root — otherwise the tool sheet would sit behind it.
                        showWorkCenter = false
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 450_000_000)
                            handleHubNavigation(destination)
                        }
                    })
                    .navigationTitle("Work Center")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showWorkCenter = false }
                        }
                    }
                }
            }
            .sheet(item: $iosToolDestination) { dest in
                NavigationStack {
                    hubDestinationView(for: dest)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { iosToolDestination = nil }
                            }
                        }
                }
            }
            .sheet(isPresented: $showFiltersSheet) {
                NavigationStack {
                    scrollingSidebar(horizontalPadding: 4)
                    .navigationTitle("Filters & Tools")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showFiltersSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            // iOS shows one sheet at a time: a tool opened from Filters & Tools (Find Duplicates
            // Now) waited until that sheet was closed by hand. Close it so the tool appears.
            .onChange(of: appState.showDuplicateManager) { _, open in
                if open { showFiltersSheet = false }
            }
            // The same for the file picker: asked for from inside Filters & Tools ("Open Email
            // Archive", "Browse Files") it could not appear over the sheet, and the request stayed
            // on, so every later tap did nothing (iPad QA 2026-11-15 — opening an archive is job 1).
            // Close the sheet, then ask again once it is gone.
            .onChange(of: showFileImporter) { _, open in
                guard open, showFiltersSheet else { return }
                showFiltersSheet = false
                showFileImporter = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showFileImporter = true }
            }
            // iPhone has no docked panel under the email, so Tools ▸ Topics showed nothing:
            // the topics panel opens as its own sheet instead.
            .sheet(isPresented: iPhoneTopicsSheet) {
                NavigationStack {
                    dockedBottomPanelView
                        .navigationTitle(String(localized: "Topics"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { appState.dockedBottomPanel = .subjects }
                            }
                        }
                }
                .presentationDetents([.large])
            }
            .sheet(isPresented: $showIOSSettings) {
                NavigationStack {
                    SettingsView()
                        .environment(appState)
                        .environmentObject(storeManager)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showIOSSettings = false }
                            }
                        }
                        .modifier(IOSSettingsSheetChrome())
                }
            }
        }
    }

    // MARK: - iPhone Welcome View
    private var iPhoneWelcomeView: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: geo.size.height * 0.08)

                    VStack(spacing: 12) {
                        Image(systemName: "envelope.badge.shield.half.filled")
                            .scaledFont(size: 64, weight: .light)
                            .foregroundStyle(
                                personaManager.selectedPersona.accentColor.gradient
                            )

                        Text("mailin")
                            .font(.system(.largeTitle, design: .rounded))
                            .fontWeight(.bold)

                        Text("Search, analyze, and explore\nyour email archives")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.bottom, geo.size.height * 0.05)

                    VStack(spacing: 16) {
                        TextField("Your email (optional — auto-detects)", text: $viewModel.senderEmail)
                            .font(.body)
                            .padding(12)
                            .background(Color(.tertiarySystemFill))
                            .cornerRadius(10)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .autocapitalization(.none)

                        Button {
                            openPanelFallback()
                        } label: {
                            HStack {
                                Image(systemName: "folder.badge.plus")
                                Text("Open Email Archive")
                                    .fontWeight(.semibold)
                            }
                            .font(.body)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                        Button {
                            showFileImporter = true
                        } label: {
                            HStack {
                                Image(systemName: "doc.badge.plus")
                                Text("Browse Files")
                            }
                            .font(.body)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Toggle(isOn: $removeDuplicates) {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.on.doc")
                                    .foregroundColor(.secondary)
                                Text("Auto-Remove on Import")
                            }
                            .font(.body)
                        }
                        .toggleStyle(.switch)
                        .help("Skip emails whose Message-ID is already in the archive during imports. Turning this OFF keeps every copy (forensic preserve-all) — importing a file that overlaps the archive will then double those emails.")
                        .padding(.top, 4)
                    }
                    .padding(20)
                    .background(Color(.secondarySystemGroupedBackground))
                    .cornerRadius(16)
                    .padding(.horizontal, 20)

                    if parseFailed {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.readableOrange)
                            Text("Could not parse file. Try .mbox, .eml, or .zip.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(.top, 16)
                        .padding(.horizontal, 20)
                    }

                    Spacer(minLength: geo.size.height * 0.06)

                    VStack(spacing: 10) {
                        Text("SUPPORTED FORMATS")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(Color(.tertiaryLabel))
                            .tracking(0.5)

                        HStack(spacing: 8) {
                            ForEach(["MBOX", "EML", "EMLX", "MSG", "PST", "ZIP"], id: \.self) { fmt in
                                Text(fmt)
                                    .font(.system(.caption2, design: .monospaced))
                                    .fontWeight(.medium)
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color(.tertiarySystemFill))
                                    .cornerRadius(6)
                            }
                        }
                    }

                    Spacer(minLength: geo.size.height * 0.05)
                }
                .frame(minHeight: geo.size.height)
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - iPhone Loading View
    private var iPhoneLoadingView: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 16) {
                ProgressView()
                    .scaleEffect(1.8)

                if viewModel.loadingProgress > 0 {
                    VStack(spacing: 10) {
                        ProgressView(value: viewModel.loadingProgress, total: 1.0)
                            .tint(.accentColor)
                            .frame(maxWidth: 240)

                        Text("Parsing emails... \(Int(viewModel.loadingProgress * 100))%")
                            .font(.body)
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("Preparing import...")
                        .font(.body)
                        .foregroundColor(.secondary)
                }

                if viewModel.totalParsedCount > 0 {
                    Text("\(viewModel.totalParsedCount) emails found")
                        .font(.headline)
                        .foregroundColor(.primary)
                }
            }

            Spacer()
        }
        .background(Color(.systemGroupedBackground))
    }

    /// IPAD-05: Move to Trash / Restore for one row of the iPad list.
    @ViewBuilder
    private func iPadTrashMenu(for id: UUID) -> some View {
        if modelVM.isDeleted(id) {
            Button {
                Task { @MainActor in await modelVM.restoreFromTrashNow([id]) }
            } label: {
                Label("Restore from Trash", systemImage: "arrow.uturn.backward")
            }
            .tint(.blue)
        } else {
            Button(role: .destructive) {
                modelVM.deleteEmail(id, undoManager: undoManager)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        }
    }

    // MARK: - iPad Layout (Regular)
    private var iPadLayout: some View {
        @Bindable var appState = appState
        return Group {
            // Apple's split view (sidebar · list · email) once an archive is
            // open, like Mail; the welcome screen keeps the full width.
            if modelVM.showParsedList && !useLegacyIPadPanes {
                iPadSplitPanes
            } else {
                iPadLegacyPanes
            }
        }
        .onChange(of: iPadSelectedEmailID) { _, newValue in
            if let id = newValue {
                selectedEmailIDs = [id]
            } else {
                selectedEmailIDs = []
            }
        }
        .sheet(isPresented: $showIOSSettings) {
            NavigationStack {
                SettingsView()
                    .environment(appState)
                    .environmentObject(storeManager)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showIOSSettings = false }
                        }
                    }
                    .modifier(IOSSettingsSheetChrome())
            }
        }
        .sheet(isPresented: $appState.showAuditTrail) {
            AuditTrailView(forensicManager: forensicManager,
                           storeManager: storeManager,
                           onExport: { exportAuditLog() },
                           onExportJSON: { exportAuditLog(jsonLines: true) })
        }
        .sheet(isPresented: $showFiltersSheet) {
            NavigationStack {
                scrollingSidebar(horizontalPadding: 4)
                .navigationTitle("Filters & Tools")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showFiltersSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        // iPad's own Filters & Tools sheet: the same as the iPhone layout's — the file picker
        // cannot appear over the sheet, so close it and ask again (iPad QA 2026-11-15).
        .onChange(of: showFileImporter) { _, open in
            guard open, showFiltersSheet else { return }
            showFiltersSheet = false
            showFileImporter = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showFileImporter = true }
        }
    }

    /// The hand-built three panes (fixed 30/55/45% widths) iPad used until
    /// 2026-12-19, and still uses before an archive is open. Kept as the
    /// rollback for the split view (`ipad.legacyPanes`).
    private var iPadLegacyPanes: some View {
        GeometryReader { geo in
            let totalWidth = geo.size.width
            let hasSelection = iPadSelectedEmailID != nil &&
                modelVM.visibleEmails.contains(where: { $0.id == iPadSelectedEmailID })
            let showFiltersPane = modelVM.showParsedList
            let filtersW = showFiltersPane ? totalWidth * 0.30 : 0
            let remainingW = totalWidth - filtersW
            let contentW = hasSelection ? remainingW * 0.55 : remainingW
            let detailW = remainingW * 0.45
            HStack(spacing: 0) {
                if showFiltersPane {
                    scrollingSidebar(horizontalPadding: 6, topPadding: 8)
                    .frame(width: filtersW)
                    .background(Color(.systemGroupedBackground))

                    Divider()
                }

                iPadListColumn
                .frame(width: contentW)
                .background(Color(.systemBackground))

                if hasSelection,
                   let selectedID = iPadSelectedEmailID,
                   let email = modelVM.visibleEmails.first(where: { $0.id == selectedID }) {
                    Divider()

                    iPadDetailColumn(for: email)
                    .frame(width: detailW)
                    .background(Color(.systemBackground))
                }
            }
            .background(Color(.systemBackground))
        }
    }

    /// iPad with an archive open: the system three-column split view — the
    /// sidebar (filters and tools) collapses and shows like Mail's, the columns
    /// resize with Split View and Stage Manager windows, and nothing selected
    /// shows a placeholder instead of a missing pane.
    private var iPadSplitPanes: some View {
        NavigationSplitView(columnVisibility: $iPadColumnVisibility) {
            scrollingSidebar(horizontalPadding: 6, topPadding: 8)
                .navigationTitle("Filters & Tools")
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        } content: {
            iPadListColumn
                .navigationTitle("Email Inbox")
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 560)
        } detail: {
            if let selectedID = iPadSelectedEmailID,
               let email = modelVM.visibleEmails.first(where: { $0.id == selectedID }) {
                iPadDetailColumn(for: email)
                    .navigationBarTitleDisplayMode(.inline)
            } else {
                ContentUnavailableView("No Email Selected", systemImage: "envelope")
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// The email list with its action row and search field (both iPad layouts).
    private var iPadListColumn: some View {
        @Bindable var appState = appState
        return 
        VStack(spacing: 0) {
            HStack {
                if !modelVM.showParsedList {
                    Button { showFiltersSheet = true } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("Filters & Tools")
                }
                if viewModel.isParsed {
                    Button { appState.showAIAssistant = true } label: {
                        Image(systemName: "sparkles")
                    }
                    .accessibilityLabel("AI Assistant")
                    if modules.isEnabled(.aiInsights) {
                        Button { appState.showAnalytics = true } label: {
                            Image(systemName: "chart.bar")
                        }
                        .accessibilityLabel("Analytics")
                    }
                    Button {
                        forensicManager.setForensicMode(!forensicManager.isEnabled, store: storeManager)
                    } label: {
                        Image(systemName: forensicManager.isEnabled ? "shield.checkered" : "shield")
                    }
                    .accessibilityLabel(forensicManager.isEnabled ? String(localized: "Disable Forensic Mode") : String(localized: "Enable Forensic Mode"))
                    Button { askToClearArchive() } label: {
                        Image(systemName: "house")
                    }
                    .accessibilityLabel("New Import")
                    Menu {
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Add Files", systemImage: "plus")
                        }
                        Button {
                            if storeManager.requirePremium() {
                                appState.showDuplicateManager = true
                            }
                        } label: {
                            Label("Find Duplicates Now", systemImage: "doc.on.doc.fill")
                        }
                        Divider()
                        Toggle(isOn: $removeDuplicates) {
                            Label("Auto-Remove on Import", systemImage: "doc.on.doc")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More Actions")
                }
                Spacer()
                Button { showIOSSettings = true } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xxSmall)

            if modelVM.showParsedList {
                HStack(spacing: Spacing.xSmall) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(AppColors.secondary)
                    TextField("Search emails...", text: $modelVM.searchText)
                        .textFieldStyle(.plain)
                        // As the iPhone list's field does: re-query the archive as you type.
                        // Without it the iPad list never filtered (only Apply did), while
                        // every row was labelled "Body" for the typed word.
                        .onChange(of: modelVM.searchText) { _, _ in modelVM.searchTextDidChange() }
                }
                .padding(.horizontal, Spacing.small)
                .padding(.vertical, Spacing.xSmall)
                .background(AppColors.backgroundSecondary)

                // IPAD-03: what the search said (a no-match notice says what was
                // searched), and never a blank pane for a search with no hits.
                if let notice = modelVM.searchNotice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.readableOrange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.small)
                        .padding(.vertical, Spacing.xxSmall)
                        .accessibilityLabel("Search notice: \(notice)")
                        .accessibilityIdentifier("ipad.list.searchNotice")
                }
                if modelVM.visibleEmails.isEmpty && !modelVM.isLoadingPage {
                    // Gate 1 walk 2026-11-18: an empty folder or Trash says so
                    // too — it used to be a blank pane (only a search spoke).
                    let empty = ListEmptyState.of(searchText: modelVM.searchText,
                                                  inTrash: modelVM.reviewStateFilter == .trashed,
                                                  folderName: modelVM.selectedSourceFolder?.name)
                    ContentUnavailableView(empty.title,
                                           systemImage: empty == .trash ? "trash" : (empty == .search ? "magnifyingglass" : "folder"))
                        .frame(maxHeight: .infinity)
                        .accessibilityIdentifier("ipad.list.noResults")
                } else {
                let evidenceProvider = modelVM.searchEvidenceProvider
                List(modelVM.visibleEmails, id: \.id, selection: $iPadSelectedEmailID) { email in
                    // The open email stays blue. iPadOS greys the system
                    // selection as soon as the reading pane takes focus (or
                    // a scroll hands focus away), and tapping the same row
                    // again does not bring it back — the open email looked
                    // deselected (2026-10-18 simulator run). The row draws
                    // the emphasized look itself; the List keeps the real
                    // selection, so hardware-keyboard arrows still work.
                    let isOpen = email.id == iPadSelectedEmailID
                    EmailRowView(email: email, searchText: modelVM.isNaturalLanguageMode ? "" : modelVM.windowSearchText, showRiskIndicator: forensicManager.isEnabled,
                                 evidenceProvider: evidenceProvider,
                                 onOpenAttachment: evidenceProvider == nil ? nil : { id, ordinal, child in modelVM.openEvidenceAttachment(id, ordinal, child) })
                        .padding(.vertical, Spacing.xxxSmall)
                        .environment(\.backgroundProminence, isOpen ? .increased : .standard)
                        .listRowBackground(isOpen ? EmailRowView.openRowFill : nil)
                        .tag(email.id)
                        .onAppear { modelVM.loadMoreIfNeeded(currentID: email.id) }
                        // IPAD-05: Restore from the Trash on iPad (the
                        // Trash row in the sidebar, or `in:trash`).
                        .contextMenu { iPadTrashMenu(for: email.id) }
                        .swipeActions(edge: .trailing) { iPadTrashMenu(for: email.id) }
                }
                .listStyle(.plain)
                .alert(String(localized: "Could not open the attachment"),
                       isPresented: Binding(get: { modelVM.evidenceOpenFailure != nil }, set: { if !$0 { modelVM.evidenceOpenFailure = nil } })) {
                    Button("OK", role: .cancel) { modelVM.evidenceOpenFailure = nil }
                } message: {
                    Text(modelVM.evidenceOpenFailure ?? "")
                }
                .safeAreaInset(edge: .top) {
                    if modelVM.reviewStateFilter == .trashed {
                        Label("Trash: touch and hold an email, or swipe it, to restore it.", systemImage: "trash")
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Spacing.small)
                            .padding(.vertical, Spacing.xxSmall)
                            .background(.bar)
                            .accessibilityIdentifier("ipad.trash.banner")
                    }
                }
                }
            } else {
                WelcomeHubView(onOpenArchive: { openPanelFallback() }, onBrowseFiles: { showFileImporter = true })
            }
        }
    }

    /// The open email and the docked panel under it (both iPad layouts).
    private func iPadDetailColumn(for email: MBOXParser.RawEmail) -> some View {
        VStack(spacing: 0) {
            EmailDetailView(
                email: email,
                orderedIDs: modelVM.visibleOrderedIDs,
                onNavigate: { newID in iPadSelectedEmailID = newID },
                onClose: { withAnimation { iPadSelectedEmailID = nil } },
                searchText: modelVM.searchText,
                positionOffset: modelVM.listPositionOffset,
                listTotal: modelVM.displayedEmailCount,
                canPageForward: modelVM.canPageAfterWindow,
                canPageBackward: modelVM.canPageBeforeWindow,
                loadAdjacentPage: { forward in await modelVM.loadAdjacentPage(forward: forward) }
            )
            .id(email.id)

            if appState.dockedBottomPanel != nil && modelVM.isParsed {
                dockedBottomPanelView
            }
        }
    }

    #endif

    // MARK: - Forensic Mode Banner
    private var forensicModeBanner: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: "shield.checkered")
                .font(.footnote)
                .fontWeight(.semibold)
                .foregroundColor(.white)
            Text("FORENSIC MODE")
                .font(.system(.caption, design: .rounded))
                .fontWeight(.bold)
                .foregroundColor(.white)
                .tracking(1)

            if !forensicManager.caseNumber.isEmpty {
                Text("Case: \(forensicManager.caseNumber)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.15))
                    .cornerRadius(4)
            }

            if !forensicManager.examinerName.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "person.fill")
                        .scaledFont(size: 9)
                    Text(forensicManager.examinerName)
                        .font(.caption)
                        .fontWeight(.medium)
                }
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.white.opacity(0.15))
                .cornerRadius(4)
            }

            Spacer()

            if !reviewBatchManager.batches.isEmpty {
                let reviewed = reviewBatchManager.batches.reduce(0) { $0 + $1.reviewedIDs.count }
                let total = reviewBatchManager.batches.reduce(0) { $0 + $1.emailIDs.count }
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.circle")
                        .scaledFont(size: 10)
                    Text("\(reviewed)/\(total) emails reviewed")
                        .font(.caption)
                        .fontWeight(.medium)
                }
                .foregroundColor(.white.opacity(0.85))
                .help("Review progress: \(reviewed) of \(total) emails in review batches have been examined")
            }

            let taggedCount = forensicManager.evidenceTags.values.filter { $0 != .none }.count
            if taggedCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "tag.fill")
                        .scaledFont(size: 9)
                    Text("\(taggedCount) evidence-tagged")
                        .font(.caption)
                        .fontWeight(.medium)
                }
                .foregroundColor(.white.opacity(0.85))
                .help("Emails coded with evidence tags (relevant, privileged, flagged, suspicious, etc.)")
            }

            if !forensicManager.sourceFileHashes.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption)
                    Text("\(forensicManager.sourceFileHashes.count) source \(forensicManager.sourceFileHashes.count == 1 ? "file" : "files") hash-verified")
                        .font(.caption)
                        .fontWeight(.medium)
                }
                .foregroundColor(.white.opacity(0.85))
                .help("Imported source files with verified SHA-256 integrity hashes for chain of custody")
            }

            HStack(spacing: 3) {
                Image(systemName: "list.clipboard")
                    .scaledFont(size: 9)
                Text("\(forensicManager.auditLog.count) audit trail \(forensicManager.auditLog.count == 1 ? "action" : "actions")")
                    .font(.caption)
                    .fontWeight(.medium)
            }
            .foregroundColor(.white.opacity(0.7))
            .help("Every action (imports, tags, annotations, exports) is logged with timestamps for legal defensibility")
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.xxSmall)
        .background(
            LinearGradient(colors: [Color.orange.opacity(0.9), Color.red.opacity(0.7)], startPoint: .leading, endPoint: .trailing)
        )
        .adaptiveToolbarBackground()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Forensic mode active. \(forensicManager.caseNumber.isEmpty ? "" : "Case \(forensicManager.caseNumber).") \(forensicManager.sourceFileHashes.count) source files hash-verified. \(forensicManager.auditLog.count) audit trail actions logged.")
    }

    // MARK: - Batch Operations (Multi-Select)
    private var batchOperationsView: some View {
        let selectedEmails = modelVM.visibleEmails.filter { selectedEmailIDs.contains($0.id) }
        let attachmentCount = selectedEmails.reduce(0) { $0 + $1.attachments.count }
        return VStack(spacing: Spacing.large) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.largeTitle)
                .adaptiveIconGradient(colors: [AppColors.primary, AppColors.primary.opacity(0.6)])

            // WIN-02: the selection's own count — rows scrolled out of the loaded window stay selected.
            Text("\(selectedEmailIDs.count) emails selected")
                .font(Typography.title2)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: Spacing.small) {
                Button {
                    // WIN-02: the whole selection, the rows no longer loaded fetched from the archive.
                    let ids = selectedEmailIDs
                    Task { @MainActor in exportSelectedEmails(await modelVM.emails(for: ids)) }
                } label: {
                    Label("Export Selected as EML", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: 260)
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityHint("Export selected emails as .eml files")

                if attachmentCount > 0 {
                    Button {
                        let ids = selectedEmailIDs
                        Task { @MainActor in downloadAttachmentsFromEmails(await modelVM.emails(for: ids)) }
                    } label: {
                        Label("Download \(attachmentCount) Attachments", systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: 260)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityHint("Save all attachments from selected emails")
                }

                Button {
                    let ids = selectedEmailIDs
                    Task { @MainActor in
                        let subjects = await modelVM.emails(for: ids).compactMap { $0.headers["Subject"] }.joined(separator: "\n")
                        PlatformClipboard.copyString(subjects)
                    }
                } label: {
                    Label("Copy Subjects", systemImage: "doc.on.doc")
                        .frame(maxWidth: 260)
                }
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityHint("Copy subject lines to clipboard")

                if showAdvancedFeatures && forensicManager.isEnabled {
                    Menu {
                        ForEach(ForensicManager.EvidenceTag.allCases, id: \.self) { tag in
                            Button {
                                forensicManager.bulkTag(selectedEmailIDs, as: tag)
                            } label: {
                                Label(tag.rawValue, systemImage: tag.icon)
                            }
                        }
                    } label: {
                        Label("Bulk Evidence Tag", systemImage: "shield.checkered")
                            .frame(maxWidth: 260)
                    }
                    #if os(macOS)
                    .menuStyle(.borderedButton)
                    #endif
                }

                Button {
                    selectedEmailIDs.removeAll()
                } label: {
                    Label("Clear Selection", systemImage: "xmark.circle")
                        .frame(maxWidth: 260)
                }
                .buttonStyle(CompactSecondaryButtonStyle())
            }
            .adaptiveCard(cornerRadius: CornerRadius.large)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func exportSelectedEmails(_ emails: [MBOXParser.RawEmail]) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Select a folder to save exported emails"
        panel.prompt = "Save"

        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        #else
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("export_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        #endif
        let vm = viewModel
        // CAP-02: the one access policy decides the cap (Free 500, a lapsed
        // plan uncapped for .eml, paid uncapped) — not a private constant.
        let exportLimit = exportCap(for: .emlFiles)
        let limitedEmails = exportLimit.map { Array(emails.prefix($0)) } ?? emails
        Task.detached(priority: .userInitiated) {
            var usedNames = Set<String>()
            var exportedCount = 0
            // T4: one source-verification ledger per export operation.
            let sourceLedger = SourceVerificationLedger()
            var failedCount = 0
            var failedSubjects: [String] = []
            for (index, email) in limitedEmails.enumerated() {
                let rawSubject = email.headers["Subject"] ?? "(no-subject)"
                let safeSubject = rawSubject
                    .replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: [.regularExpression])
                    .trimmingCharacters(in: .whitespaces)
                    .prefix(60)
                var filename = "\(index + 1)_\(safeSubject).eml"
                var counter = 1
                while usedNames.contains(filename) {
                    filename = "\(index + 1)_\(safeSubject)_\(counter).eml"
                    counter += 1
                }
                usedNames.insert(filename)
                let fileURL = folderURL.appendingPathComponent(filename)
                do {
                    // F05: a located message streams from its source; one
                    // with neither content nor a reachable source is a
                    // failure, never a headers-only stub.
                    if email.rawSource.isEmpty {
                        guard let locator = RawMessageFile.locator(for: email) else {
                            throw RawMessageError.contentUnavailable(subject: rawSubject, reason: String(localized: "no stored content and no reachable original file"))
                        }
                        try RawMessageFile.write(located: locator, to: fileURL, verifying: sourceLedger)
                    } else {
                        let emlContent = vm.exportEmailAsEML(email)
                        try FileUtils.writeData(Data(emlContent.utf8), to: fileURL.path)
                    }
                    exportedCount += 1
                } catch {
                    failedCount += 1
                    failedSubjects.append(String(rawSubject.prefix(40)))
                    FileUtilsAudit.logError(error, context: "EML Export", path: fileURL.path)
                }
            }
            let finalExported = exportedCount
            let finalFailed = failedCount
            let finalFailedSubjects = failedSubjects
            let totalSelected = emails.count
            await MainActor.run {
                if exportLimit != nil && totalSelected > finalExported {
                    vm.statusMessage = "Exported \(finalExported) of \(totalSelected) emails (free limit). Upgrade for unlimited."
                    vm.statusColor = .orange
                    self.storeManager.showPaywall = true
                } else if finalFailed > 0 {
                    let failedHint = finalFailedSubjects.prefix(3).joined(separator: ", ")
                    let moreHint = finalFailed > 3 ? " and \(finalFailed - 3) more" : ""
                    vm.statusMessage = "Exported \(finalExported) emails. \(finalFailed) failed: \(failedHint)\(moreHint)"
                    vm.statusColor = .orange
                } else {
                    vm.statusMessage = "Exported \(finalExported) emails to \(folderURL.lastPathComponent)."
                    vm.statusColor = .green
                }
                #if os(iOS)
                if finalExported > 0 {
                    self.iOSShareFile(at: folderURL)
                }
                #endif
            }
        }
    }

    private func downloadAttachmentsFromEmails(_ emails: [MBOXParser.RawEmail]) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save All"

        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        #else
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("attachments_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        #endif
        var usedNames = Set<String>()
        var savedCount = 0
        var failedCount = 0
        for email in emails {
            for att in email.attachments {
                guard let sourceURL = att.fileURL else { continue }
                var filename = att.filename
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "\\", with: "_")
                    .replacingOccurrences(of: "..", with: "_")
                var counter = 1
                while usedNames.contains(filename) {
                    let name = (att.filename as NSString).deletingPathExtension
                    let ext = (att.filename as NSString).pathExtension
                    filename = ext.isEmpty ? "\(name)_\(counter)" : "\(name)_\(counter).\(ext)"
                    counter += 1
                }
                usedNames.insert(filename)
                do {
                    try FileUtils.copyFile(from: sourceURL, to: folderURL.appendingPathComponent(filename))
                    savedCount += 1
                } catch {
                    failedCount += 1
                }
            }
        }
        if failedCount > 0 {
            viewModel.statusMessage = "Saved \(savedCount) attachments. \(failedCount) failed."
            viewModel.statusColor = .orange
        } else if savedCount > 0 {
            viewModel.statusMessage = "Saved \(savedCount) attachments to \(folderURL.lastPathComponent)."
            viewModel.statusColor = .green
        }
        #if os(iOS)
        if savedCount > 0 {
            iOSShareFile(at: folderURL)
        }
        #endif
    }

    // Inside leftSidebar view:

    private var newImportButton: some View {
        Button {
            askToClearArchive()
        } label: {
            Label("New Import", systemImage: "house")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactSecondaryButtonStyle())
        .help("Start over with a different archive — clears the current view and opens the import picker")
        .accessibilityLabel("Start new import")
        .accessibilityHint("Go back to the welcome screen to import a different archive")
    }

    private var addFilesButton: some View {
        Button {
            openPanelFallback()
        } label: {
            Label("Add Files", systemImage: "plus")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactSecondaryButtonStyle())
        .help("Import more .mbox/.eml files INTO the current archive — duplicates are detected and skipped")
        .accessibilityLabel("Add more email files")
    }

    private var minReplyCountLabel: some View {
        HStack(spacing: Spacing.xSmall) {
            Text("Min Reply Count")
                .font(Typography.caption1)
                .fontWeight(.semibold)
                .fixedSize()
            HelpDot(text: "Only show emails from senders with at least this many messages in the archive. 0 shows everyone; raise it to focus on people you actually correspond with. Type a number or use the arrows.")
        }
    }

    private var minReplyCountControls: some View {
        HStack(spacing: Spacing.xSmall) {
            TextField("0", value: Binding(
                get: { modelVM.minReplyCount },
                set: { modelVM.minReplyCount = max(0, $0) }
            ), format: .number)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.center)
            .frame(width: 44)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
            .accessibilityLabel("Minimum reply count: \(modelVM.minReplyCount)")
            Stepper(value: $modelVM.minReplyCount, in: 0...max(0, modelVM.maxReplyCount), step: 1) {
                EmptyView()
            }
            .labelsHidden()
            .accessibilityLabel("Adjust minimum reply count")
            .accessibilityHint("Filter senders by minimum number of messages")
        }
        .fixedSize()
    }

    private var leftSidebar: some View { sidebar(actionsPinnedByHost: false) }

    /// The sidebar for a host that scrolls it as a whole (the iPad's filters
    /// pane, the iPhone's Filters sheet). Apply / Clear / Export Emails are
    /// pinned at the bottom of the host's scroll view instead of sitting at
    /// the end of its content — gate 1 walk 2026-11-18 (iPad): they were
    /// below the fold until the person scrolled past every filter and folder.
    ///
    /// Gate 1 third follow-up 2026-11-18: the bar sits under the scroll view,
    /// not over it. As a bottom safe-area inset it did not inset the content
    /// in the iPhone's Filters sheet, so the last source folders stayed under
    /// the bar however far it was scrolled.
    private func scrollingSidebar(horizontalPadding: CGFloat, topPadding: CGFloat = 0) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                sidebar(actionsPinnedByHost: true)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, topPadding)
                    .padding(.bottom, Spacing.small)
            }
            // Choosing a place re-pages the list, and the From / To / Labels
            // lists above the places change length with it. For a moment the
            // sidebar keeps its bottom edge, so the row just tapped stays under
            // the finger (it jumped, to the top when it got shorter).
            .modifier(SidebarPlaceAnchor(keepPlacesInView: sidebarPlaceJustChosen))
            if modelVM.isParsed {
                VStack(spacing: 0) {
                    Divider()
                    stickyFilterButtons
                        .padding(.horizontal, horizontalPadding)
                }
                .background(.bar)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sidebar.pinnedActions")
            }
        }
        .onChange(of: sidebarPlace) { _, _ in noteSidebarPlaceChosen() }
    }

    /// Where the list is: the folder bucket, the Trash, the source folder.
    private var sidebarPlace: [String] {
        [selectedFolder ?? "", modelVM.reviewStateFilter == .trashed ? "trash" : "", modelVM.selectedSourceFolder.map { String($0.id) } ?? ""]
    }

    private func noteSidebarPlaceChosen() {
        sidebarPlaceJustChosen = true
        sidebarPlaceAnchorReset?.cancel()
        sidebarPlaceAnchorReset = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            sidebarPlaceJustChosen = false
        }
    }

    /// `actionsPinnedByHost`: the host draws Apply / Clear / Export itself,
    /// pinned (`scrollingSidebar`); otherwise they follow the filters' own
    /// scroll view (the Mac's fixed-height column).
    private func sidebar(actionsPinnedByHost: Bool) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                if !modelVM.isParsed && viewModel.loadingProgress == 0 {
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: "envelope.badge.shield.half.filled")
                            .font(.title2)
                            .adaptiveIconGradient(colors: [personaManager.selectedPersona.accentColor, personaManager.selectedPersona.accentColor.opacity(0.5)])
                        VStack(alignment: .leading, spacing: 0) {
                            Text("mailin")
                                .font(.system(.headline, design: .rounded))
                                .fontWeight(.bold)
                            // The use mode, named as one — "Personal Use" alone read as a plan name
                            // beside the plan badge (iPad QA 2026-11-15).
                            Text("Workspace: \(personaManager.selectedPersona.displayName)")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .foregroundColor(personaManager.selectedPersona.accentColor)
                        }
                    }

                    VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                        Text("Your Email Address (optional)")
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.secondary)
                        TextField("Auto-detects from archive if left blank", text: $viewModel.senderEmail)
                            .textFieldStyle(.roundedBorder)
                            .disabled(modelVM.isParsed || modelVM.isParsing)
                            .help("Optional. Helps identify sent vs received emails. If left blank, mailin will auto-detect the most common sender from your archive.")
                            .accessibilityLabel("Your email address, optional")
                            .accessibilityHint("Leave blank to auto-detect from archive, or enter your email to identify sent vs received")
                    }

                    Button {
                        openPanelFallback()
                    } label: {
                        Label("Open Email Archive", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(modelVM.isParsing)
                    .help("Supports .mbox, .eml, .emlx, .msg, .pst, .ost, .nsf, and .zip files from Gmail, Thunderbird, Apple Mail, Outlook, Lotus Notes, and other email clients")
                    .accessibilityLabel("Open email archive")
                    .accessibilityHint("Select mbox, eml, or zip files from Gmail Takeout, Thunderbird, Apple Mail, or other email clients")

                    #if os(macOS)
                    HStack(spacing: Spacing.xSmall) {
                        Button {
                            viewModel.scanForThunderbirdProfiles()
                            if !viewModel.thunderbirdProfiles.isEmpty {
                                parseFailed = false
                                // Through the SAME funnel as every other
                                // import. This used to call
                                // `viewModel.importThunderbirdProfile`, which
                                // went straight to `parseSelectedFiles` and so
                                // skipped `beginImport` — meaning a user who
                                // had switched on the pre-import sheet did not
                                // get it here, and a Thunderbird import never
                                // appeared in the import queue at all. Two
                                // entry points, different behaviour, and the
                                // capability descriptions drew no distinction.
                                handleMultipleFiles(viewModel.thunderbirdProfiles)
                            }
                        } label: {
                            Label("Thunderbird", systemImage: "bird")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryButtonStyle())
                        .disabled(modelVM.isParsing)
                        .help("Auto-detect and import from Thunderbird profiles")

                        Button {
                            viewModel.scanForAppleMailBoxes()
                            if !viewModel.appleMailBoxes.isEmpty {
                                handleMultipleFiles(viewModel.appleMailBoxes)
                            }
                        } label: {
                            Label("Apple Mail", systemImage: "envelope")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryButtonStyle())
                        .disabled(modelVM.isParsing)
                        .help("Auto-detect and import from Apple Mail")
                    }
                    #endif

                    #if os(iOS)
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Browse Files", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactSecondaryButtonStyle())
                    .disabled(modelVM.isParsing)
                    #endif
                }

                Toggle(isOn: $removeDuplicates) {
                    Label("Auto-Remove on Import", systemImage: "doc.on.doc")
                        .font(Typography.caption1)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Skip emails whose Message-ID is already in the archive during imports. OFF keeps every copy (forensic preserve-all) — overlapping imports will then double those emails. Use Find Duplicates Now to clean up.")

                if modelVM.isParsed {
                    Button {
                        if storeManager.requirePremium() {
                            appState.showDuplicateManager = true
                        }
                    } label: {
                        Label("Find Duplicates Now", systemImage: "doc.on.doc.fill")
                            .font(Typography.caption1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactSecondaryButtonStyle())
                    .help("Scan the currently loaded archive for duplicate emails and review/remove them.")
                }

                if modelVM.isParsed {
                    // Side by side when they fit; stacked in a narrow sidebar instead of
                    // breaking "New Im- / port" (iPad QA 2026-11-15).
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Spacing.xSmall) {
                            newImportButton
                            addFilesButton
                        }
                        VStack(spacing: Spacing.xxSmall) {
                            newImportButton
                            addFilesButton
                        }
                    }

                    // The archive total behind the list (unscoped), not the launch-time count — that
                    // one is already limited to 500 on Free, so the box never appeared.
                    if !storeManager.isPremium, let archiveTotal = modelVM.accessLimitedTotal {
                        Button {
                            storeManager.showPaywall = true
                        } label: {
                            let remaining = archiveTotal - StoreManager.freeEmailLimit
                            HStack(spacing: Spacing.xSmall) {
                                Image(systemName: "lock.fill")
                                    .foregroundColor(.readableOrange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Free limit: \(StoreManager.freeEmailLimit) emails")
                                        .font(Typography.caption1)
                                        .fontWeight(.semibold)
                                    Text("\(remaining) more email\(remaining == 1 ? "" : "s") with Personal or Professional")
                                        .font(Typography.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "crown.fill")
                                    .foregroundColor(.readableOrange)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Spacing.xSmall)
                            .padding(.horizontal, Spacing.small)
                            .background(Color.orange.opacity(0.12))
                            .cornerRadius(CornerRadius.medium)
                        }
                        .buttonStyle(.plain)
                    }

                    // A narrow sidebar (iPad portrait, larger text) puts the label above the
                    // controls instead of squeezing it to "Min Re…" (iPad QA 2026-11-15).
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Spacing.xSmall) {
                            minReplyCountLabel
                            Spacer(minLength: Spacing.xSmall)
                            minReplyCountControls
                        }
                        VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                            minReplyCountLabel
                            minReplyCountControls
                        }
                    }
                    .help("Hide emails from senders you've replied to fewer than this many times — 0 shows everyone; raise it to focus on people you actually correspond with")

                    if personaManager.showSection(.summary) || personaManager.showSection(.dateRange) {
                        summarySection
                            .padding(.bottom, Spacing.xxSmall)
                    }
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.top, Spacing.small)
            .background(AppColors.backgroundPrimary)
            .zIndex(1)

            if modelVM.isParsed {
                // Gate 1 third follow-up 2026-11-18 (iPad): a host that scrolls the
                // sidebar as a whole (scrollingSidebar) scrolls these rows in its own
                // scroll view, which ends at the pinned bar. A second scroll view in it
                // ran under the bar. The Mac column keeps its own.
                if actionsPinnedByHost {
                    VStack { sidebarListsAndPlaces }
                } else {
                    ScrollView { sidebarListsAndPlaces }
                }
                if !actionsPinnedByHost {
                    stickyFilterButtons
                }
            }
        }
        #if os(macOS)
        .frame(
            minWidth: sizeClass == .compact ? 220 : 260,
            idealWidth: sizeClass == .expanded ? 320 : 280,
            maxWidth: sizeClass == .compact ? 280 : 360
        )
        #endif
    }

    /// The filters, the folder buckets, the source folders and the Trash.
    @ViewBuilder
    private var sidebarListsAndPlaces: some View {
                    filterSection
                        .padding(.horizontal, Spacing.xSmall)

                    if modelVM.isParsed {
                        Divider().padding(.horizontal, Spacing.xSmall)
                        // Part G7: self-loading — archive total from the store
                        // count, buckets over a bounded working set.
                        FolderTreeView(selectedFolder: $selectedFolder,
                                       otherPlaceShown: modelVM.reviewStateFilter == .trashed || modelVM.selectedSourceFolder != nil,
                                       onChoosePlace: {
                                           // Gate 1 follow-up 2026-11-18: one place at a time —
                                           // a folder bucket replaces a source folder (and the Trash).
                                           modelVM.leaveTrashForSidebarPlace()
                                           modelVM.selectedSourceFolder = nil
                                       })
                            .padding(.horizontal, Spacing.xSmall)
                            .onChange(of: selectedFolder) { _, newFolder in
                                // The source folder is cleared where a place is chosen
                                // (above); clearing it here also undid a source folder
                                // that had just replaced Received.
                                modelVM.searchText = newFolder ?? ""
                            }
                        // IPAD-02 / IPAD-05: every source folder (empty and
                        // nested ones too) and the Trash — on iPad, iPhone
                        // (Filters sheet) and the Mac's Advanced list alike.
                        SourceFolderSection(model: modelVM, onChoosePlace: { selectedFolder = nil })
                            .padding(.horizontal, Spacing.xSmall)
                            .padding(.top, Spacing.xSmall)
                    }
    }

    // Email Action Bar (Compose / Fetch / Cloud / Reply / Reply All /
    // Forward) was removed in v2 — mailin is strictly offline by design.
    // Live-mail features now live in the separate `maxmailin` repo.

    // MARK: - Detail Placeholder with Tools

    private var compactToolsStrip: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                Button {
                    withAnimation { selectedEmailIDs = [] }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "xmark")
                            .scaledFont(size: 10, weight: .bold)
                        Text("Close")
                            .scaledFont(size: 11, weight: .medium)
                    }
                    .foregroundColor(AppColors.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(AppColors.secondary.opacity(0.1))
                    .cornerRadius(CornerRadius.small)
                }
                .buttonStyle(.plain)
                .padding(.leading, Spacing.small)

                Divider()
                    .frame(height: 20)
                    .padding(.horizontal, 6)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.xSmall) {
                        // §3.3 R1: AI icon only when Page 2 is on.
                        if modules.isEnabled(.aiInsights) {
                            compactToolIcon("sparkles", color: .purple, label: String(localized: "AI Assistant")) { appState.showAIAssistant = true }
                        }
                        if modules.isEnabled(.aiInsights) {
                            compactToolIcon("chart.bar", color: .blue, label: String(localized: "Analytics")) { appState.showAnalytics = true }
                        }
                        if modules.isEnabled(.aiInsights) {
                            compactToolIcon("circle.grid.3x3", color: .teal, label: String(localized: "Topic Clusters")) {
                                withAnimation { appState.dockedBottomPanel = appState.dockedBottomPanel == .topics ? .subjects : .topics }
                            }
                        }
                        compactToolIcon("list.bullet.rectangle.portrait", color: .orange, label: String(localized: "Subjects")) {
                            withAnimation { appState.dockedBottomPanel = .subjects }
                        }
                        compactToolIcon("doc.on.doc", color: .indigo, label: String(localized: "Duplicates")) { if storeManager.requirePremium() { appState.showDuplicateManager = true } }
                        if isForensicPersona && modules.isEnabled(.aiInsights) {
                            compactToolIcon("brain", color: .pink, label: String(localized: "Predictive Coding")) { appState.showPredictiveCoding = true }
                        }
                        if isForensicPersona && modules.isEnabled(.professional) {
                            compactToolIcon("person.badge.key", color: .cyan, label: String(localized: "Custodians")) { appState.showCustodianPanel = true }
                            compactToolIcon("doc.text.magnifyingglass", color: .red, label: String(localized: "Investigation Report")) { appState.showInvestigationReport = true }
                            compactToolIcon("clock.arrow.circlepath", color: .orange, label: String(localized: "Audit Trail")) { appState.showAuditTrail = true }
                            compactToolIcon("exclamationmark.shield", color: .red, label: String(localized: "IOC Extractor")) { appState.showIOCExtractor = true }
                            compactToolIcon("checklist", color: .blue, label: String(localized: "E-Discovery")) { appState.showEDiscovery = true }
                        }
                        compactToolIcon("square.and.arrow.up", color: .brown, label: String(localized: "Export filtered emails as EML")) { exportFilteredEmailsAsEML() }
                    }
                    .padding(.trailing, Spacing.small)
                }
            }
            .padding(.vertical, 5)
            .background(AppColors.backgroundSecondary.opacity(0.6))
        }
    }

    /// An icon-only tool button. The label is required: without it VoiceOver
    /// read the symbol name ("square.and.arrow.up") — found by the Mac
    /// accessibility audit, 2026-10-12.
    private func compactToolIcon(_ icon: String, color: Color, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .scaledFont(size: 14)
                .foregroundColor(color)
                .frame(width: 32, height: 28)
                .background(color.opacity(0.1))
                .cornerRadius(CornerRadius.small)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private var isForensicPersona: Bool {
        let p = personaManager.selectedPersona
        return p == .forensic || p == .legal || forensicManager.isEnabled
    }

    private var detailPlaceholderWithTools: some View {
        ScrollView {
            VStack(spacing: Spacing.large) {
                Spacer(minLength: Spacing.xxLarge)

                Image(systemName: "envelope.open")
                    .scaledFont(size: 40)
                    .adaptiveIconGradient(colors: [AppColors.primary.opacity(0.4), AppColors.primary.opacity(0.15)])

                VStack(spacing: Spacing.xxSmall) {
                    Text("Select an email to preview")
                        .font(.system(.headline, design: .rounded))
                        .fontWeight(.semibold)
                        .foregroundColor(AppColors.secondary)
                    Text("Click any email in the list, or use arrow keys to navigate")
                        .font(.footnote)
                        .foregroundColor(AppColors.secondary)
                }

                if modelVM.isParsed {
                    Divider().padding(.horizontal, Spacing.xxLarge)

                    // MARK: Core Tools (always visible)
                    VStack(spacing: Spacing.medium) {
                        Text("Tools")
                            .font(Typography.headline)
                            .foregroundColor(AppColors.secondary)

                        LazyVGrid(columns: [
                            GridItem(.flexible()), GridItem(.flexible()),
                            GridItem(.flexible()), GridItem(.flexible())
                        ], spacing: Spacing.small) {
                            // §3.3 R1: AI Assistant and topic clustering are
                            // Page 2 (AI Insights) work — shown only when that
                            // page is on (owner, 2026-09-28).
                            if modules.isEnabled(.aiInsights) {
                                detailToolButton(title: String(localized: "AI Assistant"), icon: "sparkles", color: .purple) {
                                    appState.showAIAssistant = true
                                }
                            }
                            if modules.isEnabled(.aiInsights) {
                                detailToolButton(title: String(localized: "Analytics"), icon: "chart.bar", color: .blue) {
                                    appState.showAnalytics = true
                                }
                            }
                            if modules.isEnabled(.aiInsights) {
                                detailToolButton(title: String(localized: "Topics"), icon: "circle.grid.3x3", color: appState.dockedBottomPanel == .topics ? .teal.opacity(0.5) : .teal) {
                                    withAnimation { appState.dockedBottomPanel = appState.dockedBottomPanel == .topics ? .subjects : .topics }
                                }
                            }
                            detailToolButton(title: String(localized: "Subjects"), icon: "list.bullet.rectangle.portrait", color: appState.dockedBottomPanel == .subjects ? .orange.opacity(0.5) : .orange) {
                                withAnimation { appState.dockedBottomPanel = .subjects }
                            }
                            detailToolButton(title: String(localized: "Duplicates"), icon: "doc.on.doc", color: .indigo) {
                                if storeManager.requirePremium() { appState.showDuplicateManager = true }
                            }
                            detailToolButton(title: String(localized: "Replies"), icon: "arrow.turn.up.left", color: .green) {
                                appState.showReplyStats = true
                            }
                            detailToolButton(title: String(localized: "Compare"), icon: "rectangle.on.rectangle.angled", color: .cyan) {
                                appState.showArchiveComparison = true
                            }
                            // Offers the formats (like the sidebar's Export Emails) instead of starting
                            // an .eml export straight away, which on iPhone also went to the share
                            // sheet with no choice.
                            Menu {
                                filteredExportSections
                            } label: {
                                detailToolLabel(title: String(localized: "Export"), icon: "square.and.arrow.up", color: .brown)
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "Export"))
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(String(localized: "Tools"))
                        .padding(.horizontal, Spacing.xxLarge)
                    }

                    // MARK: Forensic & Investigation Tools
                    // §3.3 R1: this whole section is Professional Workflows
                    // (Page 3) and AI Insights (Page 2) work. Archive shows
                    // none of it until those pages are enabled — persona alone
                    // is no longer enough to surface another page's features.
                    if isForensicPersona && (modules.isEnabled(.professional) || modules.isEnabled(.aiInsights)) {
                        Divider().padding(.horizontal, Spacing.xxLarge)

                        VStack(spacing: Spacing.medium) {
                            HStack(spacing: Spacing.xxSmall) {
                                Image(systemName: "shield.checkered")
                                    .foregroundColor(.readableOrange)
                                Text("Forensic & Investigation")
                                    .font(Typography.headline)
                                    .foregroundColor(AppColors.secondary)
                            }

                            LazyVGrid(columns: [
                                GridItem(.flexible()), GridItem(.flexible()),
                                GridItem(.flexible()), GridItem(.flexible())
                            ], spacing: Spacing.small) {
                                detailToolButton(title: forensicManager.isEnabled ? String(localized: "Forensic ON") : String(localized: "Forensic OFF"), icon: forensicManager.isEnabled ? "shield.checkered" : "shield", color: forensicManager.isEnabled ? .orange : .gray, tip: "Toggle forensic mode — enables evidence tagging, Bates numbering, and chain of custody tracking") {
                                    forensicManager.setForensicMode(!forensicManager.isEnabled, store: storeManager)
                                }
                                detailToolButton(title: "e-Discovery", icon: "checklist", color: .blue, tip: "Manage legal discovery workflows — search, review, and produce documents for litigation") {
                                    if storeManager.requireProfessional() { appState.showEDiscovery = true }
                                }
                                detailToolButton(title: String(localized: "Chain of Custody"), icon: "link", color: .orange, tip: "Track who accessed, modified, or exported evidence and when") {
                                    if storeManager.requireProfessional() { appState.showChainOfCustody = true }
                                }
                                detailToolButton(title: String(localized: "Audit Trail"), icon: "clock.arrow.circlepath", color: .orange, tip: "View a complete log of all review actions taken on documents") {
                                    if storeManager.requireProfessional() { appState.showAuditTrail = true }
                                }
                                detailToolButton(title: String(localized: "IOC Extractor"), icon: "exclamationmark.shield", color: .red, tip: "Extract Indicators of Compromise — suspicious IPs, URLs, domains, and file hashes from emails") {
                                    if storeManager.requireProfessional() { appState.showIOCExtractor = true }
                                }
                                detailToolButton(title: String(localized: "Anomalies"), icon: "waveform.path.ecg", color: .red, tip: "Detect unusual patterns — odd sending times, frequency spikes, or behavioral changes") {
                                    if storeManager.requirePremium() { appState.showAnomalyDetection = true }
                                }
                                detailToolButton(title: String(localized: "Keyword Monitor"), icon: "text.magnifyingglass", color: .teal, tip: "Set up keyword alerts to flag emails containing specific terms") {
                                    if storeManager.requirePremium() { appState.showKeywordMonitor = true }
                                }
                                detailToolButton(title: String(localized: "Near Duplicates"), icon: "square.on.square.dashed", color: .indigo, tip: "Find emails that are almost identical — catches forwarded, replied, or slightly edited copies") {
                                    if storeManager.requirePremium() { appState.showNearDuplicates = true }
                                }
                                detailToolButton(title: String(localized: "Predictive Coding"), icon: "brain", color: .pink, tip: "AI-assisted document review — learns from your tagging to suggest relevant documents") {
                                    if storeManager.requireProfessional() { appState.showPredictiveCoding = true }
                                }
                                detailToolButton(title: String(localized: "Review Batches"), icon: "list.bullet.rectangle", color: .mint, tip: "Organize emails into review batches for systematic team review") {
                                    if storeManager.requireProfessional() { appState.showReviewBatches = true }
                                }
                                detailToolButton(title: String(localized: "Custodians"), icon: "person.badge.key", color: .cyan, tip: "Manage custodians — the people responsible for the documents under review") {
                                    if storeManager.requireProfessional() { appState.showCustodianPanel = true }
                                }
                                detailToolButton(title: String(localized: "Bates Numbers"), icon: "number", color: .purple, tip: "Assign unique tracking numbers to documents for legal reference") {
                                    if storeManager.requireProfessional() { appState.showBatesNumbering = true }
                                }
                                detailToolButton(title: String(localized: "Report Builder"), icon: "doc.text.magnifyingglass", color: .red, tip: "Generate investigation reports with findings, timelines, and evidence summaries") {
                                    if storeManager.requireProfessional() { appState.showInvestigationReport = true }
                                }
                                detailToolButton(title: String(localized: "GDPR Report"), icon: "hand.raised", color: .green, tip: "Generate data privacy compliance reports for GDPR and similar regulations") {
                                    if storeManager.requireProfessional() { appState.showGDPRReport = true }
                                }
                                detailToolButton(title: String(localized: "Redaction"), icon: "eye.slash", color: .gray, tip: "Mark sensitive information for redaction before producing documents") {
                                    if storeManager.requirePremium() { appState.showRedaction = true }
                                }
                                detailToolButton(
                                    title: storeManager.isPremium ? storeManager.effectiveTier.displayName : "Upgrade",
                                    icon: storeManager.isPremium ? "crown.fill" : "crown",
                                    color: .orange
                                ) {
                                    storeManager.showPaywall = true
                                }
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(String(localized: "Forensic & Investigation"))
                            .padding(.horizontal, Spacing.xxLarge)
                        }
                    }
                }

                // Persona selector hidden for Personal persona to keep the
                // email explorer focused. Switch personas via Settings or the
                // workspace picker on Home.
                if personaManager.selectedPersona != .personal {
                    Divider().padding(.horizontal, Spacing.xxLarge)

                    VStack(spacing: Spacing.medium) {
                        Text("Persona")
                            .font(Typography.headline)
                            .foregroundColor(AppColors.secondary)

                        LazyVGrid(columns: [
                            GridItem(.flexible()), GridItem(.flexible()),
                            GridItem(.flexible())
                        ], spacing: Spacing.small) {
                            ForEach(PersonaManager.Persona.pickableCases, id: \.self) { persona in
                                personaButton(persona)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(String(localized: "Persona"))
                        .padding(.horizontal, Spacing.xxLarge)
                    }
                }

                Divider().padding(.horizontal, Spacing.xxLarge)

                // Quick Settings
                VStack(spacing: Spacing.medium) {
                    Text("Settings")
                        .font(Typography.headline)
                        .foregroundColor(AppColors.secondary)

                    LazyVGrid(columns: [
                        GridItem(.flexible()), GridItem(.flexible()),
                        GridItem(.flexible()), GridItem(.flexible())
                    ], spacing: Spacing.small) {
                        detailToolButton(title: String(localized: "Preferences"), icon: "gearshape", color: .gray) {
                            openSettingsAction()
                        }
                        detailToolButton(title: String(localized: "What's New"), icon: "sparkles.rectangle.stack", color: .purple) {
                            appState.showWhatsNew = true
                        }
                        detailToolButton(title: String(localized: "Shortcuts"), icon: "keyboard", color: .gray) {
                            appState.showKeyboardShortcuts = true
                        }
                        detailToolButton(title: String(localized: "Commands"), icon: "terminal", color: .indigo) {
                            appState.showCommandPalette = true
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(String(localized: "Settings"))
                    .padding(.horizontal, Spacing.xxLarge)
                }

                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The unified format list over the current filter, shared by the sidebar's Export Emails,
    /// the Tools strip and the Tools menu.
    private var filteredExportSections: some View {
        UnifiedExportSections(
            scope: { filteredScope },
            emlRender: { viewModel.exportEmailAsEML($0) },
            emailCount: modelVM.displayedEmailCount,
            share: { url in
                #if os(iOS)
                iOSShareFile(at: url)
                #endif
            },
            exportPST: { appState.triggerExportPST = true },
            errorMessage: $sidebarExportError
        )
        .environmentObject(storeManager)
    }

    private func detailToolButton(title: String, icon: String, color: Color, tip: String? = nil, action: @escaping () -> Void) -> some View {
        // Owner, 2026-09-30: compact chips instead of 64-pt tiles — the
        // detail column is for the message; tools and settings are a strip.
        Button(action: action) {
            detailToolLabel(title: title, icon: icon, color: color)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(tip ?? title)
    }

    private func detailToolLabel(title: String, icon: String, color: Color) -> some View {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .scaledFont(size: 11)
                    .foregroundColor(color)
                Text(title)
                    .scaledFont(size: 10, weight: .medium)
                    .foregroundColor(AppColors.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 22)
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
            .background(color.opacity(0.06))
            .cornerRadius(CornerRadius.small)
    }

    @ViewBuilder
    private func personaButton(_ persona: PersonaManager.Persona) -> some View {
        let isSelected = personaManager.selectedPersona == persona
        Button {
            if isSelected {
                personaManager.switchPersona(to: .personal)
            } else {
                personaManager.switchPersona(to: persona)
            }
        } label: {
            VStack(spacing: Spacing.xxSmall) {
                Image(systemName: persona.icon)
                    .scaledFont(size: 22)
                    .foregroundColor(isSelected ? .white : persona.accentColor)
                Text(persona.shortLabel)
                    .scaledFont(size: 10, weight: .medium)
                    .foregroundColor(isSelected ? .white : AppColors.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Spacing.small)
            .background(isSelected ? persona.accentColor : persona.accentColor.opacity(0.06))
            .cornerRadius(CornerRadius.medium)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(persona.displayName)\(isSelected ? ", selected" : "")")
    }

    private func openSettingsAction() {
        #if os(macOS)
        openSettings()
        #else
        showIOSSettings = true
        #endif
    }

    // MARK: - Docked Bottom Panel (Topics / Subjects)
    // Part G1: docked panels stream their own bounded working set for the
    // current query — never the resident preview arrays.

    @ViewBuilder
    private var dockedBottomPanelView: some View {
        @Bindable var appState = appState
        VStack(spacing: 0) {
            dockedPanelDragHandle
            dockedPanelTabBar
            Divider()

            Group {
                switch appState.dockedBottomPanel {
                case .topics:
                    if modules.isEnabled(.aiInsights) {
                        ArchiveWorkingSetView(query: modelVM.currentArchiveQuery) { emails in
                            TopicClustersView(
                                emails: emails,
                                selectedClusterFilter: $selectedClusterFilter,
                                clusterFilterIDs: $modelVM.clusterFilterIDs
                            )
                        }
                    } else {
                        // A panel restored from a previous session while the
                        // page is off: say so instead of running NLP
                        // clustering under the Archive page.
                        VStack(spacing: Spacing.small) {
                            Image(systemName: "circle.grid.3x3")
                                .scaledFont(size: 22)
                                .foregroundColor(AppColors.secondary)
                            Text("AI Insights is off")
                                .font(Typography.callout).fontWeight(.medium)
                            Text("Topic discovery groups messages with on-device NLP and belongs to the AI Insights page. Turn the page on in Settings ▸ Modules to use it.")
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .subjects:
                    ArchiveWorkingSetView(query: modelVM.currentArchiveQuery) { emails in
                        SubjectsListView(
                            emails: emails,
                            clusterFilterIDs: $modelVM.clusterFilterIDs
                        )
                    }
                case .none:
                    EmptyView()
                }
            }
            .frame(height: max(bottomPanelHeight - 40, 100))
        }
        .background(AppColors.backgroundPrimary)
        .motionSafeTransition(.move(edge: .bottom).combined(with: .opacity))
        // Switching AI Insights off while the Topics panel is open closes it
        // (and clears any cluster filter it applied), like every other
        // AI-owned surface.
        .onChange(of: modules.isEnabled(.aiInsights)) { _, on in
            if !on, appState.dockedBottomPanel == .topics {
                withAnimation(.easeInOut(duration: 0.2)) {
                    appState.dockedBottomPanel = .subjects
                    modelVM.clusterFilterIDs = nil
                    selectedClusterFilter = nil
                    modelVM.applyFilters()
                }
            }
        }
    }

    private var dockedPanelDragHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 8)
            .contentShape(Rectangle())
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .fill(AppColors.secondary.opacity(0.3))
                    .frame(width: 36, height: 4)
            )
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        bottomPanelHeight = max(120, min(600, dragStartHeight - value.translation.height))
                    }
                    .onEnded { _ in
                        dragStartHeight = bottomPanelHeight
                    }
            )
            #if os(macOS)
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }
            #endif
    }

    private var dockedPanelTabBar: some View {
        @Bindable var appState = appState
        return HStack(spacing: 0) {
            if modules.isEnabled(.aiInsights) {
                dockedTabButton(
                    title: String(localized: "Topics"),
                    icon: "circle.grid.3x3",
                    isActive: appState.dockedBottomPanel == .topics
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) { appState.dockedBottomPanel = .topics }
                }
            }

            dockedTabButton(
                title: String(localized: "Subjects"),
                icon: "list.bullet.rectangle.portrait",
                isActive: appState.dockedBottomPanel == .subjects
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { appState.dockedBottomPanel = .subjects }
            }

            Spacer()
            // Owner, 2026-09-30: the panel is always on, so there is no close
            // button. Leaving Topics (or switching AI Insights off) returns to
            // Subjects and clears any cluster filter.
            if appState.dockedBottomPanel == .topics {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        appState.dockedBottomPanel = .subjects
                        modelVM.clusterFilterIDs = nil
                        selectedClusterFilter = nil
                        modelVM.applyFilters()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(size: 10, weight: .semibold)
                        .foregroundColor(AppColors.secondary)
                        .padding(6)
                        .background(AppColors.secondary.opacity(0.1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to Subjects")
                .padding(.trailing, Spacing.small)
            }
        }
        .padding(.leading, Spacing.small)
        .background(AppColors.backgroundSecondary)
    }

    private func dockedTabButton(title: String, icon: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .scaledFont(size: 11)
                Text(title)
                    .font(Typography.caption1)
                    .fontWeight(isActive ? .semibold : .regular)
            }
            .foregroundColor(isActive ? AppColors.primary : AppColors.secondary)
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, 6)
            .background(isActive ? AppColors.primary.opacity(0.1) : Color.clear)
            .cornerRadius(CornerRadius.small)
        }
        .buttonStyle(.plain)
    }

    /// "N Emails" and the AI-filter chip at the top of the sidebar summary.
    private var summaryCountRow: some View {
        HStack(spacing: Spacing.small) {
            // Part G3: unfiltered → store-backed archive total; filtered →
            // the visible (preview-backed) list count.
            Label("\(modelVM.displayedEmailCount) Emails", systemImage: "chart.bar.fill")
                .font(Typography.title3)
                .foregroundColor(AppColors.secondary)
                .contentTransition(.numericText())
                .adaptiveAnimation(modelVM.displayedEmailCount)
            // WIN-04: a chip or pinned filter narrows only the loaded emails.
            if modelVM.isNarrowedWithinLoaded {
                Text("of \(modelVM.loadedEmailCount) loaded")
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
            }
            if modelVM.aiPinnedIDs != nil {
                Button {
                    modelVM.aiPinnedIDs = nil
                    modelVM.applyFilters()
                } label: {
                    Label("AI Filter", systemImage: "sparkles")
                        .scaledFont(size: 11, weight: .medium)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(LinearGradient(colors: [.purple, .blue], startPoint: .leading, endPoint: .trailing)))
                    Image(systemName: "xmark.circle.fill")
                        .scaledFont(size: 12)
                        .foregroundColor(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear AI filter")
            }
        }
    }

    /// The date span of the listed emails, or nothing while there are none.
    @ViewBuilder
    private var summaryDateRange: some View {
        if let start = modelVM.filteredDateRange.0, let end = modelVM.filteredDateRange.1 {
            Text("\(formatted(start)) – \(formatted(end))")
                .font(Typography.subheadline)
                .fontWeight(.semibold)
                .foregroundColor(AppColors.info)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(Spacing.xxSmall)
        }
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
            if viewModel.duplicatesRemoved > 0 && personaManager.showSection(.summary) {
                Button {
                    showRemovedDuplicates = true
                } label: {
                    HStack(spacing: Spacing.xxSmall) {
                        Image(systemName: "doc.on.doc.fill")
                            .font(Typography.caption2)
                        Text("\(viewModel.duplicatesRemoved) duplicates removed")
                            .font(Typography.caption2)
                        Image(systemName: "chevron.right")
                            .scaledFont(size: 8, weight: .bold)
                    }
                    .foregroundColor(AppColors.info)
                }
                .buttonStyle(.plain)
                .help("View removed duplicates")
            }
            // One line when the sidebar is wide enough; otherwise the date
            // range gets its own line instead of being cut to "15 Jan 2025 – 19 J…"
            // (iPad with three panes open, 2026-10-22).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.small) {
                    summaryCountRow
                    Spacer()
                    summaryDateRange
                }
                VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                    summaryCountRow
                    summaryDateRange
                }
            }
            if personaManager.showSection(.dateRange) {
                HStack(spacing: Spacing.xSmall) {
                    ModernDateField(label: String(localized: "Start date — hide emails older than this (click for calendar)"), date: $modelVM.startDate,
                                    unboundedLabel: String(localized: "From the first email"),
                                    suggested: { modelVM.filteredDateRange.0.map { Calendar.current.startOfDay(for: $0) } ?? Calendar.current.startOfDay(for: Date()) })
                        .onChange(of: modelVM.startDate) { _, _ in modelVM.dateBoundsChanged() }
                    Text("–")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                        .accessibilityHidden(true)   // decorative; both dates are labelled
                    ModernDateField(label: String(localized: "End date — hide emails newer than this (click for calendar)"), date: $modelVM.endDate,
                                    unboundedLabel: String(localized: "To the last email"),
                                    suggested: { modelVM.filteredDateRange.1 ?? Date() })
                        .onChange(of: modelVM.endDate) { _, _ in modelVM.dateBoundsChanged() }
                    Spacer()
                }
            }
        }
    }

    private var filterSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Divider()

            // WIN-05 (deep dive 2026-11-20): these lists and their checkboxes work
            // on the loaded emails; say so whenever the list holds more.
            if modelVM.queryTotalCount > modelVM.loadedEmailCount, modelVM.loadedEmailCount > 0 {
                Label("The senders, recipients, labels and domains below come from the \(modelVM.loadedEmailCount) loaded emails, and their checkboxes filter those.",
                      systemImage: "info.circle")
                    .font(Typography.caption2)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if personaManager.showSection(.senders) {
                SidebarSectionHeader(title: String(localized: "From (Senders)"), icon: "arrow.up.forward", color: AppColors.sentEmail, helpText: String(localized: "Filter emails by sender address"))
                multiToggleList(items: modelVM.allFromEmails, selection: $modelVM.selectedFromEmails, helpVerb: "sent by")
            }

            if personaManager.showSection(.recipients) {
                SidebarSectionHeader(title: String(localized: "To (Recipients)"), icon: "arrow.down.backward", color: AppColors.receivedEmail, helpText: String(localized: "Filter emails by recipient address"))
                multiToggleList(items: modelVM.allToEmails, selection: $modelVM.selectedToEmails, helpVerb: "addressed to")
            }

            if !modelVM.allTags.isEmpty && personaManager.showSection(.labels) {
                SidebarSectionHeader(title: String(localized: "Labels"), icon: "tag", color: .purple, helpText: String(localized: "Filter emails by Gmail labels or tags"))
                multiToggleList(items: modelVM.allTags, selection: $modelVM.selectedTags, helpVerb: "labeled")
            }

            // AI-detected tags are Page 2 output; the section follows the page.
            if !modelVM.smartTagCounts.isEmpty, modules.isEnabled(.aiInsights) {
                SidebarSectionHeader(title: String(localized: "Smart Tags"), icon: "tag.fill", color: .purple, helpText: String(localized: "Filter by AI-detected category, priority, sentiment, or forensic tag"))
                VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                    ForEach(modelVM.smartTagCounts, id: \.tag) { entry in
                        Button {
                            if modelVM.selectedSmartTags.contains(entry.tag) {
                                modelVM.selectedSmartTags.remove(entry.tag)
                            } else {
                                modelVM.selectedSmartTags.insert(entry.tag)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: entry.tag.icon)
                                    .font(.caption2)
                                    .foregroundColor(entry.tag.color)
                                Text(LocalizedStringKey(entry.tag.rawValue))
                                    .font(Typography.caption1)
                                Spacer()
                                Text("\(entry.count)")
                                    .font(Typography.caption2)
                                    .foregroundColor(.secondary)
                                if modelVM.selectedSmartTags.contains(entry.tag) {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                        .foregroundColor(.purple)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Show only the \(entry.count) emails the AI tagged “\(entry.tag.rawValue)” — click again to turn off")
                        .accessibilityLabel(Text(verbatim: CountPhrase.row(entry.tag.rawValue, emails: entry.count)))
                        .accessibilityAddTraits(modelVM.selectedSmartTags.contains(entry.tag) ? .isSelected : [])
                    }
                    if !modelVM.selectedSmartTags.isEmpty {
                        Button {
                            modelVM.selectedSmartTags.removeAll()
                        } label: {
                            HStack {
                                Image(systemName: "xmark.circle")
                                    .font(.caption2)
                                Text("Clear Tag Filters")
                                    .font(Typography.caption2)
                            }
                            .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if forensicManager.isEnabled || personaManager.selectedPersona == .legal || personaManager.selectedPersona == .forensic {
                SidebarSectionHeader(title: String(localized: "Evidence Tags"), icon: "shield.checkered", color: .orange, helpText: String(localized: "Filter by forensic evidence tag"))
                VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                    Button {
                        modelVM.selectedEvidenceTag = nil
                        modelVM.applyFilters()
                    } label: {
                        HStack {
                            Text("All Emails")
                                .font(Typography.caption1)
                            Spacer()
                            if modelVM.selectedEvidenceTag == nil {
                                Image(systemName: "checkmark")
                                    .font(.caption2)
                                    .foregroundColor(.readableOrange)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show all emails")
                    .accessibilityAddTraits(modelVM.selectedEvidenceTag == nil ? .isSelected : [])

                    let tagsWithCounts = ForensicManager.EvidenceTag.allCases.filter { $0 != .none }.map { ($0, forensicManager.taggedCount(for: $0)) }
                    let hasAnyTags = tagsWithCounts.contains { $0.1 > 0 }

                    if hasAnyTags {
                        ForEach(tagsWithCounts.filter { $0.1 > 0 }, id: \.0) { tag, count in
                            Button {
                                modelVM.selectedEvidenceTag = tag
                                modelVM.applyFilters()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: tag.icon)
                                        .font(.caption2)
                                        .foregroundColor(tag.color)
                                    Text(LocalizedStringKey(tag.rawValue))
                                        .font(Typography.caption1)
                                    Spacer()
                                    Text("\(count)")
                                        .font(Typography.caption2)
                                        .foregroundColor(.secondary)
                                    if modelVM.selectedEvidenceTag == tag {
                                        Image(systemName: "checkmark")
                                            .font(.caption2)
                                            .foregroundColor(.readableOrange)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: CountPhrase.filterRow(tag.rawValue, emails: count)))
                            .accessibilityAddTraits(modelVM.selectedEvidenceTag == tag ? .isSelected : [])
                        }
                    } else {
                        Text("Right-click emails to assign evidence tags")
                            .font(Typography.caption2)
                            .foregroundColor(.secondary)
                            .padding(.vertical, Spacing.xxSmall)
                    }
                }
            }

            if !modelVM.sortedSendersByReplyCount.isEmpty && personaManager.showSection(.replyFrequency) {
                SidebarSectionHeader(title: String(localized: "Reply Frequency"), icon: "envelope.arrow.triangle.branch", color: AppColors.primary, helpText: String(localized: "Senders ranked by how often you replied to them"))
                ReplyFrequencyList(senders: modelVM.sortedSendersByReplyCount, total: modelVM.replyFrequencyTotal)
            }

            if !modelVM.allDomains.isEmpty && personaManager.showSection(.domains) {
                SidebarSectionHeader(title: String(localized: "Domains"), icon: "globe", color: .teal, helpText: String(localized: "Filter emails by sender/recipient domain"))
                multiToggleList(items: modelVM.allDomains, selection: $modelVM.selectedDomains)
            }
        }
    }

    private var stickyFilterButtons: some View {
        VStack(spacing: Spacing.xSmall) {
            HStack(spacing: Spacing.xSmall) {
                Button {
                    modelVM.applyFilters()
                } label: {
                    Label("Apply", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactPrimaryButtonStyle())
                .help("Apply the selected filters to your email list")
                .accessibilityLabel("Apply filters")

                Button {
                    modelVM.resetFilters()
                } label: {
                    Label("Clear", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactSecondaryButtonStyle())
                .help("Reset all filters and show all emails")
                .accessibilityLabel("Clear all filters")
            }

            Menu {
                // THE unified format list — identical to the list footer's
                // Export menu and the open-email export menu.
                filteredExportSections
            } label: {
                Label("Export Emails", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .help("Export filtered emails — documents, per-email files, contacts, events")
            .accessibilityLabel("Export filtered emails")
            .alert("Export Error", isPresented: Binding(
                get: { sidebarExportError != nil },
                set: { if !$0 { sidebarExportError = nil } }
            )) {
                Button("OK") { sidebarExportError = nil }
            } message: {
                Text(sidebarExportError ?? "An unknown error occurred.")
            }

            if showAdvancedFeatures && (forensicManager.isEnabled || personaManager.selectedPersona == .legal) {
                let isLegalOnly = !forensicManager.isEnabled && personaManager.selectedPersona == .legal
                let menuLabel = isLegalOnly ? "Production Export" : "Forensic Export"
                let menuIcon = isLegalOnly ? "building.columns" : "shield.checkered"
                Menu {
                    Section("Evidence") {
                        Button {
                            if storeManager.requireProfessional() { exportBulkForensicCSV() }
                        } label: {
                            Label(storeManager.isProfessional ? String(localized: "Bates CSV (numbered + hashes)") : String(localized: "Bates CSV (Pro)"), systemImage: "tablecells")
                        }
                        Button {
                            if storeManager.requireProfessional() { exportConcordanceDAT() }
                        } label: {
                            Label("Concordance Load File (.dat)", systemImage: "doc.text")
                        }
                        if !forensicManager.evidenceTags.isEmpty {
                            Button {
                                exportTaggedOnly()
                            } label: {
                                Label("Export Tagged Emails Only", systemImage: "checkmark.seal")
                            }
                        }
                    }
                    Section("Team handoff") {
                        Button {
                            if storeManager.requireProfessional() { exportCaseBundle() }
                        } label: {
                            Label("Sealed Case Bundle (.mailincase)", systemImage: "shippingbox")
                        }
                        Button {
                            if storeManager.requireProfessional() { importCaseBundle() }
                        } label: {
                            Label("Open a Case Bundle…", systemImage: "square.and.arrow.down.on.square")
                        }
                    }
                    if forensicManager.isEnabled {
                        Section("Integrity") {
                            Button {
                                if storeManager.requireProfessional() { exportHashManifest() }
                            } label: {
                                Label("Hash Manifest (CSV)", systemImage: "number.square")
                            }
                            Button {
                                if storeManager.requireProfessional() { verifyAllEmailIntegrity() }
                            } label: {
                                Label("Verify All Email Integrity", systemImage: "checkmark.shield")
                            }
                        }
                    }
                    Section("Reports") {
                        if forensicManager.isEnabled {
                            Button {
                                if storeManager.requireProfessional() { exportAuditLog() }
                            } label: {
                                Label(storeManager.isProfessional ? String(localized: "Audit Log (tamper-evident)") : String(localized: "Audit Log (Pro)"), systemImage: "list.bullet.rectangle")
                            }
                        }
                        Button {
                            exportPrivilegeLog()
                        } label: {
                            Label("Privilege Log", systemImage: "building.columns.fill")
                        }
                        Button {
                            appState.showInvestigationReport = true
                        } label: {
                            Label("Investigation Report (PDF)", systemImage: "doc.text.magnifyingglass")
                        }
                        Button {
                            appState.showCustodianPanel = true
                        } label: {
                            Label("Custodian Manager", systemImage: "person.badge.shield.checkmark")
                        }
                        Button {
                            if storeManager.requireProfessional() {
                                appState.showReviewBatches = true
                            }
                        } label: {
                            Label(storeManager.isProfessional ? String(localized: "Review Batches") : String(localized: "Review Batches (Pro)"), systemImage: "rectangle.stack.badge.play")
                        }
                    }
                    Section("Review Sharing") {
                        Button {
                            if storeManager.requireProfessional() { exportReviewState() }
                        } label: {
                            Label(storeManager.isProfessional ? String(localized: "Export Review State") : String(localized: "Export Review State (Pro)"), systemImage: "square.and.arrow.up.on.square")
                        }
                        Button {
                            if storeManager.requireProfessional() { importReviewState() }
                        } label: {
                            Label(storeManager.isProfessional ? String(localized: "Import Review State") : String(localized: "Import Review State (Pro)"), systemImage: "square.and.arrow.down.on.square")
                        }
                    }
                } label: {
                    Label(menuLabel, systemImage: menuIcon)
                        .frame(maxWidth: .infinity)
                }
                #if os(macOS)
                .menuStyle(.borderedButton)
                #endif
                .controlSize(.small)
                .help(isLegalOnly ? String(localized: "Export production sets: Bates-numbered CSV, Concordance load files, and tagged documents") : String(localized: "Export forensic data: CSV with Bates numbers and hashes, Concordance load files, or the tamper-evident audit log"))
                .accessibilityLabel(isLegalOnly ? String(localized: "Production export options") : String(localized: "Forensic export options"))
            }
        }
        .padding(.vertical, Spacing.small)
        .padding(.horizontal, Spacing.xSmall)
        .adaptiveToolbarBackground()
    }

    @ViewBuilder
    private var detailContentView: some View {
        @Bindable var appState = appState
        if !modelVM.showParsedList {
            WelcomeHubView(onOpenArchive: { openPanelFallback() }, onBrowseFiles: { openPanelFallback() })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selectedEmailIDs.count == 1,
                  let selectedID = selectedEmailIDs.first {
            if let email = modelVM.visibleEmails.first(where: { $0.id == selectedID }) {
                EmailDetailView(
                    email: email,
                    orderedIDs: modelVM.visibleOrderedIDs,
                    onNavigate: { newID in selectedEmailIDs = [newID] },
                    onClose: { withAnimation { selectedEmailIDs = [] } },
                    searchText: modelVM.searchText,
                    positionOffset: modelVM.listPositionOffset,
                    listTotal: modelVM.displayedEmailCount,
                    canPageForward: modelVM.canPageAfterWindow,
                    canPageBackward: modelVM.canPageBeforeWindow,
                    loadAdjacentPage: { forward in await modelVM.loadAdjacentPage(forward: forward) }
                )
                .id(selectedID)
                .onAppear { modelVM.markRead(selectedID) }
                compactToolsStrip
            }
        } else if selectedEmailIDs.count == 2 {
            let pair = Array(selectedEmailIDs)
            let emailA = pair.count > 0 ? modelVM.visibleEmails.first(where: { $0.id == pair[0] }) : nil
            let emailB = pair.count > 1 ? modelVM.visibleEmails.first(where: { $0.id == pair[1] }) : nil
            if let a = emailA, let b = emailB {
                VStack(spacing: 0) {
                    HStack {
                        Text("Comparing 2 emails")
                            .font(Typography.headline)
                        Spacer()
                        Button("Show Batch Actions") {
                            appState.showBatchOperations = true
                        }
                        .buttonStyle(CompactSecondaryButtonStyle())
                    }
                    .padding(Spacing.small)
                    EmailComparisonView(emailA: a, emailB: b)
                }
            } else {
                batchOperationsView
            }
        } else if selectedEmailIDs.count > 1 {
            batchOperationsView
        } else {
            detailPlaceholderWithTools
        }
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: sizeClass == .compact ? Spacing.small : Spacing.large) {
            Spacer()

            PlatformApp.appIconImage
                .resizable()
                .scaledToFit()
                .frame(width: sizeClass == .compact ? 64 : 96, height: sizeClass == .compact ? 64 : 96)
                .shadow(color: .black.opacity(0.12), radius: Shadows.large.radius, y: Shadows.large.y)

            VStack(spacing: Spacing.xSmall) {
                Text(personaManager.config.welcomeTitle)
                    .font(.system(sizeClass == .compact ? .title3 : .title, design: .rounded))
                    .fontWeight(.bold)

                Text(personaManager.config.emptyStateMessage)
                    .font(sizeClass == .compact ? Typography.callout : Typography.body)
                    .foregroundColor(AppColors.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            VStack(alignment: .leading, spacing: sizeClass == .compact ? Spacing.xSmall : Spacing.medium) {
                Text("Get Started")
                    .font(Typography.headline)
                    .foregroundColor(AppColors.primary)

                onboardingStep(number: "1", icon: "folder.badge.plus", title: String(localized: "Import an archive"), subtitle: sizeClass == .compact ? nil : "Open .mbox, .eml, or .zip files from Gmail Takeout, Thunderbird, Apple Mail, Outlook, Postbox, and more")
                onboardingStep(number: "2", icon: "at", title: String(localized: "Enter your email (optional)"), subtitle: sizeClass == .compact ? nil : "Helps identify sent vs received. Leave blank and mailin will auto-detect from your archive.")
                onboardingStep(number: "3", icon: "line.3.horizontal.decrease.circle", title: personaStep3Title, subtitle: sizeClass == .compact ? nil : personaStep3Subtitle)
                onboardingStep(number: "4", icon: personaStep4Icon, title: personaStep4Title, subtitle: sizeClass == .compact ? nil : personaStep4Subtitle)
            }
            .padding(sizeClass == .compact ? Spacing.medium : Spacing.large)
            .adaptiveGlass(in: .rect(cornerRadius: CornerRadius.large))

            TipView(ImportEmailsTip(), arrowEdge: .top)
                .padding(.horizontal, Spacing.large)

            if sizeClass != .compact {
                VStack(spacing: Spacing.small) {
                    HStack(spacing: Spacing.large) {
                        ForEach(personaFeatureBadges, id: \.text) { badge in
                            FeatureBadge(icon: badge.icon, text: badge.text, color: badge.color)
                        }
                    }

                    Text(personaPrivacyNote)
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            HStack(spacing: Spacing.xSmall) {
                Image(systemName: "keyboard")
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                Text("Tip: Use")
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                Text("\u{2318}O")
                    .font(Typography.monoSmall)
                    .fontWeight(.semibold)
                    .padding(.horizontal, Spacing.xxSmall)
                    .padding(.vertical, 1)
                    .background(AppColors.backgroundSecondary)
                    .cornerRadius(CornerRadius.small)
                Text("to quickly open an email archive")
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
            }

            // Sample data shortcut — lets new users (and App Store reviewers)
            // experience the app without needing an external archive.
            Button {
                loadSampleData()
            } label: {
                Label("Try with Sample Data", systemImage: "wand.and.stars")
                    .font(Typography.callout)
                    .fontWeight(.medium)
                    .padding(.horizontal, Spacing.medium)
                    .padding(.vertical, Spacing.xSmall)
            }
            .buttonStyle(.bordered)
            .help("Load 25 example emails so you can explore search, tags, and analytics without importing a file.")
            .accessibilityHint("Loads 25 fictional sample emails so you can try the app right away.")

            Text("Sample data is fictional and clearly tagged. Remove anytime.")
                .font(Typography.caption2)
                .foregroundColor(AppColors.secondary)

            Spacer()
        }
        .frame(maxWidth: sizeClass == .compact ? 350 : 560)
        .adaptiveHeroBackground()
    }

    /// Part D: the AI assistant consumes scope semantics (query + selected ids)
    /// instead of corpus arrays. Maps the current legacy filter state onto the
    /// bounded archive query (text + date bounds — the fields `EmailQuery`
    /// resolves today).
    private var currentAIScope: AIAssistantScope {
        var query = EmailQuery.all
        let text = modelVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { query.text = text }
        if modelVM.startDate > .distantPast { query.afterDate = modelVM.startDate }
        if let bound = modelVM.effectiveEndBound { query.beforeDate = bound }   // DATE-02
        return AIAssistantScope(filteredQuery: query, selectedIDs: Array(selectedEmailIDs))
    }

    /// Loads bundled fictional sample emails so users can experience the app
    /// without needing an external archive. Tagged with `SampleData.sampleTag`
    /// so they can be filtered or removed later.
    private func loadSampleData() {
        // Part Q: samples are persisted into the SQLite authority + FTS like
        // any other import — no in-RAM corpus, no v1 JSON writes. `ingestEmails`
        // posts `.parsingFinished`, which re-pages the list surfaces.
        Task { @MainActor in
            await viewModel.ingestEmails(SampleData.emails(), sourceLabel: "sample data")
        }
    }

    private func onboardingStep(number: String, icon: String, title: String, subtitle: String?) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Image(systemName: icon)
                .font(Typography.callout)
                .foregroundColor(.white)
                .frame(width: 28, height: 28)
                .background(
                    LinearGradient(colors: [AppColors.primary, AppColors.primary.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.small))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                Text(title)
                    .font(Typography.callout)
                    .fontWeight(.semibold)
                if let subtitle {
                    Text(subtitle)
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number): \(title)\(subtitle.map { ". \($0)" } ?? "")")
    }

    /// `"Ann Lee" <ann@x.org>` → "Ann Lee, ann@x.org"; `<ann@x.org>` → "ann@x.org".
    /// Quotes and angle brackets read aloud as symbols (audit: "Label not
    /// human-readable", 2026-10-13).
    static func spokenAddress(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt else {
            return s.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }
        let address = String(s[s.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
        let name = String(s[..<lt]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        return name.isEmpty || name == address ? address : "\(name), \(address)"
    }

    private func multiToggleList(items: [String], selection: Binding<[String]>,
                                 helpVerb: String = "matching") -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                ForEach(items, id: \.self) { item in
                    Toggle(isOn: Binding(
                        get: { selection.wrappedValue.contains(item) },
                        set: { isOn in
                            if isOn {
                                selection.wrappedValue.append(item)
                            } else {
                                selection.wrappedValue.removeAll { $0 == item }
                            }
                            modelVM.applyFilters()
                        }
                    )) {
                        // The whole value, up to two lines, shortened in the middle
                        // only if it still does not fit (a fixed 38-character cut
                        // showed "<sarah.johnson@techcorp." at any width).
                        Text(item)
                            .font(Typography.caption1)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    .accessibilityLabel(String(localized: "Filter: \(Self.spokenAddress(item))"))
                    .help("Show only emails \(helpVerb) \(item) — check several to include all of them; searches the whole archive")
                }
            }
        }
        // iOS switch rows are taller: 90 pt showed two and a half rows, so the third looked cut off
        // by the next section. A visible scroll bar says there is more.
        #if os(iOS)
        .frame(maxHeight: 170)
        #else
        .frame(maxHeight: 90)
        #endif
        .scrollIndicators(.visible)
    }

    private var overlaySpinner: some View {
        ZStack {
            #if os(macOS)
            VisualEffectBlur(material: .underWindowBackground, blendingMode: .withinWindow)
                .edgesIgnoringSafeArea(.all)
            #else
            VisualEffectBlur()
                .edgesIgnoringSafeArea(.all)
            #endif
            VStack(spacing: Spacing.medium) {
                ProgressView(value: viewModel.loadingProgress)
                    .scaleEffect(1.6)
                    .progressViewStyle(CircularProgressViewStyle(tint: AppColors.primary))
                    .shadow(radius: Shadows.medium.radius)
                Text(viewModel.loadingText.isEmpty
                    ? (parseFailed ? "Failed to parse file." : "Parsing .mbox file…")
                    : viewModel.loadingText)
                    .foregroundColor(.primary)
                    .font(Typography.headline)
                if viewModel.loadingProgress > 0.01 && viewModel.loadingProgress < 0.99 {
                    Text("\(Int(viewModel.loadingProgress * 100))% complete")
                        .foregroundColor(AppColors.secondary)
                        .font(Typography.subheadline)
                }
                if viewModel.memoryUsageMB > 0 {
                    Text("Memory: \(String(format: "%.0f", viewModel.memoryUsageMB)) MB")
                        .font(Typography.caption1)
                        .foregroundColor(viewModel.memoryUsageMB > 2000 ? AppColors.warning : AppColors.secondary)
                }
                if viewModel.isImportRunning {
                    Button(role: .cancel) {
                        viewModel.cancelImport()
                    } label: {
                        Text("Cancel import")
                    }
                    .help("Stops after the batch being saved. Everything saved so far is kept; import the file again to continue from there.")
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("import.progress.cancel")
                }
            }
            .padding(Spacing.xLarge)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.xLarge)
                    .fill(AppColors.backgroundPrimary.opacity(0.97))
                    .shadow(radius: Shadows.xLarge.radius)
            )
        }
        .zIndex(99)
    }

    // MARK: - Persona-Adaptive UI

    private struct BadgeInfo: Hashable {
        let icon: String
        let text: String
        let color: Color

        func hash(into hasher: inout Hasher) {
            hasher.combine(text)
        }
        static func == (lhs: BadgeInfo, rhs: BadgeInfo) -> Bool {
            lhs.text == rhs.text
        }
    }

    private var personaFeatureBadges: [BadgeInfo] {
        switch personaManager.selectedPersona {
        case .forensic:
            return [
                BadgeInfo(icon: "lock.shield.fill", text: "On-Device Only", color: .green),
                BadgeInfo(icon: "checkmark.seal.fill", text: "Tamper-Proof", color: .orange),
                BadgeInfo(icon: "doc.badge.gearshape", text: "Court-Ready", color: .blue)
            ]
        case .researcher:
            return [
                BadgeInfo(icon: "lock.shield.fill", text: "On-Device Only", color: .green),
                BadgeInfo(icon: "text.quote", text: "Cited Answers", color: .indigo),
                BadgeInfo(icon: "calendar.day.timeline.left", text: "Chronologies", color: .brown)
            ]
        case .legal:
            return [
                BadgeInfo(icon: "lock.shield.fill", text: "Privilege-Safe", color: .indigo),
                BadgeInfo(icon: "number.square", text: "Bates Numbering", color: .blue),
                BadgeInfo(icon: "doc.text.magnifyingglass", text: "Full-Text Search", color: .purple)
            ]
        case .itAdmin:
            return [
                BadgeInfo(icon: "network", text: "Header Analysis", color: .teal),
                BadgeInfo(icon: "shield.checkered", text: "Auth Verification", color: .blue),
                BadgeInfo(icon: "doc.zipper", text: "Batch Export", color: .green)
            ]
        case .journalist:
            return [
                BadgeInfo(icon: "brain.head.profile", text: "AI Analysis", color: .purple),
                BadgeInfo(icon: "chart.line.uptrend.xyaxis", text: "Pattern Discovery", color: .blue),
                BadgeInfo(icon: "lock.shield.fill", text: "Source Protection", color: .green)
            ]
        case .personal:
            return [
                BadgeInfo(icon: "gift.fill", text: "Free to Try", color: .green),
                BadgeInfo(icon: "lock.shield.fill", text: "100% Private", color: .blue),
                BadgeInfo(icon: "brain.head.profile", text: "On-Device AI", color: .purple)
            ]
        case .general:
            return [
                BadgeInfo(icon: "lock.shield.fill", text: "100% Private", color: .blue),
                BadgeInfo(icon: "brain.head.profile", text: "AI Insights", color: .purple),
                BadgeInfo(icon: "chart.bar.fill", text: "Analytics", color: .mint)
            ]
        }
    }

    private var personaPrivacyNote: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "All processing stays on this device, and forensic mode records each action to keep the chain of custody.")
        case .legal: return String(localized: "Documents never leave your device. Privilege review stays confidential.")
        case .itAdmin: return String(localized: "All header analysis happens locally. No email content is transmitted externally.")
        case .journalist: return String(localized: "Source material stays on your device. No data is shared with external servers.")
        case .researcher: return String(localized: "Your corpus stays on your device. Analysis and citations are produced locally.")
        case .personal, .general: return String(localized: "No data ever leaves your device. All analysis is performed locally.")
        }
    }

    // MARK: - Persona-Adaptive Onboarding Text

    private var personaStep3Title: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "Analyze & tag")
        case .legal: return String(localized: "Review & code")
        case .itAdmin: return String(localized: "Inspect headers")
        case .journalist: return String(localized: "Find patterns")
        case .researcher: return String(localized: "Screen & code")
        case .personal, .general: return String(localized: "Filter & explore")
        }
    }

    private var personaStep3Subtitle: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "Tag evidence, verify integrity hashes, and build your audit trail")
        case .legal: return String(localized: "Code documents for privilege, relevance, and responsiveness")
        case .itAdmin: return String(localized: "Examine MIME structure, routing headers, and authentication results")
        case .journalist: return String(localized: "Discover connections, timelines, and communication patterns")
        case .researcher: return String(localized: "Screen the corpus in or out, code passages, and keep every decision on record")
        case .personal, .general: return String(localized: "Filter by sender, recipient, date range, or reply frequency")
        }
    }

    private var personaStep4Icon: String {
        switch personaManager.selectedPersona {
        case .forensic: return "shield.checkered"
        case .legal: return "building.columns"
        case .itAdmin: return "terminal"
        case .journalist: return "sparkles"
        case .researcher: return "books.vertical"
        case .personal, .general: return "sparkles"
        }
    }

    private var personaStep4Title: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "Export evidence")
        case .legal: return String(localized: "Produce documents")
        case .itAdmin: return String(localized: "Export & diagnose")
        case .journalist: return String(localized: "Ask AI")
        case .researcher: return String(localized: "Build chronologies")
        case .personal, .general: return String(localized: "Ask AI")
        }
    }

    private var personaStep4Subtitle: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "Generate Bates-stamped PDFs, forensic reports, and Concordance load files")
        case .legal: return String(localized: "Export Bates-numbered production sets, privilege logs, and redacted copies")
        case .itAdmin: return String(localized: "Export CSV data, analyze routing, and identify authentication failures")
        case .journalist: return String(localized: "Use AI to summarize threads, find contradictions, and build timelines")
        case .researcher: return String(localized: "Build cited chronologies, compare accounts, and export the coded dataset")
        case .personal, .general: return String(localized: "Use the AI assistant to summarize, analyze sentiment, or ask questions")
        }
    }

    private static let summaryDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    private func formatted(_ date: Date) -> String {
        Self.summaryDateFormatter.string(from: date)
    }

    // MARK: - File Handling

    private func openPanelFallback() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            UTType(filenameExtension: "mbox"),
            UTType(filenameExtension: "eml"),
            UTType(filenameExtension: "emlx"),
            UTType(filenameExtension: "msg"),
            UTType(filenameExtension: "oft"),
            UTType(filenameExtension: "pst"),
            UTType(filenameExtension: "ost"),
            UTType(filenameExtension: "nsf"),
            UTType(filenameExtension: "zip"),
            UTType(filenameExtension: "gz"),
            UTType(filenameExtension: "olm"),
            UTType(filenameExtension: "tar"),
            UTType(filenameExtension: "tgz")
        ].compactMap { $0 }
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "Select email files (.mbox, .eml, .emlx, .msg, .pst, .ost, .nsf, .olm, .zip, .gz, .tar, .tgz) from any email client")

        if panel.runModal() == .OK {
            parseFailed = false
            let urls = panel.urls
            let resolvedURLs = urls   // containers (zip/gz) are opened by the import funnel itself
            if resolvedURLs.count == 1, let url = resolvedURLs.first {
                resolveAndHandleSelectedFile(url)
            } else if resolvedURLs.count > 1 {
                handleMultipleFiles(resolvedURLs)
            }
        }
        #else
        showFileImporter = true
        #endif
    }

/// A5(d): "Retry failed sources" from the import receipt. The receipt knows
/// file NAMES; the coordinator kept this run's URLs by name, so the ones
/// still readable are re-imported through the ordinary funnel. Names that no
/// longer resolve (a different launch, an ejected disk) are listed and the
/// open panel is offered — never a silent no-op.
private func retryImportSources(_ names: [String]) {
    let known = viewModel.importCoordinator.lastRunSourceURLs
    var resolved: [URL] = []
    var missing: [String] = []
    for name in names {
        if let url = known[name], FileManager.default.isReadableFile(atPath: url.path) {
            resolved.append(url)
        } else {
            missing.append(name)
        }
    }
    if !resolved.isEmpty {
        handleMultipleFiles(resolved)
    }
    if !missing.isEmpty {
        viewModel.statusMessage = "Could not reopen \(missing.joined(separator: ", ")) — choose the file(s) again to retry."
        viewModel.statusColor = .orange
        if resolved.isEmpty { openPanelFallback() }
    }
}

private func handleMultipleFiles(_ urls: [URL]) {
        // NOTE: the extension filter here is a cheap pre-filter only. The
        // CONTENT classifier is what actually decides, and the guided sheet
        // shows its verdict — which is how a PST named `.mbox` becomes
        // visible before it is parsed rather than after.
        let supported = Set(ParserFactory.allSupportedExtensions)
        let validURLs = urls.filter {
            supported.contains($0.pathExtension.lowercased()) || $0.pathExtension.isEmpty
        }
        guard !validURLs.isEmpty else {
            parseFailed = true
            return
        }
        beginImport(validURLs)
    }

    /// A3: one funnel for every import entry point. With
    /// `Capability.guidedImport` on, the user sees what will happen first;
    /// with it off, the import starts immediately exactly as in 2.x.
    private func beginImport(_ urls: [URL]) {
        if modules.isOn(.guidedImport) {
            pendingImportURLs = urls
            return
        }
        startImport(urls)
    }

    private func startImport(_ urls: [URL]) {
        startImport(ImportChoices(urls: urls,
                                  dedupPolicy: removeDuplicates ? .messageID : .preserveAll,
                                  copiesOriginals: false,   // F03: 3.0 references originals
                                  indexAttachmentText: ImportChoices.indexAttachmentTextDefault()))
    }

    /// A3: the sheet's choices drive the run.
    private func startImport(_ choices: ImportChoices) {
        guard OrgPolicy.confirmAllowed(.importMail) else { return }   // enterprise role (OrgPolicy)
        // Free input allowance (owner, 2026-10-01): decided BEFORE anything is
        // queued or spun up, with the cumulative figure from the store. A
        // denied import does nothing and says why; the paywall opens on
        // Personal with the reason. The view model checks again at the
        // service boundary, so no other caller can skip this.
        let limit = storeManager.inputByteLimit
        Task { @MainActor in
            if let denial = await ImportAllowance.check(urls: choices.urls, limitBytes: limit).denial {
                importAllowanceDenial = denial
                viewModel.statusMessage = "Import refused: Free plan input limit."
                viewModel.statusColor = .orange
                storeManager.requestPurchase(.personal, feature: String(localized: "Import more than 100 MB"),
                                             reason: denial.message)
                return
            }
            runImport(choices, inputByteLimit: limit)
        }
    }

    private func runImport(_ choices: ImportChoices, inputByteLimit: Int?) {
        showSpinner = true
        parseFailed = false
        UserDefaults.standard.set(choices.indexAttachmentText, forKey: ImportChoices.indexAttachmentTextKey)
        // A4: the queue is a view of this session's work; the durable record
        // is still the receipt.
        if modules.isOn(.importQueue) {
            ImportQueue.shared.enqueue(urls: choices.urls)
        }
        let cap = storeManager.isPremium ? nil : StoreManager.freeEmailLimit
        // Audit F18: the policy the sheet offered is the policy the store
        // gets — including the canonical-fingerprint choice, which a Boolean
        // cannot carry.
        viewModel.parseSelectedFiles(choices.urls,
                                     dedupPolicy: choices.dedupPolicy,
                                     maxEmails: cap,
                                     copiesOriginals: choices.copiesOriginals,
                                     inputByteLimit: inputByteLimit,
                                     fastImport: choices.fastImport)
    }

    private func resolveAndHandleSelectedFile(_ url: URL) {
        var resolvedURL: URL? = nil
        if url.hasDirectoryPath {
            let inner = url.appendingPathComponent("mbox")
            if FileUtils.fileExists(at: inner.path) {
                resolvedURL = inner
            }
        } else if ParserFactory.allSupportedExtensions.contains(url.pathExtension.lowercased()) {
            resolvedURL = url
        }
        if let fileToParse = resolvedURL {
            handleSelectedFile(fileToParse)
        } else {
            parseFailed = true
            showSpinner = false
        }
    }

    private func handleSelectedFile(_ url: URL) {
        beginImport([url])
    }


    /// Set when the Free input allowance refuses an import; drives the alert.
    @State private var importAllowanceDenial: ImportAllowance.Denial?

    // MARK: - Part O: streaming export plumbing

    /// Everything matching the current filters, as a SYMBOLIC scope — the
    /// export service streams it from the store; the bounded preview arrays
    /// are never the export source.
    /// Error surface for the unified sidebar export menu.
    @State private var sidebarExportError: String?
    /// Searchable guide to every feature (Help ? button, ⇧⌘/).
    @State private var showFeatureGuide = false

    private var filteredScope: ArchiveSelectionScope {
        .query(modelVM.currentArchiveQuery, exclusions: [])
    }

    /// O1: the bulk-action selection scope. Explicit checkbox selections stay
    /// a bounded id set; "Select All" (⌘A) is symbolic — the current query
    /// plus the (bounded) ids the user has since deselected in the visible
    /// page — so a bulk action over a million matches never materializes the
    /// id list.
    private var selectionScope: ArchiveSelectionScope {
        if selectAllMatching {
            let windowIDs = Set(modelVM.visibleOrderedIDs)
            let exclusions = windowIDs.subtracting(selectedEmailIDs)
            return .query(modelVM.currentArchiveQuery, exclusions: exclusions)
        }
        if !selectedEmailIDs.isEmpty { return .explicit(selectedEmailIDs) }
        return .none
    }

    /// CAP-02 / LIFE-06: the export cap for a format comes from the access
    /// policy — Free 500, a lapsed plan uncapped for mail-preserving formats,
    /// an active plan uncapped. Never a private number of its own.
    private func exportCap(for format: UnifiedExportFormat) -> Int? {
        storeManager.accessPolicy.exportCap(for: format)
    }

    /// Shared runner: progress + Cancel via `ExportRunCenter`; cancellation and
    /// failure statuses are uniform (partial artifacts are cleaned by the
    /// service). `operation` returns the success status message.
    private func runStreamingExport(_ title: String,
                                    _ operation: @escaping @MainActor (ArchiveExportService) async throws -> String?) {
        let vm = viewModel
        let center = ExportRunCenter.shared
        center.run(title: title) {
            do {
                let message = try await operation(ArchiveExportService.shared)
                if let message {
                    vm.statusMessage = message
                    vm.statusColor = .green
                }
                // The receipt says what really happened (rule 5): the free-tier cap is a
                // truncation, a body that reports "cancelled" is a cancel, the rest completed.
                if let message, message.hasSuffix(Self.exportCancelledSuffix) {
                    center.recordOutcome(.cancelled)
                } else if let message, message.contains("(free limit)") {
                    center.recordOutcome(.truncated)
                } else {
                    center.recordOutcome(.complete)
                }
            } catch is CancellationError {
                vm.statusMessage = "\(title) cancelled — partial output removed."
                vm.statusColor = .orange
                center.recordOutcome(.cancelled)
            } catch {
                vm.statusMessage = "\(title) failed: \(error.localizedDescription)"
                vm.statusColor = .red
                center.recordOutcome(.failed, message: error.localizedDescription)
            }
        }
    }


    /// Free-limit messaging shared by capped exports; returns the status
    /// message and raises the paywall when the cap truncated the export.
    private func cappedExportMessage(written: Int, scope: ArchiveSelectionScope,
                                     cap: Int?, what: String) async -> String {
        if let cap {
            let total = (try? await ArchiveDataService.shared.count(scope: scope)) ?? written
            if total > cap {
                storeManager.showPaywall = true
                return "Exported \(written) of \(total) \(what) (free limit). Upgrade for unlimited."
            }
        }
        return "Exported \(written) \(what)."
    }

    private static let exportCancelledSuffix = "cancelled — partial output removed."

    private func exportSelectedEmails() {
        let scope = selectionScope
        guard !scope.isEmpty else { return }
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Export selected email(s)"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        let vm = viewModel
        let cap = exportCap(for: .emlFiles)
        runStreamingExport("Exporting selected emails as EML") { service in
            // Streams the (possibly symbolic) selection; one .eml per message.
            let result = try await service.exportEMLFiles(
                scope: scope, to: folderURL, limit: cap,
                render: { vm.exportEmailAsEML($0) },
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "EML export \(Self.exportCancelledSuffix)" }
            ForensicManager.shared.logAction("Export Selection", detail: "Exported \(result.recordsWritten) selected emails as EML")
            return await self.cappedExportMessage(written: result.recordsWritten, scope: scope, cap: cap, what: String(localized: "selected emails"))
        }
        #endif
    }

    private func exportSelectedAsIndividualPDFs() {
        let scope = selectionScope
        guard !scope.isEmpty else { return }
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Export selected email(s) as individual PDFs"
        panel.prompt = "Export PDFs"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        let cap = exportCap(for: .pdfFiles)
        runStreamingExport("Exporting PDFs") { service in
            // Streams the selection; each PDF rendered per message (bounded).
            let result = try await service.exportPDFFiles(
                scope: scope, to: folderURL, limit: cap,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "PDF export \(Self.exportCancelledSuffix)" }
            ForensicManager.shared.logAction("Individual PDF Export", detail: "\(result.recordsWritten) exported")
            return await self.cappedExportMessage(written: result.recordsWritten, scope: scope, cap: cap, what: String(localized: "PDFs"))
        }
        #endif
    }

    private func exportFilteredEmailsAsEML() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Select a folder to save .eml files"
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        #else
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("eml_export_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        #endif
        let scope = filteredScope
        let vm = viewModel
        let cap = exportCap(for: .emlFiles)
        runStreamingExport("Exporting emails as EML") { service in
            // Streams the whole filtered query from the store — never the
            // bounded preview arrays.
            let result = try await service.exportEMLFiles(
                scope: scope, to: folderURL, limit: cap,
                render: { vm.exportEmailAsEML($0) },
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "EML export \(Self.exportCancelledSuffix)" }
            #if os(iOS)
            if result.recordsWritten > 0 { self.iOSShareFile(at: folderURL) }
            #endif
            let message = await self.cappedExportMessage(written: result.recordsWritten, scope: scope, cap: cap, what: "emails")
            return message == "Exported \(result.recordsWritten) emails."
                ? "Exported \(result.recordsWritten) emails to \(folderURL.lastPathComponent)."
                : message
        }
    }

    private func exportFilteredEmailsAsCSV() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "mailin_export_emails.csv"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mailin_export_emails.csv")
        #endif
        let scope = filteredScope
        let cap = exportCap(for: .csv)
        runStreamingExport("Exporting CSV") { service in
            // Streamed row-by-row from the store; incremental file writes.
            let result = try await service.exportDetailedCSV(
                scope: scope, to: url, limit: cap,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "CSV export \(Self.exportCancelledSuffix)" }
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return await self.cappedExportMessage(written: result.recordsWritten, scope: scope, cap: cap, what: String(localized: "emails as CSV"))
        }
    }

    // MARK: - Forensic Exports
    private func exportBulkForensicCSV() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "forensic_export_\(forensicManager.caseNumber.isEmpty ? "emails" : forensicManager.caseNumber).csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("forensic_export.csv")
        #endif
        let scope = filteredScope
        let forensic = forensicManager
        runStreamingExport("Exporting forensic CSV") { service in
            // Streamed + signed: Ed25519 over the incrementally computed SHA-256.
            let result = try await service.exportForensicCSV(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Forensic CSV export \(Self.exportCancelledSuffix)" }
            forensic.logAction("Bulk Forensic Export", detail: "Exported \(result.recordsWritten) emails as forensic CSV to \(url.lastPathComponent) (signed, sha256 \(result.sha256Hex?.prefix(12) ?? ""))")
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported forensic CSV with \(result.recordsWritten) emails (signed)."
        }
    }

    private func exportConcordanceDAT() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "forensic_\(forensicManager.caseNumber.isEmpty ? "emails" : forensicManager.caseNumber).dat"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("forensic_export.dat")
        #endif
        let scope = filteredScope
        let forensic = forensicManager
        runStreamingExport("Exporting Concordance load file") { service in
            let result = try await service.exportConcordanceDAT(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Concordance export \(Self.exportCancelledSuffix)" }
            forensic.logAction("Concordance Export", detail: "Exported \(result.recordsWritten) emails as Concordance .dat (signed)")
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported Concordance load file with \(result.recordsWritten) records (signed)."
        }
    }

    // MARK: - V3-E3/E4 sealed case bundles
    //
    // `CaseBundleService` implements export, seal verification and the
    // attributed additive merge, and had no caller anywhere — E3 and E4 shipped
    // as enterprise features that could not be reached from the app at all.
    // These two actions are that missing wiring.

    /// Exports the evidence-TAGGED emails plus the current studio artifacts as
    /// one sealed `.mailincase` file.
    ///
    /// Scoped to tags rather than the whole archive on purpose. A bundle must
    /// be sealed over its exact bytes, so its payload is necessarily built in
    /// memory — making an archive-wide bundle proportional to the archive. The
    /// tagged set is user-curated and bounded, and a case handoff is that set
    /// anyway. The guard below states the requirement instead of silently
    /// producing an empty bundle.
    private func exportCaseBundle() {
        let taggedIDs = Array(forensicManager.evidenceTags.keys)
        guard !taggedIDs.isEmpty else {
            viewModel.statusMessage = "Tag the emails for this case first — a bundle carries the tagged set."
            viewModel.statusColor = .orange
            return
        }
        #if os(macOS)
        let panel = ManagedSavePanel()
        let caseName = forensicManager.caseNumber.isEmpty ? "case" : forensicManager.caseNumber
        panel.nameFieldStringValue = "\(caseName).\(CaseBundleService.fileExtension)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("case.\(CaseBundleService.fileExtension)")
        #endif

        let title = forensicManager.caseNumber.isEmpty ? "Untitled case" : forensicManager.caseNumber
        Task { @MainActor in
            var emails: [MBOXParser.RawEmail] = []
            for id in taggedIDs {
                if let email = try? await ArchiveDataService.shared.fullEmail(id: id) {
                    emails.append(email)
                }
            }
            guard !emails.isEmpty else {
                viewModel.statusMessage = "None of the tagged emails could be read from the archive."
                viewModel.statusColor = .red
                return
            }
            do {
                try await CaseBundleService.exportResolvingSources(
                    caseTitle: title, emails: emails,
                    includeEvidenceRecord: modules.isOn(.v3Fingerprints), to: url)
                // Says how many were read, not how many were tagged: a tagged
                // id the archive can no longer produce must not be counted as
                // if it travelled.
                viewModel.statusMessage = "Sealed case bundle: \(emails.count) of \(taggedIDs.count) tagged emails."
                viewModel.statusColor = emails.count == taggedIDs.count ? .green : .orange
                #if os(iOS)
                iOSShareFile(at: url)
                #endif
            } catch {
                viewModel.statusMessage = error.localizedDescription
                viewModel.statusColor = .red
            }
        }
    }

    /// Verifies a `.mailincase` seal and merges its artifacts. A broken seal is
    /// refused with the exact failure and nothing is merged.
    private func importCaseBundle() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let (bundle, receipt) = try CaseBundleService.open(url: url)
            let report = CaseBundleService.mergeArtifacts(from: bundle)
            viewModel.statusMessage = """
                Verified bundle from \(report.from) (seal \(receipt.sha256Hex.prefix(12))…): \(report.summary). \
                \(report.emailsInBundle) email(s) in the bundle.
                """
            viewModel.statusColor = report.conflictsLabelled > 0 ? .orange : .green
        } catch {
            // The refusal text names which check failed — content mismatch or
            // a signature that does not verify are different problems.
            viewModel.statusMessage = error.localizedDescription
            viewModel.statusColor = .red
        }
        #endif
    }

    private func exportTaggedOnly() {
        // Evidence tags are a bounded user-curated set — an explicit id scope.
        let taggedIDs = Set(forensicManager.evidenceTags.keys)
        guard !taggedIDs.isEmpty else {
            viewModel.statusMessage = "No tagged emails to export."
            viewModel.statusColor = .orange
            return
        }
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "tagged_\(forensicManager.caseNumber.isEmpty ? "emails" : forensicManager.caseNumber).csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tagged_export.csv")
        #endif
        let forensic = forensicManager
        runStreamingExport("Exporting tagged emails") { service in
            let result = try await service.exportForensicCSV(
                scope: .explicit(taggedIDs), to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Tagged export \(Self.exportCancelledSuffix)" }
            forensic.logAction("Tagged Export", detail: "Exported \(result.recordsWritten) tagged emails (signed)")
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported \(result.recordsWritten) tagged emails (signed)."
        }
    }

    // MARK: - New Export Actions

    private func exportVCard() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "contacts.vcf"
        panel.allowedContentTypes = [.vCard]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("contacts.vcf")
        #endif
        let scope = filteredScope
        runStreamingExport("Extracting contacts") { service in
            // Contacts are a small DERIVED record, but the source is the
            // streamed scope — not the preview arrays.
            let contactCount = try await service.exportVCard(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported \(contactCount) contacts as vCard."
        }
    }

    private func exportICS() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "events.ics"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("events.ics")
        #endif
        let scope = filteredScope
        runStreamingExport("Extracting calendar events") { service in
            // Events are extracted per streamed email and written incrementally.
            let events = try await service.exportICS(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            guard events > 0 else { return "ICS export \(Self.exportCancelledSuffix)" }
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported \(events) calendar events as ICS."
        }
    }

    private func exportHashManifest() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "hash_manifest_\(forensicManager.caseNumber.isEmpty ? "emails" : forensicManager.caseNumber).csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hash_manifest.csv")
        #endif
        let scope = filteredScope
        let forensic = forensicManager
        runStreamingExport("Exporting hash manifest") { service in
            let result = try await service.exportHashManifest(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Hash manifest export \(Self.exportCancelledSuffix)" }
            forensic.logAction("Hash Manifest Export", detail: "Exported hash manifest for \(result.recordsWritten) emails (signed)")
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported hash manifest for \(result.recordsWritten) emails (signed)."
        }
    }

    private func batchPrintFiltered() {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "batch_print_emails.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("batch_print.txt")
        #endif
        let scope = filteredScope
        runStreamingExport("Building batch print file") { service in
            // Streamed continuous text — a million-message "print all" never
            // materializes; the file itself is the print artifact.
            let result = try await service.exportBatchPrintText(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Batch print \(Self.exportCancelledSuffix)" }
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported batch print file with \(result.recordsWritten) emails."
        }
    }

    private func exportSelectedAsTIFF() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Select a folder to save TIFF images"
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        #else
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("tiff_export_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        #endif
        let scope = filteredScope
        runStreamingExport("Exporting TIFF images") { service in
            // Rendered per streamed message — bounded memory at any scale.
            let result = try await service.exportTIFFFiles(
                scope: scope, to: folderURL,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "TIFF export \(Self.exportCancelledSuffix)" }
            #if os(iOS)
            if result.recordsWritten > 0 { self.iOSShareFile(at: folderURL) }
            #endif
            return "Exported \(result.recordsWritten) emails as TIFF images."
        }
    }

    private func exportPortableHTML() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Select a folder for the portable HTML export"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let baseURL = panel.url else { return }
        #else
        let baseURL = FileManager.default.temporaryDirectory
        #endif
        let folderURL = baseURL.appendingPathComponent("mailin_html_export")
        let scope = filteredScope
        let cap = exportCap(for: .portableHTML)
        runStreamingExport("Exporting portable HTML") { service in
            // Streamed into index.html. A single self-contained page must be
            // loaded whole by the browser, so the format carries an explicit
            // CAP-04: the chunked viewer has no message cap; only the plan's cap applies.
            let result = try await service.exportPortableHTML(
                scope: scope, to: folderURL, limit: cap,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "HTML export \(Self.exportCancelledSuffix)" }
            #if os(macOS)
            NSWorkspace.shared.selectFile(folderURL.appendingPathComponent("index.html").path, inFileViewerRootedAtPath: folderURL.path)
            #endif
            #if os(iOS)
            self.iOSShareFile(at: folderURL.appendingPathComponent("index.html"))
            #endif
            let total = (try? await ArchiveDataService.shared.count(scope: scope)) ?? result.recordsWritten
            if let cap, total > cap {
                self.storeManager.showPaywall = true
                return "Exported \(result.recordsWritten) of \(total) emails as portable HTML (free limit — upgrade for unlimited). Open index.html in any browser."
            }
            return "Exported \(result.recordsWritten) emails as portable HTML. Open index.html in any browser."
        }
    }

    private func exportReviewState() {
        guard let data = ExportManager.exportReviewState() else {
            viewModel.statusMessage = "No review state to export."
            viewModel.statusColor = .orange
            return
        }
        #if os(macOS)
        let panel = ManagedSavePanel()
        let casePart = forensicManager.caseNumber.isEmpty ? "mailin" : forensicManager.caseNumber
        panel.nameFieldStringValue = "review_state_\(casePart).mailinreview"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review_state.mailinreview")
        #endif
        do {
            try data.write(to: url, options: .atomic)
            let sizeKB = data.count / 1024
            viewModel.statusMessage = "Exported review state (\(sizeKB) KB). Share this file with collaborators."
            viewModel.statusColor = .green
            forensicManager.logAction("Review State Exported", detail: "Exported to \(url.lastPathComponent)")
            #if os(iOS)
            iOSShareFile(at: url)
            #endif
        } catch {
            viewModel.statusMessage = "Failed to export review state: \(error.localizedDescription)"
            viewModel.statusColor = .red
        }
    }

    private func importReviewState() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .data]
        panel.message = "Select a .mailinreview file from a collaborator"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let result = try ExportManager.importReviewState(from: data, strategy: .merge)
            if result.total > 0 {
                viewModel.statusMessage = "Imported: \(result.summary)"
                viewModel.statusColor = .green
            } else {
                viewModel.statusMessage = "Review state imported — no new data (already up to date)."
                viewModel.statusColor = .blue
            }
        } catch {
            viewModel.statusMessage = "Failed to import review state: \(error.localizedDescription)"
            viewModel.statusColor = .red
        }
        #else
        showReviewImporter = true
        #endif
    }

    private func verifyAllEmailIntegrity() {
        let scope = filteredScope
        let vm = viewModel
        runStreamingExport("Verifying email integrity") { service in
            // Streamed verification — same math as batchVerifyAllEmails, but
            // over bounded batches from the store.
            let result = try await service.verifyIntegrity(
                scope: scope,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            var message = "Integrity: \(result.passed) passed"
            if result.failed > 0 { message += ", \(result.failed) FAILED" }
            if result.unverified > 0 { message += ", \(result.unverified) unverified" }
            vm.statusMessage = message
            vm.statusColor = result.failed > 0 ? .red : .green
            return nil
        }
    }

    // MARK: - MSG/PST/Relativity Export

    private func exportMSG() {
        let scope = filteredScope
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.title = "Export as MSG"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "msg_export"
        panel.prompt = "Export"
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return }
        runStreamingExport("Exporting MSG files") { service in
            // MSG is per-message OLE2 — streams unbounded (unlike PST).
            let result = try await service.exportMSGFiles(
                scope: scope, to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "MSG export \(Self.exportCancelledSuffix)" }
            return "Exported \(result.recordsWritten) MSG files."
        }
        #else
        let vm = viewModel
        ExportRunCenter.shared.run(title: String(localized: "Exporting MSG")) {
            // iOS shares a single .msg — hydrate just the first match.
            let first = try? await ArchiveDataService.shared
                .page(query: modelVM.currentArchiveQuery, cursor: nil, limit: 1).summaries.first
            var email: MBOXParser.RawEmail?
            if let id = first?.id {
                do { email = try await ArchiveDataService.shared.fullEmail(id: id) } catch {
                    vm.statusMessage = String(localized: "MSG export failed: \(error.localizedDescription)")
                    vm.statusColor = .red
                    return
                }
            }
            let made = Self.msgShareData(email)
            guard case .success(let data) = made else {
                if case .failure(let why) = made { vm.statusMessage = why.text }
                vm.statusColor = .red
                return
            }
            if let url = PlatformFileSaver.tempFileURL(name: "export.msg", data: data) {
                shareItems = [url]
                showShareSheet = true
            }
        }
        #endif
    }

    private func exportPST() {
        let scope = filteredScope
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.title = "Export as PST"
        panel.allowedContentTypes = [.data]
        panel.nameFieldStringValue = "export.pst"
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return }
        if V3Paging.isOn {
            // §3-H9: parts below the format's 50 GB ceiling and below the
            // destination's maximum file size (FAT32: 4 GB). One part keeps
            // the chosen name; more become name-0001.pst, name-0002.pst …
            runStreamingExport("Exporting PST") { service in
                let dir = url.deletingLastPathComponent()
                let base = url.deletingPathExtension().lastPathComponent
                let parts = try await service.exportPSTParts(scope: scope, toDirectory: dir, baseName: base,
                                                             onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
                let messages = parts.reduce(0) { $0 + $1.messages }
                if parts.count == 1, let only = parts.first {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.moveItem(at: only.url, to: url)
                    // R3: the expected-record manifest goes with the file it describes.
                    try ContainerManifest.moveSidecar(from: only.url, to: url)
                    return "Exported \(messages) emails to PST."
                }
                return "Exported \(messages) emails to \(parts.count) PST files (\(base)-0001.pst …) — each below the size this drive and Outlook accept."
            }
            return
        }
        runStreamingExport("Exporting PST") { service in
            // Streams every message in scope straight to disk — no count
            // cap; the PST format's own 50 GB ceiling is the only limit.
            let count = try await service.exportPST(
                scope: scope,
                to: url,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            return "Exported \(count) emails to PST."
        }
        #else
        // Same path as the Mac (progress, and a receipt that says what happened); it used to call
        // the run center directly and so always ended "Failed — 0 written".
        runStreamingExport("Exporting PST") { service in
            let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("export.pst")
            try? FileManager.default.removeItem(at: tmpURL)
            let count = try await service.exportPST(
                scope: scope, to: tmpURL,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if count > 0 {
                // R3: the receipt names the file (so Verify export can check it, its
                // manifest kept with the receipt) and the Share sheet hands on the
                // manifest beside it, so a saved copy verifies one-to-one too.
                ExportRunCenter.shared.recordOutcome(.complete, destination: tmpURL)
                shareItems = ExportRunCenter.shareItems(for: tmpURL)
                showShareSheet = true
            }
            return "Exported \(count) emails to PST."
        }
        #endif
    }

    private func exportRelativity() {
        let scope = filteredScope
        let custodian = CustodianManager.shared.defaultCustodian
        let caseNumber = forensicManager.caseNumber
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.title = "Export Relativity Load File"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "relativity_loadfile.csv"
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return }
        runStreamingExport("Exporting Relativity load file") { service in
            let result = try await service.exportRelativityCSV(
                scope: scope, to: url,
                custodianName: custodian, caseNumber: caseNumber,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Relativity export \(Self.exportCancelledSuffix)" }
            return "Exported Relativity load file (\(result.recordsWritten) records, signed)."
        }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("relativity_loadfile.csv")
        runStreamingExport("Exporting Relativity load file") { service in
            let result = try await service.exportRelativityCSV(
                scope: scope, to: url,
                custodianName: custodian, caseNumber: caseNumber,
                onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
            if result.cancelled { return "Relativity export \(Self.exportCancelledSuffix)" }
            shareItems = [url]
            showShareSheet = true
            return "Exported Relativity load file (\(result.recordsWritten) records, signed)."
        }
        #endif
    }

    private func importFromCloud(_ emails: [MBOXParser.RawEmail]) {
        guard !emails.isEmpty else { return }
        // V4-08 (plan §3 A08): online mail enters the archive ONLY through the
        // connected-mail sink — account, provider identity, folders and the
        // original bytes, never Message-ID deduplication. The legacy
        // connectors' parsed messages are not inserted (the unscoped
        // `ingestEmails` stays for sample data); the accounts' capture runs instead.
        let fetched = emails.count
        Task { @MainActor in
            let started = await ConnectedMailRuntime.requestCaptureOfAllAccounts()
            viewModel.statusMessage = started
                ? String(localized: "Saving mail from your connected accounts, with their folders and original messages.")
                : String(localized: "Mail from online accounts is saved only through a connected account, with its account, folders and original messages; these \(fetched) messages were not added.")
            viewModel.statusColor = started ? .green : .orange
        }
    }

    // MARK: - State Change Handlers
    private func handleParseStateChange() {
        if modelVM.isParsed {
            modelVM.isPremiumUser = storeManager.accessPolicy.readsWholeArchive   // LIFE-06
            modelVM.applyFilters()
            appState.hasParsedEmails = true
            appState.hasFilteredEmails = !modelVM.visibleEmails.isEmpty
        }
    }
    private func handlePremiumChange() {
        // LIFE-06: the list's reach follows the access policy — whole archive
        // for anyone who held a plan; nothing here ever removes data.
        modelVM.isPremiumUser = storeManager.accessPolicy.readsWholeArchive
        if storeManager.isPremium {
            UserDefaults.standard.removeObject(forKey: "freeAIQueryCount")
            UserDefaults.standard.removeObject(forKey: "freeAIFilterUsageCount")
            UserDefaults.standard.removeObject(forKey: "freeAttachmentDownloadCount")
        }
        if modelVM.isParsed {
            // A plan change moves the paging limit — re-page from the store (the list's counts and
            // its "first 500 of N" notice follow).
            modelVM.refreshFromStore()
        }
    }
    private func handleFilteredChange() {
        appState.hasFilteredEmails = !modelVM.visibleEmails.isEmpty
        let validIDs = Set(modelVM.visibleOrderedIDs)
        let stale = selectedEmailIDs.subtracting(validIDs)
        if !stale.isEmpty { selectedEmailIDs.subtract(stale) }
        // O1: a symbolic Select All is tied to the query it was issued for —
        // any filter change invalidates it (the user re-selects if needed).
        selectAllMatching = false
    }

    // MARK: - Lifecycle Handlers
    private func handleAppear() {
        // S4/S5: give the import view model the capability matrix, so it can
        // choose its parse engine. Set here rather than in the app shell
        // because this is where the view model is owned. Nil in previews, and
        // nil reads as "every capability off" — the proven engine.
        viewModel.isCapabilityOn = { [modules] capability in
            modules.isOn(capability)
        }
        // First-run tour for new users — shown once, dismissable any time.
        // Gated on the launch flow being complete: if Terms or Persona
        // onboarding is still showing in the parent scene, presenting another
        // sheet here would race SwiftUI's "one sheet at a time" rule and the
        // tour would silently drop. Re-check on a slightly later tick.
        if UserDefaults.standard.bool(forKey: "hasSeenGettingStarted") == false {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350000000)
                tryShowGettingStartedWhenReady(attempt: 0)
            }
        }
        // (helper defined below: tryShowGettingStartedWhenReady)

        parsingObserver = NotificationCenter.default.addObserver(
            forName: .parsingFinished, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                selectedEmailIDs.removeAll()
                modelVM.invalidateSearchCache()
                modelVM.resetFilters()
                // Part Q: NO v1 JSON writes and NO in-RAM precompute over a
                // preview array — the list re-pages the SQLite authority and
                // derived state is persisted (Parts I–M) / computed lazily.
                modelVM.refreshFromStore()
                showSpinner = false
                SpotlightIndexer.shared.indexAllFromArchive()   // bounded: streams from SQLite, no corpus
                #if canImport(FoundationModels)
                if #available(macOS 26, iOS 26, *) {
                    FoundationModelEngine.invalidateProfileCache()
                    FoundationModelEngine.invalidateAnswerCache()
                }
                #endif
                AIAssistantView.invalidateNLPCache()
                AIAssistantView.invalidateNLPPrecomputation()
            }
        }
        if autoDetectSender && viewModel.senderEmail.isEmpty && !defaultSenderEmail.isEmpty {
            viewModel.senderEmail = defaultSenderEmail
        }
        // Part Q: NO startup corpus rehydration. Storage is activated in
        // mailinApp; here we only refresh the store-backed archive count and
        // let the paged list load its first summaries page. Nothing is
        // reconstructed in RAM at launch.
        Task { @MainActor in
            let total = (try? await ArchiveDataService.shared.count()) ?? 0
            guard total > 0 else { return }
            viewModel.totalParsedCount = total
            viewModel.isParsed = true
            modelVM.refreshFromStore()
        }

        Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500000000)
            if WhatsNewView.shouldShow() {
                appState.showWhatsNew = true
            }
        }
    }

    private func handleDisappear() {
        if let observer = parsingObserver {
            NotificationCenter.default.removeObserver(observer)
            parsingObserver = nil
        }
    }

    /// Attempt to present the Getting Started tour once the launch flow has
    /// stopped occupying the root sheet slot. The terms-acceptance and
    /// persona-onboarding sheets attach in `mailinApp.swift`; while either
    /// is up, presenting another sheet here would trigger SwiftUI's
    /// "Currently, only presenting a single sheet is supported" fault and
    /// the tour would silently drop. We poll at 0.4 s intervals up to ~6 s,
    /// then give up — the tour will surface on the next launch instead.
    private func tryShowGettingStartedWhenReady(attempt: Int) {
        guard attempt < 15 else { return }
        let termsBlocking = LegalComplianceManager.shared.needsTermsAcceptance
        let personaBlocking = !PersonaManager.shared.hasCompletedPersonaSelection
        guard !termsBlocking, !personaBlocking else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400000000)
                tryShowGettingStartedWhenReady(attempt: attempt + 1)
            }
            return
        }
        showGettingStarted = true
    }

    /// Part G6: clearing data is a STORE-level deletion that respects legal
    /// hold — not a rewrite of the resident preview arrays. Non-held emails
    /// are deleted from the SQLite authority + FTS in bounded keyset batches
    /// (the same guarded FTS-first path `removeEmails` uses); held emails are
    /// re-hydrated by id as the surviving preview. A failed store delete
    /// leaves the UI untouched and surfaces the error (no optimistic clear).
    private func handleDataCleared() {
        selectedEmailIDs.removeAll()
        modelVM.resetFilters()

        Task { @MainActor in
            // §11: ONE canonical clear — SQLite rows (respecting legal holds),
            // FTS, per-email forensic state, Spotlight, import checkpoints,
            // legacy JSON + SwiftData stores, and the no-resurrection
            // tombstone. Throws on storage failure: the archive is NOT
            // presented as empty when it is not.
            let outcome: ArchiveLifecycleService.ClearOutcome
            // CLEAR-01: each step of the delete on the progress card.
            do {
                outcome = try await ArchiveLifecycleService.shared.clearArchive(onStep: { [viewModel] step, fraction in
                    viewModel.loadingText = step
                    viewModel.loadingProgress = fraction
                })
                viewModel.loadingProgress = 0
                viewModel.loadingText = ""
            } catch {
                viewModel.loadingProgress = 0
                viewModel.loadingText = ""
                viewModel.statusMessage = "Clear failed: \(error.localizedDescription). Your emails were not removed."
                viewModel.statusColor = .red
                return
            }
            for warning in outcome.warnings {
                viewModel.statusMessage = warning
                viewModel.statusColor = .orange
            }

            viewModel.clearParsedData()
            if outcome.heldKept > 0 {
                viewModel.totalParsedCount = outcome.heldKept
                viewModel.isParsed = true
            }
            modelVM.invalidateSearchCache()
            modelVM.refreshFromStore()

            AIAssistantView.invalidateNLPCache()
            AIAssistantView.invalidateNLPPrecomputation()
            appState.hasParsedEmails = outcome.heldKept > 0
            appState.hasFilteredEmails = outcome.heldKept > 0
        }
    }

    // MARK: - Menu Trigger Handlers
    private func handleTriggerSearch() {
        guard appState.triggerSearch else { return }
        appState.triggerSearch = false
        modelVM.isSearchFocused = true
    }
    private func handleTriggerSelectAll() {
        guard appState.triggerSelectAll else { return }
        appState.triggerSelectAll = false
        // O1: the list UI shows the (page-bounded) preview as checked, but the
        // SELECTION ITSELF turns symbolic — bulk actions consume
        // `selectionScope` = current query + deselected ids, so "Select All"
        // over a million matches never materializes the id list.
        selectedEmailIDs = Set(modelVM.visibleOrderedIDs)
        selectAllMatching = true
    }
    private func handleTriggerPrint() {
        guard appState.triggerPrint else { return }
        appState.triggerPrint = false
        NotificationCenter.default.post(name: .printCurrentEmail, object: nil)
    }
    private func handleTriggerNewImport() {
        guard appState.triggerNewImport else { return }
        appState.triggerNewImport = false
        askToClearArchive()
    }

    /// IPAD-08 (rule 4): count the emails and sources first, then ask.
    private func askToClearArchive() {
        Task { @MainActor in
            clearArchiveCounts = await ClearArchiveConfirmation.count()
            showNewImportConfirmation = true
        }
    }

    #if os(macOS)
    private func openAuditTrailWindow() {
        ToolWindowPresenter.shared.open(title: String(localized: "Audit Trail")) {
            AnyView(AuditTrailView(
                forensicManager: forensicManager,
                storeManager: storeManager,
                onExport: { exportAuditLog() },
                onClose: { ToolWindowPresenter.shared.close(title: String(localized: "Audit Trail")) }))
        }
    }
    #endif

    private func exportAuditLog(jsonLines: Bool = false) {
        let ext = jsonLines ? "jsonl" : "txt"
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "audit_log_\(forensicManager.caseNumber.isEmpty ? "mailin" : forensicManager.caseNumber).\(ext)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        guard OrgPolicy.confirmAllowed(.export) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audit_log.\(ext)")
        #endif
        Task { @MainActor in
            do {
                let total = jsonLines
                    ? try await forensicManager.exportAuditLogJSONLines(to: url)
                    : try await forensicManager.exportAuditLogStreamed(to: url)
                // Rule 5: posted only after the file was written.
                _ = await DocumentRegistry.post(.export, summary: "Audit trail exported — \(total) entries (\(ext))")
                viewModel.statusMessage = "Exported audit log with \(total) entries."
                viewModel.statusColor = .green
                #if os(iOS)
                iOSShareFile(at: url)
                #endif
            } catch {
                viewModel.statusMessage = "Failed to export audit log: \(error.localizedDescription)"
                viewModel.statusColor = .red
            }
        }
    }

    private func exportPrivilegeLog() {
        // Part O: privileged messages are a bounded user-tagged set — hydrate
        // just those ids from the store (never the whole-corpus array).
        let privilegedIDs = forensicManager.evidenceTags
            .filter { $0.value == .privileged }.map(\.key)
        guard !privilegedIDs.isEmpty else {
            viewModel.statusMessage = "No privileged emails to export."
            viewModel.statusColor = .orange
            return
        }
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "privilege_log_\(forensicManager.caseNumber.isEmpty ? "mailin" : forensicManager.caseNumber).txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("privilege_log.txt")
        #endif
        let forensic = forensicManager
        runStreamingExport("Exporting privilege log") { _ in
            let emails = try await ArchiveDataService.shared.fullEmails(ids: privilegedIDs)
            let content = forensic.exportPrivilegeLog(emails: emails)
            try content.write(to: url, atomically: true, encoding: .utf8)
            #if os(iOS)
            self.iOSShareFile(at: url)
            #endif
            return "Exported privilege log."
        }
    }

    // MARK: - iOS Share Helper
    #if os(iOS)
    private func iOSShareFile(at url: URL) {
        shareItems = [url]
        showShareSheet = true
    }
    #endif

    // MARK: - Collaboration Banner

    private var collaborationBanner: some View {
        let count = collabManager.newImportCount
        let newest = collabManager.availableImports.first(where: \.isNew)
        return HStack(spacing: Spacing.xSmall) {
            Image(systemName: "person.2.fill")
                .foregroundColor(.white)
                .font(.footnote)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(count) new review update\(count == 1 ? "" : "s")")
                    .font(Typography.caption1)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                if let reviewer = newest {
                    Text("From \(reviewer.examiner) \(reviewer.age)")
                        .font(Typography.caption2)
                        .foregroundColor(.white.opacity(0.8))
                }
            }
            Button {
                if let file = newest {
                    do {
                        let result = try collabManager.importFile(file)
                        viewModel.statusMessage = "Imported from \(file.examiner): \(result.summary)"
                        viewModel.statusColor = .green
                    } catch {
                        viewModel.statusMessage = "Import failed: \(error.localizedDescription)"
                        viewModel.statusColor = .red
                    }
                }
            } label: {
                Text("Import")
                    .font(Typography.caption1)
                    .fontWeight(.semibold)
                    .foregroundColor(.blue)
                    .padding(.horizontal, Spacing.xSmall)
                    .padding(.vertical, 3)
                    .background(.white)
                    .cornerRadius(CornerRadius.small)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xSmall)
        .background(Color.blue.opacity(0.9))
        .cornerRadius(CornerRadius.medium)
        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
    }

}

// MARK: - Advanced Feature Sheets Modifier

#if os(iOS)
/// iPhone: the email pushed onto the navigation stack. Previous / Next and
/// Close used to set `selectedEmailIDs` — the iPad/Mac selection, which this
/// pushed screen never reads — so on iPhone they did nothing (found in the
/// V6 simulator walkthrough, 2026-10-11). The host keeps the email on screen
/// itself and closes by popping.
private struct PhoneEmailDetailHost: View {
    let initialID: UUID
    @ObservedObject var modelVM: ParsedEmailListViewModel
    @State private var currentID: UUID?
    @State private var fetched: MBOXParser.RawEmail?
    @Environment(\.dismiss) private var dismiss

    private var shownID: UUID { currentID ?? initialID }

    var body: some View {
        Group {
            if let email = modelVM.visibleEmails.first(where: { $0.id == shownID }) ?? fetched.flatMap({ $0.id == shownID ? $0 : nil }) {
                EmailDetailView(
                    email: email,
                    orderedIDs: modelVM.visibleOrderedIDs,
                    onNavigate: { newID in currentID = newID },
                    onClose: { dismiss() },
                    searchText: modelVM.searchText,
                    positionOffset: modelVM.listPositionOffset,
                    listTotal: modelVM.displayedEmailCount,
                    canPageForward: modelVM.canPageAfterWindow,
                    canPageBackward: modelVM.canPageBeforeWindow,
                    loadAdjacentPage: { forward in await modelVM.loadAdjacentPage(forward: forward) }
                )
                .id(email.id)
            } else {
                ProgressView()
            }
        }
        .task(id: shownID) {
            // An email outside the loaded page of the list is read from the store.
            guard !modelVM.visibleEmails.contains(where: { $0.id == shownID }) else { return }
            fetched = try? await ArchiveDataService.shared.fullEmails(ids: [shownID]).first
        }
    }
}
#endif

// MARK: - iOS single .msg share (review 2026-11-16 follow-up)

struct MSGShareFailure: Error, Equatable { let text: String }

extension ContentView {
    /// The .msg bytes for the iOS share, or the reason it could not be made.
    nonisolated static func msgShareData(_ email: MBOXParser.RawEmail?,
                                         write: (MBOXParser.RawEmail) throws -> Data = MSGWriter.data(for:)) -> Result<Data, MSGShareFailure> {
        guard let email else {
            return .failure(MSGShareFailure(text: String(localized: "MSG export failed: there is no message in the current list.")))
        }
        do {
            return .success(try write(email))
        } catch {
            return .failure(MSGShareFailure(text: String(localized: "MSG export failed: \(error.localizedDescription)")))
        }
    }
}

/// The sidebar's Reply Frequency list. Gate 1 follow-up 2026-11-18 (iPad):
/// names were cut short ("Alice Ledger <ali…@example.com>"), and the last row
/// was clipped by the 110 pt scroll box the list sat in. A name now wraps onto
/// a second line (it breaks at the space before "<", so the address stays
/// whole), and VoiceOver reads the full name with its count. The list grows a
/// page at a time with the total shown, like the folder and label lists, so
/// no row sits half under the edge of a box and every sender is reachable.
/// Gate 1 third follow-up 2026-11-18 (iPad): right after a place is chosen in a
/// sidebar that scrolls as a whole, a change in its length keeps the bottom
/// edge where it was: the places are at the bottom, and what changes length
/// is above them. That holds when the sidebar grows from fitting on screen
/// too (the Trash, then All Emails). Otherwise the system's behaviour, as
/// before; iOS 17 keeps it throughout.
struct SidebarPlaceAnchor: ViewModifier {
    let keepPlacesInView: Bool

    struct Metrics: Equatable {
        var contentHeight: CGFloat
        var offset: CGFloat
        var viewportHeight: CGFloat
        var insetTop: CGFloat
        var insetBottom: CGFloat
    }

    /// The offset that keeps the content's bottom edge where it was when the
    /// content changed length (nil: nothing to do), within what can be scrolled.
    static func offsetKeepingPlaces(old: Metrics, new: Metrics) -> CGFloat? {
        guard new.contentHeight != old.contentHeight else { return nil }
        let wanted = old.offset + (new.contentHeight - old.contentHeight)
        let lowest = -new.insetTop
        let highest = max(lowest, new.contentHeight + new.insetBottom - new.viewportHeight)
        let offset = min(max(wanted, lowest), highest)
        return abs(offset - new.offset) < 0.5 ? nil : offset
    }

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.modifier(SidebarPlaceAnchorKeeper(keepPlacesInView: keepPlacesInView))
        } else {
            content
        }
    }
}

@available(iOS 18.0, macOS 15.0, *)
private struct SidebarPlaceAnchorKeeper: ViewModifier {
    let keepPlacesInView: Bool
    @State private var position = ScrollPosition()

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: SidebarPlaceAnchor.Metrics.self) { geometry in
                SidebarPlaceAnchor.Metrics(contentHeight: geometry.contentSize.height, offset: geometry.contentOffset.y,
                                           viewportHeight: geometry.containerSize.height,
                                           insetTop: geometry.contentInsets.top, insetBottom: geometry.contentInsets.bottom)
            } action: { old, new in
                guard keepPlacesInView, let offset = SidebarPlaceAnchor.offsetKeepingPlaces(old: old, new: new) else { return }
                // The geometry's offset rests at minus the top inset (the
                // Filters sheet's title bar); a scroll position's at zero.
                position.scrollTo(y: offset + new.insetTop)
            }
    }
}

struct ReplyFrequencyList: View {
    let senders: [(email: String, count: Int)]
    /// Every sender, when the previous list stopped short of them (rule 6).
    var total: Int? = nil
    @State private var reach = ReplyFrequencyList.page

    /// Gate 1 third follow-up 2026-11-18: the previous list's limit, stated.
    static func cutNote(listed: Int, total: Int?) -> String? {
        guard let total, total > listed else { return nil }
        return String(localized: "First \(listed) of \(total) senders. All of them are listed when “Complete lists (3.0)” is on in Settings ▸ Modules.")
    }

    /// Rows shown at first and added per "Show more" (a page size, not a cap).
    static let page = 8

    static func shown(total: Int, reach: Int) -> Int { min(total, reach) }

    var body: some View {
        let shown = Self.shown(total: senders.count, reach: reach)
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            ForEach(senders.prefix(shown), id: \.email) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: entry.email)
                        .font(Typography.caption1)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(entry.email)
                    Text("\(entry.count)")
                        .font(Typography.caption1)
                        .fontWeight(.medium)
                        .foregroundColor(AppColors.primary)
                        .padding(.horizontal, Spacing.xxSmall)
                        .padding(.vertical, 1)
                        .background(AppColors.primary.opacity(0.1))
                        .cornerRadius(CornerRadius.small)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: CountPhrase.row(entry.email, emails: entry.count)))
                .accessibilityIdentifier("sidebar.replyFrequency.row")
            }
            if shown < senders.count {
                Button {
                    reach += Self.page
                } label: {
                    Label("Show more (\(shown) of \(senders.count) senders)", systemImage: "ellipsis.circle")
                        .font(Typography.caption1)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.replyFrequency.more")
            } else if senders.count > Self.page {
                Button {
                    reach = Self.page
                } label: {
                    Label("Show fewer", systemImage: "chevron.up")
                        .font(Typography.caption1)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.replyFrequency.fewer")
            }
            if let note = Self.cutNote(listed: senders.count, total: total) {
                Label(note, systemImage: "info.circle")
                    .font(Typography.caption2)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sidebar.replyFrequency.limit")
            }
        }
    }
}
