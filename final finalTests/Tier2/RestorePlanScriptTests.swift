//
//  RestorePlanScriptTests.swift
//  final finalTests
//
//  Tier 2 (t-fa730ae3): the one editor call every Version History restore makes, built by `RestorePlan.script(function:opId:isClick:)`.
//
//  The Version History CLICK calls `window.FinalFinal.replaceRangeEditorFirst(opId, payload, true)`: the third argument tells the page it
//  is the click, so the page names it the undo top itself before Swift's own push arrives. The slow Cmd-Z / Cmd-Shift-Z fallback that
//  calls the same function under a fresh id (StructuralUndoController+QueuedSnapshotUndo.swift) and the quick redo
//  (`redoReplaceRangeEditorFirst`) pass two arguments: a set there would name an entry Swift never recorded, or clear `redoTopOpId`
//  mid-undo. These tests pin the argument lists themselves; the rig tests next to them (EditorFirstRestoreTests, EditorFirstSlowUndoTests)
//  use `EditorCallScript` to check the scripts the controller really sent.
//
//  `EditorCallScript` splits a call's arguments at the top level, so a payload with commas, braces, quotes or backslashes inside it is
//  one argument. It is test support shared by those suites.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import Testing
@testable import final_final

/// Reads the arguments of a `window.FinalFinal.<function>(...)` call out of a script the controller sent to the editor.
enum EditorCallScript {

    /// The top-level arguments of the first `window.FinalFinal.<function>(...)` call in `script`, as source text, trimmed. Commas
    /// inside a string, an object, an array or a nested call do not split. Empty when the script holds no such call or the call is not
    /// closed.
    static func arguments(of function: String, in script: String) -> [String] {
        guard let marker = script.range(of: "window.FinalFinal.\(function)(") else { return [] }
        var scan = ArgumentScan()
        // `take` consumes the character and answers whether it closed the call, so the loop body runs once, at the closing parenthesis.
        for character in script[marker.upperBound...] where scan.take(character) {
            return scan.finished
        }
        return []   // the call was never closed
    }
}

/// The state of one left-to-right pass over a call's text, from just after its opening parenthesis: the arguments finished so far, the
/// one being read, how deep inside brackets it is, and whether it is inside a string (and just after a backslash in it).
private struct ArgumentScan {
    private(set) var finished: [String] = []
    private var current = ""
    private var depth = 0
    private var inString = false
    private var escaped = false

    /// Takes the next character. True when it is the parenthesis that closes the call (`finished` is then complete).
    mutating func take(_ character: Character) -> Bool {
        if inString {
            takeInsideString(character)
            return false
        }
        return takeOutsideString(character)
    }

    private mutating func takeInsideString(_ character: Character) {
        current.append(character)
        if escaped {
            escaped = false
        } else if character == "\\" {
            escaped = true
        } else if character == "\"" {
            inString = false
        }
    }

    private mutating func takeOutsideString(_ character: Character) -> Bool {
        switch character {
        case "\"":
            inString = true
            current.append(character)
        case "{", "[", "(":
            depth += 1
            current.append(character)
        case "}", "]":
            depth -= 1
            current.append(character)
        case ")":
            return takeClosingParenthesis()
        case "," where depth == 0:
            finishArgument(dropIfEmpty: false)
        default:
            current.append(character)
        }
        return false
    }

    /// A `)` at depth 0 closes the call (an empty last argument, as in `f()`, is not an argument); a deeper one closes a nested call.
    private mutating func takeClosingParenthesis() -> Bool {
        guard depth == 0 else {
            depth -= 1
            current.append(")")
            return false
        }
        finishArgument(dropIfEmpty: true)
        return true
    }

    private mutating func finishArgument(dropIfEmpty: Bool) {
        let text = current.trimmingCharacters(in: .whitespaces)
        current = ""
        if !(dropIfEmpty && text.isEmpty) { finished.append(text) }
    }
}

@Suite("RestorePlan.script: the click flag and the argument lists (t-fa730ae3, Tier 2)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct RestorePlanScriptTests {

    /// A plan with nothing in it: only `payload` matters to `script(function:opId:isClick:)`.
    private func makePlan() -> RestorePlan {
        let payload = RestorePayload(mode: .whole, fetch: StructuralUndoController.editorPayload(for: []), managedIds: [])
        return RestorePlan(
            mode: .whole, markdown: "", rows: [], rootBlockId: nil, anchorBlockId: nil, contentMarkdown: "", sections: [],
            payload: payload, previousLeaders: [], newLeaders: [], sidebarAnchor: nil)
    }

    @Test("Without the click flag the call has exactly two arguments: the id and the payload")
    func testScriptWithoutTheClickFlagHasTwoArguments() throws {
        let opId = UUID()
        let script = try #require(makePlan().script(function: "replaceRangeEditorFirst", opId: opId))

        let arguments = EditorCallScript.arguments(of: "replaceRangeEditorFirst", in: script)

        #expect(arguments.count == 2, "got \(arguments.count) arguments: \(arguments.map { String($0.prefix(40)) })")
        #expect(arguments.first == "\"\(opId.uuidString)\"", "the first argument is the op id, got \(arguments.first ?? "nothing")")
        #expect(arguments.last?.hasPrefix("{") == true && arguments.last?.hasSuffix("}") == true, "the second argument is the payload object")
    }

    @Test("isClick: false is the same two arguments")
    func testExplicitFalseIsTheSameAsOmitted() throws {
        let opId = UUID()
        let plan = makePlan()
        let omitted = try #require(plan.script(function: "replaceRangeEditorFirst", opId: opId))
        let explicit = try #require(plan.script(function: "replaceRangeEditorFirst", opId: opId, isClick: false))

        #expect(omitted == explicit)
        #expect(EditorCallScript.arguments(of: "replaceRangeEditorFirst", in: explicit).count == 2)
    }

    @Test("With isClick the call has three arguments, the last being true, and the first two are unchanged")
    func testScriptWithTheClickFlagHasThreeArgumentsTheLastTrue() throws {
        let opId = UUID()
        let plan = makePlan()
        let plain = EditorCallScript.arguments(
            of: "replaceRangeEditorFirst", in: try #require(plan.script(function: "replaceRangeEditorFirst", opId: opId)))
        let script = try #require(plan.script(function: "replaceRangeEditorFirst", opId: opId, isClick: true))

        let arguments = EditorCallScript.arguments(of: "replaceRangeEditorFirst", in: script)

        #expect(arguments.count == 3, "got \(arguments.count) arguments: \(arguments.map { String($0.prefix(40)) })")
        #expect(arguments.last == "true", "the third argument is the literal true, got \(arguments.last ?? "nothing")")
        #expect(Array(arguments.prefix(2)) == plain, "the flag changed the id or the payload")
    }

    @Test("The quick redo's call, built without the flag, has two arguments")
    func testTheQuickRedoCallHasTwoArguments() throws {
        let script = try #require(makePlan().script(function: "redoReplaceRangeEditorFirst", opId: UUID()))

        #expect(EditorCallScript.arguments(of: "redoReplaceRangeEditorFirst", in: script).count == 2)
    }

    @Test("The splitter keeps a payload with commas, braces, quotes and backslashes in one argument")
    func testSplitterDoesNotSplitInsideAStringOrAnObject() {
        let script = #"JSON.stringify(window.FinalFinal.replaceRangeEditorFirst("ID", {"markdown":"a, b} \"c, d\" \\ )","n":[1,2]}, true))"#

        let arguments = EditorCallScript.arguments(of: "replaceRangeEditorFirst", in: script)

        #expect(arguments.count == 3, "got \(arguments)")
        #expect(arguments.first == "\"ID\"")
        #expect(arguments.last == "true")
        #expect(EditorCallScript.arguments(of: "redoReplaceRangeEditorFirst", in: script).isEmpty, "another function's name must not match")
    }
}
