@testable import ArchiveCore
//
//  ArchiveListView.swift
//  maxmailin
//
//  Stage 5 Wave 1B/1C/1D (v2-core-cutover): the production browse surface — a
//  clean, standalone list that renders bounded `EmailSummary` pages from
//  `ArchiveListViewModel` and hydrates detail by id via `ArchiveDetailViewModel`.
//  It replaces the legacy 3,460-line array-backed list for the NORMAL browse
//  path; feature-rich legacy paths stay on the old view until their own slices.
//
//  No `RawEmail` is required to render a row; a full email is fetched only when
//  a row is opened.
//
//  A2: the list itself is `ArchiveListPane`, shared by this two-pane view
//  (iPhone, compact hosts) and by `ArchiveThreePaneView` (sidebar / list /
//  detail), so both page the same rows with the same keys.
//

import SwiftUI

enum ArchiveDateScope: String, CaseIterable, Identifiable {
    case all = "All Time"
    case days30 = "Last 30 Days"
    case days90 = "Last 90 Days"
    case year = "Last Year"
    var id: String { rawValue }
    var after: Date? {
        switch self {
        case .all: return nil
        case .days30: return Calendar.current.date(byAdding: .day, value: -30, to: Date())
        case .days90: return Calendar.current.date(byAdding: .day, value: -90, to: Date())
        case .year: return Calendar.current.date(byAdding: .year, value: -1, to: Date())
        }
    }
}

struct ArchiveListView: View {
    @StateObject private var model: ArchiveListViewModel
    @StateObject private var detail: ArchiveDetailViewModel
    @State private var selectedID: EmailID?
    @State private var searchText = ""
    @State private var scope: ArchiveDateScope = .all
    @State private var searchTask: Task<Void, Never>?
    // SEARCH-01: the same Advanced Search builder as the three-pane shell —
    // every plan, on the data the plan may access.
    @State private var spec: SearchSpec?
    @State private var unresolved = 0
    @State private var showAdvancedSearch = false
    /// WORD-01: the typed words match whole words only (shared with the main list).
    @AppStorage(ParsedEmailListViewModel.wholeWordsKey) private var wholeWords = false
    @Environment(AppStateManager.self) private var appState: AppStateManager?
    @Environment(ModuleRegistry.self) private var modules: ModuleRegistry?

    init(archive: ArchiveDataService = .shared) {
        _model = StateObject(wrappedValue: ArchiveListViewModel(archive: archive, pageSize: 100, maxRetained: 500))
        _detail = StateObject(wrappedValue: ArchiveDetailViewModel(archive: archive))
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                if let spec, !spec.isEmpty {
                    ActiveFiltersBar(spec: spec, scopeDescription: scopeDescription, unresolved: unresolved,
                                     onChange: { newSpec in self.spec = newSpec; scheduleQuery(immediately: true) },
                                     onEdit: { showAdvancedSearch = true })
                    Divider()
                }
                ArchiveListPane(model: model,
                                detail: detail,
                                selectedID: $selectedID,
                                matchTerms: SearchMatchTerms(searchText: searchText),
                                evidenceProvider: evidenceProvider,
                                isSearching: !searchText.trimmingCharacters(in: .whitespaces).isEmpty || !(spec?.isEmpty ?? true))
            }
                .navigationTitle("Archive")
                .searchable(text: $searchText, prompt: "Search subject, sender, body…")
                // WORD-01: Edit ▸ Advanced Search… (⌥⇧⌘F) and ⌘K.
                .onChange(of: appState?.triggerAdvancedSearch ?? false, initial: true) { _, requested in
                    guard requested, modules?.isOn(.searchQueryModel) ?? true else { return }
                    appState?.triggerAdvancedSearch = false
                    showAdvancedSearch = true
                }
                .sheet(isPresented: $showAdvancedSearch) {
                    AdvancedSearchView(applied: spec, scopeDescription: scopeDescription,
                                       onApply: { newSpec in spec = newSpec; showAdvancedSearch = false; scheduleQuery(immediately: true) },
                                       onCancel: { showAdvancedSearch = false })
                }
                .toolbar {
                    if modules?.isOn(.searchQueryModel) ?? true {
                        ToolbarItem {
                            Button { showAdvancedSearch = true } label: {
                                Label("Advanced Search", systemImage: "line.3.horizontal.decrease.circle")
                            }
                            .help("Build a search from conditions: all / any / exclude, dates, attachments")
                            .accessibilityIdentifier("archive.list.advancedSearch")
                        }
                    }
                    if modules?.isOn(.searchQueryModel) ?? true {
                        ToolbarItem {
                            Toggle(isOn: $wholeWords) { Text("Whole words") }
                                .toggleStyle(.button)
                                .help("Match whole words only: “merger” does not find “mergers”. Off: the last word also matches longer words that start with it.")
                                .accessibilityIdentifier("archive.list.wholeWords")
                                .onChange(of: wholeWords) { _, _ in scheduleQuery(immediately: true) }
                        }
                    }
                    ToolbarItem {
                        Menu {
                            Picker("Date", selection: $scope) {
                                ForEach(ArchiveDateScope.allCases) { Text($0.rawValue).tag($0) }
                            }
                        } label: {
                            Label(scope.rawValue, systemImage: "calendar")
                        }
                        .accessibilityIdentifier("archive.list.dateScope")
                    }
                }
        } detail: {
            ArchiveDetailHost(
                detail: detail,
                orderedIDs: model.visibleOrderedIDs,
                onNavigate: { id in selectedID = id },
                pager: model
            )
        }
        .task {
            // The plan's data scope (Free: the newest N) is the data service's;
            // the list states it ("X of Y in the Free plan") from the same number.
            model.accessLimit = model.archive.accessLimit
            if model.summaries.isEmpty && model.error == nil { await model.loadInitial() }
        }
        .onChange(of: selectedID) { _, id in
            Task { await detail.select(id) }
        }
        .onChange(of: searchText) { _, _ in scheduleQuery() }
        .onChange(of: scope) { _, _ in scheduleQuery() }
    }

    /// FIND-05: evidence from the index per row while the model answers the search.
    private var evidenceProvider: ((EmailID) async -> [MatchEvidence])? {
        guard let spec = model.query.spec, !spec.isEmpty else { return nil }
        let archive = model.archive
        return { id in (try? await archive.matchEvidence(emailID: id, spec: spec, freeText: nil)) ?? [] }
    }

    /// Debounced query update. The model's queryRevision guard makes this safe
    /// even under rapid typing — debounce just avoids redundant fetches.
    private func scheduleQuery(immediately: Bool = false) {
        searchTask?.cancel()
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let after = scope.after
        let applied = spec
        searchTask = Task {
            if !immediately { try? await Task.sleep(nanoseconds: 250_000_000) }
            if Task.isCancelled { return }
            // v2.1 backlog #6: the same compile step as the full list, so
            // `from:alice` or `filename:pdf` means the same thing here.
            // IPAD-03 / CAP-01: on the search model when it is on (the policy is
            // the `searchQueryModel` switch), as the three-pane shell and the full list.
            let query = ArchiveBrowseState(searchText: text, afterDate: after, spec: applied, wholeWords: wholeWords).query(plainTextOnModel: true)
            await model.setQuery(query)
            if let s = query.spec, !s.isEmpty {
                unresolved = (try? await model.archive.unresolvedCount(query: query)) ?? 0
            } else {
                unresolved = 0
            }
        }
    }

    /// SEARCH-03: what the list searches, in words (date range, Free window).
    private var scopeDescription: String {
        ArchiveThreePaneView.describeScope(title: String(localized: "All Mail"), dateScope: scope, accessLimit: model.accessLimit)
    }
}

// MARK: - List pane (shared by the two- and three-pane shells)

struct ArchiveListPane: View {
    @ObservedObject var model: ArchiveListViewModel
    @ObservedObject var detail: ArchiveDetailViewModel
    @Binding var selectedID: EmailID?
    /// A7: built once per search string and shared by every row, so the
    /// matched-field strip never re-tokenizes the query per row.
    var matchTerms: SearchMatchTerms? = nil
    /// FIND-05: evidence from the index per row (the search model on); nil = heuristic chips.
    var evidenceProvider: ((EmailID) async -> [MatchEvidence])? = nil
    /// FIND-05 / §13.3 (9): a chip naming an attachment opens it (email id, attachment ordinal, file inside it).
    var onOpenAttachment: ((EmailID, Int, String?) -> Void)? = nil
    /// True while a search string is active — decides which empty state shows.
    var isSearching: Bool = false

    @StateObject private var coverage = SearchCoverageModel()

    var body: some View {
        Group {
            if model.isLoading && model.summaries.isEmpty {
                ProgressView("Loading archive…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("archive.list.initialLoading")
            } else if let error = model.error, model.summaries.isEmpty {
                ArchiveLoadFailureView(message: error.localizedDescription) {
                    Task { await model.reload() }
                }
            } else if model.summaries.isEmpty {
                if isSearching || !model.query.isEmpty {
                    // A6: a search with no hits never reads as a bare zero — it
                    // says what the index covered when it answered.
                    ArchiveNoResultsState(coverage: coverage.snapshot, onRetry: { Task { await coverage.refresh(scope: model.query) } },
                                          scopeNote: ArchiveNoResultsState.scopeNote(accessLimit: model.accessLimit,
                                                                                     totalCount: model.totalCount,
                                                                                     accessibleCount: model.accessibleCount))
                        .task { await coverage.refresh(scope: model.query) }
                } else {
                    ArchiveEmptyState()
                }
            } else {
                list
            }
        }
    }

    private var list: some View {
        List(selection: $selectedID) {
            if isSearching, let snapshot = coverage.snapshot, snapshot.needsNotice {
                SearchCoverageLine(coverage: snapshot, onRetry: { Task { await coverage.refresh(scope: model.query) } })
                    .listRowSeparator(.hidden)
            }
            if model.hasPrevious {
                Button {
                    Task { await model.loadPreviousPage() }
                } label: {
                    Label("Load earlier", systemImage: "chevron.up")
                }
                .accessibilityIdentifier("archive.list.loadPrevious")
            }

            ForEach(model.summaries) { summary in
                ArchiveSummaryRow(summary: summary, matchTerms: matchTerms, evidenceProvider: evidenceProvider,
                                  onOpenAttachment: onOpenAttachment)
                    .tag(summary.id)
                    .onAppear {
                        if summary.id == model.summaries.last?.id && model.hasMore {
                            Task { await model.loadNextPage() }
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            Task { await model.delete([summary.id]); detail.invalidate(summary.id) }
                        } label: { Label("Move to Trash", systemImage: "trash") }

                        // Offered only on a trash-inclusive query (`in:trash`
                        // or the Trash mailbox), because that is the only way
                        // a trashed row reaches this list — elsewhere nothing
                        // here is restorable, and an always-present Restore
                        // would be a no-op that looked like an action.
                        if model.query.includeTrashed || model.query.trashedOnly {
                            Button {
                                Task { await model.restore([summary.id]); detail.invalidate(summary.id) }
                            } label: { Label("Restore from Trash", systemImage: "arrow.uturn.backward") }
                        }
                    }
                    #if os(iOS)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await model.delete([summary.id]); detail.invalidate(summary.id) }
                        } label: { Label("Move to Trash", systemImage: "trash") }
                    }
                    #endif
            }

            if model.hasMore {
                ArchiveListLoadingFooter()
            }
        }
        .accessibilityIdentifier("archive.list")
        // Keyboard-first browsing (v2.1 backlog #15), same keys as the
        // full list: J/K step the selection, Return opens the selected
        // message in its own window.
        .onKeyPress(.init("j")) { moveSelection(by: 1); return .handled }
        .onKeyPress(.init("k")) { moveSelection(by: -1); return .handled }
        .onKeyPress(.return) { openSelectionInWindow(); return .handled }
        .overlay(alignment: .bottom) {
            // Accessible and total counts are shown apart when the tier limits
            // depth, with the upgrade action right there. Nothing is deleted:
            // the rows past the limit stay in the archive, unlocked by purchase.
            if model.isAccessLimited {
                Button {
                    StoreManager.live?.requestPurchase(
                        .personal,
                        feature: String(localized: "Full Archive"),
                        reason: "The Free plan works with the newest \(StoreManager.freeEmailLimit) emails of your archive: \(model.accessibleCount) of these \(model.totalCount) emails are among them. Personal and Professional include all of them.",
                        target: .main)
                } label: {
                    Label("\(model.accessibleCount) of \(model.totalCount) emails in the Free plan · Unlock Full Archive",
                          systemImage: "lock.fill")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(6)
                .help("The Free plan works with the newest \(StoreManager.freeEmailLimit) emails of your archive. Personal and Professional include the whole archive.")
                .accessibilityIdentifier("archive.list.count")
            } else {
                Text("\(model.totalCount) emails")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .accessibilityIdentifier("archive.list.count")
            }
        }
        .task(id: isSearching) {
            if isSearching { await coverage.refresh(scope: model.query) }
        }
    }

    private func moveSelection(by delta: Int) {
        let ids = model.visibleOrderedIDs
        guard !ids.isEmpty else { return }
        let next: Int
        if let selectedID, let current = ids.firstIndex(of: selectedID) {
            next = min(max(current + delta, 0), ids.count - 1)
        } else {
            next = delta > 0 ? 0 : ids.count - 1
        }
        selectedID = ids[next]
        if next >= ids.count - 5, model.hasMore { Task { await model.loadNextPage() } }
        // LIST-02: the up arrow carries on into the page before the window.
        if next <= 4, delta < 0, model.hasPrevious { Task { await model.loadPreviousPage() } }
    }

    private func openSelectionInWindow() {
        #if os(macOS)
        guard let selectedID else { return }
        Task { @MainActor in
            guard let email = try? await ArchiveDataService.shared.fullEmails(ids: [selectedID]).first else { return }
            let title = (email.headers["Subject"]?.isEmpty == false ? email.headers["Subject"]! : "(No Subject)")
            ToolWindowPresenter.shared.open(title: title, size: CGSize(width: 900, height: 720)) {
                AnyView(EmailDetailView(email: email).toolWindowFrame())
            }
        }
        #endif
    }
}

// MARK: - Row

struct ArchiveSummaryRow: View {
    let summary: EmailSummary
    /// The active search, read through the one compiler; nil or empty shows
    /// no matched-field strip.
    var matchTerms: SearchMatchTerms? = nil
    /// FIND-05: when set, the strip shows evidence the index returned for
    /// this row instead of the heuristic attribution.
    var evidenceProvider: ((EmailID) async -> [MatchEvidence])? = nil
    /// FIND-05: opens the attachment (or the file inside it) a chip names.
    var onOpenAttachment: ((EmailID, Int, String?) -> Void)? = nil
    @State private var evidence: [MatchEvidence] = []

    private var matchedFields: [SearchMatchField] {
        matchTerms?.matchedFields(in: summary) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(summary.from.isEmpty ? "(unknown sender)" : summary.from)
                    .font(.subheadline).fontWeight(.semibold)
                    .lineLimit(1)
                Spacer()
                if summary.hasAttachments {
                    Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                }
                Text(summary.date, format: .dateTime.year().month().day())
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(summary.subject.isEmpty ? "(No Subject)" : summary.subject)
                .font(.subheadline).lineLimit(1)
            if evidenceProvider != nil {
                MatchEvidenceChips(evidence: evidence, emailID: summary.id,
                                   onOpenAttachment: onOpenAttachment.map { open in { ordinal, childPath in open(summary.id, ordinal, childPath) } })
            } else {
                SearchMatchFieldChips(fields: matchedFields)
            }
            if !summary.bodyPreview.isEmpty, evidence.compactMap(\.excerpt).isEmpty {
                Text(summary.bodyPreview)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("archive.row.\(summary.id.uuidString)")
        .task(id: summary.id) {
            guard let evidenceProvider else { return }
            evidence = await evidenceProvider(summary.id)
        }
    }
}

// MARK: - Detail host

struct ArchiveDetailHost: View {
    @ObservedObject var detail: ArchiveDetailViewModel
    /// Loaded page-window order for prev/next navigation (Part R: sourced
    /// from ArchiveListViewModel's page state, never a corpus array).
    var orderedIDs: [EmailID] = []
    var onNavigate: ((EmailID) -> Void)? = nil
    /// LIST-02: the list's pager, so the detail shows "N of total" and next /
    /// previous carry on past the loaded window (as in the Advanced list).
    var pager: ArchiveListViewModel? = nil

    var body: some View {
        switch detail.state {
        case .idle:
            ContentUnavailableView("No email selected", systemImage: "envelope")
                .accessibilityIdentifier("archive.detail.idle")
        case .loading:
            ProgressView("Loading email…")
                .accessibilityIdentifier("archive.detail.loading")
        case .loaded(let email):
            EmailDetailView(email: email, orderedIDs: orderedIDs, onNavigate: onNavigate,
                            positionOffset: pager?.windowOffset ?? 0,
                            listTotal: pager?.totalCount,
                            canPageForward: pager?.hasMore ?? false,
                            canPageBackward: pager?.hasPrevious ?? false,
                            loadAdjacentPage: pager.map { list in
                                { @MainActor forward in
                                    if forward { await list.loadNextPage() } else { await list.loadPreviousPage() }
                                    return list.visibleOrderedIDs
                                }
                            })
                .accessibilityIdentifier("archive.detail.loaded")
        case .failed(_, let message):
            ArchiveLoadFailureView(message: message, retry: nil)
                .accessibilityIdentifier("archive.detail.failed")
        }
    }
}

// MARK: - States

struct ArchiveEmptyState: View {
    var body: some View {
        ContentUnavailableView(
            "No emails yet",
            systemImage: "tray",
            description: Text("Import an archive to get started.")
        )
        .accessibilityIdentifier("archive.list.empty")
    }
}

/// A6: the no-results state for an active query. Never a bare "0": it says
/// how much of the archive the index covered when it answered.
struct ArchiveNoResultsState: View {
    var coverage: SearchCoverageSnapshot?
    var onRetry: (() -> Void)? = nil
    /// SEARCH-03: what the plan's data scope left out (Free: the newest N), nil = whole archive.
    var scopeNote: String? = nil

    /// SEARCH-03: a Free search says it searched the newest N emails, and how
    /// many matches lie outside them — "no matching emails" would be false
    /// when the archive holds matches the plan does not reach.
    static func scopeNote(accessLimit: Int?, totalCount: Int, accessibleCount: Int) -> String? {
        guard let accessLimit else { return nil }
        let outside = max(0, totalCount - accessibleCount)
        if outside > 0 {
            return String(localized: "\(outside) matching emails are outside the newest \(accessLimit) emails the Free plan works with.")
        }
        return String(localized: "Searched the newest \(accessLimit) emails of your archive (Free plan).")
    }

    private var symbol: String {
        switch ModelSearchNotice.noMatchCase(coverage) {
        case .unknown: return "exclamationmark.triangle"
        case .indexing, .textPending: return "hourglass"
        case .unreadableFiles: return "lock.doc"
        case .complete: return "magnifyingglass"
        }
    }

    var body: some View {
        ContentUnavailableView {
            // FIND-03 / SEARCH-03: five different empty states, never one bare
            // zero — the same words as the full list's notice.
            Label(ModelSearchNotice.headline(coverage), systemImage: symbol)
        } description: {
            VStack(spacing: 6) {
                Text(ModelSearchNotice.detail(coverage))
                if let scopeNote {
                    Text(scopeNote)
                        .accessibilityIdentifier("archive.list.noResults.scope")
                }
            }
        } actions: {
            if let coverage, coverage.isUnavailable, let onRetry {
                Button(String(localized: "Retry"), action: onRetry)
                    .accessibilityIdentifier("archive.list.noResults.retry")
            }
        }
        .accessibilityIdentifier("archive.list.noResults")
    }
}

struct ArchiveLoadFailureView: View {
    let message: String
    let retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.readableOrange)
            Text("Couldn't load").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let retry {
                Button("Try Again", action: retry).buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("archive.list.failure")
    }
}

struct ArchiveListLoadingFooter: View {
    var body: some View {
        HStack {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        }
        .accessibilityIdentifier("archive.list.pageLoading")
    }
}
