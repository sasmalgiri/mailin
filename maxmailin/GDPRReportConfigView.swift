@testable import ArchiveCore
import SwiftUI
import UniformTypeIdentifiers

struct GDPRReportConfigView: View {
    let emails: [MBOXParser.RawEmail]
    var isPresented: Binding<Bool>?
    @Environment(\.dismiss) private var envDismiss
    @State private var dataSubject = ""
    @State private var isGenerating = false
    @State private var generationError: String?
    @State private var showTutorial = false
    @State private var generatedPDFData: Data?
    @State private var showFileExporter = false
    @State private var savedSuccessfully = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "lock.shield.fill")
                    .foregroundColor(AppColors.primary)
                Text("GDPR Compliance Report")
                    .font(Typography.headline)
                Spacer()
                TutorialHelpButton(showTutorial: $showTutorial)
                Button { closeSheet() } label: {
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
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
                    Text("Data Subject")
                        .font(Typography.callout)
                        .fontWeight(.semibold)
                    Text("Enter the email address or name of the person to generate a GDPR data protection report for.")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                    TextField("Email address or name", text: $dataSubject)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Image(systemName: "info.circle")
                        .foregroundColor(AppColors.info)
                    Text("The report will identify all emails containing the data subject's information, inventory PII, analyze data flows, and provide GDPR compliance recommendations.")
                        .font(Typography.caption1)
                        .foregroundColor(AppColors.secondary)
                }

                if let error = generationError {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(AppColors.error)
                        Text(error)
                            .font(Typography.caption1)
                            .foregroundColor(AppColors.error)
                    }
                }

                if savedSuccessfully {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.readableGreen)
                        Text("Report saved successfully.")
                            .font(Typography.caption1)
                            .foregroundColor(.readableGreen)
                    }
                } else if generatedPDFData != nil {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.readableGreen)
                        Text("Report generated successfully. Click Save PDF to save.")
                            .font(Typography.caption1)
                            .foregroundColor(.readableGreen)
                    }
                }

                HStack {
                    Spacer()
                    if savedSuccessfully {
                        Button("Done") { closeSheet() }
                            .buttonStyle(PrimaryButtonStyle())
                    } else {
                        Button("Cancel") { closeSheet() }
                            .buttonStyle(SecondaryButtonStyle())

                        if generatedPDFData != nil {
                            Button {
                                if OrgPolicy.confirmAllowed(.export) { showFileExporter = true }
                            } label: {
                                HStack(spacing: Spacing.xSmall) {
                                    Image(systemName: "square.and.arrow.down")
                                    Text("Save PDF")
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                        } else {
                            Button {
                                generateReport()
                            } label: {
                                HStack(spacing: Spacing.xSmall) {
                                    if isGenerating {
                                        ProgressView()
                                            .scaleEffect(0.7)
                                            .frame(width: 16, height: 16)
                                    }
                                    Text(isGenerating ? String(localized: "Generating...") : String(localized: "Generate GDPR Report"))
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .keyboardShortcut("r", modifiers: .command)
                            .disabled(dataSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isGenerating)
                        }
                    }
                }
            }
            .padding(Spacing.medium)

            Spacer()
        }
        .featureTutorial(.gdprCompliance, key: "gdpr_compliance_tutorial_seen", isPresented: $showTutorial)
        .fileExporter(
            isPresented: $showFileExporter,
            document: GDPRPDFExportFile(data: generatedPDFData),
            contentType: .pdf,
            defaultFilename: pdfFileName
        ) { result in
            switch result {
            case .success:
                generatedPDFData = nil
                savedSuccessfully = true
            case .failure(let error):
                generationError = "Failed to save: \(error.localizedDescription)"
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 350)
        #endif
    }

    private func closeSheet() {
        if let isPresented {
            isPresented.wrappedValue = false
        } else {
            envDismiss()
        }
    }

    private var pdfFileName: String {
        let subject = dataSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        return "GDPR_Report_\(subject.replacingOccurrences(of: "[^A-Za-z0-9]", with: "_", options: .regularExpression))"
    }

    private func generateReport() {
        let subject = dataSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjectLower = subject.lowercased()
        func mentionsSubject(_ email: MBOXParser.RawEmail) -> Bool {
            let from = (email.headers["From"] ?? "").lowercased()
            let to = (email.headers["To"] ?? "").lowercased()
            let cc = (email.headers["Cc"] ?? "").lowercased()
            let body = email.plainBody.lowercased()
            return from.contains(subjectLower) || to.contains(subjectLower) ||
                   cc.contains(subjectLower) || body.contains(subjectLower)
        }

        isGenerating = true
        generationError = nil

        Task { @MainActor in
            // A data-subject request must cover ALL of the person's mail, not
            // the newest-2,000 working set: stream the whole archive in
            // batches and keep only the matches.
            var matchingEmails: [MBOXParser.RawEmail] = []
            do {
                for try await batch in ArchiveDataService.shared.streamFullEmails(query: .all, batchSize: 200) {
                    matchingEmails.append(contentsOf: batch.filter(mentionsSubject))
                }
            } catch {
                isGenerating = false
                generationError = "The archive could not be searched completely: \(error.localizedDescription). No partial report was produced."
                return
            }

            guard !matchingEmails.isEmpty else {
                isGenerating = false
                generationError = "No emails found mentioning \"\(subject)\". Enter a name or email address that appears in your archive."
                return
            }

            let pdfData = await GDPRComplianceReport.generate(emails: matchingEmails, dataSubject: subject)

            isGenerating = false

            guard !pdfData.isEmpty else {
                generationError = "Failed to generate PDF report."
                return
            }

            generatedPDFData = pdfData
            // Record a numbered document of this compliance report.
            let bytes = pdfData.count
            let matched = matchingEmails.count
            await DocumentRegistry.captureStructured(.report,
                summary: String(localized: "GDPR compliance report — \(matched) emails"),
                document: CapturedDocument(title: String(localized: "GDPR Compliance Report"), sections: [
                  .init(name: String(localized: "GDPR Report"), fields: [
                    .init(key: "Emails matched (whole archive)", value: "\(matched)"),
                    .init(key: "PDF size (bytes)", value: "\(bytes)")])]))
        }
    }
}

struct GDPRPDFExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }

    let data: Data

    init?(data: Data?) {
        guard let data, !data.isEmpty else { return nil }
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
