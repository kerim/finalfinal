// A click in the blank space below the text puts the caret at the end of the document (t-b2b2f192).
//
// `#editor` is at least as tall as the window (styles.css, `min-height: 100%`) but `.milkdown` and `.ProseMirror` are only as tall as
// their content, so in a short document (a brand-new empty one above all) a click below the last line lands on `#editor` or `.milkdown`.
// Neither is editable: the click focused nothing and the typing that followed went nowhere. CodeMirror has no such gap (its content
// stretches to the editor's full height), so only this editor needs the fix.
//
// The click is only taken when it is a plain primary-button click on the blank wrapper itself, at or below the bottom of the text, and
// nothing is selected. It acts on the `click`, never on the `mousedown`: the press is left to the browser, so a drag-select that starts
// in the blank space below the text and runs up over the text still selects it (a drag that ends over the text puts its click above the
// bottom of the text, and one that selected anything leaves a non-collapsed selection, so neither is taken). A click on text, a link, an
// image, a footnote or a popup has a target inside `.ProseMirror` (or inside the popup) and never reaches this.

import { Selection, TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { BIBLIOGRAPHY_END_NODE_NAME } from './bibliography-end-marker-plugin';

export function installBlankAreaClick(root: HTMLElement, getView: () => EditorView | null): void {
  root.addEventListener('click', (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;

    // Only the blank wrappers themselves: never anything inside `.ProseMirror`, a popup, or any other element.
    const target = event.target as Element | null;
    if (!target || !(target === root || target.classList?.contains('milkdown'))) return;

    const view = getView();
    if (!view) return;
    // Only below the text: the padding above the first line and the side margins keep their old behaviour.
    if (event.clientY < view.dom.getBoundingClientRect().bottom) return;

    // A drag that selected text is not a click in the blank space: leave the selection alone.
    const selection = root.ownerDocument.defaultView?.getSelection();
    if (selection && !selection.isCollapsed) return;

    placeCaretAtEnd(view);
    view.focus();
  });
}

/**
 * The caret at the very end of the document, as a text caret. When the last block is an object (a figure, a display equation, a section
 * break) the end of the document is the object itself, and a selected object is replaced by the next key; so an empty paragraph is added
 * after it, in the same one transaction (one undo step), and the caret goes there. The generated Bibliography's end marker is treated the
 * same way: the end of the document would be the last reference entry, whose text the next rebuild regenerates, so typing there is lost;
 * the new paragraph goes AFTER the marker, where Enter at the end of the last entry puts it too. A document that already ends in text gets
 * no extra block.
 */
function placeCaretAtEnd(view: EditorView): void {
  const { state } = view;
  const end = Selection.atEnd(state.doc);
  if (end instanceof TextSelection && state.doc.lastChild?.type.name !== BIBLIOGRAPHY_END_NODE_NAME) {
    view.dispatch(state.tr.setSelection(end).scrollIntoView());
    return;
  }
  const paragraph = state.schema.nodes.paragraph.create();
  const tr = state.tr.insert(state.doc.content.size, paragraph);
  view.dispatch(tr.setSelection(TextSelection.create(tr.doc, tr.doc.content.size - 1)).scrollIntoView());
}
