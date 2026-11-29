// @vitest-environment jsdom
//
// t-c51215b8 (plan v2 F-B1; found by the e2e run in the VM): typing straight after a section break. In Rich Text the user puts the
// caret at the end of a chapter's last line, presses Return, types "Amber…", presses Return, types /break, presses Return (the slash
// menu's "Insert Section Break") and types at once, with no click. The break replaced the empty line it was typed on and the caret
// went to the next textblock, the heading after the chapter (`# Notes` in the e2e run, `# Recognition` in the user's book), so the
// typed paragraph went INTO that heading. These tests drive the real slash-command path (`applyBreakCommand`, which the menu's Return
// runs) and the menu item Insert Section Break (`insertBreak`) in a real editor, then type, and check where the text landed.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { history } from '@milkdown/kit/plugin/history';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import { closeHistory, undo } from '@milkdown/kit/prose/history';
import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { insertBreak } from '../api-modes';
import { blockIdPlugin, resetBlockIdState } from '../block-id-plugin';
import { blockSyncPlugin, resetBlockSyncState } from '../block-sync-plugin';
import { setContentHasBeenSet, setEditorInstance } from '../editor-state';
import { footnotePlugin } from '../footnote-plugin';
import { highlightPlugin } from '../highlight-plugin';
import { sectionBreakPlugin } from '../section-break-plugin';
import { applyBreakCommand, computeSlashCmdStart } from '../slash-commands';

let editor: Editor | null = null;

async function makeEditor(markdown: string): Promise<EditorView> {
  const div = document.createElement('div');
  document.body.appendChild(div);
  editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, div);
      ctx.set(defaultValueCtx, markdown);
    })
    // main.ts's order for the plugins this test needs.
    .use(blockIdPlugin)
    .use(blockSyncPlugin)
    .use(sectionBreakPlugin)
    .use(footnotePlugin)
    .use(commonmark)
    .use(gfm)
    .use(highlightPlugin)
    .use(history)
    .create();
  setEditorInstance(editor);
  setContentHasBeenSet(true);
  return editor.ctx.get(editorViewCtx);
}

/** The top-level blocks as `type:text` (a heading also shows its level). */
function blocks(view: EditorView): string[] {
  const out: string[] = [];
  view.state.doc.forEach((node) => {
    const kind = node.type.name === 'heading' ? `h${node.attrs.level}` : node.type.name;
    out.push(node.textContent.length > 0 ? `${kind}:${node.textContent}` : kind);
  });
  return out;
}

function endOf(view: EditorView, text: string): number {
  let pos = -1;
  view.state.doc.forEach((node, offset) => {
    if (pos < 0 && node.textContent === text) pos = offset + node.nodeSize - 1;
  });
  expect(pos, `a block reading "${text}"`).toBeGreaterThan(0);
  return pos;
}

function caretAt(view: EditorView, pos: number): void {
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
}

function key(view: EditorView, name: string): void {
  const event = new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true });
  expect(
    view.someProp('handleKeyDown', (f) => f(view, event)),
    `${name} was handled`
  ).toBe(true);
}

/** Typing, as a keystroke inserts text: at the selection. */
function type(view: EditorView, text: string): void {
  view.dispatch(view.state.tr.insertText(text));
}

/** "/break" typed on the caret's line, then Return in the slash menu (the command the menu runs). */
function slashBreak(view: EditorView): void {
  type(view, '/break');
  const from = view.state.selection.from;
  applyBreakCommand(view, (editor as Editor).ctx, computeSlashCmdStart(view.state.doc, from), from);
}

const BIRCH = 'Birch paragraph typed after the break.';

describe('typing straight after a section break goes into a new body paragraph after it (t-c51215b8, F-B1)', () => {
  afterEach(() => {
    editor?.destroy();
    editor = null;
    setEditorInstance(null);
    resetBlockSyncState();
    resetBlockIdState();
  });

  for (const next of ['Notes', 'Recognition']) {
    it(`the e2e steps: /break on its own line before "# ${next}", then typing at once, keeps "# ${next}" a heading`, async () => {
      const view = await makeEditor(`# Chapter\n\nLast line of the chapter.\n\n# ${next}\n\nAfter.`);
      caretAt(view, endOf(view, 'Last line of the chapter.'));
      key(view, 'Enter');
      type(view, 'Amber paragraph.');
      key(view, 'Enter');
      slashBreak(view);
      type(view, BIRCH);

      expect(blocks(view), 'the typed paragraph did not land in a new body paragraph after the break').toEqual([
        'h1:Chapter',
        'paragraph:Last line of the chapter.',
        'paragraph:Amber paragraph.',
        'section_break',
        `paragraph:${BIRCH}`,
        `h1:${next}`,
        'paragraph:After.',
      ]);
    });
  }

  it('/break on its own line before a body paragraph: the typing gets its own paragraph, the next one is unchanged', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\nTwo.');
    caretAt(view, endOf(view, 'One.'));
    key(view, 'Enter');
    slashBreak(view);
    type(view, BIRCH);
    expect(blocks(view)).toEqual([
      'h1:Chapter',
      'paragraph:One.',
      'section_break',
      `paragraph:${BIRCH}`,
      'paragraph:Two.',
    ]);
  });

  it('/break on its own line before an empty line: the caret goes to that empty line, no second empty line is added', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\n# Next');
    caretAt(view, endOf(view, 'One.'));
    key(view, 'Enter');
    key(view, 'Enter');
    caretAt(view, endOf(view, 'One.') + 2); // the first of the two empty lines
    slashBreak(view);
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', 'paragraph', 'h1:Next']);
    type(view, BIRCH);
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', `paragraph:${BIRCH}`, 'h1:Next']);
  });

  it('/break on the last line of the document: the typing goes after the break, not before it', async () => {
    const view = await makeEditor('# Chapter\n\nOne.');
    caretAt(view, endOf(view, 'One.'));
    key(view, 'Enter');
    slashBreak(view);
    type(view, BIRCH);
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', `paragraph:${BIRCH}`]);
  });

  it('Insert Section Break (the menu item) on an empty line before a heading: the typing goes after the break', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\n# Notes');
    caretAt(view, endOf(view, 'One.'));
    key(view, 'Enter');
    insertBreak();
    type(view, BIRCH);
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', `paragraph:${BIRCH}`, 'h1:Notes']);
  });

  // Final acceptance, item 3: a break made with text on the line. Text before the command (or the menu item at the end of a line): the
  // caret goes to an empty paragraph after the break (the F-B1 rule). Text after it (at the start of a line, or in the middle): the
  // caret is at the start of that text, which now sits right after the break. Either way typing at once lands after the break.
  it('Insert Section Break (the menu item) at the end of a line before a heading: the typing goes after the break', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\n# Notes');
    caretAt(view, endOf(view, 'One.'));
    insertBreak();
    type(view, BIRCH);
    expect(blocks(view), 'the typing did not land after the break').toEqual([
      'h1:Chapter',
      'paragraph:One.',
      'section_break',
      `paragraph:${BIRCH}`,
      'h1:Notes',
    ]);
  });

  it('/break typed at the end of a line (text before it) before a heading: the typing goes after the break', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\n# Notes');
    caretAt(view, endOf(view, 'One.'));
    type(view, ' ');
    slashBreak(view);
    type(view, BIRCH);
    expect(blocks(view), 'the typing did not land after the break').toEqual([
      'h1:Chapter',
      'paragraph:One. ',
      'section_break',
      `paragraph:${BIRCH}`,
      'h1:Notes',
    ]);
  });

  it('/break typed at the start of a line (text after it): the typing goes after the break, at the start of that text', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\nTwo.\n\n# Notes');
    caretAt(view, endOf(view, 'Two.') - 'Two.'.length);
    slashBreak(view);
    type(view, 'Zero ');
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', 'paragraph:Zero Two.', 'h1:Notes']);
  });

  it('/break typed in the middle of a line (text on both sides): the typing goes after the break, at the start of the rest', async () => {
    const view = await makeEditor('# Chapter\n\nFirst half second half.\n\n# Notes');
    caretAt(view, endOf(view, 'First half second half.') - 'second half.'.length);
    slashBreak(view);
    type(view, 'and ');
    expect(blocks(view)).toEqual([
      'h1:Chapter',
      'paragraph:First half ',
      'section_break',
      'paragraph:and second half.',
      'h1:Notes',
    ]);
  });

  it('Insert Section Break (the menu item) in the middle of a line: the typing goes after the break, at the start of the rest', async () => {
    const view = await makeEditor('# Chapter\n\nFirst half second half.\n\n# Notes');
    caretAt(view, endOf(view, 'First half second half.') - 'second half.'.length);
    insertBreak();
    type(view, 'and ');
    expect(blocks(view)).toEqual([
      'h1:Chapter',
      'paragraph:First half ',
      'section_break',
      'paragraph:and second half.',
      'h1:Notes',
    ]);
  });

  // Final acceptance, item 2: the break and the empty paragraph the caret goes to are ONE undo step.
  it('one Cmd-Z after /break + Return brings the document back exactly as it was before the break', async () => {
    const view = await makeEditor('# Chapter\n\nOne.\n\n# Notes');
    caretAt(view, endOf(view, 'One.'));
    key(view, 'Enter');
    type(view, '/break');
    view.dispatch(closeHistory(view.state.tr)); // the pause while the slash menu shows: the command is its own history step
    const before = view.state.doc;
    const from = view.state.selection.from;
    applyBreakCommand(view, (editor as Editor).ctx, computeSlashCmdStart(view.state.doc, from), from); // the menu's Return
    expect(blocks(view)).toEqual(['h1:Chapter', 'paragraph:One.', 'section_break', 'paragraph', 'h1:Notes']);
    expect(undo(view.state, view.dispatch), 'Cmd-Z did nothing').toBe(true);
    expect(view.state.doc.eq(before), `one Cmd-Z left ${JSON.stringify(blocks(view))}`).toBe(true);
  });
});
