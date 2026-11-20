//
//  MarkdownContentViewParseTests.swift
//  final finalTests
//
//  Tier 1: the Markdown stripping and parsing behind the Version History preview (t-3f21a0a8).
//
//  `MarkdownContentView` turns a version's raw markdown into prose: `parse(_:)` splits it into text, image, code and line-break
//  elements, and each text element is then run through `MarkdownUtils.stripMarkdownSyntax`. The view's body runs again on every
//  redraw (its parent redrawing it, and each local image that finishes loading, which changes its own `loadedImages` @State), and
//  the old body parsed and stripped the whole text again each time. `previewItems(for:)` now does both once per distinct text and
//  hands the same result back afterwards.
//
//  WHAT EACH TEST PINS
//   - The first seven tests pin `parse(_:)` as it was BEFORE the change (they pass on the old code too): which paragraphs are
//     skipped, how blank lines become line breaks and are numbered, how images split a paragraph, and how a fenced code block (closed
//     or not) is handled. The change must not move any of it, and the element ids are computed from the same elements, so
//     they cannot change either (the ForEach itself moved to positional ids in t-874fd5a0, see the row-identity bullet below).
//   - `previewItems(for:)` gives, item for item, exactly what `parse` plus `stripMarkdownSyntax` give; it returns the IDENTICAL
//     object for the same text (also for an equal string built afresh); two different texts never share a result, including two of
//     equal length that start and end the same and differ only in the middle.
//   - The row identity (t-874fd5a0): `MarkdownElement.id` is built from the element's content, so identical paragraphs, identical
//     code blocks and one image used twice share it (`testElementIDsOfIdenticalElementsCollide`). The ForEach therefore identifies
//     its rows by `MarkdownPreviewItem.id`, the element's position in the parse, which is unique and the same on every call
//     (`testPreviewItemIDsAreUniqueAndPositionalWhenContentRepeats`).
//   - `testMeasureCachedVersusUncachedPreview` asserts nothing and is opt-in (skipped unless `FF_MEASURE_PREVIEW` is set). It prints
//     what one redraw cost before (parse and strip, 20 times) against what it costs now (20 `previewItems` calls) for a book-sized
//     text, as `MEASURE ...` lines in the test log.
//

import XCTest
@testable import final_final

@MainActor
final class MarkdownContentViewParseTests: XCTestCase {

    // MARK: - Helpers

    /// One line per element, so a whole parse compares as an array of strings with a readable failure.
    private func describe(_ element: MarkdownElement) -> String {
        switch element {
        case .text(let content): return "text(\(content))"
        case .image(let alt, let path): return "image(alt: \(alt), path: \(path))"
        case .lineBreak(let index): return "lineBreak(\(index))"
        case .code(let content): return "code(\(content))"
        }
    }

    private func parsed(_ markdown: String) -> [String] {
        MarkdownContentView.parse(markdown).map(describe)
    }

    // MARK: - parse(_:) as it was before the change

    func testHeaderOnlyParagraphIsSkipped() {
        XCTAssertEqual(
            parsed("# Title\n\nHello **world**."),
            ["text(Hello **world**.)"]
        )
    }

    func testHeadingFollowedByBodyInOneParagraphIsKept() {
        XCTAssertEqual(
            parsed("## Sub\nBody"),
            ["text(## Sub\nBody)"]
        )
    }

    func testBlankLinesBetweenParagraphsBecomeALineBreak() {
        XCTAssertEqual(
            parsed("A\n\n\n\nB"),
            ["text(A)", "lineBreak(0)", "text(B)"]
        )
    }

    func testImagesSplitAParagraphIntoTextAndImageElements() {
        XCTAssertEqual(
            parsed("Before ![a](p1.png) mid ![](https://x.org/q.png) after"),
            [
                "text(Before)",
                "image(alt: a, path: p1.png)",
                "text(mid)",
                "image(alt: , path: https://x.org/q.png)",
                "text(after)"
            ]
        )
    }

    func testFencedCodeBlockBecomesACodeElementBetweenTheTexts() {
        XCTAssertEqual(
            parsed("Intro\n```swift\nlet x = 1\n```\nOutro"),
            ["text(Intro)", "code(let x = 1)", "text(Outro)"]
        )
    }

    func testUnclosedCodeFenceIsKeptAsText() {
        XCTAssertEqual(
            parsed("Intro\n```\nstill code"),
            ["text(Intro)", "text(```\nstill code)"]
        )
    }

    func testLineBreakNumberingContinuesAcrossACodeBlock() {
        XCTAssertEqual(
            parsed("A\n\n\n\nB\n```\nc\n```\nD\n\n\n\nE"),
            [
                "text(A)", "lineBreak(0)", "text(B)",
                "code(c)",
                "text(D)", "lineBreak(1)", "text(E)"
            ]
        )
    }

    // MARK: - previewItems(for:)

    /// A mixed sample: heading, bold, italic, a link, an image, tilde strikethrough, a list, a blockquote, a fenced code block,
    /// blank lines that become line breaks, and a footnote reference.
    private let mixedSample = """
    # Chapter One

    A paragraph with **bold**, *italic*, a [link](https://example.org/page) and ~~struck~~ words.

    ![diagram](media/diagram.png)

    - first item
    - second item with `inline code`

    > quoted line

    ```swift
    let answer = 42
    ```

    Closing words with a note.[^1]



    Last paragraph after blank lines.
    """

    func testPreviewItemsEqualParsePlusStripItemForItem() {
        let parsedElements = MarkdownContentView.parse(mixedSample)
        let items = MarkdownContentView.previewItems(for: mixedSample).items

        XCTAssertEqual(items.count, parsedElements.count)
        XCTAssertEqual(items.map { describe($0.element) }, parsedElements.map(describe))
        // The element ids are compared only to check that previewItems keeps the parse's elements, in order, unchanged. The row
        // identity the ForEach uses is the position, `MarkdownPreviewItem.id` (see the row-identity tests below).
        XCTAssertEqual(items.map { $0.element.id }, parsedElements.map { $0.id })

        for (item, element) in zip(items, parsedElements) {
            if case .text(let raw) = element {
                XCTAssertEqual(item.displayText, MarkdownUtils.stripMarkdownSyntax(from: raw), "stripped text of \(describe(element))")
            } else {
                XCTAssertNil(item.displayText, "only a text element carries stripped text: \(describe(element))")
            }
        }

        // The sample really exercises several kinds of element and the stripping, so an empty or text-only result cannot pass.
        XCTAssertTrue(items.contains { if case .image = $0.element { return true } else { return false } })
        XCTAssertTrue(items.contains { if case .code = $0.element { return true } else { return false } })
        XCTAssertTrue(items.contains { if case .lineBreak = $0.element { return true } else { return false } })
        XCTAssertTrue(items.contains { $0.displayText?.contains("bold,") == true && $0.displayText?.contains("**") == false })
    }

    func testPreviewItemsReturnsTheSameObjectForTheSameText() throws {
        let text = "Identity sample: **bold** and a [link](https://example.org/identity)\n\nSecond paragraph."
        let first = MarkdownContentView.previewItems(for: text)
        let again = MarkdownContentView.previewItems(for: text)
        XCTAssertTrue(first === again, "the same text must not be parsed and stripped a second time")

        // A parent redraw can hand over an equal string that is a different value in memory: it must find the same result too.
        let rebuilt = try XCTUnwrap(String(bytes: Array(text.utf8), encoding: .utf8))
        XCTAssertEqual(rebuilt, text)
        let fromRebuilt = MarkdownContentView.previewItems(for: rebuilt)
        XCTAssertTrue(first === fromRebuilt, "an equal text built afresh must find the stored result")
    }

    func testDifferentTextsNeverShareAResult() {
        // Two texts that differ in length and in how they start.
        let textA = "Alpha paragraph with **bold** words.\n\nAlpha second."
        let textB = "Beta paragraph with [a link](https://example.org/beta) and ~~strike~~.\n\nBeta second."
        assertTwoTextsKeepTheirOwnResults(textA, textB)

        // Two texts of EQUAL length that start the same and end the same and differ only in the middle ("gamma" / "delta"), so a
        // cache keyed by the length, or by the first characters, would hand the second one the first one's result.
        let textC = "Same start and same length, with **gamma** in the middle of this paragraph, then the same ending."
        let textD = "Same start and same length, with **delta** in the middle of this paragraph, then the same ending."
        XCTAssertEqual(textC.count, textD.count, "the pair must be of equal length")
        XCTAssertNotEqual(textC, textD)
        XCTAssertEqual(textC.prefix(30), textD.prefix(30), "the pair must start the same")
        XCTAssertEqual(textC.suffix(40), textD.suffix(40), "the pair must end the same")
        assertTwoTextsKeepTheirOwnResults(textC, textD)
    }

    /// Asks for `first` and `second` (in that order, then again each), and checks they never share a result and each result is
    /// that text's own parse with its own stripped text.
    private func assertTwoTextsKeepTheirOwnResults(_ first: String, _ second: String, file: StaticString = #filePath, line: UInt = #line) {
        let resultFirst = MarkdownContentView.previewItems(for: first)
        let resultSecond = MarkdownContentView.previewItems(for: second)
        XCTAssertFalse(resultFirst === resultSecond, "two different texts must not share a result", file: file, line: line)

        // Asking for the first again after the second must give the first's own result, not the second's.
        XCTAssertTrue(MarkdownContentView.previewItems(for: first) === resultFirst, file: file, line: line)
        XCTAssertTrue(MarkdownContentView.previewItems(for: second) === resultSecond, file: file, line: line)

        for (text, result) in [(first, resultFirst), (second, resultSecond)] {
            let expected = MarkdownContentView.parse(text).compactMap { element -> String? in
                if case .text(let raw) = element { return MarkdownUtils.stripMarkdownSyntax(from: raw) }
                return nil
            }
            XCTAssertEqual(result.items.compactMap { $0.displayText }, expected, "stripped text of \(text)", file: file, line: line)
        }
        XCTAssertNotEqual(
            resultFirst.items.compactMap { $0.displayText },
            resultSecond.items.compactMap { $0.displayText },
            file: file, line: line
        )
    }

    // MARK: - Row identity (t-874fd5a0)

    /// A section that repeats itself: the same paragraph twice (with a different one between), the same fenced code block twice,
    /// and the same image used twice (with a paragraph between). Nine elements, six distinct contents.
    private let repeatedContentSample = """
    Same line.

    Different middle.

    Same line.

    ```swift
    let x = 1
    ```

    Between code.

    ```swift
    let x = 1
    ```

    ![logo](media/logo.png)

    Text between images.

    ![logo](media/logo.png)
    """

    private let repeatedContentElements = [
        "text(Same line.)",
        "text(Different middle.)",
        "text(Same line.)",
        "code(let x = 1)",
        "text(Between code.)",
        "code(let x = 1)",
        "image(alt: logo, path: media/logo.png)",
        "text(Text between images.)",
        "image(alt: logo, path: media/logo.png)"
    ]

    /// Documents why the row id cannot be the element's own id: `MarkdownElement.id` is built from the element's content, so
    /// identical elements in one section get EQUAL ids. Before t-874fd5a0 the view's ForEach used exactly these ids, which put
    /// duplicate ids in one ForEach (undefined behaviour in SwiftUI). `MarkdownElement.id` is unchanged, so this passes before
    /// and after the fix; the fix is that the ForEach no longer uses it (next test).
    func testElementIDsOfIdenticalElementsCollide() {
        let elements = MarkdownContentView.parse(repeatedContentSample)
        XCTAssertEqual(elements.map(describe), repeatedContentElements, "the sample must parse into the elements this test reasons about")

        let ids = elements.map { $0.id }
        XCTAssertEqual(ids[0], ids[2], "the same paragraph twice shares an element id")
        XCTAssertEqual(ids[3], ids[5], "the same code block twice shares an element id")
        XCTAssertEqual(ids[6], ids[8], "the same image twice shares an element id")
        XCTAssertEqual(ids.count, 9)
        XCTAssertEqual(Set(ids).count, 6, "nine elements, only six distinct element ids")
    }

    /// The ids the view's ForEach identifies its rows by (`MarkdownPreviewItem.id`) are unique even when the content repeats, and
    /// they are the position in the parse, so they are the same on every call for the same text.
    func testPreviewItemIDsAreUniqueAndPositionalWhenContentRepeats() throws {
        let first = MarkdownContentView.previewItems(for: repeatedContentSample).items
        XCTAssertEqual(first.map { describe($0.element) }, repeatedContentElements, "the sample must parse into the elements this test reasons about")

        let ids = first.map { $0.id }
        XCTAssertEqual(ids.count, 9)
        XCTAssertEqual(Set(ids).count, ids.count, "every row of the ForEach must have its own id, whatever the content repeats: \(ids)")
        XCTAssertEqual(ids, Array(0..<9), "the id is the element's position in the parse")

        // Stable: a second call, and a call with an equal string built afresh (a parent redraw), give the same ids in the same order.
        XCTAssertEqual(MarkdownContentView.previewItems(for: repeatedContentSample).items.map { $0.id }, ids)
        let rebuilt = try XCTUnwrap(String(bytes: Array(repeatedContentSample.utf8), encoding: .utf8))
        XCTAssertEqual(MarkdownContentView.previewItems(for: rebuilt).items.map { $0.id }, ids)

        // The three repeated pairs each keep two distinct rows, one per place they occur.
        XCTAssertNotEqual(first[0].id, first[2].id)
        XCTAssertNotEqual(first[3].id, first[5].id)
        XCTAssertNotEqual(first[6].id, first[8].id)
    }

    // MARK: - Measurement (asserts nothing)

    /// A book-sized text, built the same way every time: 30 sections of 10 paragraphs (300 in all) with bold, italic and links,
    /// an image every 25th paragraph, and a fenced code block every 100th.
    private func bookSizedMarkdown() -> String {
        var parts: [String] = []
        var paragraphNumber = 0
        for section in 1...30 {
            parts.append("## Section \(section)")
            for _ in 1...10 {
                paragraphNumber += 1
                parts.append(
                    "Paragraph \(paragraphNumber) opens with **bold words** and *italic words*, "
                    + "quotes a [source link](https://example.org/p/\(paragraphNumber)) "
                    + "and carries on with ordinary prose so that the stripping has real text to read: the quick brown fox jumps over the lazy dog, "
                    + "and then it does so again, more slowly, with `inline code` and ~~a struck word~~ in the middle of the sentence."
                )
                if paragraphNumber % 25 == 0 {
                    parts.append("![figure \(paragraphNumber)](media/figure-\(paragraphNumber).png)")
                }
                if paragraphNumber % 100 == 0 {
                    parts.append("```swift\nlet paragraph = \(paragraphNumber)\nprint(paragraph)\n```")
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    /// A duration in milliseconds with two decimals.
    private func formatted(_ duration: Duration) -> String {
        String(format: "%.2f", milliseconds(duration))
    }

    /// Prints, never asserts: what one redraw of the version preview cost before (parse the text and strip every text element)
    /// against what the same twenty redraws cost now (`previewItems(for:)`: the first call parses, the other nineteen look the
    /// result up). Read the `MEASURE` lines in the test log.
    ///
    /// Opt-in: it is skipped unless `FF_MEASURE_PREVIEW` is set in the test process's environment (xcodebuild:
    /// `TEST_RUNNER_FF_MEASURE_PREVIEW=1`), so an ordinary unit run neither pays its time nor fills the shared preview cache.
    func testMeasureCachedVersusUncachedPreview() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["FF_MEASURE_PREVIEW"] != nil,
            "Opt-in measurement: set FF_MEASURE_PREVIEW=1 in the test process's environment "
                + "(xcodebuild: TEST_RUNNER_FF_MEASURE_PREVIEW=1) to print the MEASURE lines"
        )
        let text = bookSizedMarkdown()
        let passes = 20
        let clock = ContinuousClock()

        var uncachedCharacters = 0
        let uncachedStart = clock.now
        for _ in 0..<passes {
            for element in MarkdownContentView.parse(text) {
                if case .text(let raw) = element {
                    uncachedCharacters += MarkdownUtils.stripMarkdownSyntax(from: raw).count
                }
            }
        }
        let uncached = clock.now - uncachedStart

        var cachedCharacters = 0
        var elementCount = 0
        let cachedStart = clock.now
        var firstCallEnd = cachedStart
        for pass in 0..<passes {
            let result = MarkdownContentView.previewItems(for: text)
            elementCount = result.items.count
            for item in result.items {
                cachedCharacters += item.displayText?.count ?? 0
            }
            if pass == 0 { firstCallEnd = clock.now }
        }
        let cachedEnd = clock.now
        let cached = cachedEnd - cachedStart
        let firstCall = firstCallEnd - cachedStart
        let otherCalls = cachedEnd - firstCallEnd

        print("MEASURE text: \(text.count) characters, \(elementCount) elements")
        let perPass = String(format: "%.2f", milliseconds(uncached) / Double(passes))
        print("MEASURE uncached, \(passes) passes of parse + strip every text: \(formatted(uncached)) ms (\(perPass) ms per pass)")
        print(
            "MEASURE cached, \(passes) previewItems calls: \(formatted(cached)) ms "
                + "(first call, a miss: \(formatted(firstCall)) ms; the other \(passes - 1), hits: \(formatted(otherCalls)) ms)"
        )
        print(
            "MEASURE stripped characters seen, uncached vs cached (one pass each, equal when the results agree): "
                + "\(uncachedCharacters / passes) vs \(cachedCharacters / passes)"
        )
    }
}
