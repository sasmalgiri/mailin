@testable import ArchiveCore
import SwiftUI

struct WelcomeHubView: View {
    @ObservedObject private var personaManager = PersonaManager.shared
    @EnvironmentObject private var storeManager: StoreManager
    /// A1: this is Page 1's empty state, and Page 1 may not advertise other
    /// pages' features. Before this the showcase listed AI Intelligence,
    /// Forensics & Legal and Security & Detection unconditionally — so a
    /// Page-1-only install was shown, on its very first screen, a catalogue of
    /// things it had deliberately not enabled. The registry decides what
    /// appears; the Page Activation Sheet remains the place to see the full
    /// matrix and opt in.
    @Environment(ModuleRegistry.self) private var modules
    var onOpenArchive: () -> Void
    var onBrowseFiles: () -> Void

    @State private var showPersonaSwitcher = false
    @State private var animateCards = false

    private var persona: PersonaManager.Persona { personaManager.selectedPersona }

    var body: some View {
        #if os(iOS)
        iOSLayout
        #else
        macOSLayout
        #endif
    }

    // MARK: - macOS Layout

    #if os(macOS)
    private var macOSLayout: some View {
        ScrollView {
            VStack(spacing: 0) {
                heroSection
                    .padding(.bottom, Spacing.large)

                quickActionsBar
                    .padding(.horizontal, Spacing.xLarge)
                    .padding(.bottom, Spacing.large)

                featureShowcase
                    .padding(.horizontal, Spacing.xLarge)
                    .padding(.bottom, Spacing.large)

                supportedFormatsSection
                    .padding(.bottom, Spacing.medium)

                privacyFooter
                    .padding(.bottom, Spacing.xLarge)
            }
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .background(AppColors.backgroundPrimary)
        .onAppear { withAnimation(.easeOut(duration: 0.5).delay(0.15)) { animateCards = true } }
    }
    #endif

    // MARK: - iOS Layout

    #if os(iOS)
    private var iOSLayout: some View {
        ScrollView {
            VStack(spacing: 0) {
                heroSection
                    .padding(.bottom, Spacing.medium)

                quickActionsBar
                    .padding(.horizontal, Spacing.medium)
                    .padding(.bottom, Spacing.large)

                featureShowcase
                    .padding(.horizontal, Spacing.medium)
                    .padding(.bottom, Spacing.large)

                supportedFormatsSection
                    .padding(.bottom, Spacing.medium)

                privacyFooter
                    .padding(.bottom, Spacing.large)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onAppear { withAnimation(.easeOut(duration: 0.5).delay(0.15)) { animateCards = true } }
    }
    #endif

    // MARK: - Hero Section

    private var heroSection: some View {
        VStack(spacing: Spacing.small) {
            Spacer().frame(height: Spacing.large)

            Image(systemName: "envelope.badge.shield.half.filled")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(persona.accentColor.gradient)
                .shadow(color: persona.accentColor.opacity(0.3), radius: 12, y: 4)

            Text("mailin")
                .font(.system(.largeTitle, design: .rounded))
                .fontWeight(.bold)

            Text(personaManager.config.welcomeTitle)
                .font(Typography.title3)
                .foregroundStyle(persona.accentColor)

            // §3.3 R1 (owner, 2026-09-28): personas re-shape the app around
            // Page 3 work (forensic, legal, journalist, researcher). With only
            // the Archive page on there is nothing for a persona to switch,
            // so the chooser appears once Professional Workflows is enabled.
            if modules.isEnabled(.professional) {
                Button {
                    showPersonaSwitcher = true
                } label: {
                    HStack(spacing: Spacing.xxSmall) {
                        Image(systemName: persona.icon)
                        Text(persona.displayName)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                    }
                    .font(Typography.caption1)
                    .foregroundStyle(persona.accentColor)
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xxSmall)
                    .background(persona.accentColor.opacity(0.1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showPersonaSwitcher) {
                    personaSwitcherSheet
                }
            }

            // Discoverable upgrade entry — the paywall was previously only
            // reachable via Settings, which App Review (and users) missed.
            if let upgradeTitle = Self.upgradeTitle(for: storeManager.effectiveTier) {
                Button {
                    storeManager.showPaywall = true
                } label: {
                    HStack(spacing: Spacing.xxSmall) {
                        Image(systemName: "sparkles")
                        Text(upgradeTitle)
                    }
                    .font(Typography.caption1.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xxSmall)
                    .background(
                        LinearGradient(colors: [.blue, .purple],
                                       startPoint: .leading, endPoint: .trailing)
                    )
                    .clipShape(Capsule())
                    .shadow(color: .purple.opacity(0.3), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unlock Pro — view subscription options")
            }

            // Primary, not secondary: the audit measured this line under 4.5:1 (CLOSE-06).
            Text(personaManager.config.emptyStateMessage)
                .font(Typography.subheadline)
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.top, Spacing.xxSmall)
        }
        .padding(.horizontal, Spacing.medium)
    }

    // MARK: - Quick Actions

    private var quickActionsBar: some View {
        HStack(spacing: Spacing.small) {
            Button(action: onOpenArchive) {
                Label("Open Email Archive", systemImage: "folder.badge.plus")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button(action: onBrowseFiles) {
                Label("Browse Files", systemImage: "doc.badge.plus")
                    .font(.body)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    // MARK: - Feature Showcase

    private var featureShowcase: some View {
        VStack(spacing: Spacing.medium) {
            ForEach(Array(orderedCategories.enumerated()), id: \.element.title) { index, category in
                featureCategorySection(category, index: index)
            }

            if storeManager.effectiveTier < .professional {
                inAppPurchasesSection
            }
        }
    }

    // MARK: - In-App Purchases (visible section, matches category styling)

    private var inAppPurchasesSection: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(spacing: Spacing.xSmall) {
                Image(systemName: "crown")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.readableYellow)
                Text("In-App Purchases")
                    .font(Typography.headline)
                Text("UPGRADE")
                    .font(.system(.caption2, design: .rounded).weight(.bold))
                    .foregroundColor(.purple)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.purple.opacity(0.12))
                    .clipShape(Capsule())
            }

            LazyVGrid(columns: featureColumns, spacing: Spacing.xSmall) {
                purchaseCard(icon: "person", color: .blue,
                             name: String(localized: "mailin Personal"),
                             tagline: String(localized: "Monthly · yearly · lifetime"))
                purchaseCard(icon: "briefcase", color: .purple,
                             name: String(localized: "mailin Professional"),
                             tagline: String(localized: "All features · monthly, yearly, lifetime"))
            }
        }
        .opacity(animateCards ? 1 : 0)
        .offset(y: animateCards ? 0 : 12)
        .animation(.easeOut(duration: 0.4).delay(0.24), value: animateCards)
    }

    private func purchaseCard(icon: String, color: Color, name: String, tagline: String) -> some View {
        Button {
            storeManager.showPaywall = true
        } label: {
            HStack(spacing: Spacing.xSmall) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(color.gradient)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    Text(tagline)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(Spacing.xSmall)
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .background(Color(.secondarySystemGroupedBackground))
            #else
            .background(AppColors.backgroundSecondary.opacity(0.7))
            #endif
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name) — view purchase options")
    }

    private func featureCategorySection(_ category: FeatureCategory, index: Int) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(spacing: Spacing.xSmall) {
                Image(systemName: category.icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(category.color)
                Text(category.title)
                    .font(Typography.headline)
                if category.isPrimary {
                    // Primary text on the tinted capsule: the persona colour on
                    // its own 12 % tint failed contrast (CLOSE-06).
                    Text("FOR YOU")
                        .font(.system(.caption2, design: .rounded).weight(.bold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(persona.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                }
            }

            LazyVGrid(columns: featureColumns, spacing: Spacing.xSmall) {
                ForEach(category.features) { feature in
                    featureCard(feature)
                }
            }
            // The grid is announced by its section's name (it had no description).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(category.title)
        }
        .opacity(animateCards ? 1 : 0)
        .offset(y: animateCards ? 0 : 12)
        .animation(.easeOut(duration: 0.4).delay(Double(index) * 0.08), value: animateCards)
    }

    private var featureColumns: [GridItem] {
        #if os(iOS)
        [GridItem(.flexible(), spacing: Spacing.xSmall), GridItem(.flexible(), spacing: Spacing.xSmall)]
        #else
        [GridItem(.flexible(), spacing: Spacing.xSmall),
         GridItem(.flexible(), spacing: Spacing.xSmall),
         GridItem(.flexible(), spacing: Spacing.xSmall)]
        #endif
    }

    private func featureCard(_ feature: FeatureItem) -> some View {
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: feature.icon)
                .font(.body)
                .foregroundStyle(feature.color.gradient)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(feature.name)
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(feature.tagline)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(Spacing.xSmall)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .background(Color(.secondarySystemGroupedBackground))
        #else
        .background(AppColors.backgroundSecondary.opacity(0.7))
        #endif
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium))
    }

    // MARK: - Supported Formats

    private var supportedFormatsSection: some View {
        VStack(spacing: Spacing.xSmall) {
            Text("SUPPORTED FORMATS")
                .font(.system(.caption2, design: .rounded).weight(.semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.5)

            // One row when it fits; otherwise two, never a chip squeezed to
            // "MBO/X" or cut off at the screen edge (iPhone 17e, 2026-11-18).
            ViewThatFits(in: .horizontal) {
                formatChipRow(HomeSupportedFormats.names)
                VStack(spacing: Spacing.xSmall) {
                    formatChipRow(Array(HomeSupportedFormats.names.prefix(5)))
                    formatChipRow(Array(HomeSupportedFormats.names.dropFirst(5)))
                }
            }
        }
    }

    private func formatChipRow(_ names: [String]) -> some View {
        HStack(spacing: Spacing.xSmall) {
            ForEach(names, id: \.self) { fmt in
                Text(fmt)
                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                #if os(iOS)
                    .background(Color(.tertiarySystemFill))
                #else
                    .background(AppColors.backgroundSecondary)
                #endif
                    .clipShape(RoundedRectangle(cornerRadius: CornerRadius.small))
            }
        }
    }

    // MARK: - Privacy Footer

    private var privacyFooter: some View {
        HStack(spacing: Spacing.xxSmall) {
            Image(systemName: "lock.shield.fill")
                .foregroundColor(.readableGreen)
            Text("On-device by default. Zero tracking. No account required.")
                .foregroundColor(.secondary)
        }
        .font(Typography.caption1)
    }

    // MARK: - Persona Switcher Sheet

    private var personaSwitcherSheet: some View {
        NavigationStack {
            List {
                ForEach(PersonaManager.Persona.pickableCases, id: \.rawValue) { p in
                    Button {
                        personaManager.switchPersona(to: p)
                        showPersonaSwitcher = false
                    } label: {
                        HStack(spacing: Spacing.small) {
                            Image(systemName: p.icon)
                                .font(.title3)
                                .foregroundColor(p.accentColor)
                                .frame(width: 32)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.displayName)
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.primary)
                                Text(p.tagline)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }

                            Spacer()

                            if p == persona {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(p.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Switch Persona")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showPersonaSwitcher = false }
                }
            }
        }
        #if os(macOS)
        .frame(width: 420, height: 380)
        #endif
    }

    // MARK: - Feature Data Model

    private struct FeatureItem: Identifiable {
        let id = UUID()
        let icon: String
        let name: String
        let tagline: String
        let color: Color
    }

    private struct FeatureCategory: Identifiable {
        var id: String { title }
        let icon: String
        let title: String
        let color: Color
        let isPrimary: Bool
        /// The page that owns these features. `.archive` is always shown;
        /// everything else appears only while its page is enabled.
        let owner: AppModule
        let features: [FeatureItem]
    }

    // MARK: - Persona-Ordered Categories

    private var orderedCategories: [FeatureCategory] {
        // Only categories whose owning page is on. Archive is always on, so
        // Page 1's empty state is never empty.
        let all = [archiveCategory, analysisCategory, forensicsCategory,
                   securityCategory, exportCategory, aiCategory]
            .filter { $0.owner == .archive || modules.isEnabled($0.owner) }

        let primaryOrder = personaPrimaryCategoryOrder
        var ordered: [FeatureCategory] = []
        for title in primaryOrder {
            if let cat = all.first(where: { $0.title == title }) {
                ordered.append(FeatureCategory(icon: cat.icon, title: cat.title, color: cat.color,
                                               isPrimary: true, owner: cat.owner, features: cat.features))
            }
        }
        for cat in all where !primaryOrder.contains(cat.title) {
            ordered.append(cat)
        }
        return ordered
    }

    private var personaPrimaryCategoryOrder: [String] {
        switch persona {
        case .forensic:   return [String(localized: "Forensics & Legal"), String(localized: "Security & Detection")]
        case .legal:      return [String(localized: "Forensics & Legal"), String(localized: "Analysis & Insights")]
        case .itAdmin:    return [String(localized: "Security & Detection"), String(localized: "Analysis & Insights")]
        case .journalist: return [String(localized: "AI Intelligence"), String(localized: "Analysis & Insights")]
        case .researcher: return [String(localized: "Analysis & Insights"), String(localized: "Export & Reports")]
        case .personal:   return [String(localized: "AI Intelligence"), String(localized: "Export & Reports")]
        case .general:    return [String(localized: "Analysis & Insights"), String(localized: "AI Intelligence")]
        }
    }

    // MARK: - Feature Categories

    /// Page 1's own capabilities — import, search, read, export. Always shown,
    /// because the Archive page is always on.
    private var archiveCategory: FeatureCategory {
        FeatureCategory(icon: "tray.full", title: String(localized: "Archive"), color: .blue, isPrimary: false, owner: .archive, features: [
            FeatureItem(icon: "magnifyingglass", name: String(localized: "Smart Search"), tagline: String(localized: "Boolean, regex, proximity"), color: .blue),
            FeatureItem(icon: "calendar.day.timeline.left", name: String(localized: "Email Timeline"), tagline: String(localized: "Chronological exploration"), color: .indigo),
            FeatureItem(icon: "paperclip", name: String(localized: "Attachments"), tagline: String(localized: "Read, preview and save"), color: .teal),
            FeatureItem(icon: "chart.xyaxis.line", name: String(localized: "Visual Analytics"), tagline: String(localized: "Charts, trends, patterns"), color: .purple),
            FeatureItem(icon: "chart.line.uptrend.xyaxis", name: String(localized: "Communication Patterns"), tagline: String(localized: "Volume and frequency"), color: .mint),
            FeatureItem(icon: "doc.on.doc", name: String(localized: "Duplicate Detection"), tagline: String(localized: "Exact and near-matches"), color: .gray),
            FeatureItem(icon: "square.and.arrow.up", name: String(localized: "Export"), tagline: String(localized: "mbox, PDF, CSV — round-trip verified"), color: .green),
        ])
    }

    /// Derived analysis that needs the AI Insights page's jobs. Sentiment,
    /// clustering and summarisation are not Archive facts — they are produced
    /// by models, and on a Page-1-only install nothing produces them.
    private var analysisCategory: FeatureCategory {
        FeatureCategory(icon: "chart.bar.xaxis", title: String(localized: "Analysis & Insights"), color: .blue, isPrimary: false, owner: .aiInsights, features: [
            FeatureItem(icon: "bubble.left.and.text.bubble.right", name: String(localized: "Sentiment Analysis"), tagline: String(localized: "Tone and emotion detection"), color: .orange),
            FeatureItem(icon: "rectangle.3.group", name: String(localized: "Topic Clusters"), tagline: String(localized: "Auto-grouped by subject"), color: .teal),
            FeatureItem(icon: "person.3", name: String(localized: "Relationship Graph"), tagline: String(localized: "Who talks to whom"), color: .pink),
            FeatureItem(icon: "arrow.triangle.branch", name: String(localized: "Thread Summarizer"), tagline: String(localized: "Conversation overviews"), color: .cyan),
        ])
    }

    private var forensicsCategory: FeatureCategory {
        FeatureCategory(icon: "shield.checkered", title: String(localized: "Forensics & Legal"), color: .orange, isPrimary: false, owner: .professional, features: [
            FeatureItem(icon: "number.square", name: String(localized: "Bates Numbering"), tagline: String(localized: "Legal production stamping"), color: .indigo),
            FeatureItem(icon: "checkmark.seal", name: String(localized: "Hash Verification"), tagline: String(localized: "MD5, SHA-1, SHA-256"), color: .orange),
            FeatureItem(icon: "list.clipboard", name: String(localized: "Audit Trail"), tagline: String(localized: "Tamper-evident HMAC chain"), color: .brown),
            FeatureItem(icon: "link", name: String(localized: "Chain of Custody"), tagline: String(localized: "Evidence tracking + PDF"), color: .blue),
            FeatureItem(icon: "tag", name: String(localized: "Evidence Tagging"), tagline: String(localized: "Relevant, privileged, flagged"), color: .green),
            FeatureItem(icon: "text.redaction", name: String(localized: "PII Redaction"), tagline: String(localized: "SSN, credit card, phone"), color: .red),
            FeatureItem(icon: "building.columns", name: String(localized: "eDiscovery Workflow"), tagline: String(localized: "End-to-end case management"), color: .indigo),
            FeatureItem(icon: "doc.text.magnifyingglass", name: String(localized: "Predictive Coding"), tagline: String(localized: "AI-assisted review (TAR)"), color: .purple),
            FeatureItem(icon: "checklist", name: String(localized: "GDPR Compliance"), tagline: String(localized: "Data protection reports"), color: .teal),
        ])
    }

    private var securityCategory: FeatureCategory {
        FeatureCategory(icon: "shield.lefthalf.filled", title: String(localized: "Security & Detection"), color: .red, isPrimary: false, owner: .professional, features: [
            FeatureItem(icon: "exclamationmark.shield", name: String(localized: "Phishing Detection"), tagline: String(localized: "Multi-signal risk scoring"), color: .red),
            FeatureItem(icon: "waveform.badge.exclamationmark", name: String(localized: "Anomaly Detection"), tagline: String(localized: "Frequency, timing, domains"), color: .orange),
            FeatureItem(icon: "eye.trianglebadge.exclamationmark", name: String(localized: "PII Exposure Scan"), tagline: String(localized: "Find sensitive data leaks"), color: .purple),
            FeatureItem(icon: "network", name: String(localized: "Header Forensics"), tagline: String(localized: "SPF, DKIM, DMARC analysis"), color: .teal),
            FeatureItem(icon: "exclamationmark.triangle", name: String(localized: "IOC Extractor"), tagline: String(localized: "IPs, URLs, hashes, domains"), color: .yellow),
            FeatureItem(icon: "bell.badge", name: String(localized: "Smart Alerts"), tagline: String(localized: "Proactive risk notifications"), color: .blue),
        ])
    }

    /// Legal load files and case reports belong to the Professional page; the
    /// plain formats (mbox, PDF, CSV) are Archive capabilities and live in
    /// `archiveCategory`, so a Page-1-only install still sees that it can
    /// export.
    private var exportCategory: FeatureCategory {
        FeatureCategory(icon: "square.and.arrow.up", title: String(localized: "Export & Reports"), color: .green, isPrimary: false, owner: .professional, features: [
            FeatureItem(icon: "person.text.rectangle", name: String(localized: "vCard Contacts"), tagline: String(localized: "Extract email contacts"), color: .blue),
            FeatureItem(icon: "calendar", name: String(localized: "ICS Calendar"), tagline: String(localized: "Export meeting events"), color: .orange),
            FeatureItem(icon: "doc.badge.gearshape", name: String(localized: "Concordance / Relativity"), tagline: String(localized: "Legal load file formats"), color: .indigo),
            FeatureItem(icon: "doc.zipper", name: String(localized: "MSG / PST Export"), tagline: String(localized: "Outlook-compatible output"), color: .teal),
            FeatureItem(icon: "doc.text.fill", name: String(localized: "Investigation Report"), tagline: String(localized: "Full case report as PDF"), color: .purple),
            FeatureItem(icon: "speedometer", name: String(localized: "Executive Dashboard"), tagline: String(localized: "High-level archive overview"), color: .mint),
        ])
    }

    private var aiCategory: FeatureCategory {
        FeatureCategory(icon: "sparkles", title: String(localized: "AI Intelligence"), color: .purple, isPrimary: false, owner: .aiInsights, features: [
            FeatureItem(icon: "bubble.left.and.bubble.right", name: String(localized: "AI Assistant"), tagline: String(localized: "Ask questions about emails"), color: .purple),
            FeatureItem(icon: "text.page.badge.magnifyingglass", name: String(localized: "AI Email Digest"), tagline: String(localized: "Auto-generated summaries"), color: .blue),
            FeatureItem(icon: "brain.head.profile", name: String(localized: "Smart Classification"), tagline: String(localized: "Auto-categorize emails"), color: .indigo),
            FeatureItem(icon: "tag.fill", name: String(localized: "Auto-Tagger"), tagline: String(localized: "Intelligent label assignment"), color: .orange),
            FeatureItem(icon: "gearshape.2", name: String(localized: "Automation Rules"), tagline: String(localized: "If-then workflow engine"), color: .teal),
            FeatureItem(icon: "mic", name: String(localized: "Voice Assistant"), tagline: String(localized: "Speak to search and ask"), color: .pink),
            FeatureItem(icon: "globe", name: String(localized: "Translation"), tagline: String(localized: "Detect and translate languages"), color: .cyan),
            FeatureItem(icon: "wand.and.stars", name: String(localized: "Custom AI Experts"), tagline: String(localized: "Define your own specialists"), color: .mint),
        ])
    }

    /// The upgrade button's title, or nil when nothing is left to buy. Decided
    /// from the tier the app actually grants: checking the purchased tier
    /// showed "Upgrade to Professional" to people who already have it through
    /// an enterprise licence or a TestFlight build.
    static func upgradeTitle(for tier: PurchaseTier) -> String? {
        switch tier {
        case .free: return String(localized: "See Plans")
        case .personal: return String(localized: "Upgrade to Professional")
        case .professional: return nil
        }
    }
}

/// The formats the home screen names — the SUPPORTED FORMATS chips and the
/// subtitle above them read this one list. Gate 1 walk 2026-11-18: the
/// subtitle said "Open an mbox or eml file…" while nine formats were listed
/// under it. Every name is a file type the importer opens
/// (`ParserFactory.allSupportedExtensions`); ZIP stands for the archives
/// mail arrives in (zip, tar, gz, 7z, rar).
enum HomeSupportedFormats {
    static let names = ["MBOX", "EML", "EMLX", "MSG", "PST", "OST", "OLM", "NSF", "ZIP"]

    /// "MBOX, EML, EMLX, MSG, PST, OST, OLM, NSF or ZIP" in the reader's language.
    static var sentenceList: String { names.formatted(.list(type: .or)) }
}
