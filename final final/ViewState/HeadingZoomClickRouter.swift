//
//  HeadingZoomClickRouter.swift
//  final final
//
//  Pure decision logic for Cmd-click-a-heading-to-zoom (always-on editor
//  interaction -- no Focus Mode gate, no preference gate; the only gate is
//  `contentState == .idle`). Kept separate from ContentView so the branching
//  is unit-testable without spinning up the view hierarchy -- see
//  HeadingZoomClickRouterTests.swift.
//

enum HeadingZoomClickAction: Equatable {
    case zoomIn(id: String, mode: ZoomMode)
    case zoomOut
    case drop(reason: String)
    /// Phase 5 job A7: a switch between Rich Text and Markdown or a zoom is running; the click is held and decided again afterwards
    /// (`EditorViewState.holdZoomUntilTransitionEnds`), never dropped. F-C2: also while the editor is in one of
    /// `EditorViewState.zoomBusyStates` (a Notes/Bibliography rebuild, a heading-level fix, an annotation edit, a structural undo).
    case hold(reason: String)
    /// F-C2: the heading is the Notes or Bibliography section's. The zoom is refused with a notice
    /// (`EditorViewState.showZoomRefusedForManagedSection`), not silently: a zoom into a managed section would destroy it.
    case refuseManaged(isNotes: Bool)
}

/// Minimal per-section metadata `decide` needs -- deliberately NOT `SectionViewModel`
/// itself, so this file (and its tests) don't need to import/construct the full
/// view-model type. `ContentView+NotificationHandlers.swift` maps `editorState.sections`
/// into these at the call site.
struct HeadingZoomClickSectionInfo: Equatable {
    let id: String
    let isBibliography: Bool
    let isNotes: Bool
    let isPseudoSection: Bool
}

enum HeadingZoomClickRouter {
    /// Decides what a Cmd-click on a heading's `blockId` should do, given the
    /// current zoom/content state. `sections` is the known outline sections -- a
    /// block id not among them can't be zoomed into, and a bibliography/Notes
    /// section is always dropped: `zoomToSection` (EditorViewState+Zoom.swift)
    /// filters those managed sections' blocks out of the zoomed content, so
    /// zooming into one and later flushing would destroy it (mirrors the guard
    /// at OutlineSidebar.swift's onDoubleClick).
    static func decide(
        blockId: String,
        zoomedSectionId: String?,
        contentState: EditorContentState,
        transitionRunning: Bool = false,
        sections: [HeadingZoomClickSectionInfo]
    ) -> HeadingZoomClickAction {
        // Phase 5 job A7: during a switch or a zoom (`transitionRunning` also covers a carried zoom's first steps, while the state is
        // still `.idle`, and the Markdown page of a switch that is not mounted yet) the click is held, not dropped.
        if transitionRunning || contentState == .editorTransition || contentState == .zoomTransition {
            return .hold(reason: "a switch or a zoom is running (content state \(contentState))")
        }
        // F-C2 (break-zoom-notes): a rebuild, a heading-level fix, an annotation edit or a structural undo is running. The click used
        // to be dropped here with nothing on screen; it is held and decided again once the state is idle.
        if EditorViewState.zoomBusyStates.contains(contentState) {
            return .hold(reason: "an earlier change is still finishing (content state \(contentState))")
        }
        if contentState != .idle {
            return .drop(reason: "content state is \(contentState), not idle")
        }
        if blockId.hasPrefix("temp-") {
            // Defense-in-depth only -- the JS side (heading-zoom-click-handler.ts)
            // already retries for 8s before ever sending a still-temporary id, so
            // reaching this branch means that retry didn't resolve it.
            return .drop(reason: "block id still temporary — JS retry did not resolve it")
        }
        if blockId == zoomedSectionId {
            return .zoomOut
        }
        guard let section = sections.first(where: { $0.id == blockId }) else {
            return .drop(reason: "no outline section for block id")
        }
        if section.isBibliography || section.isNotes {
            return .refuseManaged(isNotes: section.isNotes)   // F-C2: refused with a notice (managed section — a zoom would destroy it)
        }
        return .zoomIn(id: blockId, mode: .full)
    }
}
