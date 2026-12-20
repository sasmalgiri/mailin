@testable import ArchiveCore
//
//  AboutView.swift
//  mailin
//
//  Professional About window following Apple design standards
//

import SwiftUI

struct AboutView: View {
    @Environment(\.openURL) private var openURL
    @State private var showLegalSheet: LegalSheet?
    @ObservedObject private var migration = MigrationService.shared
    @State private var swiftDataCount: Int? = nil

    private enum LegalSheet: String, Identifiable {
        case privacy, terms, licenses, forensic, accessibility
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: Spacing.medium) {
                PlatformApp.appIconImage
                    .resizable()
                    .scaledToFit()
                    .frame(width: 128, height: 128)
                    .shadow(color: .black.opacity(0.1), radius: Shadows.large.radius, y: Shadows.large.y)

                VStack(spacing: Spacing.xxSmall) {
                    Text("mailin")
                        .font(Typography.largeTitle)

                    Text("Email Archive Analyzer")
                        .font(Typography.headline)
                        .foregroundColor(AppColors.secondary)
                }

                if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                   let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                    Text("Version \(version) (\(build))")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }

                #if ENTERPRISE_EDITION
                VStack(spacing: 2) {
                    Text("ENTERPRISE EDITION")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.indigo))
                    if let provenance = ManagedConfig.provenanceLine {
                        Text(provenance)
                            .font(Typography.caption2)
                            .foregroundColor(AppColors.secondary)
                    }
                    EnterpriseLicenseSection()
                }
                #endif

                if ManagedConfig.isManaged {
                    ManagedPolicySection()
                }

                // maxmailin SwiftData status — confirms the v2 storage layer
                // is wired and reachable from the UI.
                swiftDataStatusBadge
                // A11: Release-safe import measurement — the only way to get
                // Release-configuration throughput numbers for a real file.
                NavigationLink(destination: ImportMeasurementView()) {
                    Label("Measure an import…", systemImage: "gauge.with.dots.needle.33percent")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Import a file of your choosing into a temporary archive and read throughput, memory and on-disk numbers")
                .accessibilityIdentifier("about.measureImport")
            }
            .padding(.top, Spacing.xLarge)
            .padding(.bottom, Spacing.large)
            .adaptiveHeroBackground(colors: [.blue, .purple, .indigo, .cyan])

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.medium) {
                    featureRow(
                        icon: "gift.fill",
                        title: String(localized: "Free to Try, Flexible Upgrade"),
                        description: String(localized: "Monthly, yearly or a one-time lifetime purchase — choose what works for you.")
                    )
                    featureRow(
                        icon: "lock.shield.fill",
                        title: String(localized: "Privacy First"),
                        description: String(localized: "Zero data collection. Everything runs on your device; there is no cloud AI.")
                    )
                    featureRow(
                        icon: "swift",
                        title: String(localized: "Native Apple Technology"),
                        description: String(localized: "Built with SwiftUI and on-device AI. Fast, fluid, and truly native.")
                    )
                    featureRow(
                        icon: "brain.head.profile",
                        title: String(localized: "On-Device AI"),
                        description: String(localized: "Apple Intelligence and Apple's language frameworks on your device. Every answer lists the emails it came from.")
                    )
                    featureRow(
                        icon: "envelope.open.fill",
                        title: String(localized: "7 Format Support"),
                        description: String(localized: "MBOX, EML, EMLX, MSG, PST, OST, NSF — Gmail, Outlook, Thunderbird, Apple Mail, Lotus Notes.")
                    )
                    // V4-14 (A17): "no mail servers" is true only of the offline
                    // edition; the connected edition says what it really does.
                    let privacyClaim = EditionPrivacyClaim.current()
                    featureRow(
                        icon: "lock.shield.fill",
                        title: privacyClaim.title,
                        description: privacyClaim.detail
                    )
                    // D1: state what the PLATFORM enforces for this build, read
                    // from its own signed entitlements — not what the app
                    // intends. The line above is a description; this one is
                    // evidence, and it says so plainly when the sandbox is not
                    // what is doing the enforcing.
                    featureRow(
                        icon: NoNetworkAttestation.verdict().networkIsStructurallyImpossible
                            ? "checkmark.seal.fill" : "info.circle",
                        title: String(localized: "Verified for this build"),
                        description: NoNetworkAttestation.verdict().summary
                    )
                    featureRow(
                        icon: "chart.bar.fill",
                        title: String(localized: "Analytics Dashboard"),
                        description: String(localized: "Volume timelines, top contacts, heatmaps, network graphs, and exportable reports.")
                    )
                }
                .padding(.horizontal, Spacing.large)
                .padding(.vertical, Spacing.medium)
                .adaptiveCard(cornerRadius: CornerRadius.large)
            }

            Divider()

            VStack(spacing: Spacing.small) {
                HStack(spacing: Spacing.medium) {
                    Button("Privacy Policy") { showLegalSheet = .privacy }
                        .font(Typography.caption1)
                    Button("Terms of Use") { showLegalSheet = .terms }
                        .font(Typography.caption1)
                    Button("Licenses") { showLegalSheet = .licenses }
                        .font(Typography.caption1)
                }
                #if os(macOS)
                .buttonStyle(.link)
                #else
                .buttonStyle(.borderless)
                #endif

                HStack(spacing: Spacing.medium) {
                    Button("Forensic Disclaimer") { showLegalSheet = .forensic }
                        .font(Typography.caption2)
                    Button("Accessibility") { showLegalSheet = .accessibility }
                        .font(Typography.caption2)
                }
                #if os(macOS)
                .buttonStyle(.link)
                #else
                .buttonStyle(.borderless)
                #endif

                #if !ENTERPRISE_EDITION
                Button("Rate mailin on the App Store") {
                    guard let url = URL(string: "https://apps.apple.com/app/id6767245397?action=write-review") else { return }
                    openURL(url)
                }
                #if os(macOS)
                .buttonStyle(.link)
                #else
                .buttonStyle(.borderless)
                #endif
                #endif

                Button("Contact Support") {
                    guard let url = URL(string: "mailto:sasmalgiri@gmail.com") else { return }
                    openURL(url)
                }
                #if os(macOS)
                .buttonStyle(.link)
                #else
                .buttonStyle(.borderless)
                #endif

                Text("\u{00A9} 2025-2026 Shrabani Sasmal. All rights reserved.")
                    .font(Typography.caption2)
                    .foregroundColor(AppColors.secondary)
            }
            .padding(.vertical, Spacing.medium)
        }
        #if os(macOS)
        .frame(width: 400, height: 560)
        #endif
        .background(AppColors.backgroundPrimary)
        .sheet(item: $showLegalSheet) { sheet in
            legalSheetContent(sheet)
        }
    }

    @ViewBuilder
    private func legalSheetContent(_ sheet: LegalSheet) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    // D-3: the legal texts stay English; a translated line says so.
                    if sheet != .accessibility { LegalEnglishNoticeView() }
                    Text(textForSheet(sheet))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(Spacing.medium)
            }
            .navigationTitle(titleForSheet(sheet))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showLegalSheet = nil }
                }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 450)
        #endif
    }

    private func titleForSheet(_ sheet: LegalSheet) -> String {
        switch sheet {
        case .privacy: return String(localized: "Privacy Policy")
        case .terms: return String(localized: "Terms of Use")
        case .licenses: return String(localized: "Third-Party Notices")
        case .forensic: return String(localized: "Forensic Disclaimer")
        case .accessibility: return "Accessibility"
        }
    }

    private func textForSheet(_ sheet: LegalSheet) -> String {
        switch sheet {
        // V4-14: the connected edition's summary describes its mail connections.
        case .privacy: return LegalComplianceManager.privacyPolicyText()
        case .terms: return LegalComplianceManager.termsOfUseSummary
        case .licenses: return LegalComplianceManager.thirdPartyNotices
        case .forensic: return LegalComplianceManager.forensicDisclaimer
        case .accessibility: return Self.accessibilityStatement
        }
    }

    private static let accessibilityStatement = """
    ACCESSIBILITY STATEMENT

    mailin is committed to providing an accessible experience for all users.

    Supported Accessibility Features:
    • VoiceOver: All interactive elements have accessibility labels and hints
    • Dynamic Type: Text scales with system font size settings
    • Keyboard Navigation: Full keyboard support on macOS and iPad with external keyboard
    • Reduce Motion: Respects system reduce motion preference
    • High Contrast: Semantic colors adapt to increased contrast settings
    • Focus Indicators: Visible focus rings on interactive elements

    Known Limitations:
    • HTML email rendering may not be fully accessible for complex email layouts
    • Some chart visualizations in Analytics may have limited VoiceOver descriptions

    If you encounter accessibility barriers, please contact us:
    sasmalgiri@gmail.com

    We are committed to improving accessibility in every release.
    """

    @ViewBuilder
    private var swiftDataStatusBadge: some View {
        // Debug builds show a tappable badge that opens the v2 diagnostics
        // view. Release / App Store builds show a non-interactive status pill
        // so power users see that v2 storage is active, without exposing the
        // developer diagnostic panel.
        #if DEBUG
        NavigationLink(destination: SwiftDataDiagnosticsView()) {
            statusPill(interactive: true)
        }
        .buttonStyle(.plain)
        .task {
            swiftDataCount = (try? await EmailStore.shared.totalCount()) ?? 0
        }
        #else
        statusPill(interactive: false)
            .task {
                swiftDataCount = (try? await EmailStore.shared.totalCount()) ?? 0
            }
        #endif
    }

    private func statusPill(interactive: Bool) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "internaldrive").font(.caption)
                Text(statusText).font(.caption.weight(.medium))
                if interactive {
                    Image(systemName: "chevron.right").font(.caption2)
                }
            }
            .readableText(on: statusColor.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(statusColor.opacity(0.85)))

            if let count = swiftDataCount {
                let suffix = interactive ? " · tap to diagnose" : ""
                Text("\(count) emails in SwiftData store\(suffix)")
                    .font(.caption2)
                    .foregroundColor(AppColors.secondary)
            }
        }
    }

    private var statusText: String {
        switch migration.status {
        case .idle: return String(localized: "SwiftData v2: ready")
        case .checking: return String(localized: "SwiftData v2: checking…")
        case .migrating:
            let pct = Int(migration.progressFraction * 100)
            return "Migrating \(migration.migratedCount)/\(migration.totalCount) (\(pct)%)"
        case .completed: return String(localized: "SwiftData v2: active")
        case .skipped: return String(localized: "SwiftData v2: active")
        case .failed: return String(localized: "SwiftData v2: migration error")
        }
    }

    private var statusColor: Color {
        switch migration.status {
        case .failed: return .red
        case .migrating, .checking: return .orange
        default: return .green
        }
    }

    private func featureRow(icon: String, title: String, description: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            featureIcon(icon)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: Spacing.xxSmall) {
                Text(title)
                    .font(Typography.headline)
                Text(description)
                    .font(Typography.subheadline)
                    .foregroundColor(AppColors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    @ViewBuilder
    private func featureIcon(_ name: String) -> some View {
        if #available(macOS 15, iOS 18, *) {
            Image(systemName: name)
                .font(Typography.title2)
                .foregroundStyle(
                    MeshGradient(width: 2, height: 2, points: [
                        .init(0, 0), .init(1, 0),
                        .init(0, 1), .init(1, 1)
                    ], colors: [.blue, .purple, .indigo, .readableCyan])
                )
        } else {
            Image(systemName: name)
                .font(Typography.title2)
                .foregroundStyle(
                    .linearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
        }
    }
}

/// Enterprise (ENTERPRISE_TODO.md A-2, V-1): the role this device runs with,
/// what it allows, the organisation's data-loss rules, and any problem in the
/// configuration the MDM pushed.
private struct ManagedPolicySection: View {
    var body: some View {
        let role = OrgPolicy.role
        VStack(alignment: .leading, spacing: 4) {
            Text(ManagedConfig.orgName.map { String(localized: "Managed by \($0)") }
                 ?? String(localized: "Managed by your organization"))
                .font(Typography.caption1.weight(.semibold))
            Text("Your role: \(role.displayName) — \(role.summary)")
                .font(Typography.caption2)
                .foregroundColor(AppColors.secondary)
            if !ManagedConfig.allowExport {
                Text("Exporting and sharing are turned off by your organization.")
                    .font(Typography.caption2).foregroundColor(.readableOrange)
            }
            if !ManagedConfig.allowPrint {
                Text("Printing is turned off by your organization.")
                    .font(Typography.caption2).foregroundColor(.readableOrange)
            }
            ForEach(ManagedConfig.validationIssues, id: \.self) { issue in
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(Typography.caption2).foregroundColor(.readableOrange)
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("about.managedPolicy")
    }
}

#if ENTERPRISE_EDITION
/// The organization's license: what is in force, and a place to paste a key
/// when the organization does not push one through MDM.
private struct EnterpriseLicenseSection: View {
    @EnvironmentObject private var store: StoreManager
    @State private var entering = false
    @State private var key = ""
    @State private var note: String?

    var body: some View {
        VStack(spacing: Spacing.xxSmall) {
            Text(EnterpriseChannel.current.summary(for: store.license))
                .font(Typography.caption1)
                .foregroundColor(EnterpriseChannel.current.tier(for: store.license) == .professional ? AppColors.secondary : .readableOrange)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("about.license")
            // ENT4-03: the App Store listing needs no key (the purchase is the
            // licence), so it offers no key field; an MDM key still names the org.
            if ManagedConfig.licenseKey == nil, EnterpriseChannel.current.needsLicenseKey {
                if entering {
                    TextField(String(localized: "License key"), text: $key)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                        .frame(maxWidth: 320)
                        .onSubmit(apply)
                    HStack {
                        Button(String(localized: "Cancel")) { entering = false; key = "" }
                        Button(String(localized: "Use this key"), action: apply)
                            .keyboardShortcut(.defaultAction)
                            .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .controlSize(.small)
                } else {
                    Button(String(localized: "Enter license key…")) { entering = true }
                        .controlSize(.small)
                }
            }
            if let note { Text(note).font(Typography.caption2).foregroundColor(AppColors.secondary) }
        }
        .padding(.top, Spacing.xxSmall)
    }

    private func apply() {
        if let why = OrgPolicy.denial(.manageLicense) { note = why; return }   // enterprise role
        let result = store.enterLicenseKey(key)
        if case .invalid(let why) = result.status {
            note = why
        } else {
            note = nil
            entering = false
            key = ""
            ForensicManager.shared.logAction("Enterprise license key entered", detail: result.summary)
        }
    }
}
#endif

#Preview {
    AboutView()
}
