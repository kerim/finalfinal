//
//  EditorErrorCapture.swift
//  final final
//
//  The page script that forwards an editor page's uncaught errors and unhandled promise rejections to the native `errorHandler`
//  message handler, which writes them to DebugLog (and so to the diagnostic file).
//
//  t-c151766b (finishing t-561c4083): the diagnostic file holds no pieces of the document. A browser's error message can quote
//  document text (ProseMirror puts up to 50 characters of the node it choked on into its messages), so the script posts the KIND of
//  error and the LENGTH of its message, never the message, plus the line and column of an `onerror`. The same words the web
//  bundles' own log lines use (`web/shared/log-safe.ts` `describeError`; `web/shared/__tests__/describe-error-cases.json` is the
//  table both copies are tested against).
//

import Foundation

enum EditorErrorCapture {

    /// JS: `ffDescribeError(value)` -> "RangeError(messageLen=57)" for an error or anything shaped like one (it has a string `message` or
    /// `name`), "object" for any other object, "string(len=12)" for a thrown string, `typeof` (or "null") for anything else. Never the
    /// message text. The same function as `describeError` in `web/shared/log-safe.ts`.
    static let describeErrorFunction = """
        function ffDescribeError(v) {
            if (v !== null && typeof v === 'object') {
                if (typeof v.message === 'string' || typeof v.name === 'string') {
                    var name = (typeof v.name === 'string' && /^[A-Za-z][A-Za-z0-9_]{0,39}$/.test(v.name)) ? v.name : 'Error';
                    var len = (typeof v.message === 'string') ? v.message.length : 0;
                    return name + '(messageLen=' + len + ')';
                }
                return 'object';
            }
            if (typeof v === 'string') return 'string(len=' + v.length + ')';
            return v === null ? 'null' : typeof v;
        }
        """

    /// The capture script's source. `preloadLabel` nil is the form a fresh view gets in `makeNSView` (no prefix); a label
    /// ("Milkdown" or "CodeMirror") is the form the preloaded standby page gets: its messages carry the label and `phase: 'preload'`,
    /// it also echoes to the page console, and it posts through `errorHandler?.postMessage`, because the preloader removes the
    /// handler while a claimed page is handed over and a missing handler must stay a silent no-op. The label goes into the script
    /// as plain ASCII letters only (anything else is dropped), so it cannot break out of the script's string literals.
    static func scriptSource(preloadLabel: String?) -> String {
        let label = preloadLabel.map { name in String(name.filter { $0.isASCII && $0.isLetter }) }
        let post = label == nil
            ? "window.webkit.messageHandlers.errorHandler.postMessage"
            : "window.webkit?.messageHandlers?.errorHandler?.postMessage"
        let prefix = label.map { "[\($0)] " } ?? ""
        let phaseField = label == nil ? "" : ",\n                phase: 'preload'"
        let errorEcho = label.map {
            "console.error('[\($0) JS ERROR]', msg, 'at', url, line, col, error);\n            "
        } ?? ""
        let rejectionEcho = label.map {
            "console.error('[\($0) JS REJECTION]', e.reason);\n            "
        } ?? ""
        let installedNote = label == nil ? "\n        console.log('[ErrorHandler] JS error capture installed');" : ""
        return """
            \(describeErrorFunction)
            window.onerror = function(msg, url, line, col, error) {
                \(errorEcho)\(post)({
                    type: 'error',
                    message: '\(prefix)' + ffDescribeError(error || msg) + ' at ' + line + ':' + col,
                    url: url,
                    line: line,
                    column: col,
                    error: error ? ffDescribeError(error) : null\(phaseField)
                });
                return false;
            };
            window.addEventListener('unhandledrejection', function(e) {
                \(rejectionEcho)\(post)({
                    type: 'unhandledrejection',
                    message: '\(prefix)Unhandled Promise Rejection: ' + ffDescribeError(e.reason),
                    url: '',
                    line: 0,
                    column: 0,
                    error: e.reason ? ffDescribeError(e.reason) : null\(phaseField)
                });
            });\(installedNote)
            """
    }
}
