// @vitest-environment jsdom
// t-80a57748: on first open of an empty project the editor must show an empty page, not a lone section-break glyph.
//
// Root cause: ProseMirror fills a doc's required `block+` with the first block type it can create without attributes, and in
// this editor that is `section_break` (sectionBreakPlugin is registered before commonmark, and that order has to stay). The
// same auto-fill happens on three routes, so all three are covered here against the REAL main.ts editor:
//   (a) the first mount, with nothing loaded yet;
//   (b) a programmatic load of empty content after real content was loaded (the parser fills an empty top node);
//   (c) select-all then delete in the editor.
// A section break the user wrote on purpose (a `<!-- ::break:: -->` in the markdown, or the /break command) must still be a break, and
// so must one that is left alone because only the empty paragraph NEXT to it was removed: the select-all guard acts only when an edit
// replaced the whole old document. (The first-mount default value on its own is first-open-empty-doc-default-value.test.ts.)

import { editorViewCtx } from '@milkdown/kit/core';
import { joinBackward } from '@milkdown/kit/prose/commands';
import { closeHistory, undo } from '@milkdown/kit/prose/history';
import { AllSelection, TextSelection } from '@milkdown/kit/prose/state';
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
  const editor = getEditorInstance()!;
  const view = editor.ctx.get(editorViewCtx);
  // jsdom has no layout: give the typewriter plugin's caret measurement a fixed box.
  view.coordsAtPos = () => ({ left: 0, right: 0, top: 10, bottom: 20 });
  return { root, view, api: (window as any).FinalFinal };
}

/** A key press through the editor's real handleKeyDown chain (the keymaps), the same level the user's keyboard reaches. */
function pressKey(view: EditorView, key: string, modifiers: KeyboardEventInit = {}): boolean {
  const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true, ...modifiers });
  return !!view.someProp('handleKeyDown', (f) => f(view, event));
}

/** Every top-level node type name of the document, in order. */
function topLevelTypes(view: EditorView): string[] {
  const names: string[] = [];
  view.state.doc.forEach((node) => {
    names.push(node.type.name);
  });
  return names;
}

describe('an empty document is an empty page, never a lone section break (t-80a57748)', () => {
  afterEach(() => {
    delete (window as any).webkit;
    document.body.innerHTML = '';
    vi.resetModules();
  });

  it('(a) first mount: the document is one empty paragraph and no section-break glyph is shown', async () => {
    const { root, view } = await mountMain();
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(view.state.doc.textContent).toBe('');
    expect(root.querySelector('.section-break')).toBeNull();
  });

  it('(b) setContent("") after real content leaves one empty paragraph', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.');
    expect(topLevelTypes(view)).toEqual(['heading', 'paragraph']);
    api.setContent('');
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(root.querySelector('.section-break')).toBeNull();
  });

  it('(b) setContentWithBlockIds("") after real content leaves one empty paragraph', async () => {
    const { root, view, api } = await mountMain();
    api.setContentWithBlockIds('# Title\n\nSome body text.', ['id-1', 'id-2']);
    expect(topLevelTypes(view)).toEqual(['heading', 'paragraph']);
    api.setContentWithBlockIds('', []);
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(root.querySelector('.section-break')).toBeNull();
  });

  it('(b) applyBlocks with no blocks after real content leaves one empty paragraph', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.');
    api.applyBlocks([]);
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(root.querySelector('.section-break')).toBeNull();
  });

  it('(b) the shared parser turns empty markdown into one empty paragraph', async () => {
    const { view } = await mountMain();
    const { getEditorInstance } = await import('../editor-state');
    const { parserCtx } = await import('@milkdown/kit/core');
    const parsed = getEditorInstance()!.action((ctx) => ctx.get(parserCtx)(''));
    expect(parsed).toBeTruthy();
    const types: string[] = [];
    (parsed as any).forEach((node: any) => {
      types.push(node.type.name);
    });
    expect(types).toEqual(['paragraph']);
    expect(view.state.doc.childCount).toBeGreaterThan(0);
  });

  it('(c) select-all then delete leaves one empty paragraph', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.\n\nMore text.');
    view.dispatch(view.state.tr.setSelection(new AllSelection(view.state.doc)));
    view.dispatch(view.state.tr.deleteSelection());
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(view.state.doc.textContent).toBe('');
    expect(root.querySelector('.section-break')).toBeNull();
  });

  // Regression check only: typing over a select-all never leaves a lone break, so it never reaches the guard.
  it('(c) select-all then typing replaces everything with the typed text in a paragraph', async () => {
    const { view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.');
    view.dispatch(view.state.tr.setSelection(new AllSelection(view.state.doc)));
    view.dispatch(view.state.tr.insertText('Fresh'));
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(view.state.doc.textContent).toBe('Fresh');
  });

  it('a section break written in the markdown is still a section break', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('Before\n\n<!-- ::break:: -->\n\nAfter');
    expect(topLevelTypes(view)).toEqual(['paragraph', 'section_break', 'paragraph']);
    expect(root.querySelectorAll('.section-break').length).toBe(1);
  });

  it('a document that is only a section break written on purpose is still a section break', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('<!-- ::break:: -->');
    expect(topLevelTypes(view)).toEqual(['section_break']);
    expect(root.querySelectorAll('.section-break').length).toBe(1);
  });

  it('the insert-break command on a non-empty document still inserts a section break', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('First paragraph.');
    view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
    api.insertBreak();
    expect(topLevelTypes(view)).toContain('section_break');
    expect(root.querySelectorAll('.section-break').length).toBe(1);
  });

  // t-c51215b8 (plan v2 F-B1) changed what /break leaves on purpose: the break takes the paragraph's place and the caret goes to an
  // empty paragraph after it (before F-B1 the break was the only block), so the break still stays.
  it('/break typed into the empty first page replaces its paragraph with a break, and the break stays', async () => {
    const { root, view } = await mountMain();
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    view.dispatch(view.state.tr.insertText('/break', 1));
    const { applyBreakCommand } = await import('../slash-commands');
    const { getEditorInstance } = await import('../editor-state');
    applyBreakCommand(view, getEditorInstance()!.ctx, 1, 7);
    expect(topLevelTypes(view)).toEqual(['section_break', 'paragraph']);
    expect(root.querySelectorAll('.section-break').length).toBe(1);
  });

  it('undoing back to a document that is only a break keeps the break', async () => {
    const { view } = await mountMain();
    view.dispatch(view.state.tr.insertText('/break', 1));
    const { applyBreakCommand } = await import('../slash-commands');
    const { getEditorInstance } = await import('../editor-state');
    applyBreakCommand(view, getEditorInstance()!.ctx, 1, 7);
    // F-B1: /break leaves an empty paragraph after the break; removing it (its own history step) leaves the break alone, the
    // document this case is about.
    expect(topLevelTypes(view)).toEqual(['section_break', 'paragraph']);
    view.dispatch(closeHistory(view.state.tr));
    expect(joinBackward(view.state, view.dispatch, view)).toBe(true);
    expect(topLevelTypes(view)).toEqual(['section_break']);
    // A paragraph added after the break (as its own history step), then undone: the break alone comes back as it was.
    view.dispatch(closeHistory(view.state.tr));
    view.dispatch(view.state.tr.insert(view.state.doc.content.size, view.state.schema.nodes.paragraph.create()));
    expect(topLevelTypes(view)).toEqual(['section_break', 'paragraph']);
    expect(undo(view.state, view.dispatch)).toBe(true);
    expect(topLevelTypes(view)).toEqual(['section_break']);
  });

  it('(c) Cmd-Z after select-all then delete brings the whole text back in one step', async () => {
    const { view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.');
    const before = view.state.doc;
    view.dispatch(view.state.tr.setSelection(new AllSelection(view.state.doc)));
    view.dispatch(view.state.tr.deleteSelection());
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(undo(view.state, view.dispatch)).toBe(true);
    expect(view.state.doc.eq(before)).toBe(true);
  });

  it('(c) select-all then the Backspace key: one empty paragraph with the caret in it, and one Cmd-Z brings the whole document back', async () => {
    const { root, view, api } = await mountMain();
    api.setContent('# Title\n\nSome body text.\n\nMore text.');
    const before = view.state.doc;
    view.dispatch(view.state.tr.setSelection(new AllSelection(view.state.doc)));
    expect(pressKey(view, 'Backspace')).toBe(true);
    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(view.state.doc.textContent).toBe('');
    expect(root.querySelector('.section-break')).toBeNull();
    expect(view.state.selection).toBeInstanceOf(TextSelection);
    expect(view.state.selection.empty).toBe(true);
    expect(view.state.selection.from).toBe(1);
    // One step: a single undo restores everything, a second has nothing left to take back.
    expect(undo(view.state, view.dispatch)).toBe(true);
    expect(view.state.doc.eq(before)).toBe(true);
    expect(undo(view.state, view.dispatch)).toBe(false);
  });

  // The guard only steps in when an edit replaced the WHOLE old document. A lone break that is left because an
  // empty paragraph NEXT to it went away is the break the user wrote, and it stays.
  describe('a break next to an empty paragraph survives when only the paragraph is removed', () => {
    /** The document [section_break, empty paragraph], the caret in the paragraph. */
    async function breakThenEmptyParagraph(): Promise<Mounted> {
      const mounted = await mountMain();
      mounted.api.setContent('<!-- ::break:: -->');
      const { view } = mounted;
      expect(topLevelTypes(view)).toEqual(['section_break']);
      view.dispatch(view.state.tr.insert(view.state.doc.content.size, view.state.schema.nodes.paragraph.create()));
      view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
      expect(topLevelTypes(view)).toEqual(['section_break', 'paragraph']);
      expect(view.state.selection.$from.parent.type.name).toBe('paragraph');
      return mounted;
    }

    it('Shift-Backspace (the keymap path that joins backward) removes only the paragraph: the break stays', async () => {
      const { root, view } = await breakThenEmptyParagraph();
      expect(pressKey(view, 'Backspace', { shiftKey: true })).toBe(true);
      expect(topLevelTypes(view)).toEqual(['section_break']);
      expect(root.querySelectorAll('.section-break').length).toBe(1);
    });

    it('the join-backward command itself removes only the paragraph: the break stays', async () => {
      const { root, view } = await breakThenEmptyParagraph();
      expect(joinBackward(view.state, view.dispatch, view)).toBe(true);
      expect(topLevelTypes(view)).toEqual(['section_break']);
      expect(root.querySelectorAll('.section-break').length).toBe(1);
    });

    it('a plain Backspace selects the break first and a second one removes it, leaving one empty paragraph', async () => {
      const { view } = await breakThenEmptyParagraph();
      expect(pressKey(view, 'Backspace')).toBe(true);
      expect(topLevelTypes(view)).toEqual(['section_break', 'paragraph']);
      expect(pressKey(view, 'Backspace')).toBe(true);
      expect(topLevelTypes(view)).toEqual(['paragraph']);
    });
  });
});
