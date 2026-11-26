//
//  OutlineSidebar+DropRequest.swift
//  final final
//
//  What a drop in the Outline sidebar asks for (`SectionReorderRequest`), worked out from the drop position and the lists the sidebar
//  holds. Lifted out of `OutlineSidebar.handleDrop` / `handleDropAtEnd` as pure functions so a unit test can build the very request the
//  sidebar builds, from the filtered ("visible") list a zoom or a filter leaves.
//
//  t-8dc76a0b, round 4: the request names the section the dropped one goes AFTER (`targetSectionId`), and nil means "the start of the
//  document" to every consumer (`SectionReorderPlanner`: insertion index 0). The sidebar used to pass nil for a drop above the FIRST
//  VISIBLE card, which is the start of the document only when the visible list is the whole document. Zoomed into Chapter Two, the first
//  visible card is Chapter Two's own; a section dropped above it went to the very start of the book (above Chapter One), left the
//  zoomed chapter's editor and sidebar at once, and could not be undone after the zoom out (a user zoom out ends the undo timeline). The
//  same holds for a status or level filter that hides the sections in front of the first visible card.
//

import Foundation

extension OutlineSidebar {
    /// The request for a drop made on a card (`position` is `.insertBefore` or `.insertAfter` of the card at `index` of `visible`).
    ///
    /// - `visible`: the cards the sidebar shows, in the order it shows them (`filteredSections`): the index of `position` counts in it.
    /// - `all`: every section of the document (`editorState.sections`), used only to find what lies in front of the first visible card.
    ///
    /// A drop above a visible card is a drop after the visible card in front of it; for the first visible card it is a drop after the
    /// section in front of it in the DOCUMENT (nil only when that card really is the first section of the document). The children of
    /// a dragged subtree are never the answer (a subtree is not dropped after its own child); the dragged section itself may be (it is
    /// already there: the planner answers a no-op, as it does for a drop below the dragged card in a whole-document list).
    static func reorderRequest(
        for position: DropPosition, dropped: SectionTransfer, visible: [SectionViewModel], all: [SectionViewModel]
    ) -> SectionReorderRequest {
        let targetSectionId: String?
        let insertionIndex: Int   // only used to find the parent inside `visible`
        switch position {
        case .insertBefore(let index, _):
            // Insert BEFORE the card at index = insert AFTER the card in front of it.
            targetSectionId = index > 0 ? visible[index - 1].id : sectionIdBeforeFirstVisible(visible, dropped: dropped, all: all)
            insertionIndex = index
        case .insertAfter(let index, _):
            targetSectionId = visible[index].id
            insertionIndex = index + 1
        }
        return request(for: dropped, level: position.level, targetSectionId: targetSectionId, insertionIndex: insertionIndex, visible: visible)
    }

    /// The request for a drop below the last visible card: after that card (the end of the zoomed chapter when zoomed).
    static func reorderRequestAtEnd(for position: DropPosition, dropped: SectionTransfer, visible: [SectionViewModel]) -> SectionReorderRequest {
        request(for: dropped, level: position.level, targetSectionId: visible.last?.id, insertionIndex: visible.count, visible: visible)
    }

    /// The id of the section in front of `visible`'s first card in the whole document, skipping the dragged subtree's children.
    /// nil when nothing lies in front of it (it is the first section of the document, or `visible` is empty).
    static func sectionIdBeforeFirstVisible(
        _ visible: [SectionViewModel], dropped: SectionTransfer, all: [SectionViewModel]
    ) -> String? {
        guard let first = visible.first else { return nil }
        let inDocumentOrder = filterSections(all, statusFilter: nil, headerLevelFilter: nil, zoomedIds: nil)
        guard let firstIndex = inDocumentOrder.firstIndex(where: { $0.id == first.id }) else { return nil }
        let moving = Set(dropped.childIds)
        return inDocumentOrder[..<firstIndex].last { !moving.contains($0.id) }?.id
    }

    /// The parent for a section dropped at `level` at `insertionIndex` of `visible`: the nearest card in front of that point with a lower
    /// level (never the dragged section itself, to avoid a circular parent). nil for level 1 or when no such card is visible.
    static func parentId(forLevel level: Int, insertionIndex: Int, excludingId: String, in visible: [SectionViewModel]) -> String? {
        guard level > 1 else { return nil }
        for index in stride(from: insertionIndex - 1, through: 0, by: -1) {
            let section = visible[index]
            if section.id != excludingId && section.headerLevel < level { return section.id }
        }
        return nil
    }

    private static func request(
        for dropped: SectionTransfer, level: Int, targetSectionId: String?, insertionIndex: Int, visible: [SectionViewModel]
    ) -> SectionReorderRequest {
        SectionReorderRequest(
            sectionId: dropped.id,
            targetSectionId: targetSectionId,
            newLevel: level,
            newParentId: parentId(forLevel: level, insertionIndex: insertionIndex, excludingId: dropped.id, in: visible),
            isSubtreeDrag: dropped.isSubtreeDrag,
            childIds: dropped.childIds
        )
    }
}
