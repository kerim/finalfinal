// Math Edit Popup for Milkdown
// Floating popup for editing LaTeX equations with live KaTeX preview.
// Mirrors citation-edit-popup.ts: monospace input + live preview + blur-timeout commit.

import type { EditorView } from '@milkdown/kit/prose/view';
import katex from 'katex';
import { recomputeAndPushWebPopupState } from '../../shared/escape-ladder';
import { positionPopup } from '../../shared/position-popup';
import { buildMathDeleteTransaction } from './math-delete';

// Module-level singleton state
let editPopup: HTMLElement | null = null;
let editInput: HTMLTextAreaElement | null = null;
let editPreview: HTMLElement | null = null;
let editingNodePos: number | null = null;
let editingView: EditorView | null = null;
let editingIsDisplay = false;
// Which equation the popup was opened on: its node type and its LaTeX at that moment. Delete Equation only removes the node found at
// `editingNodePos` if it still is that equation (see deleteEquation()).
let editingNodeTypeName: string | null = null;
let editingNodeLatex: string | null = null;
let blurTimeout: ReturnType<typeof setTimeout> | null = null;

// Create the popup structure (singleton, reused)
function createEditPopup(): HTMLElement {
  if (editPopup) return editPopup;

  const popup = document.createElement('div');
  popup.className = 'ff-math-edit-popup';
  popup.style.cssText = `
    position: fixed;
    z-index: 10000;
    background: var(--editor-bg, #fff);
    border: 1px solid var(--editor-selection, rgba(128,128,128,0.25));
    border-radius: 6px;
    padding: 8px;
    box-shadow: 0 4px 12px rgba(0,0,0,0.15);
    min-width: 280px;
    max-width: min(420px, calc(100vw - 16px));
    display: none;
  `;

  // Monospace textarea for LaTeX input
  const textarea = document.createElement('textarea');
  textarea.className = 'ff-math-edit-input';
  textarea.spellcheck = false;
  textarea.rows = 3;
  textarea.style.cssText = `
    width: 100%;
    padding: 6px 8px;
    border: 1px solid var(--editor-selection, rgba(128,128,128,0.25));
    border-radius: 4px;
    font-family: monospace;
    font-size: 13px;
    background: var(--editor-bg, #fff);
    color: var(--editor-text, #1a1a1a);
    box-sizing: border-box;
    resize: vertical;
  `;

  // Live KaTeX preview area
  const preview = document.createElement('div');
  preview.className = 'ff-math-edit-preview';
  preview.style.cssText = `
    margin-top: 6px;
    padding: 12px;
    background: var(--editor-bg, #fff);
    color: var(--editor-text, #1a1a1a);
    border: 1px solid var(--editor-selection, rgba(128,128,128,0.25));
    border-radius: 4px;
    font-size: 1.15em;
    min-height: 44px;
    overflow-x: auto;
    text-align: center;
  `;

  // Keyboard hint
  const hint = document.createElement('div');
  hint.textContent = 'Enter to save • Escape to cancel';
  hint.style.cssText = `
    margin-top: 6px;
    font-size: 11px;
    color: var(--editor-muted, #888);
    text-align: center;
  `;

  // "Delete Equation" button -- same styling/hover convention as annotation-edit-popup.ts's "Delete Annotation" and
  // citation-edit-popup.ts's "Delete Citation" (hardcoded danger colours: no themed danger variable exists yet).
  const deleteButton = document.createElement('button');
  deleteButton.type = 'button';
  deleteButton.textContent = 'Delete Equation';
  deleteButton.className = 'ff-math-delete-button';
  deleteButton.style.cssText = `
    width: 100%;
    margin-top: 6px;
    padding: 6px 8px;
    border: 1px solid #c00;
    border-radius: 4px;
    background: var(--editor-bg, #fff);
    color: #c00;
    cursor: pointer;
    font-size: 13px;
    font-weight: 500;
    user-select: none;
    -webkit-user-select: none;
  `;
  deleteButton.addEventListener('mouseenter', () => {
    deleteButton.style.background = '#c00';
    deleteButton.style.color = '#fff';
  });
  deleteButton.addEventListener('mouseleave', () => {
    deleteButton.style.background = 'var(--editor-bg, #fff)';
    deleteButton.style.color = '#c00';
  });
  deleteButton.addEventListener('click', (e) => {
    e.preventDefault();
    e.stopPropagation();
    deleteEquation();
  });
  // Escape cancels from the button too (the field's own handler only hears the field).
  deleteButton.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      cancelEdit();
    }
  });

  popup.appendChild(textarea);
  popup.appendChild(preview);
  popup.appendChild(deleteButton);
  popup.appendChild(hint);

  // Live preview on input
  textarea.addEventListener('input', () => {
    renderPreview(textarea.value);
  });

  // Enter commits, Escape cancels (Shift+Enter inserts newline in textarea)
  textarea.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault();
      commitEdit(textarea.value);
    } else if (e.key === 'Escape') {
      e.preventDefault();
      cancelEdit();
    }
  });

  // Blur-timeout commit (150ms guard — same as citation-edit-popup.ts:229-240). Focus moving between the field and the Delete
  // Equation button (Tab, Shift-Tab) stays inside the popup, so it neither commits nor closes; focus leaving the popup from
  // EITHER control commits and closes, the same way.
  const commitWhenFocusLeaves = (e: FocusEvent) => {
    const next = e.relatedTarget as Node | null;
    if (next && popup.contains(next)) return;
    if (blurTimeout) clearTimeout(blurTimeout);
    blurTimeout = setTimeout(() => {
      if (editPopup?.style.display !== 'none') {
        commitEdit(textarea.value);
      }
    }, 150);
  };
  const cancelPendingCommit = () => {
    if (blurTimeout) {
      clearTimeout(blurTimeout);
      blurTimeout = null;
    }
  };
  textarea.addEventListener('blur', commitWhenFocusLeaves);
  deleteButton.addEventListener('blur', commitWhenFocusLeaves);
  textarea.addEventListener('focus', cancelPendingCommit);
  deleteButton.addEventListener('focus', cancelPendingCommit);

  // A press on the popup's own chrome (the button, the preview) must not pull focus out of the field: WebKit gives a clicked button no
  // focus, so the field's blur would otherwise commit and close the popup mid-click, before the click lands.
  popup.addEventListener('mousedown', (e) => {
    if (e.target !== textarea) e.preventDefault();
  });

  editPopup = popup;
  editInput = textarea;
  editPreview = preview;

  document.body.appendChild(popup);
  return popup;
}

function renderPreview(latex: string): void {
  if (!editPreview) return;
  const trimmed = latex.trim();
  if (!trimmed) {
    editPreview.textContent = 'Enter LaTeX…';
    editPreview.style.color = 'var(--editor-muted, #888)';
    return;
  }
  try {
    katex.render(trimmed, editPreview, {
      displayMode: editingIsDisplay,
      throwOnError: true,
      output: 'html',
    });
    editPreview.style.color = '';
  } catch (err: any) {
    editPreview.textContent = err?.message || 'Parse error';
    editPreview.style.color = '#e5484d';
  }
}

export function showMathEditPopup(pos: number, view: EditorView, latex: string, isDisplay: boolean): void {
  // Commit any open edit first
  if (editingNodePos !== null && editingView && editInput) {
    commitEdit(editInput.value);
  }

  editingNodePos = pos;
  editingView = view;
  editingIsDisplay = isDisplay;
  editingNodeTypeName = isDisplay ? 'math_display' : 'math_inline';
  editingNodeLatex = latex;

  const popup = createEditPopup();
  const input = editInput!;

  input.value = latex;
  popup.style.display = 'block';
  recomputeAndPushWebPopupState(); // t-784ff3aa: push the moment this popup opens
  renderPreview(latex);

  // Position relative to the node (coordsAtPos can throw for out-of-bounds pos)
  let coords: { left: number; top: number; bottom: number; right: number };
  try {
    coords = view.coordsAtPos(pos);
  } catch {
    // Fall back to center of viewport
    coords = {
      left: window.innerWidth / 2,
      top: window.innerHeight / 2,
      bottom: window.innerHeight / 2,
      right: window.innerWidth / 2,
    };
  }
  positionPopup(popup, coords);

  input.focus();
  input.select();
}

function commitEdit(newLatex: string): void {
  const pos = editingNodePos;
  const view = editingView;
  const isDisplay = editingIsDisplay;

  if (pos === null || !view) {
    hidePopup();
    return;
  }

  const latex = newLatex.trim();
  const typeName = isDisplay ? 'math_display' : 'math_inline';
  const currentNode = view.state.doc.nodeAt(pos);

  if (currentNode && currentNode.type.name === typeName) {
    const tr = view.state.tr.setNodeMarkup(pos, undefined, { latex });
    view.dispatch(tr);
  }

  hidePopup();
  view.focus();
}

// Delete Equation: one transaction, no confirmation, undone by the editor's own undo (UX contract §3, tier 1).
function deleteEquation(): void {
  // Cancel any pending blur commit first -- the click may have blurred the field, and a competing commitEdit() must not run.
  if (blurTimeout) {
    clearTimeout(blurTimeout);
    blurTimeout = null;
  }

  // Capture before hidePopup() clears the module-level editing state.
  const pos = editingNodePos;
  const view = editingView;
  const typeName = editingNodeTypeName;
  const latex = editingNodeLatex;

  hidePopup();

  if (pos !== null && view) {
    // `pos` was captured when the popup opened and the document may have changed since. Look at the node that is at `pos` now and delete
    // it only if it still is the equation the popup was opened on (same node type, same LaTeX); if something else sits there now, delete
    // nothing and just close the popup, rather than taking out an unrelated equation.
    const current = view.state.doc.nodeAt(pos);
    if (current && current.type.name === typeName && current.attrs.latex === latex) {
      const tr = buildMathDeleteTransaction(view.state, pos);
      if (tr) view.dispatch(tr);
    }
    view.focus();
  }
}

function cancelEdit(): void {
  const view = editingView;
  hidePopup();
  view?.focus();
}

/** Whether the math edit popup is currently displayed -- see citation-edit-popup.ts's
 * `isCitationEditPopupOpen` doc comment for why this is a defense-in-depth fallback. */
export function isMathEditPopupOpen(): boolean {
  return !!editPopup && editPopup.style.display !== 'none';
}

/** Cancels the math edit, discarding any in-progress change. Exported for dismissTopLayer. */
export function cancelMathEdit(): void {
  cancelEdit();
}

function hidePopup(): void {
  if (editPopup) {
    editPopup.style.display = 'none';
  }
  if (blurTimeout) {
    clearTimeout(blurTimeout);
    blurTimeout = null;
  }
  editingNodePos = null;
  editingView = null;
  editingIsDisplay = false;
  editingNodeTypeName = null;
  editingNodeLatex = null;
  recomputeAndPushWebPopupState(); // t-784ff3aa: push the moment this popup closes
}
