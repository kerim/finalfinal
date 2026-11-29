// api-zoom-notes.ts -- round 4c (break-zoom-notes, t-d75f855f; fb4c-diag-E1.md item B, fb4b-verdict.md second follow-up ruling).
//
// Cmd-Shift-N while zoomed in Rich Text (`ContentView.handleZoomedFootnoteInsertion`) rebuilds the zoom's mini-Notes from the database's
// definitions. It used to assign the read's body plus the new mini-Notes to Swift's copy, and `MilkdownEditor.updateNSView` then replaced
// the WHOLE page with that text (`setContent`): every key typed after the read left the screen and the caret jumped. Now only the tail
// changes: the zoom-notes marker and everything after it are replaced, in ONE transaction on the live state, with the nodes parsed from
// the new mini-Notes Markdown. The body (and the caret in it) is not touched, and the whole-write read's mapping
// (`noteTransactionForWholeWriteRead`) is carried through the transaction like any other edit, so the flagged id push still re-tags.
//
// The tail never carries block ids in zoom mode (block-id-plugin.ts `zoomNotesBoundary`): its nodes are not in any snapshot, so the
// change reports nothing to Swift as a block. Swift takes the tail into its copy from the page's own content report, or from one page
// read once the insertion is over (`EditorViewState.adoptLiveEditorText`).

import { editorViewCtx, parserCtx } from '@milkdown/kit/core';
import type { Node as ProsemirrorNode } from '@milkdown/kit/prose/model';
import { zoomNotesBoundary } from './block-id-plugin';
import { getEditorInstance } from './editor-state';

/** The top-level nodes of `doc` from its zoom-notes marker on, or null when it has none. */
function tailNodes(doc: ProsemirrorNode): ProsemirrorNode[] | null {
  const nodes: ProsemirrorNode[] = [];
  let seen = false;
  doc.forEach((node) => {
    if (node.type.name === 'zoom_notes_marker') seen = true;
    if (seen) nodes.push(node);
  });
  return seen ? nodes : null;
}

/**
 * Replaces the page's mini-Notes tail (the zoom-notes marker and everything after it; the end of the document when there is no marker
 * yet) with the tail parsed from `markdown`, which must hold the marker (`<!-- ::zoom-notes:: -->`). One transaction, kept out of the
 * editor's undo history (it is the app's rebuild, not the user's edit). Returns false, and changes nothing, when there is no editor,
 * the Markdown does not parse, or it holds no marker.
 */
export function replaceZoomNotesTail(markdown: string): boolean {
  const editorInstance = getEditorInstance();
  if (!editorInstance) return false;
  const view = editorInstance.ctx.get(editorViewCtx);
  let parsed: ProsemirrorNode | null = null;
  try {
    parsed = editorInstance.ctx.get(parserCtx)(markdown) ?? null;
  } catch {
    parsed = null;
  }
  const tail = parsed ? tailNodes(parsed) : null;
  if (!tail) return false;
  const { doc } = view.state;
  const boundary = zoomNotesBoundary(doc);
  const from = boundary === Number.POSITIVE_INFINITY ? doc.content.size : boundary;
  const tr = view.state.tr.replaceWith(from, doc.content.size, tail);
  view.dispatch(tr.setMeta('addToHistory', false));
  return true;
}
