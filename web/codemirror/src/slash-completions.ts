// Custom slash menu plugin for CodeMirror — matches Milkdown's visual appearance
// Uses shared slash-menu.css classes for consistent styling between editors

import { type EditorView, ViewPlugin, type ViewUpdate } from '@codemirror/view';
import { describeError } from '../../shared/log-safe';
import '../../shared/slash-menu.css';
import { insertEquationDialog } from '../../shared/equation-dialog';
import { recomputeAndPushWebPopupState } from '../../shared/escape-ladder';
import { insertFootnoteReplacingRange, openCAYWPicker } from './api';
import { setPendingSlashUndo } from './editor-state';
import { dispatchAsTyping } from './typing-rebase';

/** Route diagnostic messages through the WKWebView errorHandler bridge.
 *  JS console.log/error are NOT bridged to Xcode — this is the only visible channel. */
function slashLog(...args: unknown[]) {
  const msg = args
    .map((a) => {
      if (a instanceof Error) return describeError(a);
      if (typeof a === 'string') return a;
      return JSON.stringify(a);
    })
    .join(' ');
  (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
    type: 'slash-diag',
    message: msg,
  });
}

// === Slash command definitions (same order as Milkdown) ===
interface SlashCommand {
  label: string;
  description: string;
  apply: (view: EditorView, from: number, to: number) => void;
  disabledInsideTable?: boolean; // If true, hidden when current line looks like a table row
}

/** Helper: replace the /command text with a heading transformation */
function applyHeading(view: EditorView, from: number, to: number, level: number) {
  const line = view.state.doc.lineAt(from);
  const slashPosInLine = from - line.from;
  const matchedLength = to - from;
  const textBeforeSlash = line.text.slice(0, slashPosInLine);
  const textAfterCommand = line.text.slice(slashPosInLine + matchedLength);
  const cleanBefore = textBeforeSlash.replace(/^#+\s*/, '');
  const combinedText = (cleanBefore + textAfterCommand).trim();
  const prefix = '#'.repeat(level);
  dispatchAsTyping(view, {
    changes: { from: line.from, to: line.to, insert: `${prefix} ${combinedText}` },
  });
  setPendingSlashUndo(true);
}

/** Helper: replace the /command text with a line prefix (bullet, number, quote) */
function applyLinePrefix(view: EditorView, from: number, to: number, prefix: string) {
  const line = view.state.doc.lineAt(from);
  const slashPosInLine = from - line.from;
  const matchedLength = to - from;
  const textBeforeSlash = line.text.slice(0, slashPosInLine);
  const textAfterCommand = line.text.slice(slashPosInLine + matchedLength);
  const combinedText = (textBeforeSlash + textAfterCommand).trim();
  dispatchAsTyping(view, {
    changes: { from: line.from, to: line.to, insert: `${prefix}${combinedText}` },
  });
  setPendingSlashUndo(true);
}

// Exported for slash-command-parity.test.ts, which compares this list against Milkdown's.
export const slashCommands: SlashCommand[] = [
  {
    label: '/break',
    description: 'Insert Section Break',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '<!-- ::break:: -->\n\n' } });
      setPendingSlashUndo(true);
    },
  },
  { label: '/h1', description: 'Heading 1', apply: (v, f, t) => applyHeading(v, f, t, 1) },
  { label: '/h2', description: 'Heading 2', apply: (v, f, t) => applyHeading(v, f, t, 2) },
  { label: '/h3', description: 'Heading 3', apply: (v, f, t) => applyHeading(v, f, t, 3) },
  { label: '/h4', description: 'Heading 4', apply: (v, f, t) => applyHeading(v, f, t, 4) },
  { label: '/h5', description: 'Heading 5', apply: (v, f, t) => applyHeading(v, f, t, 5) },
  { label: '/h6', description: 'Heading 6', apply: (v, f, t) => applyHeading(v, f, t, 6) },
  { label: '/bullet', description: 'Bullet list', apply: (v, f, t) => applyLinePrefix(v, f, t, '- ') },
  { label: '/number', description: 'Numbered list', apply: (v, f, t) => applyLinePrefix(v, f, t, '1. ') },
  { label: '/quote', description: 'Blockquote', apply: (v, f, t) => applyLinePrefix(v, f, t, '> ') },
  {
    label: '/code',
    description: 'Code block',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '```\n\n```' }, selection: { anchor: from + 4 } });
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/link',
    description: 'Insert link',
    apply: (view, from, to) => {
      dispatchAsTyping(view, {
        changes: { from, to, insert: '[link text](url)' },
        selection: { anchor: from + 1, head: from + 10 },
      });
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/highlight',
    description: 'Toggle highlight',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '' } });
      window.FinalFinal.toggleHighlight();
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/task',
    description: 'Insert task annotation',
    apply: (view, from, to) => {
      dispatchAsTyping(view, {
        changes: { from, to, insert: '<!-- ::task:: [ ]  -->' },
        selection: { anchor: from + 17 },
      });
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/comment',
    description: 'Insert comment annotation',
    apply: (view, from, to) => {
      dispatchAsTyping(view, {
        changes: { from, to, insert: '<!-- ::comment::  -->' },
        selection: { anchor: from + 17 },
      });
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/reference',
    description: 'Insert reference annotation',
    apply: (view, from, to) => {
      dispatchAsTyping(view, {
        changes: { from, to, insert: '<!-- ::reference::  -->' },
        selection: { anchor: from + 19 },
      });
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/footnote',
    description: 'Insert footnote',
    apply: (_view, from, to) => {
      insertFootnoteReplacingRange(from, to);
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/image',
    description: 'Insert image from file',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '' } });
      (window as any).webkit?.messageHandlers?.requestImagePicker?.postMessage(null);
    },
  },
  {
    label: '/cite',
    description: 'Insert citation from Zotero',
    apply: (_view, from, to) => {
      openCAYWPicker(from, to);
    },
  },
  {
    label: '/table',
    description: 'Insert table',
    disabledInsideTable: true,
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '' } });
      const fn = (window as any).FinalFinal?.insertTable;
      if (typeof fn === 'function') fn(3, 2);
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/format-table',
    description: 'Format table columns',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '' } });
      (window as any).FinalFinal?.formatTable?.();
      setPendingSlashUndo(true);
    },
  },
  {
    label: '/equation',
    description: 'Insert math equation',
    apply: (view, from, to) => {
      dispatchAsTyping(view, { changes: { from, to, insert: '' } });
      // Open the Swift equation dialog — do NOT inject $$ directly (setContent escapes $)
      insertEquationDialog();
      // No pendingSlashUndo — dialog is async
    },
  },
];

// === Custom slash menu ViewPlugin ===

/** See `SlashMenuPlugin`'s constructor/destroy for how this is kept current. */
let activeSlashMenuInstance: SlashMenuPlugin | null = null;

/** Whether the slash-command menu is currently open with items to act on -- read by
 * dismissTopLayer (codemirror/src/main.ts) as the innermost check in the Esc ladder. */
export function isSlashMenuOpen(): boolean {
  return activeSlashMenuInstance?.isOpenForLadder ?? false;
}

/** Dismisses the slash-command menu. Called from dismissTopLayer when `isSlashMenuOpen()`. */
export function dismissSlashMenu(): void {
  activeSlashMenuInstance?.dismissForLadder();
}

class SlashMenuPlugin {
  private menuEl: HTMLElement | null = null;
  private selectedIndex = 0;
  private filteredCommands: SlashCommand[] = [];
  private slashFrom = 0; // Position of the `/` in the doc
  private slashTo = 0; // End position of the matched text
  private isVisible = false;

  constructor(private view: EditorView) {
    slashLog('[SlashMenu] Plugin constructed');
    this.handleKeydown = this.handleKeydown.bind(this);
    document.addEventListener('keydown', this.handleKeydown, true);
    // Module-level singleton reference for the shared Esc ladder's dismissTopLayer (UX
    // contract §6) -- see `isSlashMenuOpen`/`dismissSlashMenu` below. In practice exactly one
    // CodeMirror instance exists per WebView, mirroring Milkdown's own module-level
    // slashMenuElement/slashProviderInstance singletons.
    activeSlashMenuInstance = this;
  }

  /** Whether the menu is open with items to act on -- read by `isSlashMenuOpen()`. */
  get isOpenForLadder(): boolean {
    return this.isVisible && this.filteredCommands.length > 0;
  }

  /** Dismisses the menu -- called by `dismissSlashMenu()`. */
  dismissForLadder(): void {
    this.hide();
  }

  update(update: ViewUpdate) {
    try {
      if (!update.docChanged && !update.selectionSet) return;
      slashLog('[SlashMenu] update() called, docChanged:', update.docChanged, 'selectionSet:', update.selectionSet);

      const { head } = update.view.state.selection.main;
      const line = update.view.state.doc.lineAt(head);
      const textBefore = update.view.state.sliceDoc(line.from, head);

      // Match `/` followed by optional word chars at end of text
      const slashMatch = textBefore.match(/\/(\w*)$/);
      // t-561c4083: lengths only. This runs on every keystroke and caret move; the line being typed must not reach the log.
      slashLog(
        '[SlashMenu] textBefore',
        `len=${textBefore.length} slashMatch=${slashMatch !== null} queryLen=${slashMatch ? slashMatch[1].length : 0}`
      );
      if (slashMatch) {
        const slashPos = textBefore.length - slashMatch[0].length;
        const query = slashMatch[1].toLowerCase();
        this.slashFrom = line.from + slashPos;
        this.slashTo = head;
        this.selectedIndex = 0;

        const insideTable = line.text.trimStart().startsWith('|');
        this.filteredCommands = slashCommands.filter((cmd) => {
          if (!cmd.label.toLowerCase().startsWith(`/${query}`)) return false;
          if (insideTable && cmd.disabledInsideTable) return false;
          return true;
        });

        if (this.filteredCommands.length > 0) {
          this.show();
          this.renderItems();
          // Defer layout reads — coordsAtPos and defaultLineHeight call
          // readMeasured(), which throws during update() (updateState == 2).
          // Use requestMeasure to schedule reads after the update cycle.
          this.view.requestMeasure({
            read: (view) => ({
              coords: view.coordsAtPos(this.slashFrom),
              lineHeight: view.defaultLineHeight,
            }),
            write: (measured) => {
              slashLog('[SlashMenu] position() coords:', measured.coords, 'slashFrom:', this.slashFrom);
              if (!measured.coords) return;
              const menu = this.ensureMenu();
              menu.style.left = `${measured.coords.left}px`;
              menu.style.top = `${measured.coords.bottom + measured.lineHeight * 0.1}px`;
            },
          });
        } else {
          this.hide();
        }
      } else {
        this.hide();
      }
    } catch (e) {
      slashLog('[SlashMenu] update error:', describeError(e));
    }
  }

  destroy() {
    slashLog('[SlashMenu] Plugin DESTROYED');
    document.removeEventListener('keydown', this.handleKeydown, true);
    if (this.menuEl) {
      this.menuEl.remove();
      this.menuEl = null;
    }
    if (activeSlashMenuInstance === this) {
      activeSlashMenuInstance = null;
    }
  }

  private ensureMenu(): HTMLElement {
    if (!this.menuEl) {
      this.menuEl = document.createElement('div');
      this.menuEl.className = 'slash-menu';
      this.menuEl.setAttribute('data-show', 'false');

      // Prevent clicks from stealing editor focus
      this.menuEl.addEventListener('mousedown', (e) => e.preventDefault());

      document.body.appendChild(this.menuEl);
    }
    return this.menuEl;
  }

  private show() {
    slashLog('[SlashMenu] show() called');
    const menu = this.ensureMenu();
    menu.setAttribute('data-show', 'true');
    this.isVisible = true;
    recomputeAndPushWebPopupState(); // t-784ff3aa: push the moment this menu opens
  }

  private hide() {
    if (this.menuEl) {
      this.menuEl.setAttribute('data-show', 'false');
    }
    this.isVisible = false;
    this.selectedIndex = 0;
    this.filteredCommands = [];
    recomputeAndPushWebPopupState(); // t-784ff3aa: push the moment this menu closes
  }

  private renderItems() {
    const menu = this.ensureMenu();

    // Clear existing content
    while (menu.firstChild) {
      menu.removeChild(menu.firstChild);
    }

    if (this.filteredCommands.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'slash-menu-empty';
      empty.textContent = 'No commands found';
      menu.appendChild(empty);
      return;
    }

    this.filteredCommands.forEach((cmd, i) => {
      const item = document.createElement('div');
      item.className = `slash-menu-item${i === this.selectedIndex ? ' selected' : ''}`;
      item.dataset.index = String(i);

      const labelSpan = document.createElement('span');
      labelSpan.className = 'slash-menu-item-label';
      labelSpan.textContent = cmd.label;

      const descSpan = document.createElement('span');
      descSpan.className = 'slash-menu-item-description';
      descSpan.textContent = cmd.description;

      item.appendChild(labelSpan);
      item.appendChild(descSpan);

      item.addEventListener('click', () => {
        this.executeCommand(i);
      });
      item.addEventListener('mouseenter', () => {
        this.selectedIndex = i;
        this.updateSelection();
      });

      menu.appendChild(item);
    });
  }

  private updateSelection() {
    if (!this.menuEl) return;
    const items = this.menuEl.querySelectorAll('.slash-menu-item');
    items.forEach((item, i) => {
      item.classList.toggle('selected', i === this.selectedIndex);
    });
  }

  private executeCommand(index: number) {
    if (index >= this.filteredCommands.length) return;
    const cmd = this.filteredCommands[index];
    cmd.apply(this.view, this.slashFrom, this.slashTo);
    this.hide();
  }

  private handleKeydown(e: KeyboardEvent) {
    if (!this.isVisible || this.filteredCommands.length === 0) return;

    if (e.key === 'ArrowDown') {
      e.preventDefault();
      e.stopPropagation();
      this.selectedIndex = (this.selectedIndex + 1) % this.filteredCommands.length;
      this.updateSelection();
      this.scrollToSelected();
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      e.stopPropagation();
      this.selectedIndex = (this.selectedIndex - 1 + this.filteredCommands.length) % this.filteredCommands.length;
      this.updateSelection();
      this.scrollToSelected();
    } else if (e.key === 'Enter' || e.key === 'Tab') {
      e.preventDefault();
      e.stopPropagation();
      this.executeCommand(this.selectedIndex);
    }
    // Escape is deliberately NOT handled here (moved to dismissSlashMenu, called from the
    // shared Esc ladder's dismissTopLayer -- UX contract §6): this handler is a document-level
    // CAPTURE listener, and preventDefault()+stopPropagation() here would stop the event from
    // ever reaching the ladder's bubble-phase `document` listener, leaving Swift's watchdog
    // with no report to resolve.
  }

  private scrollToSelected() {
    if (!this.menuEl) return;
    const selectedItem = this.menuEl.querySelector('.slash-menu-item.selected');
    if (selectedItem) {
      selectedItem.scrollIntoView({ block: 'nearest' });
    }
  }
}

export const slashMenuPlugin = ViewPlugin.fromClass(SlashMenuPlugin);
