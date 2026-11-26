//
//  UnifiedUndoService.swift
//  final final
//
//  The unified chronological undo system's native timeline
//  (docs/architecture/unified-undo.md). Owns the
//  native structural-operation timeline -- undo/redo stacks of `StructuralEntry`, barriers,
//  eviction; the web editors keep owning text undo (JS undo-coordinator module, mirrored in
//  web/milkdown/src/undo-coordinator.ts and web/codemirror/src/undo-coordinator.ts).
//
//  All six structural operations (version-history restore in its three forms, section
//  delete, section duplicate, and section reorder) are wired end to end through
//  `StructuralUndoController`, the only caller of `record()`, `performUndo()`, and
//  `performRedo()` below. `invalidateAll()` (the barrier mechanism) is called separately, by
//  the view layer -- ContentView and its extensions, ViewNotificationModifiers -- at each of
//  the barrier events themselves (project switch, mode switch, zoom, hierarchy enforcement,
//  section-metadata edits, inline annotation edits); see the Barriers section of
//  docs/architecture/unified-undo.md.
//

import SwiftUI

/// One structural (non-text) operation on the unified undo timeline (see
/// docs/architecture/unified-undo.md's unified-timeline-concept section).
struct StructuralEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case restoreProject
        case restoreSectionReplace
        case restoreSectionDuplicate
        case sectionDelete
        case sectionDuplicate
        /// Sidebar drag-reorder (single-section or subtree), added Phase 7 -- promoted
        /// from a timeline-wiping barrier to a sixth tracked structural op. Title "Reorder
        /// Sections" (unused in the actual menu; kept for parity/diagnostics
        /// with the other five, matching their plain-noun-phrase convention).
        case sectionReorder
        /// Document Note delete (t-c683aa25, UX contract §3/D3) -- a seventh tracked kind,
        /// but NOT a snapshot-based op like the other six: a Document Note is a DB row only
        /// (`charOffset == -1`), invisible to `SnapshotService.restoreEntireProject` and to
        /// document equality alike, so its inverse is the deleted row itself (`payload`
        /// below), not a snapshot id. See docs/architecture/unified-undo.md's "Tracked
        /// entries for DB-only mutations" subsection for the full reasoning and
        /// `StructuralUndoController.performDocumentNoteDelete`/`performDocumentNoteUndo`/
        /// `performDocumentNoteRedo` for the bespoke sequence (deliberately NOT
        /// `performStructuralOp`).
        case documentNoteDelete
    }

    /// Verbatim inverse material for a `.documentNoteDelete` entry -- the deleted row itself,
    /// re-inserted whole on undo (same id/type/text/isCompleted/createdAt) rather than
    /// restored from a snapshot. `nil` for the six snapshot-based kinds.
    enum Payload: Equatable {
        case documentNote(Annotation)
    }

    let id: UUID
    let kind: Kind
    let title: String

    /// An editor-first section delete (t-94369a83 Phase 4b slice 2a) is recorded the moment the editor removed the section,
    /// before the database job that writes the Version History copy has run, so `undoSnapshotId` is nil and the snapshot id
    /// lives on the controller's `SectionDeleteSlotStore` slot for this entry's id. A section delete the old way (Markdown
    /// mode, zoomed, no writer, the UI-test legacy flag) carries its snapshot id here as before and has no slot. (The dedicated
    /// `isEditorFirstDelete` property that said so lost its last production caller when `isEditorFirst` took over, fix round F1,
    /// review B10.)
    ///
    /// An editor-first Duplicate Section (t-18b7fa48 Phase 4b slice 3) has the same shape as an editor-first delete: recorded the
    /// moment the editor inserted the copy, with `undoSnapshotId` nil, the snapshot its background job wrote kept on the controller's
    /// slot, the undo's payload in the controller's holder. `isEditorFirst` is true for both, and is what every place that treats such
    /// an entry specially (the quick undo and redo, the slow undo's snapshot lookup, the eviction and replace rules below) asks. A
    /// duplicate the old way (zoomed, no writer, the UI-test legacy flag, and Markdown mode when the kill switch is off or the page
    /// refused the click) carries its snapshot id here as before.
    ///
    /// A Version History restore of the WHOLE project (t-18b7fa48 Phase 4b slice 2, round 2d-i) is the third kind: recorded the moment
    /// the editor replaced its document, snapshot id nil here, the snapshot its job wrote on the slot, the quick undo's payload in the
    /// holder. The two section restores (replace a section, restore as duplicate; round 2d-ii) are the fourth and fifth.
    ///
    /// An editor-first drag-reorder (t-0b70d1e9) is the sixth: recorded the moment the editor moved the section(s), snapshot id nil here,
    /// the snapshot its job wrote on the slot. It has NO quick undo (nothing to reinsert; `quickPathPossible` refuses the kind), so
    /// it takes the slow undo and redo from the slot's snapshot, like a duplicate or restore after a reorder does today.
    var isEditorFirst: Bool {
        (kind == .sectionDelete || kind == .sectionDuplicate || kind == .sectionReorder || isVersionRestore) && undoSnapshotId == nil
    }

    /// One of the three Version History restores (whatever path recorded it).
    var isVersionRestore: Bool {
        kind == .restoreProject || kind == .restoreSectionReplace || kind == .restoreSectionDuplicate
    }

    /// Snapshot to restore FROM when this entry is undone (the pre-op state). Optional: `nil`
    /// for `.documentNoteDelete`, whose inverse is `payload` (the deleted row) instead of a
    /// snapshot -- approved as trivial/contained since every existing call site already
    /// passes a concrete `String` (Optional-promotion), see B2 in the approved plan.
    let undoSnapshotId: String?
    /// Snapshot to restore FROM when this entry is redone (the post-op state), captured at
    /// undo time (see docs/architecture/unified-undo.md's audited-sequences section) -- nil
    /// until this entry has actually been undone once.
    /// `var` because `attachRedoSnapshot(opId:redoSnapshotId:)` below writes it in place once
    /// `StructuralUndoController`'s audited undo sequence captures the redo snapshot.
    var redoSnapshotId: String?
    let createdAt: Date
    /// Verbatim inverse material for `.documentNoteDelete` (the deleted `Annotation` row).
    /// `nil` for the six snapshot-based kinds.
    let payload: Payload?

    init(
        id: UUID = UUID(),
        kind: Kind,
        title: String,
        undoSnapshotId: String? = nil,
        redoSnapshotId: String? = nil,
        createdAt: Date = Date(),
        payload: Payload? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.undoSnapshotId = undoSnapshotId
        self.redoSnapshotId = redoSnapshotId
        self.createdAt = createdAt
        self.payload = payload
    }
}

/// Native timeline of structural operations (see docs/architecture/unified-undo.md's
/// unified-timeline-concept section). Per-project lifetime, in-memory only -- no persistence
/// across relaunch, matching editor-history lifetime (see the doc's "what this system
/// deliberately does not do" section).
///
/// `StructuralUndoController` calls `record()`, `performUndo()`, and `performRedo()` for all
/// six structural operations; the view layer calls `invalidateAll()` at every barrier event.
@MainActor
@Observable
final class UnifiedUndoService {
    /// Cap of 50 entries (see docs/architecture/unified-undo.md's unified-timeline-concept
    /// section). UI-test-only override (Phase D):
    /// `TestMode.undoEvictionCapOverride` lets a permanent e2e test exercise real eviction in a
    /// handful of operations instead of 51 -- see
    /// `UnifiedUndoE2ETests.testEvictionCapEvictsOldestEntryAndStaysConsistent`. Computed (not a
    /// stored `let`) so it reads the environment at call time; every existing caller --
    /// including `UnifiedUndoServiceTests`, which asserts exact eviction boundaries at the real
    /// value -- is unaffected in the normal case, since the override is `nil` unless a UI test
    /// explicitly launches with `FF_UNDO_EVICTION_CAP` set.
    static var capacity: Int {
        TestMode.undoEvictionCapOverride ?? 50
    }

    private(set) var undoStack: [StructuralEntry] = []
    private(set) var redoStack: [StructuralEntry] = []

    /// Timeline invalidation counter (MF-2, Phase 5 review round). Bumped by every barrier
    /// that can invalidate the timeline WHILE a `StructuralUndoController` audited sequence
    /// (`performStructuralOp`/`performUndo`/`performRedo`) is mid-flight -- `invalidateAll`
    /// and `invalidateRedoBranch` below -- deliberately independent of `undoStack`/
    /// `redoStack`'s own contents, so a sequence that captured this value at the start of its
    /// run can tell "the timeline was invalidated out from under me" apart from "the stack is
    /// just legitimately empty/different" even in the edge case where a barrier fires and the
    /// stacks end up looking the same as before (e.g. both already empty). The two new Phase 5
    /// barriers (project switch, mode switch) are deliberately NOT gated on
    /// `StructuralUndoController.isPerforming` -- skipping a barrier while an op is in flight
    /// would leave the OLD context's entries live against a NEW context, which is worse -- so
    /// this counter is what lets the in-flight sequence itself notice and abort instead,
    /// rather than blindly recording its own entry into a timeline that's no longer "its"
    /// timeline (see `StructuralUndoController.performStructuralOp`'s epoch check).
    private(set) var generation: Int = 0

    /// Set by ContentView (Phase 5, `ContentView.swift`'s `.task` block right after
    /// `structuralUndoController.configure(...)`) to actually clear the active editor's JS
    /// history for ONE evicted entry AND remove that entry from the undo-coordinator's
    /// registry (`window.FinalFinal.clearStructuralUndoState(opId)`; see
    /// docs/architecture/unified-undo.md's Eviction section, "mini-barrier"). Takes the
    /// evicted entry's id (MF-1, Phase 5 review round): the JS-side
    /// target used to be a whole-registry clear (`clearStructuralUndoRegistry`/`clearRegistry`),
    /// but `record()` below runs as the LAST step of `performStructuralOp` -- AFTER that same
    /// op's own registry entry has already been created and finalized -- so a whole-registry
    /// clear on eviction was wiping the current op's own just-recorded entry too, breaking
    /// structural undo/redo the moment the stack crossed capacity (op #51+). Scoped to the one
    /// evicted opId instead. A closure rather than a stored WKWebView reference -- this service
    /// has no business knowing about WebViews; ContentView/StructuralUndoController own those.
    /// The capturing closure holds `[weak controller]` (`StructuralUndoController`, not
    /// `self`/ContentView) -- `UnifiedUndoService` is a long-lived `@State` on ContentView, so a
    /// strong capture back into view-layer state here would be a retain cycle.
    var clearEditorHistories: ((UUID) -> Void)?

    /// Set alongside `clearEditorHistories` -- the lighter barrier-only counterpart
    /// (`window.FinalFinal.clearStructuralUndoRegistry()`): clears the JS registry/descriptor
    /// WITHOUT touching the editor's own text-undo history. Used by `invalidateAll()` below --
    /// a barrier (zoom, project/mode switch, hierarchy enforcement, section-metadata edits,
    /// inline annotation edits, ...) must not wipe legitimate in-flight text-undo steps, only
    /// the now-invalid structural checkpoints. Correctness was already backstopped without
    /// this (a stale opId request gets `.fallback` -- see docs/architecture/unified-undo.md's
    /// routing section); this closes the per-session `EditorState` leak (every checkpoint
    /// retains a full ProseMirror/CM doc) and lets the JS-side fast path skip a doomed
    /// equality check once cleared.
    var clearStructuralRegistry: (() -> Void)?

    /// Set alongside `clearStructuralRegistry` for a user zoom-out's carry (`carryAcrossZoomOut`): clears the active editor's JS registry
    /// EXCEPT the named entries (`window.FinalFinal.clearStructuralUndoRegistry([ids])`) and resets its descriptor, so a Cmd-Z pressed
    /// while the zoom out is under way is a plain text undo (as it was when the zoom out wiped the timeline); `ContentView.settleZoomOutCarry`
    /// pushes the descriptor again once the page's swap has re-anchored the kept entries. Like that closure it leaves the text history alone.
    var pruneStructuralRegistry: (([UUID]) -> Void)?

    /// Set by `StructuralUndoController.configure`: called with the id of an editor-first section delete's entry whenever the
    /// timeline permanently discards it (eviction, a fresh op abandoning the redo branch, `invalidateAll`), so its slot is removed
    /// (which unpins the slot's snapshot) and its job record forgotten. Nothing else here knows the slot exists: the entry itself
    /// carries no snapshot id (plan D2.2(f), addendum A17/A18).
    var discardEditorFirstEntry: ((UUID) -> Void)?

    /// Record a completed structural operation. Clears the redo stack (a fresh operation
    /// invalidates any previously-undone-then-abandoned redo path) and evicts the oldest
    /// undo entry once the cap is exceeded.
    ///
    /// Eviction is a MINI-BARRIER (see docs/architecture/unified-undo.md's Eviction
    /// section): it also clears both editors' JS histories via `clearEditorHistories`.
    /// Skipping that would leave pre-boundary text steps reachable past a boundary the
    /// timeline no longer guards against -- reopening the laundering (H1) and rebase-collapse
    /// (H2) hazards. Wired for real in Phase 5: every discarded entry's undo/redo-point
    /// snapshot ids are also unpinned (`SnapshotService`'s in-memory pin set -- see the doc's
    /// Snapshot pin/prune interplay section), so they rejoin the normal auto-backup
    /// population and prune on the usual Time-Machine schedule.
    func record(_ entry: StructuralEntry) {
        // A fresh op abandons any previously-undone redo path -- unpin every discarded
        // entry's snapshots before the stack itself is cleared.
        for discarded in redoStack { unpinSnapshots(of: discarded) }
        undoStack.append(entry)
        redoStack.removeAll()
        if undoStack.count > Self.capacity {
            let evicted = undoStack.removeFirst()
            unpinSnapshots(of: evicted)
            DebugLog.log(.undo, "[UnifiedUndoService] evicted oldest entry at capacity \(Self.capacity) -- clearing editor history for \(evicted.id)")
            clearEditorHistories?(evicted.id)
        }
    }

    /// Unpins both of an entry's snapshot ids (see docs/architecture/unified-undo.md's
    /// Snapshot pin/prune interplay section) -- shared by
    /// every path that permanently discards a `StructuralEntry` (eviction, a fresh op
    /// abandoning the redo branch, `invalidateAll`, `replaceTopOfUndoStack`'s stale undo
    /// snapshot). See `SnapshotService.pinUndoPointSnapshot`'s doc comment for why this is an
    /// in-memory set rather than a DB column.
    private func unpinSnapshots(of entry: StructuralEntry) {
        // `.documentNoteDelete` entries carry no snapshot id (nil) -- nothing to unpin for
        // them; their inverse lives in `payload`, unaffected by snapshot pin/prune.
        if let undoSnapshotId = entry.undoSnapshotId {
            SnapshotService.unpinUndoPointSnapshot(undoSnapshotId)
        }
        if let redoSnapshotId = entry.redoSnapshotId {
            SnapshotService.unpinUndoPointSnapshot(redoSnapshotId)
        }
        if entry.isEditorFirst { discardEditorFirstEntry?(entry.id) }
    }

    enum UndoOutcome: Equatable {
        /// `opId` matched the top of the stack; it has moved to the opposite stack.
        /// Bookkeeping only -- Phase 3+ wraps this with the actual snapshot restore /
        /// checkpoint swap (see docs/architecture/unified-undo.md's audited-sequences
        /// section).
        case performed(StructuralEntry)
        /// `opId` did not match the top of the stack (or the stack was empty) -- the JS
        /// side must reply "fall back" and perform the text undo/redo it suppressed
        /// (see docs/architecture/unified-undo.md's routing section).
        case mismatch
    }

    /// Move the top undo entry to the redo stack, if `opId` matches it.
    func performUndo(opId: UUID) -> UndoOutcome {
        guard let top = undoStack.last, top.id == opId else { return .mismatch }
        undoStack.removeLast()
        redoStack.append(top)
        return .performed(top)
    }

    /// Mirror of `performUndo` for the redo stack.
    func performRedo(opId: UUID) -> UndoOutcome {
        guard let top = redoStack.last, top.id == opId else { return .mismatch }
        redoStack.removeLast()
        undoStack.append(top)
        return .performed(top)
    }

    /// Attaches a freshly-captured redo snapshot id to the entry now on top of the redo
    /// stack (Phase 3 -- see docs/architecture/unified-undo.md's audited-sequences section --
    /// called right after `performUndo` moves the entry there). No-op if the top entry's id
    /// doesn't match `opId` (defense in depth
    /// against a barrier racing the caller between `performUndo` and this call).
    func attachRedoSnapshot(opId: UUID, redoSnapshotId: String) {
        guard var top = redoStack.last, top.id == opId else { return }
        top.redoSnapshotId = redoSnapshotId
        redoStack[redoStack.count - 1] = top
    }

    /// Replaces the entry now on top of the undo stack with a version carrying a
    /// freshly-captured undo snapshot id and no redo snapshot (Phase 3 -- see
    /// docs/architecture/unified-undo.md's audited-sequences section -- called
    /// right after `performRedo` moves the entry there; that entry hasn't been undone again
    /// yet, so its previous `redoSnapshotId` no longer applies). No-op if the top entry's id
    /// doesn't match `opId`.
    func replaceTopOfUndoStack(opId: UUID, freshUndoSnapshotId: String) {
        guard let top = undoStack.last, top.id == opId else { return }
        // An editor-first section delete (t-94369a83 Phase 4b slice 2a, addendum A18) is exempt: its undo snapshot id lives on the
        // controller's slot, not on the entry, and the caller writes `freshUndoSnapshotId` there (which unpins the id it
        // replaces). What this call still does for it is drop the consumed redo snapshot, as it does for every entry.
        if top.isEditorFirst {
            if let redoSnapshotId = top.redoSnapshotId { SnapshotService.unpinUndoPointSnapshot(redoSnapshotId) }
            undoStack[undoStack.count - 1] = StructuralEntry(
                id: top.id, kind: top.kind, title: top.title,
                undoSnapshotId: nil, redoSnapshotId: nil, createdAt: top.createdAt
            )
            return
        }
        // The old undoSnapshotId and redoSnapshotId are both being discarded here (the fresh
        // entry starts with `redoSnapshotId: nil`) -- unpin them so they rejoin the normal
        // auto-backup population instead of leaking a permanent pin.
        unpinSnapshots(of: top)
        undoStack[undoStack.count - 1] = StructuralEntry(
            id: top.id, kind: top.kind, title: top.title,
            undoSnapshotId: freshUndoSnapshotId, redoSnapshotId: nil, createdAt: top.createdAt
        )
    }

    /// Removes one entry from whichever stack holds it, unpinning its snapshots (and, for an editor-first section delete, dropping
    /// its slot through `discardEditorFirstEntry`). Two callers: when an editor-first section delete's background job did not apply
    /// (t-94369a83 Phase 4b slice 2a, plan D6: the entry promises an undo of a delete that never reached the database), and
    /// `ContentView.settleZoomOutCarry`, for a kept entry the page did not carry across a zoom out (typing since the drag, a zoom out that
    /// took the legacy or catch-up road). Unlike `invalidateAll` it keeps every other entry, and it does not bump `generation`, so a
    /// sequence running right now is not made to fail.
    func removeEntry(opId: UUID) {
        if let index = undoStack.firstIndex(where: { $0.id == opId }) {
            unpinSnapshots(of: undoStack.remove(at: index))
        }
        if let index = redoStack.firstIndex(where: { $0.id == opId }) {
            unpinSnapshots(of: redoStack.remove(at: index))
        }
    }

    /// Redo-branch barrier (see docs/architecture/unified-undo.md's registry/descriptor
    /// bridge protocol section, `historyEdited`): a genuine new text edit landed in the live
    /// editor while
    /// a structural redo entry still exists. Clears ONLY the redo stack -- the undo stack is
    /// left untouched -- exactly mirroring how `record()` (above) clears the redo stack, not
    /// the undo stack, when a fresh structural op is recorded. Without this, a structural undo
    /// followed by a genuine new text edit (then an undo of THAT edit) can land the live
    /// document back at byte-equality with a now-stale redo entry's `preOpDoc`, letting the
    /// abandoned structural redo fire again instead of correctly falling back to a plain text
    /// redo (confirmed live: a redo producing a word count matching an old, already-superseded
    /// entry's snapshot).
    func invalidateRedoBranch(reason: String) {
        guard !redoStack.isEmpty else { return }
        DebugLog.log(.undo, "[UnifiedUndoService] invalidateRedoBranch: \(reason) (redo=\(redoStack.count))")
        // MF-3 (Phase 5 review round): every other stack-discard path in this file unpins
        // before clearing -- this one didn't, leaking every abandoned redo entry's snapshot
        // ids as a permanent pin.
        for entry in redoStack { unpinSnapshots(of: entry) }
        redoStack.removeAll()
        generation += 1
    }

    /// What a USER zoom-out does to the timeline instead of wiping it (docs/architecture/unified-undo.md, "Undo across a zoom"): keeps the
    /// entry on top of the undo stack and the entry on top of the redo stack, unpins and drops every other, bumps `generation` (a sequence
    /// that was in flight sees the timeline change, as after `invalidateAll`) and tells the page to prune its registry to the two ids. The
    /// two entries still describe the ZOOMED document: the zoom-out's own page swap re-anchors them to the whole book and the caller then
    /// calls `removeEntry` for any the page did not carry. Only the entries on top are kept because an older one is not reachable by
    /// Cmd-Z until the newer ones are undone, and every one of them was made while zoomed (a zoom IN is still a wipe). Returns the ids kept.
    ///
    /// `zoomedSectionId` is the editor's own, read at the moment the zoom-out press actually runs. A second Exit Zoom press held behind the
    /// first runs on an editor that is already out of the zoom: with no zoomed section this returns nil and changes nothing at all (no
    /// stack, no registry, no `generation`), so a second press can never take the entries the first one carried. The guard lives here, in
    /// the one function production calls, so the unit test that pins it hits the real thing.
    @discardableResult
    func carryAcrossZoomOut(reason: String, zoomedSectionId: String?) -> (undo: UUID?, redo: UUID?)? {
        guard zoomedSectionId != nil else { return nil }
        generation += 1
        let keptUndo = undoStack.last
        let keptRedo = redoStack.last
        if undoStack.count > 1 || redoStack.count > 1 {
            DebugLog.log(
                .undo,
                "[UnifiedUndoService] carryAcrossZoomOut: \(reason) (undo=\(undoStack.count) redo=\(redoStack.count)) -- keeping the top of each"
            )
        }
        for entry in undoStack.dropLast() { unpinSnapshots(of: entry) }
        for entry in redoStack.dropLast() { unpinSnapshots(of: entry) }
        undoStack = keptUndo.map { [$0] } ?? []
        redoStack = keptRedo.map { [$0] } ?? []
        pruneStructuralRegistry?([keptUndo?.id, keptRedo?.id].compactMap { $0 })
        return (keptUndo?.id, keptRedo?.id)
    }

    /// Barrier: wipes the timeline (see docs/architecture/unified-undo.md's Barriers
    /// section). Does NOT clear the editor's own text-undo history -- every real barrier call
    /// site (project switch, mode switch, zoom, hierarchy enforcement, section metadata edit,
    /// inline annotation ops) already has its own existing mechanism for that where needed
    /// (e.g. `resetForProjectSwitch()`'s history clear), and a barrier must not wipe
    /// legitimate in-flight text-undo steps that have nothing to do with the invalidated
    /// structural timeline. It DOES (Phase 5) unpin every discarded entry's snapshot ids and
    /// clear the JS registry/descriptor via `clearStructuralRegistry` -- see that closure's
    /// doc comment.
    func invalidateAll(reason: String) {
        // MF-5 (Phase 5 review round): the generation bump and the JS registry clear both run
        // UNCONDITIONALLY, before the empty-stack early return below -- moved here from after
        // it. `StructuralUndoController`'s in-flight epoch check (MF-2) depends on every
        // `invalidateAll` call bumping `generation`, including one that lands while both
        // stacks happen to already be empty (e.g. a project-switch barrier firing against a
        // freshly-opened project with nothing recorded yet) -- an early return that skipped
        // the bump would let a stale in-flight sequence's epoch check pass by coincidence. The
        // registry clear has the same orphan-entry hazard on its own: `beginStructuralOp` can
        // insert a JS-side registry entry (and the descriptor can point at it) before this
        // barrier fires and the Swift-side stacks are still empty at that exact moment -- an
        // early return used to strand that JS-side entry forever, un-clearable by anything
        // else. The unpin loops and stack clears below are still skipped when both stacks are
        // genuinely empty -- nothing to unpin or clear there.
        generation += 1
        clearStructuralRegistry?()
        guard !undoStack.isEmpty || !redoStack.isEmpty else { return }
        DebugLog.log(.undo, "[UnifiedUndoService] invalidateAll: \(reason) (undo=\(undoStack.count) redo=\(redoStack.count))")
        for entry in undoStack { unpinSnapshots(of: entry) }
        for entry in redoStack { unpinSnapshots(of: entry) }
        undoStack.removeAll()
        redoStack.removeAll()
    }
}

// MARK: - FocusedValue (menu enablement -- ViewCommands.swift:9 convention)

private struct UnifiedUndoServiceFocusedKey: FocusedValueKey {
    typealias Value = UnifiedUndoService
}

extension FocusedValues {
    var unifiedUndoService: UnifiedUndoService? {
        get { self[UnifiedUndoServiceFocusedKey.self] }
        set { self[UnifiedUndoServiceFocusedKey.self] = newValue }
    }
}
