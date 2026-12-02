# mailin

**Privacy-First Email Archive Analyzer for Mac, iPhone, and iPad**

Import, search, analyze, and export email archives from Gmail, Outlook, Thunderbird, Apple Mail, and Lotus Notes — powered by on-device AI. Zero data collection. Everything stays on your device.

![macOS](https://img.shields.io/badge/macOS-14.6+-blue)
![iOS](https://img.shields.io/badge/iOS-17.6+-blue)
![Swift](https://img.shields.io/badge/Swift-5.9+-orange)
![License](https://img.shields.io/badge/license-Proprietary-green)
![Version](https://img.shields.io/badge/version-4.0.1-blue)

---

## What's New in 4.0.1

- Stays responsive during analysis: with AI Insights on, the background check of your newest mail no longer holds up the window

## What's New in 4.0

- Live Mail: connect Outlook and Microsoft 365, Gmail, iCloud Mail, Fastmail or any IMAP account; off until you add an account, and nothing goes through a mailin server
- Preserve mail into your archive (read-only by default): original bytes saved next to your imported files, so search, duplicates, exports and verification work on it
- A real composer with signatures, attachments from the archive and Undo Send
- Per-account switches: Preserve mail, Send mail, Change server mail; passwords and tokens stay in your Keychain

## What's New in 3.0

- Three-pane archive shell (mailboxes, sources and labels; list; message), keyboard-first
- Import queue: pause, resume, stop one file, reorder; duplicate policy and attachment indexing chosen in the import sheet; every import ends in a signed receipt
- Export pre-flight and resume; every export ends in a receipt with its hash; mbox, EML, PDF, TIFF, MSG, CSV, Word, Markdown, JSON, portable HTML
- Move the archive to another disk as a verified copy; the copy on this Mac stays usable when the disk is away
- Search results say where they matched and how much of the archive the index covered
- Import from and export to Apple Mail and Thunderbird with a read-back check
- AI Insights and Professional Workflows are separate optional pages, off until switched on
- Single messages over 100 MB are archived by byte range and read from the original file instead of being reported as damaged; ZIP archives import directly
- Outlook PST and OST files read by Microsoft's published format (every folder, message, recipient and attachment); Apple Mail's own library folder imports directly
- Each of the following is off until switched on in Settings ▸ Modules:
  - Deleted-email recovery: deleted mail still in the file is marked, with how it was found. Deep recovery carves unlisted messages from PST free space and damaged files
  - mailin Scripts: your own JavaScript on the device, with no network access and a dry run before anything changes; recipes without code
  - Shortcuts actions: find, tag, hold, number, export and verify
  - Review Packs: send emails out for coding and merge the answers. Team cases: shared folders with signed logs, roles, second-level review and a Verify audit button
  - Hidden timestamps and signature checks: Gmail and GUID time values, ARC chains and DKIM against sourced provider dates
- Details: `RELEASE_NOTES_3_0.md`; what was executed: `RELEASE_READINESS.md`, `SCALE_RESULTS.md`, `Verification/`

---

## Supported Formats

| Format | Extension | Source |
|--------|-----------|--------|
| MBOX   | `.mbox`   | Gmail Takeout, Thunderbird, Apple Mail |
| EML    | `.eml`    | Individual email files |
| EMLX   | `.emlx`   | Apple Mail |
| MSG    | `.msg`    | Microsoft Outlook |
| PST    | `.pst`    | Outlook archives |
| OST    | `.ost`    | Outlook offline data |
| NSF    | `.nsf`    | Lotus Notes |
| ZIP    | `.zip`    | Auto-extracts supported formats |

---

## Features

### Import & Parsing
- Full RFC 822 & MIME compliant parser with multipart, base64, quoted-printable support
- Drag-and-drop or file browser import
- Conversation threading via Message-ID / In-Reply-To / References headers
- Streaming import for mbox/eml in bounded batches (verified on 1.5 GB in one file); resumable checkpoints; messages over 100 MB kept by byte range
- Robust handling of malformed emails with anomaly detection

### Search
- Boolean operators (AND / OR / NOT)
- Regex and wildcard search
- Proximity search ("budget" NEAR/5 "deadline")
- BM25 relevance ranking
- Full-text search across subjects, headers, and body content
- Gmail label detection from Google Takeout

### On-Device AI & NLP
- AI Assistant — ask natural language questions about your emails
- Sentiment analysis on every email
- Topic and keyword extraction (Apple NaturalLanguage)
- Priority scoring and smart auto-tagging
- AI Digest — generate archive summaries
- Anomaly detection — flag unusual patterns
- Predictive coding — AI learns relevance as you review
- Near-duplicate detection across your archive
- PII and GDPR compliance scanning
- Language detection (11 languages)
- Apple Intelligence support on macOS 26+

### Analytics Dashboard
- Email volume timeline (sent vs. received)
- Top contacts and communication pairs
- Activity heatmap by day and hour
- Attachment type breakdown and size distribution
- Contact network visualization
- Exportable analytics reports

### Export
- EML, JSON, CSV, PDF formats (plus MSG; PST export is experimental and not guaranteed to open in Outlook)
- Bates-stamped PDF for legal compliance
- Forensic reports with SHA-256, SHA-1, MD5 hashes
- Concordance/Relativity load files
- vCard contact export and ICS calendar export
- Bulk attachment download
- Redacted exports with PII removed

### Forensic & Legal Tools
- Tamper-evident HMAC-chained audit log and chain-of-custody artifacts
- Evidence tagging and examiner annotations
- Server-reported SPF, DKIM and DMARC authentication status, with header analysis
- S/MIME verification for opaque and detached (`multipart/signed`) signatures, trusted/untrusted chains distinguished, tampering reported as invalid; encrypted messages are detected and reported honestly as unverifiable
- Spoofing and phishing detection
- MIME tree inspection and received chain analysis
- Bates numbering and custodian management
- Legal hold marking and review batching
- Investigation report generation

### Additional Features
- Email comparison — side-by-side diff view
- Keyword monitoring and smart alerts
- Automation rules — auto-tag by custom rules
- Biometric lock (Touch ID / Face ID); on-device storage protected by OS file protection
- Spotlight search integration
- Command palette (Cmd+Shift+P)
- Duplicate detection and removal
- Interface in 11 languages (English, German, Spanish, French, Hindi, Italian, Japanese, Korean, Brazilian Portuguese, Simplified and Traditional Chinese), with email content analysis in the same 11 languages

---

## Privacy

- **Zero data collection** — no analytics, no tracking, no telemetry
- **100% on-device** — all processing uses Apple frameworks locally
- **App Sandbox** with minimal permissions
- **No network entitlement** — the app cannot connect to the internet
- Only accesses files you explicitly select

---

## System Requirements

- macOS 14.6 (Sonoma) or later / iOS 17.6 or later
- Apple Silicon or Intel Mac

---

## Installation

### App Store
**[Download mailin on the App Store](https://apps.apple.com/app/mailin/id6767245397)**

Universal Purchase — one download covers iPhone, iPad and Mac.
Requires iOS 17.6+ / macOS 14.6+. Free tier included, no signup.

### Build from Source

1. Clone the repository:
   ```bash
   git clone https://github.com/sasmalgiri/mailin.git
   ```
2. Open `mailin.xcodeproj` in Xcode 15+
3. Build and run (Cmd+R)

---

## Usage

1. Launch mailin
2. Enter your email address (for sent/received detection)
3. Click **Select Files** or drag and drop your email archive
4. Use the sidebar filters to narrow results
5. Click any email to view full content, headers, and attachments
6. Use **Cmd+K** for AI Assistant or **Cmd+Shift+P** for Command Palette

---

## Pricing

| | Free | Personal | Professional |
|---|---|---|---|
| Emails | First 500 results of any list or search | Unlimited | Unlimited |
| AI Queries | 5/day | Unlimited | Unlimited |
| Search & Filter | Full | Full | Full |
| Analytics | Basic | Full | Full |
| Export | EML, CSV (limited) | All formats | All formats |
| Forensic Mode | — | — | Full |
| Audit Trail | — | — | Full |
| Deleted-email recovery | — | Full | Full |
| Deep recovery and carving | — | — | Full |
| mailin Scripts, Shortcuts actions | — | — | Full |
| Hidden timestamps and signature checks | — | — | Full |
| Review Packs and team cases | Review a pack you received; join a case | Review a pack you received; join a case | Send packs, merge responses, lead a case |
| | Free | $4.99/mo, $44.99/yr or $99.99 lifetime | $9.99/mo, $79.99/yr or $249.99 lifetime |

---

## Tech Stack

- **SwiftUI** — Native UI for macOS and iOS
- **AppKit / UIKit** — Platform-specific integration
- **NaturalLanguage** — On-device NLP and sentiment analysis
- **CryptoKit** — SHA-256, SHA-1, HMAC for forensic integrity
- **PDFKit** — PDF generation and attachment previews
- **Vision** — OCR on image attachments
- **StoreKit 2** — In-app purchases and subscriptions

---

## Contributing

This is a proprietary project. For bug reports or feature requests, contact [sasmalgiri@gmail.com](mailto:sasmalgiri@gmail.com).

---

## Privacy Policy

mailin does not collect, transmit, or store any personal data on external servers. All email parsing and analysis happens entirely on your device. See the full [Privacy Policy](https://sasmalgiri.github.io/mailin/privacy/).

---

## License

Copyright 2025-2026 EcoSanskriti Innovation Pvt Ltd. All rights reserved.

---

*Built with Swift for Apple platforms*
