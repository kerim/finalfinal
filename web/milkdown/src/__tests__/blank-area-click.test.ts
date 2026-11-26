// @vitest-environment jsdom
// t-b2b2f192: in a brand-new empty document, clicking the blank space below the first line left no focus, so typing went nowhere.
//
// `#editor` is at least as tall as the window but `.milkdown` and `.ProseMirror` are only as tall as the text, so a click below the last
// line lands on `#editor` or `.milkdown`, neither of which is editable. `installBlankAreaClick` (blank-area-click.ts) turns such a click
// into "caret at the end of the document, editor focused". It must never leave a whole-object selection (the next key would replace the
// figure, the equation or the section break), it must not put typed text where it is lost on the next rebuild (the generated Bibliography),
// it must leave clicks on text, links, images and the like alone, and it must not take away a drag-select that starts in the blank space
// (so it acts on the `click`, never on the `mousedown`, and only when nothing is selected).

import { editorViewCtx } from '@milkdown/kit/core';
import { undo } from '@milkdown/kit/prose/history';
import { NodeSelection, TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it, vi } from 'vitest';

// The first test of a file imports the whole editor (about four seconds cold), which can pass the 5 s default on a loaded machine.
vi.setConfig({ testTimeout: 30_000 });

interface Mounted {
  root: HTMLElement;
  view: EditorView;
  api: any;
}

async function mountMain(): Promise<Mounted> {
  const root = document.createElement('div');
  root.id = 'editor';
  document.body.appendChild(root);
  (window as any).webkit = { messageHandlers: { paintComplete: { postMessage: vi.fn() } } };
  await import('../main');
  const { getEditorInstance } = await import('../editor-state');
  await vi.waitFor(() => expect(getEditorInstance()).not.toBeNull(), { timeout: 5000, interval: 25 });
  const view = getEditorInstance()!.ctx.get(editorViewCtx);
  // jsdom has no layout: give the typewriter plugin's caret measurement a fixed box.
  view.coordsAtPos = () => ({ left: 0, right: 0, top: 10, bottom: 20 });
  return { root, view, api: (window as any).FinalFinal };
}

/** A whole primary-button click on `target` (mousedown, mouseup, click), `clientY` pixels from the top of the window. */
function click(target: Element, init: MouseEventInit = {}): { down: MouseEvent; click: MouseEvent } {
  const base = { bubbles: true, cancelable: true, button: 0, clientY: 5000, ...init };
  const down = new MouseEvent('mousedown', base);
  target.dispatchEvent(down);
  target.dispatchEvent(new MouseEvent('mouseup', base));
  const clicked = new MouseEvent('click', base);
  target.dispatchEvent(clicked);
  return { down, click: clicked };
}

function topLevelTypes(view: EditorView): string[] {
  const names: string[] = [];
  view.state.doc.forEach((node) => {
    names.push(node.type.name);
  });
  return names;
}

/** A DOM rect for `view.dom` whose bottom edge is at `bottom`. */
function rectWithBottom(bottom: number): DOMRect {
  return {
    top: 100,
    bottom,
    left: 0,
    right: 500,
    width: 500,
    height: bottom - 100,
    x: 0,
    y: 100,
    toJSON: () => ({}),
  } as DOMRect;
}

describe('a click in the blank space below the text puts the caret at the end (t-b2b2f192)', () => {
  afterEach(() => {
    window.getSelection()?.removeAllRanges();
    delete (document as any).elementFromPoint;
    delete (window as any).webkit;
    document.body.innerHTML = '';
    vi.resetModules();
  });

  it('a click on #editor below the text: caret at the end of the document, editor focused, the press itself left to the browser', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    const focus = vi.spyOn(view, 'focus');
    const { down, click: clicked } = click(root);
    // Not prevented on the mousedown, so a drag-select that starts in the blank space still works.
    expect(down.defaultPrevented).toBe(false);
    expect(clicked.defaultPrevented).toBe(false);
    expect(view.state.selection).toBeInstanceOf(TextSelection);
    expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
    expect(view.state.selection.empty).toBe(true);
    expect(focus).toHaveBeenCalled();
    expect(topLevelTypes(view)).toEqual(['paragraph']);
  });

  it('a click on the .milkdown wrapper below the text does the same', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    const wrapper = root.querySelector('.milkdown');
    expect(wrapper).not.toBeNull();
    const focus = vi.spyOn(view, 'focus');
    const { down } = click(wrapper as Element);
    expect(down.defaultPrevented).toBe(false);
    expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
    expect(focus).toHaveBeenCalled();
  });

  it('with the caret at the start and the editor not focused, the click moves the caret to the end and focuses the editor', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    (view.dom as HTMLElement).blur();
    expect(view.state.selection.head).toBe(1);
    expect(view.hasFocus()).toBe(false);
    const focus = vi.spyOn(view, 'focus');
    click(root);
    expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
    expect(view.state.selection.empty).toBe(true);
    expect(focus).toHaveBeenCalledTimes(1);
    // The next typing goes at the end of the text.
    view.dispatch(view.state.tr.insertText('!'));
    expect(view.state.doc.textContent).toBe('Hello world!');
  });

  it('in a brand-new empty document the click focuses the editor and the first paragraph has the caret, so typing goes there', async () => {
    const { root, view } = await mountMain();
    expect(view.hasFocus()).toBe(false);
    const focus = vi.spyOn(view, 'focus');
    click(root);
    expect(focus).toHaveBeenCalledTimes(1);
    expect(view.state.selection).toBeInstanceOf(TextSelection);
    expect(view.state.selection.from).toBe(1);
    view.dispatch(view.state.tr.insertText('typed'));
    expect(view.state.doc.textContent).toBe('typed');
    expect(topLevelTypes(view)).toEqual(['paragraph']);
  });

  it('a click on the paragraph text is left alone', async () => {
    const { view, api } = await mountMain();
    api.setContent('Hello world');
    const before = view.state.selection.head;
    const focus = vi.spyOn(view, 'focus');
    const paragraph = view.dom.querySelector('p') as Element;
    // jsdom has no hit testing; ProseMirror's own mousedown handling asks for it. "Nothing there" is enough.
    (document as any).elementFromPoint = () => null;
    const { down, click: clicked } = click(paragraph);
    expect(down.defaultPrevented).toBe(false);
    expect(clicked.defaultPrevented).toBe(false);
    expect(view.state.selection.head).toBe(before);
    expect(focus).not.toHaveBeenCalled();
  });

  it('a click beside or above the text (not at or below the bottom of the page text) is left alone', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dom.getBoundingClientRect = () => rectWithBottom(300);
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    const focus = vi.spyOn(view, 'focus');
    click(root, { clientY: 50 });
    click(root, { clientY: 299 });
    expect(view.state.selection.head).toBe(1);
    expect(focus).not.toHaveBeenCalled();
    click(root, { clientY: 300 });
    expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
    expect(focus).toHaveBeenCalledTimes(1);
  });

  it('a drag that starts in the blank space and ends over the text (the click is placed over the text) is left alone', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dom.getBoundingClientRect = () => rectWithBottom(300);
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    const focus = vi.spyOn(view, 'focus');
    // The press began below the text; the button came up over the text. Browsers put the click on the common ancestor, here the wrapper.
    const down = new MouseEvent('mousedown', { bubbles: true, cancelable: true, button: 0, clientY: 400 });
    root.dispatchEvent(down);
    root.dispatchEvent(new MouseEvent('mouseup', { bubbles: true, cancelable: true, button: 0, clientY: 150 }));
    root.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, button: 0, clientY: 150 }));
    expect(down.defaultPrevented).toBe(false);
    expect(view.state.selection.head).toBe(1);
    expect(focus).not.toHaveBeenCalled();
  });

  it('a click while a drag has selected text is left alone: the selection is not taken away', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    const focus = vi.spyOn(view, 'focus');
    const text = (view.dom.querySelector('p') as Element).firstChild as Text;
    const selection = window.getSelection()!;
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 5);
    selection.removeAllRanges();
    selection.addRange(range);
    expect(selection.isCollapsed).toBe(false);

    click(root);

    expect(view.state.selection.head).toBe(1);
    expect(focus).not.toHaveBeenCalled();
    expect(window.getSelection()?.isCollapsed).toBe(false);
  });

  it('a click with only a collapsed DOM selection (a caret somewhere) still moves the caret to the end', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    const text = (view.dom.querySelector('p') as Element).firstChild as Text;
    const selection = window.getSelection()!;
    const range = document.createRange();
    range.setStart(text, 2);
    range.setEnd(text, 2);
    selection.removeAllRanges();
    selection.addRange(range);
    expect(selection.isCollapsed).toBe(true);

    click(root);

    expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
  });

  it('a right click, a click with a modifier key, and a click that was already handled are left alone', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Hello world');
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
    const focus = vi.spyOn(view, 'focus');
    click(root, { button: 2 });
    click(root, { metaKey: true });
    click(root, { ctrlKey: true });
    click(root, { altKey: true });
    click(root, { shiftKey: true });
    // A click some earlier handler already took (it called preventDefault) is not taken a second time.
    document.body.addEventListener('click', (event) => event.preventDefault(), { once: true, capture: true });
    click(root);
    expect(view.state.selection.head).toBe(1);
    expect(focus).not.toHaveBeenCalled();
  });

  it('a document whose last block is a text block gets no extra paragraph', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('# Title\n\nBody text.');
    click(root);
    expect(topLevelTypes(view)).toEqual(['heading', 'paragraph']);
    expect(view.state.selection).toBeInstanceOf(TextSelection);
  });

  describe('a document that ends in an object: the caret is a text caret after it, never a selected object', () => {
    const endings: Array<[string, string, string]> = [
      ['a display equation', 'Before.\n\n$$\na+b\n$$', 'math_display'],
      ['an image', 'Before.\n\n![A caption](media/photo.png)', 'figure'],
      ['a section break', 'Before.\n\n<!-- ::break:: -->', 'section_break'],
      // The generated Bibliography's end marker (hidden, not selectable): the end of the document would be the last reference entry,
      // whose text the next rebuild regenerates; Enter in the last entry already puts the new paragraph after the marker.
      [
        'the Bibliography end marker',
        '# Bibliography\n\nSmith, A. 2020. A Book.\n\n<!-- ::auto-bibliography-end:: -->',
        'auto_bibliography_end',
      ],
    ];

    for (const [name, markdown, lastType] of endings) {
      it(`ending in ${name}`, async () => {
        const { root, view, api } = await mountMain();
        api.setContent(markdown);
        expect(topLevelTypes(view).at(-1)).toBe(lastType);
        const original = view.state.doc;
        click(root);
        expect(view.state.selection).toBeInstanceOf(TextSelection);
        expect(view.state.selection).not.toBeInstanceOf(NodeSelection);
        expect(view.state.selection.empty).toBe(true);
        // The caret sits in a new empty paragraph after the object, so typing never replaces the object.
        expect(topLevelTypes(view).at(-1)).toBe('paragraph');
        expect(view.state.doc.lastChild?.content.size).toBe(0);
        expect(view.state.selection.head).toBe(view.state.doc.content.size - 1);
        view.dispatch(view.state.tr.insertText('after'));
        expect(topLevelTypes(view).at(-2)).toBe(lastType);
        expect(view.state.doc.lastChild?.textContent).toBe('after');
        // Undo takes back the typing and the added paragraph one step at a time: the object is never touched.
        undo(view.state, view.dispatch);
        undo(view.state, view.dispatch);
        expect(view.state.doc.eq(original)).toBe(true);
      });
    }

    it('ending in the Bibliography end marker: the typed text is not in the last reference, which is left as it was', async () => {
      const { root, view, api } = await mountMain();
      api.setContent('# Bibliography\n\nSmith, A. 2020. A Book.\n\n<!-- ::auto-bibliography-end:: -->');
      click(root);
      view.dispatch(view.state.tr.insertText('typed'));
      const types: string[] = [];
      const texts: string[] = [];
      view.state.doc.forEach((node) => {
        types.push(node.type.name);
        texts.push(node.textContent);
      });
      expect(types).toEqual(['heading', 'paragraph', 'auto_bibliography_end', 'paragraph']);
      expect(texts[1]).toBe('Smith, A. 2020. A Book.');
      expect(texts[3]).toBe('typed');
      expect(view.state.selection.$from.parent).toBe(view.state.doc.lastChild);
    });
  });
});
