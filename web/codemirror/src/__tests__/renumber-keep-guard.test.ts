// @vitest-environment jsdom
//
// The footnote renumber that keeps a waiting redo list must never turn a failed install into a failed renumber (t-1ea8e72b).
//
// `renumberFootnotes` (api.ts), outside a structural settle, is a RECORDED change, and a recorded change empties @codemirror/commands'
// redo list. So the list is taken first and put back after the dispatch through `installState(view, state, { label: 'renumber-keep' })`
// (state-install.ts). That put-back sits in a try/catch: if the install throws, the renumber has already been applied and must stand,
// the page must not throw into Swift's footnote resync, and the failure must reach Swift as a `[STRUCT-TRACE]` line. Nothing else in the
// suite makes `installState` throw, so the guard had no test.
//
// `installState` is the ONLY thing replaced here (a partial mock of state-install.ts); `trace` stays real, so the line really goes through
// window.webkit.messageHandlers.errorHandler. The page is the real main.ts in jsdom, as redo-renumber-delete.test.ts has it, and Cmd-Z is
// a real KeyboardEvent. This lives in its own file because `vi.mock` applies to the whole file.
//
// Break patch: in `renumberFootnotes` (api.ts) replace the `trace(`footnote renumber: keeping the redo list threw: ...`)` line in the
// `catch` by `throw error;`.
// Predicted failure: `install boom` (the call throws instead of reporting).

import { redoDepth, undoDepth } from '@codemirror/commands';
import { EditorView } from '@codemirror/view';
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { installState } from '../state-install';

vi.mock('../state-install', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../state-install')>()),
  installState: vi.fn(() => {
    throw new Error('install boom');
  }),
}));

type FF = {
  setContent: (md: string, options?: unknown) => void;
  resetForProjectSwitch: () => void;
  clearStructuralUndoRegistry: () => void;
  renumberFootnotes: (mapping: Record<string, string>) => void;
  setStructuralSettleOpId: (opId: string | null, secondArgument?: string | null) => void;
};
const ff = (): FF => (window as any).FinalFinal as FF;

let traces: string[];
let view: EditorView;
let resetUndoCoordinatorState: () => void;
let resetRecentUserEditSpan: () => void;

function currentView(): EditorView {
  const dom = document.querySelector('.cm-editor') as HTMLElement | null;
  const v = dom ? EditorView.findFromDOM(dom) : null;
  if (!v) throw new Error('no CodeMirror view mounted by main.ts');
  return v;
}

const docText = (): string => view.state.doc.toString();

/** The user types `text` right after the first occurrence of `marker` (a real transaction with the userEvent a keystroke has). */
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
}

/** A real Cmd-Z keydown on the editor. */
function pressUndo(): void {
  view.contentDOM.dispatchEvent(
    new KeyboardEvent('keydown', {
      key: 'z',
      code: 'KeyZ',
      keyCode: 90,
      ctrlKey: true, // jsdom's navigator.platform is not a Mac, so CodeMirror's `Mod` is Ctrl; the page accepts meta or ctrl
      bubbles: true,
      cancelable: true,
    })
  );
}

function load(text: string): void {
  // A fresh document with fresh text history, exactly as opening a project does, then the starting text; empty structural-undo state.
  resetUndoCoordinatorState();
  resetRecentUserEditSpan();
  ff().clearStructuralUndoRegistry();
  ff().resetForProjectSwitch();
  ff().setContent(text);
  ff().resetForProjectSwitch();
  view = currentView();
  traces.length = 0;
  expect(docText()).toBe(text);
  expect(undoDepth(view.state)).toBe(0);
  expect(redoDepth(view.state)).toBe(0);
}

beforeAll(async () => {
  // jsdom has no layout engine; installLineHeightFix (run by main.ts and by resetForProjectSwitch) measures with Range.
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

  traces = [];
  (window as any).webkit = {
    messageHandlers: {
      structuralUndoRequested: { postMessage: vi.fn() },
      structuralRedoRequested: { postMessage: vi.fn() },
      structuralUndoRefused: { postMessage: vi.fn() },
      historyEdited: { postMessage: vi.fn() },
      contentChanged: { postMessage: vi.fn() },
      sectionChanged: { postMessage: vi.fn() },
      undoHeldPressSettled: { postMessage: vi.fn() },
      undoQueueDropped: { postMessage: vi.fn() },
      errorHandler: {
        postMessage: (m: { message?: string }) => {
          if (m?.message) traces.push(m.message);
        },
      },
    },
  };

  const root = document.createElement('div');
  root.id = 'editor';
  document.body.appendChild(root);

  // main.ts builds the real extension set, mounts the real editor into #editor at import time, and registers the real window.FinalFinal.
  await import('../main');
  ({ resetUndoCoordinatorState } = await import('../undo-coordinator'));
  ({ resetRecentUserEditSpanForTests: resetRecentUserEditSpan } = await import('../recent-edit-span'));
});

afterAll(() => {
  delete (window as any).webkit;
  document.body.innerHTML = '';
});

/** Three paragraphs, two footnote references and their Notes definitions, in the shape the Markdown editor shows. */
const FOOTNOTED = [
  '# Title',
  'First paragraph.[^1]',
  'Second paragraph.[^2]',
  'Third paragraph.',
  '[^1]: Note one.',
  '[^2]: Note two.',
].join('\n\n');

/** FOOTNOTED after the renumber {1 -> 2, 2 -> 1}: every reference and every definition takes the other label (worked by hand). */
const SWAPPED = [
  '# Title',
  'First paragraph.[^2]',
  'Second paragraph.[^1]',
  'Third paragraph.',
  '[^2]: Note one.',
  '[^1]: Note two.',
].join('\n\n');

describe('the renumber that keeps the redo list, when putting the list back throws', () => {
  it('RK1 the renumber stands, nothing is thrown, and the failure reaches Swift as one trace line', () => {
    load(FOOTNOTED);
    typeAfter('Third paragraph.', ' TYPED');
    pressUndo(); // a text undo: the typing goes back and waits in the redo list
    expect(docText(), 'PREMISE: Cmd-Z took the typing back').toBe(FOOTNOTED);
    expect(
      redoDepth(view.state),
      'PREMISE: the typing waits in the redo list, so the renumber has a list to keep'
    ).toBe(1);

    ff().setStructuralSettleOpId(null); // outside a settle: the renumber is a recorded change
    vi.mocked(installState).mockClear();
    traces.length = 0;

    expect(() => ff().renumberFootnotes({ '1': '2', '2': '1' })).not.toThrow();

    // The guarded code was reached: the put-back asked for an install, labelled as the renumber's, and that install threw.
    expect(installState, 'PREMISE: the put-back install was attempted').toHaveBeenCalledTimes(1);
    expect(vi.mocked(installState).mock.calls[0][2]).toEqual({ label: 'renumber-keep', keepScroll: true });
    expect(undoDepth(view.state), 'PREMISE: the renumber was recorded (outside a settle), as its own undo step').toBe(
      1
    );

    // What the user sees: the labels are renumbered, in the document the editor shows.
    expect(docText(), 'the renumber did not stand').toBe(SWAPPED);

    // What Swift sees: the failure, with the error's kind and length only (never its text).
    const reported = traces.filter((m) => m.includes('footnote renumber: keeping the redo list threw'));
    expect(reported, 'the failed put-back was not reported').toEqual([
      '[STRUCT-TRACE] footnote renumber: keeping the redo list threw: Error(messageLen=12)',
    ]);

    // The cost of the failed put-back is the redo list alone, which the recorded renumber had already emptied; the editor keeps working.
    expect(redoDepth(view.state)).toBe(0);
    typeAfter('Third paragraph.', ' AFTER');
    expect(docText()).toBe(SWAPPED.replace('Third paragraph.', 'Third paragraph. AFTER'));
  });
});
