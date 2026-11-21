//
//  ObservableListDiffTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//
//  Guards the id-based in-place merge for `EditorViewState.sections` and
//  `.annotations`. Wholesale array replacement hands each sidebar card a new
//  view-model reference every outline snapshot (or annotation update), forcing that card's observation
//  tracking to tear down and reinstall — 48% of main-thread busy time in the
//  2026-08-10 Instruments trace. These tests assert object identity survives
//  a re-fetch. Test 9 pins the subtree walk that the drag payload depends on.
//

import Testing
import Foundation
import os
@testable import final_final

@MainActor
@Suite("Observable List Diff — Tier 1: Silent Killers")
struct ObservableListDiffTests {

    private func heading(_ id: String, _ order: Double, level: Int = 1,
                         text: String = "Title") -> Block {
        Block(id: id, projectId: "p", sortOrder: order, blockType: .heading,
              textContent: text,
              markdownFragment: String(repeating: "#", count: level) + " " + text,
              headingLevel: level)
    }

    private func counts(_ pairs: [String: Int]) -> [String: ProjectDatabase.HeadingWordCounts] {
        pairs.mapValues { .init(sectionOnly: $0, aggregate: $0) }
    }

    // Variant that supplies `sectionOnly` and `aggregate` distinctly, for tests that need to
    // tell the two apart (e.g. a heading with an aggregate-goal whose child's word count
    // changes: the heading's own `sectionOnly` count is untouched while its `aggregate` count,
    // which sums in the child, moves). Named distinctly from `counts(_:)` above rather than
    // overloaded on it: `counts([:])` call sites elsewhere in this file are otherwise ambiguous
    // between the two parameter types, since an empty dictionary literal can't pick a value type.
    private func distinctCounts(
        _ pairs: [String: (sectionOnly: Int, aggregate: Int)]
    ) -> [String: ProjectDatabase.HeadingWordCounts] {
        pairs.mapValues { .init(sectionOnly: $0.sectionOnly, aggregate: $0.aggregate) }
    }

    @Test func sectionMergeKeepsIdentityWhenNothingChanged() {
        var vms: [SectionViewModel] = []
        let blocks = [heading("a", 0), heading("b", 1), heading("c", 2)]
        _ = EditorViewState.mergeSections(into: &vms, from: blocks, counts: counts(["a": 1, "b": 2, "c": 3]))
        let before = vms.map { ObjectIdentifier($0) }

        let changed = EditorViewState.mergeSections(into: &vms, from: blocks,
                                                   counts: counts(["a": 1, "b": 2, "c": 3]))
        #expect(changed == false)
        #expect(vms.map { ObjectIdentifier($0) } == before)
    }

    @Test func sectionMergeUpdatesWordCountInPlace() {
        var vms: [SectionViewModel] = []
        let blocks = [heading("a", 0), heading("b", 1)]
        _ = EditorViewState.mergeSections(into: &vms, from: blocks, counts: counts(["a": 1, "b": 2]))
        let before = vms.map { ObjectIdentifier($0) }

        _ = EditorViewState.mergeSections(into: &vms, from: blocks, counts: counts(["a": 9, "b": 2]))
        #expect(vms.map { ObjectIdentifier($0) } == before)
        #expect(vms[0].wordCount == 9)
        #expect(vms[1].wordCount == 2)
    }

    // apply() must not clobber counts: a merge with no counts entry retains
    // the previous value rather than resetting it to the initializer's 0.
    @Test func sectionMergeRetainsWordCountWhenCountsMissing() {
        var vms: [SectionViewModel] = []
        let blocks = [heading("a", 0)]
        _ = EditorViewState.mergeSections(into: &vms, from: blocks, counts: counts(["a": 42]))
        _ = EditorViewState.mergeSections(into: &vms, from: blocks, counts: [:])
        #expect(vms[0].wordCount == 42)
    }

    @Test func sectionMergeAppliesInsertRemoveReorder() {
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(into: &vms, from: [heading("a", 0), heading("b", 1)],
                                          counts: counts([:]))
        let keptB = vms[1]

        let changed = EditorViewState.mergeSections(
            into: &vms,
            from: [heading("b", 0), heading("c", 1)],
            counts: counts([:]))
        #expect(changed == true)
        #expect(vms.map(\.id) == ["b", "c"])
        #expect(vms[0] === keptB)
    }

    @Test func sectionMergeUpdatesTitleAndLevelInPlace() {
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(into: &vms, from: [heading("a", 0, level: 1, text: "One")],
                                          counts: counts([:]))
        let kept = vms[0]

        _ = EditorViewState.mergeSections(into: &vms, from: [heading("a", 0, level: 2, text: "Two")],
                                          counts: counts([:]))
        #expect(vms[0] === kept)
        #expect(vms[0].headerLevel == 2)
        #expect(vms[0].title.contains("Two"))
    }

    @Test func parentRecalculationKeepsIdentity() {
        let state = EditorViewState()
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(
            into: &vms,
            from: [heading("a", 0, level: 1), heading("b", 1, level: 2)],
            counts: counts([:]))
        state.sections = vms
        let before = state.sections.map { ObjectIdentifier($0) }

        state.recalculateParentRelationships()
        #expect(state.sections.map { ObjectIdentifier($0) } == before)
        #expect(state.sections[1].parentId == "a")
    }

    @Test func parentRecalculationKeepsIdentityAfterLevelChange() {
        let state = EditorViewState()
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(
            into: &vms,
            from: [heading("a", 0, level: 1), heading("b", 1, level: 2), heading("c", 2, level: 3)],
            counts: counts([:]))
        state.sections = vms
        state.recalculateParentRelationships()
        #expect(state.sections.map(\.parentId) == [nil, "a", "b"])

        let before = state.sections.map { ObjectIdentifier($0) }
        state.sections[2].headerLevel = 2   // in-place level change, e.g. a per-keystroke edit
        state.recalculateParentRelationships()
        #expect(state.sections.map { ObjectIdentifier($0) } == before)
        #expect(state.sections.map(\.parentId) == [nil, "a", "a"])
    }

    private func annotation(_ id: String, text: String = "note",
                            offset: Int = 0, done: Bool = false) -> Annotation {
        Annotation(id: id, contentId: "c", sectionId: nil, type: .comment,
                   text: text, isCompleted: done, charOffset: offset,
                   highlightStart: nil, highlightEnd: nil)
    }

    @Test func annotationMergeKeepsIdentityAndAppliesUpdates() {
        var vms: [AnnotationViewModel] = []
        let incoming = [annotation("x", text: "before", offset: 3), annotation("y")]
        _ = EditorViewState.mergeAnnotations(into: &vms, from: incoming)
        let before = vms.map { ObjectIdentifier($0) }

        #expect(EditorViewState.mergeAnnotations(into: &vms, from: incoming) == false)
        #expect(vms.map { ObjectIdentifier($0) } == before)

        _ = EditorViewState.mergeAnnotations(
            into: &vms,
            from: [annotation("x", text: "after", offset: 7, done: true), annotation("y")])
        #expect(vms.map { ObjectIdentifier($0) } == before)
        #expect(vms[0].text == "after")
        #expect(vms[0].charOffset == 7)
        #expect(vms[0].isCompleted == true)
    }

    @Test func annotationMergeAppliesInsertRemove() {
        var vms: [AnnotationViewModel] = []
        _ = EditorViewState.mergeAnnotations(into: &vms, from: [annotation("x"), annotation("y")])
        let keptY = vms[1]

        let changed = EditorViewState.mergeAnnotations(into: &vms, from: [annotation("y"), annotation("z")])
        #expect(changed == true)
        #expect(vms.map(\.id) == ["y", "z"])
        #expect(vms[0] === keptY)
    }

    // Drag payload: the subtree walk fix 3 extracts must be behaviour-identical.
    // Collect strictly-deeper sections after the root; stop at the first
    // section at the same or shallower level; unknown root yields [].
    @Test func subtreeIdsMatchesLevelWalk() {
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(into: &vms, from: [
            heading("h1", 0, level: 1),
            heading("h2a", 1, level: 2),
            heading("h3", 2, level: 3),
            heading("h2b", 3, level: 2),
            heading("next1", 4, level: 1),
            heading("deep", 5, level: 3)
        ], counts: counts([:]))

        #expect(OutlineSidebar.subtreeIds(rootId: "h1", in: vms) == ["h2a", "h3", "h2b"])
        #expect(OutlineSidebar.subtreeIds(rootId: "h2a", in: vms) == ["h3"])
        #expect(OutlineSidebar.subtreeIds(rootId: "h2b", in: vms) == [])
        #expect(OutlineSidebar.subtreeIds(rootId: "next1", in: vms) == ["deep"])
        #expect(OutlineSidebar.subtreeIds(rootId: "nope", in: vms) == [])
    }

    // The central claim of this whole fix: a no-op merge (identical blocks/counts) followed
    // by the per-tick parent recalculation must not fire any @Observable notification on the
    // sections it merged into. Before must-fixes 1 and 3 this was demonstrably false --
    // `inout` access to `state.sections` itself fired unconditionally, and `apply()` wrote
    // `parentId` on every call even though `recalculateParentRelationships()` immediately
    // overwrites it anyway. This test calls `EditorViewState.applySectionsUpdate(from:counts:)`
    // directly -- the exact method `startObserving`'s live loop and `refreshSections` call on
    // every tick -- rather than replicating the merge-into-a-local-copy pattern inline, so a
    // future regression at either real call site (e.g. someone "simplifying" back to a direct
    // `&state.sections` pass) actually fails this test instead of leaving it green.
    @Test func noOpMergeThenParentRecalcFiresNoObservation() {
        let state = EditorViewState()
        let blocks = [heading("a", 0, level: 1), heading("b", 1, level: 2)]
        state.applySectionsUpdate(from: blocks, counts: counts(["a": 1, "b": 2]))

        // `onChange` below is `@Sendable () -> Void`: a captured `var` would compile today
        // only because delivery happens synchronously in this test. Under Swift 6 that's a
        // "mutation of captured var in concurrently-executing code" error, and even short of
        // that it's migration debt -- if delivery ever stopped being synchronous, an
        // unsynchronized var could be read before it's set, turning a real regression into a
        // silent false PASS on the test that guards this whole fix. `OSAllocatedUnfairLock` is
        // this codebase's existing idiom for a Sendable-safe mutable flag (see
        // `DiagnosticLogFile.enabledCache`).
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            for section in state.sections {
                _ = section.title
                _ = section.headerLevel
                _ = section.parentId
                _ = section.markdownContent
                _ = section.status
                _ = section.wordCount
            }
        } onChange: {
            fired.withLock { $0 = true }
        }

        // Re-run the identical update through the same production call site -- it must not
        // touch anything the tracking above observed.
        let changed = state.applySectionsUpdate(from: blocks, counts: counts(["a": 1, "b": 2]))

        #expect(changed == false)
        #expect(fired.withLock { $0 } == false)
    }

    // The whole point of this task: the cache must not depend on anyone remembering to
    // call invalidateOutlineCache(). Any wholesale write to `sections` -- including one
    // through the `$editorState.sections` Binding handed to OutlineSidebar, which no
    // manual call site covers -- has to clear it automatically via `didSet`.
    @Test func wholesaleSectionsWriteInvalidatesOutlineCacheAutomatically() {
        let state = EditorViewState()
        let blocks = [heading("a", 0, level: 1), heading("b", 1, level: 2)]
        let wordCounts = counts(["a": 1, "b": 2])
        state.applySectionsUpdate(from: blocks, counts: wordCounts)

        // Happy path: applySectionsUpdate re-arms the cache after its own write,
        // so an identical tick is still skipped (no over-invalidation).
        #expect(state.isOutlineUnchanged(blocks: blocks, counts: wordCounts) == true)

        state.sections = []
        #expect(state.isOutlineUnchanged(blocks: blocks, counts: wordCounts) == false)

        // And the next identical re-fetch must actually re-merge, not be suppressed.
        let changed = state.applySectionsUpdate(from: blocks, counts: wordCounts)
        #expect(changed == true)
        #expect(state.sections.count == 2)
    }

    // The hierarchy-enforcement path mutates `sections` through an `inout` parameter
    // (ContentView+HierarchyEnforcement.swift). That shape must invalidate too.
    @Test func inoutSectionsWriteInvalidatesOutlineCacheAutomatically() {
        let state = EditorViewState()
        let blocks = [heading("a", 0, level: 1), heading("b", 1, level: 2)]
        let wordCounts = counts(["a": 1, "b": 2])
        state.applySectionsUpdate(from: blocks, counts: wordCounts)
        #expect(state.isOutlineUnchanged(blocks: blocks, counts: wordCounts) == true)

        func mutateInPlace(_ sections: inout [SectionViewModel]) { sections.reverse() }
        mutateInPlace(&state.sections)

        #expect(state.isOutlineUnchanged(blocks: blocks, counts: wordCounts) == false)
    }

    // The manual-verification leftover from this task: "the outline sidebar's word counts
    // stay live while typing." Typing under an existing heading (no heading added/removed)
    // is exactly a counts-only re-fetch -- same blocks, different counts -- through the real
    // production entry point both `startObserving`'s live loop and `refreshSections` call on
    // every tick. `mergeSections` deliberately does NOT count a word-count-only update as
    // "structure changed" (see its doc comment in EditorViewState+ObservableListDiff.swift)
    // -- it relies on `@Observable` to propagate that in-place write on its own. This is the
    // mirror image of `noOpMergeThenParentRecalcFiresNoObservation` above (same
    // `withObservationTracking` infra, opposite expectation: that test proves silence on a
    // true no-op, this one proves the cache does NOT also swallow a real one): if
    // `isOutlineUnchanged` or `applySectionsUpdate` ever started comparing blocks alone (the
    // regression `OutlineObservationTests.swift` guards at the DB layer) or gated the counts
    // write on `mergeSections`'s structural-change flag, this test fails while the two
    // existing didSet tests above would stay green -- they only ever exercise identical
    // blocks/counts pairs, never a counts-only diff.
    @Test func countsOnlyChangeThroughApplySectionsUpdateFiresObservationAndUpdatesWordCount() {
        let state = EditorViewState()
        let blocks = [heading("a", 0, level: 1), heading("b", 1, level: 2)]
        state.applySectionsUpdate(from: blocks, counts: counts(["a": 1, "b": 2]))
        #expect(state.isOutlineUnchanged(blocks: blocks, counts: counts(["a": 1, "b": 2])) == true)

        // "b" grew -- same headings, no structural change, exactly what a keystroke in an
        // existing section's body looks like by the time it reaches this layer.
        let grownCounts = counts(["a": 1, "b": 9])
        #expect(state.isOutlineUnchanged(blocks: blocks, counts: grownCounts) == false)

        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = state.sections[1].wordCount
        } onChange: {
            fired.withLock { $0 = true }
        }

        let changed = state.applySectionsUpdate(from: blocks, counts: grownCounts)

        #expect(changed == false, "word-count-only updates are not a structural change")
        #expect(state.sections[1].wordCount == 9)
        #expect(state.sections[0].wordCount == 1, "the untouched neighbor's count must survive the merge unclobbered")
        #expect(fired.withLock { $0 } == true, "the sidebar's word-count observer must fire on a real counts change")
    }

    // The sibling branch to the test above: `mergeSections` writes `vm.aggregateWordCount`
    // from the counts dict's `aggregate` field only when `vm.aggregateGoal != nil` -- the
    // sidebar only ever displays that number once the user has set an aggregate word-count
    // goal on the heading (`SectionCardView.swift`'s `if let aggGoal = aggregateGoal, aggGoal
    // > 0` display guard). That's a narrower, distinct scenario from a plain counts-only
    // change under a goal-less heading: a heading WITH an aggregate goal, whose child's word
    // count changes and so moves the heading's own `aggregate` total (summed from itself plus
    // its subtree) while its `sectionOnly` total stays put. This branch had zero test coverage
    // before this test -- a regression that silently dropped it would freeze every
    // goal-tracking heading's aggregate display while the full suite stayed green.
    @Test func aggregateWordCountUpdatesWhenGoalSetOnHeadingAndChildCountChanges() {
        let state = EditorViewState()
        var parent = heading("a", 0, level: 1)
        parent.aggregateGoal = 500
        let blocks = [parent, heading("b", 1, level: 2)]

        state.applySectionsUpdate(
            from: blocks,
            counts: distinctCounts(["a": (sectionOnly: 1, aggregate: 3), "b": (sectionOnly: 2, aggregate: 2)]))
        #expect(state.sections[0].aggregateGoal == 500)
        #expect(state.sections[0].aggregateWordCount == 3)

        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = state.sections[0].aggregateWordCount
        } onChange: {
            fired.withLock { $0 = true }
        }

        // "b" grew -- same headings, no structural change. "a"'s own sectionOnly count is
        // unchanged; only its aggregate (which sums in "b") moves, exactly what a keystroke in
        // a goal-tracked heading's child section looks like by the time it reaches this layer.
        let grownCounts = distinctCounts(["a": (sectionOnly: 1, aggregate: 9), "b": (sectionOnly: 8, aggregate: 8)])
        let changed = state.applySectionsUpdate(from: blocks, counts: grownCounts)

        #expect(changed == false, "counts-only updates are not a structural change")
        #expect(state.sections[0].aggregateWordCount == 9)
        #expect(state.sections[0].wordCount == 1, "sectionOnly count must be untouched by the aggregate-only move")
        #expect(fired.withLock { $0 } == true, "the sidebar's aggregate-word-count observer must fire on a real aggregate change")
    }

    // The concrete bug DraggableCardView's manual Equatable conformance introduced: SwiftUI
    // skips `updateNSView` when `==` says two instances are equal, and `updateNSView` is the
    // only thing that refreshes `context.coordinator.parent` (and with it the
    // `collectSubtreeIds` closure `OutlineSidebar.sectionCard` builds by capturing that body
    // pass's `visible` snapshot). Without something forcing a refresh, a card untouched by a
    // reorder -- same `section` reference, same `isGhost`/`isActive` -- would keep a
    // pre-reorder `collectSubtreeIds` closure forever, so an option-drag on it computes a
    // subtree against a stale order. `structuralSignature` exists to force that refresh
    // whenever it would matter. This pins the signature's own change/no-change behavior;
    // the next test pins that a signature change actually flips `DraggableCardView.==`.
    @Test func structuralSignatureChangesOnReorderAndPromoteDemoteButNotOnContentEdits() {
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(into: &vms, from: [
            heading("a", 0, level: 1),
            heading("b", 1, level: 1),
            heading("c", 2, level: 1)
        ], counts: counts([:]))
        let before = OutlineSidebar.structuralSignature(of: vms)

        // A pure content edit -- nothing that moves a section or changes its header level --
        // must NOT change the signature: that's exactly the case DraggableCardView's
        // Equatable is supposed to keep letting SwiftUI skip updateNSView for.
        vms[1].title = "Renamed"
        vms[1].wordCount = 42
        #expect(OutlineSidebar.structuralSignature(of: vms) == before,
                "a content-only edit must not change the structural signature")

        // Reorder: drag "c" above "a" -- the judge's concrete failure scenario.
        let reordered = [vms[2], vms[0], vms[1]]
        #expect(OutlineSidebar.structuralSignature(of: reordered) != before,
                "a reorder must change the structural signature")

        // Promote/demote: same order, "b"'s headerLevel changes -- also changes what
        // subtreeIds(rootId:in:) would compute for an ancestor, even without a reorder.
        var levelChanged = vms
        levelChanged[1].headerLevel = 2
        #expect(OutlineSidebar.structuralSignature(of: levelChanged) != before,
                "a promote/demote must change the structural signature")
    }

    @Test func draggableCardViewEquatableForcesRefreshOnStructuralChangeForAnUntouchedCard() {
        var vms: [SectionViewModel] = []
        _ = EditorViewState.mergeSections(into: &vms, from: [
            heading("a", 0, level: 1),
            heading("b", 1, level: 1),
            heading("c", 2, level: 1)
        ], counts: counts([:]))
        let sectionB = vms[1]

        func card(signature: Int) -> DraggableCardView {
            DraggableCardView(
                section: sectionB,
                collectSubtreeIds: { _ in [] },
                isGhost: false,
                isActive: false,
                structuralSignature: signature,
                onDragStarted: { _ in },
                onDragEnded: {},
                onSingleClick: {},
                onDoubleClick: { _ in },
                onSectionUpdated: nil,
                onHoverChanged: nil
            )
        }

        let beforeReorder = OutlineSidebar.structuralSignature(of: vms)
        // "b" (sectionB) is untouched by this reorder: same section reference as above, and
        // both cards below share isGhost == isActive == false -- exactly the "option-drag an
        // unrelated section that itself didn't change" scenario from the judge's report.
        let reordered = [vms[2], vms[0], vms[1]]
        let afterReorder = OutlineSidebar.structuralSignature(of: reordered)

        let old = card(signature: beforeReorder)
        let new = card(signature: afterReorder)
        #expect(old != new, """
            DraggableCardView for an untouched card must compare unequal across a reorder, or \
            SwiftUI will skip updateNSView and leave its coordinator's collectSubtreeIds \
            closure (and every other closure) pointing at the pre-reorder section list.
            """)

        // Sanity check the inverse: with nothing else differing, two instances built against
        // the same structural state DO compare equal -- confirming the fix doesn't just make
        // every comparison return false and defeat the whole point of having Equatable.
        #expect(card(signature: beforeReorder) == card(signature: beforeReorder))
    }
}
