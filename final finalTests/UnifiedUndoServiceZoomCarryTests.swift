//
//  UnifiedUndoServiceZoomCarryTests.swift
//  final finalTests
//
//  Undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom"): `UnifiedUndoService.carryAcrossZoomOut`, the timeline's
//  half of what a user zoom out does instead of wiping it. Split out of UnifiedUndoServiceTests.swift to keep that struct under SwiftLint's
//  type_body_length limit. No editor, no database, no JS: bookkeeping only.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Testing
import Foundation
@testable import final_final

@Suite("UnifiedUndoService, undo across a zoom")
@MainActor
struct UnifiedUndoServiceZoomCarryTests {

    private func makeEntry(title: String = "Test entry", undoSnapshotId: String = "snap-1") -> StructuralEntry {
        StructuralEntry(kind: .sectionReorder, title: title, undoSnapshotId: undoSnapshotId)
    }

    @Test("carryAcrossZoomOut keeps only the top entry of each stack, unpins the rest, bumps the generation and names the two ids")
    func carryAcrossZoomOutKeepsOnlyTheTopEntries() throws {
        let service = UnifiedUndoService()
        // Four entries, each holding a pinned snapshot; the last one is undone, so the stacks read 3 undo, 1 redo.
        var snapshotIds: [String] = []
        var entries: [StructuralEntry] = []
        for index in 0..<4 {
            let snapshotId = UUID().uuidString
            SnapshotService.pinUndoPointSnapshot(snapshotId)
            snapshotIds.append(snapshotId)
            let entry = makeEntry(title: "Entry \(index)", undoSnapshotId: snapshotId)
            entries.append(entry)
            service.record(entry)
        }
        _ = service.performUndo(opId: entries[3].id)
        #expect(service.undoStack.map(\.id) == [entries[0].id, entries[1].id, entries[2].id])
        #expect(service.redoStack.map(\.id) == [entries[3].id])
        var pruneCalls: [[UUID]] = []
        service.pruneStructuralRegistry = { pruneCalls.append($0) }
        var wipeCalls = 0
        service.clearStructuralRegistry = { wipeCalls += 1 }
        let generationBefore = service.generation

        let carried = try #require(service.carryAcrossZoomOut(reason: "test zoom out", zoomedSectionId: "chapter-two"))

        #expect(carried.undo == entries[2].id && carried.redo == entries[3].id, "the tops of the two stacks are the ones kept")
        #expect(service.undoStack.map(\.id) == [entries[2].id], "only the top undo entry stays")
        #expect(service.redoStack.map(\.id) == [entries[3].id], "the one redo entry stays")
        #expect(service.generation == generationBefore + 1, "a sequence in flight must see the timeline change")
        #expect(pruneCalls == [[entries[2].id, entries[3].id]], "the page is told to prune its registry to exactly the two ids")
        #expect(wipeCalls == 0, "a carry is not the whole-registry clear")
        let pinned = SnapshotService.pinnedUndoPointSnapshotIdsForTesting
        #expect(!pinned.contains(snapshotIds[0]) && !pinned.contains(snapshotIds[1]), "the dropped entries' snapshots are unpinned")
        #expect(pinned.contains(snapshotIds[2]) && pinned.contains(snapshotIds[3]), "the kept entries' snapshots stay pinned")
    }

    @Test("carryAcrossZoomOut with only a redo entry, or nothing at all, keeps just what exists")
    func carryAcrossZoomOutWithOneSideEmpty() throws {
        let service = UnifiedUndoService()
        let none = try #require(service.carryAcrossZoomOut(reason: "empty", zoomedSectionId: "chapter-two"))
        #expect(none.undo == nil && none.redo == nil)
        let entry = makeEntry(title: "Undone")
        service.record(entry)
        _ = service.performUndo(opId: entry.id)
        let carried = try #require(service.carryAcrossZoomOut(reason: "redo only", zoomedSectionId: "chapter-two"))
        #expect(carried.undo == nil && carried.redo == entry.id)
        #expect(service.undoStack.isEmpty && service.redoStack.map(\.id) == [entry.id])
    }

    @Test("carryAcrossZoomOut on an editor that is not zoomed (a second Exit Zoom press) touches nothing")
    func carryAcrossZoomOutWhenNotZoomedTouchesNothing() throws {
        let service = UnifiedUndoService()
        let first = makeEntry(title: "First")
        let second = makeEntry(title: "Second")
        service.record(first)
        service.record(second)
        var pruneCalls = 0
        service.pruneStructuralRegistry = { _ in pruneCalls += 1 }
        let generationBefore = service.generation

        // `performUserZoomOut` passes the editor's own `zoomedSectionId` at the moment the press runs: nil for a second press held behind the
        // first. This is the one guard production has, so this test hits the real thing.
        let carried = service.carryAcrossZoomOut(reason: "second Exit Zoom", zoomedSectionId: nil)

        #expect(carried == nil, "nothing is carried by a press that finds the editor not zoomed")
        #expect(service.undoStack.map(\.id) == [first.id, second.id], "the timeline is untouched: nothing dropped")
        #expect(service.generation == generationBefore, "no generation bump")
        #expect(pruneCalls == 0, "the page's registry is not pruned")
        // The press that does find the editor zoomed still keeps the top entries afterwards.
        let afterwards = try #require(service.carryAcrossZoomOut(reason: "first Exit Zoom", zoomedSectionId: "chapter-two"))
        #expect(afterwards.undo == second.id)
    }
}
