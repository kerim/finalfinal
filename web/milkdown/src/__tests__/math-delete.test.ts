// @vitest-environment jsdom
// t-7536ea39 companion t-75cd39df: an equation can be deleted from its edit popup.
//
// Clicking a rendered equation (inline `$x^2$` or display `$$...$$`) opens one shared popup (math-edit-popup.ts). It used to offer no way to
// remove the equation (the equation dialog only inserts). The popup now has a "Delete Equation" button, like the citation and annotation
// popups: one transaction, no confirmation, undone by the editor's own undo (UX contract §3, tier 1). It works from the keyboard as well
// (Tab from the field to the button, then Enter or Space), and focus leaving the popup from either control commits and closes it.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { history } from '@milkdown/kit/plugin/history';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { undo } from '@milkdown/kit/prose/history';
import type { Node } from '@milkdown/kit/prose/model';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { buildMathDeleteTransaction } from '../math-delete';
import { cancelMathEdit, isMathEditPopupOpen, showMathEditPopup } from '../math-edit-popup';
import { mathPlugin } from '../math-plugin';
import { sectionBreakPlugin } from '../section-break-plugin';

const DOCUMENT = 'Before $x^2$ after.\n\n$$\na+b\n$$\n\nEnd.';

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

describe('Delete Equation in the math edit popup', () => {
  let editor: Editor | null = null;
  let host: HTMLElement | null = null;

  afterEach(async () => {
    cancelMathEdit();
    if (editor) {
      await editor.destroy();
      editor = null;
    }
    host?.remove();
    host = null;
  });

  async function makeEditor(markdown: string): Promise<EditorView> {
    host = document.createElement('div');
    document.body.appendChild(host);
    editor = await Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, host as HTMLElement);
        ctx.set(defaultValueCtx, markdown);
      })
      // As in production (main.ts): the section break plugin comes BEFORE commonmark, which makes section_break the first block type
      // ProseMirror can create, so an emptied container is refilled with a section break, not a paragraph.
      .use(sectionBreakPlugin)
      .use(commonmark)
      .use(mathPlugin)
      .use(history)
      .create();
    const view = editor.ctx.get(editorViewCtx);
    view.coordsAtPos = () => ({ left: 0, right: 0, top: 10, bottom: 20 });
    return view;
  }

  /** The position and node of the first equation of the given type. */
  function findMath(view: EditorView, typeName: 'math_inline' | 'math_display'): { pos: number; node: Node } {
    let found: { pos: number; node: Node } | null = null;
    view.state.doc.descendants((node, pos) => {
      if (!found && node.type.name === typeName) found = { pos, node };
      return true;
    });
    if (!found) throw new Error(`no ${typeName}`);
    return found;
  }

  function countOf(view: EditorView, typeName: string): number {
    let count = 0;
    view.state.doc.descendants((node) => {
      if (node.type.name === typeName) count++;
      return true;
    });
    return count;
  }

  const deleteButton = () => document.querySelector('.ff-math-delete-button') as HTMLButtonElement | null;
  const field = () => document.querySelector('.ff-math-edit-input') as HTMLTextAreaElement;

  function blur(element: HTMLElement, relatedTarget: Element | null): void {
    element.dispatchEvent(new FocusEvent('blur', { relatedTarget }));
  }

  const kinds = [
    { name: 'inline', typeName: 'math_inline' as const, display: false, latex: 'x^2' },
    { name: 'display', typeName: 'math_display' as const, display: true, latex: 'a+b' },
  ];

  for (const kind of kinds) {
    describe(`${kind.name} equation`, () => {
      it('the popup offers a Delete Equation button', async () => {
        const view = await makeEditor(DOCUMENT);
        const { pos } = findMath(view, kind.typeName);
        showMathEditPopup(pos, view, kind.latex, kind.display);
        const button = deleteButton();
        expect(button).not.toBeNull();
        expect(button?.textContent).toBe('Delete Equation');
        expect(isMathEditPopupOpen()).toBe(true);
      });

      it('clicking it removes the equation and closes the popup, and undo brings back exactly the original document', async () => {
        const view = await makeEditor(DOCUMENT);
        const original = view.state.doc;
        const { pos } = findMath(view, kind.typeName);
        showMathEditPopup(pos, view, kind.latex, kind.display);
        deleteButton()?.click();
        expect(countOf(view, kind.typeName)).toBe(0);
        expect(isMathEditPopupOpen()).toBe(false);
        // The other kind of equation is untouched.
        expect(countOf(view, kind.typeName === 'math_inline' ? 'math_display' : 'math_inline')).toBe(1);
        expect(undo(view.state, view.dispatch)).toBe(true);
        expect(view.state.doc.eq(original)).toBe(true);
      });

      it('is one undo step, with no confirmation in between', async () => {
        const view = await makeEditor(DOCUMENT);
        const original = view.state.doc;
        const { pos } = findMath(view, kind.typeName);
        showMathEditPopup(pos, view, kind.latex, kind.display);
        deleteButton()?.click();
        expect(countOf(view, kind.typeName)).toBe(0);
        undo(view.state, view.dispatch);
        // A second undo has nothing left to take back: the one step restored everything.
        expect(view.state.doc.eq(original)).toBe(true);
        expect(undo(view.state, view.dispatch)).toBe(false);
      });
    });
  }

  it('deleting an inline equation with a space on each side leaves one space, not two', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    deleteButton()?.click();
    expect(view.state.doc.firstChild?.textContent).toBe('Before after.');
  });

  it('deleting the only equation of a document leaves one empty paragraph, never a section break', async () => {
    const view = await makeEditor('$$\na+b\n$$');
    const original = view.state.doc;
    const { pos } = findMath(view, 'math_display');
    showMathEditPopup(pos, view, 'a+b', true);
    deleteButton()?.click();
    expect(view.state.doc.childCount).toBe(1);
    expect(view.state.doc.firstChild?.type.name).toBe('paragraph');
    expect(view.state.doc.firstChild?.content.size).toBe(0);
    expect(undo(view.state, view.dispatch)).toBe(true);
    expect(view.state.doc.eq(original)).toBe(true);
  });

  // The empty-document guard (section-break-plugin.ts) also catches a whole-document replacement when the transaction is dispatched, so the
  // test above would pass without the builder's own paragraph. This one looks at the transaction the builder returns, before the guard.
  it('the delete transaction for the only equation of a document is itself a paragraph, not a document the editor must refill', async () => {
    const view = await makeEditor('$$\na+b\n$$');
    const { pos } = findMath(view, 'math_display');
    const tr = buildMathDeleteTransaction(view.state, pos);
    expect(tr).not.toBeNull();
    expect(tr?.doc.childCount).toBe(1);
    expect(tr?.doc.firstChild?.type.name).toBe('paragraph');
    expect(tr?.doc.firstChild?.content.size).toBe(0);
  });

  // Inside a quote nothing else stands guard: the empty-document guard (section-break-plugin.ts) only watches the document as a whole, so
  // for a display equation that is a quote's only block the replacement paragraph is the only thing between the user and a section break.
  it('deleting the only equation of a quote leaves one empty paragraph in the quote, never a section break', async () => {
    const view = await makeEditor('> $$\n> a+b\n> $$');
    const original = view.state.doc;
    expect(view.state.doc.firstChild?.type.name).toBe('blockquote');
    const { pos } = findMath(view, 'math_display');
    showMathEditPopup(pos, view, 'a+b', true);
    deleteButton()?.click();
    const quote = view.state.doc.firstChild;
    expect(quote?.type.name).toBe('blockquote');
    expect(quote?.childCount).toBe(1);
    expect(quote?.firstChild?.type.name).toBe('paragraph');
    expect(quote?.firstChild?.content.size).toBe(0);
    expect(countOf(view, 'section_break')).toBe(0);
    expect(undo(view.state, view.dispatch)).toBe(true);
    expect(view.state.doc.eq(original)).toBe(true);
  });

  it('after a delete the caret is where the equation was, so typing carries on there', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    deleteButton()?.click();
    expect(view.state.selection.empty).toBe(true);
    expect(view.state.selection.from).toBe(pos);
  });

  // The popup remembers WHICH equation it was opened on (its kind and its LaTeX). If the document changed under the open popup so that
  // something else now sits at that position, Delete Equation must not take that other thing out: it only closes the popup.
  describe('Delete Equation when the document changed under the open popup', () => {
    it('another equation of the same kind now sits at the position: nothing is deleted, the popup closes', async () => {
      const view = await makeEditor('Before $a$ and $b$ after.');
      const { pos } = findMath(view, 'math_inline');
      showMathEditPopup(pos, view, 'a', false);
      // The first equation and the text between the two go away (say, a rebuild of the page): the second equation now sits at `pos`.
      view.dispatch(view.state.tr.delete(pos, pos + 1 + ' and '.length));
      expect(view.state.doc.nodeAt(pos)?.type.name).toBe('math_inline');
      expect(view.state.doc.nodeAt(pos)?.attrs.latex).toBe('b');
      const before = view.state.doc;
      deleteButton()?.click();
      expect(view.state.doc.eq(before)).toBe(true);
      expect(countOf(view, 'math_inline')).toBe(1);
      expect(isMathEditPopupOpen()).toBe(false);
    });

    it('the equation at the position now has other LaTeX: nothing is deleted, the popup closes', async () => {
      const view = await makeEditor(DOCUMENT);
      const { pos } = findMath(view, 'math_display');
      showMathEditPopup(pos, view, 'a+b', true);
      view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, { latex: 'c+d' }));
      const before = view.state.doc;
      deleteButton()?.click();
      expect(view.state.doc.eq(before)).toBe(true);
      expect(countOf(view, 'math_display')).toBe(1);
      expect(isMathEditPopupOpen()).toBe(false);
    });

    it('an equation of the other kind now sits at the position: nothing is deleted, the popup closes', async () => {
      const view = await makeEditor('x$a$\n\nEnd.');
      const { pos } = findMath(view, 'math_inline');
      expect(pos).toBe(2);
      showMathEditPopup(pos, view, 'a', false);
      // The first paragraph ("x" and the inline equation) is swapped for an empty paragraph and a display equation with the same
      // LaTeX, which starts at the very position the inline equation had: same position, same LaTeX, other kind.
      const { schema } = view.state;
      const swapped = [schema.nodes.paragraph.create(), schema.nodes.math_display.create({ latex: 'a' })];
      view.dispatch(view.state.tr.replaceWith(0, 4, swapped));
      expect(view.state.doc.nodeAt(pos)?.type.name).toBe('math_display');
      expect(view.state.doc.nodeAt(pos)?.attrs.latex).toBe('a');
      const before = view.state.doc;
      deleteButton()?.click();
      expect(view.state.doc.eq(before)).toBe(true);
      expect(countOf(view, 'math_display')).toBe(1);
      expect(isMathEditPopupOpen()).toBe(false);
    });

    it('the same equation, unchanged, is still deleted', async () => {
      const view = await makeEditor(DOCUMENT);
      const { pos } = findMath(view, 'math_inline');
      showMathEditPopup(pos, view, 'x^2', false);
      // Text typed AFTER the equation does not move it: still the same equation at the same position.
      view.dispatch(view.state.tr.insertText('!', view.state.doc.firstChild!.nodeSize - 1));
      deleteButton()?.click();
      expect(countOf(view, 'math_inline')).toBe(0);
    });
  });

  it('keyboard: Tab from the field to the button keeps the popup open, and Enter or Space (a click) then removes the equation', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    const button = deleteButton() as HTMLButtonElement;
    blur(field(), button); // Tab: focus moves from the field to the button inside the popup
    await wait(200);
    expect(isMathEditPopupOpen()).toBe(true);
    expect(countOf(view, 'math_inline')).toBe(1);
    button.click(); // Enter or Space on a focused button is a click
    expect(countOf(view, 'math_inline')).toBe(0);
    expect(isMathEditPopupOpen()).toBe(false);
  });

  it('focus leaving the popup from the button commits the field and closes the popup', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    field().value = 'z^3';
    const button = deleteButton() as HTMLButtonElement;
    blur(field(), button); // Tab to the button
    await wait(200);
    expect(isMathEditPopupOpen()).toBe(true);
    blur(button, null); // then the user clicks back into the text
    await wait(200);
    expect(isMathEditPopupOpen()).toBe(false);
    expect(findMath(view, 'math_inline').node.attrs.latex).toBe('z^3');
  });

  it('focus moving from the button back to the field keeps the popup open', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    const button = deleteButton() as HTMLButtonElement;
    blur(button, field()); // Shift-Tab back to the field
    await wait(200);
    expect(isMathEditPopupOpen()).toBe(true);
  });

  it('focus leaving the popup from the field still commits and closes it', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    field().value = 'y^4';
    blur(field(), null);
    await wait(200);
    expect(isMathEditPopupOpen()).toBe(false);
    expect(findMath(view, 'math_inline').node.attrs.latex).toBe('y^4');
  });

  it('Escape in the field and on the button both cancel without changing the equation', async () => {
    const view = await makeEditor(DOCUMENT);
    const { pos } = findMath(view, 'math_inline');
    showMathEditPopup(pos, view, 'x^2', false);
    field().value = 'changed';
    field().dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
    expect(isMathEditPopupOpen()).toBe(false);
    expect(findMath(view, 'math_inline').node.attrs.latex).toBe('x^2');

    showMathEditPopup(pos, view, 'x^2', false);
    field().value = 'changed';
    (deleteButton() as HTMLButtonElement).dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })
    );
    expect(isMathEditPopupOpen()).toBe(false);
    expect(findMath(view, 'math_inline').node.attrs.latex).toBe('x^2');
    expect(countOf(view, 'math_inline')).toBe(1);
  });
});
