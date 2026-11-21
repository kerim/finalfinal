//
//  DiagnosticLogPrivacyTests.swift
//  final finalTests
//
//  t-561c4083: the diagnostic log (the file the user's Diagnostics switch writes, and which they may attach to a bug report)
//  must not hold key codes or pieces of the document. Document text goes into a log line only through `DebugLog.docText`,
//  which writes `len=<n>` unless the developer-only switch (`FF_DEV_LOG_KEYS_AND_TEXT=1`) is on.
//
//  WHAT THE SOURCE SCAN COVERS, AND WHAT IT DOES NOT. It covers the NAMED expressions (`bannedPatterns`, plus the ones scoped
//  to a call's label) inside the parentheses of a `DebugLog.log / always / alwaysPersisted` call, and a message built into a
//  variable whose name says "message", "msg" or "log" (the shape of the zoom heading line). It does NOT see document text
//  under a name that is not in the list, or text that reaches a call by another route (a message built several steps away,
//  a helper that logs on the caller's behalf). It is a guard against the known leaks coming back, not proof that no other
//  line leaks; the end-to-end proof is the UI test that searches the real log. Add a pattern when a new text-bearing line
//  appears. The expected values here are worked out by hand from the rule (a length is the character count), never read
//  back from the code.
//
//  Errors from a page call (t-c151766b) have their own two checks: a bare `\(error)` within `pageCallWindow` lines after an
//  `evaluateJavaScript(` / `callAsyncJavaScript(` / `evaluateJS(` call or a `submission.result` switch, and any use of WebKit's
//  `WKJavaScriptExceptionMessage` key outside `DebugLog.jsErrorSummary`. They do not see a page-call error that is logged from
//  further away (passed up through a helper that throws, say): such a log line names the error through `jsErrorSummary` too.
//
//  Image file names and the errors of an image import (t-82bd373f): an image's name or path is logged only as `DebugLog.fileName(...)`
//  (length and image extension). The scan keeps it so in MediaSchemeHandler, the replaceBlocks image block line (`imageSrc`) and the
//  duplicate-insert line, and a separate scan keeps `localizedDescription` (and a bare error in a line about an image) out of the image
//  handlers' lines, which use `DebugLog.errorKind(error)`. It does not see an image name under a variable name that is not in the list.
//

import Foundation
import Testing
@testable import final_final

@Suite("Diagnostic log keeps no key codes or document text (t-561c4083)")
struct DiagnosticLogPrivacyTests {

    @Test func docTextIsLengthOnlyWhenTheDeveloperSwitchIsOff() {
        #expect(DebugLog.docText("Zyxquorbit and more", developerDetail: false) == "len=19")
        #expect(DebugLog.docText("", developerDetail: false) == "len=0")
        #expect(DebugLog.docText("Zyxquorbit", developerDetail: true) == "\"Zyxquorbit\"")
    }

    /// The scanner itself works: raw text is flagged, a length or a docText-wrapped text is not, also when nested, and a
    /// label-scoped name (a bare `line` in a stripNotesSection call) is flagged only inside that call.
    @Test func scannerFlagsOnlyRawText() {
        let source = #"""
        DebugLog.log(.footnotes, "fragment=\"\(row.markdownFragment)\" n=\(row.markdownFragment.count) ok=\(DebugLog.docText(row.markdownFragment))")
        DebugLog.log(.sync, { let firstHeading = "x"; return "firstH=\"\(firstHeading)\" ok=\(DebugLog.docText(firstHeading))" }())
        DebugLog.log(.proofing, "bad: \(dropped.map { "\($0.word)[\($0.ruleId ?? "?")]" }.joined(separator: ", "))")
        DebugLog.log(.proofing, "good: \(dropped.map { "\(DebugLog.docText($0.word))[\($0.ruleId ?? "?")]" }.joined(separator: ", "))")
        DebugLog.log(.lifecycle, "project \(project.title) empty=\(first.title.isEmpty)")
        DebugLog.log(.footnotes, "stripNotesSection: opened line=\"\(line.prefix(60))\" ok=\(DebugLog.docText(line)) n=\(line.count)")
        DebugLog.log(.editor, "[CURSOR-SYNC] Relay: line=\(position.line) col=\(position.column)")
        """#
        let flagged = Self.rawTextExpressions(in: source).map { $0.expression.trimmingCharacters(in: .whitespaces) }
        #expect(flagged == [
            "row.markdownFragment",
            "firstHeading",
            #"dropped.map { "\($0.word)[\($0.ruleId ?? "?")]" }.joined(separator: ", ")"#,
            "$0.word",
            "line.prefix(60)"
        ])
    }

    /// The key-code check flags a key code interpolated into a line or passed to a call, except through the key monitor's
    /// own `keyPressLine` (which leaves the code out unless the developer switch is on).
    @Test func scannerFlagsOnlyKeyCodes() {
        let source = #"""
        DebugLog.log(.undo, "key \(event.keyCode)")
        DebugLog.alwaysPersisted("[TRANS] dropped the resend (code=\(keyCode))")
        DebugLog.log(.undo, keyPressLine(t: 1, code: event.keyCode, inEditor: true))
        DebugLog.log(.undo, "echo t=\(t)")
        """#
        let leaking = Self.debugLogCalls(in: source).filter { Self.carriesKeyCode($0.text) }.map { $0.line }
        #expect(leaking == [1, 2])
    }

    /// The hoisted-message check flags raw text in a `let …Message/Msg/Log… = "…"` string (the zoom heading line was built
    /// that way and passed to the log afterwards), also over a `+` continuation, and nothing else.
    @Test func scannerFlagsOnlyHoistedLogMessagesWithRawText() {
        let source = #"""
        let headingLogMessage = "[Zoom] Heading: id=\(block.id), " +
            "fragment=\"\(String(block.markdownFragment.prefix(80)))\""
        let sizeLogMessage = "[Zoom] n=\(block.markdownFragment.count)"
        let wrappedLogMessage = "[Zoom] fragment=\(DebugLog.docText(block.markdownFragment))"
        let unrelated = "\(block.markdownFragment)"
        """#
        let flagged = Self.hoistedLogMessages(in: source).flatMap { message in
            Self.interpolations(in: message.text).filter { Self.isRawText($0, callText: message.text) }
        }
        #expect(flagged == ["String(block.markdownFragment.prefix(80))"])
    }

    /// No DebugLog call in the app interpolates one of the named text expressions except through DebugLog.docText. The scan
    /// must have looked at the calls: a scan that found nothing to look at would pass this test for the wrong reason.
    @Test func noLogCallInterpolatesDocumentTextDirectly() throws {
        var offenders: [String] = []
        var callCount = 0
        for file in try Self.appSources() {
            callCount += Self.debugLogCalls(in: file.source).count
            for hit in Self.rawTextExpressions(in: file.source) {
                offenders.append("\(file.name):\(hit.line): \(hit.expression)")
            }
        }
        #expect(callCount > 1000, "the scan saw only \(callCount) DebugLog calls (the app has well over a thousand)")
        #expect(offenders.isEmpty, "log lines that put document text in the log: \(offenders)")
    }

    /// No DebugLog call in the app carries a key code.
    @Test func noLogCallCarriesAKeyCode() throws {
        var offenders: [String] = []
        for file in try Self.appSources() {
            for call in Self.debugLogCalls(in: file.source) where Self.carriesKeyCode(call.text) {
                offenders.append("\(file.name):\(call.line)")
            }
        }
        #expect(offenders.isEmpty, "log lines that carry a key code: \(offenders)")
    }

    /// No `let …Message/Msg/Log… = "…"` string in the app interpolates one of the named text expressions: a message built
    /// outside the log call is not seen by the call scan above.
    @Test func noHoistedLogMessageInterpolatesDocumentText() throws {
        var offenders: [String] = []
        for file in try Self.appSources() {
            for message in Self.hoistedLogMessages(in: file.source) {
                for expression in Self.interpolations(in: message.text) where Self.isRawText(expression, callText: message.text) {
                    offenders.append("\(file.name):\(message.line): \(expression)")
                }
            }
        }
        #expect(offenders.isEmpty, "log messages built outside the call that put document text in the log: \(offenders)")
    }

    // MARK: - Errors that came from a page call (t-c151766b)

    /// The page-call scan itself works: a bare error interpolated within a few lines after a page call is flagged, in a log call or in
    /// a reason string, while the summary helper, `localizedDescription`, a page call whose error is swallowed by `try?`, a mention in
    /// a comment, and a bare error far from any page call are not.
    @Test func scannerFlagsOnlyBareErrorsNearPageCalls() {
        let flaggedSource = #"""
        webView.evaluateJavaScript(script) { _, error in
            DebugLog.log(.editor, "bad: \(error)")
            DebugLog.log(.editor, "good: \(DebugLog.jsErrorSummary(error))")
            DebugLog.log(.editor, "fine: \(error.localizedDescription)")
            return .refused(reason: "the page call threw: \(error as NSError)")
        }
        """#
        #expect(Self.bareErrorsNearPageCalls(in: flaggedSource).map { $0.line } == [2, 5])

        let swallowedSource = #"""
        _ = try? await webView.evaluateJavaScript(script)
        DebugLog.log(.sync, "a database error: \(error)")
        """#
        #expect(Self.bareErrorsNearPageCalls(in: swallowedSource).isEmpty)

        let commentedSource = #"""
        // evaluateJavaScript(script) is only mentioned in this comment
        DebugLog.log(.sync, "a database error: \(error)")
        """#
        #expect(Self.bareErrorsNearPageCalls(in: commentedSource).isEmpty)

        let farSource = "webView.evaluateJavaScript(script) { _, _ in }\n"
            + String(repeating: "let unrelated = 1\n", count: Self.pageCallWindow + 2)
            + #"DebugLog.log(.sync, "a database error: \(error)")"#
        #expect(Self.bareErrorsNearPageCalls(in: farSource).isEmpty)

        let resultSource = #"""
        switch submission.result {
        case .failure(let error):
            DebugLog.alwaysPersisted("the call threw (\(err))")
        """#
        #expect(Self.bareErrorsNearPageCalls(in: resultSource).map { $0.line } == [3])
    }

    /// No log line or reason string in the app interpolates a bare error within a few lines after a page call. A page call's error
    /// (WebKit's `NSError`) prints its whole `userInfo` through `\(error)`, which holds the JavaScript exception's message, which can
    /// quote document text. `DebugLog.jsErrorSummary(error)` writes the code, the line and the message's length instead.
    @Test func noPageCallErrorIsLoggedWhole() throws {
        var offenders: [String] = []
        var pageCallCount = 0
        for file in try Self.appSources() {
            pageCallCount += file.source.components(separatedBy: "evaluateJavaScript(").count - 1
            for hit in Self.bareErrorsNearPageCalls(in: file.source) {
                offenders.append("\(file.name):\(hit.line): \(hit.text)")
            }
        }
        #expect(pageCallCount > 50, "the scan saw only \(pageCallCount) evaluateJavaScript calls (the app has well over a hundred)")
        #expect(offenders.isEmpty, "page-call errors logged whole (use DebugLog.jsErrorSummary): \(offenders)")
    }

    /// No app source names WebKit's exception-message key except `DebugLog.jsErrorSummary`, which writes only the message's length.
    @Test func onlyTheSummaryHelperReadsTheJavaScriptExceptionMessage() throws {
        var offenders: [String] = []
        for file in try Self.appSources() where file.name != "DebugLog.swift" {
            for (index, text) in file.source.components(separatedBy: "\n").enumerated()
            where text.contains("WKJavaScriptExceptionMessage") {
                offenders.append("\(file.name):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "sources that read the JavaScript exception's message (use DebugLog.jsErrorSummary): \(offenders)")
    }

    // MARK: - Source scan helpers (UTF-16 throughout, so NSRange offsets and indices agree)

    /// How many lines after a page call a bare error still counts as that call's error (the completion handler or catch block of a
    /// call sits within a few lines of it; the widest in the app is about ten).
    static let pageCallWindow = 14

    /// Every line of `source` that interpolates a bare error (`\(error)`, `\(err)`, `\(error as NSError)`) within `pageCallWindow` lines
    /// after a page call (`evaluateJavaScript(`, `callAsyncJavaScript(`, `evaluateJS(`, or a `submission.result` switch, whose failure
    /// holds the page call's error) that does not swallow its own error with `try?`. Comment lines are skipped.
    static func bareErrorsNearPageCalls(in source: String) -> [(line: Int, text: String)] {
        let lines = source.components(separatedBy: "\n")
        // swiftlint:disable:next force_try
        let pageCall = try! NSRegularExpression(pattern: #"(evaluateJavaScript|callAsyncJavaScript|evaluateJS)\(|submission\.result"#)
        // swiftlint:disable:next force_try
        let bareError = try! NSRegularExpression(pattern: #"\\\(\s*(error|err|nsError)(\s+as\s+\w+)?\s*\)"#)
        func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
        }
        func isCode(_ text: String) -> Bool { !text.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        var found: [(line: Int, text: String)] = []
        for (index, text) in lines.enumerated() where isCode(text) && matches(bareError, text) {
            let window = lines[max(0, index - pageCallWindow)...index]
            if window.contains(where: { isCode($0) && !$0.contains("try?") && matches(pageCall, $0) }) {
                found.append((index + 1, text.trimmingCharacters(in: .whitespaces)))
            }
        }
        return found
    }

    /// The expressions that carry document text into a log line (t-561c4083), by the names they had when the leaks were
    /// found. Exact identifiers only: a broad `title` would flag the project titles that are left in the log on purpose.
    static let bannedPatterns: [String] = [
        #"\bmarkdownFragment\b"#,                          // a block's text (footnote, image, migration, zoom lines)
        #"\bfragment\b"#,                                  // the same, under a local name
        #"\bfirstHeading\b"#,                              // BlockSyncService setContentWithBlockIds firstH=
        #"\bfirstLine\(of:[^)]*startingWith:"#,            // MilkdownCoordinator+MessageHandlers ContentPush firstH=
        #"\bfirst\.title\b"#,                              // ContentView Version History first section title
        #"\b(head|tail)\.replacingOccurrences\b"#,         // LanguageToolProvider [LT] head / tail
        #"\$0\.word\b"#,                                   // SpellCheckService spellingBucket sample
        #"\bfrag\b"#,                                      // FootnoteSyncService orphan sweep: a trimmed block text
        #"\bcurrentBlock\b"#,                              // BlockParser+Splitting list-interruption guard: the block's text
        #"\bpandocStderr\b"#,                              // ExportService+PandocProcess citation-filter failure: pandoc quotes the text (t-c151766b)
        #"\bimageSrc\b"#                                   // an image's path (`media/<name>`); only inside DebugLog.fileName (t-82bd373f)
    ]

    /// Names that are banned only inside a call whose own text carries the label (the least brittle form for a name as
    /// common as `line`, which is also a cursor line number elsewhere): the label is a fixed string in the log line.
    static let labelScopedPatterns: [(label: String, pattern: String)] = [
        ("stripNotesSection:", #"\bline\b"#),              // FootnoteSyncService stripNotesSection: a line of the document
        // MediaSchemeHandler (t-82bd373f): an image's file name or path -- the requested name, the URL, the resolved file URL or its
        // path, the media directory -- reaches its log lines only through `DebugLog.fileName(...)` (length and extension).
        ("[MediaSchemeHandler]", #"\b(filename|fileURL|url|mediaDir)\b|\.path\b"#),
        // Database+BlocksInsert: the path of the duplicate image the batch skipped; only through `DebugLog.fileName(...)`.
        ("Skipped duplicate image insert", #"\bsrc\b"#),
        // Database+BlocksReplace: the line lists a dictionary keyed by image path (`media/<name>`). Its keys reach the line only through
        // `imageMetaBySrc.map { ... DebugLog.fileName($0.key) ... }`: the dictionary itself, or its keys by any other spelling
        // (`.keys`, `$0.key`, a bare `$0`), is flagged. (`withoutSafeLogHelperCalls` has already cut the `fileName(...)` call out, so what
        // is left of the allowed form is `imageMetaBySrc.map { ... $0.value ... }`, which neither alternative matches.)
        ("Image metadata to preserve", #"\bimageMetaBySrc\b(?!\.map\s*\{)|\$0\b(?!\.value\b)"#)
    ]

    static func repoRoot(_ testFilePath: String = #filePath) -> URL {
        URL(fileURLWithPath: testFilePath)
            .deletingLastPathComponent()   // Tier1/
            .deletingLastPathComponent()   // final finalTests/
            .deletingLastPathComponent()   // repo root
    }

    /// Every Swift source file of the app (`final final/`), as (file name, text).
    static func appSources() throws -> [(name: String, source: String)] {
        let root = repoRoot().appendingPathComponent("final final")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var sources: [(name: String, source: String)] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            sources.append((url.lastPathComponent, text))
        }
        return sources
    }

    static func debugLogCalls(in source: String) -> [(line: Int, text: String)] {
        let units = Array(source.utf16)
        // swiftlint:disable:next force_try
        let regex = try! NSRegularExpression(pattern: #"DebugLog\.(log|always|alwaysPersisted)\s*\("#)
        var calls: [(line: Int, text: String)] = []
        for match in regex.matches(in: source, range: NSRange(location: 0, length: units.count)) {
            let start = match.range.location + match.range.length
            guard let end = closingParen(in: units, from: start) else { continue }
            let line = units[..<match.range.location].filter { $0 == 10 }.count + 1
            calls.append((line, String(decoding: units[start..<end], as: UTF16.self)))
        }
        return calls
    }

    /// Every interpolation in a DebugLog call of `source` that puts one of the named text expressions in the line.
    static func rawTextExpressions(in source: String) -> [(line: Int, expression: String)] {
        debugLogCalls(in: source).flatMap { call in
            interpolations(in: call.text)
                .filter { isRawText($0, callText: call.text) }
                .map { (line: call.line, expression: $0) }
        }
    }

    /// A call whose text mentions `keyCode`, other than the key monitor's own `keyPressLine(…)` call.
    static func carriesKeyCode(_ callText: String) -> Bool {
        callText.range(of: #"\bkeyCode\b"#, options: .regularExpression) != nil && !callText.contains("keyPressLine(")
    }

    /// Every `let/var <name containing message, msg or log> = "…"` statement, with its `+` continuation lines, as (line, text).
    static func hoistedLogMessages(in source: String) -> [(line: Int, text: String)] {
        let lines = source.components(separatedBy: "\n")
        // swiftlint:disable:next force_try
        let start = try! NSRegularExpression(
            pattern: #"^\s*(?:let|var)\s+\w*(?:[Mm]essage|[Mm]sg|[Ll]og)\w*\s*(?::\s*String\s*)?=\s*"#)
        var found: [(line: Int, text: String)] = []
        var index = 0
        while index < lines.count {
            let first = lines[index]
            guard start.firstMatch(in: first, range: NSRange(location: 0, length: first.utf16.count)) != nil else {
                index += 1
                continue
            }
            var text = first
            var next = index + 1
            while text.trimmingCharacters(in: .whitespaces).hasSuffix("+"), next < lines.count {
                text += "\n" + lines[next]
                next += 1
            }
            found.append((index + 1, text))
            index = next
        }
        return found
    }

    static func closingParen(in units: [UInt16], from start: Int) -> Int? {
        var depth = 1
        var index = start
        while index < units.count {
            if units[index] == 40 { depth += 1 } else if units[index] == 41 {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    /// The expression inside every `\( … )` in `text`, nested ones included.
    static func interpolations(in text: String) -> [String] {
        let units = Array(text.utf16)
        var result: [String] = []
        var index = 0
        while index + 1 < units.count {
            if units[index] == 92, units[index + 1] == 40, let end = closingParen(in: units, from: index + 2) {
                result.append(String(decoding: units[(index + 2)..<end], as: UTF16.self))
            }
            index += 1
        }
        return result
    }

    /// `expression` with every call of the log-safe helpers cut out, wherever it sits: `DebugLog.docText( … )` (writes a text's length)
    /// and `DebugLog.fileName( … )` (writes an image name's length and extension). Add a helper's call prefix to the list below when a new
    /// helper that writes only a length, a kind or a whitelisted word is added to `DebugLog`.
    static func withoutSafeLogHelperCalls(_ expression: String) -> String {
        var units = Array(expression.utf16)
        for allowedCall in ["DebugLog.docText(", "DebugLog.fileName("] {
            let marker = Array(allowedCall.utf16)
            var index = 0
            while index + marker.count <= units.count {
                if Array(units[index..<(index + marker.count)]) == marker,
                   let end = closingParen(in: units, from: index + marker.count) {
                    units.removeSubrange(index...end)
                } else {
                    index += 1
                }
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// An interpolation that puts document text in the line: it still names a banned expression (one of `bannedPatterns`, or a
    /// label-scoped one when `callText` carries the label) once the log-safe helper calls (`DebugLog.docText(…)`,
    /// `DebugLog.fileName(…)`) are cut out, and that use is not followed by `.count`, `.utf16.count` or `.isEmpty`.
    static func isRawText(_ expression: String, callText: String = "") -> Bool {
        let rest = withoutSafeLogHelperCalls(expression) as NSString
        let patterns = bannedPatterns + labelScopedPatterns.filter { callText.contains($0.label) }.map { $0.pattern }
        for pattern in patterns {
            // swiftlint:disable:next force_try
            let regex = try! NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: rest as String, range: NSRange(location: 0, length: rest.length)) {
                let after = rest.substring(from: match.range.location + match.range.length)
                if after.range(of: #"^(\.utf16)?\.count\b|^\.isEmpty\b"#, options: .regularExpression) == nil { return true }
            }
        }
        return false
    }
}

// The image-name scans live in an extension only to keep the suite struct under SwiftLint's type_body_length limit.
extension DiagnosticLogPrivacyTests {

    // MARK: - Image file names and the errors of an image import (t-82bd373f)

    /// The source files whose log lines are about picking or pasting an image: both editors' image handlers and the presenter that
    /// writes their failure line.
    static let imageImportLogFiles: Set<String> = [
        "MilkdownCoordinator+Images.swift", "CodeMirrorCoordinator+Images.swift", "ImageImportErrorPresenter.swift"
    ]

    /// The spellings that put an error's own text in a log line, anywhere in the image-import files: its description, its failure
    /// reason, its `userInfo` (a Cocoa file error keeps the path and URL there), or the error printed through `String(describing:)`
    /// (the same text as `\(error)`). For a failed copy that text names the file the writer picked.
    static let imageErrorTextPatterns: [String] = [
        #"\blocalizedDescription\b"#,
        #"\blocalizedFailureReason\b"#,
        #"\b(error|err)\.userInfo\b"#,
        #"\bString\(describing:\s*(error|err)\)"#
    ]

    /// Every interpolation in a DebugLog call of `source` (a file of the image-import code) that puts an error's text in the line:
    /// one of `imageErrorTextPatterns` (for a failed copy, a Cocoa file error that names the file), or, in a line about an image
    /// ("Image paste failed", "image paste failed", ...), the bare error, whose description prints the same text.
    /// `DebugLog.errorKind(error)` is what such a line uses. A line about an image is found by "image " in any case, except the
    /// `Failed to update image meta: \(error)` lines, which log a database error on purpose (`docs/guides/debug-logging.md`): if that
    /// line is reworded, the scan flags it and the wording here has to follow.
    static func imageErrorTextInLogCalls(in source: String) -> [(line: Int, expression: String)] {
        debugLogCalls(in: source).flatMap { call in
            let aboutAnImage = call.text.range(of: "image ", options: .caseInsensitive) != nil
                && !call.text.contains("Failed to update image meta")
            return interpolations(in: call.text).filter { expression in
                imageErrorTextPatterns.contains { expression.range(of: $0, options: .regularExpression) != nil }
                    || (aboutAnImage
                        && expression.range(of: #"^\s*(error|err)(\s+as\s+\w+)?\s*$"#, options: .regularExpression) != nil)
            }
            .map { (line: call.line, expression: $0) }
        }
    }

    /// The scan flags an image's name or path interpolated in a MediaSchemeHandler line, an image path in the replaceBlocks and
    /// duplicate-insert lines, the dictionary of image paths (or its keys) in the `Image metadata to preserve` line, and nothing that
    /// goes through `DebugLog.fileName(...)` (nor the dictionary's `.count`).
    @Test func scannerFlagsImageNamesAndPathsOnlyOutsideFileName() {
        let source = #"""
        DebugLog.log(.scheme, "[MediaSchemeHandler] File not found: \(fileURL.path)")
        DebugLog.log(.scheme, "[MediaSchemeHandler] No filename in URL: \(url)")
        DebugLog.log(.scheme, "[MediaSchemeHandler] Path traversal attempt blocked: \(filename)")
        DebugLog.log(.scheme, "[MediaSchemeHandler] File not found: \(DebugLog.fileName(filename))")
        DebugLog.log(.scheme, "[MediaSchemeHandler] No filename in URL: \(DebugLog.fileName(url.lastPathComponent))")
        DebugLog.log(.data, "[replaceBlocks] Image block src=\(block.imageSrc ?? "nil") width=\(block.imageWidth ?? -1)")
        DebugLog.log(.data, "[replaceBlocks] Image block src=\(DebugLog.fileName(block.imageSrc ?? "")) width=\(block.imageWidth ?? -1)")
        DebugLog.log(.data, "[Blocks] Skipped duplicate image insert: \(src)")
        DebugLog.log(.data, "[Blocks] Skipped duplicate image insert: \(DebugLog.fileName(src))")
        DebugLog.log(.data, "[Blocks] another line with a src of \(src) is not about an image insert")
        DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: \(imageMetaBySrc)")
        DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: \(imageMetaBySrc.map { $0.key })")
        DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: " +
            "\(imageMetaBySrc.map { "\(DebugLog.fileName($0.key)) width=\($0.value.imageWidth ?? -1)" })")
        DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: \(Array(imageMetaBySrc.keys))")
        DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: \(imageMetaBySrc.count) images")
        """#
        let flagged = Self.rawTextExpressions(in: source)
        #expect(flagged.map { $0.line } == [1, 2, 3, 6, 8, 11, 12, 15])
        #expect(flagged.map { $0.expression } == [
            "fileURL.path", "url", "filename", #"block.imageSrc ?? "nil""#, "src",
            "imageMetaBySrc", "imageMetaBySrc.map { $0.key }", "Array(imageMetaBySrc.keys)"
        ])
    }

    /// The image-error scan flags the spellings of an error's text (`imageErrorTextPatterns`: `localizedDescription`,
    /// `localizedFailureReason`, `.userInfo`, `String(describing:)`) anywhere in the image-import files and a bare error in a line about
    /// an image (in any case: "Image" or "image"), and leaves `DebugLog.errorKind(error)`, the page-call summary, and the bare error of
    /// the image-metadata database line alone.
    @Test func scannerFlagsOnlyErrorTextInImageImportLogLines() {
        let source = #"""
        DebugLog.log(.editor, "[MilkdownEditor] Image import failed: \(error.localizedDescription)")
        DebugLog.log(.editor, "[MilkdownEditor] Image paste failed: \(error)")
        DebugLog.log(.editor, "[CodeMirrorEditor] picked file went wrong: \(error.localizedDescription)")
        DebugLog.log(.editor, "[MilkdownEditor] Image import failed: \(DebugLog.errorKind(error))")
        DebugLog.log(.editor, "[MilkdownEditor] Failed to update image meta: \(error)")
        DebugLog.log(.editor, "[MilkdownEditor] insertImage JS error: \(DebugLog.jsErrorSummary(error))")
        DebugLog.log(.editor, "[\(editor)] Image \(action) failed: \(DebugLog.errorKind(error))")
        DebugLog.log(.editor, "[MilkdownEditor] image paste failed: \(error)")
        DebugLog.log(.editor, "[MilkdownEditor] Image import failed: \(String(describing: error))")
        DebugLog.log(.editor, "[CodeMirrorEditor] Image import failed: \(err.userInfo)")
        DebugLog.log(.editor, "[CodeMirrorEditor] picked file went wrong: \(error.localizedFailureReason ?? "none")")
        DebugLog.log(.editor, "[CodeMirrorEditor] image import failed: \(DebugLog.errorKind(err))")
        """#
        #expect(Self.imageErrorTextInLogCalls(in: source).map { $0.line } == [1, 2, 3, 8, 9, 10, 11])
    }

    /// No log line of the image-import code interpolates an error's description: a failed copy's text names the file the writer
    /// picked ("“<name>” couldn't be copied ..."), and the diagnostic file holds no pieces of the document. The line uses
    /// `DebugLog.errorKind(error)` (through `ImageImportErrorPresenter.logFailure`) instead. The scan must have read all the files.
    @Test func noImageImportLogLineQuotesAnErrorsText() throws {
        var offenders: [String] = []
        var scanned: Set<String> = []
        for file in try Self.appSources() where Self.imageImportLogFiles.contains(file.name) {
            scanned.insert(file.name)
            for hit in Self.imageErrorTextInLogCalls(in: file.source) {
                offenders.append("\(file.name):\(hit.line): \(hit.expression)")
            }
        }
        #expect(scanned == Self.imageImportLogFiles, "the scan did not find every image-import file: read \(scanned)")
        #expect(offenders.isEmpty, "image-import log lines that put an error's description in the log (use DebugLog.errorKind): \(offenders)")
    }

    /// The scan of the app (`noLogCallInterpolatesDocumentTextDirectly`) keeps image names and paths out of MediaSchemeHandler's lines, the
    /// duplicate-insert line and the `Image metadata to preserve` line by their labels (`labelScopedPatterns`): a reworded label would
    /// leave a pattern guarding nothing, so this test fails when the lines the labels name are not there any more, and when the
    /// replaceBlocks image line (found by `imageSrc`) is gone.
    @Test func imageNameScanKeysStillMatchTheirLogLines() throws {
        let sources = try Self.appSources()
        func calls(in fileName: String) -> [String] {
            sources.filter { $0.name == fileName }.flatMap { Self.debugLogCalls(in: $0.source).map { $0.text } }
        }
        #expect(calls(in: "MediaSchemeHandler.swift").filter { $0.contains("[MediaSchemeHandler]") }.count >= 5, """
            fewer than 5 [MediaSchemeHandler] log lines: if a line was removed on purpose, lower the count; \
            if the label was renamed, update the scan's label patterns
            """)
        #expect(calls(in: "Database+BlocksInsert.swift").contains { $0.contains("Skipped duplicate image insert") },
                "the duplicate-insert line is gone or reworded: move its pattern in labelScopedPatterns")
        #expect(calls(in: "Database+BlocksReplace.swift").contains { $0.contains("Image block src=") },
                "the replaceBlocks image line is gone or reworded")
        #expect(calls(in: "Database+BlocksReplace.swift").contains { $0.contains("Image metadata to preserve") },
                "the replaceBlocks image-metadata line is gone or reworded: move its pattern in labelScopedPatterns")
    }
}
