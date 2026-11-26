// @vitest-environment jsdom
// The caret across the Rich Text / Markdown switch when a paragraph's text repeats (t-7536ea39).
//
// `getCursorPosition()` (Rich Text to Markdown) found the Markdown line by the caret paragraph's text and took the FIRST line with that text;
// `setCursorPosition()` (Markdown back to Rich Text) took the FIRST block with the target line's text. A book that repeats one paragraph in
// every chapter (the 12-chapter test book does) put the caret in the first chapter's copy on every switch, wherever it really was. Both now
// count copies: the caret in the Nth copy lands in the Nth copy on the other side. A list item or a quote holding the same words counts
// once (its paragraph is not counted a second time as part of the container).

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { getRawSerialisedMarkdown, resetForProjectSwitch } from '../api-content';
import { getCursorPosition, setCursorPosition } from '../api-modes';
import { blockIdPlugin, resetBlockIdState } from '../block-id-plugin';
import { blockSyncPlugin, resetBlockSyncState } from '../block-sync-plugin';
import { citationPlugin } from '../citation-plugin';
import { setEditorInstance } from '../editor-state';
import { footnotePlugin } from '../footnote-plugin';
import { highlightPlugin } from '../highlight-plugin';

const REPEATED = 'The harbour ledger repeats this paragraph in every chapter.';

const THREE_CHAPTERS = [
  '# Chapter one',
  '',
  REPEATED,
  '',
  '# Chapter two',
  '',
  REPEATED,
  '',
  '# Chapter three',
  '',
  REPEATED,
].join('\n');

const WITH_LIST_ITEM = ['# Chapter one', '', REPEATED, '', `- ${REPEATED}`, '', '# Chapter two', '', REPEATED].join(
  '\n'
);

const WITH_QUOTE = ['# Chapter one', '', REPEATED, '', `> ${REPEATED}`, '', '# Chapter two', '', REPEATED].join('\n');

describe('the caret with a paragraph that repeats', () => {
  let editor: Editor | null = null;

  afterEach(async () => {
    if (editor) {
      await editor.destroy();
      editor = null;
    }
    setEditorInstance(null);
    resetForProjectSwitch();
    resetBlockIdState();
    resetBlockSyncState();
  });

  async function makeEditor(markdown: string): Promise<EditorView> {
    const div = document.createElement('div');
    document.body.appendChild(div);
    editor = await Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, div);
        ctx.set(defaultValueCtx, markdown);
      })
      .use(blockIdPlugin)
      .use(blockSyncPlugin)
      .use(citationPlugin)
      .use(footnotePlugin)
      .use(commonmark)
      .use(gfm)
      .use(highlightPlugin)
      .create();
    setEditorInstance(editor);
    const view = editor.ctx.get(editorViewCtx);
    view.coordsAtPos = () => ({ left: 0, right: 0, top: 10, bottom: 20 });
    return view;
  }

  /** The content start and end of every textblock whose text is exactly `text`, in document order. */
  function textblocksWith(view: EditorView, text: string): { start: number; end: number }[] {
    const found: { start: number; end: number }[] = [];
    view.state.doc.descendants((node, pos) => {
      if (node.isTextblock && node.textContent === text)
        found.push({ start: pos + 1, end: pos + 1 + node.content.size });
      return true;
    });
    return found;
  }

  /** The 1-based Markdown line numbers whose text (after any list or quote marker) is exactly `text`, in order. */
  function markdownLinesWith(text: string): number[] {
    const lines = getRawSerialisedMarkdown(editor as Editor).split('\n');
    const numbers: number[] = [];
    lines.forEach((line, index) => {
      if (line.replace(/^(\s*[-*+]\s+|\s*>\s*)/, '') === text) numbers.push(index + 1);
    });
    return numbers;
  }

  function caretAt(view: EditorView, pos: number): void {
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  }

  /** Every copy: the Rich Text caret inside it comes over to that copy's own Markdown line. */
  function expectRichTextToMarkdownFollowsEveryCopy(view: EditorView, expectedCopies: number): void {
    const blocks = textblocksWith(view, REPEATED);
    const lines = markdownLinesWith(REPEATED);
    expect(blocks).toHaveLength(expectedCopies);
    expect(lines).toHaveLength(expectedCopies);
    blocks.forEach((block, n) => {
      caretAt(view, block.start + 3);
      const caret = getCursorPosition();
      expect(caret.line).toBe(lines[n]);
      const markdownLine = getRawSerialisedMarkdown(editor as Editor).split('\n')[caret.line - 1];
      expect(markdownLine.slice(0, caret.column).endsWith(REPEATED.slice(0, 3))).toBe(true);
    });
  }

  /** Every copy: a Markdown caret on its line goes back to that copy's own block, at the same column. */
  function expectMarkdownToRichTextFollowsEveryCopy(view: EditorView, expectedCopies: number): void {
    const blocks = textblocksWith(view, REPEATED);
    const lines = markdownLinesWith(REPEATED);
    expect(blocks).toHaveLength(expectedCopies);
    expect(lines).toHaveLength(expectedCopies);
    lines.forEach((line, n) => {
      const markdownLine = getRawSerialisedMarkdown(editor as Editor).split('\n')[line - 1];
      setCursorPosition({ line, column: markdownLine.indexOf(REPEATED) + 3 });
      expect(view.state.selection.head).toBe(blocks[n].start + 3);
    });
  }

  it('Rich Text to Markdown: the caret in the third copy goes to the third copy line', async () => {
    const view = await makeEditor(THREE_CHAPTERS);
    expectRichTextToMarkdownFollowsEveryCopy(view, 3);
  });

  it('Markdown to Rich Text: the caret on the second copy line goes to the second copy', async () => {
    const view = await makeEditor(THREE_CHAPTERS);
    expectMarkdownToRichTextFollowsEveryCopy(view, 3);
  });

  it('a list item with the same words counts as one copy, both ways', async () => {
    const view = await makeEditor(WITH_LIST_ITEM);
    expectRichTextToMarkdownFollowsEveryCopy(view, 3);
    expectMarkdownToRichTextFollowsEveryCopy(view, 3);
  });

  it('a block quote with the same words counts as one copy, both ways', async () => {
    const view = await makeEditor(WITH_QUOTE);
    expectRichTextToMarkdownFollowsEveryCopy(view, 3);
    expectMarkdownToRichTextFollowsEveryCopy(view, 3);
  });
});
