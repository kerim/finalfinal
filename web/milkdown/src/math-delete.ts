// Equation-deletion transaction builder, for the math edit popup's "Delete Equation" button (t-75cd39df).
//
// Same convention as citation-delete.ts and annotation-delete.ts: one atomic transaction (so the editor's own undo brings the equation back
// in one step, UX contract §3 tier 1), and an inline equation with a space on both sides takes one of the two spaces with it instead of
// leaving a doubled space. A display equation that is its parent's only block (the document's only block, the only block of a quote or a
// list item) is replaced by an empty paragraph: deleting it would leave ProseMirror to refill the empty container with the first block type
// it can create, which in this editor is a section break.
import type { EditorState, Transaction } from '@milkdown/kit/prose/state';
import { TextSelection } from '@milkdown/kit/prose/state';

export const MATH_INLINE_NODE_NAME = 'math_inline';
export const MATH_DISPLAY_NODE_NAME = 'math_display';

function isWhitespace(ch: string | undefined): ch is string {
  return !!ch && /\s/.test(ch);
}

/**
 * Build a transaction that deletes the equation (inline or display) at `pos`. Returns null if there is no equation at `pos` (the position
 * went stale between when it was captured and when this is called).
 */
export function buildMathDeleteTransaction(state: EditorState, pos: number): Transaction | null {
  const node = state.doc.nodeAt(pos);
  if (!node) return null;

  const from = pos;
  const to = pos + node.nodeSize;

  if (node.type.name === MATH_DISPLAY_NODE_NAME) {
    const onlyBlock = state.doc.resolve(from).parent.childCount === 1;
    if (onlyBlock) {
      const tr = state.tr.replaceWith(from, to, state.schema.nodes.paragraph.create());
      return tr.setSelection(TextSelection.create(tr.doc, from + 1));
    }
    const tr = state.tr.delete(from, to);
    return tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(from, tr.doc.content.size))));
  }

  if (node.type.name !== MATH_INLINE_NODE_NAME) return null;

  const before = state.doc.resolve(from).nodeBefore;
  const after = state.doc.resolve(to).nodeAfter;
  const beforeChar = before?.isText ? before.text?.slice(-1) : undefined;
  const afterChar = after?.isText ? after.text?.slice(0, 1) : undefined;
  const hasDuplicateSpace = isWhitespace(beforeChar) && isWhitespace(afterChar);

  const tr = state.tr.delete(from, hasDuplicateSpace ? to + 1 : to);
  return tr.setSelection(TextSelection.near(tr.doc.resolve(from)));
}
