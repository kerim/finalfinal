//
//  DiagnosticLogErrorTextPrivacyTests.swift
//  final finalTests
//
//  Tier 2: Visible Breakage
//
//  t-c151766b (finishing t-561c4083): the diagnostic log holds no pieces of the document. Four kinds of text still reached it on
//  failure paths: pandoc's stderr after a failed export (pandoc quotes the TeX math or text it choked on), the message of an
//  uncaught JS error in an editor page (ProseMirror puts up to 50 characters of node text into its messages), the message of a
//  JavaScript exception that failed a page call (WebKit's error carries it in `userInfo`, which `\(error)` prints), and a
//  footnote's custom label. Each test makes the real failure path run with a recognisable marker in the text and asserts the
//  marker is in no log line.
//
//  The web editors' own catch blocks are covered by web/shared/__tests__/log-safe.test.ts and the log-text-scrub tests next to the
//  Milkdown and CodeMirror sources. The source scan that keeps a page call's error from being logged whole is in
//  DiagnosticLogPrivacyTests (`noPageCallErrorIsLoggedWhole`).
//

import Foundation
import JavaScriptCore
import Testing
import WebKit
@testable import final_final

@Suite("Diagnostic log keeps no error or label text (t-c151766b)")
struct DiagnosticLogErrorTextPrivacyTests {

    static let marker = "SECRET-DOC-TEXT-123"

    // MARK: - Pandoc stderr

    /// A thread-safe list of the lines `DebugLog.log` built while a test ran.
    private final class LineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// A failed export: a stand-in pandoc (a shell script) writes the marker to stderr, as pandoc quotes the math it choked on, and
    /// exits 83, which `runPandocMappingCitationErrors` maps to `citationFilterFailed`. The real code path logs its line through the
    /// real `DebugLog.log`; the test reads the line. The marker and the length of the stderr text are unique to this run, so a line
    /// another test running in parallel logs cannot be taken for this test's.
    @Test func failedPandocExportLogsOnlyTheLengthOfItsStderr() async throws {
        #if DEBUG
        let marker = "SECRET-\(UUID().uuidString)"
        let padding = String(repeating: "q", count: Int.random(in: 200...4000))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pandoc-log-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stderrText = "Lua error: undefined control sequence in $x_{\(marker)}$ \(padding)"
        let script = directory.appendingPathComponent("fake-pandoc")
        try "#!/bin/sh\nprintf '%s\\n' '\(stderrText)' >&2\nexit 83\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let box = LineBox()
        let token = DebugLog.addLogObserver { box.append($0) }
        defer { DebugLog.removeLogObserver(token) }

        var thrown: Error?
        do {
            try await ExportService().runPandocMappingCitationErrors(
                at: script.path, arguments: [], format: .word, luaScriptPath: "/tmp/not-read.lua", stderrCaptureURL: nil
            )
        } catch {
            thrown = error
        }

        // The user-facing outcome is unchanged: the mapped error, not the raw pandoc text.
        guard case .citationFilterFailed? = thrown as? ExportError else {
            Issue.record("expected citationFilterFailed, got \(String(describing: thrown))")
            return
        }
        // The lines of this run: the failure line that carries this run's stderr length (or, were the text logged, its marker).
        let failureLines = box.lines.filter {
            $0.contains("Citation filter failed") && ($0.contains("len=\(stderrText.count)") || $0.contains(marker))
        }
        #expect(failureLines.count == 1, "the failure is logged once: \(failureLines)")
        // The line still says which export failed, with which exit code, and how much pandoc said.
        #expect(failureLines.first?.contains("pandoc exit 83") == true)
        #expect(failureLines.first?.contains("len=\(stderrText.count)") == true)
        // And none of what pandoc said is in any line the call logged.
        #expect(!box.lines.contains { $0.contains(marker) }, "a log line holds pandoc's text: \(box.lines.filter { $0.contains(marker) })")
        #endif
    }

    @Test func citationFilterFailureLineHoldsTheTextOnlyForADeveloperRun() {
        let stderr = "bad math \(Self.marker)"
        let ordinary = ExportService.citationFilterFailureLogLine(
            format: .word, exitCode: 83, pandocStderr: stderr, developerDetail: false)
        #expect(!ordinary.contains(Self.marker))
        #expect(ordinary.hasSuffix("len=\(stderr.count)"))
        let developer = ExportService.citationFilterFailureLogLine(
            format: .word, exitCode: 83, pandocStderr: stderr, developerDetail: true)
        #expect(developer.contains(Self.marker))
    }

    // MARK: - Uncaught JS errors

    /// Where the page's `errorHandler` is, in the stand-in page the capture script runs against.
    enum Bridge: Sendable {
        case handlerPresent      // the usual page
        case handlerRemoved      // a claimed spare page: `EditorPreloader` removes the handler while it hands the page over
        case noWebKitObject      // no `window.webkit` at all
    }

    /// Runs the page script `EditorErrorCapture.scriptSource` builds in a JavaScript context that stands in for the page: an uncaught
    /// error and an unhandled rejection whose messages hold the marker, and returns what the script posted to the native handler. A
    /// script error (the script throwing on a page without its handler, say) is recorded as a test issue.
    private func postedBy(preloadLabel: String?, bridge: Bridge = .handlerPresent) throws -> [[String: Any]] {
        let context = try #require(JSContext())
        context.exceptionHandler = { _, exception in Issue.record("script error: \(String(describing: exception))") }
        let webkit: String
        switch bridge {
        case .handlerPresent: webkit = "{ messageHandlers: { errorHandler: { postMessage: function(body) { posted.push(body); } } } }"
        case .handlerRemoved: webkit = "{ messageHandlers: {} }"
        case .noWebKitObject: webkit = "undefined"
        }
        context.evaluateScript("""
            var posted = [];
            var listeners = {};
            var console = { log: function() {}, error: function() {} };
            var window = {
                webkit: \(webkit),
                addEventListener: function(name, handler) { listeners[name] = handler; }
            };
            """)
        context.evaluateScript(EditorErrorCapture.scriptSource(preloadLabel: preloadLabel))
        context.evaluateScript("""
            window.onerror('Uncaught RangeError: \(Self.marker)', 'editor://milkdown/milkdown.js', 12, 34,
                           new RangeError('Invalid content for node paragraph: <paragraph("\(Self.marker)")>'));
            window.onerror('Uncaught \(Self.marker)', 'editor://milkdown/milkdown.js', 56, 78, undefined);
            listeners['unhandledrejection']({ reason: new TypeError('\(Self.marker)') });
            listeners['unhandledrejection']({ reason: '\(Self.marker)' });
            """)
        let json = try #require(context.evaluateScript("JSON.stringify(posted)")?.toString())
        let data = try #require(json.data(using: .utf8))
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @Test(arguments: [nil, "Milkdown", "CodeMirror"] as [String?])
    func uncaughtErrorScriptPostsTheKindAndLengthNeverTheMessage(preloadLabel: String?) throws {
        let posted = try postedBy(preloadLabel: preloadLabel)
        #expect(posted.count == 4)
        let everything = String(bytes: try JSONSerialization.data(withJSONObject: posted), encoding: .utf8) ?? ""
        #expect(!everything.contains(Self.marker), "posted: \(everything)")

        let messages = posted.compactMap { $0["message"] as? String }
        let prefix = preloadLabel.map { "[\($0)] " } ?? ""
        let secondLength = "Uncaught \(Self.marker)".count
        let thirdLength = Self.marker.count
        // An error object: its kind and the length of its message, and where it happened.
        #expect(messages[0].hasPrefix("\(prefix)RangeError(messageLen="))
        #expect(messages[0].hasSuffix(" at 12:34"))
        // No error object (a thrown string, or a cross-origin error): the length of the browser's text.
        #expect(messages[1] == "\(prefix)string(len=\(secondLength)) at 56:78")
        #expect(messages[2] == "\(prefix)Unhandled Promise Rejection: TypeError(messageLen=\(thirdLength))")
        #expect(messages[3] == "\(prefix)Unhandled Promise Rejection: string(len=\(thirdLength))")
        // The preload form still tags itself, so the log line can be told from the post-claim one.
        #expect(posted.allSatisfy { ($0["phase"] as? String) == (preloadLabel == nil ? nil : "preload") })
    }

    /// The preloader removes the `errorHandler` while a claimed page is handed over, and an error can fire in that window: the preload
    /// forms must stay a silent no-op there (the old inline scripts posted through `errorHandler?.postMessage`), also on a page with no
    /// `window.webkit` at all. A script error is recorded by `postedBy` and fails the test.
    @Test(arguments: ["Milkdown", "CodeMirror"], [Bridge.handlerRemoved, Bridge.noWebKitObject])
    func preloadScriptDoesNothingWhenTheErrorHandlerIsGone(label: String, bridge: Bridge) throws {
        let posted = try postedBy(preloadLabel: label, bridge: bridge)
        #expect(posted.isEmpty)
    }

    @Test func scriptPostsThroughANullSafeLastHopOnlyInThePreloadForms() {
        #expect(EditorErrorCapture.scriptSource(preloadLabel: "Milkdown").contains("errorHandler?.postMessage("))
        #expect(EditorErrorCapture.scriptSource(preloadLabel: "CodeMirror").contains("errorHandler?.postMessage("))
        let fresh = EditorErrorCapture.scriptSource(preloadLabel: nil)
        #expect(fresh.contains("window.webkit.messageHandlers.errorHandler.postMessage("))
        #expect(!fresh.contains("?."))
    }

    /// The label goes into the script as ASCII letters only, so it cannot end a string literal and run code of its own.
    @Test func preloadLabelCannotBreakOutOfTheScript() throws {
        let hostile = "Milk'down\"); evil(); //"
        let source = EditorErrorCapture.scriptSource(preloadLabel: hostile)
        #expect(!source.contains("Milk'down"))
        #expect(!source.contains("evil()"))
        let posted = try postedBy(preloadLabel: hostile)
        #expect(posted.count == 4)
        #expect(posted.compactMap { $0["message"] as? String }.allSatisfy { $0.hasPrefix("[Milkdownevil] ") })
    }

    // MARK: - The script's copy of describeError

    private struct DescribeErrorCase: Decodable {
        let input: String
        let expected: String
    }

    /// The page script's `ffDescribeError` is a copy of `describeError` in `web/shared/log-safe.ts`. Both are tested against the one
    /// table in `web/shared/__tests__/describe-error-cases.json` (`log-safe.test.ts` reads it too), so a change to one that is not made
    /// to the other fails a test. Each case is a JavaScript expression and the exact words the function must answer with.
    @Test func scriptCopyOfDescribeErrorGivesWhatTheSharedTableSays() throws {
        let table = DiagnosticLogPrivacyTests.repoRoot().appendingPathComponent("web/shared/__tests__/describe-error-cases.json")
        let cases = try JSONDecoder().decode([DescribeErrorCase].self, from: Data(contentsOf: table))
        #expect(cases.count >= 10, "the shared table has only \(cases.count) cases")
        let context = try #require(JSContext())
        context.exceptionHandler = { _, exception in Issue.record("script error: \(String(describing: exception))") }
        context.evaluateScript(EditorErrorCapture.describeErrorFunction)
        for testCase in cases {
            let answer = context.evaluateScript("ffDescribeError(\(testCase.input))")?.toString()
            #expect(answer == testCase.expected, "input: \(testCase.input)")
        }
    }

    // MARK: - Errors from a page call

    /// WebKit's error for a page call whose JavaScript threw, as WebKit builds it: `WKErrorDomain` code 4
    /// (`WKError.javaScriptExceptionOccurred`), with the exception's message and position in `userInfo`.
    private static func pageCallError(message: String) -> NSError {
        NSError(domain: "WKErrorDomain", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "A JavaScript exception occurred",
            "WKJavaScriptExceptionMessage": message,
            "WKJavaScriptExceptionLineNumber": 7,
            "WKJavaScriptExceptionColumnNumber": 21
        ])
    }

    @Test func pageCallErrorSummaryHoldsTheCodeAndTheLengthNeverTheMessage() {
        let message = "Invalid content for node paragraph: <paragraph(\"\(Self.marker)\")>"
        let error = Self.pageCallError(message: message)
        // Premise: printing the error whole is what put the message in the log.
        #expect("\(error)".contains(Self.marker), "NSError's description no longer carries its userInfo")

        let summary = DebugLog.jsErrorSummary(error, developerDetail: false)
        #expect(!summary.contains(Self.marker), "summary: \(summary)")
        #expect(summary == "WKErrorDomain code=4 line=7 col=21 messageLen=\(message.count)")

        // The developer-only switch brings the message back, as it does for `docText`.
        #expect(DebugLog.jsErrorSummary(error, developerDetail: true).contains(Self.marker))
    }

    @Test func pageCallErrorSummaryWithoutAnExceptionNamesOnlyTheCode() {
        let error = NSError(domain: "WKErrorDomain", code: 5, userInfo: [NSLocalizedDescriptionKey: "unsupported result \(Self.marker)"])
        let summary = DebugLog.jsErrorSummary(error, developerDetail: false)
        #expect(summary == "WKErrorDomain code=5")
        #expect(!summary.contains(Self.marker))
    }

    /// A real page call that throws, so the key names the summary reads are WebKit's own and not the ones this file assumes: the
    /// error WebKit hands back holds the marker in its whole description, and the summary of it does not. Bounded, so a page that
    /// never answers fails the test instead of hanging it.
    @MainActor
    @Test func summaryOfARealPageExceptionHoldsNoMessage() async throws {
        let webView = WKWebView(frame: .zero)
        let thrown = "Invalid content for node paragraph: <paragraph(\"\(Self.marker)\")>"
        let script = "throw new RangeError('\(thrown)')"
        let outcome = await raceAgainstTimeout(.seconds(20)) { () -> NSError? in
            do {
                _ = try await webView.evaluateJavaScript(script)
                return nil
            } catch {
                return error as NSError
            }
        }
        guard case .finished(let answer) = outcome, let error = answer else {
            Issue.record("the page call did not fail with an error: \(outcome)")
            return
        }
        #expect(error.domain == "WKErrorDomain" && error.code == 4, "error: \(error)")
        #expect("\(error)".contains(Self.marker), "premise: the whole error carries the message: \(error)")
        let summary = DebugLog.jsErrorSummary(error, developerDetail: false)
        #expect(!summary.contains(Self.marker), "summary: \(summary)")
        #expect(summary.hasPrefix("WKErrorDomain code=4"))
        let length = summary.components(separatedBy: "messageLen=").last.flatMap { Int($0.prefix { $0.isNumber }) }
        #expect((length ?? 0) >= thrown.count, "the summary names the message's length: \(summary)")
    }

    // MARK: - Footnote labels

    @Test func footnoteLabelKeepsNumbersAndReducesCustomLabelsToTheirLength() {
        #expect(DebugLog.footnoteLabel("3", developerDetail: false) == "3")
        #expect(DebugLog.footnoteLabel("12", developerDetail: false) == "12")
        #expect(DebugLog.footnoteLabel("note-\(Self.marker)", developerDetail: false) == "custom(len=\("note-\(Self.marker)".count))")
        #expect(DebugLog.footnoteLabel("", developerDetail: false) == "custom(len=0)")
        #expect(DebugLog.footnoteLabel("note-\(Self.marker)", developerDetail: true) == "\"note-\(Self.marker)\"")
    }

    /// `FootnoteDiag.labels` reads the developer switch from the launch environment, so the expected words depend on how the app was
    /// launched; both forms are asserted, so the test never passes without looking at anything.
    @Test func footnoteDiagnosticsListNumbersAsTheyAreAndCustomLabelsByLength() {
        let custom = "my-\(Self.marker)"
        if DebugLog.developerDetailOn {
            // A developer run with the switch on quotes every label, numbers included.
            #expect(FootnoteDiag.labels(["1", custom]) == "2[\"1\",\"\(custom)\"]")
        } else {
            #expect(FootnoteDiag.labels(["1", "2"]) == "2[1,2]")
            #expect(FootnoteDiag.labels(["1", custom]) == "2[1,custom(len=\(custom.count))]")
        }
    }
}
