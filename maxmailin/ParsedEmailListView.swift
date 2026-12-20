@testable import ArchiveCore
import SwiftUI
import UniformTypeIdentifiers
import TipKit

struct ParsedEmailListView: View {
    @ObservedObject var model: ParsedEmailListViewModel
    @Binding var selectedEmailIDs: Set<UUID>
    @EnvironmentObject var storeManager: StoreManager
    @Environment(AppStateManager.self) private var appState
    @ObservedObject private var forensicManager = ForensicManager.shared
    @ObservedObject private var personaManager = PersonaManager.shared
    @ObservedObject private var predictiveEngine = PredictiveCodingEngine.shared
    @ObservedObject private var custodianManager = CustodianManager.shared
    @AppStorage("enableAIFeatures") private var enableAIFeatures = true
    /// §3.3 R1: the AI labels toggle, the AI window, the Pro toggle and the
    /// PII report belong to Pages 2 and 3; the Archive list shows them only
    /// when those pages are on (owner, 2026-09-28).
    @Environment(ModuleRegistry.self) private var modules
    @FocusState private var isSearchFieldFocused: Bool
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
 

    /// The raw-source display text. Migrated archives may have NO stored raw
    /// MIME — never show a silent blank panel: reconstruct a readable RFC-822
    /// view from the saved headers + body and say so (`reconstructed`).
    /// Shows an email's source. A window email may not hold its raw source
    /// (memory budget): it is read from the archive first, so the real source
    /// is shown rather than a reconstruction.
    private func showRawSource(_ email: MBOXParser.RawEmail) {
        Task { @MainActor in
            var source = email
            if email.rawSource.isEmpty,
               let full = try? await ArchiveDataService.shared.fullEmails(ids: [email.id]).first {
                source = full
            }
            let display = rawSourceDisplay(for: source)
            activeSheet = .rawSource(display.text, reconstructed: display.reconstructed)
        }
    }

    private func rawSourceDisplay(for email: MBOXParser.RawEmail) -> (text: String, reconstructed: Bool) {
        let rawData = email.rawSource.data(using: .utf8) ?? Data()
        let kit = SwiftEmailMessage(rawSource: rawData)
        let kitString = kit.asRFC822String()
        if !kitString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (kitString, false)
        }
        if !email.rawSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (email.rawSource, false)
        }
        return (RFC822Reconstruction.build(headers: email.headers, body: email.plainBody), true)
    }

    private enum ActiveSheet: Identifiable {
        case stats
        case rawSource(String, reconstructed: Bool)

        var id: String {
            switch self {
            case .stats: return "stats"
            case .rawSource: return "rawSource"
            }
        }
    }

   


    @State private var activeSheet: ActiveSheet?
    @State private var hoveringEmailID: UUID? = nil
    @State private var showAnalyticsSheet = false
    @State private var showPIIReport = false
    @State private var quickFilterSent = false
    @State private var quickFilterReceived = false
    @State private var quickFilterAttachments = false
    @State private var quickFilterFlagged = false
    @State private var quickFilterUnreviewed = false
    @State private var quickFilterLargeEmails = false
    @State private var quickFilterPrivileged = false
    @State private var quickFilterHighPriority = false
    @State private var quickFilterHasLinks = false
    @State private var showSaveSearchAlert = false
    @State private var saveSearchName = ""
    @State private var showCleanupMode = false
    // Part G9: cleanup stats are store aggregates (SUM / GROUP BY), loaded by
    // cleanupModeView's .task — never derived from the resident preview.
    @State private var cleanupTotalSizeBytes = 0
    @State private var cleanupSenderRollups: [SQLiteEmailStore.SenderRollup] = []
    @State private var quickFilterAIImportant = false
    @State private var quickFilterAISuspicious = false
    @State private var quickFilterAINegative = false
    @State private var quickFilterAINewsletter = false
    @State private var quickFilterTagPersonal = false
    @State private var quickFilterTagTransactional = false
    @State private var quickFilterTagPromotional = false
    @State private var quickFilterTagAutomated = false
    @State private var quickFilterTagRelevant = false
    @State private var quickFilterTagPositive = false
    @State private var quickFilterTagPhishing = false
    @State private var quickFilterTagNeutral = false
    @State private var quickFilterTagIrrelevant = false
    @State private var quickFilterTagSuspicious = false
    @State private var quickFilterTagMediumPriority = false
    @State private var activeFilterTags: Set<String> = []
    @State private var manualOverrideTags: [UUID: Set<EmailQuickTag>] = [:]
    /// AI tags the user marked WRONG for a given email — hidden from display
    /// and filters. Persisted (with manual tags) so corrections survive
    /// relaunch; loaded once in loadTagCorrections().
    @State private var suppressedAITags: [UUID: Set<EmailQuickTag>] = [:]
    @State private var tagCorrectionsLoaded = false
    @State private var tagPopoverEmailID: UUID? = nil
    @State private var showPresetSaveAlert = false
    @State private var presetName = ""
    @AppStorage("savedFilterPresets") private var savedPresetsData: Data = Data()
    @AppStorage("aiTagsApplied") private var aiTagsApplied = false
    /// Advanced option (Settings → Display → Email List): show the gray
    /// "basic facts" pills (Sent / Received / Has Attachment). OFF by
    /// default — those facts are already visible on the row, so the default
    /// list shows pills only when they say something new (AI, evidence,
    /// manual labels).
    @AppStorage("showBasicTagPills") private var showBasicTagPills = false
    @State private var showTagsGuide = false
    @State private var showAdvancedOptions = false
    @AppStorage("showAdvancedFeatures") private var showAdvancedFeatures = false
    @AppStorage("personaFiltersInitialized") private var personaFiltersInitialized = false
    @State private var showAIPaywall = false
    /// AI smart filters a day on the Free plan (listed in Settings ▸ Health ▸ Limits).
    static let freeAIFilterLimit = 5
    @AppStorage("freeAIFilterUsageCount") private var aiFilterUsageCount: Int = 0
    @State private var listExportError: String?
    #if os(iOS)
    @State private var showShareSheet = false
    @State private var shareItems: [Any] = []
    #endif

    private var quickFilteredEmails: [MBOXParser.RawEmail] {
        model.visibleEmails.filter { email in
            // Sent/Received/Attachments chips compile to SQL (see
            // syncQuickFiltersToQuery) — visibleEmails is already
            // restricted, and the SQL flag knows about header-recovered
            // rows whose attachment METADATA is unrecoverable.
            if quickFilterFlagged {
                let tag = ForensicManager.shared.evidenceTags[email.id] ?? .none
                if tag != .flagged && tag != .suspicious { return false }
            }
            if quickFilterUnreviewed {
                let tag = ForensicManager.shared.evidenceTags[email.id] ?? .none
                if tag != .none { return false }
            }
            if quickFilterLargeEmails {
                let size = model.rawByteCount(email)
                if size < 100_000 { return false }
            }
            if quickFilterPrivileged {
                let tag = ForensicManager.shared.evidenceTags[email.id] ?? .none
                if tag != .privileged { return false }
            }
            // High Priority / AI Important / Suspicious / Negative /
            // Newsletter compile to SQL over persisted derived records (see
            // syncQuickFiltersToQuery) — no in-window re-check, which would
            // disagree with the persisted scores and drop SQL matches.
            if quickFilterHasLinks {
                let body = email.plainBody.lowercased()
                if !body.contains("http://") && !body.contains("https://") && !body.contains("www.") { return false }
            }

            let active = activeTags(for: email)
            let activeSet = Set(active)
            if quickFilterTagPersonal && !activeSet.contains(.personal) { return false }
            if quickFilterTagTransactional && !activeSet.contains(.transactional) { return false }
            if quickFilterTagPromotional && !activeSet.contains(.promotional) { return false }
            if quickFilterTagAutomated && !activeSet.contains(.automated) { return false }
            if quickFilterTagRelevant && !activeSet.contains(.relevant) { return false }
            if quickFilterTagPositive && !activeSet.contains(.positive) { return false }
            if quickFilterTagPhishing && !activeSet.contains(.phishing) { return false }
            if quickFilterTagNeutral && !activeSet.contains(.neutral) { return false }
            if quickFilterTagIrrelevant && !activeSet.contains(.irrelevant) { return false }
            if quickFilterTagSuspicious && !activeSet.contains(.suspicious) { return false }
            if quickFilterTagMediumPriority && !activeSet.contains(.mediumPriority) { return false }
            return true
        }
    }

    private var quickFilteredThreads: [EmailThread] {
        let hasQuickFilter = quickFilterSent || quickFilterReceived || quickFilterAttachments || quickFilterFlagged || quickFilterUnreviewed || quickFilterLargeEmails || quickFilterPrivileged || quickFilterHighPriority || quickFilterHasLinks || quickFilterAIImportant || quickFilterAISuspicious || quickFilterAINegative || quickFilterAINewsletter || quickFilterTagPersonal || quickFilterTagTransactional || quickFilterTagPromotional || quickFilterTagAutomated || quickFilterTagRelevant || quickFilterTagPositive || quickFilterTagPhishing || quickFilterTagNeutral || quickFilterTagIrrelevant || quickFilterTagSuspicious || quickFilterTagMediumPriority
        guard hasQuickFilter else { return model.emailThreads }
        let allowedIDs = Set(quickFilteredEmails.map(\.id))
        return model.emailThreads.compactMap { thread in
            let filteredReplies = thread.replies.filter { allowedIDs.contains($0.id) }
            let rootIncluded = allowedIDs.contains(thread.root.id)
            if !rootIncluded && filteredReplies.isEmpty { return nil }
            if rootIncluded {
                return EmailThread(id: thread.id, subject: thread.subject, root: thread.root, replies: filteredReplies)
            }
            guard let firstReply = filteredReplies.first else { return nil }
            return EmailThread(id: thread.id, subject: thread.subject, root: firstReply, replies: Array(filteredReplies.dropFirst()))
        }
    }

    #if os(macOS)
    /// One inspector serves stats / raw source / analytics — whichever was
    /// requested last; closing it clears every request.
    private var detailInspectorPresented: Binding<Bool> {
        Binding(
            get: { activeSheet != nil || showAnalyticsSheet || showPIIReport },
            set: { shown in
                if !shown {
                    activeSheet = nil
                    showAnalyticsSheet = false
                    showPIIReport = false
                }
            }
        )
    }

    @ViewBuilder
    private var detailInspectorContent: some View {
        if let sheet = activeSheet {
            switch sheet {
            case .stats:
                ReplyStatsView(onClose: { activeSheet = nil },
                               senderEmail: model.viewModel.senderEmail)
            case .rawSource(let rfc822, let reconstructed):
                RawSourceView(rawText: rfc822, reconstructed: reconstructed,
                              onClose: { activeSheet = nil })
            }
        } else if showAnalyticsSheet {
            EmailAnalyticsView(onClose: { showAnalyticsSheet = false },
                               query: model.currentArchiveQuery)
        } else if showPIIReport {
            PIIReportView(query: model.currentArchiveQuery,
                          onClose: { showPIIReport = false })
        }
    }
    #endif

    // MARK: - UI
    var body: some View {
        #if os(iOS)
        iOSBody
        #else
        macOSBody
            // Named here, on the list's own container: a label on the pane
            // outside did not reach it (accessibility audit, 2026-10-13).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Email list"))
        #endif
    }

    #if os(iOS)
    @State private var showIOSFilters = false

    private var iOSBody: some View {
        VStack(spacing: 0) {
            iOSSearchBar
            if showIOSFilters {
                quickFilterBar
                    .motionSafeTransition(.move(edge: .top).combined(with: .opacity))
            }
            contentView
        }
        .background(Color(.systemGroupedBackground))
        .animation(.easeInOut(duration: 0.25), value: showIOSFilters)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .stats:
                ReplyStatsView(senderEmail: model.viewModel.senderEmail)
            case .rawSource(let rfc822, let reconstructed):
                RawSourceView(rawText: rfc822, reconstructed: reconstructed)
            }
        }
        .sheet(isPresented: $showAnalyticsSheet) {
            EmailAnalyticsView(query: model.currentArchiveQuery)
        }
        // ⋯ ▸ PII Report set this flag, but this iPhone layout had no sheet for it.
        .sheet(isPresented: $showPIIReport) {
            PIIReportView(query: model.currentArchiveQuery)
                .presentationDetents([.large])
        }
        #if !DEBUG && !ENTERPRISE_EDITION
        .sheet(isPresented: $showAIPaywall) {
            PaywallView()
                .environmentObject(storeManager)
        }
        #endif
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: shareItems)
        }
        .alert("Export Error", isPresented: Binding(get: { listExportError != nil }, set: { if !$0 { listExportError = nil } })) {
            Button("OK") { listExportError = nil }
        } message: {
            Text(listExportError ?? "An unknown error occurred.")
        }
        .alert(String(localized: "Could not open the attachment"),
               isPresented: Binding(get: { model.evidenceOpenFailure != nil }, set: { if !$0 { model.evidenceOpenFailure = nil } })) {
            Button("OK", role: .cancel) { model.evidenceOpenFailure = nil }
        } message: {
            Text(model.evidenceOpenFailure ?? "")
        }
    }

    private var iOSSearchBar: some View {
        VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                TextField(model.isNaturalLanguageMode ? String(localized: "Ask naturally...") : String(localized: "Search emails..."), text: $model.searchText)
                    .font(.subheadline)
                    .focused($isSearchFieldFocused)
                    .onChange(of: model.searchText) { _, newValue in
                        model.searchTextDidChange()
                        if !newValue.isEmpty {
                            Task { await SearchSyntaxTip.searchUsed.donate() }
                        }
                    }
                    .onChange(of: model.isSearchFocused) { _, newValue in
                        if newValue {
                            isSearchFieldFocused = true
                            model.isSearchFocused = false
                        }
                    }
                    .onChange(of: modules.isEnabled(.aiInsights), initial: true) { _, aiOn in
                        if !aiOn && model.isNaturalLanguageMode { model.isNaturalLanguageMode = false }
                    }
                if !model.isNaturalLanguageMode { SearchOperatorsHelpButton() }   // WORD-04
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                        model.hasAttachmentFilter = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemFill))
            .cornerRadius(10)

            ListSearchOptions(model: model)

            Button {
                withAnimation { showIOSFilters.toggle() }
            } label: {
                Image(systemName: showIOSFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title3)
                    .foregroundColor(hasAnyQuickFilterActive ? .accentColor : .secondary)
            }
            .accessibilityLabel(String(localized: "Filters"))
            .accessibilityValue(hasAnyQuickFilterActive ? String(localized: "On") : String(localized: "Off"))

            Menu {
                // Natural-language search is an AI Insights feature; the
                // Archive-only page keeps keyword search.
                if modules.isEnabled(.aiInsights) {
                    Button { model.isNaturalLanguageMode.toggle() } label: {
                        Label(model.isNaturalLanguageMode ? "Keyword Search" : "Natural Language", systemImage: model.isNaturalLanguageMode ? "text.magnifyingglass" : "brain")
                    }
                }
                Button { model.groupByThread.toggle() } label: {
                    Label(model.groupByThread ? String(localized: "Ungroup Threads") : String(localized: "Group by Thread"), systemImage: "bubble.left.and.bubble.right")
                }
                // WORD-01: named here too — the bar shows only its icon on iPhone.
                if modules.isOn(.searchQueryModel) {
                    Button { model.showAdvancedSearch = true } label: {
                        Label("Advanced Search…", systemImage: "text.magnifyingglass")
                    }
                }
                Divider()
                ForEach(ParsedEmailListViewModel.SortOption.allCases, id: \.self) { option in
                    Button {
                        model.sortBy = option
                        model.applyFilters()
                    } label: {
                        if model.sortBy == option {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
                Divider()
                if totalAttachments > 0 {
                    Button { downloadAllAttachments() } label: {
                        Label("Export Attachments (\(totalAttachments))", systemImage: "arrow.down.circle")
                    }
                }
                if !model.visibleEmails.isEmpty {
                    Menu {
                        unifiedExportSections
                    } label: {
                        Label("Export…", systemImage: "square.and.arrow.up")
                    }
                }
                if modules.isEnabled(.aiInsights) {
                    Button { showAnalyticsSheet = true } label: {
                        Label("Analytics", systemImage: "chart.bar.xaxis")
                    }
                }
                Button { showPIIReport = true } label: {
                    Label("PII Report", systemImage: "person.text.rectangle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
            // Read aloud as what it holds, not as "ellipsis circle".
            .accessibilityLabel(String(localized: "List actions"))
            .accessibilityHint(String(localized: "Sort, group, export and reports for the emails in the list."))
        }

        ListAppliedAdvancedSearch(model: model)

        // Part P: user-visible search caveats — never silently truncated.
        if let notice = model.searchNotice {
            Label(notice, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.readableOrange)
                .accessibilityLabel("Search notice: \(notice)")
        }

        // S0: index coverage is a different caveat from `searchNotice` (which
        // is about the QUERY). This one is about the CORPUS: some messages are
        // indexed only in part, so a miss is not proof of absence.
        SearchCoverageBadge(isQueryActive: !model.searchText.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
    #endif

    private var macOSBody: some View {
        VStack(spacing: Spacing.xxSmall) {
            headerView
            quickFilterBar
            Divider()
            contentView

            if totalAttachments > 0 || !model.visibleEmails.isEmpty {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.xxSmall) {
                        if totalAttachments > 0 {
                            Button {
                                downloadAllAttachments()
                            } label: {
                                Label("Attachments (\(totalAttachments))", systemImage: "arrow.down.circle.fill")
                                    .font(Typography.caption1)
                            }
                            .buttonStyle(CompactPrimaryButtonStyle())
                            .controlSize(.small)
                            .help("Save all attachments in the filtered emails to a folder")
                        }

                        if !model.visibleEmails.isEmpty {
                            Menu {
                                unifiedExportSections
                            } label: {
                                Label("Export", systemImage: "square.and.arrow.up")
                                    .font(Typography.caption1)
                            }
                            .controlSize(.small)
                            .fixedSize()
                            .help("Export the filtered email list — documents, per-email files, contacts, events")
                            .accessibilityLabel("Export filtered emails")
                        }

                        // §3.3 R1: Email Analytics (sentiment + NLP) is a Page 2 tool.
                        if modules.isEnabled(.aiInsights) {
                        Button {
                            showAnalyticsSheet = true
                        } label: {
                            Label(personaManager.config.showAnalyticsProminent ? String(localized: "Discover Patterns") : String(localized: "Analytics"),
                                  systemImage: personaManager.config.showAnalyticsProminent ? "sparkle.magnifyingglass" : "chart.bar.xaxis")
                                .font(personaManager.config.showAnalyticsProminent ? .footnote : .caption)
                                .fontWeight(.semibold)
                                // White on purple→blue; black on the light orange→pink fill.
                                .foregroundStyle(personaManager.config.showAnalyticsProminent ? Color.white : Color.black)
                                .padding(.horizontal, personaManager.config.showAnalyticsProminent ? 14 : 10)
                                .padding(.vertical, personaManager.config.showAnalyticsProminent ? 7 : 5)
                                .background(
                                    LinearGradient(
                                        colors: personaManager.config.showAnalyticsProminent ? [.purple, .blue] : [.orange, .pink],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Email analytics")
                        }

                        if modules.isEnabled(.professional) {
                            Button {
                                showPIIReport = true
                            } label: {
                                Label("PII", systemImage: "person.text.rectangle")
                                    .font(Typography.caption1)
                            }
                            .controlSize(.small)
                            .help("Scan the current filter for personally identifiable information — emails, phones, cards, SSNs, IPs — with a CSV export")
                            .accessibilityLabel("PII report")
                        }

                        if enableAIFeatures, modules.isEnabled(.aiInsights) {
                            AIWindowButton(model: model)
                                .environmentObject(storeManager)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.vertical, Spacing.xxxSmall)
                .padding(.horizontal, Spacing.xxSmall)
            }
        }
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, Spacing.xxSmall)
        .background(AppColors.backgroundPrimary)
        // macOS: stats / raw source / analytics live in a native resizable
        // inspector panel (the modern macOS detail affordance) instead of
        // modal sheets; iOS keeps sheets, its native pattern.
        #if os(macOS)
        .inspector(isPresented: detailInspectorPresented) {
            detailInspectorContent
                .inspectorColumnWidth(min: 380, ideal: 480, max: 720)
        }
        #else
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .stats:
                ReplyStatsView(senderEmail: model.viewModel.senderEmail)
                    .presentationDetents([.large])
            case .rawSource(let rfc822, let reconstructed):
                RawSourceView(rawText: rfc822, reconstructed: reconstructed)
                    .presentationDetents([.large])
            }
        }
        .sheet(isPresented: $showAnalyticsSheet) {
            EmailAnalyticsView(query: model.currentArchiveQuery)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showPIIReport) {
            PIIReportView(query: model.currentArchiveQuery)
                .presentationDetents([.large])
        }
        #endif
        #if !DEBUG && !ENTERPRISE_EDITION
        .sheet(isPresented: $showAIPaywall) {
            PaywallView()
                .environmentObject(storeManager)
        }
        #endif
        .alert("Save Search", isPresented: $showSaveSearchAlert) {
            TextField("Search name", text: $saveSearchName)
            Button("Save") {
                model.saveCurrentSearch(name: saveSearchName.isEmpty ? model.searchText : saveSearchName)
                saveSearchName = ""
            }
            Button("Cancel", role: .cancel) { saveSearchName = "" }
        } message: {
            Text("Give this search a name for quick access later.")
        }
        .alert("Export Error", isPresented: Binding(get: { listExportError != nil }, set: { if !$0 { listExportError = nil } })) {
            Button("OK") { listExportError = nil }
        } message: {
            Text(listExportError ?? "An unknown error occurred.")
        }
        .alert(String(localized: "Could not open the attachment"),
               isPresented: Binding(get: { model.evidenceOpenFailure != nil }, set: { if !$0 { model.evidenceOpenFailure = nil } })) {
            Button("OK", role: .cancel) { model.evidenceOpenFailure = nil }
        } message: {
            Text(model.evidenceOpenFailure ?? "")
        }
        #if os(iOS)
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: shareItems)
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    activeSheet = .stats
                } label: {
                    Label("Reply Stats", systemImage: "chart.bar")
                }
            }
        }
    }


    // MARK: - Header
    private var headerView: some View {
        VStack(spacing: Spacing.xxSmall) {
            HStack(spacing: Spacing.xSmall) {
                Text(personaListTitle)
                    .font(.system(.headline, design: .rounded))
                    .fontWeight(.bold)

                if !model.visibleEmails.isEmpty {
                    // Part G3: unfiltered → store-backed archive total; filtered
                    // → the visible (preview-backed) list count.
                    Text("\(model.displayedEmailCount)")
                        .font(.system(.caption, design: .rounded))
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(AppColors.primary)
                        .clipShape(Capsule())
                    // WIN-04: a chip or pinned filter narrows only the loaded emails.
                    if model.isNarrowedWithinLoaded {
                        Text("of \(model.loadedEmailCount) loaded")
                            .font(.system(.caption2, design: .rounded))
                            .foregroundColor(AppColors.secondary)
                            .help("These filters work on the emails loaded so far. Scroll on, or clear them, to see more.")
                    }
                    // PERF-02: the page is shown before the exact total is counted.
                    if model.isCountingTotal {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel(Text("Counting archived messages…"))
                    } else if model.totalCountFailed {
                        Button(String(localized: "Retry")) {
                            Task { await model.retryTotalCount() }
                        }
                        .controlSize(.mini)
                        .accessibilityLabel(Text("Retry"))
                        .accessibilityHint(Text("Counting archived messages…"))
                    }
                }

                Spacer()

                Toggle(isOn: $model.groupByThread) {
                    Label {
                        #if os(macOS)
                        Text("Threads")
                        #else
                        EmptyView()
                        #endif
                    } icon: {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                    .font(Typography.caption1)
                }
                .toggleStyle(.button)
                #if os(macOS)
                .help("Group replies with their original message so each conversation is one row — click a thread to expand it")
                #endif
                .accessibilityLabel("Group by thread")
                .accessibilityHint("Toggle conversation threading")
                .accessibilityAddTraits(model.groupByThread ? .isSelected : [])

                Menu {
                    ForEach(ParsedEmailListViewModel.SortOption.allCases, id: \.self) { option in
                        Button {
                            model.sortBy = option
                            model.applyFilters()
                        } label: {
                            if model.sortBy == option {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.footnote)
                        Image(systemName: "chevron.up.chevron.down")
                            .scaledFont(size: 8)
                            .foregroundColor(.secondary)
                    }
                }
                #if os(macOS)
                .help("Sort the whole archive — newest/oldest, subject A→Z, largest first, or AI priority")
                #endif
                .accessibilityLabel("Sort order: \(model.sortBy.label)")
            }

            // Free plan: the reachable and total counts apart, with the upgrade right there (the
            // same notice and strings as the three-pane list). Rows past the limit stay in the
            // archive; a purchase unlocks them.
            if let total = model.accessLimitedTotal {
                Button {
                    storeManager.requestPurchase(
                        .personal,
                        feature: String(localized: "Full Archive"),
                        reason: "The Free plan works with the newest \(StoreManager.freeEmailLimit) emails of your archive: \(model.displayedEmailCount) of these \(total) emails are among them. Personal and Professional include all of them.",
                        target: .main)
                } label: {
                    Label("\(model.displayedEmailCount) of \(total) emails in the Free plan · Unlock Full Archive",
                          systemImage: "lock.fill")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("The Free plan works with the newest \(StoreManager.freeEmailLimit) emails of your archive. Personal and Professional include the whole archive.")
                .accessibilityIdentifier("classic.list.accessLimit")
            }

            HStack(spacing: Spacing.xSmall) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .fontWeight(.medium)
                    .foregroundColor(AppColors.secondary)
                TextField(model.isNaturalLanguageMode ? {
                    #if os(iOS)
                    return String(localized: "Ask naturally...")
                    #else
                    return "Ask naturally, e.g. \"John's emails from last week with attachments\""
                    #endif
                }() : {
                    #if os(iOS)
                    return String(localized: "Search emails...")
                    #else
                    return "Search — try from:name, AND/OR/NOT, \"exact phrase\", or /regex/"
                    #endif
                }(), text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(.footnote)
                    .focused($isSearchFieldFocused)
                    .help(model.isNaturalLanguageMode
                          ? "Ask in plain words — e.g. “invoices from Priya last March” — mailin turns it into a search"
                          : "Searches subjects, senders and full text across the whole archive. Power operators: from: to: subject: tag: type:sent has:attachment in:attachments before:2024-01-01 — quotes for exact phrases")
                    .accessibilityLabel(model.isNaturalLanguageMode ? String(localized: "Natural language search") : String(localized: "Search emails"))
                    .accessibilityHint(model.isNaturalLanguageMode ? String(localized: "Type a natural language query to filter emails") : String(localized: "Supports operators: from:, to:, subject:, has:attachment, before:, after:"))
                    .onChange(of: model.searchText) { _, newValue in
                        model.searchTextDidChange()
                        if !newValue.isEmpty {
                            Task { await SearchSyntaxTip.searchUsed.donate() }
                        }
                    }
                    .onChange(of: model.isSearchFocused) { _, newValue in
                        if newValue {
                            isSearchFieldFocused = true
                            model.isSearchFocused = false
                        }
                    }
                    // Natural-language mode belongs to AI Insights: when that
                    // page is off the switch is hidden and the mode cannot stay
                    // on (owner, 2026-09-28 — "NL" showed on Archive-only).
                    .onChange(of: modules.isEnabled(.aiInsights), initial: true) { _, aiOn in
                        if !aiOn && model.isNaturalLanguageMode { model.isNaturalLanguageMode = false }
                    }

                if !model.isNaturalLanguageMode { SearchOperatorsHelpButton() }   // WORD-04

                if modules.isEnabled(.aiInsights) {
                Button {
                    model.isNaturalLanguageMode.toggle()
                    if !model.searchText.isEmpty {
                        model.searchTextDidChange()
                    }
                } label: {
                    Text("NL")
                        .font(.system(.caption2, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(model.isNaturalLanguageMode ? .white : AppColors.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(model.isNaturalLanguageMode ? AppColors.primary : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(model.isNaturalLanguageMode ? Color.clear : AppColors.secondary.opacity(0.5), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help(model.isNaturalLanguageMode ? String(localized: "Switch to keyword search") : String(localized: "Switch to natural language search"))
                #endif
                .accessibilityLabel(model.isNaturalLanguageMode ? String(localized: "Natural language mode active") : String(localized: "Enable natural language mode"))
                }

                ListSearchOptions(model: model)

                if !model.searchText.isEmpty {
                    Button {
                        showSaveSearchAlert = true
                    } label: {
                        Image(systemName: "bookmark.fill")
                            .foregroundColor(AppColors.primary)
                    }
                    .accessibilityLabel("Save search")
                    .buttonStyle(.plain)
                    #if os(macOS)
                    .help("Save this query for one-click reuse — saved searches also feed the weekly digest")
                    #endif
                    .accessibilityLabel("Save current search")

                    Button {
                        model.searchText = ""
                        model.hasAttachmentFilter = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(AppColors.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }

                if !model.savedSearches.isEmpty {
                    Menu {
                        // SEARCH-02: a search saved with Advanced Search
                        // conditions runs from the archive sidebar, where the
                        // conditions apply; this box would run only its words.
                        ForEach(model.savedSearches.filter { $0.spec?.isEmpty ?? true }) { search in
                            Button {
                                model.searchText = search.query
                            } label: {
                                Label(search.name, systemImage: "bookmark")
                            }
                        }
                        Divider()
                        Menu("Remove") {
                            ForEach(model.savedSearches) { search in
                                Button(role: .destructive) {
                                    model.deleteSavedSearch(search)
                                } label: {
                                    Text(search.name)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "bookmark")
                            .foregroundColor(AppColors.secondary)
                    }
                    .buttonStyle(.plain)
                    #if os(macOS)
                    .help("Run one of your saved searches — the query fills in and the list updates instantly")
                    #endif
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xxSmall)
            .adaptiveGlass(in: RoundedRectangle(cornerRadius: CornerRadius.medium))

            ListAppliedAdvancedSearch(model: model)
                .padding(.horizontal, Spacing.small)

            // S0: an absent search hit must never be indistinguishable from
            // "that phrase is not in the archive". Renders nothing when
            // coverage is complete, which is the normal case.
            SearchCoverageBadge(isQueryActive: !model.searchText.isEmpty)
                .padding(.horizontal, Spacing.small)

            // NL mode: echo what the AI understood so the user can verify
            // the interpretation (and see that filtering is in progress).
            if model.isNaturalLanguageMode && !model.searchText.isEmpty {
                HStack(spacing: Spacing.xxSmall) {
                    if model.isInterpretingNL {
                        ProgressView()
                            .controlSize(.mini)
                        Text(NLQueryInterpreter.isModelBacked
                             ? "Apple Intelligence is reading your request…"
                             : "Interpreting your request…")
                            .font(Typography.caption2)
                            .foregroundColor(AppColors.secondary)
                    } else if let intent = model.nlIntent {
                        Image(systemName: NLQueryInterpreter.isModelBacked ? "sparkles" : "text.magnifyingglass")
                            .font(.caption2)
                            .foregroundColor(AppColors.primary)
                        Text("Searching: \(intent.summary)")
                            .font(Typography.caption2)
                            .foregroundColor(AppColors.secondary)
                            .lineLimit(1)
                            .help("How your request was understood — refine the wording if this isn't what you meant")
                    } else {
                        Image(systemName: "questionmark.circle")
                            .font(.caption2)
                            .foregroundColor(.readableOrange)
                        Text("Couldn't find filters in that — try naming a person, topic, or time period")
                            .font(Typography.caption2)
                            .foregroundColor(AppColors.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, Spacing.small)
            }

            // Part P: user-visible search caveats (regex cap truncation /
            // attachment filename-only matching) — never silently truncated.
            if let notice = model.searchNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.readableOrange)
                    .padding(.horizontal, Spacing.small)
                    .accessibilityLabel("Search notice: \(notice)")
            }
        }
    }

    // MARK: - AI Filter Helpers

    private var hasAnyAIFilter: Bool {
        let cfg = personaManager.config.showQuickFilters
        return cfg.contains(.aiImportant) || cfg.contains(.aiSuspicious) || cfg.contains(.aiNegative) || cfg.contains(.aiNewsletter)
    }

    private var hasAnyQuickFilterActive: Bool {
        quickFilterSent || quickFilterReceived || quickFilterAttachments || quickFilterFlagged || quickFilterUnreviewed || quickFilterLargeEmails || quickFilterPrivileged || quickFilterHighPriority || quickFilterHasLinks || quickFilterAIImportant || quickFilterAISuspicious || quickFilterAINegative || quickFilterAINewsletter || quickFilterTagPersonal || quickFilterTagTransactional || quickFilterTagPromotional || quickFilterTagAutomated || quickFilterTagRelevant || quickFilterTagPositive || quickFilterTagPhishing || quickFilterTagNeutral || quickFilterTagIrrelevant || quickFilterTagSuspicious || quickFilterTagMediumPriority
    }

    /// Push the SQL-capable chips into the compiled archive query (the
    /// other chips stay window refinements — they filter derived/AI state).
    private func syncQuickFiltersToQuery() {
        model.quickTypeFilter = quickFilterSent && !quickFilterReceived ? "sent"
            : (quickFilterReceived && !quickFilterSent ? "received" : nil)
        model.hasAttachmentFilter = quickFilterAttachments
        // AI chips: archive-wide via persisted derived records. High
        // Priority (>=4) wins over AI Important (>=3) when both are on.
        model.quickMinPriority = quickFilterHighPriority ? 4 : (quickFilterAIImportant ? 3 : nil)
        model.quickPhishingOnly = quickFilterAISuspicious
        model.quickNegativeOnly = quickFilterAINegative
        model.quickNewsletterOnly = quickFilterAINewsletter
        model.applyFilters()
    }

    private func clearAllQuickFilters() {
        quickFilterSent = false
        quickFilterReceived = false
        quickFilterAttachments = false
        quickFilterFlagged = false
        quickFilterUnreviewed = false
        quickFilterLargeEmails = false
        quickFilterPrivileged = false
        quickFilterHighPriority = false
        quickFilterHasLinks = false
        quickFilterAIImportant = false
        quickFilterAISuspicious = false
        quickFilterAINegative = false
        quickFilterAINewsletter = false
        quickFilterTagPersonal = false
        quickFilterTagTransactional = false
        quickFilterTagPromotional = false
        quickFilterTagAutomated = false
        quickFilterTagRelevant = false
        quickFilterTagPositive = false
        quickFilterTagPhishing = false
        quickFilterTagNeutral = false
        quickFilterTagIrrelevant = false
        quickFilterTagSuspicious = false
        quickFilterTagMediumPriority = false
        syncQuickFiltersToQuery()
        activeFilterTags.removeAll()
    }

    private func aiFilterBinding(for binding: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { binding.wrappedValue },
            set: { newValue in
                if newValue && !storeManager.isPremium {
                    if aiFilterUsageCount >= Self.freeAIFilterLimit {
                        showAIPaywall = true
                        return
                    }
                    aiFilterUsageCount += 1
                }
                binding.wrappedValue = newValue
            }
        )
    }

    // MARK: - Quick Filter Bar
    private var quickFilterBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.xSmall) {
                    ForEach(activeFilterChips, id: \.key) { chip in
                        let isAIChip = Self.aiFilterKeys.contains(chip.key)
                        if !isAIChip || (aiTagsApplied && modules.isEnabled(.aiInsights)) {
                            DismissableFilterChip(
                                label: chip.label,
                                icon: chip.icon,
                                color: isAIChip ? chip.color.opacity(aiTagsApplied ? 1 : 0.4) : chip.color,
                                isActive: filterBinding(for: chip.key),
                                onRemove: { removeFilterChip(chip.key) }
                            )
                        }
                    }
                }
                .padding(.horizontal, Spacing.xSmall)
            }

            HStack(spacing: 4) {
                Button {
                    showTagsGuide = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .scaledFont(size: 11)
                        .foregroundColor(AppColors.secondary)
                }
                .accessibilityLabel("Tags guide")
                .buttonStyle(.plain)
                #if os(macOS)
                .help("What do the AI / labels mean? Opens the plain-language guide to email labels")
                #endif
                .accessibilityLabel("Explain email labels")

                Button {
                    showAdvancedOptions = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .scaledFont(size: 10)
                        .foregroundColor(showBasicTagPills ? AppColors.primary : AppColors.secondary)
                }
                .accessibilityLabel("Advanced options")
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Advanced options — choose which label pills the list shows")
                #endif
                .accessibilityLabel("Advanced label options")
                .popover(isPresented: $showAdvancedOptions, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Text("Advanced Options")
                            .font(Typography.headline)
                        HStack(spacing: Spacing.xxSmall) {
                            Toggle("Show fact labels (advanced)", isOn: $showBasicTagPills)
                                .disabled(!showAdvancedFeatures)
                            HelpDot(text: showAdvancedFeatures
                                ? "Also show gray pills for plain facts (Sent, Received, Has Attachment) on every row. Off keeps the list clean — those facts are already visible elsewhere."
                                : "Fact labels are an advanced feature — turn on Pro (the gear button) first, then this switch shows gray pills for plain facts (Sent, Received, Has Attachment).")
                        }
                        Divider()
                        Button {
                            showAdvancedOptions = false
                            showTagsGuide = true
                        } label: {
                            Label("What do these labels mean?", systemImage: "questionmark.circle")
                        }
                    }
                    .padding(Spacing.medium)
                    .frame(width: 300)
                }

                if modules.isEnabled(.aiInsights) {
                Button {
                    aiTagsApplied.toggle()
                    Task { await AIToggleTip.filtersUsed.donate() }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: aiTagsApplied ? "brain.fill" : "brain")
                            .scaledFont(size: 10)
                        Text(aiTagsApplied ? String(localized: "AI On") : "AI")
                            .scaledFont(size: 9, weight: .medium)
                    }
                    .foregroundColor(aiTagsApplied ? .white : AppColors.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(aiTagsApplied ? AppColors.primary : AppColors.primary.opacity(0.1))
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)
                .popoverTip(AIToggleTip(), arrowEdge: .bottom)
                .popoverTip(EmailTagsTip(), arrowEdge: .bottom)
                .contextMenu {
                    Toggle("Show basic fact pills (Sent / Received / Attachment)", isOn: $showBasicTagPills)
                    Button {
                        showTagsGuide = true
                    } label: {
                        Label("What do these labels mean?", systemImage: "questionmark.circle")
                    }
                }
                #if os(macOS)
                .help(aiTagsApplied
                      ? "AI labels are ON — every email shows what the AI thinks it is (category, mood, priority, phishing). Click to show plain facts only."
                      : "Turn ON AI labels — the on-device AI marks each email's category, mood, priority and phishing risk. Analysis is saved on this Mac; nothing goes online.")
                #endif
                }

                if modules.isEnabled(.professional) {
                Button {
                    showAdvancedFeatures.toggle()
                    Task { await ProToggleTip.filtersUsed.donate() }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: showAdvancedFeatures ? "gearshape.fill" : "gearshape")
                            .scaledFont(size: 10)
                        Text(showAdvancedFeatures ? String(localized: "Pro") : String(localized: "Pro"))
                            .scaledFont(size: 9, weight: .medium)
                    }
                    .foregroundColor(showAdvancedFeatures ? .white : AppColors.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(showAdvancedFeatures ? AppColors.secondary : AppColors.secondary.opacity(0.1))
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)
                .popoverTip(ProToggleTip(), arrowEdge: .bottom)
                #if os(macOS)
                .help(showAdvancedFeatures ? String(localized: "Advanced features visible — click to simplify") : String(localized: "Show forensic, legal & advanced features"))
                #endif
                }

                addFilterMenu

                presetMenu

                if hasAnyQuickFilterActive {
                    Button {
                        clearAllQuickFilters()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(AppColors.secondary)
                    }
                    .accessibilityLabel("Clear filters")
                    .buttonStyle(.plain)
                    #if os(macOS)
                    .help("Turn off every active filter chip and show the full list again")
                    #endif
                }
            }
            .padding(.trailing, Spacing.xSmall)
        }
        .onAppear {
            initializePersonaFilters()
            loadTagCorrections()
            Task { await EmailTagsTip.listSeen.donate() }
        }
        .sheet(isPresented: $showTagsGuide) {
            FeatureTutorialSheet(tutorial: .emailTags, isPresented: $showTagsGuide)
        }
        .onChange(of: personaFiltersInitialized) { _, newValue in
            if !newValue { initializePersonaFilters() }
        }
        .alert("Save Preset", isPresented: $showPresetSaveAlert) {
            TextField("Preset name", text: $presetName)
            Button("Save") { saveCurrentPreset() }
            Button("Cancel", role: .cancel) { presetName = "" }
        } message: {
            Text("Enter a name for this filter preset.")
        }
    }

    private static let aiFilterKeys: Set<String> = [
        "personal", "transactional", "newsletter", "promotional", "automated",
        "positive", "negative", "neutral",
        "highPriority", "mediumPriority", "important",
        "phishing", "aiSuspicious"
    ]

    private static let advancedFilterKeys: Set<String> = [
        "privileged", "relevant", "irrelevant", "flagged", "suspicious",
        "unreviewed", "cleanup"
    ]

    private func initializePersonaFilters() {
        guard !personaFiltersInitialized else { return }
        personaFiltersInitialized = true

        let persona = personaManager.selectedPersona
        switch persona {
        case .forensic:
            activeFilterTags = ["sent", "received", "flagged", "suspicious", "relevant", "unreviewed"]
            showAdvancedFeatures = true
            aiTagsApplied = true
        case .legal:
            activeFilterTags = ["privileged", "relevant", "irrelevant", "attachments"]
            showAdvancedFeatures = true
            aiTagsApplied = false
        case .itAdmin:
            activeFilterTags = ["sent", "received", "attachments", "phishing", "highPriority"]
            showAdvancedFeatures = false
            aiTagsApplied = true
        case .journalist:
            activeFilterTags = ["sent", "received", "personal", "negative", "positive"]
            showAdvancedFeatures = false
            aiTagsApplied = true
        case .researcher:
            activeFilterTags = ["sent", "received", "attachments", "flagged"]
            showAdvancedFeatures = false
            aiTagsApplied = true
        case .personal:
            activeFilterTags = ["sent", "received", "attachments"]
            showAdvancedFeatures = false
            aiTagsApplied = false
        case .general:
            activeFilterTags = ["sent", "received", "attachments", "highPriority"]
            showAdvancedFeatures = false
            aiTagsApplied = false
        }
    }

    private struct FilterChipInfo: Identifiable {
        let key: String
        let label: String
        let icon: String
        let color: Color
        let section: String
        var id: String { key }
    }

    private static let allFilterChips: [FilterChipInfo] = [
        FilterChipInfo(key: "sent", label: String(localized: "Sent"), icon: "arrow.up.right", color: .blue, section: "Type"),
        FilterChipInfo(key: "received", label: String(localized: "Received"), icon: "arrow.down.left", color: .teal, section: "Type"),
        FilterChipInfo(key: "attachments", label: String(localized: "Attachments"), icon: "paperclip", color: .brown, section: "Type"),
        FilterChipInfo(key: "hasLinks", label: String(localized: "Has Links"), icon: "link", color: .indigo, section: "Type"),
        FilterChipInfo(key: "largeEmails", label: String(localized: "Large Emails"), icon: "arrow.up.circle", color: .orange, section: "Type"),

        FilterChipInfo(key: "personal", label: String(localized: "Personal"), icon: "person.fill", color: .cyan, section: "Category"),
        FilterChipInfo(key: "transactional", label: String(localized: "Transactional"), icon: "creditcard", color: .indigo, section: "Category"),
        FilterChipInfo(key: "newsletter", label: String(localized: "Newsletters"), icon: "newspaper.fill", color: .mint, section: "Category"),
        FilterChipInfo(key: "promotional", label: String(localized: "Promotional"), icon: "megaphone", color: .pink, section: "Category"),
        FilterChipInfo(key: "automated", label: String(localized: "Automated"), icon: "gearshape", color: .gray, section: "Category"),

        FilterChipInfo(key: "relevant", label: String(localized: "Relevant"), icon: "checkmark.seal.fill", color: .green, section: "Evidence"),
        FilterChipInfo(key: "privileged", label: String(localized: "Privileged"), icon: "lock.shield.fill", color: .orange, section: "Evidence"),
        FilterChipInfo(key: "irrelevant", label: String(localized: "Irrelevant"), icon: "xmark.circle", color: .gray, section: "Evidence"),
        FilterChipInfo(key: "flagged", label: String(localized: "Flagged"), icon: "flag.fill", color: .red, section: "Evidence"),
        FilterChipInfo(key: "suspicious", label: String(localized: "Suspicious"), icon: "exclamationmark.triangle.fill", color: .purple, section: "Evidence"),

        FilterChipInfo(key: "positive", label: String(localized: "Positive"), icon: "face.smiling", color: .green, section: "Sentiment"),
        FilterChipInfo(key: "negative", label: String(localized: "Negative"), icon: "face.dashed", color: .red, section: "Sentiment"),
        FilterChipInfo(key: "neutral", label: String(localized: "Neutral"), icon: "minus.circle", color: .gray, section: "Sentiment"),

        FilterChipInfo(key: "highPriority", label: String(localized: "High Priority"), icon: "exclamationmark.triangle.fill", color: .red, section: "Priority"),
        FilterChipInfo(key: "mediumPriority", label: String(localized: "Medium Priority"), icon: "exclamationmark.circle", color: .orange, section: "Priority"),
        FilterChipInfo(key: "important", label: String(localized: "Important"), icon: "bolt.fill", color: .purple, section: "Priority"),

        FilterChipInfo(key: "phishing", label: String(localized: "Phishing"), icon: "shield.slash", color: .red, section: "Security"),
        FilterChipInfo(key: "aiSuspicious", label: String(localized: "AI Suspicious"), icon: "exclamationmark.shield.fill", color: .purple, section: "Security"),

        FilterChipInfo(key: "unreviewed", label: String(localized: "Unreviewed"), icon: "eye.slash", color: .secondary, section: "Review"),
        FilterChipInfo(key: "cleanup", label: String(localized: "Cleanup"), icon: "trash.circle", color: .secondary, section: "Review"),
        // The Trash view and the Archived filter the UI has always promised.
        // Mutually exclusive — see `filterBinding(for:)`. Their own section,
        // NOT "Review": that one only appears with advanced features on, and
        // getting a deleted email back is not an advanced feature.
        FilterChipInfo(key: "trash", label: String(localized: "Trash"), icon: "trash", color: .red, section: "Review State"),
        FilterChipInfo(key: "archived", label: String(localized: "Archived"), icon: "archivebox", color: .brown, section: "Review State"),
    ]

    private var activeFilterChips: [FilterChipInfo] {
        return Self.allFilterChips.filter { activeFilterTags.contains($0.key) }
    }

    private func filterBinding(for key: String) -> Binding<Bool> {
        switch key {
        case "sent": return Binding(
            get: { quickFilterSent },
            set: { quickFilterSent = $0; if $0 { quickFilterReceived = false }; syncQuickFiltersToQuery() })
        case "received": return Binding(
            get: { quickFilterReceived },
            set: { quickFilterReceived = $0; if $0 { quickFilterSent = false }; syncQuickFiltersToQuery() })
        case "attachments": return Binding(
            get: { quickFilterAttachments },
            set: { quickFilterAttachments = $0; syncQuickFiltersToQuery() })
        case "flagged": return $quickFilterFlagged
        case "unreviewed": return $quickFilterUnreviewed
        case "largeEmails": return $quickFilterLargeEmails
        case "privileged": return $quickFilterPrivileged
        case "highPriority": return Binding(
            get: { quickFilterHighPriority },
            set: { quickFilterHighPriority = $0; syncQuickFiltersToQuery() })
        case "hasLinks": return $quickFilterHasLinks
        case "cleanup": return $showCleanupMode
        // Both map onto one enum, so switching one off returns to normal
        // browsing and switching one on cannot leave the other engaged.
        case "trash": return Binding(
            get: { model.reviewStateFilter == .trashed },
            set: { model.reviewStateFilter = $0 ? .trashed : .active
                   if $0 { activeFilterTags.remove("archived") } })
        case "archived": return Binding(
            get: { model.reviewStateFilter == .archived },
            set: { model.reviewStateFilter = $0 ? .archived : .active
                   if $0 { activeFilterTags.remove("trash") } })
        case "important": return Binding(
            get: { quickFilterAIImportant },
            set: { quickFilterAIImportant = $0; syncQuickFiltersToQuery() })
        case "aiSuspicious": return Binding(
            get: { quickFilterAISuspicious },
            set: { quickFilterAISuspicious = $0; syncQuickFiltersToQuery() })
        case "negative": return Binding(
            get: { quickFilterAINegative },
            set: { quickFilterAINegative = $0; syncQuickFiltersToQuery() })
        case "newsletter": return Binding(
            get: { quickFilterAINewsletter },
            set: { quickFilterAINewsletter = $0; syncQuickFiltersToQuery() })
        case "personal": return $quickFilterTagPersonal
        case "transactional": return $quickFilterTagTransactional
        case "promotional": return $quickFilterTagPromotional
        case "automated": return $quickFilterTagAutomated
        case "relevant": return $quickFilterTagRelevant
        case "positive": return $quickFilterTagPositive
        case "phishing": return $quickFilterTagPhishing
        case "neutral": return $quickFilterTagNeutral
        case "irrelevant": return $quickFilterTagIrrelevant
        case "suspicious": return $quickFilterTagSuspicious
        case "mediumPriority": return $quickFilterTagMediumPriority
        default: return .constant(false)
        }
    }

    private func removeFilterChip(_ key: String) {
        filterBinding(for: key).wrappedValue = false
        activeFilterTags.remove(key)
    }

    /// Persona-recommended chips (PersonaManager.config.showQuickFilters),
    /// mapped to chip keys. Shown as a promoted section — every other filter
    /// stays reachable in its category below, so tailoring never hides
    /// capability.
    private var personaRecommendedChips: [FilterChipInfo] {
        let mapping: [PersonaManager.QuickFilter: String] = [
            .sent: "sent", .received: "received", .attachments: "attachments",
            .cleanup: "cleanup", .flagged: "flagged", .privileged: "privileged",
            .unreviewed: "unreviewed", .highPriority: "highPriority",
            .hasLinks: "hasLinks", .largeEmails: "largeEmails",
            .aiImportant: "important", .aiSuspicious: "aiSuspicious",
            .aiNegative: "negative", .aiNewsletter: "newsletter"
        ]
        let keys = PersonaManager.shared.config.showQuickFilters.compactMap { mapping[$0] }
        return keys.compactMap { key in Self.allFilterChips.first { $0.key == key } }
    }

    private var addFilterMenu: some View {
        Menu {
            let recommended = personaRecommendedChips
            if !recommended.isEmpty {
                Section("For \(PersonaManager.shared.selectedPersona.displayName)") {
                    ForEach(recommended) { chip in
                        filterChipButton(chip)
                    }
                }
            }

            let sections = Dictionary(grouping: Self.allFilterChips, by: \.section)
            let basicSections = ["Type", "Review State"]
            let aiSections = ["Category", "Sentiment", "Priority", "Security"]
            let advancedSections = ["Evidence", "Review"]

            ForEach(basicSections, id: \.self) { section in
                if let chips = sections[section] {
                    Section(section) {
                        ForEach(chips) { chip in
                            filterChipButton(chip)
                        }
                    }
                }
            }

            // Owner, 2026-09-30: AI filter sections and the hint that offers
            // them exist only while the AI Insights page is on.
            if aiTagsApplied, modules.isEnabled(.aiInsights) {
                ForEach(aiSections, id: \.self) { section in
                    if let chips = sections[section] {
                        Section("\(section) (AI)") {
                            ForEach(chips) { chip in
                                filterChipButton(chip)
                            }
                        }
                    }
                }
            } else if modules.isEnabled(.aiInsights) {
                Section {
                    Label("Turn on AI to see Category, Sentiment & Priority filters", systemImage: "brain")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if showAdvancedFeatures {
                ForEach(advancedSections, id: \.self) { section in
                    if let chips = sections[section] {
                        Section("\(section) (Pro)") {
                            ForEach(chips) { chip in
                                filterChipButton(chip)
                            }
                        }
                    }
                }
            } else {
                Section {
                    Label("Turn on Pro to see Evidence & Review filters", systemImage: "gearshape")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.callout)
                .foregroundColor(AppColors.primary)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help("Add a quick filter chip — email type, attachments, links, size, evidence tags, or AI tags")
        #endif
        .accessibilityLabel("Add a filter")
    }

    @ViewBuilder
    private func filterChipButton(_ chip: FilterChipInfo) -> some View {
        let isVisible = activeFilterTags.contains(chip.key)
        Button {
            if !isVisible {
                activeFilterTags.insert(chip.key)
            }
            filterBinding(for: chip.key).wrappedValue = true
        } label: {
            Label {
                HStack {
                    Text(chip.label)
                    if isVisible {
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(.caption2)
                    }
                }
            } icon: {
                Image(systemName: chip.icon)
                    .foregroundColor(chip.color)
            }
        }
    }

    private var presetMenu: some View {
        Menu {
            Section("Save") {
                Button {
                    presetName = ""
                    showPresetSaveAlert = true
                } label: {
                    Label("Save Current as Preset", systemImage: "square.and.arrow.down")
                }
                .disabled(!hasAnyQuickFilterActive && activeFilterTags.isEmpty)
            }

            let presets = loadPresetsV2()
            if !presets.isEmpty {
                Section("Load") {
                    ForEach(presets.sorted(by: { $0.key < $1.key }), id: \.key) { name, preset in
                        Button {
                            applyPreset(preset)
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(name)
                                    Text(preset.visible.joined(separator: ", "))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            } icon: {
                                Image(systemName: "line.3.horizontal.decrease.circle")
                            }
                        }
                    }
                }
                Section("Delete") {
                    ForEach(presets.sorted(by: { $0.key < $1.key }), id: \.key) { name, _ in
                        Button(role: .destructive) {
                            deletePreset(name)
                        } label: {
                            Label(name, systemImage: "trash")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.callout)
                .foregroundColor(AppColors.secondary)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help("Save the current chip combination as a preset, or load one you saved before")
        #endif
        .accessibilityLabel("Filter presets")
    }

    private struct FilterPreset: Codable {
        let visible: [String]
        let active: [String]
    }

    private func saveCurrentPreset() {
        let trimmed = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let visibleKeys = Array(activeFilterTags)
        let activeKeys = visibleKeys.filter { filterBinding(for: $0).wrappedValue }
        guard !visibleKeys.isEmpty else { return }
        var presets = loadPresetsV2()
        presets[trimmed] = FilterPreset(visible: visibleKeys, active: activeKeys)
        if let data = try? JSONEncoder().encode(presets) {
            savedPresetsData = data
        }
        presetName = ""
    }

    private func loadPresetsV2() -> [String: FilterPreset] {
        if let v2 = try? JSONDecoder().decode([String: FilterPreset].self, from: savedPresetsData) {
            return v2
        }
        if let v1 = try? JSONDecoder().decode([String: [String]].self, from: savedPresetsData) {
            return v1.mapValues { FilterPreset(visible: $0, active: $0) }
        }
        return [:]
    }

    private func applyPreset(_ preset: FilterPreset) {
        clearAllQuickFilters()
        for key in preset.visible {
            activeFilterTags.insert(key)
        }
        for key in preset.active {
            filterBinding(for: key).wrappedValue = true
        }
    }

    private func deletePreset(_ name: String) {
        var presets = loadPresetsV2()
        presets.removeValue(forKey: name)
        if let data = try? JSONEncoder().encode(presets) {
            savedPresetsData = data
        }
    }

    // MARK: - Main List
    @ViewBuilder
    private var contentView: some View {
        if showCleanupMode {
            cleanupModeView
        } else {
            let emails = quickFilteredEmails
            if emails.isEmpty {
                // Gate 1 walk 2026-11-18 (iPhone): a search with no hits said
                // "Try widening the date range…" and the centred block pushed the
                // search field to mid-screen. The text names what is empty; the
                // block sits at the top, under the field.
                let empty = ListEmptyState.of(searchText: model.searchText,
                                              inTrash: model.reviewStateFilter == .trashed,
                                              folderName: model.selectedSourceFolder?.name)
                VStack(spacing: Spacing.medium) {
                    EmptyStateView(
                        icon: "line.3.horizontal.decrease.circle",
                        title: empty.title,
                        message: hasAnyQuickFilterActive
                            ? "Active filter chips are hiding all emails. Clear them to see your \(model.queryTotalCount) emails."   // WIN-04: the list's total
                            : (empty.message ?? "")
                    )
                    if hasAnyQuickFilterActive {
                        Button {
                            clearAllQuickFilters()
                        } label: {
                            Label("Clear All Quick Filters", systemImage: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                }
                .padding(.top, Spacing.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if model.groupByThread {
                threadedListView
            } else {
                #if os(iOS)
                List {
                    pageWindowHeader
                    ForEach(emails, id: \.id) { email in
                        NavigationLink(value: email.id) {
                            emailRow(for: email)
                        }
                        .padding(.vertical, Spacing.xxxSmall)
                        .onAppear { model.loadMoreIfNeeded(currentID: email.id) }
                    }
                    pageWindowFooter
                }
                .listStyle(.plain)
                #else
                if forensicManager.isEnabled {
                    ForensicReviewView(selectedEmailIDs: $selectedEmailIDs)
                } else {
                    List(selection: $selectedEmailIDs) {
                        pageWindowHeader
                        ForEach(emails, id: \.id) { email in
                            emailRow(for: email)
                                .padding(.vertical, Spacing.xxxSmall)
                                .tag(email.id)
                                .onAppear { model.loadMoreIfNeeded(currentID: email.id) }
                        }
                        pageWindowFooter
                    }
                    .accessibilityLabel(String(localized: "Emails"))
                    // Keyboard-first browsing (v2.1 backlog #15): J/K move the
                    // selection, Return opens the selection in its own window,
                    // "/" focuses search, and typing a letter starts a search
                    // with that letter — no mouse trip to the search field.
                    .onKeyPress(.init("j")) { moveSelection(by: 1, in: emails); return .handled }
                    .onKeyPress(.init("k")) { moveSelection(by: -1, in: emails); return .handled }
                    .onKeyPress(.return) { openSelectionInWindow(in: emails); return .handled }
                    .onKeyPress(.init("/")) { isSearchFieldFocused = true; return .handled }
                    .onKeyPress(characters: .alphanumerics, phases: .down) { press in
                        // Letters used above are navigation, not search.
                        guard !["j", "k"].contains(press.characters.lowercased()) else { return .ignored }
                        beginTypeToFilter(press.characters)
                        return .handled
                    }
                }
                #endif
            }
        }
    }

    // MARK: - Keyboard-first browsing (v2.1 backlog #15)

    /// J/K: step the single selection through the visible order; with no
    /// selection, J selects the first row and K the last.
    private func moveSelection(by delta: Int, in emails: [MBOXParser.RawEmail]) {
        guard !emails.isEmpty else { return }
        let ids = emails.map(\.id)
        let currentIndex = selectedEmailIDs.count == 1 ? ids.firstIndex(of: selectedEmailIDs.first!) : nil
        let next: Int
        if let currentIndex {
            next = min(max(currentIndex + delta, 0), ids.count - 1)
        } else {
            next = delta > 0 ? 0 : ids.count - 1
        }
        selectedEmailIDs = [ids[next]]
        if next >= ids.count - 5 { model.loadMoreIfNeeded(currentID: ids[next]) }
    }

    /// Return: the selected email in its own window (macOS), so the list stays
    /// where it is. With several selected, nothing happens — opening N windows
    /// from one keypress would be a surprise, not a shortcut.
    private func openSelectionInWindow(in emails: [MBOXParser.RawEmail]) {
        guard selectedEmailIDs.count == 1, let id = selectedEmailIDs.first,
              let email = emails.first(where: { $0.id == id }) else { return }
        #if os(macOS)
        let title = (email.headers["Subject"]?.isEmpty == false ? email.headers["Subject"]! : "(No Subject)")
        ToolWindowPresenter.shared.open(title: title, size: CGSize(width: 900, height: 720)) {
            AnyView(EmailDetailView(email: email).toolWindowFrame())
        }
        #endif
    }

    /// Typing while the list has focus starts a search with what was typed.
    private func beginTypeToFilter(_ characters: String) {
        if model.isNaturalLanguageMode == false {
            model.searchText = characters
        } else {
            model.searchText += characters
        }
        isSearchFieldFocused = true
    }

    // MARK: - Page window affordances (Part S — bounded window paging)

    /// Deep-scrolled windows drop their earliest pages; this re-fetches them.
    @ViewBuilder
    private var pageWindowHeader: some View {
        if model.hasEarlierPages {
            Button {
                model.loadEarlierPage()
            } label: {
                Label("Load earlier emails", systemImage: "chevron.up")
                    .font(Typography.caption1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Load earlier emails")
        }
    }

    @ViewBuilder
    private var pageWindowFooter: some View {
        if model.isLoadingPage {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
        } else if model.hasMorePages {
            Button {
                model.loadNextPage()
            } label: {
                Label("Load more emails", systemImage: "chevron.down")
                    .font(Typography.caption1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Load more emails")
        }
    }

    // MARK: - Forensic Table Layout (v3)

    #if os(macOS)
    @ObservedObject private var reviewBatchManager = ReviewBatchManager.shared

    enum ForensicSortKey: String {
        case tag, bates, risk, from, to, subject, date, attachments
    }

    @State private var forensicSortKey: ForensicSortKey = .date
    @State private var forensicSortAscending = false
    @State private var showReviewerStats = false
    @State private var crossPartyFrom = ""
    @State private var crossPartyTo = ""
    @State private var showCrossPartyFilter = false
    @State private var qcSampleIDs: Set<UUID> = []

    private func forensicSortedEmails(_ emails: [MBOXParser.RawEmail]) -> [MBOXParser.RawEmail] {
        let sorted = emails.sorted { a, b in
            let result: Bool
            switch forensicSortKey {
            case .tag:
                let ta = forensicManager.tagForEmail(a.id).rawValue
                let tb = forensicManager.tagForEmail(b.id).rawValue
                result = ta < tb
            case .bates:
                let ba = batesManager.getBatesNumber(for: a.id) ?? ""
                let bb = batesManager.getBatesNumber(for: b.id) ?? ""
                result = ba < bb
            case .risk:
                result = ForensicManager.assessRisk(for: a).score < ForensicManager.assessRisk(for: b).score
            case .from:
                let fa = a.headers["From"] ?? ""
                let fb = b.headers["From"] ?? ""
                result = fa.localizedCaseInsensitiveCompare(fb) == .orderedAscending
            case .to:
                let ta = a.headers["To"] ?? ""
                let tb = b.headers["To"] ?? ""
                result = ta.localizedCaseInsensitiveCompare(tb) == .orderedAscending
            case .subject:
                let sa = a.headers["Subject"] ?? ""
                let sb = b.headers["Subject"] ?? ""
                result = sa.localizedCaseInsensitiveCompare(sb) == .orderedAscending
            case .date:
                let da = MBOXParser.parseDate(a.headers["Date"] ?? "") ?? .distantPast
                let db = MBOXParser.parseDate(b.headers["Date"] ?? "") ?? .distantPast
                result = da < db
            case .attachments:
                result = a.attachments.count < b.attachments.count
            }
            return forensicSortAscending ? result : !result
        }

        if showCrossPartyFilter && (!crossPartyFrom.isEmpty || !crossPartyTo.isEmpty) {
            return sorted.filter { email in
                let from = (email.headers["From"] ?? "").lowercased()
                let to = (email.headers["To"] ?? "").lowercased()
                let matchFrom = crossPartyFrom.isEmpty || from.contains(crossPartyFrom.lowercased())
                let matchTo = crossPartyTo.isEmpty || to.contains(crossPartyTo.lowercased())
                return matchFrom && matchTo
            }
        }

        return sorted
    }

    private func tagAndAdvance(_ tag: ForensicManager.EvidenceTag, in emails: [MBOXParser.RawEmail]) {
        if selectedEmailIDs.count > 1 {
            for id in selectedEmailIDs {
                forensicManager.tag(id, as: tag)
            }
        } else if let id = selectedEmailIDs.first {
            forensicManager.tag(id, as: tag)
            if let currentIndex = emails.firstIndex(where: { $0.id == id }) {
                let nextUnreviewed = emails[(currentIndex + 1)...].first { forensicManager.tagForEmail($0.id) == .none }
                    ?? emails.first { forensicManager.tagForEmail($0.id) == .none }
                if let next = nextUnreviewed {
                    selectedEmailIDs = [next.id]
                }
            }
        }
    }

    private func forensicTableLayout(emails: [MBOXParser.RawEmail]) -> some View {
        let sorted = forensicSortedEmails(emails)
        return VStack(spacing: 0) {
            forensicActionBar(emails: emails)
            forensicColumnHeader
            Divider()
            List(sorted, id: \.id, selection: $selectedEmailIDs) { email in
                forensicTableRow(for: email)
                    .tag(email.id)
            }
            .accessibilityLabel(String(localized: "Emails"))
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 28)
            .onKeyPress(.init("1")) { tagAndAdvance(.relevant, in: sorted); return .handled }
            .onKeyPress(.init("2")) { tagAndAdvance(.privileged, in: sorted); return .handled }
            .onKeyPress(.init("3")) { tagAndAdvance(.irrelevant, in: sorted); return .handled }
            .onKeyPress(.init("4")) { tagAndAdvance(.flagged, in: sorted); return .handled }
            .onKeyPress(.init("5")) { tagAndAdvance(.suspicious, in: sorted); return .handled }
            .onKeyPress(.init("0")) { tagAndAdvance(.none, in: sorted); return .handled }
            forensicStatusBar(emails: emails)
        }
    }

    // MARK: Forensic Action Bar

    @ViewBuilder
    private func forensicActionBar(emails: [MBOXParser.RawEmail]) -> some View {
        HStack(spacing: Spacing.xSmall) {
            if selectedEmailIDs.count > 1 {
                Text("\(selectedEmailIDs.count) selected")
                    .scaledFont(size: 10, weight: .semibold)
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue)
                    .cornerRadius(3)

                ForEach(ForensicManager.EvidenceTag.allCases.filter { $0 != .none }, id: \.self) { tag in
                    Button {
                        for id in selectedEmailIDs {
                            forensicManager.tag(id, as: tag)
                        }
                        model.applyFilters()
                    } label: {
                        Image(systemName: tag.icon)
                            .scaledFont(size: 10)
                            .foregroundColor(tag.color)
                    }
                    .accessibilityLabel("Tag all as \(tag.rawValue)")
                    .buttonStyle(.plain)
                    .help("Tag all as \(tag.rawValue)")
                }

                Divider().frame(height: 14)
            }

            HStack(spacing: 5) {
                Image(systemName: "keyboard").scaledFont(size: 9).foregroundColor(.secondary)
                Text("Quick Tag:").scaledFont(size: 8).foregroundColor(.secondary)
                inboxKeyBadge("1", label: String(localized: "Relevant"), color: .green)
                inboxKeyBadge("2", label: String(localized: "Privileged"), color: .orange)
                inboxKeyBadge("3", label: String(localized: "Irrelevant"), color: .gray)
                inboxKeyBadge("4", label: String(localized: "Flagged"), color: .red)
                inboxKeyBadge("5", label: String(localized: "Suspicious"), color: .purple)
                inboxKeyBadge("0", label: String(localized: "Clear"), color: .secondary)
            }
            .help("Select an email, then press a number key to quickly tag it as evidence")

            Spacer()

            Button {
                showCrossPartyFilter.toggle()
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "person.2")
                        .scaledFont(size: 9)
                    Text("Party Filter")
                        .scaledFont(size: 9, weight: .medium)
                }
                .foregroundColor(showCrossPartyFilter ? .blue : .secondary)
            }
            .buttonStyle(.plain)

            Button {
                let ids = forensicManager.qcSample(from: emails, percentage: 0.1)
                qcSampleIDs = Set(ids)
                selectedEmailIDs = Set(ids.prefix(1))
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "dice")
                        .scaledFont(size: 9)
                    Text("QC 10%")
                        .scaledFont(size: 9, weight: .medium)
                }
                .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Select a random 10% of the current list for quality-control re-review — standard e-discovery practice")

            Button {
                // Surface the results immediately: the Privileged quick
                // filter shows exactly the rows the scan flagged.
                PrivilegeScanEngine.run(modules: modules, query: model.currentArchiveQuery, loaded: emails) {
                    quickFilterPrivileged = true
                    model.applyFilters()
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "lock.shield")
                        .scaledFont(size: 9)
                    Text("Priv Scan")
                        .scaledFont(size: 9, weight: .medium)
                }
                .foregroundColor(forensicManager.privilegeFlags.isEmpty ? .secondary : .readableOrange)
            }
            .buttonStyle(.plain)
            .help("Scan the list for attorney-client and legal-privilege signals — flagged emails then show under the Privileged chip")

            Button {
                showReviewerStats.toggle()
            } label: {
                Image(systemName: "chart.bar")
                    .scaledFont(size: 10)
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("Reviewer progress")
            .buttonStyle(.plain)
            .help("How many emails each reviewer has tagged, by category — useful for tracking review progress")
            .popover(isPresented: $showReviewerStats) {
                reviewerStatsPopover
                    .frame(width: 280)
            }
        }
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 3)
        .background(AppColors.backgroundSecondary.opacity(0.4))

        if showCrossPartyFilter {
            HStack(spacing: Spacing.xSmall) {
                Image(systemName: "person.2")
                    .scaledFont(size: 10)
                    .foregroundColor(.blue)
                TextField("From contains...", text: $crossPartyFrom)
                    .help("Narrow the review table to senders whose address or name contains this text")
                    .scaledFont(size: 10)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                Image(systemName: "arrow.right")
                    .scaledFont(size: 9)
                    .foregroundColor(.secondary)
                TextField("To contains...", text: $crossPartyTo)
                    .help("Narrow the review table to recipients whose address or name contains this text")
                    .scaledFont(size: 10)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                if !crossPartyFrom.isEmpty || !crossPartyTo.isEmpty {
                    Button("Clear") {
                        crossPartyFrom = ""
                        crossPartyTo = ""
                    }
                    .scaledFont(size: 9)
                    .buttonStyle(.plain)
                    .foregroundColor(.red)
                }
                Spacer()
            }
            .padding(.horizontal, Spacing.xSmall)
            .padding(.vertical, 3)
            .background(Color.blue.opacity(0.05))
        }
    }

    // MARK: Forensic Column Header (Sortable)

    private func sortableHeader(_ title: String, key: ForensicSortKey, width: CGFloat, alignment: Alignment = .leading) -> some View {
        Button {
            if forensicSortKey == key {
                forensicSortAscending.toggle()
            } else {
                forensicSortKey = key
                forensicSortAscending = true
            }
        } label: {
            HStack(spacing: 2) {
                Text(title)
                if forensicSortKey == key {
                    Image(systemName: forensicSortAscending ? "chevron.up" : "chevron.down")
                        .scaledFont(size: 7, weight: .bold)
                }
            }
            .frame(width: width, alignment: alignment)
        }
        .buttonStyle(.plain)
    }

    private var forensicColumnHeader: some View {
        HStack(spacing: 0) {
            sortableHeader("TAG", key: .tag, width: 68)
                .help("Evidence classification tag — Relevant, Privileged, Flagged, etc.")
            sortableHeader("BATES #", key: .bates, width: 90)
                .help("Bates number — a unique ID assigned to each document for legal tracking")
            sortableHeader("RISK", key: .risk, width: 42, alignment: .center)
                .help("Risk score (0-100) — higher scores indicate more suspicious content")
            Divider().frame(height: 14)
            sortableHeader("FROM", key: .from, width: 130)
                .padding(.leading, 4)
            sortableHeader("TO", key: .to, width: 110)
            sortableHeader("SUBJECT", key: .subject, width: 200)
            Spacer()
            sortableHeader("DATE", key: .date, width: 80, alignment: .trailing)
            sortableHeader("ATT", key: .attachments, width: 24, alignment: .center)
                .help("Number of file attachments")
            Text("STATUS")
                .frame(width: 72, alignment: .center)
                .help("Review status — whether this email has been reviewed or is pending")
        }
        .scaledFont(size: 9, weight: .semibold, design: .default)
        .foregroundColor(.secondary)
        .textCase(.uppercase)
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 4)
        .background(AppColors.backgroundSecondary.opacity(0.6))
    }

    // MARK: Forensic Table Row

    private func forensicTableRow(for email: MBOXParser.RawEmail) -> some View {
        let tag = forensicManager.tagForEmail(email.id)
        let risk = ForensicManager.assessRisk(for: email)
        let bates = batesManager.getBatesNumber(for: email.id)
        let from = email.headers["From"]?.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? "?"
        let to = email.headers["To"]?.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let subject = email.headers["Subject"] ?? "(No Subject)"
        let isReviewed = reviewBatchManager.batches.contains { $0.reviewedIDs.contains(email.id) }
        let isHeld = custodianManager.isUnderLegalHold(email.id)
        let isPrivFlagged = forensicManager.privilegeFlags[email.id] != nil
        let isQCSample = qcSampleIDs.contains(email.id)

        return HStack(spacing: 0) {
            if tag != .none {
                Text(LocalizedStringKey(tag.rawValue))
                    .scaledFont(size: 9, weight: .semibold)
                    .foregroundColor(tag.color)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .background(tag.color.opacity(0.12))
                    .cornerRadius(2)
                    .frame(width: 68, alignment: .leading)
            } else if isPrivFlagged {
                HStack(spacing: 1) {
                    Image(systemName: "lock.shield")
                        .scaledFont(size: 7)
                    Text("Priv?")
                        .scaledFont(size: 8, weight: .medium)
                }
                .foregroundColor(.readableOrange)
                .frame(width: 68, alignment: .leading)
            } else {
                Text("—")
                    .scaledFont(size: 9)
                    .foregroundColor(.secondary)
                    .frame(width: 68, alignment: .leading)
            }

            if let bates {
                Text(bates)
                    .scaledFont(size: 9, weight: .medium, design: .monospaced)
                    .foregroundColor(.purple)
                    .frame(width: 90, alignment: .leading)
                    .lineLimit(1)
            } else {
                Text("—")
                    .scaledFont(size: 9, design: .monospaced)
                    .foregroundColor(.secondary)
                    .frame(width: 90, alignment: .leading)
            }

            if risk.score > 0 {
                Text("\(risk.score)")
                    .scaledFont(size: 9, weight: .bold, design: .monospaced)
                    .foregroundColor(risk.score >= 75 ? .red : risk.score >= 55 ? .readableOrange : risk.score >= 20 ? .readableYellow : .readableGreen)
                    .frame(width: 42, alignment: .center)
            } else {
                Text("0")
                    .scaledFont(size: 9, design: .monospaced)
                    .foregroundColor(.readableGreen.opacity(0.6))
                    .frame(width: 42, alignment: .center)
            }

            Text(from)
                .scaledFont(size: 10)
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)
                .padding(.leading, 4)

            Text(to)
                .scaledFont(size: 10)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 110, alignment: .leading)

            Text(subject)
                .scaledFont(size: 10)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(Self.forensicFormatDate(email.headers["Date"]))
                .scaledFont(size: 9, design: .monospaced)
                .foregroundColor(.secondary)
                .frame(width: 80, alignment: .trailing)

            if !email.attachments.isEmpty {
                Text("\(email.attachments.count)")
                    .scaledFont(size: 9, weight: .medium)
                    .foregroundColor(.blue)
                    .frame(width: 24, alignment: .center)
            } else {
                Text("")
                    .frame(width: 24)
            }

            HStack(spacing: 2) {
                if isHeld {
                    Image(systemName: "lock.shield.fill")
                        .scaledFont(size: 8)
                        .foregroundColor(.readableOrange)
                }
                if isQCSample {
                    Image(systemName: "dice.fill")
                        .scaledFont(size: 8)
                        .foregroundColor(.blue)
                }
                if isReviewed {
                    Image(systemName: "checkmark.circle.fill")
                        .scaledFont(size: 8)
                        .foregroundColor(.readableGreen)
                } else {
                    Image(systemName: "circle")
                        .scaledFont(size: 8)
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 72, alignment: .center)
        }
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 2)
                .fill(isQCSample ? Color.blue.opacity(0.04) : hoveringEmailID == email.id ? AppColors.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovering in
            withAnimation(AnimationTiming.fast) {
                hoveringEmailID = isHovering ? email.id : nil
            }
        }
        .contextMenu {
            Button {
                showRawSource(email)
            } label: {
                Label("View Raw Source", systemImage: "doc.plaintext")
            }

            Divider()

            Menu("Evidence Tag") {
                ForEach(ForensicManager.EvidenceTag.allCases, id: \.self) { tagOption in
                    Button {
                        forensicManager.tag(email.id, as: tagOption)
                        model.applyFilters()
                    } label: {
                        HStack {
                            Label(tagOption.rawValue, systemImage: tagOption.icon)
                            if forensicManager.tagForEmail(email.id) == tagOption {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            if !email.attachments.isEmpty {
                Divider()
                Button {
                    saveAttachmentsForEmail(email)
                } label: {
                    Label("Save Attachments (\(email.attachments.count))", systemImage: "arrow.down.circle")
                }
            }

            Divider()

            Button {
                PlatformClipboard.copyString(email.headers["Subject"] ?? "")
            } label: {
                Label("Copy Subject", systemImage: "doc.on.doc")
            }

            Button {
                PlatformClipboard.copyString(email.headers["From"] ?? "")
            } label: {
                Label("Copy Sender", systemImage: "person.crop.circle")
            }

            // Restore. Without this the Trash and Archived filters would only
            // let the user LOOK at what they removed — which is not what
            // "restorable" means.
            if model.isDeleted(email.id) || model.isArchived(email.id) {
                Divider()

                if model.isDeleted(email.id) {
                    Button {
                        model.undeleteEmail(email.id)
                    } label: {
                        Label("Restore from Trash", systemImage: "arrow.uturn.backward")
                    }
                }

                if model.isArchived(email.id) {
                    Button {
                        model.unarchiveEmail(email.id)
                    } label: {
                        Label("Move Back to Inbox", systemImage: "tray.and.arrow.up")
                    }
                }
            }
        }
    }

    // MARK: Forensic Status Bar

    private func forensicStatusBar(emails: [MBOXParser.RawEmail]) -> some View {
        let total = emails.count
        let tagged = emails.filter { forensicManager.tagForEmail($0.id) != .none }.count
        let relevant = emails.filter { forensicManager.tagForEmail($0.id) == .relevant }.count
        let privileged = emails.filter { forensicManager.tagForEmail($0.id) == .privileged }.count
        let flagged = emails.filter { forensicManager.tagForEmail($0.id) == .flagged }.count
        let progress = total > 0 ? Double(tagged) / Double(total) : 0
        let progressPct = Int(progress * 100)

        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: Spacing.small) {
                HStack(spacing: 4) {
                    ProgressView(value: progress)
                        .frame(width: 80)
                        .tint(progress >= 1.0 ? .green : .blue)
                    Text("\(tagged) of \(total) tagged (\(progressPct)%)")
                        .scaledFont(size: 9, weight: .medium)
                        .foregroundColor(.secondary)
                }
                .help("Your tagging progress — tag emails using keyboard shortcuts or the evidence tag buttons")

                Divider().frame(height: 12)

                HStack(spacing: 5) {
                    inboxStatusDot(.green, count: relevant, label: String(localized: "Relevant"))
                    inboxStatusDot(.orange, count: privileged, label: String(localized: "Privileged"))
                    inboxStatusDot(.red, count: flagged, label: String(localized: "Flagged"))
                }
                .help("Distribution of your evidence tags across emails")

                if !forensicManager.privilegeFlags.isEmpty {
                    Divider().frame(height: 12)
                    HStack(spacing: 2) {
                        Image(systemName: "lock.shield")
                            .scaledFont(size: 8)
                        Text("\(forensicManager.privilegeFlags.count) privilege flags")
                            .scaledFont(size: 9)
                    }
                    .foregroundColor(.readableOrange)
                    .help("Emails auto-detected as potentially privileged (attorney-client, work product, etc.)")
                }

                Spacer()

                if !qcSampleIDs.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "dice.fill")
                            .scaledFont(size: 8)
                        Text("\(qcSampleIDs.count) QC samples")
                            .scaledFont(size: 9)
                    }
                    .foregroundColor(.blue)
                    .help("Quality control sample — random emails selected for review accuracy checking")

                    Button("Clear QC") {
                        qcSampleIDs = []
                    }
                    .scaledFont(size: 9)
                    .buttonStyle(.plain)
                    .foregroundColor(.red)
                }
            }
            .padding(.horizontal, Spacing.xSmall)
            .padding(.vertical, 3)
            .background(AppColors.backgroundSecondary.opacity(0.4))
        }
    }

    private func inboxStatusDot(_ color: Color, count: Int, label: String) -> some View {
        HStack(spacing: 2) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(count)").scaledFont(size: 8, weight: .bold, design: .monospaced)
            Text(label).scaledFont(size: 7)
        }
        .foregroundColor(count > 0 ? color : .secondary)
    }

    private func inboxKeyBadge(_ key: String, label: String, color: Color) -> some View {
        HStack(spacing: 2) {
            Text(key)
                .scaledFont(size: 8, weight: .bold, design: .monospaced)
                .frame(width: 12, height: 12)
                .background(color.opacity(0.15))
                .cornerRadius(2)
            Text(label).scaledFont(size: 8)
        }
        .foregroundColor(color)
    }

    // MARK: Reviewer Stats Popover

    private var reviewerStatsPopover: some View {
        let stats = forensicManager.computeReviewerStats()
        return VStack(alignment: .leading, spacing: Spacing.small) {
            Text("Reviewer Statistics")
                .scaledFont(size: 12, weight: .bold)

            Divider()

            HStack {
                Text("Total Tagged:")
                    .foregroundColor(.secondary)
                Spacer()
                Text("\(stats.totalTagged)")
                    .fontWeight(.semibold)
            }
            .scaledFont(size: 11)

            ForEach(Array(stats.tagDistribution.sorted(by: { $0.value > $1.value })), id: \.key) { tag, count in
                HStack {
                    Image(systemName: tag.icon)
                        .foregroundColor(tag.color)
                        .frame(width: 16)
                    Text(LocalizedStringKey(tag.rawValue))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(count)")
                        .fontWeight(.medium)
                }
                .scaledFont(size: 10)
            }

            Divider()

            if stats.avgSecondsPerTag > 0 {
                HStack {
                    Text("Avg Time/Tag:")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.0fs", stats.avgSecondsPerTag))
                        .fontWeight(.semibold)
                }
                .scaledFont(size: 11)

                HStack {
                    Text("Est. Rate:")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.0f/hr", 3600.0 / stats.avgSecondsPerTag))
                        .fontWeight(.semibold)
                }
                .scaledFont(size: 11)
            }

            if stats.privilegeFlagged > 0 {
                HStack {
                    Text("Priv Flagged:")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(stats.privilegeFlagged)")
                        .fontWeight(.semibold)
                        .foregroundColor(.readableOrange)
                }
                .scaledFont(size: 11)
            }
        }
        .padding(Spacing.medium)
    }
    #endif

    // MARK: - Cleanup Mode
    // Part G9: archive-wide storage total (SUM aggregate) and per-sender
    // rollups (bounded GROUP BY) come from the store — the resident preview is
    // never presented as archive stats.
    private var cleanupModeView: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack {
                Label("Email Cleanup", systemImage: "trash.circle")
                    .font(Typography.headline)
                Spacer()
                Text(String(format: "%.1f MB total", Double(cleanupTotalSizeBytes) / (1024.0 * 1024.0)))
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
                    .padding(.horizontal, Spacing.xSmall)
                    .padding(.vertical, 2)
                    .background(AppColors.primary.opacity(0.1))
                    .cornerRadius(CornerRadius.round)
            }
            .padding(.horizontal, Spacing.small)

            List {
                ForEach(cleanupSenderRollups, id: \.sender) { group in
                    HStack {
                        VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                            Text(group.sender)
                                .font(Typography.callout)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            HStack(spacing: Spacing.small) {
                                Text("\(group.count) emails")
                                    .font(Typography.caption1)
                                    .foregroundColor(AppColors.secondary)
                                Text("\(group.totalSizeBytes / 1024) KB")
                                    .font(Typography.caption1)
                                    .foregroundColor(AppColors.secondary)
                                if let date = group.latestDate {
                                    Text("Last: \(Self.cleanupDateFormatter.string(from: date))")
                                        .font(Typography.caption2)
                                        .foregroundColor(AppColors.secondary)
                                }
                            }
                        }
                        Spacer()
                        Button {
                            model.searchText = "from:\(extractEmail(from: group.sender))"
                            showCleanupMode = false
                        } label: {
                            Text("View")
                                .font(Typography.caption1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, Spacing.xxxSmall)
                }
            }
        }
        .task {
            cleanupTotalSizeBytes = (try? await ArchiveAggregateService.shared.totalSizeBytes()) ?? 0
            cleanupSenderRollups = (try? await ArchiveAggregateService.shared.senderRollups(limit: 200)) ?? []
        }
    }

    private static let cleanupDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        return f
    }()

    private static let forensicDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd/yyyy"   // DATE-05
        return f
    }()

    static func forensicFormatDate(_ raw: String?) -> String {
        guard let raw, let date = MBOXParser.parseDate(raw) else { return "—" }
        return forensicDateFormatter.string(from: date)
    }

    private func extractEmail(from field: String) -> String {
        if let start = field.firstIndex(of: "<"), let end = field.firstIndex(of: ">"), start < end {
            return String(field[field.index(after: start)..<end])
        }
        return field.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sanitizeFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "[^a-zA-Z0-9 _-]", with: "", options: .regularExpression)
        let trimmed = String(cleaned.prefix(50)).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "email" : trimmed
    }

    @ViewBuilder
    private var threadedListView: some View {
        #if os(iOS)
        List {
            threadedListContent
        }
        #else
        List(selection: $selectedEmailIDs) {
            threadedListContent
        }
        .accessibilityLabel(String(localized: "Emails"))
        #endif
    }

    private var threadedListContent: some View {
        ForEach(quickFilteredThreads) { thread in
            if thread.count == 1 {
                threadedRow(for: thread.root)
            } else {
                DisclosureGroup {
                    ForEach(Array(thread.replies.enumerated()), id: \.element.id) { index, reply in
                        HStack(spacing: 0) {
                            threadConnector(isLast: index == thread.replies.count - 1)
                            threadedRow(for: reply)
                        }
                    }
                } label: {
                    HStack(spacing: Spacing.xSmall) {
                        emailRow(for: thread.root)
                        Text("\(thread.count)")
                            .font(Typography.caption2)
                            .foregroundColor(.white)
                            .padding(.horizontal, Spacing.xxSmall)
                            .padding(.vertical, 2)
                            .background(AppColors.primary)
                            .cornerRadius(CornerRadius.round)
                    }
                }
                .tag(thread.root.id)
            }
        }
    }

    @ViewBuilder
    private func threadedRow(for email: MBOXParser.RawEmail) -> some View {
        #if os(iOS)
        NavigationLink(value: email.id) {
            emailRow(for: email)
        }
        .padding(.vertical, Spacing.xxxSmall)
        #else
        emailRow(for: email)
            .padding(.vertical, Spacing.xxxSmall)
            .tag(email.id)
        #endif
    }

    private func threadConnector(isLast: Bool) -> some View {
        HStack(spacing: 0) {
            ZStack(alignment: .top) {
                Rectangle()
                    .fill(AppColors.primary.opacity(0.25))
                    .frame(width: 1)
                    .frame(maxHeight: isLast ? 12 : .infinity)
            }
            .frame(width: 1)
            .padding(.leading, Spacing.xSmall)

            Rectangle()
                .fill(AppColors.primary.opacity(0.25))
                .frame(width: 10, height: 1)

            Circle()
                .fill(AppColors.primary.opacity(0.4))
                .frame(width: 4, height: 4)
        }
        .frame(width: 24)
    }

    private func emailRow(for email: MBOXParser.RawEmail) -> some View {
        #if os(iOS)
        iOSEmailRow(for: email)
        #else
        macOSEmailRow(for: email)
        #endif
    }

    #if os(iOS)
    private func iOSEmailRow(for email: MBOXParser.RawEmail) -> some View {
        EmailRowView(email: email, searchText: model.isNaturalLanguageMode ? "" : model.windowSearchText, showRiskIndicator: forensicManager.isEnabled || personaManager.selectedPersona == .legal,
                     evidenceProvider: model.searchEvidenceProvider,
                     onOpenAttachment: { id, ordinal, child in model.openEvidenceAttachment(id, ordinal, child) })
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                Button {
                        showRawSource(email)
                } label: {
                    Label("View Raw Source", systemImage: "doc.plaintext")
                }

                Button {
                    PlatformClipboard.copyString(email.headers["Subject"] ?? "")
                } label: {
                    Label("Copy Subject", systemImage: "doc.on.doc")
                }

                Button {
                    PlatformClipboard.copyString(email.headers["From"] ?? "")
                } label: {
                    Label("Copy Sender", systemImage: "person.crop.circle")
                }

                if modules.isEnabled(.aiInsights) {
                    Button {
                        let summary = EmailNLPEngine.summarizeEmail(email)
                        PlatformClipboard.copyString(summary)
                    } label: {
                        Label("Summarize (copy to clipboard)", systemImage: "sparkles")
                    }
                }

                if !email.attachments.isEmpty {
                    Divider()
                    Button {
                        saveAttachmentsForEmail(email)
                    } label: {
                        Label("Save Attachments (\(email.attachments.count))", systemImage: "arrow.down.circle")
                    }
                }

                if forensicManager.isEnabled {
                    Divider()
                    Menu("Evidence Tag") {
                        ForEach(ForensicManager.EvidenceTag.allCases, id: \.self) { tag in
                            Button {
                                forensicManager.tag(email.id, as: tag)
                                model.applyFilters()
                            } label: {
                                HStack {
                                    Label(tag.rawValue, systemImage: tag.icon)
                                    if forensicManager.tagForEmail(email.id) == tag {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
    }
    #endif

    @ObservedObject private var batesManager = BatesNumberingManager.shared

    private func macOSEmailRow(for email: MBOXParser.RawEmail) -> some View {
        HStack(spacing: Spacing.xSmall) {
            if forensicManager.isEnabled {
                let tag = forensicManager.tagForEmail(email.id)
                if tag != .none {
                    Text(LocalizedStringKey(tag.rawValue))
                        .scaledFont(size: 9, weight: .semibold)
                        .foregroundColor(tag.color)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(tag.color.opacity(0.12))
                        .cornerRadius(3)
                } else {
                    Image(systemName: "tag")
                        .scaledFont(size: 9)
                        .foregroundColor(.secondary)
                        .help("No evidence tag")
                }

                if let bates = batesManager.getBatesNumber(for: email.id) {
                    Text(bates)
                        .scaledFont(size: 9, weight: .medium, design: .monospaced)
                        .foregroundColor(.purple)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.08))
                        .cornerRadius(3)
                        .help("Bates number")
                }
            }

            if model.isPinned(email.id) {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundColor(.readableYellow)
                    .help("Pinned")
            }

            let priority = model.priorityLevel(for: email.id)
            if priority == .high {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(Typography.caption2)
                    .foregroundColor(.red)
                    .help("High priority")
            } else if priority == .medium {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(Typography.caption2)
                    .foregroundColor(.readableOrange)
                    .help("Medium priority")
            }

            EmailRowView(email: email, searchText: model.isNaturalLanguageMode ? "" : model.windowSearchText, showRiskIndicator: forensicManager.isEnabled || personaManager.selectedPersona == .legal,
                     evidenceProvider: model.searchEvidenceProvider,
                     onOpenAttachment: { id, ordinal, child in model.openEvidenceAttachment(id, ordinal, child) })
                .frame(maxWidth: .infinity, alignment: .leading)

            if let label = predictiveEngine.predictionLabel(for: email.id) {
                let score = predictiveEngine.predictionScore(for: email.id) ?? 0.5
                Text(label)
                    .font(.caption2)
                    .fontWeight(.medium)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(score > 0.7 ? Color.green.opacity(0.15) : score < 0.3 ? Color.red.opacity(0.15) : Color.orange.opacity(0.15))
                    .foregroundColor(score > 0.7 ? .readableGreen : score < 0.3 ? .red : .readableOrange)
                    .cornerRadius(3)
            }

            if custodianManager.isUnderLegalHold(email.id) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption2)
                    .foregroundColor(.readableOrange)
                    .help("Under legal hold")
            }

            Spacer(minLength: Spacing.xSmall)

            emailTagPills(for: email)

            Button {
                showRawSource(email)
            } label: {
                Image(systemName: "doc.plaintext")
                    .foregroundColor(AppColors.secondary)
            }
            .buttonStyle(.plain)
            .help("View raw RFC 822 source")
            .accessibilityLabel("View raw source")

            if !email.attachments.isEmpty {
                AttachmentsPopoverButton(attachments: email.attachments, ownerEmail: email)
            }
        }
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, Spacing.xxxSmall)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.medium)
                .fill(hoveringEmailID == email.id ? AppColors.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .focusRing()
        .onHover { isHovering in
            withAnimation(AnimationTiming.fast) {
                hoveringEmailID = isHovering ? email.id : nil
            }
        }
        .contextMenu {
            #if os(macOS)
            Button {
                let rehydrated = model.visibleEmails.first(where: { $0.id == email.id }) ?? email
                EmailDetailView(email: rehydrated)
                    .openInWindow(title: decodeMIMEHeader(rehydrated.headers["Subject"] ?? "Email"), storeManager: storeManager)
            } label: {
                Label("Open in Window", systemImage: "macwindow")
            }
            #endif

            Button {
                showRawSource(email)
            } label: {
                Label("View Raw Source", systemImage: "doc.plaintext")
            }

            Divider()

            Button {
                PlatformClipboard.copyString(email.headers["Subject"] ?? "")
            } label: {
                Label("Copy Subject", systemImage: "doc.on.doc")
            }

            Button {
                PlatformClipboard.copyString(email.headers["From"] ?? "")
            } label: {
                Label("Copy Sender", systemImage: "person.crop.circle")
            }

            Divider()

            if modules.isEnabled(.aiInsights) {
                Button {
                    let summary = EmailNLPEngine.summarizeEmail(email)
                    PlatformClipboard.copyString(summary)
                } label: {
                    Label("Summarize (copy to clipboard)", systemImage: "sparkles")
                }
            }

            if !email.attachments.isEmpty {
                Divider()
                Button {
                    saveAttachmentsForEmail(email)
                } label: {
                    Label("Save Attachments (\(email.attachments.count))", systemImage: "arrow.down.circle")
                }
            }

            if forensicManager.isEnabled {
                Divider()
                Menu("Evidence Tag") {
                    ForEach(ForensicManager.EvidenceTag.allCases, id: \.self) { tag in
                        Button {
                            forensicManager.tag(email.id, as: tag)
                            model.applyFilters()
                        } label: {
                            HStack {
                                Label(tag.rawValue, systemImage: tag.icon)
                                if forensicManager.tagForEmail(email.id) == tag {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .onDrag {
            let data = Self.emlDragData(rawSource: email.rawSource)
            let provider = NSItemProvider()
            let filename = sanitizeFilename(email.headers["Subject"] ?? "email") + ".eml"
            provider.suggestedName = filename
            provider.registerDataRepresentation(forTypeIdentifier: UTType.emailMessage.identifier, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
            return provider
        }
        #endif
    }

    /// The bytes a dragged-out message carries as an .eml: the stored source without the
    /// mbox envelope line it was parsed with (same rule as the .eml export, b515a69).
    nonisolated static func emlDragData(rawSource: String) -> Data {
        Data(MBOXRecordBuilder.strippingEnvelopeLine(rawSource).utf8)
    }

    #if os(iOS)
    private func iOSShareFile(at url: URL) {
        shareItems = [url]
        showShareSheet = true
    }
    #endif

    // MARK: - Email Tag Picker

    private enum EmailQuickTag: String, CaseIterable {
        case none = "—"
        case sent = "Sent"
        case received = "Received"
        case personal = "Personal"
        case transactional = "Transactional"
        case newsletter = "Newsletter"
        case promotional = "Promotional"
        case automated = "Automated"
        case relevant = "Relevant"
        case privileged = "Privileged"
        case irrelevant = "Irrelevant"
        case flagged = "Flagged"
        case suspicious = "Suspicious"
        case positive = "Positive"
        case negative = "Negative"
        case neutral = "Neutral"
        case highPriority = "High Priority"
        case mediumPriority = "Medium Priority"
        case hasAttachment = "Has Attachment"
        case phishing = "Phishing"

        var icon: String {
            switch self {
            case .none: return "tag"
            case .sent: return "arrow.up.circle"
            case .received: return "arrow.down.circle"
            case .personal: return "person.fill"
            case .transactional: return "creditcard"
            case .newsletter: return "newspaper"
            case .promotional: return "megaphone"
            case .automated: return "gearshape"
            case .relevant: return "checkmark.seal.fill"
            case .privileged: return "lock.shield.fill"
            case .irrelevant: return "xmark.circle"
            case .flagged: return "flag.fill"
            case .suspicious: return "exclamationmark.triangle.fill"
            case .positive: return "face.smiling"
            case .negative: return "face.dashed"
            case .neutral: return "minus.circle"
            case .highPriority: return "exclamationmark.triangle.fill"
            case .mediumPriority: return "exclamationmark.circle"
            case .hasAttachment: return "paperclip"
            case .phishing: return "shield.slash"
            }
        }

        var color: Color {
            switch self {
            case .none: return .secondary
            case .sent: return .blue
            case .received: return .teal
            case .personal: return .cyan
            case .transactional: return .indigo
            case .newsletter: return .mint
            case .promotional: return .pink
            case .automated: return .gray
            case .relevant: return .green
            case .privileged: return .orange
            case .irrelevant: return .gray
            case .flagged: return .red
            case .suspicious: return .purple
            case .positive: return .green
            case .negative: return .red
            case .neutral: return .gray
            case .highPriority: return .red
            case .mediumPriority: return .orange
            case .hasAttachment: return .brown
            case .phishing: return .red
            }
        }
    }

    // MARK: - Tag Corrections (persistence + mutation)

    private func loadTagCorrections() {
        guard !tagCorrectionsLoaded else { return }
        tagCorrectionsLoaded = true
        manualOverrideTags = TagOverridePersistence.load(key: TagOverridePersistence.manualKey)
            .mapValues { Set($0.compactMap(EmailQuickTag.init(rawValue:))) }
        suppressedAITags = TagOverridePersistence.load(key: TagOverridePersistence.suppressedKey)
            .mapValues { Set($0.compactMap(EmailQuickTag.init(rawValue:))) }
    }

    private func setManualTags(_ tags: Set<EmailQuickTag>?, for id: UUID) {
        manualOverrideTags[id] = (tags?.isEmpty ?? true) ? nil : tags
        TagOverridePersistence.save(
            manualOverrideTags.mapValues { Set($0.map(\.rawValue)) },
            key: TagOverridePersistence.manualKey)
    }

    private func suppressAITag(_ tag: EmailQuickTag, for id: UUID) {
        var hidden = suppressedAITags[id] ?? []
        hidden.insert(tag)
        suppressedAITags[id] = hidden
        TagOverridePersistence.save(
            suppressedAITags.mapValues { Set($0.map(\.rawValue)) },
            key: TagOverridePersistence.suppressedKey)
    }

    private func restoreAITags(for id: UUID) {
        suppressedAITags[id] = nil
        TagOverridePersistence.save(
            suppressedAITags.mapValues { Set($0.map(\.rawValue)) },
            key: TagOverridePersistence.suppressedKey)
    }

    // MARK: - Tag Resolution

    private func aiTags(for email: MBOXParser.RawEmail) -> [EmailQuickTag] {
        var tags: [EmailQuickTag] = []

        let isPhishing = model.phishingEmailIDs.contains(email.id)

        let forensicTag = forensicManager.tagForEmail(email.id)
        if forensicTag != .none {
            switch forensicTag {
            case .relevant: tags.append(.relevant)
            case .privileged: tags.append(.privileged)
            case .irrelevant: tags.append(.irrelevant)
            case .flagged: tags.append(.flagged)
            case .suspicious: tags.append(.suspicious)
            case .none: break
            }
        }

        let priority = model.priorityLevel(for: email.id)
        if priority == .high { tags.append(.highPriority) }
        else if priority == .medium { tags.append(.mediumPriority) }

        if isPhishing {
            tags.append(.phishing)
            tags.append(.suspicious)
        }

        if !isPhishing {
            if let score = model.sentimentScores[email.id] {
                if score > 0.4 { tags.append(.positive) }
                else if score < -0.4 { tags.append(.negative) }
                else { tags.append(.neutral) }
            }

            if let category = model.emailClassifications[email.id] {
                switch category {
                case .personal: tags.append(.personal)
                case .transactional: tags.append(.transactional)
                case .newsletter: tags.append(.newsletter)
                case .promotional: tags.append(.promotional)
                case .automated: tags.append(.automated)
                case .unknown: break
                }
            }
        }

        if tags.isEmpty {
            if email.messageType == "sent" { tags.append(.sent) }
            else if email.messageType == "received" { tags.append(.received) }
            if !email.attachments.isEmpty { tags.append(.hasAttachment) }
        }

        return tags
    }

    /// Simple mode shows labels you ACT on (category, High Priority,
    /// Phishing); Pro adds analyst labels (sentiment, Medium Priority);
    /// fact pills obey the "Show basic fact pills" advanced option.
    /// Display-only — nothing is removed from storage or filters.
    private func factsVisible(_ tags: [EmailQuickTag]) -> [EmailQuickTag] {
        let visible = Set(TagDisplayPolicy.visible(
            tags.map(\.rawValue),
            advancedMode: showAdvancedFeatures,
            showFacts: showBasicTagPills))
        return tags.filter { visible.contains($0.rawValue) }
    }

    private func basicTags(for email: MBOXParser.RawEmail) -> [EmailQuickTag] {
        var tags: [EmailQuickTag] = []
        if email.messageType == "sent" { tags.append(.sent) }
        else if email.messageType == "received" { tags.append(.received) }
        if !email.attachments.isEmpty { tags.append(.hasAttachment) }

        let forensicTag = forensicManager.tagForEmail(email.id)
        if forensicTag != .none {
            switch forensicTag {
            case .relevant: tags.append(.relevant)
            case .privileged: tags.append(.privileged)
            case .irrelevant: tags.append(.irrelevant)
            case .flagged: tags.append(.flagged)
            case .suspicious: tags.append(.suspicious)
            case .none: break
            }
        }
        return tags
    }

    private func activeTags(for email: MBOXParser.RawEmail) -> [EmailQuickTag] {
        let hidden = suppressedAITags[email.id] ?? []
        var all: [EmailQuickTag] = []
        if enableAIFeatures && aiTagsApplied && modules.isEnabled(.aiInsights) {
            all.append(contentsOf: factsVisible(aiTags(for: email)).filter { !hidden.contains($0) })
        } else {
            all.append(contentsOf: factsVisible(basicTags(for: email)))
        }
        if let manual = manualOverrideTags[email.id], !manual.isEmpty {
            all.append(contentsOf: manual.sorted { $0.rawValue < $1.rawValue })
        }
        return all
    }

    private func autoTagsOnly(for email: MBOXParser.RawEmail) -> [EmailQuickTag] {
        let auto = factsVisible(aiTagsApplied ? aiTags(for: email) : basicTags(for: email))
        let manual = manualOverrideTags[email.id] ?? []
        let hidden = suppressedAITags[email.id] ?? []
        return auto.filter { !manual.contains($0) && !hidden.contains($0) }
    }

    private func manualTagsOnly(for email: MBOXParser.RawEmail) -> [EmailQuickTag] {
        guard let manual = manualOverrideTags[email.id], !manual.isEmpty else { return [] }
        return Array(manual).sorted { $0.rawValue < $1.rawValue }
    }

    private func hasManualOverride(for emailID: UUID) -> Bool {
        guard let manual = manualOverrideTags[emailID] else { return false }
        return !manual.isEmpty
    }

    private func resolveCurrentTag(for email: MBOXParser.RawEmail) -> EmailQuickTag {
        activeTags(for: email).first ?? .none
    }

    // MARK: - Tag Pills (AI/BS/MN badges, dynamic dedup)

    private func tagBadge(_ code: String, color: Color) -> some View {
        Text(code)
            .scaledFont(size: 7, weight: .bold)
            .readableText(on: color)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(color)
            .clipShape(Capsule())
    }

    private func tagPillLabel(badge: String, badgeColor: Color, tags: [EmailQuickTag]) -> some View {
        let primary = tags.first ?? .none
        let extra = max(0, tags.count - 1)
        return HStack(spacing: 2) {
            tagBadge(badge, color: badgeColor)
            Image(systemName: primary.icon)
                .scaledFont(size: 9)
            Text(LocalizedStringKey(primary.rawValue))
                .scaledFont(size: 9, weight: .medium)
                .lineLimit(1)
            if extra > 0 {
                Text("+\(extra)")
                    .scaledFont(size: 8, weight: .bold)
                    .readableText(on: AppColors.secondary.opacity(0.6))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(AppColors.secondary.opacity(0.6))
                    .clipShape(Capsule())
            }
        }
        .foregroundColor(primary.color)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(primary.color.opacity(0.1))
        .cornerRadius(4)
    }

    @ViewBuilder
    private func emailTagPills(for email: MBOXParser.RawEmail) -> some View {
        let autoTags = autoTagsOnly(for: email)
        let manualTags = manualTagsOnly(for: email)

        HStack(spacing: 3) {
            if enableAIFeatures && aiTagsApplied && modules.isEnabled(.aiInsights) && !autoTags.isEmpty {
                Menu {
                    Section("AI Tags — click one to remove it") {
                        ForEach(autoTags, id: \.self) { tag in
                            Button {
                                suppressAITag(tag, for: email.id)
                            } label: {
                                Label(tag.rawValue, systemImage: tag.icon)
                            }
                        }
                    }
                    if let hidden = suppressedAITags[email.id], !hidden.isEmpty {
                        Button {
                            restoreAITags(for: email.id)
                        } label: {
                            Label("Restore \(hidden.count) removed AI tag\(hidden.count == 1 ? "" : "s")",
                                  systemImage: "arrow.uturn.backward")
                        }
                    }
                    Divider()
                    Section {
                        Label("AI can make mistakes — click a wrong tag above to remove it; use the tag button to add the right one.", systemImage: "exclamationmark.triangle")
                            .font(.caption2)
                    }
                } label: {
                    tagPillLabel(badge: "AI", badgeColor: AppColors.primary.opacity(0.7), tags: autoTags)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                #if os(macOS)
                .help("The AI's best guess about this email. Click to see every AI label — click a wrong one to remove it.")
                #endif
                .accessibilityLabel("AI tags: \(autoTags.map(\.rawValue).joined(separator: ", "))")
            } else if !aiTagsApplied && !autoTags.isEmpty {
                Menu {
                    Section("Advanced Labels — plain facts") {
                        ForEach(autoTags, id: \.self) { tag in
                            Label(tag.rawValue, systemImage: tag.icon)
                        }
                    }
                    if enableAIFeatures, modules.isEnabled(.aiInsights) {
                        Section {
                            Button {
                                aiTagsApplied = true
                            } label: {
                                Label("Apply AI for smarter tags", systemImage: "brain")
                            }
                        }
                    }
                    Divider()
                    Section {
                        Label("Auto-tags may be inaccurate. Use manual tags to correct.", systemImage: "exclamationmark.triangle")
                            .font(.caption2)
                    }
                } label: {
                    tagPillLabel(badge: "ADV", badgeColor: .gray, tags: autoTags)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                #if os(macOS)
                .help("Advanced labels — plain facts read from the email (Sent, Received, attachment). Shown only with Pro on and the fact-pill option enabled.")
                #endif
                .accessibilityLabel("Advanced labels: \(autoTags.map(\.rawValue).joined(separator: ", "))")
            }

            if !manualTags.isEmpty {
                Menu {
                    Section("Manual Tags") {
                        ForEach(manualTags, id: \.self) { tag in
                            Label(tag.rawValue, systemImage: tag.icon)
                        }
                    }
                    Divider()
                    Button {
                        setManualTags(nil, for: email.id)
                    } label: {
                        Label("Clear Manual Tags", systemImage: "xmark.circle")
                    }
                } label: {
                    tagPillLabel(badge: "MN", badgeColor: .purple, tags: manualTags)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                #if os(macOS)
                .help("Your own labels for this email — they always win over the AI's. Click to review or clear them.")
                #endif
                .accessibilityLabel("Manual tags: \(manualTags.map(\.rawValue).joined(separator: ", "))")
            }

            manualTagButton(for: email)
        }
    }

    private func manualTagButton(for email: MBOXParser.RawEmail) -> some View {
        let currentManual = manualOverrideTags[email.id] ?? []
        return Menu {
            Section("Category") {
                manualTagToggle(.personal, current: currentManual, email: email)
                manualTagToggle(.transactional, current: currentManual, email: email)
                manualTagToggle(.newsletter, current: currentManual, email: email)
                manualTagToggle(.promotional, current: currentManual, email: email)
                manualTagToggle(.automated, current: currentManual, email: email)
            }
            if showAdvancedFeatures {
                Section("Sentiment") {
                    manualTagToggle(.positive, current: currentManual, email: email)
                    manualTagToggle(.negative, current: currentManual, email: email)
                    manualTagToggle(.neutral, current: currentManual, email: email)
                }
            }
            if showAdvancedFeatures {
                Section("Evidence") {
                    manualTagToggle(.relevant, current: currentManual, email: email)
                    manualTagToggle(.privileged, current: currentManual, email: email)
                    manualTagToggle(.irrelevant, current: currentManual, email: email)
                    manualTagToggle(.flagged, current: currentManual, email: email)
                    manualTagToggle(.suspicious, current: currentManual, email: email)
                }
            }
            Section("Other") {
                manualTagToggle(.highPriority, current: currentManual, email: email)
                if showAdvancedFeatures {
                    manualTagToggle(.mediumPriority, current: currentManual, email: email)
                }
                manualTagToggle(.phishing, current: currentManual, email: email)
            }
            if let hidden = suppressedAITags[email.id], !hidden.isEmpty {
                Section {
                    Button {
                        restoreAITags(for: email.id)
                    } label: {
                        Label("Restore \(hidden.count) removed AI tag\(hidden.count == 1 ? "" : "s")",
                              systemImage: "arrow.uturn.backward")
                    }
                }
            }
            if !currentManual.isEmpty {
                Divider()
                Button {
                    setManualTags(nil, for: email.id)
                } label: {
                    Label("Clear All Manual Tags", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "tag.fill")
                .scaledFont(size: 10)
                .foregroundColor(currentManual.isEmpty ? AppColors.secondary : .purple)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        #if os(macOS)
        .help("Add your own label to this email — category, mood, priority or phishing. Checkmarks show what's applied; click again to remove.")
        #endif
        .accessibilityLabel("Set manual tags")
    }

    @ViewBuilder
    private func manualTagToggle(_ tag: EmailQuickTag, current: Set<EmailQuickTag>, email: MBOXParser.RawEmail) -> some View {
        Button {
            var tags = manualOverrideTags[email.id] ?? []
            if tags.contains(tag) {
                tags.remove(tag)
            } else {
                tags.insert(tag)
            }
            setManualTags(tags, for: email.id)
        } label: {
            HStack {
                Label(tag.rawValue, systemImage: tag.icon)
                if current.contains(tag) {
                    Spacer()
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                }
            }
        }
    }

    private func saveAttachmentsForEmail(_ email: MBOXParser.RawEmail) {
        // Ask BEFORE the folder panel whether anything can actually be
        // recovered. `AttachmentHydrator.canRead` exists for exactly this —
        // its doc says so — and had no caller, so the user picked a
        // destination, waited, and was then told "0 saved, N failed". Most
        // often that means the message's source volume is not mounted, which
        // is worth saying rather than counting.
        let cache = AttachmentHydrator.Cache()
        let readable = email.attachments.enumerated().filter {
            AttachmentHydrator.canRead($0.element, index: $0.offset, email: email, cache: cache)
        }
        guard !readable.isEmpty else {
            listExportError = email.attachments.isEmpty
                ? "This message has no attachments."
                : "None of the \(email.attachments.count) attachment(s) can be read. The original file may not be available — check that the source volume is mounted."
            return
        }

        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        #else
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #endif
        // Pre-counted above: anything unreadable is reported as skipped
        // rather than attempted, so a failure here is a genuine write error.
        var failedCount = email.attachments.count - readable.count
        // A stored email has no live temp file; re-extract from raw MIME so
        // "Save attachments" works on an archived message, not only on one
        // parsed this session.
        for (index, att) in readable {
            guard let data = AttachmentHydrator.data(for: att, index: index,
                                                     email: email, cache: cache) else {
                failedCount += 1
                continue
            }
            let source = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "_" + att.filename)
            guard (try? data.write(to: source, options: .atomic)) != nil else {
                failedCount += 1
                continue
            }
            do {
                let safeName = att.filename
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "\\", with: "_")
                    .replacingOccurrences(of: "..", with: "_")
                try FileUtils.copyFile(from: source, to: folder.appendingPathComponent(safeName))
            } catch {
                failedCount += 1
            }
        }
        if failedCount > 0 {
            // Separate "could not be read" from "could not be written": the
            // first is a missing source, the second a destination problem, and
            // they need different actions from the user.
            let unreadable = email.attachments.count - readable.count
            let writeFailures = failedCount - unreadable
            var parts: [String] = []
            if unreadable > 0 { parts.append("\(unreadable) could not be read from this message") }
            if writeFailures > 0 { parts.append("\(writeFailures) could not be written to that folder") }
            listExportError = "Saved \(readable.count - writeFailures) of \(email.attachments.count): "
                + parts.joined(separator: "; ") + "."
        }
        #if os(iOS)
        if failedCount == 0 {
            iOSShareFile(at: folder)
        }
        #endif
    }

    // MARK: - Download All Attachments
    private var totalAttachments: Int {
        // WIN-03: the save streams the whole list, so the count is the whole list's.
        if !model.isNarrowedWithinLoaded, let total = model.queryAttachmentTotal { return total }
        return model.visibleEmails.map { $0.attachments.count }.reduce(0, +)
    }
    private static let freeAttachmentLimit = StoreManager.freeAttachmentDownloadsPerDay
    @AppStorage("freeAttachmentDownloadCount") private var freeAttachmentDownloadCount: Int = 0

    private func downloadAllAttachments() {
            #if os(macOS)
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Save All"

            guard panel.runModal() == .OK, let folderURL = panel.url else { return }
            #else
            let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("all_attachments", isDirectory: true)
            try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            #endif

            // Part O: streams the current query from the store (bounded
            // batches) and copies attachment files as it goes — the preview
            // array is never the source; premium is unlimited via streaming,
            // not via an Int.max whole-array walk.
            let scope: ArchiveSelectionScope = .query(model.currentArchiveQuery, exclusions: [])
            // LIFE-06: saving your own attachments is reading — unlimited once a plan was held.
            let cap: Int? = storeManager.accessPolicy.attachmentDownloadLimit(usedToday: freeAttachmentDownloadCount,
                                                                             freeAllowance: Self.freeAttachmentLimit)
            ExportRunCenter.shared.run(title: String(localized: "Saving attachments")) {
                do {
                    let outcome = try await ArchiveExportService.shared.exportAttachments(
                        scope: scope, to: folderURL, maxAttachments: cap,
                        onProgress: { ExportRunCenter.shared.update(done: $0, total: $1) })
                    if !storeManager.isPremium {
                        freeAttachmentDownloadCount += outcome.saved
                    }
                    if outcome.capped {
                        storeManager.requestPurchase(.personal, feature: String(localized: "Attachment Downloads"),
                                                     reason: String(localized: "The Free plan saves 10 attachments a day. Personal and Professional have no daily limit."))
                        listExportError = "Free limit: saved \(outcome.saved) attachments today. Personal and Professional have no daily limit."
                    }
                    // Review B12: attachments that could not be produced are said, never hidden.
                    if outcome.failed > 0, let line = ExportJobRunner.attachmentShortfall(outcome) {
                        listExportError = line
                    }
                    #if os(iOS)
                    if outcome.saved > 0 { iOSShareFile(at: folderURL) }
                    #endif
                } catch is CancellationError {
                    listExportError = "Attachment download cancelled."
                } catch {
                    listExportError = "Failed to save attachments: \(error.localizedDescription)"
                }
            }
        }

    private var personaListTitle: String {
        switch personaManager.selectedPersona {
        case .forensic: return String(localized: "Evidence")
        case .legal: return String(localized: "Documents")
        case .itAdmin: return String(localized: "Messages")
        case .researcher: return String(localized: "Corpus")
        case .journalist, .personal, .general: return String(localized: "Emails")
        }
    }

    // MARK: - Export Filtered Emails — THE unified format list
    /// Same formats as the sidebar and the open-email menu, over the CURRENT
    /// filtered query, streamed from the store.
    private var unifiedExportSections: some View {
        UnifiedExportSections(
            scope: { .query(model.currentArchiveQuery, exclusions: []) },
            emlRender: { model.viewModel.exportEmailAsEML($0) },
            emailCount: model.queryTotalCount,
            share: { url in
                #if os(iOS)
                iOSShareFile(at: url)
                #endif
            },
            exportPST: { appState.triggerExportPST = true },
            errorMessage: $listExportError
        )
        .environmentObject(storeManager)
    }

}

// MARK: - Email Row
struct EmailRowView: View {
    let email: MBOXParser.RawEmail
    var searchText: String = ""
    var showRiskIndicator: Bool = false
    /// IPAD-03 / FIND-05: with the search model answering, the strip shows the
    /// evidence the index returned for this row (the attachment, or the file
    /// inside it) instead of the heuristic attribution.
    var evidenceProvider: ((EmailID) async -> [MatchEvidence])? = nil
    /// FIND-05: opens the attachment (or the file inside it) a chip names.
    var onOpenAttachment: ((EmailID, Int, String?) -> Void)? = nil
    @State private var evidence: [MatchEvidence] = []
    @Environment(\.windowSizeClass) private var sizeClass
    /// `.increased` when the row is drawn on the open-email fill (iPad list):
    /// every line then turns white instead of keeping its usual dark colours.
    @Environment(\.backgroundProminence) private var prominence
    @AppStorage("emailListDensity") private var density = "comfortable"
    @AppStorage("showEmailPreviews") private var showPreviews = true

    private var verticalPadding: CGFloat {
        #if os(iOS)
        return Spacing.xSmall
        #else
        switch density {
        case "compact": return Spacing.xxxSmall
        case "spacious": return Spacing.small
        default: return Spacing.xxSmall
        }
        #endif
    }

    private var senderName: String {
        email.headers["From"]?.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? "?"
    }

    private var riskScore: Int {
        showRiskIndicator ? ForensicManager.assessRisk(for: email).score : 0
    }

    private var riskTint: Color {
        riskScore >= 75 ? .red : riskScore >= 55 ? .orange : .yellow
    }

    /// A7: the search read through the one compiler, so highlighting and the
    /// matched-field strip attribute `from:alice report` the way the store
    /// executed it — not by looking for the literal whole string.
    private var matchTerms: SearchMatchTerms {
        SearchMatchTerms(searchText: searchText)
    }

    private var matchedFields: [SearchMatchField] {
        matchTerms.matchedFields(in: email)
    }

    var body: some View {
        Group {
            #if os(iOS)
            iOSRow
            #else
            macOSRow
            #endif
        }
        .task(id: "\(email.id.uuidString)#\(searchText)#\(evidenceProvider != nil)") {
            guard let evidenceProvider else { evidence = []; return }
            evidence = await evidenceProvider(email.id)
        }
    }

    /// The matched-in strip: the index's evidence on the search model, the
    /// heuristic field chips otherwise.
    @ViewBuilder
    private var matchStrip: some View {
        if evidenceProvider != nil {
            MatchEvidenceChips(evidence: evidence, emailID: email.id,
                               onOpenAttachment: onOpenAttachment.map { open in { ordinal, childPath in open(email.id, ordinal, childPath) } })
        } else {
            SearchMatchFieldChips(fields: matchedFields)
        }
    }

    /// The open email's row on iPad. Deeper than the system blue so white text
    /// passes 4.5:1 (5.8:1; the preview line at 90 % white about 4.8:1), where
    /// white on #0088FF is only 3.5:1. Outside `#if os(iOS)` so the Mac test
    /// target can check the contrast.
    static let openRowFill = Color(red: 0, green: 0x62 / 255, blue: 0xCC / 255)

    #if os(iOS)
    private var onFill: Bool { prominence == .increased }
    private var primaryText: Color { onFill ? .white : .primary }
    private var secondaryText: Color { onFill ? .white.opacity(0.9) : .secondary }

    private var iOSRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Row 1: Sender
            Text(senderName)
                .font(.body)
                .fontWeight(.semibold)
                .foregroundColor(primaryText)
                .lineLimit(1)

            // Row 2: Subject
            Text(email.headers["Subject"] ?? "(No Subject)")
                .font(.subheadline)
                .foregroundColor(primaryText)
                .lineLimit(2)

            matchStrip

            // Row 3: Preview
            if showPreviews {
                let previewSource = email.isBodyCompacted ? email.bodyPreview : String(email.plainBody.prefix(150))
                let preview = previewSource.replacingOccurrences(of: "\n", with: " ")
                if !preview.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(preview)
                        .font(.footnote)
                        .foregroundColor(secondaryText)
                        .lineLimit(2)
                }
            }

            // Row 4: Date + metadata
            HStack(spacing: 8) {
                Text(parseDate(email.headers["Date"]))
                    .font(.caption)
                    .foregroundColor(secondaryText)

                if !email.attachments.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "paperclip")
                            .font(.caption2)
                        Text("\(email.attachments.count)")
                            .font(.caption2)
                    }
                    .foregroundColor(secondaryText)
                }

                if email.messageType == "sent" {
                    HStack(spacing: 2) {
                        Image(systemName: "paperplane.fill")
                            .scaledFont(size: 9)
                        Text("Sent")
                            .font(.caption2)
                    }
                    .foregroundColor(onFill ? .white : .blue)
                }

                Spacer()
                // No chevron here: the iPhone list's NavigationLink draws one,
                // and the iPad list selects in place (two chevrons, found in V9).
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(email.headers["Subject"] ?? "No Subject"), from \(senderName)")
    }
    #endif

    private var macOSRow: some View {
        HStack(alignment: .top, spacing: Spacing.xSmall) {
            ContactAvatar(name: senderName, size: sizeClass == .compact ? 26 : 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(highlightedText(senderName, field: .sender))
                        .font(.footnote)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    if riskScore > 20 {
                        HStack(spacing: 2) {
                            Image(systemName: riskScore >= 55 ? "exclamationmark.triangle.fill" : "exclamationmark.shield.fill")
                                .scaledFont(size: 9)
                            Text("\(riskScore)")
                                .scaledFont(size: 9, weight: .bold, design: .monospaced)
                        }
                        // Coloured text (yellow, orange, red) fails contrast on a
                        // light row: the colour lives in the badge's fill and
                        // border, the number and icon stay full strength.
                        .foregroundColor(.primary)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(riskTint.opacity(0.3), in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(riskTint, lineWidth: 1))
                    }
                    Spacer()
                    Text(parseDate(email.headers["Date"]))
                        .font(.caption)
                        // The audit judges the row as one element by its
                        // faintest text; system secondary grey fell just below
                        // 4.5:1 on some rows. Still lighter than the subject.
                        .foregroundColor(Color.secondary)
                }

                Text(highlightedText(email.headers["Subject"] ?? "(No Subject)", field: .subject))
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                matchStrip

                if showPreviews && sizeClass != .compact {
                    let previewSource = email.isBodyCompacted ? email.bodyPreview : String(email.plainBody.prefix(100))
                    let preview = previewSource.replacingOccurrences(of: "\n", with: " ")
                    if !preview.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text(highlightedText(preview, field: .body))
                            .font(.caption)
                            .foregroundColor(Color.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, verticalPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(email.headers["Subject"] ?? "No Subject"), from \(senderName)")
    }

    /// Highlights every term the search asks of `field` (its operator value
    /// plus the free-text terms). Case-insensitive, non-overlapping per term.
    private func highlightedText(_ text: String, field: SearchMatchField) -> AttributedString {
        var result = AttributedString(text)
        let terms = matchTerms.highlightTerms(for: field)
        guard !terms.isEmpty else { return result }
        let lowered = text.lowercased()
        for term in terms where !term.isEmpty {
            var searchStart = lowered.startIndex
            while let range = lowered.range(of: term, range: searchStart..<lowered.endIndex) {
                let attrStart = AttributedString.Index(range.lowerBound, within: result)
                let attrEnd = AttributedString.Index(range.upperBound, within: result)
                if let attrStart, let attrEnd {
                    result[attrStart..<attrEnd].backgroundColor = .yellow.opacity(0.4)
                    result[attrStart..<attrEnd].foregroundColor = .primary
                }
                searchStart = range.upperBound
            }
        }
        return result
    }

    private static let sameYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, yyyy"
        return f
    }()

    private func parseDate(_ raw: String?) -> String {
        guard let raw = raw, let date = MBOXParser.parseDate(raw) else { return "" }
        let calendar = Calendar.current
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return Self.sameYearFormatter.string(from: date)
        }
        return Self.fullDateFormatter.string(from: date)
    }
}

// MARK: - Dismissable Filter Chip
struct DismissableFilterChip: View {
    let label: String
    let icon: String
    var color: Color = .secondary
    @Binding var isActive: Bool
    var onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                    isActive.toggle()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: icon)
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(label)
                        .font(.caption)
                        .fontWeight(.medium)
                }
                .padding(.leading, 10)
                .padding(.trailing, onRemove != nil ? 4 : 10)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .help(isActive
                  ? "“\(label)” filter is ON — click to turn it off"
                  : "Filter the list to \(label) emails — combines with the other active chips")

            if let onRemove {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                        onRemove()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(size: 8, weight: .bold)
                        .padding(3)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .accessibilityLabel("Remove \(label) filter")
            }
        }
        .background(isActive ? color : AppColors.backgroundSecondary.opacity(0.8))
        .foregroundColor(isActive ? .white : color)
        .clipShape(Capsule())
        .accessibilityLabel("Filter \(label)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Quick Filter Chip
struct QuickFilterChip: View {
    let label: String
    let icon: String
    @Binding var isActive: Bool

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                isActive.toggle()
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.caption)
                    .fontWeight(.medium)
                Text(label)
                    .font(.caption)
                    .fontWeight(.medium)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isActive ? AppColors.primary : AppColors.backgroundSecondary.opacity(0.8))
            .foregroundColor(isActive ? .white : AppColors.secondary)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter \(label)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

struct AIFilterChip: View {
    let label: String
    let icon: String
    @Binding var isActive: Bool
    var isComputing: Bool = false

    var body: some View {
        Button {
            guard !isComputing else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                isActive.toggle()
            }
        } label: {
            HStack(spacing: 3) {
                if isComputing && !isActive {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 10, height: 10)
                } else {
                    Image(systemName: icon)
                        .font(.caption)
                        .fontWeight(.medium)
                }
                Text(label)
                    .font(.caption)
                    .fontWeight(.medium)
                Image(systemName: "sparkles")
                    .font(.caption2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isActive ? Color.purple : AppColors.backgroundSecondary.opacity(0.8))
            .foregroundColor(isActive ? .white : .purple.opacity(0.8))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.purple.opacity(isActive ? 0 : 0.3), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isComputing)
        .accessibilityLabel("AI Filter \(label)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Attachments Popover
struct AttachmentsPopoverButton: View {
    #if os(iOS)
    @State private var shareURL: URL?
    @State private var showShare = false
    #endif
    @State private var saveError: String?
    let attachments: [AttachmentMetadata]
    /// The owning message: an archived email keeps its attachment bytes in the
    /// raw MIME, so saving needs the message, not just the metadata.
    var ownerEmail: MBOXParser.RawEmail? = nil
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Image(systemName: "paperclip")
                .foregroundColor(AppColors.secondary)
        }
        .accessibilityLabel("Attachments")
        .buttonStyle(.plain)
        .popover(isPresented: $showPopover) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                HStack {
                    Text("Attachments (\(attachments.count))")
                        .font(Typography.headline)
                    Spacer()
                    Button {
                        showPopover = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(AppColors.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close attachments")
                }
                Divider()
                ForEach(Array(attachments.enumerated()), id: \.offset) { _, att in
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: iconForFileType(att.filename))
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.primary)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(att.filename.isEmpty ? "Unnamed" : att.filename)
                                .font(Typography.caption1)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(att.mimeType) · \(formatAttachmentSize(att.size))")
                                .font(Typography.caption2)
                                .foregroundColor(AppColors.secondary)
                        }
                        Spacer()
                        if att.fileURL != nil {
                            Button {
                                saveAttachment(att)
                            } label: {
                                Image(systemName: "arrow.down.circle")
                                    .font(Typography.caption1)
                                    .foregroundColor(AppColors.primary)
                            }
                            .accessibilityLabel("Save attachment")
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .help(Text(verbatim: "Save \(att.filename)"))
                            #endif
                            .accessibilityLabel("Save \(att.filename)")
                        }
                    }
                }
            }
            .padding(Spacing.small)
            .frame(width: 280)
        }
        #if !os(macOS)
        .sheet(isPresented: $showShare) {
            if let url = shareURL {
                ShareSheet(items: [url])
            }
        }
        #endif
        .alert("Save Failed", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .accessibilityLabel("\(attachments.count) attachments")
    }

    private func iconForFileType(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.fill"
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return "photo"
        case "doc", "docx": return "doc.text.fill"
        case "xls", "xlsx", "csv": return "tablecells"
        case "zip", "gz", "tar", "rar": return "archivebox"
        case "mp3", "wav", "aac": return "music.note"
        case "mp4", "mov", "avi": return "film"
        case "html", "htm": return "globe"
        case "txt", "rtf": return "doc.text"
        default: return "doc"
        }
    }

    private func formatAttachmentSize(_ bytes: Int) -> String {
        let kb = Double(bytes) / 1024
        let mb = kb / 1024
        return mb >= 1 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", kb)
    }

    private func saveAttachment(_ att: AttachmentMetadata) {
        // Same reason as the bulk path: an archived message carries its
        // attachment bytes inside the raw MIME, not in a temp file.
        let sourceURL: URL
        if let live = att.fileURL, FileManager.default.fileExists(atPath: live.path) {
            sourceURL = live
        } else if let email = ownerEmail,
                  let index = email.attachments.firstIndex(where: { $0.filename == att.filename }),
                  let data = AttachmentHydrator.data(for: att, index: index, email: email),
                  case let staged = FileManager.default.temporaryDirectory
                      .appendingPathComponent(UUID().uuidString + "_" + att.filename),
                  (try? data.write(to: staged, options: .atomic)) != nil {
            sourceURL = staged
        } else {
            saveError = "The bytes for \(att.filename) could not be recovered from this message."
            return
        }
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = att.filename
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            do {
                try FileUtils.copyFile(from: sourceURL, to: dest)
            } catch {
                saveError = "Failed to save \(att.filename): \(error.localizedDescription)"
            }
        }
        #else
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(att.filename)
        do {
            try FileUtils.copyFile(from: sourceURL, to: dest)
            shareURL = dest
            // Dismiss the popover first; on iPhone it presents as a sheet and
            // would conflict with the share sheet otherwise.
            showPopover = false
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300000000)
                showShare = true
            }
        } catch {
            showPopover = false
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300000000)
                saveError = "Failed to save \(att.filename): \(error.localizedDescription)"
            }
        }
        #endif
    }
}

// MARK: - Raw Source View
struct RawSourceView: View {
    let rawText: String
    var reconstructed: Bool = false
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var highlightedSource: AttributedString?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                    Label("Raw RFC 822 Source", systemImage: "doc.plaintext")
                        .font(Typography.title2)
                    Text(reconstructed
                         ? "Reconstructed from saved headers and body"
                         : "The original email source including all headers and MIME encoding")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }
                Spacer()

                Button {
                    PlatformClipboard.copyString(rawText)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .accessibilityLabel("Copy")
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Copy raw source to clipboard")
                #endif
                .accessibilityLabel("Copy raw source")

                Button(action: { if let onClose { onClose() } else { dismiss() } }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .accessibilityLabel("Close")
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Close")
                #endif
                .accessibilityLabel("Close raw source view")
            }
            .padding(Spacing.medium)

            Divider()
            if reconstructed {
                Label("The original raw source wasn't stored when this email was imported by an older version — this is a reconstruction from the saved headers and body. Restore the original via Settings ▸ Restore Full Fidelity from Original Files.",
                      systemImage: "info.circle")
                    .font(Typography.caption1)
                    .foregroundColor(.readableOrange)
                    .padding(Spacing.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
            }
            ScrollView([.vertical, .horizontal]) {
                if let highlighted = highlightedSource {
                    Text(highlighted)
                        .font(Typography.monoBody)
                        .textSelection(.enabled)
                        .padding(Spacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(rawText)
                        .font(Typography.monoBody)
                        .textSelection(.enabled)
                        .padding(Spacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(AppColors.backgroundTertiary)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Raw email source")
        .task {
            highlightedSource = Self.syntaxHighlight(rawText)
        }
    }

    private static func syntaxHighlight(_ source: String) -> AttributedString {
        var result = AttributedString()
        let lines = source.components(separatedBy: "\n")
        let headerKeyColor = Color.blue
        let headerValueColor = Color.primary
        let boundaryColor = Color.purple
        let quotedColor = Color.orange
        let commentColor = Color.secondary

        var inBody = false

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if !inBody && trimmed.isEmpty {
                inBody = true
                result.append(AttributedString("\n"))
                continue
            }

            var attrLine: AttributedString

            if !inBody {
                if let colonRange = line.range(of: ":") {
                    let key = String(line[line.startIndex..<colonRange.lowerBound])
                    let value = String(line[colonRange.upperBound...])
                    var keyAttr = AttributedString(key + ":")
                    keyAttr.foregroundColor = headerKeyColor
                    var valAttr = AttributedString(value)
                    valAttr.foregroundColor = headerValueColor
                    attrLine = keyAttr
                    attrLine.append(valAttr)
                } else if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    var contAttr = AttributedString(line)
                    contAttr.foregroundColor = headerValueColor
                    attrLine = contAttr
                } else {
                    attrLine = AttributedString(line)
                }
            } else if trimmed.hasPrefix("--") && (trimmed.contains("boundary") || trimmed.count > 20) {
                var boundaryAttr = AttributedString(line)
                boundaryAttr.foregroundColor = boundaryColor
                boundaryAttr.font = .system(.caption, design: .monospaced).bold()
                attrLine = boundaryAttr
            } else if trimmed.hasPrefix(">") {
                var quotedAttr = AttributedString(line)
                quotedAttr.foregroundColor = quotedColor
                attrLine = quotedAttr
            } else if !inBody && (trimmed.hasPrefix("(") || trimmed.hasPrefix(";")) {
                var commentAttr = AttributedString(line)
                commentAttr.foregroundColor = commentColor
                attrLine = commentAttr
            } else if trimmed.hasPrefix("Content-") || trimmed.hasPrefix("MIME-") {
                if let colonRange = line.range(of: ":") {
                    let key = String(line[line.startIndex..<colonRange.lowerBound])
                    let value = String(line[colonRange.upperBound...])
                    var keyAttr = AttributedString(key + ":")
                    keyAttr.foregroundColor = headerKeyColor
                    var valAttr = AttributedString(value)
                    valAttr.foregroundColor = headerValueColor
                    attrLine = keyAttr
                    attrLine.append(valAttr)
                } else {
                    attrLine = AttributedString(line)
                }
            } else {
                attrLine = AttributedString(line)
            }

            result.append(attrLine)
            if index < lines.count - 1 {
                result.append(AttributedString("\n"))
            }
        }
        return result
    }
}

// MARK: - Reply Stats View
struct ReplyStatsView: View {
    /// Inspector hosting: dismiss() would close the WINDOW — hosts pass a
    /// closure clearing their own presentation state instead.
    var onClose: (() -> Void)? = nil
    /// Part G4: reply frequency comes from a bounded SQL GROUP BY over the
    /// store (ArchiveAggregateService.replyRecipientCounts), not a preview-
    /// array walk. The view loads its own data for the given sender.
    let senderEmail: String
    @State private var replyData: [String: Int] = [:]
    @State private var isLoading = true
    /// v1 parity: when no sender address is set, the archive owner is
    /// auto-detected (v1's annotate() did the same with most-common-From),
    /// so the stats populate without any manual setup.
    @State private var resolvedSender: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            HStack {
                Label("Reply Frequency", systemImage: "chart.bar.fill")
                    .font(Typography.title2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { if let onClose { onClose() } else { dismiss() } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .accessibilityLabel("Close")
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Close this stats view")
                #endif
                .accessibilityLabel("Close reply statistics")
            }

            Text("Shows how many emails you sent to each recipient. Longer bars mean more replies.")
                .font(Typography.caption1)
                .foregroundColor(AppColors.secondary)

            Divider()
            if isLoading {
                VStack {
                    Spacer()
                    ProgressView("Computing reply statistics…")
                        .font(Typography.callout)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if replyData.isEmpty {
                // Say WHY it's empty: reply stats count recipients of emails
                // sent FROM the user's address — different from the sidebar's
                // per-sender counts, and impossible without a sender address.
                EmptyStateView(
                    icon: "chart.bar",
                    title: resolvedSender.isEmpty
                        ? "Couldn't detect your email address"
                        : "No sent emails found",
                    message: resolvedSender.isEmpty
                        ? "Reply statistics count the emails YOU sent to each recipient. mailin couldn't detect your address in this archive \u{2014} enter it in the sidebar's sender field (or Settings \u{25B8} Default Sender)."
                        : "No emails sent from \(resolvedSender) exist in this archive, so there are no reply statistics. (The sidebar's Reply Frequency list is different \u{2014} it counts emails per sender across the whole archive.)"
                )
            } else {
                let sorted = replyData.sorted { $0.value > $1.value }
                let maxCount = sorted.first?.value ?? 1
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.xSmall) {
                        ForEach(sorted, id: \.key) { email, count in
                            HStack {
                                Text(email)
                                    .font(Typography.monoSmall)
                                    .frame(width: 220, alignment: .leading)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                GeometryReader { geo in
                                    RoundedRectangle(cornerRadius: CornerRadius.small)
                                        .fill(
                                            LinearGradient(
                                                colors: [AppColors.primary, AppColors.primary.opacity(0.6)],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        .frame(
                                            width: geo.size.width * CGFloat(count) / CGFloat(maxCount),
                                            height: 10
                                        )
                                }
                                .frame(height: 10)
                                Text("\(count)")
                                    .font(Typography.caption1)
                                    .frame(width: 30, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.vertical, Spacing.small)
                }
            }
        }
        .padding(Spacing.medium)
        .task {
            var sender = senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            if sender.isEmpty {
                sender = (try? await SQLiteEmailStore.shared.detectOwnerAddress()) ?? ""
                if !sender.isEmpty {
                    UserDefaults.standard.set(sender, forKey: "defaultSenderEmail")
                }
            }
            resolvedSender = sender
            replyData = (try? await ArchiveAggregateService.shared.replyRecipientCounts(senderEmail: sender)) ?? [:]
            isLoading = false
        }
    }
}
