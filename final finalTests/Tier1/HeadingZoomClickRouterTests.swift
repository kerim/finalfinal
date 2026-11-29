//
//  HeadingZoomClickRouterTests.swift
//  final finalTests
//
//  Tier 1: pure decision-logic coverage for Cmd-click-a-heading-to-zoom.
//  Deliberately no Focus Mode setup anywhere in this file -- the feature is
//  always-on, and HeadingZoomClickRouter.decide has no Focus Mode parameter
//  at all. The only gate is contentState == .idle.
//

import Testing
@testable import final_final

@Suite("HeadingZoomClickRouter.decide")
struct HeadingZoomClickRouterTests {

    private func section(
        _ id: String, isBibliography: Bool = false, isNotes: Bool = false, isPseudoSection: Bool = false
    ) -> HeadingZoomClickSectionInfo {
        HeadingZoomClickSectionInfo(id: id, isBibliography: isBibliography, isNotes: isNotes, isPseudoSection: isPseudoSection)
    }

    @Test("idle state + known section zooms in with full mode")
    func zoomsInToKnownSection() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "h1",
            zoomedSectionId: nil,
            contentState: .idle,
            sections: [section("h1"), section("h2")]
        )
        #expect(action == .zoomIn(id: "h1", mode: .full))
    }

    @Test("clicking the currently-zoomed heading again zooms out")
    func clickingZoomedHeadingZoomsOut() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "h1",
            zoomedSectionId: "h1",
            contentState: .idle,
            sections: [section("h1"), section("h2")]
        )
        #expect(action == .zoomOut)
    }

    // F-C2 (break-zoom-notes): before, every non-idle state other than a switch or a zoom dropped the click, `.bibliographyUpdate`
    // included (this test used it). The plan changes that on purpose: the four `EditorViewState.zoomBusyStates` now HOLD the click
    // (next test). The one state that still drops is a project switch: the window is going away.
    @Test("a click during a project switch is dropped (the window is going away)")
    func projectSwitchDrops() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "h1",
            zoomedSectionId: nil,
            contentState: .projectSwitch,
            sections: [section("h1"), section("h2")]
        )
        guard case .drop = action else {
            Issue.record("expected .drop, got \(action)")
            return
        }
    }

    @Test("F-C2: a click during a Notes/Bibliography rebuild, a heading-level fix, an annotation edit or a structural undo is held")
    func busyStatesHold() {
        for state in [EditorContentState.bibliographyUpdate, .structuralUndo, .hierarchyEnforcement, .annotationEdit] {
            let action = HeadingZoomClickRouter.decide(
                blockId: "h1", zoomedSectionId: nil, contentState: state, sections: [section("h1"), section("h2")])
            guard case .hold = action else {
                Issue.record("expected hold, got \(action) for \(state)")
                continue
            }
        }
        #expect(EditorViewState.zoomBusyStates == [.bibliographyUpdate, .structuralUndo, .hierarchyEnforcement, .annotationEdit])
    }

    @Test("Phase 5 A7: a click during a switch or a zoom is held, not dropped")
    func switchOrZoomHolds() {
        for state in [EditorContentState.zoomTransition, .editorTransition] {
            let action = HeadingZoomClickRouter.decide(
                blockId: "h1", zoomedSectionId: nil, contentState: state, sections: [section("h1"), section("h2")])
            guard case .hold = action else {
                Issue.record("expected .hold for \(state), got \(action)")
                continue
            }
        }
        // A carried zoom's first steps keep the state `.idle`: the flag holds the click all the same.
        let action = HeadingZoomClickRouter.decide(
            blockId: "h1", zoomedSectionId: nil, contentState: .idle, transitionRunning: true, sections: [section("h1")])
        guard case .hold = action else {
            Issue.record("expected .hold while a transition runs, got \(action)")
            return
        }
    }

    @Test("a still-temporary block id is dropped even while idle")
    func temporaryBlockIdDrops() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "temp-abc123",
            zoomedSectionId: nil,
            contentState: .idle,
            sections: [section("temp-abc123")]
        )
        guard case .drop = action else {
            Issue.record("expected .drop, got \(action)")
            return
        }
    }

    @Test("a block id with no matching outline section is dropped")
    func unknownSectionDrops() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "does-not-exist",
            zoomedSectionId: nil,
            contentState: .idle,
            sections: [section("h1"), section("h2")]
        )
        guard case .drop = action else {
            Issue.record("expected .drop, got \(action)")
            return
        }
    }

    // F-C2 (break-zoom-notes): the two tests below expected `.drop` (silently ignored) before; the plan changes that on purpose to
    // `.refuseManaged`, which shows a fading notice ("You can't zoom into Notes because …"). The zoom itself still never happens.
    @Test("Cmd-clicking the Notes heading is refused with a notice — zoom would destroy it on flush")
    func notesSectionRefused() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "notes-heading",
            zoomedSectionId: nil,
            contentState: .idle,
            sections: [section("h1"), section("notes-heading", isNotes: true)]
        )
        #expect(action == .refuseManaged(isNotes: true), "expected refuseManaged, got \(action)")
    }

    @Test("Cmd-clicking the Bibliography heading is refused with a notice — zoom would destroy it on flush")
    func bibliographySectionRefused() {
        let action = HeadingZoomClickRouter.decide(
            blockId: "bib-heading",
            zoomedSectionId: nil,
            contentState: .idle,
            sections: [section("h1"), section("bib-heading", isBibliography: true)]
        )
        #expect(action == .refuseManaged(isNotes: false), "expected refuseManaged, got \(action)")
    }

    // Review fixes 8 and 9 (review-verdict.md): the refusal is a fading INFO toast (a by-design refusal, not a problem), with the
    // judge's proposed wording (for the user's approval) naming the section that was asked for.
    @Test("F-C2: the refusal notice names Notes or the user's Bibliography heading and is a fading info toast")
    @MainActor
    func refusalToastText() {
        let notes = ToastFactory.zoomRefusedManagedSection(isNotes: true, bibliographyHeading: "References")
        #expect(notes.message == "You can't zoom into Notes because it's built from your footnotes.")
        let bibliography = ToastFactory.zoomRefusedManagedSection(isNotes: false, bibliographyHeading: "References")
        #expect(bibliography.message == "You can't zoom into References because it's built from your citations.")
        #expect(notes.style == .info && bibliography.style == .info)
        #expect(notes.fadeDelayOverride == .seconds(9))
        #expect(ToastFactory.zoomCancelledBehindEarlierChange().message
            == "Couldn't change the zoom because an earlier change is still finishing.")
    }
}
