//
//  V3LintTests.swift
//  maxmailinTests
//
//  §3-F9 / R2: the audit's lessons as checks that fail the suite (and so
//  block every commit, rule 11). The rules match `Scripts/lint_v3.py`, which
//  reports the same violations from the command line and writes the
//  old-file baseline.
//
//  • New files (not in the tree at 21679da, before the 3.0 engines pass)
//    must have zero violations.
//  • Old files may not exceed their baseline count per rule (a ceiling that
//    only goes down; allow-listed until R1).
//  • A line holding `lint:allow` is skipped — the reason is written there.
//

import Foundation
import SwiftUI
import Testing
@testable import maxmailin

@Suite("3.0 audit-lesson lints")
struct V3LintTests {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // maxmailinTests
        .deletingLastPathComponent()   // repo root

    private static let directories = ["maxmailin", "Packages/ArchiveCore/Sources/ArchiveCore"]

    /// rule → pattern (one line).
    private static let lineRules: [(String, String)] = [
        ("discardedSaveOutcome", #"_\s*=\s*(?:await\s+)?(?:PlatformFileSaver|PlatformExport)\."#),
        ("workingSetCap", #"workingSet\(query:[^)]*cap:"#),
        ("countBreakCap", #"count\s*>=?\s*[0-9][0-9_]*\s*\{\s*break"#),
        ("forceCast", #"\bas!\s"#),
        ("forceTry", #"\btry!\s"#),
        ("silentUserWrite", #"try\?\s+[^\n]*\.write\(to:\s*url\b"#),
        // A save panel that skips the organisation's export policy (use ManagedSavePanel).
        ("unmanagedSavePanel", #"\bNSSavePanel\(\)"#),
        // A fixed point size never follows the user's text size (use .scaledFont(size:)).
        ("fixedFontSize", #"\.system\(size:"#),
        // Light tints as text/icon colour fail contrast in Light Mode (use .readableOrange etc.).
        ("lowContrastForeground", #"\.foreground(?:Color|Style)\([^)\n]*(?<![\w.])(?:Color)?\.(?:orange|green|yellow|teal|cyan|mint)\b"#),
        // Grey text faded with opacity drops below 4.5:1 in every mode.
        ("fadedText", #"\.foreground(?:Color|Style)\([^\n]*(?:secondary|primary)\.opacity\("#),
        // A sliding transition ignores Reduce Motion (use .motionSafeTransition).
        ("unsafeMotionTransition", #"\.transition\([^\n]*(?:\.move\(edge:|\.slide\b|\.push\(from:)"#),
        // A bare tap gesture is invisible to VoiceOver and Voice Control (use .accessibleTap or a Button).
        ("bareTapGesture", #"\.onTapGesture\b"#),
    ]
    /// rule → (first, second within `span` lines after it).
    private static let pairRules: [(String, String, String, Int)] = [
        ("documentBeforeSave", #"DocumentRegistry\.(?:capture|post)"#, #"PlatformExport\.save|PlatformFileSaver\."#, 30),
    ]
    /// rule → (a, b within `span` lines either side).
    private static let nearRules: [(String, String, String, Int)] = [
        ("allNextToCap", #"(?:Text\(|String\(localized:\s*)"All\b"#, #"\.prefix\(\s*[0-9]{2,}"#, 15),
    ]

    private struct Baseline: Decodable {
        let oldFiles: [String]
        let ceilings: [String: [String: Int]]
    }

    private static func regex(_ p: String) throws -> NSRegularExpression { try NSRegularExpression(pattern: p) }

    private static func matches(_ rx: NSRegularExpression, _ line: String) -> Bool {
        rx.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    /// Lines with comments and `lint:allow` lines blanked (positions kept).
    static func codeLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("//") || t.hasPrefix("*") || t.hasPrefix("/*") || line.contains("lint:allow") { return "" }
            return line
        }
    }

    static func lint(_ text: String) throws -> [String: Int] {
        let lines = codeLines(text)
        var counts: [String: Int] = [:]
        for (rule, pattern) in lineRules {
            let rx = try regex(pattern)
            let n = lines.filter { matches(rx, $0) }.count
            if n > 0 { counts[rule] = n }
        }
        for (rule, a, b, span) in pairRules {
            let ra = try regex(a), rb = try regex(b)
            var n = 0
            for (i, line) in lines.enumerated() where matches(ra, line) {
                let after = lines[min(i + 1, lines.count)..<min(i + 1 + span, lines.count)]
                if after.contains(where: { matches(rb, $0) }) { n += 1 }
            }
            if n > 0 { counts[rule] = n }
        }
        for (rule, a, b, span) in nearRules {
            let ra = try regex(a), rb = try regex(b)
            var n = 0
            for (i, line) in lines.enumerated() where matches(ra, line) {
                let around = lines[max(0, i - span)..<min(i + span + 1, lines.count)]
                if around.contains(where: { matches(rb, $0) }) { n += 1 }
            }
            if n > 0 { counts[rule] = n }
        }
        let empty = taskOnEmptyGroupCount(lines)
        if empty > 0 { counts["taskOnEmptyGroup"] = empty }
        return counts
    }

    /// `Group { if … { … } }.task { … }` with no `else`: a Group hands its
    /// modifiers to its children, so while the condition is false there is
    /// nothing to run the task — content the task loads can never appear
    /// (the recovery and search-coverage badges, found 2026-10-14).
    static func taskOnEmptyGroupCount(_ lines: [String]) -> Int {
        func indent(_ l: String) -> Int { l.prefix { $0 == " " }.count }
        var n = 0
        for (i, line) in lines.enumerated() where line.trimmingCharacters(in: .whitespaces) == "Group {" {
            guard let first = lines[(i + 1)...].first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                  first.trimmingCharacters(in: .whitespaces).hasPrefix("if ") else { continue }
            let level = indent(line)
            guard let close = lines.indices.dropFirst(i + 1).first(where: {
                indent(lines[$0]) == level && lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("}")
            }) else { continue }
            let body = lines[(i + 1)..<close]
            if body.contains(where: { indent($0) == level + 4 && $0.trimmingCharacters(in: .whitespaces).hasPrefix("} else") }) { continue }
            guard close + 1 < lines.count else { continue }
            let next = lines[close + 1].trimmingCharacters(in: .whitespaces)
            if next.hasPrefix(".task") || next.hasPrefix(".onAppear") { n += 1 }
        }
        return n
    }

    // MARK: Icon-only buttons need a name (VoiceOver, Voice Control)

    /// Lines of `Button`s whose label is only an image — no `Text`/`Label`, no
    /// `systemImage:` title, and no `.accessibilityLabel` on the button. VoiceOver
    /// reads such a button as its symbol name or just "button", and Voice Control
    /// cannot call it by name; `.help` does not count (a Mac-only tooltip).
    /// Same logic as `unlabeled_icon_buttons` in Scripts/lint_v3.py.
    static func unlabeledIconButtonLines(_ text: String) -> [Int] {
        let u = Array(blankingComments(text).utf16)
        let s = String(decoding: u, as: UTF16.self) as NSString
        func at(_ pattern: String, _ loc: Int) -> NSRange? {
            guard loc <= s.length,
                  let rx = try? NSRegularExpression(pattern: pattern),
                  let m = rx.firstMatch(in: s as String, options: .anchored, range: NSRange(location: loc, length: s.length - loc))
            else { return nil }
            return m.range
        }
        func close(_ i: Int, _ open: UInt16, _ shut: UInt16) -> Int? {
            var depth = 0, i = i
            while i < u.count {
                let c = u[i]
                if c == 34 {                                  // skip a "string"
                    var j = i + 1
                    while j < u.count, u[j] != 34, u[j] != 10 { j += u[j] == 92 ? 2 : 1 }
                    i = j + 1; continue
                }
                if c == open { depth += 1 } else if c == shut { depth -= 1; if depth == 0 { return i } }
                i += 1
            }
            return nil
        }
        func sub(_ a: Int, _ b: Int) -> String { s.substring(with: NSRange(location: a, length: b - a + 1)) }
        let brace = UInt16(UInt8(ascii: "{")), braceEnd = UInt16(UInt8(ascii: "}"))
        let paren = UInt16(UInt8(ascii: "(")), parenEnd = UInt16(UInt8(ascii: ")"))
        guard let buttonRx = try? NSRegularExpression(pattern: #"\bButton\s*(\(|\{)"#) else { return [] }
        var lines: [Int] = []
        for m in buttonRx.matches(in: s as String, range: NSRange(location: 0, length: s.length)) {
            let p = m.range.location + m.range.length - 1
            var label: String?, end: Int?
            if u[p] == paren {
                guard let q = close(p, paren, parenEnd) else { continue }
                let args = sub(p, q)
                if args.range(of: #"^\(\s*("|LocalizedStringKey|String\(localized)"#, options: .regularExpression) != nil
                    || args.contains("systemImage:")
                    || args.range(of: #"^\(\s*[a-zA-Z_.]+\s*,\s*(systemImage|image|role)"#, options: .regularExpression) != nil { continue }
                if let lm = args.range(of: #"\blabel:\s*\{"#, options: .regularExpression) {
                    let a = p + args.utf16.distance(from: args.startIndex, to: lm.upperBound) - 1
                    guard let b = close(a, brace, braceEnd) else { continue }
                    label = sub(a, b); end = q
                } else {
                    guard let r = at(#"\s*\{"#, q + 1) else { continue }
                    let a = r.location + r.length - 1
                    guard let b = close(a, brace, braceEnd) else { continue }
                    if let r2 = at(#"\s*label:\s*\{"#, b + 1), !args.contains("action:") {
                        let a2 = r2.location + r2.length - 1
                        guard let b2 = close(a2, brace, braceEnd) else { continue }
                        label = sub(a2, b2); end = b2
                    } else { label = sub(a, b); end = b }
                }
            } else {
                guard let b = close(p, brace, braceEnd), let r2 = at(#"\s*label:\s*\{"#, b + 1) else { continue }
                let a2 = r2.location + r2.length - 1
                guard let b2 = close(a2, brace, braceEnd) else { continue }
                label = sub(a2, b2); end = b2
            }
            guard let label, let end, label.contains("Image(") else { continue }
            if label.range(of: #"\b(Text|Label)\s*\("#, options: .regularExpression) != nil || label.contains("accessibilityLabel") { continue }
            // The button's modifier chain.
            var k = end + 1, chain = ""
            while let r = at(#"\s*\.[A-Za-z_]+"#, k) {
                var e = r.location + r.length
                if let o = at(#"\s*[({]"#, e) {
                    let oi = o.location + o.length - 1
                    guard let c = close(oi, u[oi], u[oi] == paren ? parenEnd : braceEnd) else { break }
                    e = c + 1
                }
                chain += sub(k, e - 1); k = e
            }
            if chain.range(of: #"\.accessibility(Label|Element\(children:\s*\.combine)|\.accessibilityRepresentation"#, options: .regularExpression) != nil { continue }
            lines.append(s.substring(to: m.range.location).components(separatedBy: "\n").count)
        }
        return lines
    }

    /// Comments blanked to spaces (newlines kept); string literals left alone.
    static func blankingComments(_ text: String) -> String {
        var out = "", chars = Array(text), i = 0
        while i < chars.count {
            if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { out.append(" "); i += 1 }
            } else if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                while i < chars.count, !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") {
                    out.append(chars[i] == "\n" ? "\n" : " "); i += 1
                }
                if i < chars.count { out.append("  "); i += 2 }
            } else if chars[i] == "\"" {
                out.append(chars[i]); i += 1
                while i < chars.count, chars[i] != "\"", chars[i] != "\n" {
                    if chars[i] == "\\", i + 1 < chars.count { out.append(chars[i]); i += 1 }
                    out.append(chars[i]); i += 1
                }
                if i < chars.count { out.append(chars[i]); i += 1 }
            } else { out.append(chars[i]); i += 1 }
        }
        return out
    }

    @Test("Every icon-only button has an accessibility label")
    func iconButtonsAreNamed() throws {
        let base = Self.repoRoot.appendingPathComponent("maxmailin", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: base.path).filter { $0.hasSuffix(".swift") }.sorted()
        var problems: [String] = []
        for name in names {
            let text = try String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)
            problems += Self.unlabeledIconButtonLines(text).map { "maxmailin/\(name):\($0)" }
        }
        #expect(names.count > 300, "the source tree was found (\(names.count) files)")
        #expect(problems.isEmpty, "icon-only buttons with no accessibility label:\n\(problems.joined(separator: "\n"))")
    }

    @Test("The icon-button rule fires on unnamed buttons only")
    func iconButtonRuleFires() {
        let unnamed = [
            "Button { close() } label: { Image(systemName: \"xmark\") }",
            "Button(action: close) {\n    Image(systemName: \"xmark\")\n}\n.buttonStyle(.plain)\n.help(\"Close\")",
        ]
        for code in unnamed { #expect(Self.unlabeledIconButtonLines(code) == [1], "\(code)") }
        let named = [
            "Button { close() } label: { Image(systemName: \"xmark\") }\n.accessibilityLabel(\"Close\")",
            "Button(action: close) {\n    Image(systemName: \"xmark\")\n}\n.buttonStyle(.plain)\n.accessibilityLabel(\"Close\")",
            "Button(\"Close\", systemImage: \"xmark\") { close() }",
            "Button { close() } label: { Label(\"Close\", systemImage: \"xmark\") }",
            "// Button { close() } label: { Image(systemName: \"xmark\") }",
        ]
        for code in named { #expect(Self.unlabeledIconButtonLines(code).isEmpty, "\(code)") }
    }

    @Test("New 3.0 code has no audit-lesson violations; old files do not get worse")
    func noNewViolations() throws {
        let baselineURL = Self.repoRoot.appendingPathComponent("Scripts/lint_v3_baseline.json")
        let baseline = try JSONDecoder().decode(Baseline.self, from: Data(contentsOf: baselineURL))
        let old = Set(baseline.oldFiles)
        var problems: [String] = []
        var scanned = 0
        for dir in Self.directories {
            let base = Self.repoRoot.appendingPathComponent(dir, isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: base.path).filter { $0.hasSuffix(".swift") }.sorted()
            for name in names {
                let rel = "\(dir)/\(name)"
                let text = try String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)
                scanned += 1
                for (rule, n) in try Self.lint(text) {
                    let allowed = old.contains(rel) ? (baseline.ceilings[rel]?[rule] ?? 0) : 0
                    if n > allowed { problems.append("\(rel): \(rule) \(n) (allowed \(allowed))") }
                }
            }
        }
        #expect(scanned > 300, "the source tree was found (\(scanned) files)")
        #expect(problems.isEmpty, "audit-lesson violations:\n\(problems.joined(separator: "\n"))")
    }

    /// Each rule catches what it is for and ignores comments and allowed lines.
    @Test("Each rule fires on its pattern and not on comments or allowed lines")
    func rulesFire() throws {
        let samples: [(String, String)] = [
            ("discardedSaveOutcome", "_ = await PlatformExport.save(data, name: n)"),
            ("workingSetCap", "let set = workingSet(query: q, cap: 2000)"),
            ("countBreakCap", "if acc.count >= 2_000 { break }"),
            ("forceCast", "let v = x as! String"),
            ("forceTry", "let r = try! NSRegularExpression(pattern: p)"),
            ("silentUserWrite", "try? data.write(to: url)"),
            ("unmanagedSavePanel", "let panel = NSSavePanel()"),
            ("fixedFontSize", "Text(\"Quick Tag:\").font(.system(size: 8))"),
            ("lowContrastForeground", "Text(\"Warning\").foregroundColor(isLate ? .orange : .secondary)"),
            ("fadedText", "Text(\"9 pt\").foregroundColor(.secondary.opacity(0.5))"),
            ("unsafeMotionTransition", ".transition(.move(edge: .top).combined(with: .opacity))"),
            ("bareTapGesture", "row.onTapGesture { open(row) }"),
        ]
        for (rule, line) in samples {
            #expect(try Self.lint(line)[rule] == 1, "\(rule) fires")
            #expect(try Self.lint("// " + line)[rule] == nil, "\(rule) ignores comments")
            #expect(try Self.lint(line + "   // lint:allow reason")[rule] == nil, "\(rule) honours lint:allow")
        }
        let pair = "DocumentRegistry.capture(.report)\nlet x = 1\nlet r = await PlatformExport.save(d)"
        #expect(try Self.lint(pair)["documentBeforeSave"] == 1)
        let near = "let shown = rows.prefix(50)\nText(\"All emails\")"
        #expect(try Self.lint(near)["allNextToCap"] == 1)
        let group = "        Group {\n            if let info {\n                Text(info)\n            }\n        }\n        .task { info = await load() }"
        #expect(try Self.lint(group)["taskOnEmptyGroup"] == 1)
        let withElse = group.replacingOccurrences(of: "            }\n        }", with: "            } else {\n                Color.clear\n            }\n        }")
        #expect(try Self.lint(withElse)["taskOnEmptyGroup"] == nil, "an else branch keeps a view there")
    }
}

/// Larger Text: `.scaledFont(size:)` scales with the nearest text style and
/// never draws below 11 pt on iPhone and iPad.
@Suite("Scaled point-size fonts")
struct ScaledSystemFontTests {

    @Test("Each design size follows the text style nearest to it")
    func nearestTextStyle() {
        let expected: [(CGFloat, Font.TextStyle)] = [
            (7, .caption2), (11, .caption2), (12, .caption), (13, .footnote), (14, .subheadline),
            (16, .callout), (17, .body), (20, .title3), (22, .title2), (28, .title), (40, .largeTitle),
        ]
        for (size, style) in expected {
            #expect(ScaledSystemFont.textStyle(forPointSize: size) == style, "\(size) pt")
        }
    }

    @Test("Below 11 pt is raised on iPhone and iPad; the Mac keeps the design size")
    func minimumLegibleSize() {
        #if os(iOS)
        #expect(ScaledSystemFont.baseSize(8) == 11)
        #else
        #expect(ScaledSystemFont.baseSize(8) == 8)
        #endif
        #expect(ScaledSystemFont.baseSize(14) == 14)
    }
}

/// Sufficient Contrast: the readable tints and the badge-text rule.
@Suite("Readable colours")
struct ReadableColourTests {

    @Test("Each readable tint reaches 4.5:1 on white, grouped and Mac window backgrounds")
    func tintsPassAA() {
        for tint in ReadableTint.all {
            for background: UInt32 in [0xFFFFFF, 0xF2F2F7, 0xECECEC] {
                #expect(ReadableTint.contrast(tint, background) >= 4.5,
                        "\(String(tint, radix: 16)) on \(String(background, radix: 16))")
            }
        }
        // The system tints they replace do not (orange #FF9500 on white).
        #expect(ReadableTint.contrast(0xFF9500, 0xFFFFFF) < 3)
    }

    @Test("Badge text is white on dark fills and black on light ones")
    func badgeText() {
        func lum(_ rgb: UInt32) -> Double { (ReadableTint.contrast(rgb, 0x000000) - 1) * 0.05 }
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0xFF9500)) == false)   // orange
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0xFFCC00)) == false)   // yellow
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0x34C759)) == false)   // green
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0xB84000)) == true)    // readable orange
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0xFF3B30)) == false)   // red: black 5.9 > white 3.6
        #expect(ReadableTextOnFill.textIsWhite(onLuminance: lum(0x1C1C1E)) == true)
    }
}

/// Reduce Motion: moving transitions become a fade.
@Suite("Motion-safe transitions")
struct MotionSafeTransitionTests {
    @Test("Under Reduce Motion the transition is a fade; otherwise it is kept")
    func reduceMotionFades() {
        let slide = AnyTransition.move(edge: .top)
        // The descriptions tell a fade from a slide, so the checks below mean something.
        #expect(String(describing: AnyTransition.opacity) != String(describing: slide))
        #expect(String(describing: MotionSafeTransition.transition(slide, reduceMotion: true)) == String(describing: AnyTransition.opacity))
        #expect(String(describing: MotionSafeTransition.transition(slide, reduceMotion: false)) == String(describing: slide))
    }
}

/// HIG: with an archive open, iPad uses the system split view (sidebar · list ·
/// email), not hand-built fixed-width panes.
@Suite("iPad layout")
struct IPadLayoutTests {
    private static let contentView = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("maxmailin/ContentView.swift")

    /// The source between `start` and the next `private var`/`private func`.
    private static func member(_ start: String, in text: String) -> String? {
        guard let a = text.range(of: start) else { return nil }
        let rest = text[a.upperBound...]
        let end = rest.range(of: #"\n    private (var|func) "#, options: .regularExpression)?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    @Test("An open archive shows NavigationSplitView with three columns")
    func splitViewIsDefault() throws {
        let text = try String(contentsOf: Self.contentView, encoding: .utf8)
        let layout = try #require(Self.member("private var iPadLayout: some View {", in: text))
        #expect(layout.contains("if modelVM.showParsedList && !useLegacyIPadPanes {\n                iPadSplitPanes"))
        let split = try #require(Self.member("private var iPadSplitPanes: some View {", in: text))
        #expect(split.contains("NavigationSplitView(columnVisibility:"))
        #expect(split.contains("} content: {") && split.contains("} detail: {"))
        #expect(split.contains("ContentUnavailableView(\"No Email Selected\""))
        #expect(text.contains("@AppStorage(\"ipad.legacyPanes\") private var useLegacyIPadPanes = false"))
    }
}

/// Platform conventions checked on the built app (Apple-standards item 6).
@Suite("Platform conventions")
struct PlatformConventionTests {
    static let usageKeys = ["NSDesktopFolderUsageDescription", "NSDocumentsFolderUsageDescription",
                            "NSDownloadsFolderUsageDescription", "NSFaceIDUsageDescription",
                            "NSSpeechRecognitionUsageDescription"]
    static let languages = ["de", "es", "fr", "hi", "it", "ja", "ko", "pt-BR", "zh-Hans", "zh-Hant"]

    @Test("Every permission prompt ships translated in all 10 languages")
    func permissionPromptsAreTranslated() throws {
        for language in Self.languages {
            let path = try #require(Bundle.main.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language),
                                    "InfoPlist.strings for \(language)")
            let table = try #require(NSDictionary(contentsOfFile: path) as? [String: String])
            for key in Self.usageKeys {
                let english = Bundle.main.object(forInfoDictionaryKey: key) as? String
                let value = try #require(table[key], "\(key) in \(language)")
                #expect(!value.isEmpty && value != english, "\(key) in \(language) is translated")
            }
        }
    }

    /// The Mac build writes an empty UIBackgroundModes (iOS-only key), so the
    /// check reads the Info.plist files both editions are built from.
    @Test("The background analysis task can be scheduled on iPhone and iPad")
    @MainActor
    func backgroundProcessingIsDeclared() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for name in ["Info.plist", "Info-Connected.plist"] {
            let data = try Data(contentsOf: root.appendingPathComponent(name))
            let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let modes = plist["UIBackgroundModes"] as? [String] ?? []
            #expect(modes.contains("processing"), "\(name): BGProcessingTaskRequest is refused without the processing mode")
            let permitted = plist["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
            #expect(permitted.contains(BackgroundAnalysisManager.taskIdentifier), "\(name)")
        }
    }

    @Test("⌘? is left to the Help menu's search field")
    func helpSearchShortcutIsFree() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("maxmailin/mailinApp.swift")
        let text = try String(contentsOf: app, encoding: .utf8)
        #expect(!text.contains(#".keyboardShortcut("?", modifiers: [.command])"#))
    }
}

/// 5.0 A-01 (Apple-standards follow-up from 232de91): every node the
/// relationship graph draws is its own accessibility element.
@Suite("Relationship graph nodes are accessibility elements")
struct RelationshipGraphAccessibilityTests {

    @Test("One element per node, with the name, count, sent and received")
    @MainActor
    func oneElementPerNode() {
        let layout = GraphLayout()
        var me = GraphLayout.GraphNode(id: "me@example.com", name: "Me", emailCount: 5, sentiment: 0, position: .zero)
        me.isCenterNode = true
        var ann = GraphLayout.GraphNode(id: "ann@example.com", name: "Ann Lee", emailCount: 3, sentiment: 0, position: .zero)
        ann.sentCount = 2
        ann.receivedCount = 1
        let bob = GraphLayout.GraphNode(id: "bob@example.com", name: "Bob", emailCount: 2, sentiment: 0, position: .zero)
        layout.nodes = [me, ann, bob]

        let elements = layout.accessibilityNodes()
        #expect(elements.map(\.id) == layout.nodes.map(\.id))
        #expect(elements.filter(\.isCenter).map(\.id) == ["me@example.com"])
        #expect(elements[1].label == String(localized: "Ann Lee, 3 emails"))
        #expect(elements[1].value == String(localized: "2 sent, 1 received"))
        #expect(elements[0].label.hasPrefix(String(localized: "You")))
    }

    @Test("The canvas exposes the node elements instead of hiding its children")
    func canvasUsesNodeElements() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("maxmailin/RelationshipGraphView.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let canvas = try #require(text.range(of: "private var graphCanvas"))
        let body = String(text[canvas.lowerBound...].prefix(6_000))
        #expect(body.contains(".accessibilityChildren"))
        #expect(body.contains("graphLayout.accessibilityNodes()"))
        #expect(!body.contains(".accessibilityElement(children: .ignore)"))
        #expect(!text.contains("(follow-up)"))
    }
}

#if os(macOS)
import AppKit

/// 5.0 A-02 (Apple-standards follow-up from 048028b): Edit keeps the archive's
/// ⌘F and gets back the system Spelling and Grammar, Substitutions,
/// Transformations and Speech submenus.
@Suite("Edit menu text services")
struct TextServicesCommandsTests {

    @Test("The four system submenus, each action one a text view answers")
    func systemSubmenus() {
        let titles = TextServicesCommands.submenus.map { String(localized: $0.title) }
        #expect(titles == ["Spelling and Grammar", "Substitutions", "Transformations", "Speech"])
        let items = TextServicesCommands.submenus.flatMap(\.items)
        #expect(items.count == 8)
        for item in items {
            #expect(NSTextView.instancesRespond(to: item.action), "\(item.action)")
        }
        let shortcuts = items.compactMap(\.shortcut).map { "\($0.key.character)" }
        #expect(shortcuts == [":", ";"], "the system's ⌘: and ⌘;")
        #expect(!shortcuts.contains("f"), "⌘F stays with the archive search")
    }

    @Test("Every title is translated in the 10 languages")
    func translated() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("maxmailin/Localizable.xcstrings"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        let keys = TextServicesCommands.submenus.flatMap { [$0.title.key] + $0.items.map(\.title.key) }
        for key in keys {
            let locs = (strings[key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
            for lang in ["de", "es", "fr", "hi", "it", "ja", "ko", "pt-BR", "zh-Hans", "zh-Hant"] {
                #expect(locs[lang] != nil, "\(key) in \(lang)")
            }
        }
    }

    @Test("The Edit menu's text group shows them")
    func wiredIntoEditMenu() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("maxmailin/mailinApp.swift"), encoding: .utf8)
        let group = try #require(app.range(of: "CommandGroup(replacing: .textEditing)"))
        let body = String(app[group.lowerBound...].prefix(2_000))
        #expect(body.contains("TextServicesCommands.menus"))
    }
}
#endif
