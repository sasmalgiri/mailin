@testable import ArchiveCore
//
//  ExportPreflight.swift
//  maxmailin
//
//  A8: the pre-flight sheet every export passes through, and the runner that
//  executes (and resumes) it.
//
//  Flow: a format button in `UnifiedExportSections` picks the destination,
//  builds an `ExportRequest` and hands it to `ExportRunCenter.requestPreflight`.
//  The run-center overlay presents `ExportPreflightSheet`, which shows what
//  will be written, where, with which folder layout / attachment / collision
//  choices, and how much space it needs against the destination's free
//  space. Start hands the request to `ExportJobRunner`, which streams the
//  export through `ArchiveExportService` and ends in an `ExportReceipt`.
//
//  Resume: formats whose partial output is safe to continue (per-message
//  folders, and single documents with no trailer) keep it on cancel or
//  error, and the receipt carries a `resumeRequest` whose `skipFirst` is the
//  number of messages already written. Resume re-runs the same request; the
//  writer steps over what exists and appends the rest, and the receipt's
//  hash covers the whole artifact.
//

import SwiftUI
import Foundation

// MARK: - Size estimate

struct ExportSizeEstimate: Equatable, Sendable {
    var messages: Int
    var estimatedBytes: Int64
    var freeBytes: Int64?
    var sampled: Int

    var missingBytes: Int64 {
        guard let freeBytes else { return 0 }
        return max(0, estimatedBytes - freeBytes)
    }
    var isInsufficient: Bool { missingBytes > 0 }
}

enum ExportSizeEstimator {
    static let sampleSize = 200

    /// Average stored size of a bounded sample × message count × format
    /// factor. Bounded work at any archive size; an estimate, never a promise.
    @MainActor
    static func estimate(request: ExportRequest, archive: ArchiveDataService = .shared) async -> ExportSizeEstimate? {
        let total: Int
        do { total = try await archive.count(scope: request.scope) } catch { return nil }
        let bounded = request.cap.map { min(total, $0) } ?? total

        var sample: [EmailSummary] = []
        switch request.scope {
        case .none:
            break
        case .explicit(let ids):
            let head = Array(ids.sorted { $0.uuidString < $1.uuidString }.prefix(sampleSize))
            sample = (try? await archive.summaries(ids: head)) ?? []
        case .query(let query, _):
            sample = (try? await archive.page(query: query, cursor: nil, limit: sampleSize).summaries) ?? []
        }
        let average: Double = sample.isEmpty ? 64 * 1024
            : Double(sample.reduce(0) { $0 + $1.sizeBytes }) / Double(sample.count)
        let estimated = Int64(average * Double(bounded) * request.format.sizeFactor)

        return ExportSizeEstimate(messages: bounded,
                                  estimatedBytes: estimated,
                                  freeBytes: freeBytes(at: request.destinationURL),
                                  sampled: sample.count)
    }

    static func freeBytes(at destination: URL) -> Int64? {
        let probe = StoragePlanner.nearestExistingDirectory(of: destination)
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return nil }
        return Int64(free)
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Sheet

/// The pre-flight sheet: what, where, how, and whether it fits.
struct ExportPreflightSheet: View {
    @State var request: ExportRequest
    let onStart: (ExportRequest) -> Void
    let onCancel: () -> Void

    @State private var estimate: ExportSizeEstimate?
    @State private var estimating = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            destinationSection
            if request.format.writesFolder || request.format == .mbox {
                optionsSection
            }
            spaceSection
            Divider()
            footer
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 440)
        #endif
        .task(id: request.options) { await refreshEstimate() }
        // A container of its own: an identifier on the plain stack was
        // pushed onto every child, replacing theirs, so Start, Space,
        // fidelity and hand-off could not be found by identifier.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.preflight")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.and.arrow.up.on.square")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.title).font(.headline)
                Text(countLine).font(.caption).foregroundStyle(.secondary)
                // OUT-01: what this format preserves, before Start.
                Text(LocalizedStringKey(request.format.fidelity.note))
                    .font(.caption2)
                    .foregroundStyle(request.format.fidelity == .mailPreserving ? AnyShapeStyle(.secondary) : AnyShapeStyle(.readableOrange))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.preflight.fidelity")
            }
        }
    }

    private var countLine: String {
        let n = estimate?.messages ?? request.emailCountHint
        var line: String
        let format = request.format.displayName
        if let n { line = n == 1 ? String(localized: "1 email as \(format)") : String(localized: "\(n) emails as \(format)") } else { line = format }
        if let cap = request.cap, let n, n >= cap { line += " — " + String(localized: "free tier writes the first \(cap)") }
        if request.skipFirst > 0 { line += " — " + String(localized: "resuming at message \(request.skipFirst + 1)") }
        return line
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Destination").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Image(systemName: request.isFolder ? "folder" : "doc")
                    .foregroundStyle(.secondary)
                Text(request.destinationURL.lastPathComponent)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let handOff = Self.sharesAfterWriting ? Self.handOffNote(for: request.destinationURL) : nil {
                // IPAD-09: never the app's internal temporary path as a "destination".
                Text(handOff)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.preflight.handOff")
            } else {
                Text(request.destinationURL.deletingLastPathComponent().path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(request.destination)
            }
        }
    }

    /// iOS writes inside the app and then shows the Share sheet; the Mac writes where the person chose.
    #if os(iOS)
    nonisolated static let sharesAfterWriting = true
    #else
    nonisolated static let sharesAfterWriting = false
    #endif

    /// IPAD-09: when the export is written inside the app first (iOS), the
    /// person chooses where it goes next — say that instead of the internal path.
    /// Nil when the destination is one the person already chose.
    nonisolated static func handOffNote(for destination: URL,
                                        temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> String? {
        let temp = temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        // The parent exists (the file itself does not yet), so its symlinks resolve (/var → /private/var).
        let dest = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        guard dest == temp || dest.hasPrefix(temp.hasSuffix("/") ? temp : temp + "/") else { return nil }
        return String(localized: "mailin writes the file first; you choose where to save or send it next, from the Share sheet (for example Save to Files).")
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Options").font(.caption).foregroundStyle(.secondary)
            if request.format.writesFolder && request.format != .portableHTML {
                Picker("Folder layout", selection: $request.options.layout) {
                    ForEach(ExportFolderLayout.allCases, id: \.self) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
                .help("Write every file into one folder, into a subfolder per message year, or into the folders the messages came from (PST folders, labels, mailboxes) — names are made file-system safe and the original names are kept in the inventory")
                if request.options.layout == .sourceFolders {
                    // OUT-02: unique messages, or one copy per folder occurrence — the user's choice, disclosed on the receipt.
                    Toggle("Write a copy in every folder a message belongs to", isOn: Binding(
                        get: { request.options.folderOccurrences ?? false },
                        set: { request.options.folderOccurrences = $0 }))
                        .help("Off: each message once, in its first folder. On: a message in several folders (Gmail labels, copies) is written in each — the receipt says how many extra copies that made")
                        .accessibilityIdentifier("export.preflight.folderOccurrences")
                }
                Picker("If a file already exists", selection: $request.options.collision) {
                    ForEach(ExportCollisionRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .help("What to do when the destination already holds a file with the same name")
                Toggle("Also save attachments into an Attachments folder", isOn: $request.options.includeAttachmentsFolder)
                    .help("Copies every attachment file next to the messages, in Attachments/")
            }
            if request.format == .mbox {
                Toggle("Split into 2 GB parts", isOn: $request.options.partitionMBOX)
                    .help("Writes archive-0001.mbox, archive-0002.mbox … so the export survives a 4 GB-per-file drive; Apple Mail imports the folder. A split export cannot be resumed.")
            }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
    }

    private var spaceSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Space").font(.caption).foregroundStyle(.secondary)
            if estimating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Estimating…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let estimate {
                HStack(spacing: 6) {
                    Image(systemName: estimate.isInsufficient ? "exclamationmark.triangle.fill" : "internaldrive")
                        .foregroundStyle(estimate.isInsufficient ? .red : .secondary)
                    Text(spaceLine(estimate))
                        .font(.caption)
                        .foregroundStyle(estimate.isInsufficient ? .red : .primary)
                }
                Text(estimate.sampled > 0
                     ? "Estimate from a sample of \(estimate.sampled) messages — the receipt reports what was actually written."
                     : "Estimate — the receipt reports what was actually written.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if request.isResumable {
                    Label("Can be resumed from its receipt if interrupted", systemImage: "arrow.clockwise")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Could not estimate — the archive did not answer.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("export.preflight.space")
    }

    private func spaceLine(_ e: ExportSizeEstimate) -> String {
        let need = ExportSizeEstimator.format(e.estimatedBytes)
        guard let free = e.freeBytes else { return String(localized: "About \(need) needed") }
        let freeText = ExportSizeEstimator.format(free)
        if e.isInsufficient {
            let short = ExportSizeEstimator.format(e.missingBytes)
            return String(localized: "About \(need) needed, \(freeText) free — short by \(short)")
        }
        return String(localized: "About \(need) needed · \(freeText) free")
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(request.skipFirst > 0 ? String(localized: "Resume") : String(localized: "Start")) { onStart(request) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(estimating || (estimate?.isInsufficient ?? false))
                .help((estimate?.isInsufficient ?? false)
                      ? "Not enough free space at the destination — choose another destination or free space first"
                      : "Start the export")
                .accessibilityIdentifier("export.preflight.start")
        }
    }

    private func refreshEstimate() async {
        estimating = true
        estimate = await ExportSizeEstimator.estimate(request: request)
        estimating = false
    }
}

// MARK: - Runner

/// Executes an `ExportRequest` (fresh or resumed) through `ArchiveExportService`
/// inside the run center, and turns every outcome into a receipt.
@MainActor
final class ExportJobRunner {
    static let shared = ExportJobRunner()

    /// v1-faithful RFC-822 renderer for .eml when the host provides one.
    var emlRender: (@MainActor @Sendable (MBOXParser.RawEmail) -> String)?
    /// The host's share closure. IPAD-09: no longer called by the runner — a
    /// host sheet cannot say whether it was dismissed — kept for the hosts that set it.
    var share: ((URL) -> Void)?
    /// Host error binding (menus cannot host alerts themselves).
    var onError: ((String) -> Void)?
    /// Paywall + tier, when the host has a store manager.
    weak var storeManager: StoreManager?

    private init() {}

    /// Audit F08 / third review T1: why a resume was refused.
    enum ResumeError: LocalizedError {
        case selectionChanged
        case unbound
        case boundaryMissing
        var errorDescription: String? {
            switch self {
            case .selectionChanged:
                return String(localized: "The archive changed since this export stopped, so it cannot be continued from where it was. Start the export again.")
            case .unbound:
                return String(localized: "This export's receipt does not record which selection it was writing, so it cannot be continued safely. Start the export again.")
            case .boundaryMissing:
                return String(localized: "This export's receipt does not record where its partial file ended, so it cannot be continued safely. Start the export again.")
            }
        }
    }

    /// Recheck R2: a resumable run binds itself to the selection BEFORE it
    /// writes anything. The fingerprint is taken here, once, and travels with
    /// the request into its receipt; a resume compares against this value,
    /// not against a fingerprint taken after the archive may have changed
    /// during the run. Only a FRESH run is bound (T1): a resume must already
    /// carry its fingerprint, and never receives a new one.
    static func bindSelection(_ request: ExportRequest, archive: ArchiveDataService = .shared) async throws -> ExportRequest {
        guard request.isResumable, request.skipFirst == 0, request.selectionFingerprint == nil else { return request }
        var bound = request
        bound.selectionFingerprint = try await archive.selectionFingerprint(scope: request.scope)
        return bound
    }

    /// True when `request` may continue positionally: it is not a resume, or
    /// the selection still fingerprints as it did when the run started. A
    /// resume without a recorded fingerprint is refused (R2: fail closed).
    static func resumeIsCurrent(_ request: ExportRequest, archive: ArchiveDataService = .shared) async throws -> Bool {
        guard request.skipFirst > 0 else { return true }
        guard let recorded = request.selectionFingerprint else { return false }
        return try await archive.selectionFingerprint(scope: request.scope) == recorded
    }

    /// Third review T1: the ONE entry point the runner uses. A fresh run is
    /// bound to its selection; a resume is validated against its original
    /// fingerprint and boundary BEFORE anything is written, and is never
    /// re-bound to the current archive.
    static func prepare(_ request: ExportRequest, archive: ArchiveDataService = .shared) async throws -> ExportRequest {
        if request.skipFirst > 0 {
            guard request.selectionFingerprint != nil else { throw ResumeError.unbound }
            guard try await resumeIsCurrent(request, archive: archive) else { throw ResumeError.selectionChanged }
            if !request.isFolder {
                guard request.resumeArtifactBytes != nil, request.resumeArtifactSHA256 != nil else { throw ResumeError.boundaryMissing }
            }
            return request
        }
        // OUT-02: a fresh run freezes a query selection to the rows that exist
        // now, BEFORE it is fingerprinted or counted, so a background import
        // during the run cannot add to it. The bound travels in the request,
        // so a resume continues the same frozen selection.
        var fresh = request
        fresh.scope = request.scope.snapshotted(bound: try await archive.selectionSnapshotBound())
        return try await bindSelection(fresh, archive: archive)
    }

    /// The request a receipt should carry so the stopped run can continue:
    /// the INPUT positions consumed at the last boundary (T3), the fingerprint
    /// the run was bound to at its start, and — for a single document — the
    /// partial artifact's length and SHA-256 (T2); a folder relies on its
    /// manifest. Nil when the format cannot resume, the run was never bound,
    /// or the partial output is not there to continue.
    static func resumeRequest(for request: ExportRequest, positions: Int) -> ExportRequest? {
        guard request.isResumable, request.selectionFingerprint != nil, positions > 0 else { return nil }
        var resume = request
        resume.skipFirst = positions
        if request.isFolder {
            guard FileManager.default.fileExists(atPath: request.destinationURL.appendingPathComponent(ExportFolderManifest.filename).path) else { return nil }
        } else {
            guard let size = (try? FileManager.default.attributesOfItem(atPath: request.destination)[.size] as? NSNumber)?.uint64Value,
                  let digest = try? ArchiveExportService.sha256(ofFile: request.destinationURL) else { return nil }
            resume.resumeArtifactBytes = size
            resume.resumeArtifactSHA256 = digest.map { String(format: "%02x", $0) }.joined()
        }
        return resume
    }

    /// R8 / OUT-06a: the request Recover and resume continues — a bound run
    /// of a single-file container whose writer keeps a checkpointed manifest
    /// (mbox, not split). Nil for every other format.
    nonisolated static func recoverableRequest(_ request: ExportRequest) -> ExportRequest? {
        guard request.format == .mbox, !request.options.partitionMBOX, !request.isFolder,
              request.selectionFingerprint != nil else { return nil }
        return request
    }

    func start(_ request: ExportRequest, service explicitService: ArchiveExportService? = nil) {
        // Resolved here, on the main actor, rather than as a default argument
        // (a main-actor `shared` in a default argument is a Swift 6 error).
        let service = explicitService ?? ArchiveExportService.shared
        let center = ExportRunCenter.shared
        center.run(title: request.title) { [weak self] in
            guard let self else { return }
            var request = request
            do {
                // Purchase policy is evaluated when the run STARTS, not when
                // the request was built: a resume from a receipt, or a request
                // kept open across a purchase or an expiry, carries a stale
                // cap. The current tier decides; a Free resume past the cap
                // writes nothing further and ends in a truncated receipt. No
                // tier to check means no run at all (fail closed).
                request = try Self.authorized(request, policy: self.storeManager?.accessPolicy)
                request = try await Self.prepare(request)
                // Fourth review Q2: a validated resume starts AT its
                // checkpoint. If the writer fails before it reports a new
                // batch, the receipt still offers the same checkpoint —
                // never zero, never something below it.
                if request.skipFirst > 0 { center.update(done: request.skipFirst, total: 0) }
                // R8 (rule 9): a single-file container leaves a receipt that
                // says "interrupted" until the run ends, so a run cut short
                // by a quit or a crash is offered Recover and resume at launch.
                center.markInterruptible(request)
                try await self.execute(request, service: service)
            } catch {
                self.onError?("\(request.title) failed: \(error.localizedDescription)")
                // A thrown error still ends in a receipt — and, when the
                // format kept its partial output (cut back to the last
                // reported batch), one that can be resumed. A refused resume
                // offers no further resume: the positions no longer mean
                // anything.
                var resume: ExportRequest? = nil
                if !(error is ResumeError), !(error is AuthorizationError), !(error is ArchiveExportError) {
                    resume = Self.resumeRequest(for: request, positions: center.done)
                }
                // R8 / OUT-06a: no resume because the partial file could not be
                // reached or trusted (drive removed, a tail past the boundary):
                // its manifest can still recover it once the file is back.
                let recoverable = resume == nil && !(error is ResumeError) && !(error is AuthorizationError)
                    ? Self.recoverableRequest(request) : nil
                center.recordFailure(destination: request.destinationURL, isFolder: request.isFolder,
                                     requested: request.emailCountHint, message: error.localizedDescription,
                                     resume: resume, recoverable: recoverable)
            }
        }
    }

    /// Why a run was refused before it wrote anything.
    enum AuthorizationError: LocalizedError {
        /// The runner has no store to ask, so the tier in force is unknown.
        case tierUnknown
        var errorDescription: String? {
            switch self {
            case .tierUnknown:
                return String(localized: "This export cannot start because your plan could not be checked. Open the export again from the Export menu.")
            }
        }
    }

    /// The request as it may run under the tier in force NOW. The cap saved
    /// in the request only tells us what it thought at build time; the current
    /// entitlement wins in both directions — a Free run built while Personal
    /// was active is capped, a Personal run built while Free is not. An
    /// unknown tier (`nil`) refuses the run rather than trusting the saved cap.
    nonisolated static func authorized(_ request: ExportRequest, isPremium: Bool?) throws -> ExportRequest {
        var authorized = request
        authorized.cap = try enforcedCap(savedCap: request.cap, isPremium: isPremium)
        return authorized
    }

    /// LIFE-06: the cap comes from the access policy and the format — a lapsed
    /// plan exports its own mail as .eml / mbox without the Free cap; reports
    /// and Free keep it. No policy to consult means no run (fail closed).
    nonisolated static func authorized(_ request: ExportRequest, policy: AccessPolicy?) throws -> ExportRequest {
        guard let policy else { throw AuthorizationError.tierUnknown }
        var authorized = request
        authorized.cap = policy.exportCap(for: request.format)
        return authorized
    }

    /// The cap a run must honour given the tier in force NOW; see `authorized`.
    nonisolated static func enforcedCap(savedCap: Int?, isPremium: Bool?) throws -> Int? {
        guard let isPremium else { throw AuthorizationError.tierUnknown }
        return isPremium ? nil : StoreManager.freeEmailLimit
    }

    private func progress(_ done: Int, _ total: Int) {
        ExportRunCenter.shared.update(done: done, total: total)
    }

    private func execute(_ request: ExportRequest, service: ArchiveExportService) async throws {
        let scope = request.scope
        let url = request.destinationURL
        let cap = request.cap
        let write = request.writeOptions
        let onProgress: @MainActor @Sendable (Int, Int) -> Void = { [weak self] in self?.progress($0, $1) }
        // T3: folder formats report input position through onProgress and the
        // produced-file count separately.
        let onProduced: @MainActor @Sendable (Int) -> Void = { count in ExportRunCenter.shared.noteProduced(count) }

        switch request.format {
        case .word:
            let r = try await service.exportWordArchive(scope: scope, to: url, limit: cap, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "Word")
        case .csv:
            let r = try await service.exportDetailedCSV(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "CSV")
        case .json:
            let r = try await service.exportJSONArchive(scope: scope, to: url, limit: cap, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "JSON")
        case .printText:
            let r = try await service.exportBatchPrintText(scope: scope, to: url, write: write, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: String(localized: "Print text"))
        case .markdown:
            let r = try await service.exportMarkdownArchive(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "Markdown")
        case .headersCSV:
            let r = try await service.exportHeadersCSV(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: String(localized: "Headers CSV"))
        case .mbox:
            if request.options.partitionMBOX {
                let directory = url.deletingPathExtension()
                let results = try await service.exportMBOXPartitions(
                    scope: scope, toDirectory: directory,
                    baseName: url.deletingPathExtension().lastPathComponent,
                    limit: cap, onProgress: onProgress)
                let last = results.last
                let combined = ArchiveExportResult(
                    recordsWritten: last?.recordsWritten ?? 0,
                    bytesWritten: results.reduce(0) { $0 + $1.bytesWritten },
                    completed: results.allSatisfy(\.completed),
                    cancelled: results.contains(where: \.cancelled))
                var folderRequest = request
                folderRequest.destination = directory.path
                folderRequest.isFolder = true
                await finish(folderRequest, result: combined, written: combined.recordsWritten,
                             cancelled: combined.cancelled, what: "mbox")
            } else {
                let r = try await service.exportMBOXArchive(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress)
                await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "mbox")
            }
        case .emlFiles:
            let r = try await service.exportEMLFiles(scope: scope, to: url, limit: cap, render: emlRender, write: write, onProgress: onProgress, onProduced: onProduced)
            let attachments = try await attachmentsFolderIfRequested(request, result: r, service: service)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "EML", attachments: attachments)
        case .pdfFiles:
            let r = try await service.exportPDFFiles(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress, onProduced: onProduced)
            let attachments = try await attachmentsFolderIfRequested(request, result: r, service: service)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "PDF", attachments: attachments)
        case .tiffFiles:
            let r = try await service.exportTIFFFiles(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress, onProduced: onProduced)
            let attachments = try await attachmentsFolderIfRequested(request, result: r, service: service)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "TIFF", attachments: attachments)
        case .msgFiles:
            let r = try await service.exportMSGFiles(scope: scope, to: url, limit: cap, write: write, onProgress: onProgress, onProduced: onProduced)
            let attachments = try await attachmentsFolderIfRequested(request, result: r, service: service)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "MSG", attachments: attachments)
        case .portableHTML:
            let r = try await service.exportPortableHTML(scope: scope, to: url, limit: cap, onProgress: onProgress)
            await finish(request, result: r, written: r.recordsWritten, cancelled: r.cancelled, what: "HTML")
        case .vcard:
            let written = try await service.exportVCard(scope: scope, to: url, onProgress: onProgress)
            await finish(request, result: nil, written: written, cancelled: Task.isCancelled, what: String(localized: "Contacts"))
        case .ics:
            let written = try await service.exportICS(scope: scope, to: url, onProgress: onProgress)
            await finish(request, result: nil, written: written, cancelled: Task.isCancelled, what: String(localized: "Calendar"))
        }
    }

    /// Folder formats with "also save attachments": copy every attachment into
    /// `Attachments/` after the messages, only when the main run completed.
    /// Review B12: returns what was saved, so `finish` can say "X of Y".
    private func attachmentsFolderIfRequested(_ request: ExportRequest, result: ArchiveExportResult,
                                              service: ArchiveExportService) async throws -> ArchiveExportService.AttachmentExportOutcome? {
        guard request.options.includeAttachmentsFolder, result.completed, !result.cancelled else { return nil }
        let folder = request.destinationURL.appendingPathComponent("Attachments", isDirectory: true)
        return try await service.exportAttachments(scope: request.scope, to: folder, onProgress: { [weak self] in
            self?.progress($0, $1)
        })
    }

    /// Review B12: "Saved X of Y attachments …" when the attachments folder
    /// is short (some could not be produced, or a limit stopped it); nil
    /// when every attachment reached was saved. Built from the counts here
    /// so it is localized.
    nonisolated static func attachmentShortfall(_ a: ArchiveExportService.AttachmentExportOutcome) -> String? {
        if a.failed > 0 {
            return String(localized: "Saved \(a.saved) of \(a.attempted) attachments; \(a.failed) could not be read from the archive or written.")
        }
        if a.capped {
            return String(localized: "Saved \(a.saved) attachments; the attachment limit stopped the run before the rest.")
        }
        return nil
    }

    /// Review B12: a short attachments folder makes a complete run partial,
    /// with the shortfall in the receipt's note.
    nonisolated static func applyAttachments(_ a: ArchiveExportService.AttachmentExportOutcome?,
                                             outcome: inout ExportReceipt.Outcome, note: inout String?) {
        guard let a, let line = attachmentShortfall(a) else { return }
        if outcome == .complete { outcome = .partial }   // a worse outcome already stands
        note = note.map { $0 + "; " + line } ?? line
    }

    /// Free-tier honesty + A8: every outcome — complete, truncated, cancelled,
    /// failed — is recorded as a receipt with the requested count, what was
    /// written, the artifact hash, and (when the format allows) how to resume.
    private func finish(_ request: ExportRequest, result: ArchiveExportResult?,
                        written: Int, cancelled: Bool, what: String,
                        attachments: ArchiveExportService.AttachmentExportOutcome? = nil) async {
        let requested = try? await ArchiveDataService.shared.count(scope: request.scope)
        var outcome: ExportReceipt.Outcome = .complete
        var note: String? = nil
        if cancelled {
            onError?(request.isResumable
                     ? String(localized: "\(what) export cancelled — partial output kept; Resume continues it.")
                     : String(localized: "\(what) export cancelled — partial output removed."))
            outcome = .cancelled
        } else if let cap = request.cap, let requested, requested > cap {
            storeManager?.requestPurchase(.personal, feature: "Full Export",
                                          reason: String(localized: "The Free plan exports up to \(cap) emails per run. Personal and Professional export without the limit."))
            onError?(String(localized: "Exported \(written) of \(requested) emails. Personal and Professional export without the \(cap)-email limit."))
            outcome = .truncated
        } else if let requested, written < requested, result?.completed == false {
            outcome = .failed
        } else if let withheld = result?.withheld, withheld > 0 {
            // R5: messages this format could not produce honestly.
            outcome = .partial
            let line = withheld == 1
                ? String(localized: "1 message withheld: content not decoded at import (above the full-parse ceiling) — export it as MBOX or EML, which stream the original bytes")
                : String(localized: "\(withheld) messages withheld: content not decoded at import (above the full-parse ceiling) — export them as MBOX or EML, which stream the original bytes")
            note = line
            onError?(String(localized: "\(what) export: \(line)."))
        }
        if let unverified = result?.unverifiedSources, unverified > 0 {
            // R4: an unverifiable source is stated, never passed off as verified.
            let line = unverified == 1
                ? String(localized: "1 source file could not be verified against an import digest (imported before digests were recorded)")
                : String(localized: "\(unverified) source files could not be verified against an import digest (imported before digests were recorded)")
            note = note.map { $0 + "; " + line } ?? line
        }
        if let failure = result?.inventoryFailure {
            // Audit A07: every file was written but the portable inventory was
            // not — its own outcome, with the reason and what to do.
            if outcome == .complete { outcome = .unverified }
            let manifest = ExportFolderManifest.filename
            let line = String(localized: "the inventory file could not be written (\(failure)); the working manifest \(manifest) stays beside the files — Verify export re-hashes them once the destination allows writing")
            note = note.map { $0 + "; " + line } ?? line
            onError?(String(localized: "\(what) export: \(line)."))
        }
        if let attachments, let line = Self.attachmentShortfall(attachments) {
            Self.applyAttachments(attachments, outcome: &outcome, note: &note)
            onError?(String(localized: "\(what) export: \(line)"))
        }

        var resume: ExportRequest? = nil
        if outcome == .cancelled || outcome == .failed {
            resume = Self.resumeRequest(for: request, positions: result?.positionsConsumed ?? written)
        }

        // E2: a hand-off happens only after files were really written (rule 5) — never after a
        // cancel or a failure, which keep the partial folder for Resume instead.
        #if os(macOS)
        if request.handOff == .devonthink, outcome != .cancelled, outcome != .failed {
            let delivery = await DEVONthinkHandOff.deliver(folder: request.destinationURL)
            note = note.map { $0 + "; " + delivery.summary } ?? delivery.summary
            if case .failed = delivery { onError?(delivery.summary) }
        }
        #endif

        var isFolder: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: request.destination, isDirectory: &isFolder)
        var receipt = ExportReceipt(
            title: "\(what) export",
            destination: request.destination,
            isFolder: isFolder.boolValue,
            requested: requested,
            written: written,
            bytesWritten: result?.bytesWritten,
            outcome: outcome,
            sha256Hex: result?.sha256Hex,
            signaturePath: result?.signatureURL?.path,
            errorMessage: outcome == .failed ? String(localized: "The writer stopped before every requested message was written.") : note,
            startedAt: ExportRunCenter.shared.startedAt,
            completedAt: Date(),
            resumeRequest: resume,
            // OUT-04/07: the reconciliation and the inventory, when the writer produced them.
            checked: result?.inventoryURL != nil ? written : nil,
            excluded: result.map { $0.withheld + $0.skipped },
            inventoryPath: result?.inventoryURL?.path,
            extraCopies: (result?.extraCopies ?? 0) > 0 ? result?.extraCopies : nil,
            selectionFrozen: request.scope.isFrozen)
        if resume == nil, outcome == .cancelled || outcome == .failed {
            receipt.recoverableRequest = Self.recoverableRequest(request)
        }
        // R1 (rule 5): on iOS the file was written inside the app. The receipt is
        // recorded NOW as "awaiting delivery" — the run ends here — and the run
        // center offers the Share sheet afterwards, as a separate step that can
        // never hold the run open (IPAD-09 said what the sheet did; R1 makes sure
        // waiting for it cannot leave "Exporting … 51 of 51" on screen).
        #if os(iOS)
        let handsOff = true
        #else
        let handsOff = false
        #endif
        receipt = Self.receiptBeforeHandoff(receipt, cancelled: cancelled, handsOff: handsOff,
                                            fileExists: FileManager.default.fileExists(atPath: request.destination))
        ExportRunCenter.shared.record(receipt)
    }

    /// R1: the receipt recorded when the write ends. Where the platform hands
    /// the file on afterwards (iOS), a written, not-cancelled run is marked
    /// `awaitingDelivery`; the Mac (destination chosen before writing) is unchanged.
    nonisolated static func receiptBeforeHandoff(_ receipt: ExportReceipt, cancelled: Bool, handsOff: Bool,
                                                 fileExists: Bool) -> ExportReceipt {
        guard handsOff, !cancelled, fileExists else { return receipt }
        var awaiting = receipt
        awaiting.delivery = .awaitingDelivery
        awaiting.deliveryNote = nil
        return awaiting
    }

    /// IPAD-09: a written receipt plus what the hand-off did — saved / shared /
    /// cancelled / failed — so a dismissed Share sheet never reads "Complete".
    nonisolated static func receipt(_ written: ExportReceipt, after outcome: ExportOutcome) -> ExportReceipt {
        var receipt = written
        switch outcome {
        case .saved(let destination):
            // R1 (5): only after the bytes at the destination were read back and matched.
            receipt.delivery = .saved
            receipt.deliveryNote = String(localized: "saved copy read back identical — \(destination.lastPathComponent)")
        case .shared:
            // The Share sheet does not say where the file went: say so, never "verified".
            receipt.delivery = .shared
            receipt.deliveryNote = String(localized: "shared, destination not verifiable")
        case .cancelled:
            receipt.delivery = .notSaved
            receipt.deliveryNote = nil
        case .failed(let why):
            receipt.delivery = .failed
            receipt.deliveryNote = why
        }
        return receipt
    }
}
