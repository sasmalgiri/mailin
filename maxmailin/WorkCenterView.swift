@testable import ArchiveCore
//
//  WorkCenterView.swift
//  maxmailin
//
//  The daily front door, SAP-style: three tabs. MY WORK — everything
//  waiting on you, prioritized (privilege gaps first). INTAKE REGISTER —
//  every movement into the archive, MB51-style, with counts and
//  fingerprints. JOBS — the background workers made visible, with a
//  Run Now. All read-only assembly of records the app already keeps.
//

import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

struct WorkCenterView: View {
    var onOpenDestination: ((HubDestination) -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var runner = DerivedAIAnalysisJob.shared.runner
    @ObservedObject private var watchManager = WatchFolderManager.shared
    @State private var items: [WorkCenterModel.WorkItem] = []
    @State private var intakeRows: [SQLiteEmailStore.IntakeRow] = []
    @State private var migratedCount = 0
    @State private var coverage: (analyzed: Int, total: Int) = (0, 0)
    @State private var documents: [SQLiteEmailStore.IssuedDocument] = []
    // §3-H1: page through every document with the total shown (3.0 engine).
    @Environment(ModuleRegistry.self) private var v3Modules: ModuleRegistry?
    @State private var documentTotal: Int?
    @State private var proveResult: String?
    private var pagedLists: Bool { v3Modules?.isOn(.v3PagedLists) ?? false }
    @State private var docSearch = ""
    @State private var docDateFilterOn = false
    @State private var docFrom = Date()
    @State private var docTo = Date()
    @State private var openRuns: [SQLiteEmailStore.StoredInstance] = []
    @State private var personaTemplates: [WorkflowDefinition] = []
    @State private var runnerDef: WorkflowDefinition? = nil
    @State private var resumeWF: String? = nil
    @State private var startVariant: SQLiteEmailStore.StoredVariant? = nil
    @State private var variantsByDef: [String: [SQLiteEmailStore.StoredVariant]] = [:]
    @State private var expandedDoc: String? = nil
    @State private var docNotes: [SQLiteEmailStore.DocNote] = []
    @State private var docPayload: String? = nil
    @State private var docPayloadType: String = "text/markdown"
    @State private var showFullWork = false
    @State private var csvSaved = false
    @State private var docExportError: String? = nil
    @State private var docViewMode = 0   // 0 = Table, 1 = Readable text
    @State private var reportType = "RPT"
    @State private var reportResult: CrossDocumentReport.Result? = nil
    @State private var buildingReport = false
    /// The RPT number the current table was saved as (nil = preview only).
    @State private var postedReport: String? = nil
    @State private var postedReportBuiltAt = Date()
    @State private var postedReportSeal: String? = nil
    @State private var reportNotice: String? = nil
    @State private var reportError: String? = nil
    @State private var newNote = ""
    @State private var reverseCandidate: SQLiteEmailStore.IssuedDocument? = nil
    @AppStorage("selectedPersona") private var personaRaw = "general"
    @State private var isLoading = true
    @State private var topSuggestion: NextBestAction.Suggestion? = nil
    @State private var selectedTab = 0
    /// When set, the selected tab is a place Back / Forward remembers for
    /// this page (the Professional page passes `.professional`).
    var historyPage: AppModule? = nil
    @AppStorage(DigestScheduler.enabledKey) private var digestEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                    Label("Work Center", systemImage: "tray.full.fill")
                        .font(Typography.title2)
                    Text("Your work, the archive's movements, and the background jobs — one place, updated live")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }
                Spacer()
                HelpDot(text: "My Work lists everything waiting on you, most urgent first — click an item to jump to its tool. Intake Register is the archive's movement log: every file that ever entered, with counts and fingerprints. Jobs shows the background workers and lets you kick the AI analysis manually.")
                Button { if let onClose { onClose() } else { dismiss() } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close work center")
            }
            .padding(Spacing.medium)
            Divider()

            if let s = topSuggestion { suggestionBanner(s) }

            TabView(selection: $selectedTab) {
                workflowsTab
                    .tabItem { Label("Workflows", systemImage: "flowchart") }
                    .tag(0)
                myWorkTab
                    .tabItem { Label("My Work", systemImage: "checklist") }
                    .tag(1)
                intakeTab
                    .tabItem { Label("Intake Register", systemImage: "square.and.arrow.down.on.square") }
                    .tag(2)
                jobsTab
                    .tabItem { Label("Jobs", systemImage: "gearshape.arrow.triangle.2.circlepath") }
                    .tag(3)
                documentsTab
                    .tabItem { Label("Documents", systemImage: "number.square") }
                    .tag(4)
                reportsTab
                    .tabItem { Label("Reports", systemImage: "tablecells") }
                    .tag(5)
            }
            .accessibilityLabel(String(localized: "Work center"))
            .navigationSection(historyPage, current: String(selectedTab)) { section in
                if let section, let tab = Int(section) { selectedTab = tab }
            }
            .padding(.top, Spacing.xxSmall)
        }
        .toolWindowFrame()
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .parsingFinished)) { _ in
            Task { await reload() }
        }
    }

    // MARK: Next best action (discoverability)

    private func suggestionBanner(_ s: NextBestAction.Suggestion) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Image(systemName: s.icon)
                .foregroundColor(AppColors.primary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Spacing.xxSmall) {
                    Text("Suggested next")
                        .font(Typography.caption2).fontWeight(.semibold)
                        .foregroundColor(AppColors.primary)
                    Text("·").foregroundColor(AppColors.secondary)
                    Text(s.title).font(Typography.callout).fontWeight(.semibold)
                }
                Text(s.rationale)
                    .font(Typography.caption1).foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(s.cta) {
                if s.opensWorkflows {
                    selectedTab = 0
                } else if let hub = s.hub {
                    onOpenDestination?(hub)
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .help("Do this next — it's one step away")
        }
        .padding(Spacing.small)
        .background(AppColors.primary.opacity(0.07))
        .cornerRadius(CornerRadius.small)
        .padding(.horizontal, Spacing.medium)
        .padding(.top, Spacing.xSmall)
    }

    // MARK: My Work

    private var myWorkTab: some View {
        Group {
            if isLoading {
                ProgressView("Collecting your work…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                VStack(spacing: Spacing.small) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.largeTitle).foregroundColor(.readableGreen)
                    Text("All clear — nothing is waiting on you.")
                        .font(Typography.callout)
                        .foregroundColor(AppColors.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    Button {
                        if let destination = item.destination {
                            onOpenDestination?(destination)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: Spacing.small) {
                            Image(systemName: item.icon)
                                .foregroundColor(item.severity == .critical ? .red :
                                                 item.severity == .action ? AppColors.primary : AppColors.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(Typography.callout)
                                    .fontWeight(.semibold)
                                Text(item.detail)
                                    .font(Typography.caption1)
                                    .foregroundColor(AppColors.secondary)
                            }
                            Spacer()
                            if item.destination != nil {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(AppColors.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.destination != nil ? String(localized: "Open the tool for this item") : String(localized: "Background progress — no action needed"))
                }
            }
        }
    }

    // MARK: Intake Register

    private var intakeTab: some View {
        List {
            if migratedCount > 0 {
                Section {
                    HStack {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.readableOrange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Migration from v1")
                                .font(Typography.callout).fontWeight(.semibold)
                            Text("\(migratedCount) email(s) carried over without source identity — their provenance predates this register.")
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                        }
                    }
                }
            }
            Section {
                if intakeRows.isEmpty {
                    Text("No source files recorded yet — every future import appears here with its counts and fingerprint.")
                        .foregroundColor(AppColors.secondary)
                }
                ForEach(intakeRows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Image(systemName: "doc.fill")
                                .foregroundColor(AppColors.primary)
                            Text(row.filename)
                                .font(Typography.callout).fontWeight(.semibold)
                            Text(DocumentNumberFormat.sourceAlias(row.sourceID))
                                .font(Typography.monoSmall)
                                .foregroundColor(AppColors.secondary)
                            Text(row.kind.uppercased())
                                .font(Typography.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(AppColors.primary.opacity(0.1))
                                .clipShape(Capsule())
                            Spacer()
                            Text(row.importedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                        }
                        HStack(spacing: Spacing.small) {
                            Text("\(row.storedCount) stored")
                            if row.duplicateCount > 0 {
                                Text("\(row.duplicateCount) duplicate\(row.duplicateCount == 1 ? "" : "s") skipped")
                                    .foregroundColor(.readableOrange)
                            }
                            Text(ByteCountFormatter.string(fromByteCount: Int64(row.byteSize), countStyle: .file))
                            Text("SHA \(row.sha256.prefix(12))…")
                                .font(Typography.monoSmall)
                                .textSelection(.enabled)
                            Spacer()
                        }
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                        .padding(.leading, 26)
                    }
                    .help("This file's movement record: what it delivered, what was skipped as duplicate, and its content fingerprint for provenance")
                }
            } header: {
                Text("\(intakeRows.count) source file(s) — newest first")
                .listSectionAccessibility(Text("\(intakeRows.count) source file(s) — newest first"))
            } footer: {
                Text("The register answers the auditor's first question: what entered this archive, when, and from where. Fingerprints let anyone verify a source file hasn't changed.")
                    .font(Typography.caption2)
                .listSectionAccessibility(Text("The register answers the auditor's first question: what entered this archive, when, and from where. Fingerprints let anyone verify a source file hasn't changed."), isHeader: false)
            }
        }
    }

    // MARK: Jobs

    private var jobsTab: some View {
        List {
            Section {
                jobRow(
                    icon: "sparkles", title: String(localized: "AI analysis"),
                    status: analysisStatus,
                    detail: coverage.total > 0
                        ? "\(coverage.analyzed) of \(coverage.total) emails analyzed — powers the AI chips, priority and phishing signals."
                        : "Runs after imports; nothing to analyze yet.",
                    action: ("Run Now", { DerivedAIAnalysisJob.shared.kickIfNeeded() }))
                jobRow(
                    icon: watchManager.isWatching ? "eye.fill" : "eye.slash",
                    title: String(localized: "Watch folder"),
                    status: watchManager.isWatching ? "Watching" : String(localized: "Off"),
                    detail: watchManager.isWatching
                        ? "Auto-importing new .eml/.mbox files into the triage queue."
                        : "Configure it in Phishing Triage to auto-import reported emails.",
                    action: nil)
                jobRow(
                    icon: "newspaper", title: String(localized: "Weekly digest"),
                    status: digestEnabled ? "Scheduled" : String(localized: "Off"),
                    detail: digestEnabled
                        ? "Summarizes saved-search activity once a week."
                        : "Enable in Settings ▸ Notifications for a weekly saved-search summary.",
                    action: nil)
            } header: { Text("Background jobs").listSectionAccessibility(Text("Background jobs")) }
        }
    }

    private var analysisStatus: String {
        switch runner.state {
        case .running: return runner.total > 0 ? "Running \(runner.processed)/\(runner.total)" : "Running"
        case .completed: return coverage.total > 0 && coverage.analyzed >= coverage.total ? "Complete" : "Idle"
        case .failed: return String(localized: "Failed — Run Now retries")
        case .cancelled: return String(localized: "Cancelled")
        case .idle: return coverage.total > 0 && coverage.analyzed >= coverage.total ? "Complete" : "Idle"
        }
    }

    private func jobRow(icon: String, title: String, status: String, detail: String,
                        action: (String, () -> Void)?) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Image(systemName: icon)
                .foregroundColor(AppColors.primary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(title).font(Typography.callout).fontWeight(.semibold)
                    Text(status)
                        .font(Typography.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background((status.hasPrefix("Complete") || status == "Watching" || status == "Scheduled" ? Color.green : status.hasPrefix("Running") ? Color.blue : Color.gray).opacity(0.15))
                        .clipShape(Capsule())
                }
                Text(detail)
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
            }
            Spacer()
            if let action {
                Button(action.0, action: action.1)
                    .controlSize(.small)
                    .help("Start this job immediately instead of waiting for the next automatic run")
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Workflows

    /// macOS: open the run in its own window (reads the resumeWF / startVariant
    /// just set by the caller). iOS: fall back to the sheet via runnerDef.
    private func launchRunner(_ def: WorkflowDefinition) {
        let opened = WorkflowWindow.open(
            definition: def, resumeWF: resumeWF, startVariant: startVariant,
            onOpenDestination: { onOpenDestination?($0) },
            onClose: { Task { await reload() } })
        if !opened { runnerDef = def }
    }

    private var workflowsTab: some View {
        List {
            Section {
                if personaTemplates.isEmpty {
                    Text("No workflow templates for this persona.")
                        .foregroundColor(AppColors.secondary)
                }
                ForEach(personaTemplates) { def in
                    Button {
                        resumeWF = nil
                        startVariant = nil
                        launchRunner(def)
                    } label: {
                        HStack {
                            Image(systemName: "flowchart").foregroundColor(AppColors.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(def.name).font(Typography.callout).fontWeight(.semibold)
                                Text(WorkflowCatalog.purpose(for: def.defID))
                                    .font(Typography.caption1).foregroundColor(AppColors.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(def.operations.map(\.title).joined(separator: " → "))
                                    .font(Typography.caption2).foregroundColor(AppColors.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundColor(AppColors.primary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Start a new run of this workflow — it gets its own WF number")

                    ForEach(variantsByDef[def.defID] ?? []) { variant in
                        Button {
                            resumeWF = nil
                            startVariant = variant
                            launchRunner(def)
                        } label: {
                            Label("Variant: \(variant.name)", systemImage: "square.stack.3d.up")
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                                .padding(.leading, Spacing.medium)
                        }
                        .buttonStyle(.plain)
                        .help("Start a run pre-filled from this saved variant")
                    }
                }
            } header: {
                Text("Start a workflow")
                .listSectionAccessibility(Text("Start a workflow"))
            } footer: {
                Text("A workflow is a saved recipe for a job. Running one creates a numbered record (WF-…) you confirm step by step; each step posts the document it produces.")
                    .font(Typography.caption2)
                .listSectionAccessibility(Text("A workflow is a saved recipe for a job. Running one creates a numbered record (WF-…) you confirm step by step; each step posts the document it produces."), isHeader: false)
            }

            Section {
                if openRuns.isEmpty {
                    Text("No runs in progress.").foregroundColor(AppColors.secondary)
                }
                ForEach(openRuns) { inst in
                    Button {
                        if let def = WorkflowCatalog.all.first(where: { $0.defID == inst.defID }) {
                            resumeWF = inst.wfNumber
                            startVariant = nil
                            launchRunner(def)
                        }
                    } label: {
                        HStack {
                            Text(inst.wfNumber).font(Typography.monoSmall).fontWeight(.semibold)
                            Text(inst.title).font(Typography.caption1).lineLimit(1)
                            Spacer()
                            Text(inst.status).font(Typography.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.blue.opacity(0.12)).clipShape(Capsule())
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Resume this run where you left off")
                }
            } header: { Text("Resume open runs").listSectionAccessibility(Text("Resume open runs")) }
        }
        .sheet(item: $runnerDef) { def in
            WorkflowRunnerView(definition: def, resumeWF: resumeWF, startVariant: startVariant,
                               onOpenDestination: { dest in
                                   runnerDef = nil
                                   onOpenDestination?(dest)
                               },
                               onClose: { runnerDef = nil; Task { await reload() } })
        }
    }

    // MARK: Documents

    /// Documents after applying the optional date-range filter (inclusive).
    private var visibleDocuments: [SQLiteEmailStore.IssuedDocument] {
        guard docDateFilterOn else { return documents }
        let cal = Calendar.current
        let start = cal.startOfDay(for: docFrom)
        let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: docTo)) ?? docTo
        return documents.filter { $0.createdAt >= start && $0.createdAt < end }
    }

    private var documentsTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xxSmall) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(AppColors.secondary)
                TextField("Search by number, client/matter, job comment, or any entered value — e.g. WF-2026 or a case name", text: $docSearch)
                    .textFieldStyle(.plain)
                    .onChange(of: docSearch) { _, _ in
                        Task { await reloadDocuments() }
                    }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, 6)
            .adaptiveGlass(in: RoundedRectangle(cornerRadius: CornerRadius.small))
            .padding(Spacing.small)

            HStack(spacing: Spacing.xSmall) {
                Toggle(isOn: $docDateFilterOn) {
                    Label("Date range", systemImage: "calendar")
                        .font(Typography.caption1)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Show only documents created between two dates.")
                if docDateFilterOn {
                    DatePicker("", selection: $docFrom, displayedComponents: .date)
                        .labelsHidden().controlSize(.small)
                    Text("→").foregroundColor(AppColors.secondary)
                    DatePicker("", selection: $docTo, displayedComponents: .date)
                        .labelsHidden().controlSize(.small)
                }
                Spacer()
                Text("\(visibleDocuments.count) shown")
                    .font(Typography.caption2).foregroundColor(AppColors.secondary)
            }
            .padding(.horizontal, Spacing.small)
            .padding(.bottom, Spacing.xSmall)

            List {
                if visibleDocuments.isEmpty {
                    Text(docSearch.isEmpty && !docDateFilterOn
                         ? "No documents posted yet — every completed import, verdict, export, report, story version and cleanup posts one automatically."
                         : "No document matches the current search / date range.")
                        .foregroundColor(AppColors.secondary)
                }
                ForEach(visibleDocuments) { doc in
                    HStack(alignment: .top, spacing: Spacing.small) {
                        Image(systemName: DocumentType(rawValue: doc.type)?.icon ?? "doc")
                            .foregroundColor(AppColors.primary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(doc.number)
                                    .font(Typography.monoBody)
                                    .fontWeight(.semibold)
                                    .textSelection(.enabled)
                                Text(DocumentType(rawValue: doc.type)?.displayName ?? doc.type)
                                    .font(Typography.caption2)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(AppColors.primary.opacity(0.1))
                                    .clipShape(Capsule())
                                Spacer()
                                Text(doc.createdAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(Typography.caption1)
                                    .foregroundColor(AppColors.secondary)
                            }
                            Text(doc.summary)
                                .font(Typography.caption1)
                                .foregroundColor(AppColors.secondary)
                                .textSelection(.enabled)
                            if !doc.refs.isEmpty {
                                Text(doc.refs)
                                    .font(Typography.monoSmall)
                                    .foregroundColor(AppColors.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .help("Quote this number anywhere — the record behind it is always one lookup away")
                    .contentShape(Rectangle())
                    .accessibleTap { Task { await toggleDocDetail(doc.number) } }

                    if expandedDoc == doc.number {
                        documentDetail(doc)
                    }
                }
                if pagedLists, let documentTotal, documents.count < documentTotal {
                    Button(String(localized: "Load more (\(documents.count) of \(documentTotal))")) {
                        Task { await loadMoreDocuments() }
                    }
                    .onAppear { Task { await loadMoreDocuments() } }
                }
            }
        }
    }

    @MainActor
    private func loadMoreDocuments() async {
        let needle = docSearch.trimmingCharacters(in: .whitespaces)
        let store = SQLiteEmailStore.shared
        let next = needle.isEmpty
            ? (try? await store.recentDocuments(limit: 200, offset: documents.count)) ?? []
            : (try? await store.lookupDocuments(matching: needle, limit: 200, offset: documents.count)) ?? []
        let known = Set(documents.map(\.number))
        documents += next.filter { !known.contains($0.number) }
    }

    @ViewBuilder
    private func documentDetail(_ doc: SQLiteEmailStore.IssuedDocument) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            if !doc.createdBy.isEmpty {
                Text("By \(doc.createdBy)").font(Typography.caption2).foregroundColor(AppColors.secondary)
            }
            if let rev = doc.reversedBy {
                Label("Reversed by \(rev)", systemImage: "arrow.uturn.backward")
                    .font(Typography.caption2).foregroundColor(.readableOrange)
            }
            if let orig = doc.reverses {
                Label("Reverses \(orig)", systemImage: "arrow.uturn.backward")
                    .font(Typography.caption2).foregroundColor(.readableOrange)
            }
            if !docNotes.isEmpty {
                ForEach(docNotes) { note in
                    HStack(alignment: .top, spacing: 4) {
                        Image(systemName: "note.text").font(.caption2).foregroundColor(AppColors.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(note.note).font(Typography.caption2)
                            Text("\(note.createdBy.isEmpty ? "" : note.createdBy + " · ")\(note.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(Typography.caption2).foregroundColor(AppColors.secondary)
                        }
                    }
                }
            }
            if let payload = docPayload, payload.contains("Email-set fingerprint"), payload.contains("Scope query (JSON)") {
                // §3-E1: re-run the job's scope and compare the email set.
                Button {
                    Task { @MainActor in
                        proveResult = String(localized: "Re-running the scope…")
                        proveResult = await ScopeJob.prove(documentPayload: payload)
                    }
                } label: {
                    Label(String(localized: "Re-run and prove"), systemImage: "checkmark.seal")
                        .font(Typography.caption1)
                }
                .controlSize(.small)
                .help("Runs the same scope again and checks it yields exactly the same emails")
                if let proveResult {
                    Text(proveResult).font(Typography.caption2).foregroundColor(AppColors.secondary)
                }
            }
            if let payload = docPayload, !payload.isEmpty {
                Button {
                    showFullWork = true
                } label: {
                    Label("Open — view the full saved work", systemImage: "doc.text.magnifyingglass")
                        .font(Typography.caption1)
                }
                .controlSize(.small)
                .help("Opens the complete record of what was done — every field, step, and result.")
            }
            HStack(spacing: Spacing.xSmall) {
                TextField("Add a note…", text: $newNote)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await addNote(doc.number) } }
                Button("Add") { Task { await addNote(doc.number) } }
                    .controlSize(.small).disabled(newNote.trimmingCharacters(in: .whitespaces).isEmpty)
                if doc.reversedBy == nil && doc.reverses == nil {
                    Button("Reverse…") { reverseCandidate = doc }
                        .controlSize(.small).tint(.orange)
                        .help("Post a reversal (storno) — the correction model; the record is never edited in place")
                }
            }
        }
        .padding(.leading, 26)
        .padding(.vertical, 2)
        .sheet(isPresented: $showFullWork) {
            fullWorkSheet(doc)
        }
        // A reversal is permanent (it cannot itself be reversed), so it is
        // confirmed first rather than posted on a single click.
        .confirmationDialog(
            "Reverse \(reverseCandidate?.number ?? "")?",
            isPresented: Binding(get: { reverseCandidate?.number == doc.number },
                                 set: { if !$0 { reverseCandidate = nil } }),
            titleVisibility: .visible
        ) {
            Button("Post Reversal", role: .destructive) {
                if let target = reverseCandidate { Task { await reverse(target) } }
                reverseCandidate = nil
            }
            Button("Cancel", role: .cancel) { reverseCandidate = nil }
        } message: {
            Text("This posts a permanent reversal document referencing \(doc.number) and records it in the audit trail. The original stays on record; the reversal cannot be undone.")
        }
    }

    private func fullWorkSheet(_ doc: SQLiteEmailStore.IssuedDocument) -> some View {
        let table = DocumentTable.parse(contentType: docPayloadType, body: docPayload ?? "")
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(doc.number).font(Typography.monoBody).fontWeight(.bold)
                    Text(doc.summary).font(Typography.caption1).foregroundColor(AppColors.secondary).lineLimit(2)
                }
                Spacer()
                if !table.isEmpty {
                    Text("\(table.rowCount) fields")
                        .font(Typography.caption2).foregroundColor(AppColors.secondary)
                    Button { PlatformClipboard.copyString(table.csv()) } label: {
                        Label("Copy CSV", systemImage: "tablecells")
                    }
                    .controlSize(.small)
                    .help("Copy every field as CSV — paste into Excel/Numbers")
                    #if os(macOS)
                    Button { exportCSV(table, number: doc.number) } label: {
                        Label(csvSaved ? String(localized: "Saved") : String(localized: "Export CSV…"), systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small).disabled(csvSaved)
                    #endif
                }
            }
            .padding(Spacing.medium)
            if let docExportError {
                Label(docExportError, systemImage: "exclamationmark.triangle.fill")
                    .font(Typography.caption1).foregroundColor(.readableOrange)
                    .padding(.horizontal, Spacing.medium)
            }
            Picker("", selection: $docViewMode) {
                Text("Table").tag(0)
                Text("Readable").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
            .padding(.horizontal, Spacing.medium)
            .padding(.bottom, Spacing.xSmall)
            Divider()
            ScrollView {
                if docViewMode == 1 {
                    Text(readableText())
                        .font(Typography.monoSmall)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.medium)
                } else if table.isEmpty {
                    Text("No structured data recorded for this document.")
                        .foregroundColor(AppColors.secondary)
                        .padding(Spacing.medium)
                } else {
                    VStack(alignment: .leading, spacing: Spacing.medium) {
                        ForEach(Array(table.sections.enumerated()), id: \.offset) { _, section in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(section.name)
                                    .font(Typography.callout).fontWeight(.semibold)
                                    .foregroundColor(AppColors.primary)
                                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                                    HStack(alignment: .top, spacing: Spacing.small) {
                                        Text(row.key)
                                            .font(Typography.caption1).fontWeight(.medium)
                                            .foregroundColor(AppColors.secondary)
                                            .frame(width: 180, alignment: .leading)
                                        Text(row.value)
                                            .font(Typography.caption1)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.vertical, 1)
                                    Divider().opacity(0.3)
                                }
                            }
                        }
                    }
                    .padding(Spacing.medium)
                }
            }
            Divider()
            HStack { Spacer(); Button("Done") { showFullWork = false } }
                .padding(Spacing.medium)
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 480)
        #endif
    }

    /// The readable rendering — from the structured fields when the payload is
    /// JSON, otherwise the raw text body as-saved. Both forms kept.
    private func readableText() -> String {
        let body = docPayload ?? ""
        if docPayloadType.contains("json"), let doc = CapturedDocument.from(json: body) {
            return doc.plainText()
        }
        return body.isEmpty ? "No saved work recorded for this document." : body
    }

    #if os(macOS)
    @MainActor
    private func exportCSV(_ table: DocumentTable, number: String) {
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "\(number).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try table.csv().write(to: url, atomically: true, encoding: .utf8)
            csvSaved = true
        } catch {
            docExportError = String(localized: "The CSV couldn't be saved: \(error.localizedDescription)")
        }
    }
    #endif

    @MainActor
    private func toggleDocDetail(_ number: String) async {
        if expandedDoc == number { expandedDoc = nil; return }
        expandedDoc = number
        docNotes = (try? await SQLiteEmailStore.shared.documentNotes(number)) ?? []
        let p = try? await SQLiteEmailStore.shared.documentPayload(number)
        docPayload = p?.body
        docPayloadType = p?.contentType ?? "text/markdown"
        csvSaved = false
        docExportError = nil
        newNote = ""
    }

    @MainActor
    private func addNote(_ number: String) async {
        let text = newNote.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        try? await SQLiteEmailStore.shared.addDocumentNote(number, note: text,
            createdBy: ForensicManager.shared.examinerName)
        newNote = ""
        docNotes = (try? await SQLiteEmailStore.shared.documentNotes(number)) ?? []
    }

    @MainActor
    private func reverse(_ doc: SQLiteEmailStore.IssuedDocument) async {
        _ = try? await SQLiteEmailStore.shared.reverseDocument(
            doc.number, type: doc.type, reason: String(localized: "corrected by examiner"),
            createdBy: ForensicManager.shared.examinerName)
        ForensicManager.shared.logAction("Document reversed: \(doc.number)", detail: doc.summary)
        await reloadDocuments()
    }

    /// §3-H2: every open / released run, not only the latest 200. nil = the
    /// paged read failed: the fallback is recorded and the previous list is
    /// used (§3-M3) — a failure used to leave a silently partial list.
    @MainActor
    private func allRuns() async -> [SQLiteEmailStore.StoredInstance]? {
        var all: [SQLiteEmailStore.StoredInstance] = []
        let store = SQLiteEmailStore.shared
        do {
            for status in ["open", "released"] {
                var offset = 0
                while true {
                    let page = try await store.instances(status: status, limit: 500, offset: offset)
                    all += page
                    if page.count < 500 { break }
                    offset += page.count
                }
            }
            return all
        } catch {
            if !(error is CancellationError) { _ = EngineGuard.fellBack(.v3PagedLists, error: error) }
            return nil
        }
    }

    @MainActor
    private func reloadDocuments() async {
        let needle = docSearch.trimmingCharacters(in: .whitespaces)
        if pagedLists {
            documentTotal = try? await SQLiteEmailStore.shared.documentCount(matching: needle)
        }
        if needle.isEmpty {
            documents = (try? await SQLiteEmailStore.shared.recentDocuments()) ?? []
        } else {
            documents = (try? await SQLiteEmailStore.shared.lookupDocuments(matching: needle)) ?? []
        }
    }

    // MARK: Reports (cross-document custom reports)

    private var reportTypeOptions: [(String, String)] {
        [("WF", "Workflows"), ("IMP", "Import"), ("VRD", "Triage Verdict"),
         ("EXP", "Export"), ("RPT", "Report"), ("STY", "Story Version"),
         ("CLN", "Cleanup"), ("HLD", "Legal Hold"), ("TML", "Timeline"),
         ("DSR", "Subject Response"), ("HNT", "Threat Hunt"), ("MAP", "Entity Map")]
    }
    private func reportTypeName(_ t: String) -> String {
        reportTypeOptions.first { $0.0 == t }?.1 ?? t
    }

    private var reportsTab: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            HStack(spacing: Spacing.small) {
                Text("Document type").font(Typography.caption1).foregroundColor(AppColors.secondary)
                Picker("", selection: $reportType) {
                    ForEach(reportTypeOptions, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().frame(maxWidth: 220)
                Button { Task { await buildReport() } } label: {
                    Label(buildingReport ? String(localized: "Building…") : String(localized: "Build report"), systemImage: "wand.and.stars")
                }
                .controlSize(.small)
                .disabled(buildingReport || reportResult?.isEmpty != false || postedReport != nil)
                .help("Save this table as a numbered, sealed Report (RPT) — it appears in Documents and can be exported as PDF.")
                Spacer()
                if let r = reportResult, !r.isEmpty {
                    Text("\(r.rows.count) rows").font(Typography.caption2).foregroundColor(AppColors.secondary)
                    Button { PlatformClipboard.copyString(CrossDocumentReport.csv(r)) } label: {
                        Label("Copy CSV", systemImage: "doc.on.doc")
                    }.controlSize(.small)
                    #if os(macOS)
                    Button { exportReportCSV(r) } label: {
                        Label("Export CSV…", systemImage: "square.and.arrow.down")
                    }.controlSize(.small)
                    #endif
                }
            }
            .padding(.horizontal, Spacing.small).padding(.top, Spacing.small)
            Text("Every \(reportTypeName(reportType)) document in one table — one row per document, a column for every field. Build report saves it as a numbered, sealed Report with a summary, exportable as PDF or CSV.")
                .font(Typography.caption2).foregroundColor(AppColors.secondary)
                .padding(.horizontal, Spacing.small)
            if let number = postedReport, let r = reportResult {
                HStack(spacing: Spacing.small) {
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.readableGreen)
                    Text("Saved as \(number) — sealed, in Documents")
                        .font(Typography.caption1).fontWeight(.semibold)
                    Button("Show in Documents") { Task { await showInDocuments(number) } }
                        .controlSize(.small)
                    #if os(macOS)
                    Button { exportReportPDF(r, number: number) } label: {
                        Label("Export PDF…", systemImage: "doc.richtext")
                    }.controlSize(.small)
                    #endif
                }
                .padding(.horizontal, Spacing.small)
            }
            if let reportNotice {
                Text(reportNotice).font(Typography.caption2).foregroundColor(AppColors.secondary)
                    .padding(.horizontal, Spacing.small)
            }
            if let reportError {
                Label(reportError, systemImage: "exclamationmark.triangle.fill")
                    .font(Typography.caption1).foregroundColor(.readableOrange)
                    .padding(.horizontal, Spacing.small)
            }
            Divider()
            if let r = reportResult {
                if r.isEmpty {
                    Text("No \(reportTypeName(reportType)) documents yet.")
                        .foregroundColor(AppColors.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Grid(alignment: .leading, horizontalSpacing: Spacing.medium, verticalSpacing: 4) {
                            GridRow {
                                ForEach(Array(r.columns.enumerated()), id: \.offset) { _, col in
                                    Text(col).font(Typography.caption2).fontWeight(.bold)
                                        .foregroundColor(AppColors.primary)
                                }
                            }
                            Divider()
                            ForEach(Array(r.rows.enumerated()), id: \.offset) { _, row in
                                GridRow {
                                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                        Text(cell).font(Typography.caption2)
                                            .textSelection(.enabled).lineLimit(2)
                                    }
                                }
                            }
                        }
                        .padding(Spacing.small)
                    }
                }
            } else {
                VStack(spacing: Spacing.small) {
                    ProgressView()
                    Text("Collecting \(reportTypeName(reportType)) documents…")
                        .font(Typography.caption1).foregroundColor(AppColors.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            }
        }
        // The table is a live preview: rebuilt on open and whenever the type
        // changes, so it never shows one type's rows under another's name.
        .task(id: reportType) { await refreshReportPreview() }
    }

    /// Reads every document of the chosen type (no cap) into the table.
    /// Nothing is saved — that is what Build report does.
    @MainActor
    private func refreshReportPreview() async {
        reportResult = nil
        postedReport = nil
        postedReportSeal = nil
        reportNotice = nil
        reportError = nil
        let store = SQLiteEmailStore.shared
        let matching: [SQLiteEmailStore.IssuedDocument]
        do {
            matching = try await store.documents(ofType: reportType)
        } catch {
            reportError = String(localized: "Couldn't read the documents: \(error.localizedDescription)")
            reportResult = CrossDocumentReport.Result(columns: [], rows: [])
            return
        }
        var rows: [(number: String, date: Date, table: DocumentTable)] = []
        var unreadable = 0
        var skippedReports = 0
        for d in matching {
            if Task.isCancelled { return }
            let p: (contentType: String, body: String)?
            do { p = try await store.documentPayload(d.number) } catch { p = nil; unreadable += 1 }
            let table = DocumentTable.parse(contentType: p?.contentType ?? "text/markdown",
                                            body: p?.body ?? d.summary)
            // Earlier cross-document reports would explode into a column per
            // field of every document they cover.
            if CrossDocumentReport.isCrossDocumentReport(table) { skippedReports += 1; continue }
            rows.append((d.number, d.createdAt, table))
        }
        var notes: [String] = []
        if skippedReports > 0 {
            notes.append(String(localized: "\(skippedReports) earlier cross-document reports are not included as rows."))
        }
        if unreadable > 0 {
            notes.append(String(localized: "\(unreadable) documents' saved data couldn't be read — their rows show the summary only."))
        }
        reportNotice = notes.isEmpty ? nil : notes.joined(separator: " ")
        reportResult = CrossDocumentReport.build(rows)
    }

    /// Build report: re-reads the documents (so the report is current), then
    /// posts the table as a sealed RPT document — header, summary counts and
    /// one section per source document — echoed to the audit trail.
    @MainActor
    private func buildReport() async {
        buildingReport = true
        defer { buildingReport = false }
        await refreshReportPreview()
        guard let r = reportResult, !r.isEmpty else { return }
        let typeName = reportTypeName(reportType)
        let who = ForensicManager.shared.examinerName
        let builtAt = Date()
        let doc = CrossDocumentReport.capturedDocument(r, typeName: typeName, builtBy: who, builtAt: builtAt)
        guard let number = await DocumentRegistry.captureStructured(
            .report, summary: CrossDocumentReport.summaryLine(r, typeName: typeName),
            document: doc, refs: r.rows.compactMap(\.first).joined(separator: ", ")) else {
            reportError = String(localized: "The report couldn't be saved — no document number was issued. Try again.")
            return
        }
        postedReport = number
        postedReportBuiltAt = builtAt
        // Read back what was stored: proves the payload landed and gives the
        // seal digest to print on the PDF.
        if let p = try? await SQLiteEmailStore.shared.documentPayload(number),
           let saved = CapturedDocument.from(json: p.body) {
            postedReportSeal = saved.sections
                .first { $0.name == DocumentRegistry.receiptSectionName }?
                .fields.first { $0.key == "SHA-256" }?.value
        } else {
            reportError = String(localized: "\(number) was issued but its contents couldn't be read back. Open it in Documents to check.")
        }
        await reloadDocuments()
    }

    @MainActor
    private func showInDocuments(_ number: String) async {
        docDateFilterOn = false
        docSearch = number
        selectedTab = 4
        await reloadDocuments()
        if expandedDoc != number { await toggleDocDetail(number) }
    }

    #if os(macOS)
    @MainActor
    private func exportReportCSV(_ r: CrossDocumentReport.Result) {
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "\(postedReport ?? "\(reportType)_report").csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = CrossDocumentReport.csv(r)
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            // Round-trip check: a CSV counts as exported only if it reads back identical.
            guard try String(contentsOf: url, encoding: .utf8) == csv else {
                throw CocoaError(.fileWriteUnknown)
            }
            reportError = nil
            reportNotice = String(localized: "CSV saved — \(r.rows.count) rows, \(r.columns.count) columns.")
        } catch {
            reportError = String(localized: "The CSV couldn't be saved: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func exportReportPDF(_ r: CrossDocumentReport.Result, number: String) {
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "\(number).pdf"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let who = ForensicManager.shared.examinerName
        let lines = CrossDocumentReport.pdfLines(
            r, number: number, typeName: reportTypeName(reportType), builtBy: who,
            builtAt: postedReportBuiltAt, sealSHA256: postedReportSeal)
        do {
            let out = try BatesPDFRenderer.renderVerified(
                lines: lines, metadata: .init(batesNumber: number, examiner: who), to: url)
            ForensicManager.shared.logAction("Report PDF exported: \(number)",
                                             detail: "\(out.pages) pages · SHA-256 \(out.sha256Hex)")
            reportError = nil
            reportNotice = String(localized: "PDF saved — \(out.pages) pages.")
        } catch {
            reportError = String(localized: "The PDF couldn't be saved: \(error.localizedDescription)")
        }
    }
    #endif

    // MARK: data

    @MainActor
    private func reload() async {
        let store = SQLiteEmailStore.shared
        coverage = (try? await store.derivedAnalysisCoverage()) ?? (0, 0)
        intakeRows = (try? await store.intakeRegister()) ?? []
        migratedCount = (try? await store.migratedRowCount()) ?? 0
        await reloadDocuments()
        await WorkflowService.seedBuiltins()
        personaTemplates = WorkflowCatalog.templates(for: personaRaw)
        if personaTemplates.isEmpty { personaTemplates = WorkflowCatalog.all }
        if pagedLists, let all = await allRuns() {
            openRuns = all
        } else {
            openRuns = ((try? await store.instances(status: "open")) ?? [])
                + ((try? await store.instances(status: "released")) ?? [])
        }
        var vmap: [String: [SQLiteEmailStore.StoredVariant]] = [:]
        for def in personaTemplates {
            vmap[def.defID] = (try? await store.variants(defID: def.defID)) ?? []
        }
        variantsByDef = vmap

        var inputs = WorkCenterModel.Inputs()
        inputs.triagePending = (try? await ArchiveDataService.shared.count(
            query: TriageQueueService.pendingQuery)) ?? 0
        let batches = ReviewBatchManager.shared.batches
        inputs.reviewPending = batches.reduce(0) { $0 + $1.pendingCount }
        inputs.batchCount = batches.count
        let privileged = ForensicManager.shared.evidenceTags.filter { $0.value == .privileged }.map(\.key)
        let annotated = Set(ForensicManager.shared.annotations.keys)
        inputs.privilegeGaps = privileged.filter { !annotated.contains($0) }.count
        inputs.watchFolderActive = watchManager.importLog.isEmpty && !watchManager.isWatching
            ? nil : watchManager.isWatching
        inputs.analysisAnalyzed = coverage.analyzed
        inputs.analysisTotal = coverage.total
        inputs.digestEnabled = digestEnabled
        items = WorkCenterModel.items(inputs)

        // Next best action (discoverability): the single most valuable step
        // the persona hasn't taken yet — kept one tap away.
        let archiveTotal = (try? await ArchiveDataService.shared.count()) ?? 0
        let personaDefIDs = Set(personaTemplates.map(\.defID))
        let confirmedRuns = (try? await store.instances(status: "confirmed")) ?? []
        let startedPersona = (openRuns + confirmedRuns).contains { personaDefIDs.contains($0.defID) }
        let dupeCount = ((try? await store.exactMessageIDDuplicateIDs())?.count) ?? 0
        var nba = NextBestAction.State()
        nba.persona = personaRaw
        nba.archiveEmpty = archiveTotal == 0
        nba.startedPersonaWorkflow = startedPersona
        nba.watchFolderOff = !watchManager.isWatching
        nba.privilegeGaps = inputs.privilegeGaps
        nba.duplicateCount = dupeCount
        topSuggestion = NextBestAction.suggestions(nba).first

        isLoading = false
    }
}
