@testable import ArchiveCore
//
//  AuditTrailView.swift
//  maxmailin
//
//  The tamper-evident case record, made workable: live chain-integrity
//  badge, search across actions/details/examiners, one-click kind chips
//  with counts, a date scope, and a day-grouped timeline with per-kind
//  icons and expandable hash details. Daily Report and Export stay one
//  click away. Replaces the old flat AuditTrailSheet.
//

import SwiftUI

// MARK: - Pure filtering (unit-tested)

enum AuditTrailFilter {

    enum DateScope: String, CaseIterable {
        case today = "Today"
        case week = "7 Days"
        case all = "All"
    }

    /// The kind is the first clause of the action ("Triage verdict: …" →
    /// "Triage verdict") — the same grouping the daily report uses.
    static func kind(of action: String) -> String {
        action.components(separatedBy: ":").first?
            .trimmingCharacters(in: .whitespaces) ?? action
    }

    static func matches(action: String, detail: String, examiner: String,
                        timestamp: Date, search: String, kind: String?,
                        scope: DateScope, now: Date = Date(),
                        calendar: Calendar = .current) -> Bool {
        switch scope {
        case .today:
            guard calendar.isDate(timestamp, inSameDayAs: now) else { return false }
        case .week:
            guard let cutoff = calendar.date(byAdding: .day, value: -7, to: now),
                  timestamp >= cutoff else { return false }
        case .all:
            break
        }
        if let kind, Self.kind(of: action) != kind { return false }
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return true }
        return action.localizedCaseInsensitiveContains(needle)
            || detail.localizedCaseInsensitiveContains(needle)
            || examiner.localizedCaseInsensitiveContains(needle)
    }

    static func icon(forKind kind: String) -> String {
        let lower = kind.lowercased()
        if lower.contains("import") || lower.contains("intake") { return "square.and.arrow.down" }
        if lower.contains("export") || lower.contains("report") { return "square.and.arrow.up" }
        if lower.contains("verdict") || lower.contains("tag") { return "tag" }
        if lower.contains("verif") || lower.contains("hash") || lower.contains("integrity") { return "checkmark.seal" }
        if lower.contains("hold") || lower.contains("custod") { return "lock.shield" }
        if lower.contains("annotat") || lower.contains("note") { return "note.text" }
        if lower.contains("delete") || lower.contains("remove") || lower.contains("clear") { return "trash" }
        return "doc.text"
    }
}

// MARK: - View

struct AuditTrailView: View {
    @ObservedObject var forensicManager: ForensicManager
    @ObservedObject var storeManager: StoreManager
    var onExport: () -> Void
    /// Enterprise B-3: machine-readable export for a SIEM / records system.
    var onExportJSON: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selectedKind: String? = nil
    @State private var scope: AuditTrailFilter.DateScope = .all
    @State private var chainStatus: ForensicManager.IntegrityStatus = .unknown
    @State private var isGeneratingDailyReport = false
    @State private var dailyReportNote: String? = nil
    @State private var expandedEntryID: UUID? = nil
    /// Review C15: what the store returned for the current filter (the whole
    /// log, paged) — never the 500-entry memory window.
    @State private var visible: [ForensicManager.AuditEntry] = []
    @State private var matchCount = 0
    @State private var total = 0
    @State private var kindCounts: [AuditKindCount] = []
    @State private var nextBeforeSeq: Int? = nil
    @State private var loaded = false
    @State private var loadError: String? = nil
    @State private var loadingMore = false

    /// Entries shown below Professional; every entry is kept (listed in Settings ▸ Health ▸ Limits).
    static let freeViewLimit = 10
    /// Rows read per page for Professional; "Show older entries" reads the next page.
    static let pageSize = 500

    private var pageLimit: Int { storeManager.isProfessional ? Self.pageSize : Self.freeViewLimit }

    /// Reloads when the filter, the plan or the log changes.
    private var queryKey: String {
        "\(search)\u{1}\(selectedKind ?? "")\u{1}\(scope.rawValue)\u{1}\(forensicManager.auditTotalCount)\u{1}\(storeManager.isProfessional)"
    }

    /// Day-grouped, newest day first (entries within a day newest first).
    private var dayGroups: [(day: String, entries: [ForensicManager.AuditEntry])] {
        let fmt = DateFormatter()
        fmt.dateStyle = .full
        var order: [String] = []
        var groups: [String: [ForensicManager.AuditEntry]] = [:]
        for entry in visible {
            let key = fmt.string(from: entry.timestamp)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        return order.map { (day: $0, entries: groups[$0] ?? []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            filterBar
            Divider()
            if let loadError {
                errorState(loadError)
            } else if !loaded {
                ProgressView(String(localized: "Reading the audit log…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if total == 0 {
                emptyState
            } else if visible.isEmpty {
                noMatchState
            } else {
                timeline
            }
        }
        .toolWindowFrame()
        .task { await verifyChain() }
        .task(id: queryKey) { await reload() }
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            HStack {
                VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                    Label("Audit Trail", systemImage: "clock.badge.checkmark")
                        .font(Typography.title2)
                    Text("\(total) recorded action(s) — every entry's hash links to the one before it, so tampering shows")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }
                Spacer()
                chainBadge
                HelpDot(text: "This is the case's tamper-evident history: imports, verdicts, tags, exports and verifications, hash-chained in order. Search or click a category chip to narrow it; click an entry to see its chain hashes. Daily Report copies today's log for the case file.")
                Button {
                    Task { await generateDailyReport() }
                } label: {
                    Label(isGeneratingDailyReport ? String(localized: "Verifying…") : String(localized: "Daily Report"),
                          systemImage: "doc.badge.clock")
                }
                .disabled(isGeneratingDailyReport)
                .help("End-of-day case log: verifies the chain, then copies today's activity report to the clipboard")
                if storeManager.isProfessional {
                    Menu {
                        Button(String(localized: "Readable report (.txt)")) { onExport() }
                        if let onExportJSON {
                            Button(String(localized: "For a SIEM or records system (.jsonl)")) { onExportJSON() }
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .help("Save the complete audit log for the case record")
                } else {
                    Button("Export (Pro)") { storeManager.showPaywall = true }
                        .foregroundColor(.purple)
                }
                Button { if let onClose { onClose() } else { dismiss() } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close audit trail")
            }
            if let note = dailyReportNote {
                Label(note, systemImage: note.contains("WARNING") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(Typography.caption1)
                    .foregroundColor(note.contains("WARNING") ? .red : .readableGreen)
            }
        }
        .padding(Spacing.medium)
    }

    private var chainBadge: some View {
        Group {
            switch chainStatus {
            case .verified:
                Label("Chain verified", systemImage: "checkmark.shield.fill")
                    .foregroundColor(.readableGreen)
            case .tampered:
                Label("TAMPERED", systemImage: "exclamationmark.shield.fill")
                    .foregroundColor(.red)
            case .noData:
                Label("Empty", systemImage: "shield")
                    .foregroundColor(AppColors.secondary)
            case .unknown:
                Label("Checking…", systemImage: "shield")
                    .foregroundColor(AppColors.secondary)
            }
        }
        .font(Typography.caption1)
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 4)
        .background((chainStatus == .verified ? Color.green : chainStatus == .unknown || chainStatus == .noData ? Color.gray : Color.red).opacity(0.12))
        .clipShape(Capsule())
        .help("Live integrity check: every entry's hash is recomputed and compared against the chain. Green means the log is exactly as written.")
    }

    // MARK: filters

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            HStack(spacing: Spacing.small) {
                HStack(spacing: Spacing.xxSmall) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(AppColors.secondary)
                    TextField("Search actions, details, examiners…", text: $search)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, Spacing.xSmall)
                .padding(.vertical, 5)
                .adaptiveGlass(in: RoundedRectangle(cornerRadius: CornerRadius.small))
                .frame(maxWidth: 340)

                Picker("", selection: $scope) {
                    ForEach(AuditTrailFilter.DateScope.allCases, id: \.self) { s in
                        Text(LocalizedStringKey(s.rawValue)).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
                .help("Limit the timeline to today, the last 7 days, or everything")
                Spacer()
                if selectedKind != nil || !search.isEmpty || scope != .all {
                    Button("Clear") {
                        search = ""; selectedKind = nil; scope = .all
                    }
                    .controlSize(.small)
                    .help("Show the full trail again")
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.xxSmall) {
                    ForEach(kindCounts, id: \.kind) { entry in
                        Button {
                            selectedKind = selectedKind == entry.kind ? nil : entry.kind
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: AuditTrailFilter.icon(forKind: entry.kind))
                                    .font(.caption2)
                                Text(entry.kind)
                                Text("\(entry.count)").fontWeight(.semibold)
                            }
                            .font(Typography.caption2)
                            .padding(.horizontal, Spacing.xSmall)
                            .padding(.vertical, 3)
                            .background(selectedKind == entry.kind ? AppColors.primary : AppColors.primary.opacity(0.08))
                            .foregroundColor(selectedKind == entry.kind ? .white : AppColors.primary)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Show only \(entry.kind) entries")
                        .accessibilityAddTraits(selectedKind == entry.kind ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.xSmall)
    }

    // MARK: timeline

    private var timeline: some View {
        List {
            ForEach(dayGroups, id: \.day) { group in
                Section(group.day) {
                    ForEach(group.entries) { entry in
                        entryRow(entry)
                    }
                }
            }
            if !storeManager.isProfessional && matchCount > Self.freeViewLimit {
                Section {
                    Button {
                        storeManager.showPaywall = true
                    } label: {
                        Label("\(matchCount - Self.freeViewLimit) more entries — unlock the full trail with Pro",
                              systemImage: "crown.fill")
                            .foregroundColor(.purple)
                    }
                }
            } else if storeManager.isProfessional, nextBeforeSeq != nil {
                Section {
                    Button {
                        Task { await loadMore() }
                    } label: {
                        Label(String(localized: "Show older entries (\(visible.count) of \(matchCount) shown)"),
                              systemImage: "arrow.down.circle")
                    }
                    .disabled(loadingMore)
                    .accessibilityIdentifier("audit.loadMore")
                }
            }
        }
    }

    private func entryRow(_ entry: ForensicManager.AuditEntry) -> some View {
        let kind = AuditTrailFilter.kind(of: entry.action)
        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            HStack(alignment: .top, spacing: Spacing.small) {
                Image(systemName: AuditTrailFilter.icon(forKind: kind))
                    .foregroundColor(AppColors.primary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.action)
                        .font(Typography.callout)
                        .fontWeight(.semibold)
                    if !entry.detail.isEmpty {
                        Text(entry.detail)
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.secondary)
                            .lineLimit(expandedEntryID == entry.id ? nil : 2)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                    Text("#\(entry.sequence) · \(entry.examiner)")
                        .font(Typography.caption2)
                        .foregroundColor(AppColors.secondary)
                }
            }
            if expandedEntryID == entry.id {
                VStack(alignment: .leading, spacing: 2) {
                    IdentifierText(String(localized: "Entry hash  \(entry.entryHash)"))
                    IdentifierText(String(localized: "Links to    \(entry.previousHash)"))
                }
                .font(Typography.monoSmall)
                .foregroundColor(AppColors.secondary)
                .textSelection(.enabled)
                .padding(.leading, 32)
            }
        }
        .contentShape(Rectangle())
        .accessibleTap {
            withAnimation(AnimationTiming.normal) {
                expandedEntryID = expandedEntryID == entry.id ? nil : entry.id
            }
        }
        .help("Click to show this entry's chain hashes — the fingerprint that makes tampering visible")
    }

    private var emptyState: some View {
        VStack(spacing: Spacing.medium) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 40))
                .foregroundColor(AppColors.secondary)
            Text("No audit entries yet")
                .font(Typography.headline)
                .foregroundColor(AppColors.secondary)
            Text("Actions like importing files, tagging evidence, issuing triage verdicts and verifying hashes are recorded here automatically.")
                .font(Typography.caption1)
                .foregroundColor(AppColors.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var noMatchState: some View {
        VStack(spacing: Spacing.small) {
            Spacer()
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.largeTitle)
                .foregroundColor(AppColors.secondary)
            Text("No entries match — clear the search, chip, or date scope.")
                .font(Typography.callout)
                .foregroundColor(AppColors.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: Spacing.small) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.readableOrange)
            Text(String(localized: "The audit log could not be read: \(message)"))
                .font(Typography.callout)
                .foregroundColor(AppColors.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "Try Again")) { Task { await reload() } }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: actions

    @MainActor
    private func reload() async {
        do {
            let page = try await forensicManager.auditTrailPage(search: search, kind: selectedKind, scope: scope, limit: pageLimit)
            guard !Task.isCancelled else { return }
            visible = page.entries
            matchCount = page.matchCount
            total = page.total
            kindCounts = page.kindCounts
            nextBeforeSeq = page.nextBeforeSeq
            loadError = nil
            loaded = true
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }

    @MainActor
    private func loadMore() async {
        guard let before = nextBeforeSeq, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page = try await forensicManager.auditTrailPage(search: search, kind: selectedKind, scope: scope,
                                                                beforeSeq: before, limit: Self.pageSize)
            visible += page.entries
            matchCount = page.matchCount
            total = page.total
            nextBeforeSeq = page.nextBeforeSeq
        } catch {
            loadError = error.localizedDescription
        }
    }

    @MainActor
    private func verifyChain() async {
        chainStatus = await forensicManager.verifyAuditLogIntegrityStreamed()
    }

    @MainActor
    private func generateDailyReport() async {
        isGeneratingDailyReport = true
        defer { isGeneratingDailyReport = false }
        let status = await forensicManager.verifyAuditLogIntegrityStreamed()
        chainStatus = status
        let chainOK: Bool?
        switch status {
        case .verified: chainOK = true
        case .tampered: chainOK = false
        case .unknown, .noData: chainOK = nil
        }
        // C15: today's entries from the whole log (paged), not the memory window;
        // read before anything is numbered, so a failed read numbers nothing.
        var today: [ForensicManager.AuditEntry] = []
        var before: Int? = nil
        do {
            repeat {
                let page = try await forensicManager.auditTrailPage(search: "", kind: nil, scope: .today,
                                                                    beforeSeq: before, limit: Self.pageSize)
                today += page.entries
                before = page.nextBeforeSeq
            } while before != nil
        } catch {
            dailyReportNote = String(localized: "The audit log could not be read: \(error.localizedDescription)")
            return
        }
        var inputs = CaseActivityReportBuilder.Inputs()
        inputs.documentNumber = await DocumentRegistry.post(
            .report, summary: "Daily activity report — case \(forensicManager.caseNumber.isEmpty ? "(none)" : forensicManager.caseNumber)")
        inputs.caseNumber = forensicManager.caseNumber
        inputs.examiner = forensicManager.examinerName
        inputs.day = Date()
        inputs.auditEntries = today.reversed().map {
            ($0.timestamp, $0.sequence, $0.action, $0.detail, $0.examiner)
        }
        inputs.chainVerified = chainOK
        let report = CaseActivityReportBuilder.build(inputs)
        // The numbered RPT document carries the report itself, so opening
        // it in Documents reproduces it (it used to be an empty record).
        var saved = false
        if let number = inputs.documentNumber {
            saved = (try? await SQLiteEmailStore.shared.attachDocumentPayload(number, body: report)) != nil
        }
        PlatformClipboard.copyString(report)
        forensicManager.logAction(
            "Daily activity report generated",
            detail: "Chain \(chainOK == true ? "verified" : chainOK == false ? String(localized: "FAILED verification") : "not verifiable"); report \(saved ? "saved as \(inputs.documentNumber ?? "") and " : "")copied to clipboard")
        let where_ = saved ? String(localized: "Saved as \(inputs.documentNumber ?? "") and copied") : String(localized: "Report copied (it could not be saved to Documents)")
        dailyReportNote = chainOK == false
            ? "\(where_) — WARNING: the audit chain FAILED verification."
            : "\(where_) — paste it into the case file."
    }
}
