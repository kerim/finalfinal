//
//  DiagnosticLogImageNameTests.swift
//  final finalTests
//
//  Tier 2: Visible Breakage
//
//  t-82bd373f (after t-c151766b, which did the web editors' side): the diagnostic log, the file a user may attach to a bug report,
//  holds no image file names. The Swift side logged them in three ways: MediaSchemeHandler's lines (the requested name, the file's
//  path), the replaceBlocks and duplicate-insert lines (an image's `media/<name>` path), and the "Image import failed" / "Image paste
//  failed" lines, which carried `error.localizedDescription`: for a failed copy that is a Cocoa file error naming the file the writer
//  picked ("“<name>” couldn't be copied because ..."), and for an unsupported format it is the file's ending, lower-cased (on a paste it
//  may come from the image's MIME type rather than the name).
//
//  - `DebugLog.fileName(_:)` reduces a name to `len=<n> ext=<image extension or none>`, the twin of the web editors' `describeFileName`.
//  - `DebugLog.errorKind(_:)` reduces an error to its domain and code (an import error to its case).
//  - The source scans that keep new lines from bringing the names back are in `DiagnosticLogPrivacyTests` (the image-name patterns and
//    `noImageImportLogLineQuotesAnErrorsText`).
//  - The two tests at the end make real import failures happen, with a marker in the file's name, and read the line the app logs.
//

import Foundation
import Testing
@testable import final_final

@Suite("Diagnostic log keeps no image file names (t-82bd373f)")
struct DiagnosticLogImageNameTests {

    static let marker = "SECRET-DOC-TEXT-123"

    // MARK: - DebugLog.fileName

    /// The words for a name are worked out by hand from the rule: the length of the whole name in UTF-16 code units (what JavaScript's
    /// `length` counts, so the web editors' line for the same name agrees), and the ending after the last dot, lower-cased, only when it
    /// is one of the image extensions. Most of these names are the web editors' own test cases (`web/shared/__tests__/log-safe.test.ts`).
    @Test(arguments: [
        ("my-thesis-figure.png", "len=20 ext=.png"),
        ("Holiday.JPEG", "len=12 ext=.jpeg"),
        ("scan.tiff", "len=9 ext=.tiff"),
        ("no extension at all", "len=19 ext=none"),
        ("J.Smith", "len=7 ext=none"),
        ("photo.png.backup", "len=16 ext=none"),
        ("photo.PNG", "len=9 ext=.png"),
        ("notes.draft", "len=11 ext=none"),
        ("trailing dot.", "len=13 ext=none"),
        ("", "len=0 ext=none"),
        ("media/chart.webp", "len=16 ext=.webp"),
        ("\u{1F600}.png", "len=6 ext=.png"),
        ("weird.SECRET-DOC-TEXT-123", "len=25 ext=none")
    ])
    func fileNameKeepsTheLengthAndAnImageExtensionOnly(name: String, expected: String) {
        #expect(DebugLog.fileName(name) == expected, "name: \(name)")
    }

    @Test func fileNameNeverHoldsTheNameOrAPath() {
        let name = "/Users/someone/\(Self.marker)/\(Self.marker).png"
        let words = DebugLog.fileName(name)
        #expect(words == "len=\(name.utf16.count) ext=.png")
        #expect(!words.contains(Self.marker))
        #expect(!words.contains("/"))
        let oddEnding = DebugLog.fileName("picture.\(Self.marker)")
        #expect(!oddEnding.contains(Self.marker))
        #expect(oddEnding.hasSuffix("ext=none"))
    }

    /// The extension list is the web editors' list, read from `web/shared/log-safe.ts` (as the error table is shared for
    /// `describeError`), so adding an extension on one side without the other fails here.
    @Test func imageExtensionListIsTheWebEditorsList() throws {
        let file = DiagnosticLogPrivacyTests.repoRoot().appendingPathComponent("web/shared/log-safe.ts")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "IMAGE_EXTENSIONS = new Set(["))
        let end = try #require(source.range(of: "])", range: start.upperBound..<source.endIndex))
        let webList = source[start.upperBound..<end.lowerBound]
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        #expect(webList.count >= 12, "read only \(webList.count) extensions from log-safe.ts: \(webList)")
        #expect(Set(webList) == DebugLog.imageExtensions)
        for ending in webList {
            #expect(DebugLog.fileName("x.\(ending.uppercased())") == "len=\(2 + ending.count) ext=.\(ending)")
        }
        for notAnImage in ["pdf", "txt", "docx", "md", "ico"] {
            #expect(DebugLog.fileName("x.\(notAnImage)") == "len=\(2 + notAnImage.count) ext=none")
        }
    }

    // MARK: - DebugLog.errorKind

    /// A Cocoa file error as `copyItem` raises it: the file's name in the description, the path and URL in `userInfo`.
    private static func fileError(naming file: String) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [
            NSLocalizedDescriptionKey: "\u{201C}\(file)\u{201D} couldn\u{2019}t be copied because you don\u{2019}t have permission.",
            NSFilePathErrorKey: "/Users/someone/\(file)",
            NSURLErrorKey: URL(fileURLWithPath: "/Users/someone/\(file)")
        ])
    }

    @Test func errorKindIsTheDomainAndCodeNeverTheDescriptionOrUserInfo() {
        let error = Self.fileError(naming: "\(Self.marker).png")
        #expect(error.localizedDescription.contains(Self.marker), "premise: the description names the file")
        #expect("\(error)".contains(Self.marker), "premise: printing the error whole names it too")
        #expect(DebugLog.errorKind(error) == "NSCocoaErrorDomain code=513")
    }

    @Test func importErrorKindNamesTheCaseAndNeverItsPayload() {
        typealias ImportError = ImageImportService.ImportError
        #expect(DebugLog.errorKind(ImportError.unsupportedFormat(Self.marker)) == "unsupportedFormat")
        // A size in bytes is a number, not text, so `fileTooLarge` gives it.
        #expect(DebugLog.errorKind(ImportError.fileTooLarge(26 * 1024 * 1024)) == "fileTooLarge(bytes=27262976)")
        #expect(DebugLog.errorKind(ImportError.noMediaDirectory) == "noMediaDirectory")
        // A failed copy gives the wrapped error's domain and code, and not what that error says.
        let copyFailed = ImportError.copyFailed(Self.fileError(naming: "\(Self.marker).png"))
        #expect(DebugLog.errorKind(copyFailed) == "copyFailed(NSCocoaErrorDomain code=513)")
        // The description the alert shows the user is not touched by any of this.
        #expect(copyFailed.localizedDescription.contains(Self.marker), "the alert still shows the user the whole description")
    }

    // MARK: - A real failed import, and the line the app logs

    /// A thread-safe list of the lines `DebugLog.log` built while a test ran.
    private final class LineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// What the app logs when `failure` happens in an editor's image handler (`ImageImportErrorPresenter.logFailure` is the one place
    /// the four handlers write that line): every line `DebugLog.log` built meanwhile, and the failure line itself, found by an
    /// editor name unique to this call so a line another test logs in parallel cannot be taken for it.
    @MainActor
    private static func loggedFailure(_ failure: Error, action: String) -> LoggedFailure {
        #if DEBUG
        let editor = "TestEditor-\(UUID().uuidString)"
        let box = LineBox()
        let token = DebugLog.addLogObserver { box.append($0) }
        defer { DebugLog.removeLogObserver(token) }
        ImageImportErrorPresenter.logFailure(failure, editor: editor, action: action)
        return LoggedFailure(all: box.lines, line: box.lines.first { $0.hasPrefix("[\(editor)]") }, editor: editor)
        #else
        return LoggedFailure(all: [], line: nil, editor: "")
        #endif
    }

    /// What `loggedFailure` saw: every line built meanwhile, the failure line, and the editor name that marks it.
    private struct LoggedFailure {
        let all: [String]
        let line: String?
        let editor: String
    }

    /// A picked image that cannot be copied: the source file's name holds the marker and the file cannot be read, so the real
    /// `ImageImportService.importFromURL` throws `copyFailed` with a Cocoa error that names the file (the premise below checks it).
    /// The failure line must hold neither the marker (in either case: the copy's own name is the lower-cased one) nor any path.
    @MainActor
    @Test func failedCopyOfAPickedImageLogsNoPartOfItsNameOrPath() throws {
        #if DEBUG
        let marker = "SECRET-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-log-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("\(marker).png")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)

        var thrown: Error?
        do {
            _ = try ImageImportService.importFromURL(source, mediaDir: directory.appendingPathComponent("media"))
        } catch {
            thrown = error
        }
        guard let failure = thrown, case .copyFailed(let underlying)? = failure as? ImageImportService.ImportError else {
            Issue.record("expected the import to fail with copyFailed, got \(String(describing: thrown))")
            return
        }
        // Premise: the description the old line logged is the one that names the file.
        #expect(failure.localizedDescription.contains(marker), "premise: the error's description names the picked file")

        let logged = Self.loggedFailure(failure, action: "import")
        let wrapped = underlying as NSError
        // The line still says which editor, what failed, and what kind of error, in words that quote nothing.
        #expect(logged.line == "[\(logged.editor)] Image import failed: copyFailed(\(wrapped.domain) code=\(wrapped.code))")
        // And nothing the call logged holds the file's name (as typed or as the copy would be named), its folder, or a path.
        let everything = logged.all.joined(separator: "\n").lowercased()
        #expect(!everything.contains(marker.lowercased()), "a log line holds the picked file's name: \(logged.all)")
        #expect(!everything.contains(directory.lastPathComponent.lowercased()), "a log line holds the file's folder: \(logged.all)")
        #expect(!everything.contains(directory.path.lowercased()), "a log line holds a path: \(logged.all)")
        #endif
    }

    /// A pasted image whose name ends in something that is not an image extension: `importFromData` throws `unsupportedFormat` with
    /// that ending (the file's ending lower-cased; with a MIME type given it would come from the type instead) in its description. The
    /// failure line holds the case name only.
    @MainActor
    @Test func unsupportedFormatOfAPastedImageLogsNoPartOfItsName() throws {
        #if DEBUG
        let marker = "SECRET-\(UUID().uuidString)"
        let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("never-created-\(UUID().uuidString)")
        var thrown: Error?
        do {
            _ = try ImageImportService.importFromData(Data([1]), suggestedName: "report.\(marker)", mimeType: nil, mediaDir: mediaDir)
        } catch {
            thrown = error
        }
        guard let failure = thrown, case .unsupportedFormat? = failure as? ImageImportService.ImportError else {
            Issue.record("expected the import to fail with unsupportedFormat, got \(String(describing: thrown))")
            return
        }
        #expect(failure.localizedDescription.lowercased().contains(marker.lowercased()),
                "premise: the error's description holds the ending of the pasted name")

        let logged = Self.loggedFailure(failure, action: "paste")
        #expect(logged.line == "[\(logged.editor)] Image paste failed: unsupportedFormat")
        let everything = logged.all.joined(separator: "\n").lowercased()
        #expect(!everything.contains(marker.lowercased()), "a log line holds part of the pasted name: \(logged.all)")
        #endif
    }
}
