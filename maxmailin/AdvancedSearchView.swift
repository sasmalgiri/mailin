@testable import ArchiveCore
//
//  AdvancedSearchView.swift
//  maxmailin
//
//  Five jobs FIND-04 (plan §5.3.3): the visual Advanced Search builder.
//  Three groups — Match all, Match any, Exclude — each a list of conditions
//  (field, how it matches, value) and attachment conditions (type, name and
//  text that must hold for ONE attachment). Empty rows have no effect; an
//  invalid value is shown in place and blocks Apply rather than running a
//  different query. The summary beneath is the same model that will run.
//  Cancel leaves the applied search untouched; the scope (sidebar folder,
//  source, date range) is shown and is not part of the groups.
//

import SwiftUI

struct AdvancedSearchView: View {
    /// The search currently applied; the builder starts from it.
    let applied: SearchSpec?
    /// What the sidebar and date scope currently limit the list to.
    let scopeDescription: String
    let onApply: (SearchSpec?) -> Void
    let onCancel: () -> Void

    @State private var spec: SearchSpec
    /// V4-08: connected accounts (id, name). The account / source / server
    /// conditions are offered only when the archive holds connected mail.
    @State private var connectedAccounts: [ConnectedAccountChoice] = []

    init(applied: SearchSpec?, scopeDescription: String, onApply: @escaping (SearchSpec?) -> Void, onCancel: @escaping () -> Void) {
        self.applied = applied
        self.scopeDescription = scopeDescription
        self.onApply = onApply
        self.onCancel = onCancel
        _spec = State(initialValue: Self.normalized(applied))
    }

    /// The builder's form of a spec: always the three groups in a fixed order,
    /// so the structure is visible. Adds only empty groups (no effect), so the
    /// spec that runs is the one that was applied (SEARCH-02 round-trip).
    static func normalized(_ applied: SearchSpec?) -> SearchSpec {
        var start = applied ?? SearchSpec()
        for kind in SearchGroup.Kind.allCases where !start.groups.contains(where: { $0.kind == kind }) {
            start.groups.append(SearchGroup(kind))
        }
        start.groups.sort { SearchGroup.Kind.allCases.firstIndex(of: $0.kind)! < SearchGroup.Kind.allCases.firstIndex(of: $1.kind)! }
        return start
    }

    private var problems: [SearchSpec.Problem] { spec.problems() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Advanced Search", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.headline)
                Spacer()
                Button { onCancel() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Close without changing the search"))
            }
            Label(String(localized: "Searching in: \(scopeDescription)"), systemImage: "scope")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("advancedSearch.scope")

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(spec.groups.indices, id: \.self) { g in
                        groupSection(g)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 460)

            Divider()
            Text(SearchSpecDescriber.summary(spec))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("advancedSearch.summary")
            ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                Label(SearchSpecDescriber.problemText(problem), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Clear conditions") { spec = SearchSpec(groups: SearchGroup.Kind.allCases.map { SearchGroup($0) }) }
                    .buttonStyle(.bordered)
                    .help("Removes every condition; the scope on the left stays")
                Spacer()
                Button("Cancel") { onCancel() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Apply") { onApply(spec.isEmpty ? nil : spec) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!problems.isEmpty)
                    .accessibilityIdentifier("advancedSearch.apply")
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 620)
        #endif
        .task { await loadConnectedAccounts() }
    }

    // MARK: Groups

    private func groupSection(_ g: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(groupTitle(spec.groups[g].kind))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    Button(String(localized: "Add condition")) {
                        spec.groups[g].conditions.append(SearchCondition(.anyText, .allWords, ""))
                    }
                    Button(String(localized: "Add attachment condition")) {
                        spec.groups[g].attachmentGroups.append(AttachmentConditionGroup())
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(String(localized: "Add to \(groupTitle(spec.groups[g].kind))"))
                .accessibilityIdentifier("advancedSearch.add.\(spec.groups[g].kind.rawValue)")
            }
            if spec.groups[g].isEmpty {
                Text(groupHint(spec.groups[g].kind))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            ForEach(spec.groups[g].conditions.indices, id: \.self) { c in
                conditionRow(g, c)
            }
            ForEach(spec.groups[g].attachmentGroups.indices, id: \.self) { a in
                attachmentRow(g, a)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private func groupTitle(_ kind: SearchGroup.Kind) -> String {
        switch kind {
        case .all: return String(localized: "Match all of these")
        case .any: return String(localized: "Match any of these")
        case .exclude: return String(localized: "Exclude messages matching any of these")
        }
    }

    private func groupHint(_ kind: SearchGroup.Kind) -> String {
        switch kind {
        case .all: return String(localized: "Every condition here must hold. Empty: no effect.")
        case .any: return String(localized: "At least one condition here must hold. Empty: no effect.")
        case .exclude: return String(localized: "Messages matching any condition here are left out. Where the text is not indexed yet, they are counted as “may still match”. Empty: no effect.")
        }
    }

    // MARK: Rows

    private static let builderFields: [SearchCondition.Field] = [
        .anyText, .subject, .body, .sender, .recipient, .recipientTo, .recipientCc, .recipientBcc,
        .attachmentName, .hasAttachments, .dateOnOrAfter, .dateOnOrBefore, .tag, .messageType,
    ]
    /// V4-08: offered when connected accounts exist.
    private static let connectedFields: [SearchCondition.Field] = [.account, .sourceKind, .captureState]

    private var offeredFields: [SearchCondition.Field] {
        connectedAccounts.isEmpty ? Self.builderFields : Self.builderFields + Self.connectedFields
    }

    private func loadConnectedAccounts() async {
        guard let records = try? await SQLiteEmailStore.shared.connectedAccounts(),
              let searchable = try? await SQLiteEmailStore.shared.searchableConnectedAccounts() else { return }
        let names = Self.accountNames(records)
        // A removed account with no mail left is not offered; two accounts
        // with one address are told apart by provider.
        connectedAccounts = Self.accountChoices(searchable: searchable, names: names)
        // Every account keeps its name in descriptions of saved searches.
        SearchSpecDescriber.accountNames = names
    }

    /// Display name per account id: the address, plus the provider when
    /// another account shares that address.
    static func accountNames(_ records: [ConnectedAccountRecord]) -> [String: String] {
        ConnectedAccountNaming.distinctNames(records.map {
            .init(key: $0.accountID.uuidString, display: $0.displayIdentity, provider: $0.provider)
        })
    }

    static func accountChoices(searchable: [ConnectedAccountRecord], names: [String: String]) -> [ConnectedAccountChoice] {
        searchable.map { ConnectedAccountChoice(id: $0.accountID.uuidString, name: names[$0.accountID.uuidString] ?? $0.displayIdentity) }
    }

    private func matchOptions(for field: SearchCondition.Field) -> [SearchCondition.Match] {
        switch field {
        case .body, .anyText: return [.allWords, .anyWords, .phrase, .contains]
        case .subject: return [.contains, .phrase, .allWords, .anyWords, .equals]
        case .sender, .recipient, .recipientTo, .recipientCc, .recipientBcc: return [.contains, .equals]
        case .attachmentName, .tag: return [.contains]
        default: return [.equals]
        }
    }

    private func conditionRow(_ g: Int, _ c: Int) -> some View {
        let binding = $spec.groups[g].conditions[c]
        return HStack(spacing: 8) {
            Picker("", selection: Binding(
                get: { binding.wrappedValue.field },
                set: { field in
                    binding.wrappedValue.field = field
                    let options = matchOptions(for: field)
                    if !options.contains(binding.wrappedValue.match) { binding.wrappedValue.match = options[0] }
                    if field == .hasAttachments { binding.wrappedValue.value = "yes" }
                    if field == .sourceKind { binding.wrappedValue.value = "connected" }
                    if field == .captureState { binding.wrappedValue.value = "removedOnServer" }
                    if field == .account { binding.wrappedValue.value = connectedAccounts.first?.id ?? "" }
                    if field == .dateOnOrAfter || field == .dateOnOrBefore {
                        binding.wrappedValue.timeZone = TimeZone.current.identifier
                        if SearchSpec.parseDay(binding.wrappedValue.value, timeZone: nil) == nil { binding.wrappedValue.value = Self.dayString(Date()) }
                    }
                })) {
                ForEach(offeredFields, id: \.self) { field in
                    Text(SearchSpecDescriber.fieldName(field)).tag(field)
                }
            }
            .labelsHidden()
            .frame(width: 190)

            let field = binding.wrappedValue.field
            switch field {
            case .hasAttachments:
                Picker("", selection: binding.value) {
                    Text("Yes").tag("yes")
                    Text("No").tag("no")
                }
                .labelsHidden()
                .frame(width: 100)
            case .dateOnOrAfter, .dateOnOrBefore:
                DatePicker("", selection: Binding(
                    get: { SearchSpec.parseDay(binding.wrappedValue.value, timeZone: binding.wrappedValue.timeZone)?.start ?? Date() },
                    set: { binding.wrappedValue.value = Self.dayString($0, zone: binding.wrappedValue.timeZone) }),
                    displayedComponents: .date)
                    .labelsHidden()
                Text(binding.wrappedValue.timeZone ?? TimeZone.current.identifier)
                    .font(.caption2).foregroundStyle(.secondary)
            case .messageType:
                Picker("", selection: binding.value) {
                    Text("Sent").tag("sent")
                    Text("Received").tag("received")
                }
                .labelsHidden()
                .frame(width: 120)
            case .sourceKind, .captureState:
                Picker("", selection: binding.value) {
                    ForEach(field == .sourceKind ? SearchCondition.sourceKindValues : SearchCondition.captureStateValues, id: \.self) {
                        Text(SearchSpecDescriber.valueName(field, $0)).tag($0)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            case .account:
                Picker("", selection: binding.value) {
                    ForEach(connectedAccounts, id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 220)
            default:
                let options = matchOptions(for: field)
                if options.count > 1 {
                    Picker("", selection: binding.match) {
                        ForEach(options, id: \.self) { Text(SearchSpecDescriber.matchName($0)).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }
                TextField(String(localized: "value"), text: binding.value)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("advancedSearch.condition.value")
            }
            Button { spec.groups[g].conditions.remove(at: c) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Remove this condition"))
        }
    }

    private static let typeChoices: [(label: String, value: String)] = [
        (String(localized: "any type"), ""), ("PDF", "PDF"), (String(localized: "Images"), "Images"),
        (String(localized: "Office documents"), "Office documents"), (String(localized: "Text"), "Text"),
        (String(localized: "Archives"), "Archives"), ("DOCX", "docx"), ("XLSX", "xlsx"), ("PPTX", "pptx"),
    ]

    private func attachmentRow(_ g: Int, _ a: Int) -> some View {
        let binding = $spec.groups[g].attachmentGroups[a]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(String(localized: "One attachment"), systemImage: "paperclip")
                    .font(.caption.weight(.medium))
                Picker("", selection: Binding(get: { binding.wrappedValue.type ?? "" }, set: { binding.wrappedValue.type = $0.isEmpty ? nil : $0 })) {
                    ForEach(Self.typeChoices, id: \.value) { Text($0.label).tag($0.value) }
                }
                .labelsHidden()
                .frame(width: 170)
                TextField(String(localized: "name contains"), text: Binding(get: { binding.wrappedValue.nameContains ?? "" }, set: { binding.wrappedValue.nameContains = $0 }))
                    .textFieldStyle(.roundedBorder)
                Spacer()
                Button { spec.groups[g].attachmentGroups.remove(at: a) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Remove this attachment condition"))
            }
            HStack(spacing: 8) {
                Text(String(localized: "its text"))
                    .font(.caption).foregroundStyle(.secondary)
                Picker("", selection: binding.contentMatch) {
                    ForEach([SearchCondition.Match.phrase, .allWords, .anyWords, .contains], id: \.self) { Text(SearchSpecDescriber.matchName($0)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
                TextField(String(localized: "words or phrase inside the file"), text: Binding(get: { binding.wrappedValue.content ?? "" }, set: { binding.wrappedValue.content = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("advancedSearch.attachment.content")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
    }

    static func dayString(_ date: Date, zone: String? = nil) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone.flatMap(TimeZone.init(identifier:)) ?? .current
        f.dateFormat = SearchSpec.dateFormat
        return f.string(from: date)
    }
}

// MARK: - Applied filters

/// Five jobs FIND-04: the applied search as removable chips, grouped so a
/// row of chips never hides whether conditions are all / any / excluded,
/// with the scope shown apart and the "may still match" count.
struct ActiveFiltersBar: View {
    let spec: SearchSpec
    let scopeDescription: String
    let unresolved: Int
    let onChange: (SearchSpec?) -> Void
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(scopeDescription, systemImage: "scope")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "Scope: \(scopeDescription)"))
                Spacer()
                Button(String(localized: "Edit…")) { onEdit() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                Button(String(localized: "Clear filters")) { onChange(nil) }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Removes the conditions; the selected folder, source and date range stay")
                    .accessibilityIdentifier("activeFilters.clear")
            }
            ForEach(spec.indexedLiveGroups, id: \.index) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(SearchSpecDescriber.groupLabel(item.group.kind) + ":")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(item.group.kind == .exclude ? .readableOrange : .secondary)
                    ChipFlowLayout(spacing: 6) {
                        ForEach(Array(item.group.conditions.enumerated()), id: \.offset) { c in
                            if !c.element.isEmpty {
                                chip(SearchSpecDescriber.chip(c.element)) {
                                    onChange(nonEmpty(spec.removingCondition(group: item.index, condition: c.offset)))
                                }
                            }
                        }
                        ForEach(Array(item.group.attachmentGroups.enumerated()), id: \.offset) { a in
                            if !a.element.isEmpty {
                                chip(SearchSpecDescriber.chip(a.element)) {
                                    onChange(nonEmpty(spec.removingAttachmentGroup(group: item.index, attachment: a.offset)))
                                }
                            }
                        }
                    }
                }
            }
            if unresolved > 0 {
                Label(String(localized: "\(unresolved) more may still match — their text is not indexed yet"), systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.readableOrange)
                    .accessibilityIdentifier("activeFilters.unresolved")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeFilters")
    }

    private func nonEmpty(_ spec: SearchSpec) -> SearchSpec? { spec.isEmpty ? nil : spec }

    /// Chips wrap to the next line. (Other screens keep their own private
    /// flow layouts; this one is the chips'.)
    struct ChipFlowLayout: Layout {
        var spacing: CGFloat = 6

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = proposal.width ?? 600
            var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
            for view in subviews {
                let size = view.sizeThatFits(.unspecified)
                if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
                x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
            return CGSize(width: width, height: y + rowHeight)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
            for view in subviews {
                let size = view.sizeThatFits(.unspecified)
                if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
                view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
        }
    }

    private func chip(_ text: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1)
            Button(action: remove) { Image(systemName: "xmark.circle.fill").font(.caption2) }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Remove \(text)"))
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
    }
}


/// V4-08: one connected account offered by the builder's account condition.
struct ConnectedAccountChoice: Hashable, Identifiable {
    let id: String
    let name: String
}

// MARK: - WORD-01: the main list's search options

/// WORD-01 (owner 2026-11-21: "put an option of whole-word search … where is
/// our advance search?"). The main email list had no Advanced Search — only the
/// three-pane shell did. These sit in its search bar: "Whole words" (off by
/// default) and the same Advanced Search builder. Shown while the search model
/// answers the box (`searchQueryModel`); the previous search has neither.
struct ListSearchOptions: View {
    @ObservedObject var model: ParsedEmailListViewModel
    @Environment(ModuleRegistry.self) private var modules: ModuleRegistry?

    var body: some View {
        if modules?.isOn(.searchQueryModel) ?? true, !model.isNaturalLanguageMode {
            HStack(spacing: 6) {
                Toggle(isOn: $model.wholeWordSearch) {
                    Text("Whole words")
                        .font(.caption2)
                }
                .toggleStyle(.button)
                .controlSize(.mini)
                .help("Match whole words only: “merger” does not find “mergers”. Off: the last word also matches longer words that start with it.")
                .accessibilityIdentifier("list.search.wholeWords")

                Button { model.showAdvancedSearch = true } label: {
                    #if os(macOS)
                    // Named, not an icon alone: the owner could not find it.
                    Label("Advanced Search", systemImage: "text.magnifyingglass")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                    #else
                    Image(systemName: "text.magnifyingglass")
                    #endif
                }
                .foregroundStyle(model.advancedSpec?.isEmpty == false ? AppColors.primary : AppColors.secondary)
                .buttonStyle(.plain)
                .help("Build a search from conditions: all / any / exclude, dates, attachments")
                .accessibilityLabel(String(localized: "Advanced Search"))
                .accessibilityIdentifier("list.search.advanced")
            }
        }
    }
}

/// WORD-01: the applied Advanced Search under the main list's search bar —
/// the conditions as chips, Edit and Clear — and the builder sheet.
struct ListAppliedAdvancedSearch: View {
    @ObservedObject var model: ParsedEmailListViewModel
    @Environment(AppStateManager.self) private var appState

    private var scopeDescription: String {
        ArchiveThreePaneView.describeScope(title: String(localized: "This list, with its filters and dates"), dateScope: .all,
                                           accessLimit: model.accessLimitedTotal != nil ? StoreManager.freeEmailLimit : nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let spec = model.advancedSpec, !spec.isEmpty {
                ActiveFiltersBar(spec: spec, scopeDescription: scopeDescription, unresolved: model.advancedUnresolved,
                                 onChange: { model.advancedSpec = $0 },
                                 onEdit: { model.showAdvancedSearch = true })
            }
        }
        .sheet(isPresented: $model.showAdvancedSearch) {
            AdvancedSearchView(applied: model.advancedSpec, scopeDescription: scopeDescription,
                               onApply: { newSpec in model.advancedSpec = newSpec; model.showAdvancedSearch = false },
                               onCancel: { model.showAdvancedSearch = false })
        }
        // Edit ▸ Advanced Search… (⌥⇧⌘F) and ⌘K reach this list's builder.
        .onChange(of: appState.triggerAdvancedSearch, initial: true) { _, requested in
            guard requested else { return }
            appState.triggerAdvancedSearch = false
            model.showAdvancedSearch = true
        }
    }
}

// MARK: - WORD-04: the search box's operators, shown on request

/// WORD-04 (owner 2026-11-21): the box understands operators, but they were
/// only in a hover tooltip. A "?" beside the box lists them with examples.
/// The operators themselves stay as typed (English, OR / NOT in capitals).
struct SearchOperatorsHelpButton: View {
    @State private var showing = false

    private static let rows: [(example: String, meaning: LocalizedStringKey)] = [
        ("from:anna", "From this sender"),
        ("to:anna", "To this recipient"),
        ("subject:invoice", "In the subject"),
        ("\"exact phrase\"", "These words, in this order"),
        ("budget OR forecast", "Either word"),
        ("NOT draft   -draft", "Leave these out"),
        ("has:attachment", "Has attachments"),
        ("in:attachments budget", "Inside attachments"),
        ("after:2024-01-01 before:2024-02-01", "From a day / before a day"),
        ("/inv[0-9]+/", "A pattern (regular expression)"),
    ]

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(AppColors.secondary)
        }
        .buttonStyle(.plain)
        .help("Search operators")
        .accessibilityLabel(String(localized: "Search operators"))
        .accessibilityIdentifier("list.search.operators")
        // Below the box: above it, the list ran off the top of an iPhone screen.
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Search operators")
                    .font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(Self.rows, id: \.example) { row in
                        GridRow {
                            Text(verbatim: row.example)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Text(row.meaning)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Type them as shown: OR and NOT in capitals. Combine as many as you like.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(minWidth: 320)
            .presentationCompactAdaptation(.popover)
        }
    }
}

