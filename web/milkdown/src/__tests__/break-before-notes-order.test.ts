// @vitest-environment jsdom
//
// t-c51215b8 (F-B1, found by the e2e visual pass, V1): /break on the empty line right before `# Notes`, then typing at once. The
// saved rows were in the right order (break, the typed paragraphs, then Notes) but the PAGE showed the break and the typed
// paragraphs AFTER the Notes section until the next Notes push. The page's own edits keep the order (first test); a Notes push
// that lands while the new blocks are still under their temp ids put the Notes run between the last named block and them
// (`mergeManagedBlocks` anchored the run at the nearest block the push named; second test). These drive the REAL main.ts editor
// (every plugin it loads, the Notes/footnote ones included), the book loaded the way Swift loads it (`setContentWithBlockIds`
// with the Notes rows as the managed set), the real keymaps for Return and the real slash-command path (`applyBreakCommand`).

import { editorViewCtx } from '@milkdown/kit/core';
import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { describe, expect, it, vi } from 'vitest';

vi.setConfig({ testTimeout: 30_000 });

const CHAPTERS = [
  '# Chapter 1: The Lantern Road',
  'Chapter 1 opens with a quiet intro.',
  'Chapter 1 claim holds up.[^1]',
  '# Chapter 3: The Paper Market',
  'Chapter 3 opens with a quiet intro.',
  'Chapter 3 closes the book.',
];
const CHAPTER_IDS = ['h1', 'p1', 'p2', 'h3', 'p3', 'p4'];
const NOTES = ['# Notes', '[^1]: Chapter 1 note names its source.'];
const NOTE_TEXT = 'Chapter 1 note names its source.';

async function mountBook(markdown: string, ids: string[], managed: string[]): Promise<{ view: EditorView; api: any }> {
  if (!document.getElementById('editor')) {
    const root = document.createElement('div');
    root.id = 'editor';
    document.body.appendChild(root);
    (window as any).webkit = { messageHandlers: { paintComplete: { postMessage: vi.fn() } } };
  }
  await import('../main');
  const { getEditorInstance } = await import('../editor-state');
  await vi.waitFor(() => expect(getEditorInstance()).not.toBeNull(), { timeout: 5000, interval: 25 });
  const view = getEditorInstance()!.ctx.get(editorViewCtx);
  // jsdom has no layout: give the typewriter plugin's caret measurement a fixed box.
  view.coordsAtPos = () => ({ left: 0, right: 0, top: 10, bottom: 20 });
  const api = (window as any).FinalFinal;
  api.setContentWithBlockIds(markdown, ids, { managedBlockIds: managed });
  return { view, api };
}

/** The page's top-level blocks, as text (a break as "§", a heading with its #s, a definition by its text). */
function pageOrder(view: EditorView): string[] {
  const out: string[] = [];
  view.state.doc.forEach((node) => {
    if (node.type.name === 'section_break') out.push('§');
    else if (node.type.name === 'heading') out.push(`${'#'.repeat(node.attrs.level)} ${node.textContent}`);
    else out.push(node.textContent.trim());
  });
  return out;
}

function caretAtEndOf(view: EditorView, text: string): void {
  let end = -1;
  view.state.doc.forEach((node, offset) => {
    if (node.textContent === text) end = offset + node.nodeSize - 1;
  });
  expect(end, `a block reading "${text}"`).toBeGreaterThan(0);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, end)));
}

function pressKey(view: EditorView, key: string): void {
  const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
  expect(
    view.someProp('handleKeyDown', (f) => f(view, event)),
    `${key} was handled`
  ).toBe(true);
}

function type(view: EditorView, text: string): void {
  view.dispatch(view.state.tr.insertText(text));
}

async function slashBreak(view: EditorView): Promise<void> {
  type(view, '/break');
  const { applyBreakCommand, computeSlashCmdStart } = await import('../slash-commands');
  const { getEditorInstance } = await import('../editor-state');
  const from = view.state.selection.from;
  applyBreakCommand(view, getEditorInstance()!.ctx, computeSlashCmdStart(view.state.doc, from), from);
}

const settle = (): Promise<void> => new Promise((resolve) => setTimeout(resolve, 50));

describe('/break on the empty line before Notes keeps the break before Notes on the page (t-c51215b8, e2e V1)', () => {
  it('the page order right after /break, and after typing two paragraphs, has the break and the typing before # Notes', async () => {
    const { view } = await mountBook(
      [...CHAPTERS, ...NOTES].join('\n\n'),
      [...CHAPTER_IDS, 'notes', 'd1'],
      ['notes', 'd1']
    );
    caretAtEndOf(view, 'Chapter 3 closes the book.');
    pressKey(view, 'Enter');
    type(view, 'Amber paragraph.');
    pressKey(view, 'Enter');
    await slashBreak(view);
    await settle();

    const before = ['Chapter 3 closes the book.', 'Amber paragraph.', '§'];
    expect(
      pageOrder(view).slice(5),
      'right after /break: the break is not directly after Amber, before # Notes'
    ).toEqual([...before, '', '# Notes', NOTE_TEXT]);

    type(view, 'Birch paragraph.');
    pressKey(view, 'Enter');
    type(view, 'Cedar paragraph.');
    await settle();
    expect(pageOrder(view).slice(5), 'after typing: the break and the typing are not before # Notes').toEqual([
      ...before,
      'Birch paragraph.',
      'Cedar paragraph.',
      '# Notes',
      NOTE_TEXT,
    ]);
  });

  // The e2e still: a Notes push lands after /break and the typing, while the page still holds the break and the two paragraphs under
  // temp ids. Whether the rows it was built from already had them (under the ids Swift gave them) or not yet, the page keeps them
  // where they were: after Amber, before # Notes.
  for (const rowsHaveThem of [true, false]) {
    it(`a Notes push after /break and typing (rows ${rowsHaveThem ? 'already hold' : 'do not yet hold'} the new blocks) keeps them before # Notes`, async () => {
      const book = [...CHAPTERS, 'Amber paragraph.', ...NOTES].join('\n\n');
      const { view, api } = await mountBook(book, [...CHAPTER_IDS, 'amber', 'notes', 'd1'], ['notes', 'd1']);
      caretAtEndOf(view, 'Amber paragraph.');
      pressKey(view, 'Enter');
      await slashBreak(view);
      type(view, 'Birch paragraph.');
      pressKey(view, 'Enter');
      type(view, 'Cedar paragraph.');
      await settle();

      const newRows = rowsHaveThem ? ['<!-- ::break:: -->', 'Birch paragraph.', 'Cedar paragraph.'] : [];
      const newRowIds = rowsHaveThem ? ['row-break', 'row-birch', 'row-cedar'] : [];
      const merged = api.setContentWithBlockIds(
        [...CHAPTERS, 'Amber paragraph.', ...newRows, ...NOTES].join('\n\n'),
        [...CHAPTER_IDS, 'amber', ...newRowIds, 'notes-2', 'd1-2'],
        { managedBlockIds: ['notes-2', 'd1-2'], preserveUserBlocks: true }
      );
      expect(typeof merged, 'the Notes push fell back to a whole replace').toBe('string');
      await settle();

      expect(
        pageOrder(view).slice(5),
        'after the Notes push the page put # Notes before the break or the typing'
      ).toEqual([
        'Chapter 3 closes the book.',
        'Amber paragraph.',
        '§',
        'Birch paragraph.',
        'Cedar paragraph.',
        '# Notes',
        NOTE_TEXT,
      ]);
    });
  }
});

describe("two section breaks under one level-2 heading (t-c51215b8 feedback round: the user's book shape)", () => {
  // The bug's book: a level-2 chapter holding TWO breaks, followed by a level-1 chapter, then Notes. /break and typing after each
  // break (no click), a footnote typed after the second break, the Notes push that footnote brings, and a Markdown round trip: both
  // breaks stay under the chapter, in order, each followed by its typed paragraph, before the next chapter and before Notes.
  it('typing after each of two breaks, a footnote and its Notes push, then a Markdown round trip keep both § in their places', async () => {
    const book = [
      '# Chapter One',
      'Intro.[^1]',
      '## Impact on Language',
      'P1 opens the chapter.',
      'P2 is the next paragraph.',
      '# Recognition',
      'P7 is in the next chapter.',
      ...NOTES,
    ].join('\n\n');
    const ids = ['c1', 'intro', 'impact', 'p1', 'p2', 'recog', 'p7', 'notes', 'd1'];
    const { view, api } = await mountBook(book, ids, ['notes', 'd1']);

    caretAtEndOf(view, 'P1 opens the chapter.');
    pressKey(view, 'Enter');
    await slashBreak(view);
    type(view, 'After the first break.');
    caretAtEndOf(view, 'P2 is the next paragraph.');
    pressKey(view, 'Enter');
    await slashBreak(view);
    type(view, 'After the second break.');
    api.insertFootnote();
    await settle();

    const chapter = [
      '## Impact on Language',
      'P1 opens the chapter.',
      '§',
      'After the first break.',
      'P2 is the next paragraph.',
      '§',
      'After the second break.',
      '# Recognition',
    ];
    const start = pageOrder(view).indexOf('## Impact on Language');
    expect(pageOrder(view).slice(start, start + chapter.length), 'after the typing and the footnote').toEqual(chapter);

    // The Notes push the new footnote brings (its rows read before the new blocks were saved: none of them is named).
    const pushed = [
      '# Chapter One',
      'Intro.[^1]',
      '## Impact on Language',
      'P1 opens the chapter.',
      'P2 is the next paragraph.',
      '# Recognition',
      'P7 is in the next chapter.',
      '# Notes',
      '[^1]: Chapter 1 note names its source.',
      '[^2]: ',
    ].join('\n\n');
    const merged = api.setContentWithBlockIds(pushed, [...ids.slice(0, 7), 'notes-2', 'd1-2', 'd2-2'], {
      managedBlockIds: ['notes-2', 'd1-2', 'd2-2'],
      preserveUserBlocks: true,
    });
    expect(typeof merged, 'the Notes push fell back to a whole replace').toBe('string');
    await settle();
    const afterPush = pageOrder(view);
    const startAfterPush = afterPush.indexOf('## Impact on Language');
    expect(afterPush.slice(startAfterPush, startAfterPush + chapter.length), 'after the Notes push').toEqual(chapter);
    expect(afterPush.indexOf('# Notes'), 'Notes is not after the next chapter').toBeGreaterThan(
      afterPush.indexOf('# Recognition')
    );

    // The Markdown round trip: the page's text, loaded again, reads the same.
    const markdown: string = api.getContent();
    const breaks = markdown.split('<!-- ::break:: -->').length - 1;
    expect(breaks, 'the Markdown text does not hold two breaks').toBe(2);
    expect(markdown, 'premise: the footnote was inserted after the second break').toContain(
      'After the second break.[^2]'
    );
    const order = [
      '## Impact on Language',
      'P1 opens',
      '<!-- ::break:: -->',
      'After the first break.',
      'P2 is the next',
      'After the second break.',
      '# Recognition',
      '# Notes',
    ].map((text) => markdown.indexOf(text));
    expect(
      order.every((pos) => pos >= 0),
      `a line is missing from the Markdown text: ${order}`
    ).toBe(true);
    expect(
      [...order].sort((a, b) => a - b),
      'the Markdown text is out of order'
    ).toEqual(order);
    api.setContentWithBlockIds(markdown, [], { managedBlockIds: [] });
    await settle();
    const reloaded = pageOrder(view);
    const startReloaded = reloaded.indexOf('## Impact on Language');
    expect(reloaded.slice(startReloaded, startReloaded + chapter.length), 'after the Markdown round trip').toEqual(
      chapter
    );
  });
});
