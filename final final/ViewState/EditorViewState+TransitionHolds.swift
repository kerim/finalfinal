//
//  EditorViewState+TransitionHolds.swift
//  final final
//
//  Phase 5 job A7, slice 3 (design a7-a10-design.md, sections 3 "Holds" and 5; plan A4 note): a command pressed while a transition runs is
//  HELD and runs afterwards, never dropped (floor rules 2 and 5, UX contract 4.2):
//    - a zoom in or out, or a heading Cmd-click, pressed while the editor switches between Rich Text and Markdown or while another zoom
//      runs: held here (`holdZoomUntilTransitionEnds`), "Finishing the last change…" after one second, run when the transition is over
//      and, after a switch to Markdown, when the Markdown page is ready (job A5's `awaitMarkdownPage`);
//    - Cmd-/ pressed during a zoom: held by the existing switch hold (`holdModeToggleUntilStructuralWorkEnds`, whose wait now covers a
//      zoom too).
//  A zoom pressed during a close, quit or project switch is ignored like the mode switch (`performUserZoomIn/Out`'s first guard), the
//  model's `P5_Abort_Switch_Zoom` hazard.
//

import Foundation

extension EditorViewState {
    /// F-C2 (break-zoom-notes, t-1a8f1b2b; plan v2): the content states in which a zoom press used to be DROPPED with nothing on screen
    /// (the heading Cmd-click router's "not idle" drop, and a sidebar double-click that reached a zoom which then refused to start): a
    /// Notes or Bibliography rebuild, a heading-level fix, an annotation edited in the panel, a structural undo sequence. A zoom pressed
    /// in one of them is now HELD and runs once the state is idle again; the wait for these states is bounded by
    /// `transitionIdleWaitTimeout`, and on expiry the held zoom does not run and says so (`zoomCancelledBehindEarlierChange`).
    /// `.projectSwitch` is left out on purpose: the window is going away (`zoomMayStart` ignores a zoom then). ONE definition, read by
    /// `zoomMustWaitForTransition`, `waitUntilZoomMayRun` and `HeadingZoomClickRouter.decide`.
    nonisolated static let zoomBusyStates: Set<EditorContentState> = [
        .bibliographyUpdate, .hierarchyEnforcement, .annotationEdit, .structuralUndo
    ]

    /// True while a zoom must wait: a switch between Rich Text and Markdown or a zoom is under way (a carried zoom keeps `contentState`
    /// `.idle` for its first steps, hence `zoomRunning`), the Markdown page of a switch is not mounted yet, or (F-C2) the editor is in one
    /// of `zoomBusyStates`.
    var zoomMustWaitForTransition: Bool {
        switch contentState {
        case .editorTransition, .zoomTransition: return true
        default:
            if Self.zoomBusyStates.contains(contentState) || structuralPressPending { return true }
            return transitionHolds.zoomRunning || transitionHolds.switchRunning || markdownPageLoading
        }
    }

    /// t-1a8f1b2b (hold-zoom verdict, must-fix 1): a Cmd-Z or Cmd-Shift-Z is pending: Swift has its request and has not answered it yet
    /// (`TransitionHoldState.structuralPresses`, zoomed presses included), or the page has just refused a zoom's begin because such a
    /// press is latched there and its request is still on its way (`pageLatchedPressSeenAt`, for `pageLatchGrace`). While it holds, a
    /// zoom in or out waits and runs after the press, decided again from the top; the press never waits on the zoom. Part of the ONE busy
    /// definition (`zoomMustWaitForTransition`, `waitUntilZoomMayRun`, and through them `HeadingZoomClickRouter.decide`). Without it a
    /// zoom pressed straight after a Cmd-Z found the page latched, took the fallback zoom, whose whole-document save gave a § card's row
    /// a new id, and the zoom found no section.
    var structuralPressPending: Bool {
        if transitionHolds.structuralPresses > 0 || zoomedUndoPressRunning { return true }
        guard let seen = transitionHolds.pageLatchedPressSeenAt else { return false }
        return ContinuousClock.now - seen < Self.pageLatchGrace
    }

    /// How long a page's "a press is latched" refusal counts as a pending press before the held zoom asks the page again.
    nonisolated static let pageLatchGrace: Duration = .milliseconds(300)

    /// Notes a zoom's begin refused by the page because a Cmd-Z or Cmd-Shift-Z press is latched there (`pressLatched` in Rich Text,
    /// `latched` in Markdown). True when `reason` is one of them.
    @discardableResult
    func notePageLatchedPress(reason: String?) -> Bool {
        guard reason == "pressLatched" || reason == "latched" else { return false }
        transitionHolds.pageLatchedPressSeenAt = ContinuousClock.now
        return true
    }

    /// True from a zoomed Cmd-Z or Cmd-Shift-Z being requested until it has answered (`TransitionHoldState.zoomedUndoPresses`), so an Exit
    /// Zoom pressed while it waits at the gate or reads the snapshot is held too, not only one pressed once it has set `.structuralUndo`.
    /// ONE definition for the check a zoom press makes (`zoomMustWaitForTransition`) and the wait a held press runs
    /// (`waitUntilZoomMayRun`), so the two cannot disagree.
    var zoomedUndoPressRunning: Bool { transitionHolds.zoomedUndoPresses > 0 }

    /// True while a user zoom OUT must wait: everything `zoomMustWaitForTransition` holds for, and a structural sequence that is running
    /// (`.structuralUndo`: a zoomed Cmd-Z or Cmd-Shift-Z, or a zoomed drag). The Exit Zoom button and the breadcrumb stay clickable then
    /// (`zoomExitClickable`), so the click has to be held, not run beside the sequence; it runs when the sequence is over. Since F-C2
    /// `.structuralUndo` is one of `zoomBusyStates`, so `zoomMustWaitForTransition` already covers it and the heading Cmd-click router
    /// holds, not drops, a click in this state; the extra term below is kept so this rule does not depend on that set.
    var zoomOutMustWait: Bool {
        zoomMustWaitForTransition || contentState == .structuralUndo
    }

    /// Holds a user zoom out when it must wait (`zoomOutMustWait`): returns true when it was held (and will run afterwards, through
    /// `holdZoomUntilTransitionEnds`), false when the caller may run it now. The one decision `performUserZoomOut` makes.
    func holdUserZoomOutIfNeeded(_ run: @escaping @MainActor () -> Void) -> Bool {
        guard zoomOutMustWait else { return false }
        holdZoomUntilTransitionEnds(run)
        return true
    }

    /// Whether the Exit Zoom controls (the status bar's chevron, the breadcrumb's "All Sections", the sidebar's own exit chevron) accept a
    /// click: while idle, as always, and while a zoomed Cmd-Z, Cmd-Shift-Z or drag runs (`.structuralUndo` with the editor zoomed). In
    /// that state the click goes into `performUserZoomOut`, whose hold covers it. Every other state keeps the control disabled.
    var zoomExitClickable: Bool {
        contentState == .idle || (contentState == .structuralUndo && zoomedSectionId != nil)
    }

    /// True while a switch between Rich Text and Markdown must wait for a zoom (Cmd-/ pressed during a zoom).
    var modeToggleMustWaitForZoom: Bool {
        contentState == .zoomTransition || transitionHolds.zoomRunning
    }

    /// Holds `run` (a user zoom, or a heading Cmd-click to be decided again) until no transition runs. One held zoom at a time: a newer press
    /// replaces an older one (the last wish wins). "Finishing the last change…" shows after one second and goes when the held zoom starts.
    /// Dropped with the project when a close, quit or project switch begins meanwhile.
    func holdZoomUntilTransitionEnds(_ run: @escaping @MainActor () -> Void) {
        transitionHolds.heldZoom = run
        guard transitionHolds.heldZoomTask == nil else {
            DebugLog.log(.zoom, "[ZoomClick] held zoom replaced by a newer press")
            return
        }
        DebugLog.alwaysPersisted("[ZoomClick] zoom held: a transition is running (contentState=\(contentState))")
        transitionHolds.heldZoomTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let toast = DelayedProgressToast(toastCenter: self.toastCenter, message: DelayedProgressToast.finishingMessage)
            defer { toast.stop() }
            let busyWaitGaveUp = await self.waitUntilZoomMayRun()
            let held = self.transitionHolds.heldZoom
            self.transitionHolds.heldZoom = nil
            self.transitionHolds.heldZoomTask = nil
            guard self.activeLifecycle == nil, !self.structuralGate.isClosedToNewWork else {
                DebugLog.log(.lifecycle, "[ZoomClick] held zoom dropped: a close, quit or switch started while it waited")
                return
            }
            if busyWaitGaveUp {
                // F-C2: the earlier change (a rebuild, a heading-level fix, an annotation edit, a structural undo) did not finish within
                // `transitionIdleWaitTimeout` (a stuck change: a fault, not everyday use). The zoom does not run, and says so.
                DebugLog.alwaysPersisted("[ZoomClick] held zoom cancelled: still busy (contentState=\(self.contentState)) after the bound")
                toast.stop()
                self.toastCenter.show(ToastFactory.zoomCancelledBehindEarlierChange())
                return
            }
            DebugLog.alwaysPersisted("[ZoomClick] held zoom runs")
            held?()
        }
    }

    /// Waits until no switch or zoom runs, the editor is out of `zoomBusyStates` (F-C2) and, after a switch to Markdown, until the page is
    /// ready (bounded by the page wait: a page that never comes stops being waited for). Returns early when a close, quit or project switch
    /// begins. The time spent waiting on one of `zoomBusyStates` is bounded by `transitionIdleWaitTimeout`: past it the wait gives up and
    /// answers true (the caller cancels the held zoom with a notice). False: the zoom may run (or a lifecycle began; the caller checks).
    private func waitUntilZoomMayRun() async -> Bool {
        var pageWaitGaveUp = false
        var busySince: ContinuousClock.Instant?
        while true {
            guard activeLifecycle == nil, !structuralGate.isClosedToNewWork else { return false }
            if markdownPageLoading, !pageWaitGaveUp {
                pageWaitGaveUp = await awaitMarkdownPage(timeout: Self.markdownPageWaitTimeout) == .timedOut
                continue
            }
            if Self.zoomBusyStates.contains(contentState) || structuralPressPending {
                let now = ContinuousClock.now
                let since = busySince ?? now
                busySince = since
                if now - since >= transitionHolds.busyWaitLimit { return true }
            } else {
                busySince = nil
                switch contentState {
                case .editorTransition, .zoomTransition: break
                default: if !transitionHolds.zoomRunning, !transitionHolds.switchRunning { return false }
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// F-C2: the notice for a zoom asked of the Notes or Bibliography section (a double-click on its Outline card, a Cmd-click on its
    /// heading): the app builds those from the footnotes and citations, and a zoom into one would filter it out and destroy it on the
    /// next save (`zoomToSection`), so the zoom is refused, with this notice instead of silence.
    func showZoomRefusedForManagedSection(isNotes: Bool) {
        DebugLog.log(.zoom, "[ZoomClick] zoom refused: \(isNotes ? "Notes" : "Bibliography") section")
        let heading = ExportSettingsManager.shared.settings.effectiveBibliographyHeaderName
        toastCenter.show(ToastFactory.zoomRefusedManagedSection(isNotes: isNotes, bibliographyHeading: heading))
    }
}
