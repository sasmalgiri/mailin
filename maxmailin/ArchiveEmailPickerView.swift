@testable import ArchiveCore
//
//  ArchiveEmailPickerView.swift
//  maxmailin
//
//  A small, reusable multi-select picker over the archive: search, tick the
//  emails you want, and hand them back. Used by the workflow runner to attach
//  the actual emails a step refers to (the "pivotal events", the custodian's
//  messages, the DSAR hits) without leaving the job. Reads lightweight
//  summaries via ArchiveDataService — no bodies loaded, fully on-device.
//

import SwiftUI

struct ArchiveEmailPickerView: View {
    /// Called with the chosen emails when the user taps Add.
    var onDone: ([EmailSummary]) -> Void
    var onCancel: () -> Void = {}
    /// The heading and hint (the workflow runner's by default; the mail
    /// composer passes its own).
    var title = String(localized: "Add emails from your archive")
    var hint = String(localized: "Search, tick the messages you want, then Add them to this step.")

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var results: [EmailSummary] = []
    @State private var selected: Set<EmailID> = []
    @State private var isLoading = false
    @State private var total = 0
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var nextCursor: EmailPageCursor?
    /// Owner report 2026-11-20 ("what does Show more mean, is it working?"):
    /// the next page loads by itself as the list nears its end, one load at a
    /// time; a superseded search's page is dropped; a failed load says so.
    @State private var isLoadingMore = false
    @State private var loadMoreFailed = false
    @State private var queryRevision = 0

    private static let limit = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Typography.title3)
                    Text(hint)
                        .font(Typography.caption1).foregroundColor(AppColors.secondary)
                }
                Spacer()
                Button { onCancel(); dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(AppColors.secondary).imageScale(.large)
                }
                .accessibilityLabel("Cancel")
                .buttonStyle(.plain).help("Cancel")
            }
            .padding(Spacing.medium)

            HStack(spacing: Spacing.xSmall) {
                Image(systemName: "magnifyingglass").foregroundColor(AppColors.secondary)
                TextField("Search subject, sender, or text…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { scheduleSearch(immediate: true) }
                if !selected.isEmpty {
                    Text("\(selected.count) selected").font(Typography.caption2).foregroundColor(AppColors.primary)
                }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.bottom, Spacing.xSmall)
            Divider()

            if isLoading && results.isEmpty {
                Spacer(); HStack { Spacer(); ProgressView(); Spacer() }; Spacer()
            } else if results.isEmpty {
                Spacer()
                VStack(spacing: Spacing.xSmall) {
                    Image(systemName: "tray").font(.largeTitle).foregroundColor(AppColors.secondary)
                    Text(searchText.isEmpty ? "No emails in the archive yet." : "No matches for “\(searchText)”.")
                        .font(Typography.caption1).foregroundColor(AppColors.secondary)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                List {
                  ForEach(results) { row in
                    Button { toggle(row.id) } label: {
                        HStack(alignment: .top, spacing: Spacing.small) {
                            Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selected.contains(row.id) ? AppColors.primary : AppColors.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.subject.isEmpty ? "(no subject)" : row.subject)
                                    .font(Typography.callout).lineLimit(1)
                                HStack(spacing: Spacing.xxSmall) {
                                    Text(row.from).lineLimit(1)
                                    Text("·")
                                    Text(row.date.formatted(date: .abbreviated, time: .shortened))
                                    if row.hasAttachments {
                                        Image(systemName: "paperclip")
                                    }
                                }
                                .font(Typography.caption2).foregroundColor(AppColors.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // Near the end of what is loaded: the next page, by itself.
                    .onAppear {
                        if nextCursor != nil, !loadMoreFailed,
                           let index = results.firstIndex(where: { $0.id == row.id }), index >= results.count - 20 {
                            Task { await loadMore() }
                        }
                    }
                  }
                  // The end of the loaded list: every match can be reached.
                  if nextCursor != nil {
                      HStack(spacing: Spacing.small) {
                          if isLoadingMore {
                              ProgressView().controlSize(.small)
                              Text("Loading more…").font(Typography.caption1).foregroundColor(AppColors.secondary)
                          } else if loadMoreFailed {
                              Text("More messages could not be loaded.").font(Typography.caption1).foregroundColor(.readableOrange)
                              Button(String(localized: "Retry")) { loadMoreFailed = false; Task { await loadMore() } }
                          } else {
                              Button(String(localized: "Load more messages")) { Task { await loadMore() } }
                          }
                          Spacer()
                          Text("Showing \(results.count) of \(total)")
                              .font(Typography.caption2).foregroundColor(AppColors.secondary)
                      }
                      .padding(.vertical, Spacing.xSmall)
                      .accessibilityIdentifier("archivePicker.loadMore")
                  }
                }
            }

            Divider()
            HStack {
                Text(total > 0 ? "Showing \(results.count) of \(total)" : " ")
                    .font(Typography.caption2).foregroundColor(AppColors.secondary)
                Spacer()
                Button("Cancel") { onCancel(); dismiss() }
                Button("Add \(selected.count == 0 ? "" : "\(selected.count) ")email\(selected.count == 1 ? "" : "s")") {
                    let chosen = results.filter { selected.contains($0.id) }
                    onDone(chosen); dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
            }
            .padding(Spacing.medium)
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 460)
        #endif
        .task { await load() }
        .onChange(of: searchText) { _, _ in scheduleSearch(immediate: false) }
    }

    private func toggle(_ id: EmailID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        searchTask = Task {
            if !immediate { try? await Task.sleep(nanoseconds: 300_000_000) }
            if Task.isCancelled { return }
            await load()
        }
    }

    @MainActor
    private func loadMore() async {
        guard let cursor = nextCursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let revision = queryRevision
        let trimmed = searchText.trimmingCharacters(in: .whitespaces)
        let query = EmailQuery(text: trimmed.isEmpty ? nil : trimmed)
        do {
            let page = try await ArchiveDataService.shared.page(query: query, cursor: cursor, limit: Self.limit)
            guard revision == queryRevision else { return }   // the search changed meanwhile
            let known = Set(results.map(\.id))
            results += page.summaries.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            loadMoreFailed = false
        } catch {
            guard revision == queryRevision else { return }
            loadMoreFailed = true
        }
    }

    @MainActor
    private func load() async {
        queryRevision += 1
        loadMoreFailed = false
        isLoading = true
        defer { isLoading = false }
        let trimmed = searchText.trimmingCharacters(in: .whitespaces)
        let query = EmailQuery(text: trimmed.isEmpty ? nil : trimmed)
        let page = try? await ArchiveDataService.shared.page(query: query, cursor: nil, limit: Self.limit)
        results = page?.summaries ?? []
        nextCursor = page?.nextCursor
        total = (try? await ArchiveDataService.shared.count(query: query)) ?? results.count
    }
}
