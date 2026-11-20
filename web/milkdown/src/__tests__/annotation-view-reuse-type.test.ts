// @vitest-environment jsdom
// Regression tests for t-b8b5fad2: an annotation node view that ProseMirror REUSES for an annotation of a different type
// must act on the type it shows now, not the type it was created with.
//
// annotation-plugin.ts's node view used to read `node.attrs.type` from its creation-time closure in two places: the "is this
// a task" gate that decides whether the marker gets a completion-toggle listener at all (decided once, when the view was
// built), and the "collapsed" check in both click handlers. ProseMirror calls the view's `update()` with whatever annotation
// lands in its slot when the document around it changes, so a view built for a task could end up showing a comment (and
// the other way round) and then act on the wrong type: a comment's marker toggled "completed", a task's marker did nothing,
// and the collapsed check looked at the wrong kind's display mode. The fix keeps a `currentNode` in the view (as the citation
// node view does), swaps it in `update()`, and reads the type and collapsed state from it at click time.
//
// To make ProseMirror reuse a view for a different type, these tests rewrite the annotation's attrs in place with
// `setNodeMarkup` (the same transaction the popup and the checkbox toggle use). The new node differs from the old one, so
// ProseMirror cannot keep the old view as an unchanged match; it offers the new node to the existing view's `update()`, which
// accepts it. Each test asserts the DOM element is the SAME one, so a future ProseMirror that stops reusing the view fails
// loudly here instead of silently turning these into tests of nothing.
//
// Uses a real Milkdown Editor (commonmark + gfm + annotationPlugin) like annotation-collapsed-click.test.ts, so the real node
// view's click listeners run.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { setAnnotationDisplayModes } from '../annotation-display-plugin';
import { hideAnnotationEditPopup, isAnnotationEditPopupOpen } from '../annotation-edit-popup';
import { type AnnotationType, annotationPlugin } from '../annotation-plugin';

describe('annotation node view reused for an annotation of a different type', () => {
  let editor: Editor | null = null;

  afterEach(async () => {
    // Module-level display-mode state must not leak into other tests.
    setAnnotationDisplayModes({ task: 'inline', comment: 'inline', reference: 'inline' });
    hideAnnotationEditPopup();
    if (editor) {
      await editor.destroy();
      editor = null;
    }
  });

  async function makeEditor(markdown: string): Promise<EditorView> {
    const div = document.createElement('div');
    document.body.appendChild(div);
    const e = await Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, div);
        ctx.set(defaultValueCtx, markdown);
      })
      // annotationPlugin MUST be registered before commonmark/gfm (mirrors main.ts's ordering).
      .use(annotationPlugin)
      .use(commonmark)
      .use(gfm)
      .create();
    editor = e;
    return e.ctx.get(editorViewCtx);
  }

  function annotationPos(view: EditorView): number {
    let found = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.type.name === 'annotation' && found < 0) found = pos;
      return true;
    });
    if (found < 0) throw new Error('no annotation node in the document');
    return found;
  }

  function annotationDom(view: EditorView): HTMLElement {
    const el = view.dom.querySelector('.ff-annotation');
    if (!el) throw new Error('no annotation element rendered');
    return el as HTMLElement;
  }

  function markerOf(view: EditorView): HTMLElement {
    const el = annotationDom(view).querySelector('.ff-annotation-marker');
    if (!el) throw new Error('no annotation marker rendered');
    return el as HTMLElement;
  }

  function isCompleted(view: EditorView): boolean {
    return view.state.doc.nodeAt(annotationPos(view))?.attrs.isCompleted as boolean;
  }

  /** Change the document's one annotation to `type` and check ProseMirror reused the existing view for it. */
  function reuseViewAs(view: EditorView, type: AnnotationType): void {
    const before = annotationDom(view);
    const pos = annotationPos(view);
    const node = view.state.doc.nodeAt(pos);
    if (!node) throw new Error('annotation node vanished');
    view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, { ...node.attrs, type }));
    // The same element, now showing the other type: this really is a reused view, not a rebuilt one.
    expect(annotationDom(view)).toBe(before);
    expect(before.dataset.type).toBe(type);
  }

  function click(el: HTMLElement): void {
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
  }

  it('a task view reused for a comment does not toggle completion when its marker is clicked', async () => {
    const view = await makeEditor('<!-- ::task:: [ ] Review introduction -->');
    reuseViewAs(view, 'comment');

    click(markerOf(view));

    // A comment has no completion state to toggle.
    expect(isCompleted(view)).toBe(false);
    // And its marker no longer advertises itself as a checkbox.
    expect(markerOf(view).style.cursor).not.toBe('pointer');
  });

  it('a task view reused for a collapsed comment opens the edit popup from the marker instead of toggling', async () => {
    const view = await makeEditor('<!-- ::task:: [ ] Review introduction -->');
    reuseViewAs(view, 'comment');
    // The comment is collapsed; tasks stay inline. The collapsed check must look at the COMMENT's display mode.
    setAnnotationDisplayModes({ task: 'inline', comment: 'collapsed' });

    click(markerOf(view));

    expect(isAnnotationEditPopupOpen()).toBe(true);
    expect(isCompleted(view)).toBe(false);
  });

  it('a comment view reused for a task toggles completion when its marker is clicked', async () => {
    const view = await makeEditor('<!-- ::comment:: Needs more detail -->');
    reuseViewAs(view, 'task');

    click(markerOf(view));

    expect(isCompleted(view)).toBe(true);
    expect(isAnnotationEditPopupOpen()).toBe(false);
    // And its marker now advertises itself as a checkbox.
    expect(markerOf(view).style.cursor).toBe('pointer');
  });

  it('a comment view reused for a collapsed task opens the edit popup from the marker instead of toggling', async () => {
    const view = await makeEditor('<!-- ::comment:: Needs more detail -->');
    reuseViewAs(view, 'task');
    // The task is collapsed; comments stay inline. The collapsed check must look at the TASK's display mode.
    setAnnotationDisplayModes({ task: 'collapsed', comment: 'inline' });

    click(markerOf(view));

    expect(isAnnotationEditPopupOpen()).toBe(true);
    expect(isCompleted(view)).toBe(false);
  });
});
