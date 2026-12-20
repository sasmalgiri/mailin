@testable import ArchiveCore
import Foundation
import SwiftUI
// Combine stays ONLY for the ObservableObject objectWillChange forwarder in
// init — removable when the VM stack migrates to @Observable (v2.1 backlog).
import Combine

// Part S (v2-core-cutover): the "Advanced" list mode's view model, rebuilt on
// the SAME bounded architecture as the Simple list. It owns an
// `ArchiveListViewModel` pager (keyset/ranked pages over the SQLite archive via
// `ArchiveDataService`) and hydrates only the resident page WINDOW into full
// emails for the feature-rich UI (smart tags, evidence tags, sort, threading).
// There is NO whole-corpus array anywhere: `residentEmails` is the bounded
// hydrated window (≤ pager.maxRetained), `visibleEmails` is that window after
// the in-window refinements. Free text / Boolean queries page the whole
// archive through the repository's ranked search; every match is reachable by
// scrolling — nothing is preview-truncated.
@MainActor
class ParsedEmailListViewModel: ObservableObject {
    // MARK: - Root ViewModel
    var viewModel: ContentViewModel

    private var isResettingFilters = false

    // FTS5-backed match cache for the resident window. `ftsMatchKey` is the
    // query string the cached IDs correspond to. Free-text / boolean searches
    // are resolved by the SQLite FTS5 engine (FTSSearchIndex, async) against
    // the WINDOW's ids (`matchingSubset`) — never an archive-wide id list.
    private var ftsMatchIDs: Set<UUID>? = nil
    private var ftsMatchKey: String? = nil
    /// Bumped on any content mutation (delete / redact / reindex) so the search
    /// cache key tracks mutations, not just cardinality — a redaction changes
    /// content without changing count and must invalidate cached hits.
    private var corpusVersion = 0

    // Part P3: bounded regex result cache (async, like the FTS cache) — the
    // matched ids come from BoundedRegexSearch (literal-derived FTS candidates
    // + exact verify, or a capped scope scan), never an unbounded corpus walk.
    private var regexMatchIDs: Set<UUID>? = nil
    private var regexMatchKey: String? = nil

    /// User-visible search caveat (Part P): regex cap truncation, the
    /// attachment filename-only limitation, or proximity's loaded-pages scope.
    /// Silent truncation is not allowed — the list surfaces this under the
    /// search field.
    @Published var searchNotice: String? = nil

    /// Invalidate the FTS result cache. Call after delete/redact/reindex so a
    /// stale hit isn't served for content that changed in place.
    func invalidateSearchCache() {
        corpusVersion &+= 1
        ftsMatchKey = nil
        ftsMatchIDs = nil
        regexMatchKey = nil
        regexMatchIDs = nil
    }

    /// Test-only: retains the most recent FTS search Task so a wiring test can
    /// await it deterministically (`await lastFTSSearchTask?.value`) instead of
    /// polling a timeout.
    var lastFTSSearchTask: Task<Void, Never>?

    /// Test-only window seed: V2VerificationTests injects fixtures and drives
    /// `applyFilters()` directly to observe the FTS dispatch. This seeds the
    /// bounded resident window — it is NOT a corpus property.
    var allEmails: [MBOXParser.RawEmail] {
        get { residentEmails }
        set {
            residentEmails = newValue
            emailCount = newValue.count
        }
    }

    // MARK: - UI State
    @Published var isParsed = false
    @Published var isParsing = false
    @Published var parseProgress: Double = 0.0
    @Published var emailCount = 0
    @Published var showParsedList: Bool = false

    // MARK: - Filter State
    @Published var startDate: Date = .distantPast
    @Published var endDate: Date = .distantFuture

    /// DATE-02 (deep dive 2026-11-20): the end date names a DAY and that day is
    /// included — the query's exclusive bound is the start of the next day in
    /// the Mac's calendar. Before, picking "10 Mar" hid all of 10 March, and
    /// the suggested end (the newest email's own time) hid that newest email.
    var effectiveEndBound: Date? {
        guard endDate < .distantFuture else { return nil }
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: endDate)
        return calendar.date(byAdding: .day, value: 1, to: day) ?? endDate
    }
    @Published var selectedDomains: [String] = []
    @Published var selectedSubjects: [String] = []
    @Published var selectedFromEmails: [String] = []
    @Published var selectedToEmails: [String] = []
    @Published var selectedTags: [String] = []
    @Published var sortBy: SortOption = .dateDesc { didSet { rememberFilters() } }
    @Published var searchText: String = ""
    /// WORD-01 (owner 2026-11-21): the typed words match whole words only
    /// ("merger" not "mergers"). Off by default; remembered.
    @Published var wholeWordSearch: Bool = UserDefaults.standard.bool(forKey: ParsedEmailListViewModel.wholeWordsKey) {
        didSet {
            UserDefaults.standard.set(wholeWordSearch, forKey: Self.wholeWordsKey)
            if !isResettingFilters, oldValue != wholeWordSearch { applyFilters() }
        }
    }
    nonisolated static let wholeWordsKey = "search.wholeWords"
    /// WORD-01: Advanced Search on this list (it had none) — the same builder
    /// and model as the three-pane shell, applied on top of the sidebar's filters.
    @Published var showAdvancedSearch = false
    @Published var advancedSpec: SearchSpec? = nil {
        didSet { if !isResettingFilters, oldValue != advancedSpec { applyFilters() } }
    }
    @Published var isSearchFocused: Bool = false
    @Published var selectedEvidenceTag: ForensicManager.EvidenceTag? = nil
    @Published var groupByThread: Bool = false {
        didSet { if !isResettingFilters { applyFilters() } }
    }

    // Reply count filter
    @Published var minReplyCount: Int = 0 {
        didSet { if !isResettingFilters { applyFilters() } }
    }

    // Natural language search mode. The interpreted intent (on-device
    // foundation model on macOS 26/iOS 26, heuristic parser otherwise)
    // compiles into currentArchiveQuery — SQL, archive-wide.
    @Published var isNaturalLanguageMode: Bool = false {
        didSet {
            guard !isResettingFilters, oldValue != isNaturalLanguageMode else { return }
            nlIntent = nil
            nlInterpretTask?.cancel()
            if isNaturalLanguageMode {
                applyNaturalLanguageFilter(searchText)
            } else {
                reloadPagesForQueryChange()
            }
        }
    }
    @Published var nlIntent: NLSearchIntent? = nil
    @Published var isInterpretingNL: Bool = false
    private var nlInterpretTask: Task<Void, Never>? = nil
    @Published var hasAttachmentFilter: Bool = false { didSet { rememberFilters() } }

    // Topic cluster filter
    @Published var clusterFilterIDs: Set<UUID>? {
        didSet { if !isResettingFilters { applyFilters() } }
    }

    // Smart tag filter
    @Published var selectedSmartTags: Set<SmartTag> = [] {
        didSet { if !isResettingFilters { applyFilters() } }
    }

    enum SmartTag: String, CaseIterable, Hashable {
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
        case highPriority = "High Priority"
        case mediumPriority = "Medium Priority"
        case hasAttachment = "Has Attachment"
        case phishing = "Phishing"

        var icon: String {
            switch self {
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
            case .highPriority: return "exclamationmark.triangle.fill"
            case .mediumPriority: return "exclamationmark.circle"
            case .hasAttachment: return "paperclip"
            case .phishing: return "shield.slash"
            }
        }

        var color: Color {
            switch self {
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
            case .highPriority: return .red
            case .mediumPriority: return .orange
            case .hasAttachment: return .brown
            case .phishing: return .red
            }
        }
    }

    func resolveSmartTag(for email: MBOXParser.RawEmail) -> SmartTag? {
        let forensicTag = ForensicManager.shared.tagForEmail(email.id)
        if forensicTag != .none {
            switch forensicTag {
            case .relevant: return .relevant
            case .privileged: return .privileged
            case .irrelevant: return .irrelevant
            case .flagged: return .flagged
            case .suspicious: return .suspicious
            case .none: break
            }
        }

        let priority = priorityLevel(for: email.id)
        if priority == .high { return .highPriority }
        if priority == .medium { return .mediumPriority }

        if phishingEmailIDs.contains(email.id) { return .phishing }

        if let score = sentimentScores[email.id] {
            if score > 0.4 { return .positive }
            if score < -0.4 { return .negative }
        }

        if let category = emailClassifications[email.id] {
            switch category {
            case .personal: return .personal
            case .transactional: return .transactional
            case .newsletter: return .newsletter
            case .promotional: return .promotional
            case .automated: return .automated
            case .unknown: break
            }
        }

        if email.messageType == "sent" { return .sent }
        if email.messageType == "received" { return .received }

        if !email.attachments.isEmpty { return .hasAttachment }

        return nil
    }

    @Published var smartTagCounts: [(tag: SmartTag, count: Int)] = []

    func recomputeSmartTagCounts() {
        var counts: [SmartTag: Int] = [:]
        for email in residentEmails {
            if let tag = resolveSmartTag(for: email) {
                counts[tag, default: 0] += 1
            }
        }
        smartTagCounts = SmartTag.allCases.compactMap { tag in
            guard let count = counts[tag], count > 0 else { return nil }
            return (tag: tag, count: count)
        }
    }

    // MARK: - Saved Searches
    @Published var savedSearches: [SavedSearch] = [] {
        didSet { persistSavedSearches() }
    }

    struct SavedSearch: Codable, Identifiable {
        let id: UUID
        let name: String
        let query: String
        /// SEARCH-02: the Advanced Search saved with it in the archive shell
        /// (same defaults key). Kept so re-saving from this list never strips it.
        var spec: SearchSpec? = nil
    }

    func saveCurrentSearch(name: String) {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let search = SavedSearch(id: UUID(), name: name, query: searchText)
        savedSearches.append(search)
    }

    func deleteSavedSearch(_ search: SavedSearch) {
        savedSearches.removeAll { $0.id == search.id }
    }

    private func persistSavedSearches() {
        if let data = try? JSONEncoder().encode(savedSearches) {
            UserDefaults.standard.set(data, forKey: "mailin_savedSearches")
        }
    }

    private func loadSavedSearches() {
        if let data = UserDefaults.standard.data(forKey: "mailin_savedSearches"),
           let searches = try? JSONDecoder().decode([SavedSearch].self, from: data) {
            savedSearches = searches
        }
    }

    // MARK: - Premium
    var isPremiumUser: Bool = false

    // MARK: - Data (bounded page window — Part S)

    /// The internal pager: bounded keyset/ranked pages over the archive. Owns
    /// the query cursor bookkeeping; this model hydrates its summary window.
    private let pager: ArchiveListViewModel
    private let archive: ArchiveDataService

    /// Shared-singleton side effects (derived-state publication, sender
    /// aggregates, thread-key backfill) run only against the production
    /// archive — isolated test/harness archives must not touch the shared
    /// derived stores.
    private var isProductionArchive: Bool { archive === ArchiveDataService.shared }

    /// The hydrated resident page window, in archive/rank order. Bounded by
    /// `pager.maxRetained` (a few hundred), never the corpus.
    @Published private(set) var residentEmails: [MBOXParser.RawEmail] = []

    // MARK: Window memory budget
    //
    // The window holds up to 500 full emails. Their raw sources include every
    // attachment, so a window of large messages could reach gigabytes (fatal
    // on iPhone). Raw sources are kept up to a byte budget; past it — and for
    // any message over the blob-tier threshold — the raw source is dropped
    // from memory and read from the archive when the email is opened
    // (EmailDetailView) or its source is shown. Bodies and headers stay.

    #if os(iOS)
    nonisolated static let windowRawBudgetBytes = 96 * 1_048_576
    #else
    nonisolated static let windowRawBudgetBytes = 512 * 1_048_576
    #endif
    nonisolated static let largeRawBytes = 8 * 1_048_576

    /// True byte counts of window emails whose raw source is not in memory.
    private(set) var deferredRawBytes: [UUID: Int] = [:]

    /// The email's raw size, whether or not its raw source is in memory.
    func rawByteCount(_ email: MBOXParser.RawEmail) -> Int {
        deferredRawBytes[email.id] ?? email.rawSource.utf8.count
    }

    nonisolated static func applyMemoryBudget(_ emails: [MBOXParser.RawEmail],
                                              budget: Int = windowRawBudgetBytes,
                                              large: Int = largeRawBytes) -> (emails: [MBOXParser.RawEmail], deferred: [UUID: Int]) {
        var used = 0
        var deferred: [UUID: Int] = [:]
        let kept = emails.map { email -> MBOXParser.RawEmail in
            let size = email.rawSource.utf8.count
            if size <= large && used + size <= budget {
                used += size
                return email
            }
            var light = email
            light.rawSource = ""
            light.mimeRoot = nil
            deferred[email.id] = size
            return light
        }
        return (kept, deferred)
    }

    /// The resident window after in-window refinements (review state, smart
    /// tags, operators, quick pickers) and sorting. What the list renders.
    @Published private(set) var visibleEmails: [MBOXParser.RawEmail] = []
    /// The search the listed emails were paged for. `searchText` changes on
    /// the keystroke while the old page is still listed; rows mark their
    /// matched fields from this instead, so the old list never shows the new
    /// search's chips (2026-10-22: every row read "Body" for a second).
    @Published private(set) var windowSearchText: String = ""
    private var pagedSearchText: String = ""

    /// Ordered ids of the visible window — detail-view navigation order.
    var visibleOrderedIDs: [UUID] { visibleEmails.map(\.id) }

    // MARK: LIST-02 (owner report 2026-11-20: the detail said "1/100" over 56,696 emails)

    /// True when the visible rows are the paged list itself (no in-window
    /// refinement), so positions map onto the whole list.
    private var visibleIsWholeWindow: Bool { visibleEmails.count == residentEmails.count }
    /// Rows of the whole list before the first visible row.
    var listPositionOffset: Int { visibleIsWholeWindow ? pager.windowOffset : 0 }
    /// Whether the detail's next / previous can go past the loaded window.
    var canPageAfterWindow: Bool { visibleIsWholeWindow && hasMorePages }
    var canPageBeforeWindow: Bool { visibleIsWholeWindow && hasEarlierPages }
    /// WIN-02: the emails for a selection, in list order where loaded; selected
    /// rows that scrolled out of the window are read back from the archive.
    func emails(for ids: Set<UUID>) async -> [MBOXParser.RawEmail] {
        let loaded = visibleEmails.filter { ids.contains($0.id) }
        let missing = ids.subtracting(loaded.map(\.id))
        guard !missing.isEmpty else { return loaded }
        let fetched = (try? await archive.fullEmails(ids: Array(missing))) ?? []
        return loaded + fetched
    }

    /// Loads the page after (or before) the window and returns the new order.
    func loadAdjacentPage(forward: Bool) async -> [UUID] {
        if forward { await loadNextPageNow() } else { await loadEarlierPageNow() }
        return visibleOrderedIDs
    }

    @Published private(set) var isLoadingPage = false

    /// Store-truth count for the CURRENT query (pager total).
    @Published private(set) var queryTotalCount = 0

    /// Guards concurrent reload/hydrate cycles (a superseded reload must not
    /// overwrite a newer window).
    private var windowRevision: UInt64 = 0
    /// Forward pages fetched for the current query — free-tier paging gate.
    private var forwardPagesLoaded = 0

    // MARK: - Archive truth (Part G3)

    /// Store-backed archive total (query-independent). The resident window is
    /// bounded, so its count must never be presented as the archive total.
    @Published private(set) var archiveTotalCount = 0

    /// Refresh the store-backed archive total (fire-and-forget, bounded O(1)).
    func refreshArchiveTotalCount() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.archiveTotalCount = (try? await self.archive.count()) ?? self.archiveTotalCount
        }
    }

    /// The count shown in list headers/titles. When nothing is refined out of
    /// the window the query total (store COUNT / ranked total) is the truth;
    /// when an in-window refinement narrows the list, the visible count is
    /// exactly what the user sees.
    var displayedEmailCount: Int {
        visibleEmails.count == residentEmails.count
            ? max(pager.accessLimit == nil ? queryTotalCount : pager.accessibleCount, visibleEmails.count)
            : visibleEmails.count
    }

    /// Free plan: the archive's total for the current query when the plan reaches fewer
    /// ("500 of 526"); nil when everything is reachable.
    var accessLimitedTotal: Int? { pager.isAccessLimited ? pager.totalCount : nil }

    /// PERF-02: the first page is on screen while the exact total is still
    /// being counted (the header shows the rows so far and a spinner).
    var isCountingTotal: Bool { showParsedList && !pager.totalsKnown && !pager.totalsFailed }
    /// The count query failed; the header offers a retry.
    var totalCountFailed: Bool { showParsedList && pager.totalsFailed }

    /// Runs the count again after a failure and republishes what depends on it.
    func retryTotalCount() async {
        await pager.retryTotals()
        queryTotalCount = pager.totalCount
        await refreshModelSearchNotice()
        applyFilters()
    }

    /// §13.1: the current filter state compiled onto the full archive query —
    /// operator syntax (from:/to:/has:attachment/…) via ArchiveQueryCompiler
    /// plus the structured UI filter state. This is the same mapping the AI
    /// assistant scope uses (Part D precedent); feature views stream their own
    /// bounded working sets for this query instead of receiving email arrays.
    /// The browse state this list shares with the Simple list (v2.1 backlog
    /// #6): search text, date bounds, the attachment toggle and the sort.
    var browseState: ArchiveBrowseState {
        ArchiveBrowseState(
            searchText: searchText,
            afterDate: startDate > .distantPast ? startDate : nil,
            beforeDate: effectiveEndBound,
            hasAttachments: hasAttachmentFilter ? true : nil,
            includeTrashed: false,
            sort: {
                switch sortBy {
                case .dateDesc: return .dateDesc
                case .dateAsc: return .dateAsc
                case .subjectAsc: return .subjectAZ
                case .sizeDesc: return .sizeDesc
                case .priorityDesc: return .priorityDesc
                }
            }(),
            spec: advancedSpec,
            wholeWords: wholeWordSearch)
    }

    /// This list's OWN predicates — sidebar selections, quick chips, review
    /// flags — which the shared state is layered on top of.
    private var surfaceBaseQuery: EmailQuery {
        var base = EmailQuery.all
        // v1 parity: EVERY sidebar checkbox selection compiles to SQL, so the
        // filters apply to the whole archive — not just the resident window.
        base.senders = selectedFromEmails
        base.recipients = selectedToEmails.map { $0.lowercased() }
        base.domains = selectedDomains.map { $0.lowercased() }
        base.subjects = selectedSubjects
        base.tags = selectedTags
        if let evidence = selectedEvidenceTag, evidence != .none { base.evidenceTag = evidence.rawValue }
        if let quickType = quickTypeFilter { base.messageType = quickType }
        if minReplyCount > 0 { base.minSenderMessages = minReplyCount }
        if let minPriority = quickMinPriority { base.minPriority = minPriority }
        if quickPhishingOnly { base.phishingOnly = true }
        if quickNegativeOnly { base.sentimentBelow = -0.4 }
        if quickNewsletterOnly { base.classifications = ["newsletter", "promotional"] }
        if showPinnedOnly { base.pinnedOnly = true }
        // IPAD-02: a source folder chosen in the folder list — the same
        // `folderID` the Mac sidebar's folder row compiles to.
        if let folder = selectedSourceFolder { base.folderID = folder.id }
        // IPAD-05: the Trash view pages trashed rows from the store. The
        // in-window filter alone could only re-show rows that were already
        // resident, so after any reload (a duplicate removal, a relaunch)
        // the Trash looked empty while it held mail.
        if reviewStateFilter == .trashed {
            base.includeTrashed = true
            base.trashedOnly = true
        }
        return base
    }

    /// IPAD-02: one folder of one source (FOLD-02), chosen in the folder list.
    struct SourceFolderSelection: Equatable {
        let id: Int64
        let name: String
    }

    @Published var selectedSourceFolder: SourceFolderSelection? = nil {
        didSet { if !isResettingFilters, oldValue != selectedSourceFolder { applyFilters() } }
    }

    /// IPAD-05: restore from the Trash and wait until the store has it, then
    /// re-page and tell every count surface — the awaitable path the iPad's
    /// Restore uses, so the list and the counts agree when it returns.
    func restoreFromTrashNow(_ ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        review.restoreFromTrash(ids)
        await review.waitForWrites()
        NotificationCenter.default.post(name: .archiveTrashChanged, object: nil)
        await refreshFromStoreNow()
    }

    /// After a Move to Trash / Restore lands in the store, the sidebars and
    /// the list's total re-read their counts.
    private func announceTrashChange() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.review.waitForWrites()
            // Reply Frequency leaves the Trash out; the observer in init re-reads it.
            NotificationCenter.default.post(name: .archiveTrashChanged, object: nil)
        }
    }

    var currentArchiveQuery: EmailQuery {
        let state = browseState
        if isNaturalLanguageMode {
            // The raw sentence is NOT an FTS/operator query — the interpreted
            // intent is. While interpretation is in flight (or yielded
            // nothing) show the unnarrowed base rather than garbage matches.
            var base = ArchiveBrowseState(searchText: "", afterDate: state.afterDate, beforeDate: state.beforeDate,
                                          hasAttachments: state.hasAttachments, includeTrashed: state.includeTrashed,
                                          sort: state.sort).query(base: surfaceBaseQuery)
            base.text = nil
            return nlIntent?.apply(to: base) ?? base
        }
        // IPAD-03 / CAP-01: with the search model on, the typed words run on
        // the model (subject, body, names, attachment text and the files
        // inside attachments) — the same engine, coverage and evidence as the
        // three-pane shell and Advanced Search. Otherwise the previous path.
        return state.query(base: surfaceBaseQuery, plainTextOnModel: typedSearchRunsOnModel)
    }

    /// IPAD-03: true when the typed words are answered by the search model.
    /// Regex and proximity have no model form and keep the previous path; so
    /// does natural-language mode (its interpreted intent is the query).
    var typedSearchRunsOnModel: Bool {
        guard SearchChunkPolicy.isEnabled, !isNaturalLanguageMode else { return false }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let parsed = parseSearchQuery(trimmed)
        if parsed.isRegexQuery || parsed.isProximityQuery { return false }
        let onModel = browseState.query(plainTextOnModel: true)
        return onModel.text == nil && !(onModel.spec?.isEmpty ?? true)
    }

    /// FIND-05 on this list: with the search model answering, each row asks
    /// the index why it is listed (the chips name the attachment, or the file
    /// inside it); nil = the previous heuristic chips.
    var searchEvidenceProvider: ((EmailID) async -> [MatchEvidence])? {
        guard typedSearchRunsOnModel else { return nil }
        let spec = currentArchiveQuery.spec
        let archive = archive
        return { id in (try? await archive.matchEvidence(emailID: id, spec: spec, freeText: nil)) ?? [] }
    }

    /// FIND-05: a chip that names an attachment opens it (or the file inside it).
    @Published var evidenceOpenFailure: String?

    func openEvidenceAttachment(_ id: EmailID, _ ordinal: Int, _ childPath: String?) {
        let archive = archive
        Task { @MainActor [weak self] in
            self?.evidenceOpenFailure = await EvidenceAttachmentOpener.open(emailID: id, ordinal: ordinal, childPath: childPath,
                                                                           archive: archive)?.message
        }
    }

    /// IPAD-03: the no-match notice for a search the model answered with no
    /// rows (set by the reload, shown through `searchNotice`).
    private var modelSearchNotice: String?

    /// WORD-01: messages an applied Advanced Search may still match (their
    /// text is not indexed yet) — shown under the conditions, as in the shell.
    @Published var advancedUnresolved = 0

    private func refreshModelSearchNotice() async {
        if let spec = advancedSpec, !spec.isEmpty {
            advancedUnresolved = (try? await archive.unresolvedCount(query: currentArchiveQuery)) ?? 0
        } else {
            advancedUnresolved = 0
        }
        // PERF-02: a total of 0 means "no rows" only once the count is in.
        guard typedSearchRunsOnModel, pager.totalsKnown, pager.totalCount == 0 else { modelSearchNotice = nil; return }
        modelSearchNotice = ModelSearchNotice.noMatch(coverage: await ModelSearchNotice.snapshot(archive: archive, scope: currentArchiveQuery))
    }
    @Published var aiPinnedIDs: Set<UUID>? = nil
    @Published var emailThreads: [EmailThread] = []
    @Published var replyCountPerSender: [String: Int] = [:]

    // MARK: - Pin/Star & Custom Tags & Annotations (§19: SQLite-backed)
    //
    // Review state lives in indexed SQLite tables behind ReviewStateService.
    // The service caches ONLY the visible window; these wrappers keep the
    // long-standing VM API stable for every view that consumes it. The
    // service is @Published-observed so row state changes re-render.
    let review = ReviewStateService.shared

    @Published var showPinnedOnly = false { didSet { if !isResettingFilters { applyFilters() } } }

    /// Which review state the list is showing. Trash and Archive are both
    /// REVERSIBLE flags, and the UI says so in three places — "restorable from
    /// the Trash view", "Trash is always restorable", "find it again with the
    /// Archived filter". None of that was true: `applyFilters` hid both states
    /// unconditionally and no surface showed either, so both were one-way
    /// doors and `undeleteEmail`/`unarchiveEmail` had no caller. This is the
    /// Trash view and the Archived filter those strings promise.
    enum ReviewStateFilter: String, CaseIterable {
        /// Normal browsing: neither trashed nor archived rows.
        case active
        /// The Trash view — trashed rows only, whatever else is set on them.
        case trashed
        /// Archived rows only, excluding anything also trashed (trash wins,
        /// so a row can never be restorable from two places at once).
        case archived
    }

    @Published var reviewStateFilter: ReviewStateFilter = .active {
        didSet { if !isResettingFilters { applyFilters() } }
    }

    /// Gate 1 follow-up 2026-11-18 (iPad): All Emails, a folder bucket, a label
    /// and a source folder are places in the sidebar, as the Trash is.
    /// Choosing one of them leaves the Trash. Before this, after the last
    /// trashed email was restored, the list stayed on "No messages in Trash":
    /// tapping All Emails changed nothing, and Received or a source folder was
    /// applied underneath the Trash view. Only tapping Trash again got out.
    func leaveTrashForSidebarPlace() {
        if reviewStateFilter == .trashed { reviewStateFilter = .active }
    }

    /// Quick-chip type filter (Sent/Received) — compiles to SQL messageType
    /// so the chips filter the WHOLE archive, including header-recovered
    /// rows that have flags but no re-parsable metadata.
    @Published var quickTypeFilter: String? = nil { didSet { rememberFilters() } }
    /// AI-chip filters — compile to SQL over the persisted `derived` table
    /// (archive-wide). Unanalyzed rows don't match; the coverage notice says
    /// so honestly and the background analysis is kicked to close the gap.
    @Published var quickMinPriority: Int? = nil
    @Published var quickPhishingOnly = false
    @Published var quickNegativeOnly = false
    @Published var quickNewsletterOnly = false
    /// Cached derived-analysis coverage (refreshed on reload paths).
    private(set) var derivedCoverage: (analyzed: Int, total: Int) = (0, 0)

    func togglePin(_ emailID: UUID) { review.togglePin(emailID); applyFilters() }
    func isPinned(_ emailID: UUID) -> Bool { review.isPinned(emailID) }

    func markRead(_ emailID: UUID) { review.setFlag(.isRead, ids: [emailID], value: true) }
    func markUnread(_ emailID: UUID) { review.setFlag(.isRead, ids: [emailID], value: false) }
    func toggleRead(_ emailID: UUID) { review.toggleRead(emailID) }
    func isRead(_ emailID: UUID) -> Bool { review.isRead(emailID) }

    /// §19.1: "delete" is Move to Trash — a soft, restorable flag. Permanent
    /// destruction is a separate explicit operation on ReviewStateService.
    func deleteEmail(_ emailID: UUID) { review.moveToTrash([emailID]); applyFilters(); announceTrashChange() }
    func undeleteEmail(_ emailID: UUID) { review.restoreFromTrash([emailID]); applyFilters(); announceTrashChange() }
    func isDeleted(_ emailID: UUID) -> Bool { review.isTrashed(emailID) }

    /// Move to Trash that Edit ▸ Undo (⌘Z) puts back, and Redo trashes again —
    /// as in Mail. Each step registers its opposite on the window's undo manager.
    func deleteEmail(_ emailID: UUID, undoManager: UndoManager?) {
        deleteEmail(emailID)
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.undeleteEmail(emailID, undoManager: undoManager) }
        }
        undoManager?.setActionName(String(localized: "Move to Trash"))
    }

    func undeleteEmail(_ emailID: UUID, undoManager: UndoManager?) {
        undeleteEmail(emailID)
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.deleteEmail(emailID, undoManager: undoManager) }
        }
        undoManager?.setActionName(String(localized: "Move to Trash"))
    }

    func archiveEmail(_ emailID: UUID) { review.setFlag(.archived, ids: [emailID], value: true); applyFilters() }
    func unarchiveEmail(_ emailID: UUID) { review.setFlag(.archived, ids: [emailID], value: false); applyFilters() }
    func isArchived(_ emailID: UUID) -> Bool { review.isArchived(emailID) }

    func addUserTag(_ tag: String, to emailID: UUID) { review.addTag(tag, to: [emailID]) }
    func removeUserTag(_ tag: String, from emailID: UUID) { review.removeTag(tag, from: [emailID]) }
    func userTagsFor(_ emailID: UUID) -> Set<String> { review.tags(for: emailID) }
    var allUserTags: [String] { review.knownTags }

    func setAnnotation(_ text: String, for emailID: UUID) { review.setAnnotation(text, for: emailID) }
    func annotationFor(_ emailID: UUID) -> String { review.annotation(for: emailID) }

    private let isoFormatter = ISO8601DateFormatter()
    private var searchDebounceTask: Task<Void, Never>?

    // MARK: - Init
    init(viewModel: ContentViewModel, archive: ArchiveDataService = .shared,
         pageSize: Int = 100, maxRetained: Int = 500) {
        self.viewModel = viewModel
        self.archive = archive
        self.pager = ArchiveListViewModel(archive: archive, pageSize: pageSize, maxRetained: maxRetained)
        loadSavedSearches()
        // v2.1 backlog #15: the last filter set used under the current persona
        // comes back on launch, and switching persona swaps it.
        restoreFilters(for: PersonaManager.shared.selectedPersona.rawValue)
        personaObserver = NotificationCenter.default.publisher(for: .personaDidChange)
            .compactMap { $0.object as? String }
            .receive(on: RunLoop.main)
            .sink { [weak self] persona in self?.restoreFilters(for: persona) }
        // The plan's reach changed (purchase, expiry, restore — or settled at launch before any
        // view observed the plan): re-page, so the counts and the "first 500 of N" notice agree
        // with the rows the data layer returns.
        accessScopeObserver = NotificationCenter.default.publisher(for: .accessScopeChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isParsed else { return }
                self.refreshFromStore()
            }
        // Gate 1 third follow-up 2026-11-18: a move to or from the Trash, here
        // or anywhere else (the three-pane list, duplicates, recipes), re-reads
        // Reply Frequency and redraws From (Senders), like the other lists.
        trashChangeObserver = NotificationCenter.default.publisher(for: .archiveTrashChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isParsed else { return }
                self.objectWillChange.send()
                Task { @MainActor [weak self] in await self?.refreshSenderAggregates() }
            }
        // Views observe this VM — forward review-state changes (pin/read/tag
        // badges) so rows re-render without observing the service directly.
        reviewChangeForwarder = review.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // §20: one-time migration of the legacy review JSON into SQLite —
        // idempotent, verified, keeps the JSON as rollback evidence.
        Task { @MainActor [review] in await review.migrateLegacyJSONIfNeeded() }
        // New attachment text indexed → cached in:attachments results are stale.
        attachmentIndexObserver = NotificationCenter.default.addObserver(
            forName: .attachmentIndexUpdated, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.attachmentSearchCache.removeAll()
                self?.applyFilters()
            }
        }
    }

    private var reviewChangeForwarder: AnyCancellable?

    /// Attachment-content search: per-query id cache + indexing progress for
    /// the honest notice. Cache clears when the index job reports new data.
    private var attachmentSearchCache: [String: Set<UUID>] = [:]
    private var attachmentIndexProgress: (attempted: Int, pending: Int)?
    /// FIND-03: per-attachment coverage, so "no attachments matched" says what was not searchable.
    private var attachmentCoverage: AttachmentCoverageSummary?
    /// Test-visible: awaitable handle for the async attachment lookup.
    var lastAttachmentSearchTask: Task<Void, Never>?
    private var attachmentIndexObserver: NSObjectProtocol?

    // MARK: - Paging (Part S)

    /// The pager's query. §13: EVERY structured operator (tag:/source:/type:/
    /// from:/…) compiles into the repository query so matches page in from the
    /// WHOLE archive — a window-only refinement silently misses matches that
    /// live outside the resident pages (e.g. a 9-email label deep in history).
    /// Free text / Boolean route to the ranked FTS search. Regex and proximity
    /// have no repository text form, and in:attachments resolves to an id set —
    /// those page by their date/structured bounds and refine the window.
    private var pagerQuery: EmailQuery {
        // The FULL archive query — search operators AND every sidebar
        // selection AND the sort — so pages come back already filtered and
        // ordered archive-wide (v1 semantics at any scale).
        var query = currentArchiveQuery
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let parsed = parseSearchQuery(trimmed)
            if parsed.isRegexQuery || parsed.isProximityQuery || parsed.searchInAttachments {
                query.text = nil
            }
        }
        return query
    }

    /// Archive-wide AI chips are only as complete as the persisted analysis:
    /// while coverage is partial, say so and kick the background analysis so
    /// the gap closes (minimum-touch: using the chip starts the work).
    private var derivedChipActive: Bool {
        quickMinPriority != nil || quickPhishingOnly || quickNegativeOnly || quickNewsletterOnly
    }

    @MainActor
    func refreshDerivedCoverageNotice() async {
        guard derivedChipActive, isProductionArchive else { return }
        if let coverage = try? await SQLiteEmailStore.shared.derivedAnalysisCoverage() {
            derivedCoverage = coverage
            if coverage.analyzed < coverage.total {
                searchNotice = String(localized: "AI filters cover \(coverage.analyzed) of \(coverage.total) emails — analysis running for the rest.")
                await BackgroundAnalysisManager.shared.runAnalysis()
            }
        }
    }

    /// The query the pager last ran — applyFilters() re-pages when the
    /// compiled query ACTUALLY changed (sidebar selections, sort, operators)
    /// and only refines in-window otherwise. Equality-guarded, so the
    /// applyFilters that follows the reload cannot loop.
    private var lastPagedQuery: EmailQuery? = nil

    /// Reload the page window from the first page of the current query, then
    /// re-apply the in-window refinements. Also refreshes archive-truth counts
    /// and the per-sender aggregate used by the reply-count filter.
    func refreshFromStore() {
        Task { @MainActor [weak self] in await self?.refreshFromStoreNow() }
    }

    /// Awaitable form (deterministic for tests; the fire-and-forget wrapper is
    /// what view code calls).
    func refreshFromStoreNow() async {
        let revision = windowRevision &+ 1
        windowRevision = revision
        isLoadingPage = true
        // PERF-02: whether to show the list is a one-row question; the exact
        // archive total is counted after the first page is on screen.
        let hasAny = (try? await archive.hasEmails()) ?? false
        guard revision == windowRevision else { return }
        isParsed = hasAny
        showParsedList = hasAny
        await refreshSenderAggregates()
        let compiled = pagerQuery
        lastPagedQuery = compiled
        pagedSearchText = searchText
        // The plan's depth limit (Free = newest 500), so this list's counts and its "first 500 of
        // N" notice agree with the rows the data layer returns. Read on every reload, so a
        // purchase, expiry or restore takes effect at the next refresh.
        pager.accessLimit = archive.accessLimit
        await pager.setQuery(compiled, awaitTotals: false)
        forwardPagesLoaded = 1
        guard revision == windowRevision else { return }
        await hydrateWindow(revision: revision)
        isLoadingPage = false
        // The exact counts, after the page: the query's total for the headers
        // and the Free notice, the archive's total for the banners.
        await pager.totalsSettled()
        guard revision == windowRevision else { return }
        queryTotalCount = pager.totalCount
        await refreshQueryDateSpan(compiled, revision: revision)
        guard revision == windowRevision else { return }
        await refreshModelSearchNotice()
        // The notice and the header count are published by the refinement pass.
        applyFilters()
        let total = (try? await archive.count()) ?? archiveTotalCount
        guard revision == windowRevision else { return }
        archiveTotalCount = total
        if isParsed && isProductionArchive {
            // Part L: incremental persisted thread-key backfill (no-op once
            // every stored email has a key).
            ArchiveThreadService.shared.kickBackfill()
        }
    }

    /// Re-page when the archive query (text/date bounds) changed. In-window
    /// refinements go through `applyFilters()` alone.
    private func reloadPagesForQueryChange() {
        Task { @MainActor [weak self] in await self?.reloadForQueryChangeNow() }
    }

    /// Awaitable form (deterministic for tests).
    func reloadForQueryChangeNow() async {
        let revision = windowRevision &+ 1
        windowRevision = revision
        isLoadingPage = true
        await refreshDerivedCoverageNotice()
        let compiled = pagerQuery
        lastPagedQuery = compiled
        pagedSearchText = searchText
        await pager.setQuery(compiled, awaitTotals: false)
        forwardPagesLoaded = 1
        guard revision == windowRevision else { return }
        await hydrateWindow(revision: revision)
        isLoadingPage = false
        // PERF-02: the exact total after the page, then the no-match notice
        // (which needs the total to say "no rows" honestly).
        await pager.totalsSettled()
        guard revision == windowRevision else { return }
        queryTotalCount = pager.totalCount
        await refreshQueryDateSpan(compiled, revision: revision)
        guard revision == windowRevision else { return }
        await refreshModelSearchNotice()
        // The notice and the header count are published by the refinement pass.
        applyFilters()
    }

    /// Whether more pages can be fetched forward (free tier caps the paging
    /// depth at `StoreManager.freeEmailLimit` — gated from store counts, the
    /// sidebar upgrade banner explains the cap).
    var hasMorePages: Bool {
        guard pager.hasMore else { return false }
        if isPremiumUser { return true }
        return forwardPagesLoaded * pager.pageSize < StoreManager.freeEmailLimit
    }

    /// Pages exist before the window head (deep-scrolled windows drop early
    /// pages; "Load earlier" re-fetches them).
    var hasEarlierPages: Bool { pager.hasPrevious }

    /// Infinite-scroll trigger: fetch the next page when the given row is at
    /// (or past) the window's tail.
    func loadMoreIfNeeded(currentID: UUID) {
        guard hasMorePages, !isLoadingPage else { return }
        guard let idx = visibleEmails.lastIndex(where: { $0.id == currentID }),
              idx >= max(0, visibleEmails.count - 10) else { return }
        loadNextPage()
    }

    func loadNextPage() {
        Task { @MainActor [weak self] in await self?.loadNextPageNow() }
    }

    /// Awaitable form (deterministic for tests).
    func loadNextPageNow() async {
        guard hasMorePages, !isLoadingPage else { return }
        let revision = windowRevision
        isLoadingPage = true
        await pager.loadNextPage()
        guard revision == windowRevision else { return }
        forwardPagesLoaded += 1
        await hydrateWindow(revision: revision)
        isLoadingPage = false
    }

    func loadEarlierPage() {
        Task { @MainActor [weak self] in await self?.loadEarlierPageNow() }
    }

    /// Awaitable form (deterministic for tests).
    func loadEarlierPageNow() async {
        guard hasEarlierPages, !isLoadingPage else { return }
        let revision = windowRevision
        isLoadingPage = true
        await pager.loadPreviousPage()
        guard revision == windowRevision else { return }
        await hydrateWindow(revision: revision)
        isLoadingPage = false
    }

    /// Hydrate the pager's summary window into full emails (bodies included)
    /// in window order, then re-apply the in-window refinements.
    private func hydrateWindow(revision: UInt64) async {
        let ids = pager.summaries.map(\.id)
        let fetched = (try? await archive.fullEmails(ids: ids)) ?? []
        guard revision == windowRevision else { return }
        var byID: [UUID: MBOXParser.RawEmail] = [:]
        byID.reserveCapacity(fetched.count)
        for email in fetched { byID[email.id] = email }
        let budgeted = Self.applyMemoryBudget(ids.compactMap { byID[$0] })
        deferredRawBytes = budgeted.deferred
        residentEmails = budgeted.emails
        windowSearchText = pagedSearchText
        emailCount = residentEmails.count
        queryTotalCount = pager.totalCount
        // §19: review state for exactly this window (bounded read).
        await review.hydrateWindow(ids: ids)
        // §21: forensic hashes/tags/annotations for this window (bounded read;
        // keeps badges exact even beyond the startup hydration cap).
        if ForensicManager.shared.isEnabled {
            await ForensicManager.shared.prefetchForensicWindow(ids: ids)
        }
        // Window changed → per-window derived state must be recomputed.
        computePriorityScores()
        if isProductionArchive {
            aiFiltersComputed = false
            computeAIFilterData()
        }
        applyFilters()
    }

    /// Per-sender email counts from a bounded SQL aggregate (GROUP BY over the
    /// store) — used by the reply-count filter and the sidebar ranking. Never
    /// computed from a corpus array.
    private func refreshSenderAggregates() async {
        guard isProductionArchive else { return }
        // Gate 1 follow-up 2026-11-18: without the Trash, like All Mail.
        let rollups = (try? await ArchiveAggregateService.shared.senderRollups(limit: 500, excludingTrashed: true)) ?? []
        var counts: [String: Int] = [:]
        for rollup in rollups { counts[rollup.sender] = rollup.count }
        replyCountPerSender = counts
        // Gate 1 third follow-up 2026-11-18 (rule 6): the previous list stops
        // at 500 senders; the sidebar says so, with the total.
        replyFrequencyTotal = Self.replyFrequencyIsCut(listed: rollups.count, limit: 500, completeLists: SQLiteEmailStore.unboundedIDLookups)
            ? (try? await ArchiveAggregateService.shared.senderTotal(excludingTrashed: true)) : nil
    }

    /// Every sender in the archive (without the Trash) when Reply Frequency
    /// is the previous list and was cut at its limit; nil when it lists all.
    @Published private(set) var replyFrequencyTotal: Int?

    /// With "Complete lists (3.0)" off the store stops at `limit` senders
    /// (rule 14 keeps that path); a list that reached it may be cut.
    static func replyFrequencyIsCut(listed: Int, limit: Int, completeLists: Bool) -> Bool {
        !completeLists && listed >= limit
    }

    func searchTextDidChange() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            if self.isNaturalLanguageMode {
                self.applyNaturalLanguageFilter(self.searchText)
            } else {
                self.reloadPagesForQueryChange()
            }
        }
    }

    /// Date-bound pickers changed: the archive query changed, so re-page.
    func dateBoundsChanged() {
        reloadPagesForQueryChange()
    }

    /// Interprets a natural-language query into structured SQL filters via
    /// NLQueryInterpreter (Apple's on-device foundation model when available,
    /// heuristic parser otherwise) and re-pages the archive. Unlike the old
    /// regex version this never clobbers the user's sidebar selections or
    /// the search field text.
    func applyNaturalLanguageFilter(_ query: String) {
        nlInterpretTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nlIntent = nil
            isInterpretingNL = false
            reloadPagesForQueryChange()
            return
        }
        isInterpretingNL = true
        nlInterpretTask = Task { @MainActor [weak self] in
            let intent = await NLQueryInterpreter.interpret(trimmed)
            guard let self, !Task.isCancelled else { return }
            self.nlIntent = intent.isEmpty ? nil : intent
            self.isInterpretingNL = false
            self.reloadPagesForQueryChange()
        }
    }

    func removeDuplicateEmails(ids: Set<UUID>) {
        // Part M(a): route removal through the GUARDED store deletion path
        // (ContentViewModel.removeEmailsAwaitingResult — FTS-first delete).
        // The paged window reloads only AFTER the authority confirms the
        // delete, so a failed delete can never leave this list claiming the
        // emails are gone.
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await viewModel.removeEmailsAwaitingResult(ids: ids) else { return }
            invalidateSearchCache()
            refreshFromStore()
        }
    }

    /// Awaitable duplicate removal. Deletes via the guarded store path, then
    /// refreshes the paged window BEFORE returning, so view code can update its
    /// own state and dismiss only AFTER the mutation has landed — never
    /// mid-flight, which races window teardown on macOS (observed as the app
    /// quitting when the Duplicate Manager was closed on removal).
    @MainActor
    func removeDuplicateEmailsAwaiting(ids: Set<UUID>) async -> Bool {
        guard !ids.isEmpty else { return true }
        let ok = await viewModel.removeEmailsAwaitingResult(ids: ids)
        guard ok else { return false }
        invalidateSearchCache()
        await refreshFromStoreNow()
        return true
    }

    // MARK: - Reset Filters
    func resetFilters() {
        isResettingFilters = true
        selectedFromEmails.removeAll()
        selectedToEmails.removeAll()
        selectedDomains.removeAll()
        selectedSubjects.removeAll()
        selectedTags.removeAll()
        searchText = ""
        advancedSpec = nil
        startDate = .distantPast
        endDate = .distantFuture
        minReplyCount = 0
        hasAttachmentFilter = false
        isNaturalLanguageMode = false
        nlIntent = nil
        nlInterpretTask?.cancel()
        isInterpretingNL = false
        selectedSmartTags.removeAll()
        selectedEvidenceTag = nil
        clusterFilterIDs = nil
        // Trash and Archived are filters, so clearing filters leaves them —
        // otherwise "Clear" would strand the user in the Trash view.
        reviewStateFilter = .active
        selectedSourceFolder = nil
        isResettingFilters = false
        reloadPagesForQueryChange()
    }

    // MARK: - Search Operator Parsing

    private struct ParsedSearch {
        var freeText: String = ""
        var fromOperator: String?
        var toOperator: String?
        var hasAttachment: Bool = false
        var beforeDate: Date?
        var afterDate: Date?
        var subjectOperator: String?
        var typeOperator: String?
        var tagOperator: String?
        var sourceOperator: String?
        var isBooleanQuery: Bool = false
        var isRegexQuery: Bool = false
        var isProximityQuery: Bool = false
        var searchInAttachments: Bool = false
        var proximityTerm1: String = ""
        var proximityTerm2: String = ""
        var proximityDistance: Int = 5
    }

    /// A `key:value` token that `ArchiveQueryCompiler` turns into a SQL filter
    /// rather than search text.
    static func isCompiledOperator(_ token: String) -> Bool {
        guard token.contains(":") else { return false }
        return ArchiveQueryCompiler.compile(token, exclusions: true).text == nil
    }

    private func parseSearchQuery(_ raw: String) -> ParsedSearch {
        var parsed = ParsedSearch()
        var freeWords: [String] = []
        // Quote-aware tokenization (shared with the SQL compiler): keeps
        // `tag:"Boxbe Waiting List"` one token so multiword operator values
        // survive — a bare space-split cut them in half.
        let parts = ArchiveQueryCompiler.tokenize(raw)
        func unquoted(_ value: String) -> String {
            var v = value.trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2 {
                v = String(v.dropFirst().dropLast())
            }
            return v
        }
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")

        var i = 0
        while i < parts.count {
            let part = parts[i]
            let lower = part.lowercased()
            if lower.hasPrefix("from:") {
                parsed.fromOperator = unquoted(String(part.dropFirst(5)))
            } else if lower.hasPrefix("to:") {
                parsed.toOperator = unquoted(String(part.dropFirst(3)))
            } else if lower.hasPrefix("subject:") {
                parsed.subjectOperator = unquoted(String(part.dropFirst(8)))
            } else if lower == "has:attachment" || lower == "has:attachments" {
                parsed.hasAttachment = true
            } else if lower == "in:attachments" || lower == "in:attachment" {
                parsed.searchInAttachments = true
            } else if lower.hasPrefix("before:") {
                let dateStr = String(part.dropFirst(7))
                parsed.beforeDate = dateFormatter.date(from: dateStr)
            } else if lower.hasPrefix("after:") {
                let dateStr = String(part.dropFirst(6))
                parsed.afterDate = dateFormatter.date(from: dateStr)
            } else if lower.hasPrefix("type:") {
                parsed.typeOperator = unquoted(String(part.dropFirst(5))).lowercased()
            } else if lower.hasPrefix("tag:") {
                parsed.tagOperator = unquoted(String(part.dropFirst(4)))
            } else if lower.hasPrefix("source:") {
                parsed.sourceOperator = unquoted(String(part.dropFirst(7)))
            } else if Self.isCompiledOperator(part) {
                // Already applied by the SQL query (`is:recovered`, `domain:`,
                // `-tag:` …); as free text it would match nothing and empty the list.
            } else if lower == "not", i + 1 < parts.count, Self.isCompiledOperator(parts[i + 1]) {
                i += 1   // "NOT before:2024-01-01": the compiler negated it
            } else {
                freeWords.append(part)
            }
            i += 1
        }

        let freeText = freeWords.joined(separator: " ")

        if let nearMatch = freeText.range(of: #""([^"]+)"\s+NEAR/(\d+)\s+"([^"]+)""#, options: .regularExpression) ??
            freeText.range(of: #"(\S+)\s+NEAR/(\d+)\s+(\S+)"#, options: .regularExpression) {
            let matchStr = String(freeText[nearMatch])
            let regex = try? NSRegularExpression(pattern: #"(?:"([^"]+)"|(\S+))\s+NEAR/(\d+)\s+(?:"([^"]+)"|(\S+))"#)
            if let result = regex?.firstMatch(in: matchStr, range: NSRange(matchStr.startIndex..., in: matchStr)) {
                let r1 = result.range(at: 1)
                let r2 = result.range(at: 2)
                let r3 = result.range(at: 3)
                let r4 = result.range(at: 4)
                let r5 = result.range(at: 5)
                let t1 = r1.location != NSNotFound ? (matchStr as NSString).substring(with: r1)
                       : r2.location != NSNotFound ? (matchStr as NSString).substring(with: r2) : nil
                let dist = r3.location != NSNotFound ? (matchStr as NSString).substring(with: r3) : nil
                let t2 = r4.location != NSNotFound ? (matchStr as NSString).substring(with: r4)
                       : r5.location != NSNotFound ? (matchStr as NSString).substring(with: r5) : nil
                if let t1, let t2 {
                    parsed.isProximityQuery = true
                    parsed.proximityTerm1 = t1
                    parsed.proximityTerm2 = t2
                    parsed.proximityDistance = Int(dist ?? "") ?? 5
                }
            }
        } else if (freeText.hasPrefix("/") && freeText.hasSuffix("/") && freeText.count > 2)
                    || freeText.contains("*") {
            parsed.isRegexQuery = true
            parsed.freeText = freeText
        } else {
            let upperFree = freeText.uppercased()
            if upperFree.contains(" AND ") || upperFree.contains(" OR ") || upperFree.hasPrefix("NOT ") || upperFree.contains(" NOT ") {
                parsed.isBooleanQuery = true
            }
            parsed.freeText = freeText
        }

        return parsed
    }

    // MARK: - Apply Filters (in-window refinement; paging is separate)

    /// Refine the resident page window into `visibleEmails`. This NEVER
    /// re-pages the archive — query (text/date) changes go through
    /// `reloadPagesForQueryChange()`; everything here is bounded by the
    /// resident window. Free-text/Boolean matches are verified through FTS5
    /// (`matchingSubset` over the window ids); regex uses BoundedRegexSearch;
    /// proximity compiles to a native FTS5 NEAR — no in-RAM corpus engine.
    // MARK: - Filter memory per persona (v2.1 backlog #15)

    /// The filter choices worth carrying between sessions and between
    /// personas: the ones a persona sets once and expects to stay. Sidebar
    /// multi-selections and free text are deliberately NOT remembered — they
    /// describe a moment's search, not a way of working.
    struct FilterMemory: Codable, Equatable {
        var sortBy: String
        var hasAttachmentFilter: Bool
        var reviewStateFilter: String
        var quickTypeFilter: String?
        var showPinnedOnly: Bool
        var groupByThread: Bool
    }

    private var personaObserver: AnyCancellable?
    private var accessScopeObserver: AnyCancellable?
    private var trashChangeObserver: AnyCancellable?
    private var isRestoringFilters = false
    private var rememberedPersona: String?

    static func filterMemoryKey(for persona: String) -> String { "mailin.filterMemory.\(persona)" }

    nonisolated static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// Memory is ON in the app and OFF under XCTest unless a test opts in.
    /// The test host IS the app, and every view model in a test process would
    /// otherwise inherit whatever filter the previous test set — which is the
    /// feature working as designed, and exactly wrong for isolated tests (it
    /// emptied the list-paging tests on this machine until this switch).
    nonisolated(unsafe) static var filterMemoryEnabled: Bool = !isRunningUnderXCTest

    /// Where the memory lives. Production: the app's defaults. Under XCTest:
    /// a throwaway suite, emptied at process start.
    nonisolated(unsafe) static var filterMemoryDefaults: UserDefaults = {
        if isRunningUnderXCTest {
            // Start every test process with an EMPTY suite: whatever a
            // previous run left behind must not shape this one's lists.
            let suite = "com.ecosanskriti.mailin.filterMemory.tests"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            return defaults
        }
        return .standard
    }()

    var currentFilterMemory: FilterMemory {
        FilterMemory(sortBy: sortBy.rawValue,
                     hasAttachmentFilter: hasAttachmentFilter,
                     reviewStateFilter: reviewStateFilter.rawValue,
                     quickTypeFilter: quickTypeFilter,
                     showPinnedOnly: showPinnedOnly,
                     groupByThread: groupByThread)
    }

    /// Saves the current memory under the persona it belongs to. Cheap: a
    /// small JSON blob, written only when it changed.
    private func rememberFilters() {
        guard Self.filterMemoryEnabled, !isRestoringFilters, !isResettingFilters else { return }
        let persona = rememberedPersona ?? PersonaManager.shared.selectedPersona.rawValue
        let key = Self.filterMemoryKey(for: persona)
        guard let data = try? JSONEncoder().encode(currentFilterMemory) else { return }
        let defaults = Self.filterMemoryDefaults
        if defaults.data(forKey: key) != data {
            defaults.set(data, forKey: key)
        }
    }

    /// Applies the memory saved for `persona`, if any. Absent memory leaves
    /// the current filters alone — a persona used for the first time inherits
    /// what is on screen rather than being reset.
    func restoreFilters(for persona: String) {
        rememberedPersona = persona
        guard Self.filterMemoryEnabled, let data = Self.filterMemoryDefaults.data(forKey: Self.filterMemoryKey(for: persona)),
              let memory = try? JSONDecoder().decode(FilterMemory.self, from: data) else { return }
        Self.apply(memory, to: self)
    }

    /// Pure application step, separated so it can be tested without defaults.
    static func apply(_ memory: FilterMemory, to vm: ParsedEmailListViewModel) {
        vm.isRestoringFilters = true
        vm.isResettingFilters = true
        if let sort = SortOption(rawValue: memory.sortBy) { vm.sortBy = sort }
        vm.hasAttachmentFilter = memory.hasAttachmentFilter
        if let review = ReviewStateFilter(rawValue: memory.reviewStateFilter) { vm.reviewStateFilter = review }
        vm.quickTypeFilter = memory.quickTypeFilter
        vm.showPinnedOnly = memory.showPinnedOnly
        vm.groupByThread = memory.groupByThread
        vm.isResettingFilters = false
        vm.isRestoringFilters = false
        vm.applyFilters()
    }

    func applyFilters() {
        rememberFilters()
        // Part U: sidebar selections / sort COMPILE into the pager query —
        // when it changed, kick an archive re-page AND still refine the
        // current residents below for instant feedback (the reload re-runs
        // applyFilters with an unchanged query, so this cannot loop). The
        // nil guard keeps legacy/preview-mode VMs (never paged) in pure
        // in-window refinement.
        let compiled = pagerQuery
        if let lastPaged = lastPagedQuery, compiled != lastPaged {
            lastPagedQuery = compiled
            reloadPagesForQueryChange()
        } else {
            // Same pages (e.g. a regex refined in-window, or a never-paged
            // VM): the listed emails already answer this search.
            windowSearchText = searchText
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = parseSearchQuery(query)

        let forensicEvidenceTags = ForensicManager.shared.evidenceTags

        var advancedMatchIDs: Set<UUID>?

        // Compile the parsed query into valid FTS5 grammar (FTSQueryBuilder).
        // Regex has no FTS5 form. Proximity compiles to a native NEAR(...) and
        // is routed through FTS5 with NO in-RAM fallback. Free-text/Boolean use
        // FTS when the index isn't mid-build, else a bounded window scan.
        let ftsQuery: String?
        let allowInRAMFallback: Bool
        if parsed.isRegexQuery {
            ftsQuery = nil
            allowInRAMFallback = true
        } else if parsed.isProximityQuery {
            ftsQuery = FTSQueryBuilder.proximity(
                term1: parsed.proximityTerm1,
                term2: parsed.proximityTerm2,
                distance: parsed.proximityDistance
            )
            allowInRAMFallback = false   // proximity is FTS5-only
        } else {
            let t = parsed.freeText.trimmingCharacters(in: .whitespaces)
            ftsQuery = t.isEmpty ? nil : FTSQueryBuilder.freeTextOrBoolean(t)
            allowInRAMFallback = true
        }

        // Proximity always routes through FTS (partial-during-import is the real
        // index, not an in-memory answer presented as authoritative). Free-text/
        // Boolean route through FTS only once the index isn't mid-build.
        // IPAD-03: with the search model answering, the pages ARE the
        // matches — no in-window refinement by the previous FTS index, the
        // old attachment table or a substring scan (each would drop rows the
        // model found inside an attachment).
        let onModel = typedSearchRunsOnModel
        let useFTS = !onModel && (ftsQuery != nil) && (!isParsing || !allowInRAMFallback)
        if let ftsQuery, useFTS {
            // Bounded on purpose: ask FTS which WINDOW ids match
            // (`matchingSubset`) instead of materializing an archive-wide id
            // list. Archive-wide truth (totals) comes from the pager's store
            // count, never this set.
            let windowIDs = residentEmails.map(\.id)
            let cacheKey = "\(ftsQuery)\u{1}\(residentEmails.count)\u{1}\(corpusVersion)"
            if cacheKey != ftsMatchKey {
                let searchTask = Task { [weak self] in
                    guard let self else { return }
                    let populated = ((try? await FTSSearchIndex.shared.rowCount()) ?? 0) > 0
                    if populated {
                        let ids = (try? await FTSSearchIndex.shared.matchingSubset(of: windowIDs, ftsQuery: ftsQuery)) ?? []
                        self.ftsMatchIDs = ids   // empty set = authoritative zero matches
                    } else {
                        // Nothing indexed yet. Free-text/Boolean fall back to a
                        // window scan; proximity has no fallback → authoritative empty.
                        self.ftsMatchIDs = allowInRAMFallback ? nil : Set<UUID>()
                    }
                    self.ftsMatchKey = cacheKey
                    self.applyFilters()
                }
                lastFTSSearchTask = searchTask
            }
            if ftsMatchKey == cacheKey, let ids = ftsMatchIDs {
                advancedMatchIDs = ids
            }
        } else {
            ftsMatchKey = nil
            ftsMatchIDs = nil
        }

        // Part P3 — bounded regex: literal-derived FTS candidates + exact
        // verification (or a capped scope scan, with the cap SURFACED via
        // `searchNotice`, never silent). Async like the FTS path; while the
        // result is pending the list shows no regex matches rather than wrong
        // ones, and re-renders when the task lands.
        if parsed.isRegexQuery && !parsed.freeText.isEmpty {
            let pattern = parsed.freeText
            let cacheKey = "\(pattern)\u{1}\(corpusVersion)"
            if cacheKey != regexMatchKey {
                let searchTask = Task { [weak self] in
                    guard let self else { return }
                    let outcome = (try? await self.archive.regexSearch(pattern: pattern)) ?? RegexSearchOutcome()
                    self.regexMatchIDs = outcome.matchedIDs
                    self.searchNotice = outcome.truncated
                        ? String(localized: "Regex too broad — only the first \(outcome.scanned) emails were scanned. Add a text term or a date filter to narrow it.")
                        : nil
                    self.regexMatchKey = cacheKey
                    self.applyFilters()
                }
                lastFTSSearchTask = searchTask
            }
            advancedMatchIDs = (regexMatchKey == cacheKey ? regexMatchIDs : nil) ?? []
        } else {
            regexMatchKey = nil
            regexMatchIDs = nil
            if parsed.isProximityQuery {
                // Proximity matches within the loaded page window (NEAR has no
                // repository paging form) — surfaced, never silent.
                searchNotice = String(localized: "Proximity search matches loaded pages — scroll or Load More to search further.")
            } else if onModel {
                searchNotice = modelSearchNotice
            } else if searchNotice != nil {
                searchNotice = nil
            }
        }

        if !onModel && parsed.searchInAttachments && !parsed.freeText.isEmpty {
            // Attachment-CONTENT search: filenames AND extracted text (PDF,
            // text families) via the persisted attachment_search FTS table.
            // Results are cached per query; a cache miss dispatches one
            // bounded async lookup and re-applies when it lands.
            let cacheKey = parsed.freeText.lowercased()
            if let cached = attachmentSearchCache[cacheKey] {
                if let existing = advancedMatchIDs {
                    advancedMatchIDs = existing.intersection(cached)
                } else {
                    advancedMatchIDs = cached
                }
                if let progress = attachmentIndexProgress, progress.pending > 0 {
                    searchNotice = String(localized: "Searching attachment names and contents — \(progress.pending) emails still being indexed.")
                } else if searchNotice == nil && cached.isEmpty {
                    // FIND-03: name what could not be searched, never imply every attachment was.
                    if let coverage = attachmentCoverage, coverage.total > 0 {
                        searchNotice = AttachmentTextIndexJob.noMatchNotice(coverage)
                    } else {
                        searchNotice = String(localized: "No attachments matched. Contents of PDF and text files are searched; other binary formats match by filename.")
                    }
                }
            } else {
                advancedMatchIDs = advancedMatchIDs ?? []   // empty until the lookup lands
                searchNotice = String(localized: "Searching attachment contents…")
                lastAttachmentSearchTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let ftsQuery = FTSQueryBuilder.freeTextOrBoolean(parsed.freeText) ?? FTSQueryBuilder.escapeTerm(parsed.freeText)
                    let ids = (try? await SQLiteEmailStore.shared.attachmentTextSearch(ftsQuery)) ?? []
                    self.attachmentSearchCache[cacheKey] = ids
                    self.attachmentIndexProgress = try? await SQLiteEmailStore.shared.attachmentTextProgress()
                    self.attachmentCoverage = await AttachmentTextIndexJob.coverageSummary(store: SQLiteEmailStore.shared)
                    self.applyFilters()
                }
            }
        }

        // IPAD-05: `in:trash` asks for trashed rows too, as on the Mac (the
        // store already pages them in); hiding them here ignored the operator.
        let trashRequested = compiled.includeTrashed
        lastTrashRequested = trashRequested
        var result = residentEmails.filter { email in
            if !isInListPlace(email.id, trashRequested: trashRequested) { return false }
            if showPinnedOnly && !review.isPinned(email.id) { return false }
            if let clusterIDs = clusterFilterIDs {
                if !clusterIDs.contains(email.id) { return false }
            }
            if let pinnedIDs = aiPinnedIDs {
                if !pinnedIDs.contains(email.id) { return false }
            }

            // Min Reply Count is SQL-compiled (minSenderMessages) — the old
            // in-window lookup against the 500-sender rollup dropped rows
            // whose sender fell outside the rollup (the 'weird behavior').

            if let matchIDs = advancedMatchIDs {
                if !matchIDs.contains(email.id) { return false }
            } else if !onModel {
                let freeText = parsed.freeText
                let matchesFreeText = freeText.isEmpty || email.fullText.localizedCaseInsensitiveContains(freeText)
                if !matchesFreeText { return false }
            }

            let matchesFromOp = parsed.fromOperator.map {
                (email.headers["From"] ?? "").localizedCaseInsensitiveContains($0)
            } ?? true
            let matchesToOp = parsed.toOperator.map {
                (email.headers["To"] ?? "").localizedCaseInsensitiveContains($0)
            } ?? true
            let matchesSubjectOp = parsed.subjectOperator.map {
                (email.headers["Subject"] ?? "").localizedCaseInsensitiveContains($0)
            } ?? true
            let matchesHasAttachment = !parsed.hasAttachment || !email.attachments.isEmpty

            var matchesDateOps = true
            if parsed.beforeDate != nil || parsed.afterDate != nil {
                // DATE-06: the message's real date (the undated marker is not 1970), and the
                // store's bounds — after: inclusive, before: exclusive.
                let emailDate = MBOXParser.effectiveDate(for: email) ?? .distantPast
                if let before = parsed.beforeDate, emailDate >= before { matchesDateOps = false }
                if let after = parsed.afterDate, emailDate < after { matchesDateOps = false }
            }

            let matchesEvidenceTag: Bool
            if let tagFilter = selectedEvidenceTag {
                let tag = forensicEvidenceTags[email.id] ?? .none
                matchesEvidenceTag = tag == tagFilter
            } else {
                matchesEvidenceTag = true
            }

            let matchesSmartTag: Bool
            if selectedSmartTags.isEmpty {
                matchesSmartTag = true
            } else {
                matchesSmartTag = resolveSmartTag(for: email).map { selectedSmartTags.contains($0) } ?? false
            }

            // hasAttachmentFilter is SQL-compiled (currentArchiveQuery →
            // has_attach flag) — an in-window attachments.isEmpty re-check
            // would wrongly drop header-recovered rows whose flag is set
            // but whose metadata is unrecoverable.

            let matchesType = parsed.typeOperator.map { email.messageType == $0 } ?? true
            let matchesTag = parsed.tagOperator.map { tag in
                // Parser labels live in email.tags (side table) and headers;
                // user tags in the review service. Any of the three counts —
                // the SQL page already restricted to true matches.
                let headerTags = email.headers["X-Keywords"] ?? email.headers["X-Gmail-Labels"] ?? ""
                return headerTags.localizedCaseInsensitiveContains(tag)
                    || email.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
                    || review.tags(for: email.id).contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
            } ?? true
            let matchesSource = parsed.sourceOperator.map { source in
                let emailSource = email.headers["sourceFile"] ?? email.headers["X-Source-File"] ?? ""
                return emailSource.localizedCaseInsensitiveContains(source)
            } ?? true

            return filterMatch(email)
                && matchesFromOp && matchesToOp && matchesSubjectOp && matchesHasAttachment && matchesDateOps && matchesEvidenceTag && matchesSmartTag && matchesType && matchesTag && matchesSource
        }
        // Free-tier visibility cap — gated from the store-count-driven paging
        // depth; this is a defensive second bound on the visible list.
        if !isPremiumUser && result.count > StoreManager.freeEmailLimit {
            result = Array(result.prefix(StoreManager.freeEmailLimit))
        }
        visibleEmails = result
        sortVisibleEmails()
        if groupByThread {
            emailThreads = ThreadGrouper.group(visibleEmails)
        }
        recomputeSmartTagCounts()
    }

    // MARK: - Filtering Logic (in-window)
    private func filterMatch(_ email: MBOXParser.RawEmail) -> Bool {
        let date = MBOXParser.effectiveDate(for: email) ?? .distantPast   // DATE-06
        let froms = allPossibleKeys(email.headers, for: "From")
        let tos = allPossibleKeys(email.headers, for: "To")
        let subject = email.headers["Subject"] ?? ""
        // DATE-02: the same bounds as the store query (end day included, exclusive next-day bound).
        let matchesDate = date >= startDate && date < (effectiveEndBound ?? .distantFuture)
        let matchesDomain = selectedDomains.isEmpty || !Set(email.domains).isDisjoint(with: selectedDomains)
        let matchesSubject = selectedSubjects.isEmpty || selectedSubjects.contains(subject)
        let matchesFrom = selectedFromEmails.isEmpty || selectedFromEmails.contains { candidate in froms.contains(candidate) }
        let matchesTo = selectedToEmails.isEmpty || selectedToEmails.contains { candidate in tos.contains(candidate) }
        let matchesTags = selectedTags.isEmpty || !Set(email.tags).isDisjoint(with: selectedTags)
        return matchesDate && matchesDomain && matchesSubject && matchesFrom && matchesTo && matchesTags
    }

    private func allPossibleKeys(_ dict: [String: String], for key: String) -> [String] {
        [key, key.lowercased(), key.capitalized].compactMap { dict[$0] }
    }

    private func sortVisibleEmails() {
        switch sortBy {
        case .dateAsc:
            visibleEmails.sort {
                (isoFormatter.date(from: $0.timestamp) ?? .distantPast) <
                (isoFormatter.date(from: $1.timestamp) ?? .distantPast)
            }
        case .dateDesc:
            visibleEmails.sort {
                (isoFormatter.date(from: $0.timestamp) ?? .distantPast) >
                (isoFormatter.date(from: $1.timestamp) ?? .distantPast)
            }
        case .subjectAsc:
            visibleEmails.sort {
                ($0.headers["Subject"] ?? "")
                    .localizedCompare($1.headers["Subject"] ?? "") == .orderedAscending
            }
        case .priorityDesc:
            visibleEmails.sort {
                (priorityScores[$0.id] ?? 0) > (priorityScores[$1.id] ?? 0)
            }
        case .sizeDesc:
            visibleEmails.sort {
                $0.rawSource.utf8.count > $1.rawSource.utf8.count
            }
        }
    }

    // MARK: - Sort Options
    enum SortOption: String, CaseIterable, Equatable {
        case dateAsc = "Date ↑"
        case dateDesc = "Date ↓"
        case subjectAsc = "Subject A-Z"
        case priorityDesc = "Priority ↓"
        case sizeDesc = "Size ↓"
        var label: String {
            switch self {
            case .dateAsc: return String(localized: "Date (Oldest)")
            case .dateDesc: return String(localized: "Date (Newest)")
            case .subjectAsc: return String(localized: "Subject A-Z")
            case .priorityDesc: return String(localized: "Priority")
            case .sizeDesc: return String(localized: "Size (Largest)")
            }
        }
    }

    // MARK: - Priority Scores (cached, per window)
    @Published var priorityScores: [UUID: Int] = [:]

    // Part I.2: this synchronous pass over the BOUNDED resident window keeps
    // sort-by-priority correct immediately at load; the persisted per-email
    // priority (derived store, computed by the archive-wide background job
    // with DB-side sender counts) overwrites these values when
    // computeAIFilterData's fetch completes, and is the archive truth.
    func computePriorityScores() {
        let results = EmailNLPEngine.scoreAllPriorities(residentEmails, replyCountPerSender: replyCountPerSender)
        var scores: [UUID: Int] = [:]
        for r in results {
            scores[r.email.id] = r.score
        }
        priorityScores = scores
    }

    func priorityLevel(for emailID: UUID) -> EmailNLPEngine.PriorityResult.PriorityLevel {
        let score = priorityScores[emailID] ?? 0
        if score >= 5 { return .high }
        if score >= 3 { return .medium }
        return .low
    }

    // MARK: - AI Smart Filter Caches
    @Published var sentimentScores: [UUID: Double] = [:]
    @Published var phishingEmailIDs: Set<UUID> = []
    @Published var emailClassifications: [UUID: EmailNLPEngine.EmailCategory] = [:]
    @Published var aiFiltersComputed = false

    @AppStorage("enableAIFeatures") private var enableAIFeatures = true

    func computeAIFilterData() {
        guard !aiFiltersComputed, !residentEmails.isEmpty, enableAIFeatures else { return }
        // Part I: the filter attributes are PERSISTED derived state
        // (ArchiveDerivedStateStore), computed once by a bounded background job
        // — not recomputed over the resident window every time filters need
        // them. This reads the persisted records for the resident window,
        // computes-and-persists only the missing ones (bounded by the window,
        // in 300-email batches), then kicks the incremental archive-wide job
        // for everything else. Reopening costs one fetch.
        let windowEmails = residentEmails
        let senderCounts = replyCountPerSender
        Task { @MainActor [weak self] in
            guard let self else { return }
            let store = ArchiveDerivedStateStore.shared
            let ids = windowEmails.map(\.id)
            var records = (try? await store.fetch(ids: ids)) ?? [:]

            // Fill in window emails that have no (current-version) record yet.
            let missing = windowEmails.filter {
                (records[$0.id]?.analysisVersion ?? 0) < DerivedAIAnalysis.analysisVersion
            }
            if !missing.isEmpty {
                let revision = (try? await ArchiveCorpusRevision.shared.reconciled()) ?? 0
                var start = 0
                while start < missing.count {
                    let batch = Array(missing[start..<min(start + 300, missing.count)])
                    let computed = await DerivedAIAnalysis.computeRecords(
                        for: batch, existing: records, senderCounts: senderCounts, revision: revision
                    )
                    try? await store.upsert(computed)
                    for record in computed { records[record.emailID] = record }
                    start += 300
                }
            }

            // Publish the persisted attributes into the filter caches the
            // list UI reads (same thresholds/values as before).
            var sentMap: [UUID: Double] = [:]
            var classMap: [UUID: EmailNLPEngine.EmailCategory] = [:]
            var phishIDs = Set<UUID>()
            var priorities = priorityScores
            for (id, record) in records {
                if let score = DerivedAIAnalysis.sentimentScore(from: record) { sentMap[id] = score }
                if let category = DerivedAIAnalysis.classification(from: record) { classMap[id] = category }
                if record.phishing == true { phishIDs.insert(id) }
                if let priority = record.priority { priorities[id] = priority }
            }
            sentimentScores = sentMap
            phishingEmailIDs = phishIDs
            emailClassifications = classMap
            priorityScores = priorities
            aiFiltersComputed = true
            recomputeSmartTagCounts()

            // Incremental archive-wide job (no-op when already computed).
            DerivedAIAnalysisJob.shared.kickIfNeeded()
        }
    }

    // Cleanup Mode sender rollups + archive storage total live in
    // ArchiveAggregateService.senderRollups / totalSizeBytes (Part G9): SQL
    // GROUP BY / SUM aggregates over the store, consumed by the cleanup view
    // directly — the page window must not be presented as archive stats.

    // NOTE (Part S): everything below is WINDOW-SCOPED by design — it
    // describes the resident bounded page window (its filter pickers and
    // date-filter defaults), not the whole archive. Archive-wide equivalents
    // live in ArchiveAggregateService.
    var earliestEmailDate: Date? {
        residentEmails.compactMap { isoFormatter.date(from: $0.timestamp) }.min()
    }
    var latestEmailDate: Date? {
        residentEmails.compactMap { isoFormatter.date(from: $0.timestamp) }.max()
    }
    /// The Trash, Archived or neither, as the list's place says (`in:trash`
    /// asks for trashed rows too).
    private func isInListPlace(_ id: UUID, trashRequested: Bool) -> Bool {
        switch reviewStateFilter {
        case .active:
            if review.isTrashed(id) && !trashRequested { return false }
            if review.isArchived(id) { return false }
        case .trashed:
            if !review.isTrashed(id) { return false }
        case .archived:
            if review.isTrashed(id) { return false }
            if !review.isArchived(id) { return false }
        }
        return true
    }

    /// `in:trash` as the last filter pass compiled it.
    private var lastTrashRequested = false

    /// Gate 1 third follow-up 2026-11-18: an email moved to the Trash stays
    /// resident, hidden by the list's filter, until the next page; From
    /// (Senders) and To (Recipients) leave it out at once, as the counts do.
    private var residentEmailsInPlace: [MBOXParser.RawEmail] {
        residentEmails.filter { isInListPlace($0.id, trashRequested: lastTrashRequested) }
    }
    var allFromEmails: [String] {
        Array(Set(residentEmailsInPlace.compactMap { $0.headers["From"] })).sorted()
    }
    var allToEmails: [String] {
        Array(Set(residentEmailsInPlace.compactMap { $0.headers["To"] })).sorted()
    }
    var allSubjects: [String] {
        Array(Set(residentEmails.compactMap { $0.headers["Subject"] })).sorted()
    }
    var allDomains: [String] {
        let domains = residentEmails.flatMap { $0.domains }
        return Array(Set(domains)).sorted()
    }
    var allTags: [String] {
        Array(Set(residentEmailsInPlace.flatMap { $0.tags })).sorted()
    }
    /// LIST-01 (owner report 2026-11-20): the first and last date of the whole
    /// list — what the query lists in the store, the same rows the header
    /// counts — not of the loaded page window (which showed "29 Jan 2002 – 29
    /// Dec 2005" over 56,699 emails reaching back to 1980). With an in-window
    /// refinement the visible rows are the list, so their own span is used.
    var filteredDateRange: (Date?, Date?) {
        if visibleEmails.count == residentEmails.count {
            return (queryDateSpan.first, queryDateSpan.last)
        }
        let dates = visibleEmails.compactMap { isoFormatter.date(from: $0.timestamp) }
        return (dates.min(), dates.max())
    }

    /// LIST-01: the store's date span for the current paged query.
    @Published private(set) var queryDateSpan: (first: Date?, last: Date?) = (nil, nil)

    private func refreshQueryDateSpan(_ query: EmailQuery, revision: UInt64) async {
        let span = (try? await archive.dateSpan(query: query)) ?? (nil, nil)
        let attachments = try? await archive.attachmentTotal(query: query)
        guard revision == windowRevision else { return }
        queryDateSpan = span
        queryAttachmentTotal = attachments ?? nil
    }

    /// WIN-03: attachments over the whole list (nil while unknown).
    @Published private(set) var queryAttachmentTotal: Int?
    /// WIN-04: an in-window refinement (quick chips, pinned, AI or evidence-tag
    /// filters) narrows only the loaded emails; the header then says so.
    var isNarrowedWithinLoaded: Bool { !visibleIsWholeWindow }
    var loadedEmailCount: Int { residentEmails.count }

    /// For sidebar: returns senders sorted by their email count descending
    /// (store aggregate).
    var sortedSendersByReplyCount: [(email: String, count: Int)] {
        Self.rankedSenders(replyCountPerSender)
    }

    /// Busiest first; equal counts by name, so the order does not change
    /// between refreshes (it followed the dictionary's order).
    static func rankedSenders(_ counts: [String: Int]) -> [(email: String, count: Int)] {
        counts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value) }
    }

    /// Maximum reply count for sidebar Stepper upper bound.
    var maxReplyCount: Int {
        replyCountPerSender.values.max() ?? 0
    }
}
