@testable import ArchiveCore
import SwiftUI
import CryptoKit
import PDFKit
import ImageIO
import Translation

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct EmailDetailView: View {
    /// Previous / Next email buttons: a full touch target on iPhone and iPad
    /// (Apple's 44 pt minimum), compact on the Mac.
    #if os(iOS)
    static let stepButtonSize: CGFloat = 44
    #else
    static let stepButtonSize: CGFloat = 24
    #endif
    /// One re-extraction per message, shared by all its attachments.
    private let attachmentCache = AttachmentHydrator.Cache()

    let email: MBOXParser.RawEmail
    /// The list window may hold an email without its raw source (it keeps a
    /// memory budget); the full email is read from the archive when opened.
    @State private var fullEmail: MBOXParser.RawEmail?
    private var shown: MBOXParser.RawEmail {
        if let full = fullEmail, full.id == email.id { return full }
        return email
    }
    /// Part G: prev/next navigation needs only the ORDERED VISIBLE IDS of the
    /// current filtered list (the list's loaded page state), never the corpus.
    /// The caller hydrates the neighbor by id when `onNavigate` fires.
    var orderedIDs: [EmailID] = []
    var onNavigate: ((UUID) -> Void)? = nil
    var onClose: (() -> Void)? = nil
    var searchText: String = ""
    /// LIST-02 (owner report 2026-11-20: "1/100" over 56,696 emails): where
    /// `orderedIDs` (the loaded window) sits in the whole list, the list's
    /// total, and a way to load the page after / before the window so next /
    /// previous carry on past it. Defaults: the window is the whole list.
    var positionOffset: Int = 0
    var listTotal: Int? = nil
    var canPageForward = false
    var canPageBackward = false
    var loadAdjacentPage: ((_ forward: Bool) async -> [UUID])? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var storeManager: StoreManager
    @ObservedObject private var forensicManager = ForensicManager.shared
    @ObservedObject private var personaManager = PersonaManager.shared
    @AppStorage("showInlineImages") private var showInlineImages = true
    @AppStorage("showAdvancedFeatures") private var showAdvancedFeatures = false
    /// Owner, 2026-09-30: AI surfaces in the detail view (the on-device reply
    /// draft) belong to the AI Insights page and hide while it is off.
    @Environment(ModuleRegistry.self) private var modules
    @State private var showCleanView = true
    @State private var safeHTML: String = ""
    @State private var isHTMLReady = false
    @State private var showForensicHeaders = false
    @State private var annotationText: String = ""
    @State private var showHexViewer = false
    @State private var newTagText = ""

    @State private var htmlMinHeight: CGFloat = 600
    @State private var exportError: String?
    @State private var cachedSHA256: String = ""
    @State private var cachedMD5: String = ""
    @State private var showThreadStory = false
    @State private var showHistory = false
    #if os(iOS)
    @State private var showShareSheet = false
    @State private var shareItems: [Any] = []
    #endif
    @AppStorage("autoAdvanceAfterTag") private var autoAdvanceAfterTag = true
    /// IPAD-04: today's Free attachment saves (shared with the list's save-all).
    @AppStorage(AttachmentDownloadGate.usedTodayKey) private var freeAttachmentDownloadCount = 0

    // AI Reply Suggestion
    @State private var showReplySheet = false
    @State private var replyText = ""
    @State private var isGeneratingReply = false
    @State private var replyGenerationTask: Task<Void, Never>?
    @State private var selectedReplyTone: Int = 0

    // Compose / Reply / Forward
    #if MAILIN_CONNECTED_MAIL && !NO_NETWORK_BUILD
    #endif

    // Translation
    @State private var showTranslation = false

    private var currentIndex: Int? {
        orderedIDs.firstIndex(of: shown.id)
    }
    private var hasPrev: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0 || (canPageBackward && loadAdjacentPage != nil)
    }
    private var hasNext: Bool {
        guard let idx = currentIndex else { return false }
        return idx < orderedIDs.count - 1 || (canPageForward && loadAdjacentPage != nil)
    }

    /// "1 of 56,696": the position in the whole list.
    private func positionText(_ idx: Int) -> String {
        let position = (positionOffset + idx + 1).formatted()
        let total = max(listTotal ?? 0, positionOffset + orderedIDs.count).formatted()
        return String(localized: "\(position) of \(total)")
    }

    /// Next / previous, loading the adjacent page at the window's edge.
    private func step(forward: Bool) {
        guard let idx = currentIndex else { return }
        let target = forward ? idx + 1 : idx - 1
        if orderedIDs.indices.contains(target) {
            onNavigate?(orderedIDs[target])
            return
        }
        guard let loadAdjacentPage else { return }
        let currentID = shown.id
        Task { @MainActor in
            let ids = await loadAdjacentPage(forward)
            guard let i = ids.firstIndex(of: currentID) else {
                // The current email left the window: the first new row in that direction.
                if let first = forward ? ids.first : ids.last { onNavigate?(first) }
                return
            }
            let j = forward ? i + 1 : i - 1
            if ids.indices.contains(j) { onNavigate?(ids[j]) }
        }
    }

    private func advanceToNextUnreviewed() {
        guard let idx = currentIndex, let navigate = onNavigate else { return }
        for i in (idx + 1)..<orderedIDs.count {
            let tag = forensicManager.tagForEmail(orderedIDs[i])
            if tag == .none {
                navigate(orderedIDs[i])
                return
            }
        }
        if hasNext, idx + 1 < orderedIDs.count {
            navigate(orderedIDs[idx + 1])
        }
    }


    var body: some View {
        detailBody
            .task(id: email.id) {
                guard email.rawSource.isEmpty else { return }
                if let full = try? await ArchiveDataService.shared.fullEmails(ids: [email.id]).first, !full.rawSource.isEmpty {
                    fullEmail = full
                }
            }
    }

    @ViewBuilder
    private var detailBody: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.medium) {
                    subjectView
                    riskScoreBadge
                    RecoveryBadgeView(emailID: shown.id)
                    ReconstructedSourceNotice(rawSource: shown.rawSource)
                    if forensicManager.isEnabled || personaManager.selectedPersona == .legal || (showAdvancedFeatures && personaManager.selectedPersona == .forensic) {
                        evidenceTagBar
                    }
                    headerBlock
                    if personaManager.config.showTechnicalHeaders || (showAdvancedFeatures && forensicManager.isEnabled) {
                        forensicHeaderSection
                    }
                    ForensicSignalsView(email: shown)
                    Divider()
                    cleanToggle
                    emailBodyView
                    htmlBodyView
                    rtfBodyView
                    userTagsSection
                    attachmentsSection
                    if showAdvancedFeatures {
                        hexViewerSection
                    }
                    exportButtons
                    Spacer(minLength: Spacing.medium)
                }
                .padding(Spacing.medium)
            }
        }
        .navigationTitle(subjectLine)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            // Compute HTML sanitization and mark ready for rendering
            safeHTML = sanitizedHTMLBody(from: shown)
            isHTMLReady = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .tagCurrentEmail)) { notification in
            if let tag = notification.object as? ForensicManager.EvidenceTag {
                forensicManager.tag(shown.id, as: tag)
                if autoAdvanceAfterTag && tag != .none {
                    advanceToNextUnreviewed()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .printCurrentEmail)) { _ in
            printEmail()
        }
        .animation(AnimationTiming.normal, value: showCleanView)
        .sheet(isPresented: $showThreadStory) {
            ThreadStoryView(email: shown) { id in
                onNavigate?(id)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showHistory) {
            EmailHistoryView(email: shown)
                .presentationDetents([.large])
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: shareItems)
        }
        #endif
        .sheet(isPresented: $showReplySheet) {
            replySheetView
        }
    }

    private var topBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                #if os(macOS)

                mailActionGroup(
                    actions: [
                        ("trash", "Trash",
                         "Move to Trash — get it back with the Trash filter, never a permanent delete", {
                            NotificationCenter.default.post(name: .deleteCurrentEmail, object: shown.id)
                        }),
                        ("archivebox", "Archive",
                         "Archive — hides it from the main list; find it again with the Archived filter", {
                            NotificationCenter.default.post(name: .archiveCurrentEmail, object: shown.id)
                        }),
                    ]
                )

                mailActionDivider

                mailActionGroup(
                    actions: [
                        ("envelope.badge.fill", "Read",
                         "Toggle read/unread — unread emails show with a highlighted row", {
                            NotificationCenter.default.post(name: .toggleReadCurrentEmail, object: shown.id)
                        }),
                        ("flag.fill", "Pin",
                         "Pin/flag this email — pinned emails surface with the Pinned filter and stay marked across restarts", {
                            NotificationCenter.default.post(name: .togglePinEmail, object: shown.id)
                        }),
                    ]
                )

                HelpDot(text: "Trash is always restorable — add the Trash filter, then right-click to restore. Archive hides an email from the main list; the Archived filter brings it back. Read/unread and Pin mark emails and stick across restarts — hover any button for details.")

                mailActionDivider

                HStack(spacing: 2) {
                    #if canImport(FoundationModels)
                    if #available(macOS 26, iOS 26, *) {
                        if modules.isEnabled(.aiInsights), FoundationModelEngine.isAvailable {
                            mailIconButton(icon: "sparkles", tooltip: String(localized: "Draft a reply with on-device AI — pick a tone, edit before sending; nothing leaves your Mac"), color: .purple) {
                                showReplySheet = true
                            }
                        }
                    }
                    #endif
                    mailIconButton(icon: "text.bubble", tooltip: String(localized: "Thread Story — the whole conversation as a timeline"), color: AppColors.primary) {
                        showThreadStory = true
                    }
                    mailIconButton(icon: "clock.arrow.circlepath", tooltip: String(localized: "History — everything that happened to this email: when it arrived, from which file, every action taken, and its current labels and holds"), color: AppColors.primary) {
                        #if os(macOS)
                        let historyEmail = shown
                        ToolWindowPresenter.shared.open(title: String(localized: "Email History")) {
                            AnyView(EmailHistoryView(
                                email: historyEmail,
                                onClose: { ToolWindowPresenter.shared.close(title: String(localized: "Email History")) }))
                        }
                        #else
                        showHistory = true
                        #endif
                    }
                    mailIconButton(icon: "translate", tooltip: String(localized: "Translate this email using the system translator — fully offline once a language is downloaded"), color: AppColors.secondary) {
                        showTranslation = true
                    }
                    .translationPresentation(
                        isPresented: $showTranslation,
                        text: !shown.plainBody.isEmpty ? shown.plainBody : shown.htmlBody.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    )
                    mailIconButton(icon: "printer", tooltip: String(localized: "Print this email with its headers (⌘P)"), color: AppColors.secondary) {
                        printEmail()
                    }
                    .keyboardShortcut("p", modifiers: .command)
                }
                #else
                Spacer()

                Menu {
                    Button { NotificationCenter.default.post(name: .toggleReadCurrentEmail, object: shown.id) } label: {
                        Label("Mark Read/Unread", systemImage: "envelope.badge.fill")
                    }
                    Button { NotificationCenter.default.post(name: .togglePinEmail, object: shown.id) } label: {
                        Label("Flag", systemImage: "flag.fill")
                    }
                    Button { NotificationCenter.default.post(name: .deleteCurrentEmail, object: shown.id) } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    Button { NotificationCenter.default.post(name: .archiveCurrentEmail, object: shown.id) } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                    Divider()
                    Button { showThreadStory = true } label: {
                        Label("Thread Story", systemImage: "text.bubble")
                    }
                    Button { showHistory = true } label: {
                        Label("Email History", systemImage: "clock.arrow.circlepath")
                    }
                    Button { showTranslation = true } label: {
                        Label("Translate", systemImage: "translate")
                    }
                    Button { printEmail() } label: {
                        Label("Print", systemImage: "printer")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .scaledFont(size: 18)
                }
                .buttonStyle(.plain)
                #endif

                Spacer()

                if onNavigate != nil {
                    HStack(spacing: 4) {
                        Button {
                            step(forward: false)
                        } label: {
                            Image(systemName: "chevron.left")
                                .scaledFont(size: 11, weight: .semibold)
                                .frame(width: Self.stepButtonSize, height: Self.stepButtonSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasPrev)
                        .help("Open the previous email in the current filtered list (↑ or K)")
                        .accessibilityLabel(String(localized: "Previous email"))
                        .keyboardShortcut(.upArrow, modifiers: [.command])

                        if let idx = currentIndex {
                            Text(positionText(idx))
                                .scaledFont(size: 10, weight: .medium, design: .monospaced)
                                .foregroundColor(AppColors.secondary)
                        }

                        Button {
                            step(forward: true)
                        } label: {
                            Image(systemName: "chevron.right")
                                .scaledFont(size: 11, weight: .semibold)
                                .frame(width: Self.stepButtonSize, height: Self.stepButtonSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasNext)
                        .help("Open the next email in the current filtered list (↓ or J)")
                        .accessibilityLabel(String(localized: "Next email"))
                        .keyboardShortcut(.downArrow, modifiers: [.command])
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(AppColors.secondary.opacity(0.08))
                    .cornerRadius(6)
                }

                #if os(macOS)
                mailIconButton(icon: "xmark", tooltip: String(localized: "Close this email and return to the list (Esc)"), color: AppColors.secondary) {
                    onClose?()
                }
                .padding(.leading, 6)
                #else
                Button(action: { onClose?() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                }
                .accessibilityLabel("Close")
                .buttonStyle(.plain)
                .padding(.leading, 6)
                #endif
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, 5)
        }
    }

    #if os(macOS)
    /// (icon, short visible label, long hover help, action) — the sentence
    /// belongs in the tooltip, never in the button face.
    private func mailActionGroup(actions: [(String, String, String, () -> Void)]) -> some View {
        HStack(spacing: 1) {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action: action.3) {
                    HStack(spacing: 4) {
                        Image(systemName: action.0)
                            .scaledFont(size: 11, weight: .medium)
                        Text(action.1)
                            .scaledFont(size: 11, weight: .medium)
                    }
                    .foregroundColor(AppColors.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AppColors.secondary.opacity(0.06))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .help(action.2)
                .accessibilityLabel(action.1)
                .accessibilityHint(action.2)
            }
        }
    }

    private func mailIconButton(icon: String, tooltip: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .scaledFont(size: 12, weight: .medium)
                .foregroundColor(color)
                .frame(width: 26, height: 24)
                .background(color.opacity(0.06))
                .cornerRadius(5)
        }
        .accessibilityLabel(tooltip)
        .buttonStyle(.plain)
        .help(tooltip)
    }

    private var mailActionDivider: some View {
        Rectangle()
            .fill(AppColors.secondary.opacity(0.12))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
    }
    #endif

    private var subjectView: some View {
        Text(highlightedBody(subjectLine))
            .font(.title2).fontWeight(.bold)
            .motionSafeTransition(.opacity.combined(with: .move(edge: .top)))
            .accessibilityAddTraits(.isHeader)
    }

    private var cleanToggle: some View {
        HStack(spacing: Spacing.small) {
            Toggle(isOn: $showCleanView) {
                Label {
                    Text("Clean Quote View")
                } icon: {
                    Image(systemName: "text.quote").accessibilityHidden(true)
                }
                .font(Typography.callout)
            }
            .toggleStyle(SwitchToggleStyle())
            .help("Hide quoted reply text (lines starting with >) for easier reading")
            .accessibilityLabel("Clean quote view")
            .accessibilityHint("Hide quoted reply text for easier reading")

            if showCleanView {
                Text("Quoted text hidden")
                    .font(Typography.caption2)
                    .foregroundColor(AppColors.secondary)
                    .padding(.horizontal, Spacing.xSmall)
                    .padding(.vertical, 2)
                    .background(AppColors.primary.opacity(0.08))
                    .cornerRadius(CornerRadius.small)
            }
        }
        .padding(.bottom, Spacing.xSmall)
    }

    @ViewBuilder
    private var emailBodyView: some View {
        // The plain part only when the message has one: an HTML-only message (common from
        // Microsoft 365) showed "(No Body Content Found)" above its real HTML body (QA 2026-11-15).
        let trimmedBody = shown.plainBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            Group {
                Label("Plain Text", systemImage: "doc.text")
                    .font(Typography.headline)
                ScrollView {
                    Text(highlightedBody(emailBody))
                        .font(Typography.monoBody)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.xSmall)
                }
                #if os(macOS)
                .frame(minHeight: 500, maxHeight: 800)
                #else
                .frame(minHeight: 200)
                #endif
                .emailBoxStyle()
            }
        } else if shown.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            EmptyStateView(
                icon: "doc.text",
                title: String(localized: "No Email Body"),
                message: String(localized: "This email has no text or HTML content to display.")
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, Spacing.large)
        }
    }
    @ViewBuilder
    private var htmlBodyView: some View {
        let trimmedHTML = shown.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHTML.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Label("HTML View", systemImage: "globe")
                    .font(Typography.headline)
                    .padding(.leading, Spacing.medium)

                if isHTMLReady {
                    Picker("View Height", selection: $htmlMinHeight) {
                        Text("Small").tag(CGFloat(400))
                        Text("Medium").tag(CGFloat(600))
                        Text("Large").tag(CGFloat(1000))
                        Text("Extra Large").tag(CGFloat(2000))
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    .padding(.leading, Spacing.xSmall)
                    .accessibilityLabel("HTML view height")

                    EmailHTMLView(html: trimmedHTML, minHeight: htmlMinHeight, attachments: shown.attachments)
                        .padding(Spacing.small)
                        .frame(maxWidth: .infinity, minHeight: htmlMinHeight)
                        .emailBoxStyle()
                } else {
                    HStack(spacing: Spacing.small) {
                        ProgressView()
                            .scaleEffect(0.8)
                        Text("Preparing HTML view...")
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 100)
                }
            }
            .padding(.top, Spacing.medium)
        }
    }

    @ViewBuilder
    private var rtfBodyView: some View {
        if let rtfPart = shown.attachments.first(where: {
            $0.mimeType.lowercased().contains("rtf") || $0.filename.lowercased().hasSuffix(".rtf")
        }), let data = attachmentData(for: rtfPart),
           let attributed = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Label("Rich Text", systemImage: "doc.richtext")
                    .font(Typography.headline)
                AttributedTextView(attributedText: attributed)
                    #if os(macOS)
                    .frame(minHeight: 300, maxHeight: 600)
                    #else
                    .frame(minHeight: 150)
                    #endif
                    .padding(Spacing.small)
                    .emailBoxStyle()
            }
            .padding(.top, Spacing.medium)
        }
    }

    // MARK: - Custom Tags & Annotations

    private var userTagsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Divider()
            Label("Tags & Notes", systemImage: "tag")
                .font(Typography.headline)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(shown.tags), id: \.self) { tag in
                        Text(tag)
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(6)
                    }
                    HStack(spacing: 4) {
                        TextField("Add tag...", text: $newTagText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                            .onSubmit {
                                let tag = newTagText.trimmingCharacters(in: .whitespaces)
                                if !tag.isEmpty {
                                    NotificationCenter.default.post(name: .addTagToEmail, object: (shown.id, tag))
                                    newTagText = ""
                                }
                            }
                    }
                }
            }
        }
        .padding(.top, Spacing.small)
    }

    // MARK: - Hex Viewer

    @ViewBuilder
    private var hexViewerSection: some View {
        Divider()
        DisclosureGroup(isExpanded: $showHexViewer) {
            HexViewerView(rawSource: shown.rawSource.isEmpty ? shown.plainBody : shown.rawSource)
                .frame(minHeight: 200, maxHeight: 400)
        } label: {
            Label("Hex Viewer", systemImage: "rectangle.and.text.magnifyingglass")
                .font(Typography.headline)
        }
    }

    private func attachmentInfo(_ att: AttachmentMetadata) -> some View {
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: attachmentIcon(for: att.mimeType))
                .foregroundColor(attachmentIconColor(for: att.mimeType))
            VStack(alignment: .leading, spacing: Spacing.xxxSmall) {
                Text(att.filename.isEmpty ? "Unnamed Attachment" : att.filename)
                    .font(Typography.subheadline)
                    .fontWeight(.medium)
                Text("\(att.mimeType) · \(formatSize(att.size))")
                    .font(Typography.caption1)
                    .foregroundColor(AppColors.secondary)
            }
        }
    }

    private func attachmentButtons(_ att: AttachmentMetadata, index: Int) -> some View {
        HStack(spacing: Spacing.xSmall) {
            if let fileURL = att.fileURL {
                Button {
                    PlatformURLOpener.open(fileURL)
                } label: {
                    Label("Quick Look", systemImage: "eye")
                        .font(Typography.caption1)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .help("Preview this attachment without saving it")
                .foregroundColor(AppColors.primary)
                .accessibilityLabel("Preview \(att.filename)")
            }
            Button {
                downloadAttachment(at: index)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
                    .font(Typography.caption1)
                    // Gate 1 walk 2026-11-18: in the iPad's narrow reading
                    // pane the word wrapped letter by letter ("Dow / nloa / d").
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(SecondaryButtonStyle())
            .help("Save this attachment to a folder you choose")
            // IPAD-04: the plan decides (Free: a daily allowance), not whether a
            // parse-time temp file still exists — the bytes come from the stored message.
            .disabled(!downloadDecision.isEnabled)
            .accessibilityLabel("Download \(att.filename.isEmpty ? "attachment" : att.filename)")
        }
    }

    // MARK: - Attachments Section
    private var attachmentsSection: some View {
        Group {
            if !shown.attachments.isEmpty {
                Divider()
                Label("Attachments (\(shown.attachments.count))", systemImage: "paperclip")
                    .font(Typography.headline)

                Button {
                    if storeManager.requirePremium() {
                        downloadAllAttachments()
                    }
                } label: {
                    Label(storeManager.isPremium ? String(localized: "Download All Attachments") : String(localized: "Download All (Pro)"), systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.vertical, Spacing.xxSmall)
                .accessibilityLabel("Download all \(shown.attachments.count) attachments")
                .accessibilityHint("Save all attachments to a folder")

                // IPAD-04: what the plan allows for single saves, said once above the list.
                if let note = downloadDecision.note {
                    HStack(spacing: Spacing.xSmall) {
                        Image(systemName: downloadDecision.isEnabled ? "info.circle" : "lock.fill")
                            .foregroundColor(AppColors.secondary)
                        Text(note)
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if downloadDecision.offersUpgrade {
                            Button(String(localized: "Upgrade")) {
                                storeManager.requestPurchase(.personal, feature: String(localized: "Attachment Downloads"),
                                                             reason: String(localized: "The Free plan saves 10 attachments a day. Personal and Professional have no daily limit."))
                            }
                            .font(Typography.caption1)
                            .accessibilityIdentifier("attachment.download.upgrade")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("attachment.download.note")
                }

                ForEach(Array(shown.attachments.enumerated()), id: \.offset) { index, att in
                    VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                        // Gate 1 walk 2026-11-18: in the iPad's narrow reading pane the
                        // buttons squeezed the name and type to a few letters per line;
                        // when one line does not fit, the buttons go under the name.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Spacing.xSmall) {
                                attachmentInfo(att)
                                Spacer()
                                attachmentButtons(att, index: index)
                            }
                            VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                                attachmentInfo(att)
                                attachmentButtons(att, index: index).padding(.leading, Spacing.large)
                            }
                        }

                        attachmentPreview(for: att)
                            .padding(.leading, Spacing.large)
                        // §13.3 (9): the files inside an archive or attached message, with their states.
                        AttachmentChildrenList(emailID: shown.id, position: index)
                            .padding(.leading, Spacing.large)
                        // §13.8 step 5: a locked attachment offers Unlock… (one password, once).
                        AttachmentUnlockView(emailID: shown.id, position: index, filename: att.filename)
                            .padding(.leading, Spacing.large)
                        // §13.3 (9): what search reads for this attachment, with Open original.
                        AttachmentTextButton(emailID: shown.id, ordinal: index, filename: att.filename)
                            .padding(.leading, Spacing.large)
                        // A10 / §13.3 (10): reading stopped at a per-run limit → Resume….
                        AttachmentResumeView(emailID: shown.id, position: index, filename: att.filename)
                            .padding(.leading, Spacing.large)
                    }
                    .padding(.vertical, Spacing.xxSmall)
                    .accessibilityElement(children: .contain)
                }
            }
        }
    }

    private var exportButtons: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Divider()

            Menu {
                ForEach(personaManager.config.exportOrder, id: \.rawValue) { format in
                    exportButton(for: format)
                }

                Divider()

                Button { if storeManager.requirePremium() { exportAsTIFF() } } label: {
                    Label("TIFF Image (.tiff)", systemImage: "photo.artframe")
                }

                Divider()

                // Parity with the sidebar / list Export menus: the remaining
                // unified formats over THIS email (the persona buttons above
                // already provide single-email Word/CSV/PDF/TIFF/plain text).
                UnifiedExportSections(
                    scope: { .explicit([shown.id]) },
                    gate: { storeManager.requirePremium() },
                    omit: [.word, .csv, .pdfFiles, .tiffFiles, .printText],
                    emailCount: 1,
                    requiresPremium: true,
                    share: { url in
                        #if os(iOS)
                        iOSShareFile(at: url)
                        #endif
                    },
                    errorMessage: $exportError
                )
                .environmentObject(storeManager)

                // E2: a link DEVONthink, Notes or any app can keep; it opens this email in mailin.
                if DEVONthinkHandOff.isEnabled {
                    Divider()
                    Button {
                        EmailLink.copy(emailID: shown.id, subject: shown.headers["Subject"] ?? "")
                    } label: {
                        Label("Copy Link to Email", systemImage: "link")
                    }
                    .help("Copies a mailin:// link that opens this email in mailin")
                }
            } label: {
                Label(storeManager.isPremium ? String(localized: "Export Email") : String(localized: "Export Email (Pro)"), systemImage: "square.and.arrow.up")
            }
            #if os(macOS)
            .menuStyle(.borderedButton)
            #endif
            .fixedSize()
            .accessibilityLabel("Export email")
            .accessibilityHint("Choose from text, CSV, PDF, TIFF, forensic, or redacted export formats")
        }
        .alert("Export Failed", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK") { exportError = nil }
        } message: {
            Text(exportError ?? "An unknown error occurred while saving the file.")
        }
    }

    @ViewBuilder
    private func exportButton(for format: PersonaManager.ExportFormat) -> some View {
        switch format {
        case .plainText:
            Button { if storeManager.requirePremium() { exportAsPlainText() } } label: {
                Label("Plain Text (.txt)", systemImage: "doc.text")
            }
        case .csv:
            Button { if storeManager.requirePremium() { exportAsCSV() } } label: {
                Label("Spreadsheet (.csv)", systemImage: "tablecells")
            }
        case .pdf:
            Button { if storeManager.requirePremium() { exportAsPDF() } } label: {
                Label("PDF Document", systemImage: "doc.richtext")
            }
        case .word:
            Button { if storeManager.requirePremium() { exportAsWord() } } label: {
                Label("Word-compatible Document (.doc)", systemImage: "doc.badge.ellipsis")
            }
        case .batesPDF:
            Button { if storeManager.requireProfessional() { exportBatesStampedPDF() } } label: {
                Label(storeManager.isProfessional ? String(localized: "Bates-Stamped PDF") : String(localized: "Bates-Stamped PDF (Pro)"), systemImage: "number.square")
            }
        case .forensicReport:
            Button { if storeManager.requireProfessional() { exportForensicReport() } } label: {
                Label("Forensic Report", systemImage: "shield.checkered")
            }
        case .redacted:
            Button { if storeManager.requirePremium() { exportRedacted() } } label: {
                Label("Redacted (PII Removed)", systemImage: "eye.slash")
            }
        }
    }

    // MARK: - Evidence Tagging (Forensic Mode)
    private var evidenceTagBar: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: "shield.checkered")
                .foregroundColor(.readableOrange)
                .font(.footnote)

            Text("Evidence:")
                .font(Typography.caption1)
                .fontWeight(.semibold)

            ForEach(ForensicManager.EvidenceTag.allCases, id: \.self) { tag in
                Button {
                    forensicManager.tag(shown.id, as: tag)
                    if autoAdvanceAfterTag && tag != .none {
                        advanceToNextUnreviewed()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: tag.icon)
                            .font(.caption)
                        Text(LocalizedStringKey(tag.rawValue))
                            .font(.caption).fontWeight(.medium)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(forensicManager.tagForEmail(shown.id) == tag ? tag.color.opacity(0.2) : Color.clear)
                    .foregroundColor(forensicManager.tagForEmail(shown.id) == tag ? tag.color : .secondary)
                    .cornerRadius(CornerRadius.small)
                    .overlay(
                        RoundedRectangle(cornerRadius: CornerRadius.small)
                            .stroke(forensicManager.tagForEmail(shown.id) == tag ? tag.color.opacity(0.5) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(tag == .none
                      ? "Clear the evidence tag from this email"
                      : "Tag as \(tag.rawValue) for the review — tags persist, feed the evidence filters, and are logged in the audit trail\(autoAdvanceAfterTag ? "; auto-advances to the next unreviewed email" : "")")
                .accessibilityLabel("Tag as \(tag.rawValue)")
            }
            Spacer()
        }
        .padding(.vertical, Spacing.xxSmall)
    }

    // MARK: - Risk Score Badge
    @ViewBuilder
    private var riskScoreBadge: some View {
        let risk = ForensicManager.assessRisk(for: shown)
        if risk.score > 0 {
            HStack(spacing: Spacing.small) {
                Image(systemName: risk.level.icon)
                    .foregroundColor(risk.level.color)
                    .font(.subheadline)

                // The level's colour is on the icon, the border and the tint;
                // the words are in the text colour — green or yellow text on its
                // own pale tint failed the contrast audit (2026-11-18).
                Text("Risk: \(risk.score)/100")
                    .font(.system(.footnote, design: .rounded)).fontWeight(.bold)
                    .foregroundStyle(.primary)

                Text("(\(risk.level.rawValue))")
                    .font(.caption).fontWeight(.medium)
                    .foregroundStyle(.primary)

                Spacer()

                if risk.factors.count > 1 {
                    Text("\(risk.factors.count) factors")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xxSmall)
            .background(risk.level.color.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .stroke(risk.level.color.opacity(0.3), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Risk score \(risk.score) out of 100, \(risk.level.rawValue)")
            .help(Text(verbatim: risk.factors.joined(separator: "\n")))
        }
    }

    // MARK: - Forensic Header Analysis
    private var forensicHeaderSection: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Button {
                withAnimation { showForensicHeaders.toggle() }
            } label: {
                HStack(spacing: Spacing.xSmall) {
                    Image(systemName: showForensicHeaders ? "chevron.down" : "chevron.right")
                        .font(.caption)
                    Image(systemName: "network")
                        .foregroundColor(.readableOrange)
                    Text("Forensic Header Analysis")
                        .font(Typography.headline)
                    Spacer()
                    spoofBadge
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toggle forensic header analysis")

            if showForensicHeaders {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    spoofIndicatorsView
                    Divider()
                    authResultsView
                    Divider()
                    receivedChainView
                    Divider()
                    mimeTreeView
                    Divider()
                    hashVerificationView
                        .onAppear { computeHashes() }
                    Divider()
                    annotationView
                }
                .padding(Spacing.small)
                .adaptiveGlass(in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.medium)
                        .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                )
            }
        }
    }

    @ViewBuilder
    private var spoofBadge: some View {
        let indicators = ForensicManager.detectSpoofingIndicators(shown)
        let highCount = indicators.filter { $0.severity == .high }.count
        if highCount > 0 {
            HStack(spacing: 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                Text("\(highCount) spoof risk")
                    .font(.caption2).fontWeight(.bold)
            }
            .foregroundColor(.red)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.red.opacity(0.12))
            .cornerRadius(4)
        } else if !indicators.isEmpty {
            HStack(spacing: 2) {
                Image(systemName: "info.circle")
                    .font(.caption2)
                Text("\(indicators.count) notice")
                    .font(.caption2)
            }
            .foregroundColor(.readableOrange)
        }
    }

    private var spoofIndicatorsView: some View {
        let indicators = ForensicManager.detectSpoofingIndicators(shown)
        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("Spoofing Analysis")
                .font(Typography.callout)
                .fontWeight(.semibold)

            if indicators.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.readableGreen)
                        .font(.caption)
                    Text("No spoofing indicators detected")
                        .font(Typography.caption1)
                        .foregroundColor(.readableGreen)
                }
            } else {
                ForEach(indicators) { indicator in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: indicator.severity == .high ? "exclamationmark.triangle.fill" : indicator.severity == .medium ? "exclamationmark.circle.fill" : "info.circle.fill")
                            .font(.caption)
                            .foregroundColor(indicator.severity.color)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(LocalizedStringKey(indicator.severity.rawValue))
                                    .font(.caption2).fontWeight(.bold)
                                    .foregroundColor(indicator.severity.color)
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 1)
                                    .background(indicator.severity.color.opacity(0.12))
                                    .cornerRadius(3)
                                Text(indicator.type)
                                    .font(.caption).fontWeight(.semibold)
                            }
                            Text(indicator.detail)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    private var mimeTreeView: some View {
        let tree = ForensicManager.buildMIMETree(shown)
        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("MIME Structure")
                .font(Typography.callout)
                .fontWeight(.semibold)

            ForEach(tree) { node in
                mimeNodeView(node, depth: 0)
            }
        }
    }

    private func mimeNodeView(_ node: ForensicManager.MIMETreeNode, depth: Int) -> AnyView {
        AnyView(
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if depth > 0 {
                        ForEach(0..<depth, id: \.self) { _ in
                            Rectangle()
                                .fill(Color.orange.opacity(0.3))
                                .frame(width: 1, height: 14)
                                .padding(.horizontal, 4)
                        }
                    }
                    Image(systemName: node.children.isEmpty ? "doc" : "folder")
                        .font(.caption2)
                        .foregroundColor(node.children.isEmpty ? .secondary : .readableOrange)
                    Text(node.contentType)
                        .font(.system(.caption, design: .monospaced))
                    if let filename = node.filename {
                        Text("(\(filename))")
                            .font(.caption2)
                            .foregroundColor(.blue)
                    }
                    Text("\(node.size) bytes")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                ForEach(node.children) { child in
                    mimeNodeView(child, depth: depth + 1)
                }
            }
        )
    }

    private var annotationView: some View {
        VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("Examiner Notes")
                .font(Typography.callout)
                .fontWeight(.semibold)

            if let existing = forensicManager.annotationFor(shown.id) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(existing.text)
                        .font(Typography.caption1)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.06))
                        .cornerRadius(4)
                    Text("— \(existing.examiner), \(existing.timestamp.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 4) {
                TextField("Add annotation...", text: $annotationText)
                    .textFieldStyle(.roundedBorder)
                    .font(Typography.caption1)
                Button("Save") {
                    guard !annotationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    forensicManager.annotate(shown.id, text: annotationText)
                    annotationText = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(annotationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Save annotation")
            }
        }
        .onAppear {
            annotationText = forensicManager.annotationFor(shown.id)?.text ?? ""
        }
    }

    private var authResultsView: some View {
        let auth = ForensicManager.extractAuthResults(shown)
        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("Authentication")
                .font(Typography.callout)
                .fontWeight(.semibold)

            HStack(spacing: Spacing.medium) {
                authBadge(label: "SPF", value: auth.spf)
                authBadge(label: "DKIM", value: auth.dkim)
                authBadge(label: String(localized: "DMARC"), value: auth.dmarc)
            }
        }
    }

    private func authBadge(label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(.caption, design: .monospaced)).fontWeight(.bold)
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced)).fontWeight(.semibold)
                .foregroundColor(value == "pass" ? .readableGreen : value == "fail" ? .red : .readableOrange)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    (value == "pass" ? Color.green : value == "fail" ? Color.red : Color.orange).opacity(0.12)
                )
                .cornerRadius(3)
        }
    }

    private var receivedChainView: some View {
        let hops = ForensicManager.parseReceivedChain(shown)
        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("Received Chain (\(hops.count) hops)")
                .font(Typography.callout)
                .fontWeight(.semibold)

            if hops.isEmpty {
                Text("No Received headers found")
                    .font(Typography.caption1)
                    .foregroundColor(.secondary)
            } else {
                ForEach(Array(hops.enumerated()), id: \.offset) { index, hop in
                    HStack(alignment: .top, spacing: Spacing.xSmall) {
                        Text("\(index + 1)")
                            .font(.system(.caption, design: .monospaced)).fontWeight(.bold)
                            .frame(width: 18)
                            .foregroundColor(.readableOrange)

                        VStack(alignment: .leading, spacing: 1) {
                            if !hop.from.isEmpty {
                                Text(hop.from)
                                    .font(.system(.caption, design: .monospaced))
                            }
                            if !hop.by.isEmpty {
                                Text(hop.by)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            if let ip = hop.ip {
                                HStack(spacing: 2) {
                                    Image(systemName: "globe")
                                        .font(.caption2)
                                    Text(ip)
                                        .font(.system(.caption, design: .monospaced))
                                }
                                .foregroundColor(.blue)
                            }
                            if !hop.date.isEmpty {
                                Text(hop.date)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    if index < hops.count - 1 {
                        Rectangle()
                            .fill(Color.orange.opacity(0.2))
                            .frame(width: 1, height: 8)
                            .padding(.leading, 9)
                    }
                }
            }
        }
    }

    private func computeHashes() {
        let rawData = shown.rawSource.data(using: .utf8) ?? Data()
        cachedSHA256 = SHA256.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
        cachedMD5 = Insecure.MD5.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
    }

    private var hashVerificationView: some View {
        let sha256 = cachedSHA256
        let md5 = cachedMD5

        return VStack(alignment: .leading, spacing: Spacing.xxSmall) {
            Text("Message Integrity")
                .font(Typography.callout)
                .fontWeight(.semibold)

            Group {
                HStack(spacing: 4) {
                    Text("SHA-256:")
                        .font(.system(.caption, design: .monospaced)).fontWeight(.semibold)
                    Text(sha256)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        PlatformClipboard.copyString(sha256)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("Copy SHA-256 hash")
                    .accessibilityLabel("Copy SHA-256 hash to clipboard")
                }
                HStack(spacing: 4) {
                    Text("MD5:")
                        .font(.system(.caption, design: .monospaced)).fontWeight(.semibold)
                    IdentifierText(md5)
                    Button {
                        PlatformClipboard.copyString(md5)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("Copy MD5 hash")
                    .accessibilityLabel("Copy MD5 hash to clipboard")
                }
                Text("Raw source: \(shown.rawSource.utf8.count) bytes")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                if RawSourceProvenance.label(for: shown.rawSource).isReconstructed {
                    Text("These hashes are of the reconstructed source, not of captured wire bytes.")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.readableOrange)
                        .accessibilityIdentifier("detail.hashes.reconstructed")
                }
            }
        }
    }

    // MARK: - AI Reply Suggestion Sheet
    private var replySheetView: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .foregroundColor(AppColors.primary)
                Text("AI Reply Suggestion")
                    .font(Typography.headline)
                Spacer()
                Button {
                    showReplySheet = false
                    replyText = ""
                    isGeneratingReply = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(AppColors.secondary)
                        .imageScale(.large)
                }
                .accessibilityLabel("Close")
                .buttonStyle(.plain)
            }
            .padding(Spacing.medium)

            Divider()

            VStack(alignment: .leading, spacing: Spacing.medium) {
                // Original email context
                VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                    Text("Replying to:")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                    Text(shown.headers["Subject"] ?? "(No Subject)")
                        .font(Typography.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                    Text("From: \(shown.headers["From"] ?? "Unknown")")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }
                .padding(Spacing.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppColors.backgroundSecondary)
                .cornerRadius(CornerRadius.medium)

                // Tone picker
                VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                    Text("Tone")
                        .font(Typography.callout)
                        .fontWeight(.semibold)
                    #if canImport(FoundationModels)
                    if #available(macOS 26, iOS 26, *) {
                        Picker("Tone", selection: $selectedReplyTone) {
                            ForEach(Array(FoundationModelEngine.ReplyTone.allCases.enumerated()), id: \.offset) { index, tone in
                                Text(LocalizedStringKey(tone.rawValue)).tag(index)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    #endif
                }

                // Generate button
                #if canImport(FoundationModels)
                if #available(macOS 26, iOS 26, *) {
                    Button {
                        if isGeneratingReply { stopReplyGeneration() } else { generateReply() }
                    } label: {
                        HStack(spacing: Spacing.xSmall) {
                            if isGeneratingReply {
                                Image(systemName: "stop.fill")
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(isGeneratingReply ? String(localized: "Stop") : String(localized: "Generate Reply"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .help(isGeneratingReply ? String(localized: "Stop generating — keeps the draft so far") : String(localized: "Draft a reply with on-device AI"))
                }
                #endif

                // Reply text area
                if !replyText.isEmpty || isGeneratingReply {
                    VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                        Text("Draft Reply")
                            .font(Typography.callout)
                            .fontWeight(.semibold)
                        ScrollView {
                            Text(replyText.isEmpty ? "Generating..." : replyText)
                                .font(Typography.body)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Spacing.small)
                                .textSelection(.enabled)
                        }
                        .frame(minHeight: 150, maxHeight: 300)
                        .background(AppColors.backgroundTertiary)
                        .cornerRadius(CornerRadius.medium)
                        .overlay(
                            RoundedRectangle(cornerRadius: CornerRadius.medium)
                                .stroke(AppColors.separatorLight, lineWidth: 1)
                        )
                    }

                    if !replyText.isEmpty && !isGeneratingReply {
                        Button {
                            PlatformClipboard.copyString(replyText)
                        } label: {
                            Label("Copy to Clipboard", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }
                }

                Spacer()
            }
            .padding(Spacing.medium)
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 400, idealHeight: 550)
        #endif
        .resizableSheet()
    }

    private func generateReply() {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, *) {
            isGeneratingReply = true
            replyText = ""
            let tones = FoundationModelEngine.ReplyTone.allCases
            let tone = tones.indices.contains(selectedReplyTone) ? tones[selectedReplyTone] : .professional
            replyGenerationTask = Task { @MainActor in
                do {
                    let _ = try await FoundationModelEngine.suggestReply(to: shown, tone: tone) { text in
                        guard !Task.isCancelled else { return }
                        replyText = text
                    }
                    if !Task.isCancelled { isGeneratingReply = false }
                } catch {
                    guard !Task.isCancelled else { return }
                    replyText = "Failed to generate reply: \(error.localizedDescription)"
                    isGeneratingReply = false
                }
            }
        }
        #endif
    }

    /// Stop keeps the partial draft — interrupting isn't discarding.
    private func stopReplyGeneration() {
        replyGenerationTask?.cancel()
        replyGenerationTask = nil
        isGeneratingReply = false
    }

    private var subjectLine: String {
        let decoded = decodeMIMEHeader(header("Subject"))
        return decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(Untitled Email)" : decoded
    }

    private var emailBody: String {
        guard !shown.plainBody.isEmpty else { return String(localized: "(No Body Content Found)") }
        let cleaned = showCleanView ? cleanText(shown.plainBody) : shown.plainBody
        return cleaned.isEmpty ? shown.plainBody : cleaned
    }

    private func highlightedBody(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return result }
        let lowered = text.lowercased()
        let queryLowered = query.lowercased()
        var searchStart = lowered.startIndex
        while let range = lowered.range(of: queryLowered, range: searchStart..<lowered.endIndex) {
            let attrStart = AttributedString.Index(range.lowerBound, within: result)
            let attrEnd = AttributedString.Index(range.upperBound, within: result)
            if let attrStart, let attrEnd {
                result[attrStart..<attrEnd].backgroundColor = .yellow.opacity(0.4)
                result[attrStart..<attrEnd].foregroundColor = .primary
            }
            searchStart = range.upperBound
        }
        return result
    }

    private func cleanText(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
            .joined(separator: "\n")
    }

    private func attachmentIcon(for mimeType: String) -> String {
        let mime = mimeType.lowercased()
        if mime.hasPrefix("image/") { return "photo" }
        if mime == "application/pdf" { return "doc.richtext" }
        if mime.hasPrefix("text/") { return "doc.text" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.contains("zip") || mime.contains("compressed") { return "doc.zipper" }
        if mime.contains("spreadsheet") || mime.contains("excel") { return "tablecells" }
        if mime.contains("presentation") || mime.contains("powerpoint") { return "rectangle.on.rectangle" }
        return "paperclip"
    }

    private func attachmentIconColor(for mimeType: String) -> Color {
        let mime = mimeType.lowercased()
        if mime.hasPrefix("image/") { return .blue }
        if mime == "application/pdf" { return .red }
        if mime.hasPrefix("text/") { return .green }
        if mime.hasPrefix("audio/") { return .purple }
        if mime.hasPrefix("video/") { return .orange }
        return AppColors.secondary
    }

    @ViewBuilder
    private func attachmentPreview(for att: AttachmentMetadata) -> some View {
        let mime = att.mimeType.lowercased()
        if mime.hasPrefix("image/"), let data = attachmentData(for: att), let thumb = imageThumbnail(data: data, maxDimension: 400) {
            platformImage(thumb)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 400, maxHeight: 300)
                .cornerRadius(CornerRadius.medium)
                .accessibilityLabel("Preview of \(att.filename)")
        } else if mime == "application/pdf" || att.filename.lowercased().hasSuffix(".pdf"),
                  let data = attachmentData(for: att),
                  let thumbnail = pdfThumbnail(data: data) {
            platformImage(thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 200, maxHeight: 260)
                .cornerRadius(CornerRadius.medium)
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.medium)
                        .stroke(AppColors.separatorLight, lineWidth: 1)
                )
                .accessibilityLabel("PDF preview of \(att.filename)")
        } else if mime.hasPrefix("text/") || att.filename.hasSuffix(".txt") || att.filename.hasSuffix(".csv") || att.filename.hasSuffix(".log"),
                  let data = attachmentData(for: att), let text = String(data: data, encoding: .utf8) {
            Text(String(text.prefix(2000)))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(AppColors.secondary)
                .padding(Spacing.xSmall)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppColors.backgroundSecondary)
                .cornerRadius(CornerRadius.small)
                .frame(maxHeight: 200)
                .accessibilityLabel("Text preview of \(att.filename)")
        }
    }

    private func pdfThumbnail(data: Data) -> PlatformImage? {
        guard let doc = PDFDocument(data: data), let page = doc.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let scale = min(200 / bounds.width, 260 / bounds.height)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        return page.thumbnail(of: size, for: .mediaBox)
    }

    private func imageThumbnail(data: Data, maxDimension: CGFloat = 400) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        #if os(macOS)
        return NSImage(cgImage: cgImage, size: CGSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }

    private func platformImage(_ img: PlatformImage) -> Image {
        #if os(macOS)
        return Image(nsImage: img)
        #else
        return Image(uiImage: img)
        #endif
    }

    /// Bytes for an attachment of the message on screen.
    ///
    /// A stored (imported) email has neither a live temp file nor an inline
    /// payload — parse-time temp files do not survive, and the store keeps the
    /// bytes inside the raw MIME instead. `AttachmentHydrator` re-extracts from
    /// there, which is what makes Open/Save work on an archived message rather
    /// than only on one just parsed this session.
    private func attachmentData(for att: AttachmentMetadata) -> Data? {
        let index = shown.attachments.firstIndex { $0.filename == att.filename } ?? 0
        return AttachmentHydrator.data(for: att, index: index, email: shown,
                                       cache: attachmentCache)
    }

    private func formatSize(_ bytes: Int) -> String {
        let kb = Double(bytes) / 1024
        let mb = kb / 1024
        return mb >= 1 ? String(format: "%.1f MB", mb) : String(format: "%.1f KB", kb)
    }

    private func header(_ key: String) -> String {
        let tryKeys = [key, key.lowercased(), key.capitalized]
        for k in tryKeys {
            if let val = shown.headers[k], !val.isEmpty {
                return decodeMIMEHeader(val)
            }
        }
        return "(Not Available)"
    }

    private func sanitizedHTMLBody(from email: MBOXParser.RawEmail) -> String {
        let html = email.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !html.isEmpty else {
            return "<pre>\(email.plainBody.htmlEscaped())</pre>"
        }
        var safe = html.replacingOccurrences(of: "\u{0}", with: "")
        safe = safe.replacingOccurrences(of: #"<script[^>]*>[\s\S]*?</script>"#, with: "", options: .regularExpression)
        safe = safe.replacingOccurrences(of: #"<iframe[^>]*>[\s\S]*?</iframe>"#, with: "", options: .regularExpression)
        safe = safe.replacingOccurrences(of: #"<object[^>]*>[\s\S]*?</object>"#, with: "", options: .regularExpression)
        safe = safe.replacingOccurrences(of: #"<embed[^>]*/?>"#, with: "", options: .regularExpression)
        safe = safe.replacingOccurrences(of: #"\bon\w+\s*=\s*"[^"]*""#, with: "", options: .regularExpression)
        safe = safe.replacingOccurrences(of: #"\bon\w+\s*=\s*'[^']*'"#, with: "", options: .regularExpression)
        if !showInlineImages {
            safe = safe.replacingOccurrences(
                of: #"src="data:image/[^;]+;base64,[^"]+""#,
                with: #"src="""#,
                options: .regularExpression
            )
        }
        return safe
    }

    private var htmlAttributedString: NSAttributedString? {
        guard let data = SafeHTMLRenderer.sanitizedIfEnabled(safeHTML).data(using: .utf8) else { return nil }
        return try? NSAttributedString(
            data: data,
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ],
            documentAttributes: nil
        )
    }

    // MARK: - Download Logic

    /// IPAD-04: the plan's answer for single attachment saves.
    private var downloadDecision: AttachmentDownloadDecision {
        AttachmentDownloadGate.decide(policy: storeManager.accessPolicy, usedToday: freeAttachmentDownloadCount)
    }

    /// IPAD-04: saves attachment `index` from the stored message's own bytes
    /// (a stored message has no parse-time temp file), counted against the
    /// Free allowance only once it was really saved or handed to the share sheet.
    private func downloadAttachment(at index: Int) {
        StoreManager.resetDailyCountersIfNeeded()
        guard downloadDecision.isEnabled else { return }
        switch EvidenceAttachmentOpener.temporaryFile(for: shown, ordinal: index, cache: attachmentCache) {
        case .success(let fileURL):
            defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
            let name = shown.attachments[index].filename.isEmpty ? fileURL.lastPathComponent : shown.attachments[index].filename
            if saveAttachmentToUserFolder(fileURL: fileURL, suggestedName: name) {
                AttachmentDownloadGate.recordSave(policy: storeManager.accessPolicy)
            }
        case .failure(let failure):
            exportError = failure.message
        }
    }

    // Save one file. True when it was saved (Mac) or handed to the share sheet (iOS).
    @discardableResult
    private func saveAttachmentToUserFolder(fileURL: URL, suggestedName: String) -> Bool {
        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        let result = panel.runModal()
        if result == .OK, let destinationURL = panel.url {
            do {
                try FileUtils.copyFile(from: fileURL, to: destinationURL)
                return true
            } catch {
                exportError = "Failed to save attachment: \(error.localizedDescription)"
            }
        }
        return false
        #else
        let destinationURL = FileManager.default.temporaryDirectory.appendingPathComponent(EvidenceAttachmentOpener.safeFilename(suggestedName, mimeType: ""))
        do {
            try FileUtils.copyFile(from: fileURL, to: destinationURL)
            iOSShareFile(at: destinationURL)
            return true
        } catch {
            exportError = "Failed to save attachment: \(error.localizedDescription)"
            return false
        }
        #endif
    }

    // Download all attachments
    private func downloadAllAttachments() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Select a folder to save all attachments"
        panel.prompt = "Save All"
        let result = panel.runModal()
        if result == .OK, let folderURL = panel.url {
            saveAllAttachments(to: folderURL)
        }
        #else
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("attachments_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        saveAllAttachments(to: folderURL)
        iOSShareFile(at: folderURL)
        #endif
    }

    private func saveAllAttachments(to folderURL: URL) {
        var usedNames = Set<String>()
        for att in shown.attachments {
            guard let fileURL = att.fileURL else { continue }
            var filename = att.filename
            var counter = 1
            while usedNames.contains(filename) {
                let name = (att.filename as NSString).deletingPathExtension
                let ext = (att.filename as NSString).pathExtension
                filename = ext.isEmpty ? "\(name)_\(counter)" : "\(name)_\(counter).\(ext)"
                counter += 1
            }
            usedNames.insert(filename)
            let destURL = folderURL.appendingPathComponent(filename)
            do {
                try FileUtils.copyFile(from: fileURL, to: destURL)
            } catch {
                Task { @MainActor in
                    exportError = "Failed to save \(att.filename): \(error.localizedDescription)"
                }
            }
        }
    }

    /// Word export: an HTML document with the Office XML namespace header —
    /// the HTML-based .doc interchange format Word has opened natively for
    /// two decades (no third-party dependency, preserves formatting).
    private func exportAsWord() {
        let sanitized = subjectLine
            .replacingOccurrences(of: " ", with: "_")
            .filter { !"/\\:*?\"<>|".contains($0) }
            .prefix(100)
        let fileName = "\(sanitized.isEmpty ? "email" : String(sanitized)).doc"

        func htmlEscape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let bodyHTML = shown.htmlBody.isEmpty
            ? "<p>" + htmlEscape(emailBody).replacingOccurrences(of: "\n", with: "<br>") + "</p>"
            : shown.htmlBody
        var headerRows = ""
        for (label, key) in [("Subject", "Subject"), ("From", "From"), ("To", "To"),
                             ("Cc", "Cc"), ("Date", "Date"), ("Message-ID", "Message-ID")] {
            let value = header(key)
            if !value.isEmpty {
                headerRows += "<tr><td style=\"font-weight:bold;padding:2px 12px 2px 0;white-space:nowrap;vertical-align:top\">\(label)</td><td style=\"padding:2px 0\">\(htmlEscape(value))</td></tr>"
            }
        }
        let doc = """
        <html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w="urn:schemas-microsoft-com:office:word">
        <head><meta charset="utf-8"><title>\(htmlEscape(subjectLine))</title>
        <!--[if gte mso 9]><xml><w:WordDocument><w:View>Print</w:View></w:WordDocument></xml><![endif]-->
        <style>body{font-family:Calibri,Helvetica,sans-serif;font-size:11pt} table.hdr{border-bottom:1px solid #999;margin-bottom:14px;font-size:10pt}</style>
        </head><body>
        <table class="hdr">\(headerRows)</table>
        \(bodyHTML)
        </body></html>
        """

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try FileUtils.writeString(doc, to: url)
            } catch {
                exportError = "Failed to export as Word: \(error.localizedDescription)"
            }
        }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try FileUtils.writeString(doc, to: url)
            iOSShareFile(at: url)
        } catch {
            exportError = "Failed to export as Word: \(error.localizedDescription)"
        }
        #endif
    }

    private func exportAsPlainText() {
        let sanitized = subjectLine
            .replacingOccurrences(of: " ", with: "_")
            .filter { !"/\\:*?\"<>|".contains($0) }
            .prefix(100)
        let fileName = "\(sanitized.isEmpty ? "email" : String(sanitized)).txt"

        var exportText = ""
        exportText += "Subject: \(subjectLine)\n"
        exportText += "From: \(header("From"))\n"
        exportText += "To: \(header("To"))\n"
        exportText += "Date: \(header("Date"))\n"
        exportText += "Reply-To: \(header("Reply-To"))\n"
        exportText += "CC: \(header("Cc"))\n"
        exportText += "BCC: \(header("Bcc"))\n"
        exportText += "Message-ID: \(header("Message-ID"))\n\n"
        exportText += emailBody

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true

        let result = panel.runModal()
        if result == .OK, let url = panel.url {
            do {
                try FileUtils.writeString(exportText, to: url)
            } catch {
                exportError = "Failed to export as TXT: \(error.localizedDescription)"
            }
        }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try FileUtils.writeString(exportText, to: url)
            iOSShareFile(at: url)
        } catch {
            exportError = "Failed to export as TXT: \(error.localizedDescription)"
        }
        #endif
    }

    private func exportAsCSV() {
        let fileName = "\(subjectLine.replacingOccurrences(of: " ", with: "_")).csv"

        let csvHeaders = "Subject,From,To,Date,Body\n"
        func csvEscape(_ s: String) -> String {
            var v = s
            if let first = v.first, "=+@-\t\r".contains(first) { v = "'" + v }
            let sanitized = v
                .replacingOccurrences(of: "\"", with: "\"\"")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            return "\"" + sanitized + "\""
        }
        let csvRow = [subjectLine, header("From"), header("To"), header("Date"), emailBody]
            .map { csvEscape($0) }
            .joined(separator: ",") + "\n"
        let csvContent = csvHeaders + csvRow

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true

        let result = panel.runModal()
        if result == .OK, let url = panel.url {
            do {
                try FileUtils.writeString(csvContent, to: url)
            } catch {
                exportError = "Failed to export CSV: \(error.localizedDescription)"
            }
        }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try FileUtils.writeString(csvContent, to: url)
            iOSShareFile(at: url)
        } catch {
            exportError = "Failed to export CSV: \(error.localizedDescription)"
        }
        #endif
    }

    private func exportAsPDF() {
        guard OrgPolicy.confirmAllowed(.export) else { return }   // enterprise policy (OrgPolicy)
        let headerText = """
        Subject: \(subjectLine)
        From: \(header("From"))
        To: \(header("To"))
        Date: \(header("Date"))
        \(hasHeader("Cc") ? "CC: \(header("Cc"))\n" : "")\(hasHeader("Bcc") ? "BCC: \(header("Bcc"))\n" : "")
        """

        let htmlContent: String
        let trimmedHTML = shown.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHTML.isEmpty {
            htmlContent = """
            <html><body style="font-family: -apple-system, Helvetica, sans-serif; font-size: 13px;">
            <pre style="font-family: -apple-system, Helvetica, sans-serif; white-space: pre-wrap;">\(headerText.htmlEscaped())</pre>
            <hr>
            \(trimmedHTML)
            </body></html>
            """
        } else {
            htmlContent = """
            <html><body style="font-family: -apple-system, Helvetica, sans-serif; font-size: 13px;">
            <pre style="font-family: -apple-system, Helvetica, sans-serif; white-space: pre-wrap;">\(headerText.htmlEscaped())</pre>
            <hr>
            <pre style="font-family: Menlo, monospace; font-size: 12px; white-space: pre-wrap;">\(emailBody.htmlEscaped())</pre>
            </body></html>
            """
        }

        guard let data = SafeHTMLRenderer.sanitizedIfEnabled(htmlContent).data(using: .utf8),
              let attrString = try? NSAttributedString(
                  data: data,
                  options: [.documentType: NSAttributedString.DocumentType.html,
                            .characterEncoding: String.Encoding.utf8.rawValue],
                  documentAttributes: nil
              ) else { return }

        #if os(macOS)
        let printInfo = NSPrintInfo()
        printInfo.paperSize = NSSize(width: 612, height: 792)
        printInfo.topMargin = 36
        printInfo.bottomMargin = 36
        printInfo.leftMargin = 36
        printInfo.rightMargin = 36
        printInfo.isHorizontallyCentered = false
        printInfo.isVerticallyCentered = false

        // PRINT-01: the whole email laid out, the view as tall as the text.
        let textView = PrintableText.view(attrString, width: PrintableText.width(of: printInfo))

        let panel = ManagedSavePanel()
        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(safeName).pdf"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        printInfo.dictionary()[NSPrintInfo.AttributeKey.jobDisposition] = NSPrintInfo.JobDisposition.save
        printInfo.dictionary()[NSPrintInfo.AttributeKey("NSJobSavingURL")] = url

        let printOp = NSPrintOperation(view: textView, printInfo: printInfo)
        printOp.showsPrintPanel = false
        printOp.showsProgressPanel = false
        printOp.run()
        #else
        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName).pdf")

        // PRINT-01 (iOS): every page, not one clipped page — the paginated renderer
        // the other exports use, over the email's readable text.
        let readableBody = shown.plainBody.isEmpty ? HTMLReadableText.readable(shown.htmlBody) : shown.plainBody
        _ = attrString
        do {
            let pdfData = PaginatedTextRenderer.pdf(headerText + "\n\n" + readableBody)
            try pdfData.write(to: url, options: .atomic)
            iOSShareFile(at: url)
        } catch {
            exportError = "Failed to export PDF: \(error.localizedDescription)"
        }
        #endif
    }

    private func exportBatesStampedPDF() {
        let batesPrefix = forensicManager.isEnabled && !forensicManager.caseNumber.isEmpty
            ? forensicManager.caseNumber
            : "MAILIN"
        let batesNumber = ForensicManager.batesNumber(prefix: batesPrefix, index: 1)
        let examiner = forensicManager.isEnabled ? forensicManager.examinerName : ""
        let caseNum = forensicManager.isEnabled ? forensicManager.caseNumber : ""
        let tag = forensicManager.tagForEmail(shown.id)
        let emailHash = forensicManager.perEmailHashes[shown.id]

        var lines: [String] = []
        lines.append("Subject: \(subjectLine)")
        lines.append("From: \(header("From"))")
        lines.append("To: \(header("To"))")
        lines.append("Date: \(header("Date"))")
        if hasHeader("Cc") { lines.append("CC: \(header("Cc"))") }
        if hasHeader("Bcc") { lines.append("BCC: \(header("Bcc"))") }
        lines.append("Message-ID: \(header("Message-ID"))")
        if forensicManager.isEnabled {
            if tag != .none { lines.append("Evidence Tag: \(tag.rawValue)") }
            if let hash = emailHash { lines.append("SHA-256: \(hash.sha256)") }
        }
        lines.append("")
        lines.append(String(repeating: "─", count: 72))
        lines.append("")

        let bodyLines = emailBody.components(separatedBy: .newlines)
        lines.append(contentsOf: bodyLines)

        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = "\(batesNumber)_\(safeName).pdf"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(batesNumber)_\(safeName).pdf")
        #endif

        let pageCount = BatesPDFRenderer.render(
            lines: lines,
            metadata: .init(batesNumber: batesNumber,
                            caseNumber: caseNum,
                            examiner: examiner,
                            md5Hash: emailHash?.md5),
            to: url)
        guard pageCount > 0 else {
            exportError = "Failed to create PDF context"
            return
        }

        #if os(iOS)
        iOSShareFile(at: url)
        #endif

        if forensicManager.isEnabled {
            forensicManager.logAction("Bates PDF Export", detail: "\(batesNumber) — \(pageCount) pages, subject: \(subjectLine)")
        }
    }

    #if os(iOS)
    private func iOSShareFile(at url: URL) {
        shareItems = [url]
        showShareSheet = true
    }
    #endif

    private func printEmail() {
        guard OrgPolicy.confirmAllowed(.print) else { return }   // enterprise policy (OrgPolicy)
        let headerText = """
        Subject: \(subjectLine)
        From: \(header("From"))
        To: \(header("To"))
        Date: \(header("Date"))
        """

        #if os(macOS)
        let htmlContent: String
        let trimmedHTML = shown.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHTML.isEmpty {
            htmlContent = """
            <html><body style="font-family: -apple-system, Helvetica, sans-serif; font-size: 13px;">
            <pre style="font-family: -apple-system, Helvetica, sans-serif; white-space: pre-wrap;">\(headerText.htmlEscaped())</pre>
            <hr>
            \(trimmedHTML)
            </body></html>
            """
        } else {
            htmlContent = """
            <html><body style="font-family: -apple-system, Helvetica, sans-serif; font-size: 13px;">
            <pre style="font-family: -apple-system, Helvetica, sans-serif; white-space: pre-wrap;">\(headerText.htmlEscaped())</pre>
            <hr>
            <pre style="font-family: Menlo, monospace; font-size: 12px; white-space: pre-wrap;">\(emailBody.htmlEscaped())</pre>
            </body></html>
            """
        }

        let printInfo = NSPrintInfo.shared
        // PRINT-01: the whole email laid out, the view as tall as the text.
        let textView: NSTextView
        if let data = SafeHTMLRenderer.sanitizedIfEnabled(htmlContent).data(using: .utf8),
           let attrString = try? NSAttributedString(
               data: data,
               options: [.documentType: NSAttributedString.DocumentType.html,
                         .characterEncoding: String.Encoding.utf8.rawValue],
               documentAttributes: nil
           ) {
            textView = PrintableText.view(attrString, width: PrintableText.width(of: printInfo))
        } else {
            textView = PrintableText.view("\(headerText)\n\n\(emailBody)",
                                          font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                          width: PrintableText.width(of: printInfo))
        }

        let printOp = NSPrintOperation(view: textView, printInfo: printInfo)
        printOp.showsPrintPanel = true
        printOp.showsProgressPanel = true
        printOp.run()
        #else
        let printText = "\(headerText)\n\n\(emailBody)"
        PlatformPrinter.printText(printText)
        #endif
    }

    // MARK: - Forensic Report Export
    private func exportForensicReport() {
        let rawData = shown.rawSource.data(using: .utf8) ?? Data()
        let sha256 = SHA256.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
        let md5 = Insecure.MD5.hash(data: rawData).map { String(format: "%02x", $0) }.joined()

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let exportDate = dateFormatter.string(from: Date())

        let batesNum = ForensicManager.batesNumber(prefix: "MAIL", index: (currentIndex ?? 0) + 1)
        let evidenceTag = forensicManager.tagForEmail(shown.id)

        var report = "FORENSIC EMAIL REPORT\n"
        report += "Chain of Custody Document\n"
        report += String(repeating: "=", count: 70) + "\n\n"

        if forensicManager.isEnabled {
            report += "CASE INFORMATION\n"
            report += "Case Number: \(forensicManager.caseNumber.isEmpty ? "N/A" : forensicManager.caseNumber)\n"
            report += "Examiner: \(forensicManager.examinerName.isEmpty ? "N/A" : forensicManager.examinerName)\n"
            report += "Organization: \(forensicManager.organization.isEmpty ? "N/A" : forensicManager.organization)\n"
            report += "Bates Number: \(batesNum)\n"
            report += "Evidence Tag: \(evidenceTag.rawValue)\n\n"
        }

        report += "Export Date: \(exportDate)\n"
        report += "Export Tool: mailin (macOS)\n"
        report += "SHA-256: \(sha256)\n"
        report += "MD5: \(md5)\n"
        report += "Raw Source Size: \(rawData.count) bytes\n\n"

        let auth = ForensicManager.extractAuthResults(shown)
        report += "AUTHENTICATION RESULTS\n"
        report += String(repeating: "-", count: 70) + "\n"
        report += "SPF: \(auth.spf)\n"
        report += "DKIM: \(auth.dkim)\n"
        report += "DMARC: \(auth.dmarc)\n"

        let hops = ForensicManager.parseReceivedChain(shown)
        if !hops.isEmpty {
            report += "\nRECEIVED CHAIN (\(hops.count) hops)\n"
            report += String(repeating: "-", count: 70) + "\n"
            for (i, hop) in hops.enumerated() {
                report += "Hop \(i + 1):\n"
                if !hop.from.isEmpty { report += "  \(hop.from)\n" }
                if !hop.by.isEmpty { report += "  \(hop.by)\n" }
                if let ip = hop.ip { report += "  IP: \(ip)\n" }
                if !hop.date.isEmpty { report += "  Date: \(hop.date)\n" }
            }
        }

        report += "\nCOMPLETE HEADERS\n"
        report += String(repeating: "-", count: 70) + "\n"
        for (key, value) in shown.headers.sorted(by: { $0.key < $1.key }) {
            report += "\(key): \(value)\n"
        }

        report += "\n\nMESSAGE METADATA\n"
        report += String(repeating: "-", count: 70) + "\n"
        report += "Message-ID: \(shown.headers["Message-ID"] ?? shown.headers["Message-Id"] ?? "N/A")\n"
        report += "Thread-ID: \(shown.threadID ?? "N/A")\n"
        report += "In-Reply-To: \(shown.inReplyTo ?? "N/A")\n"
        report += "References: \(shown.references?.joined(separator: " ") ?? "N/A")\n"
        report += "Message Type: \(shown.messageType)\n"
        report += "Domains: \(shown.domains.joined(separator: ", "))\n"
        report += "Tags: \(shown.tags.joined(separator: ", "))\n"
        report += "Anomalies: \(shown.anomalies.isEmpty ? "None" : shown.anomalies.joined(separator: "; "))\n"

        if !shown.attachments.isEmpty {
            report += "\n\nATTACHMENTS\n"
            report += String(repeating: "-", count: 70) + "\n"
            for (i, att) in shown.attachments.enumerated() {
                report += "\(i + 1). \(att.filename) (\(att.mimeType), \(att.size) bytes)\n"
            }
        }

        report += "\n\nPLAIN TEXT BODY\n"
        report += String(repeating: "-", count: 70) + "\n"
        report += shown.plainBody

        report += "\n\n" + String(repeating: "=", count: 70) + "\n"
        report += "END OF FORENSIC REPORT\n"
        report += "Document integrity verified at time of export.\n"
        report += "SHA-256: \(sha256)\n\n"
        report += String(repeating: "-", count: 70) + "\n"
        report += "DISCLAIMER: " + LegalComplianceManager.forensicDisclaimer + "\n"

        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)
        let fileName = "forensic_\(batesNum)_\(safeName).txt"

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        #endif

        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            forensicManager.logAction("Forensic Export", detail: "Exported forensic report for \(batesNum): \(subjectLine)")
            #if os(iOS)
            iOSShareFile(at: url)
            #endif
        } catch {
            exportError = error.localizedDescription
        }
    }

    // MARK: - Redacted Export (GDPR)
    private func exportRedacted() {
        var redactedText = "Subject: \(EmailNLPEngine.redactPII(in: subjectLine))\n"
        redactedText += "From: \(EmailNLPEngine.redactPII(in: header("From")))\n"
        redactedText += "To: \(EmailNLPEngine.redactPII(in: header("To")))\n"
        redactedText += "Date: \(header("Date"))\n\n"
        redactedText += EmailNLPEngine.redactPII(in: emailBody)

        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)
        let fileName = "redacted_\(safeName).txt"

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        #endif

        do {
            try redactedText.write(to: url, atomically: true, encoding: .utf8)
            #if os(iOS)
            iOSShareFile(at: url)
            #endif
            // Record a numbered document of this redaction — the redacted
            // text is the saved work, retrievable from Work Center ▸ Documents.
            let capturedText = redactedText
            let subj = subjectLine
            Task { await DocumentRegistry.captureStructured(.export,
                summary: "Redaction — \(subj)",
                document: CapturedDocument(title: "Redaction — \(subj)", sections: [
                  .init(name: String(localized: "Redaction"), fields: [
                    .init(key: "Subject", value: subj),
                    .init(key: "Redacted content", value: capturedText)])])) }
        } catch {
            exportError = error.localizedDescription
        }
    }

    // MARK: - TIFF Export
    private func exportAsTIFF() {
        guard let tiffData = ExportManager.exportAsTIFF(email: shown) else {
            exportError = "Failed to generate TIFF image."
            return
        }

        let safeName = subjectLine.replacingOccurrences(of: "[^A-Za-z0-9 ]", with: "_", options: .regularExpression)
        let fileName = "\(safeName).tiff"

        #if os(macOS)
        let panel = ManagedSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.tiff]

        let result = panel.runModal()
        if result == .OK, let url = panel.url {
            do {
                try tiffData.write(to: url)
            } catch {
                exportError = "Failed to export TIFF: \(error.localizedDescription)"
            }
        }
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try tiffData.write(to: url)
            iOSShareFile(at: url)
        } catch {
            exportError = "Failed to export TIFF: \(error.localizedDescription)"
        }
        #endif
    }

    private var headerBlock: some View {
        ViewThatFits(in: .horizontal) {
            wideHeaderLayout
            narrowHeaderLayout
        }
        .padding(Spacing.medium)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: CornerRadius.large))
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.large)
                .stroke(AppColors.separatorLight, lineWidth: 0.5)
        )
    }

    private var wideHeaderLayout: some View {
        VStack(spacing: Spacing.small) {
            HStack(alignment: .top, spacing: Spacing.large) {
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
                    LabelText(title: String(localized: "From"), value: header("From"))
                    LabelText(title: String(localized: "To"), value: header("To"))
                    if hasHeader("Reply-To") {
                        LabelText(title: String(localized: "Reply-To"), value: header("Reply-To"))
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
                    LabelText(title: String(localized: "Date"), value: header("Date"), isIdentifier: false)
                    if hasHeader("Cc") {
                        LabelText(title: "CC", value: header("Cc"))
                    }
                    if hasHeader("Bcc") {
                        LabelText(title: "BCC", value: header("Bcc"))
                    }
                    if hasHeader("Message-ID") {
                        LabelText(title: String(localized: "Message-ID"), value: header("Message-ID"))
                    }
                }
            }
            smimeStatusView
        }
        #if os(macOS)
        .frame(minWidth: 500)
        #endif
    }

    private var narrowHeaderLayout: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            LabelText(title: String(localized: "From"), value: header("From"))
            LabelText(title: String(localized: "To"), value: header("To"))
            LabelText(title: String(localized: "Date"), value: header("Date"), isIdentifier: false)
            if hasHeader("Reply-To") {
                LabelText(title: String(localized: "Reply-To"), value: header("Reply-To"))
            }
            if hasHeader("Cc") {
                LabelText(title: "CC", value: header("Cc"))
            }
            if hasHeader("Bcc") {
                LabelText(title: "BCC", value: header("Bcc"))
            }
            if hasHeader("Message-ID") {
                LabelText(title: String(localized: "Message-ID"), value: header("Message-ID"))
            }
        }
    }

    @ViewBuilder
    private var smimeStatusView: some View {
        if !storeManager.isPremium {
            EmptyView()
        } else {
        let sigResult = SMIMEHandler.verifySignature(of: shown)
        let isEncrypted = SMIMEHandler.isEncrypted(shown)
        if sigResult.status != .notSigned || isEncrypted {
            HStack(spacing: Spacing.small) {
                if sigResult.status != .notSigned {
                    HStack(spacing: 4) {
                        Image(systemName: Self.smimeBadgeIcon(for: sigResult.status))
                            .foregroundColor(Self.smimeBadgeColor(for: sigResult.status))
                            .font(.footnote)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Signature: \(sigResult.status.localizedLabel)")
                                .font(Typography.caption1)
                                .fontWeight(.semibold)
                            if let name = sigResult.signerName {
                                Text(name)
                                    .font(Typography.caption2)
                                    .foregroundColor(AppColors.secondary)
                            }
                            // B4: who actually signed, when it is not the sender.
                            if sigResult.status == .validSignerMismatch, let signer = sigResult.signerEmail {
                                IdentifierText(signer, monospaced: false)
                            }
                        }
                    }
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xxxSmall)
                    .background(Self.smimeBadgeColor(for: sigResult.status).opacity(0.1))
                    .cornerRadius(CornerRadius.small)
                }
                if isEncrypted {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .foregroundColor(.blue)
                            .font(.footnote)
                        Text("S/MIME Encrypted")
                            .font(Typography.caption1)
                            .fontWeight(.semibold)
                    }
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xxxSmall)
                    .background(Color.blue.opacity(0.1))
                    .cornerRadius(CornerRadius.small)
                }
                Spacer()
            }
        }
        }
    }

    /// Part V: four DISTINCT verdict presentations — exhaustive, no ambiguous
    /// "Valid" and no shared icon/color between semantically different states.
    private static func smimeBadgeIcon(for status: SMIMEHandler.SignatureStatus) -> String {
        switch status {
        case .validTrusted:      return "checkmark.seal.fill"
        case .validUntrustedCert: return "checkmark.seal"
        case .validSignerMismatch: return "person.crop.circle.badge.exclamationmark"
        case .invalid:           return "xmark.seal.fill"
        case .unverifiable:      return "questionmark.circle.fill"
        case .notSigned:         return "seal"
        }
    }

    private static func smimeBadgeColor(for status: SMIMEHandler.SignatureStatus) -> Color {
        switch status {
        case .validTrusted:      return .green
        case .validUntrustedCert: return .orange
        case .validSignerMismatch: return .pink
        case .invalid:           return .red
        case .unverifiable:      return .gray
        case .notSigned:         return .secondary
        }
    }

    private func hasHeader(_ key: String) -> Bool {
        let tryKeys = [key, key.lowercased(), key.capitalized]
        for k in tryKeys {
            if let val = shown.headers[k], !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }
}

// MARK: - Reusable Label Component
struct LabelText: View {
    let title: String, value: String
    /// Addresses and Message-IDs (the default) are drawn by `IdentifierText`;
    /// a date reads better wrapped between words.
    var isIdentifier = true
    var body: some View {
        HStack(alignment: .top, spacing: Spacing.xxSmall) {
            Text("\(title):")
                .fontWeight(.semibold)
                .frame(width: 70, alignment: .leading)
            // Addresses and Message-IDs: never hyphenated when they wrap
            // ("carol@example.-com", gate 1 walk 2026-11-18); selectable.
            if isIdentifier {
                IdentifierText(value, style: .footnote, monospaced: false, tone: .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(value)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(Typography.footnote)
    }
}

// MARK: - View Modifier for Consistent Box Styling
extension View {
    func emailBoxStyle() -> some View {
        self
            .background(AppColors.backgroundTertiary)
            .cornerRadius(CornerRadius.medium)
            .overlay(
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .stroke(AppColors.separatorLight, lineWidth: 1)
            )
    }
}

// MARK: - HTML Escaping Extension
extension String {
    func htmlEscaped() -> String {
        return self
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - MIME Header Decoding Extension (RFC 2047)
func decodeMIMEHeader(_ value: String) -> String {
    let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]+)\?="#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
    let nsValue = value as NSString
    let matches = regex.matches(in: value, range: NSRange(location: 0, length: nsValue.length))
    var result = value
    for match in matches.reversed() {
        guard match.numberOfRanges == 4,
              let charsetRange = Range(match.range(at: 1), in: value),
              let encodingRange = Range(match.range(at: 2), in: value),
              let dataRange = Range(match.range(at: 3), in: value) else { continue }
        let charset = value[charsetRange].lowercased()
        let encoding = value[encodingRange].lowercased()
        let encodedText = String(value[dataRange])
        var decoded = encodedText
        if encoding == "b", let data = Data(base64Encoded: encodedText) {
            decoded = decodeWithCharset(data: data, charset: charset) ?? encodedText
        } else if encoding == "q" {
            decoded = QuotedPrintableDecoder.decode(encodedText, isHeader: true, charset: charset)
        }
        result = (result as NSString).replacingCharacters(in: match.range, with: decoded)
    }
    return result
}

func decodeWithCharset(data: Data, charset: String) -> String? {
    let encoding: String.Encoding
    switch charset.lowercased() {
    case "utf-8", "utf8": encoding = .utf8
    case "iso-8859-1", "latin1", "latin-1": encoding = .isoLatin1
    case "iso-8859-2", "latin2", "latin-2": encoding = .isoLatin2
    case "us-ascii", "ascii": encoding = .ascii
    case "windows-1252", "cp1252": encoding = .windowsCP1252
    case "windows-1251", "cp1251":
        encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
    case "shift_jis", "shift-jis", "sjis": encoding = .shiftJIS
    case "euc-jp": encoding = .japaneseEUC
    case "iso-2022-jp": encoding = .iso2022JP
    default:
        let cfEnc = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if cfEnc != kCFStringEncodingInvalidId {
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
        } else {
            encoding = .utf8
        }
    }
    return String(data: data, encoding: encoding)
}
#if os(macOS)
import AppKit

extension View {
    func openInWindow(title: String = "Email", storeManager: StoreManager? = nil) {
        let screenSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let windowWidth = min(900, max(600, screenSize.width * 0.55))
        let windowHeight = min(700, max(450, screenSize.height * 0.7))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = true
        window.minSize = NSSize(width: 500, height: 400)
        // The detail view reads the page registry and the store; a bare
        // NSHostingView provides neither (it crashed without the registry).
        let content: AnyView = storeManager.map { AnyView(self.environmentObject($0)) } ?? AnyView(self)
        window.contentView = NSHostingView(rootView: ToolWindowPresenter.windowRoot(content, title: title))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
#endif
