// @vitest-environment jsdom
//
// t-1a8f1b2b (break-zoom-notes, coder-undo; VM run-1795751163-63039, V6md): typing done while zoomed into a chapter or a § section in
// Markdown keeps every one of its undo steps after the zoom out (and after the zoom in, for typing done before it), on the REAL page
// (main.ts imported into jsdom). Before the fix the zoom's page swap let `setContent` work out the change by its line diff, which compares
// lines WITH their newline: the zoomed text's last line has none (it ends the document) while the same line in the whole book does, so the
// diff replaced that unchanged line, and CodeMirror dropped the undo step of everything typed on it. Cmd-Z then took the earlier typing off
// and never the last paragraph (the e2e pressed 15 times). The swap now replaces only the text around the chapter it keeps
// (`keptChapterChanges` in api-transition.ts), so nothing inside the chapter is touched.
//
// Break patch rv-zoom-history (in swapTransition, `edges` forced to null). Predicted failure: 6 of the 7 tests (the footnoted one
// passes either way: its last body line is followed by the mini-Notes, so the line diff kept it); the first one at its first Cmd-Z,
// with the diff lines `+ More of chapter 2. Extra words follow.A new paragraph typed while zoomed.` and `+ Text of chapter 3` (the
// lost step's paragraph break came off and the undo also took the full stop out of the next chapter).

import { redo, undo } from '@codemirror/commands';
import { EditorView } from '@codemirror/view';
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import type { MarkdownSwapResult, MarkdownTransitionBeginResult } from '../api-transition';

type FF = {
  setContent: (md: string, options?: unknown) => void;
  resetForProjectSwitch: () => void;
  clearStructuralUndoRegistry: () => void;
  beginTransition: () => MarkdownTransitionBeginResult;
  swapTransition: (
    token: number,
    options: { text: string; kind: 'in' | 'out'; scrollToStart?: boolean }
  ) => MarkdownSwapResult;
};

const ff = (): FF => (window as unknown as { FinalFinal: FF }).FinalFinal;

let view: EditorView;
let resetUndoCoordinatorState: () => void;
let resetMarkdownTransitionForTests: () => void;

function currentView(): EditorView {
  const dom = document.querySelector('.cm-editor') as HTMLElement | null;
  const v = dom ? EditorView.findFromDOM(dom) : null;
  if (!v) throw new Error('no CodeMirror view mounted by main.ts');
  return v;
}

const docText = (): string => view.state.doc.toString();

/** One typing step, as the keyboard makes it, then a pause longer than the history's grouping delay, so each step is its own Cmd-Z. */
function typeAfter(marker: string, text: string): void {
  const at = docText().indexOf(marker);
  if (at < 0) throw new Error(`marker not in document: ${marker}`);
  const pos = at + marker.length;
  view.dispatch(
    view.state.update({
      changes: { from: pos, insert: text },
      selection: { anchor: pos + text.length },
      userEvent: 'input.type',
    })
  );
  vi.advanceTimersByTime(1000);
}

function load(text: string): void {
  resetUndoCoordinatorState();
  resetMarkdownTransitionForTests();
  ff().clearStructuralUndoRegistry();
  ff().resetForProjectSwitch();
  ff().setContent(text);
  ff().resetForProjectSwitch();
  view = currentView();
  vi.advanceTimersByTime(200);
}

/** A zoom through the page's two calls (Swift's write and read in between are not the page's business). */
function zoom(text: string, kind: 'in' | 'out'): void {
  const began = ff().beginTransition();
  if (!began.ok) throw new Error(`begin refused: ${began.reason}`);
  const swapped = ff().swapTransition(began.token, { text, kind, ...(kind === 'in' ? { scrollToStart: true } : {}) });
  if (!swapped.ok) throw new Error(`swap refused: ${swapped.reason}`);
  vi.advanceTimersByTime(200);
}

function pressUndo(): void {
  undo(view);
  vi.advanceTimersByTime(200);
}

function pressRedo(): void {
  redo(view);
  vi.advanceTimersByTime(200);
}

// === The documents, built the way Swift builds them (chapters separated by a blank line, each section's anchor glued in front of it) ===

const anchor = (id: string): string => `<!-- @sid:${id} -->`;
const ID1 = '11111111-1111-1111-1111-111111111111';
const ID2 = '22222222-2222-2222-2222-222222222222';
const ID3 = '33333333-3333-3333-3333-333333333333';
const ID4 = '44444444-4444-4444-4444-444444444444';
const ID5 = '55555555-5555-5555-5555-555555555555';
const chapter1 = `${anchor(ID1)}# Chapter 1\n\nText of chapter 1.`;
const chapter2 = `${anchor(ID2)}# Chapter 2\n\nText of chapter 2.\n\nMore of chapter 2.`;
const chapter3 = `${anchor(ID3)}# Chapter 3\n\nText of chapter 3.`;
const book = (middle: string): string => [chapter1, middle, chapter3].join('\n\n');

const EXTRA = ' Extra words follow.';
const PARAGRAPH = '\n\nA new paragraph typed while zoomed.';

// The § book of the e2e: a chapter whose text is split by two section breaks; the zoom is into the first § section.
const breakOpen = `${anchor(ID2)}# Impact\n\nImpact opens with the first claim.`;
const breakSection = `${anchor(ID4)}<!-- ::break:: -->\n\nMiddle section starts with this line.\n\nMiddle section ends with a third line.`;
const breakLast = `${anchor(ID5)}<!-- ::break:: -->\n\nLast section closes the chapter.`;
const breakBook = (section: string): string => [chapter1, breakOpen, section, breakLast, chapter3].join('\n\n');

beforeAll(async () => {
  if (typeof Range !== 'undefined' && !Range.prototype.getBoundingClientRect) {
    Range.prototype.getBoundingClientRect = function (this: Range): DOMRect {
      return { x: 0, y: 0, width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0, toJSON: () => ({}) } as DOMRect;
    };
  }
  if (typeof Range !== 'undefined' && !Range.prototype.getClientRects) {
    Range.prototype.getClientRects = function (this: Range): DOMRectList {
      return { length: 0, item: () => null, [Symbol.iterator]: function* () {} } as unknown as DOMRectList;
    };
  }
  (window as any).webkit = {
    messageHandlers: {
      contentChanged: { postMessage: vi.fn() },
      sectionChanged: { postMessage: vi.fn() },
      historyEdited: { postMessage: vi.fn() },
      paintComplete: { postMessage: vi.fn() },
      errorHandler: { postMessage: vi.fn() },
    },
  };
  const root = document.createElement('div');
  root.id = 'editor';
  document.body.appendChild(root);
  await import('../main');
  ({ resetUndoCoordinatorState } = await import('../undo-coordinator'));
  ({ resetMarkdownTransitionForTests } = await import('../api-transition'));
});

afterAll(() => {
  delete (window as any).webkit;
  document.body.innerHTML = '';
});

beforeEach(() => {
  vi.useFakeTimers();
  view = currentView();
});

afterEach(() => {
  resetMarkdownTransitionForTests();
  resetUndoCoordinatorState();
  vi.useRealTimers();
});

describe('undo after a Markdown zoom out: every step typed while zoomed comes off in order', () => {
  it('a chapter (heading) zoom: the new paragraph, then the extra words; Cmd-Shift-Z puts each back once', () => {
    load(book(chapter2));
    zoom(chapter2, 'in');
    typeAfter('More of chapter 2.', EXTRA);
    typeAfter(`More of chapter 2.${EXTRA}`, PARAGRAPH);
    const typed = chapter2.replace('More of chapter 2.', `More of chapter 2.${EXTRA}${PARAGRAPH}`);
    expect(docText()).toBe(typed);

    zoom(book(typed), 'out');
    expect(docText()).toBe(book(typed));

    pressUndo();
    expect(docText()).toBe(book(chapter2.replace('More of chapter 2.', `More of chapter 2.${EXTRA}`)));
    pressUndo();
    expect(docText()).toBe(book(chapter2));

    pressRedo();
    expect(docText()).toBe(book(chapter2.replace('More of chapter 2.', `More of chapter 2.${EXTRA}`)));
    pressRedo();
    expect(docText()).toBe(book(typed));
    pressRedo();
    expect(docText()).toBe(book(typed));
  });

  it('a § section zoom (the e2e V6md steps): the same, and the book is back as it was', () => {
    load(breakBook(breakSection));
    zoom(breakSection, 'in');
    typeAfter('ends with a third line.', EXTRA);
    typeAfter(`ends with a third line.${EXTRA}`, PARAGRAPH);
    const typed = breakSection.replace('third line.', `third line.${EXTRA}${PARAGRAPH}`);

    zoom(breakBook(typed), 'out');
    expect(docText()).toBe(breakBook(typed));

    pressUndo();
    expect(docText()).toBe(breakBook(breakSection.replace('third line.', `third line.${EXTRA}`)));
    pressUndo();
    expect(docText()).toBe(breakBook(breakSection));

    pressRedo();
    pressRedo();
    expect(docText()).toBe(breakBook(typed));
  });

  it('typing at the very start of the zoomed chapter keeps its undo step too', () => {
    load(book(chapter2));
    zoom(chapter2, 'in');
    typeAfter(`${anchor(ID2)}# `, 'Early ');
    const typed = chapter2.replace('# Chapter 2', '# Early Chapter 2');

    zoom(book(typed), 'out');
    pressUndo();
    expect(docText()).toBe(book(chapter2));
  });

  it('typing on the last line of a chapter before the zoom in can still be undone after the zoom out', () => {
    load(book(chapter2));
    typeAfter('More of chapter 2.', EXTRA);
    const typed = chapter2.replace('More of chapter 2.', `More of chapter 2.${EXTRA}`);
    zoom(typed, 'in');
    zoom(book(typed), 'out');

    pressUndo();
    expect(docText()).toBe(book(chapter2));
  });

  it('a chapter with footnotes (the zoomed text ends with its mini-Notes): the typing still comes off', () => {
    const footnoted = `${anchor(ID2)}# Chapter 2\n\nText of chapter 2.[^1]`;
    const notes = '# Notes\n\n[^1]: The note.';
    const full = (chapter: string): string => [chapter1, chapter, chapter3, notes].join('\n\n');
    const zoomed = (chapter: string): string => `${chapter}\n\n<!-- ::zoom-notes:: -->\n${notes}\n`;
    load(full(footnoted));
    zoom(zoomed(footnoted), 'in');
    typeAfter('Text of chapter 2.[^1]', PARAGRAPH);
    const typed = `${footnoted}${PARAGRAPH}`;

    zoom(full(typed), 'out');
    expect(docText()).toBe(full(typed));
    pressUndo();
    expect(docText()).toBe(full(footnoted));
  });

  it('typing during the zoom out itself is one more step, and the steps typed before it still come off after it', () => {
    load(book(chapter2));
    zoom(chapter2, 'in');
    typeAfter('More of chapter 2.', EXTRA);
    const typed = chapter2.replace('More of chapter 2.', `More of chapter 2.${EXTRA}`);

    const began = ff().beginTransition();
    if (!began.ok) throw new Error(`begin refused: ${began.reason}`);
    view.dispatch(
      view.state.update({ changes: { from: docText().length, insert: ' During.' }, userEvent: 'input.type' })
    );
    const swapped = ff().swapTransition(began.token, { text: book(typed), kind: 'out' });
    expect(swapped.ok).toBe(true);
    vi.advanceTimersByTime(1000);
    expect(docText()).toBe(book(`${typed} During.`));

    pressUndo();
    expect(docText()).toBe(book(typed));
    pressUndo();
    expect(docText()).toBe(book(chapter2));
  });

  it('a book past 500 lines (where the line diff gives up and replaces the whole chapter): the typing still comes off', () => {
    const longChapter1 = `${anchor(ID1)}# Chapter 1\n\n${Array.from({ length: 600 }, (_, i) => `Paragraph ${i} of chapter 1.`).join('\n\n')}`;
    const longBook = (middle: string): string => [longChapter1, middle, chapter3].join('\n\n');
    load(longBook(chapter2));
    zoom(chapter2, 'in');
    typeAfter('Text of chapter 2.', EXTRA);
    const typed = chapter2.replace('Text of chapter 2.', `Text of chapter 2.${EXTRA}`);

    zoom(longBook(typed), 'out');
    pressUndo();
    expect(docText()).toBe(longBook(chapter2));
  });
});
