// Block Sync Plugin for tracking changes to blocks
// Tracks inserts, updates, and deletes via ProseMirror transactions
// Pending changes go to Swift as numbered reports (report-outbox.ts), which take them from here; the routes' drains use getBlockChanges()

import { schemaCtx, serializerCtx } from '@milkdown/kit/core';
import type { Ctx } from '@milkdown/kit/ctx';
import type { Mark, Node, Schema } from '@milkdown/kit/prose/model';
import { Plugin, PluginKey, type Transaction } from '@milkdown/kit/prose/state';
import { Mapping } from '@milkdown/kit/prose/transform';
import type { EditorView } from '@milkdown/kit/prose/view';
import { $prose } from '@milkdown/kit/utils';
import { type Align, formatTable, type ParsedTable } from '../../shared/format-table';
import { describeError } from '../../shared/log-safe';
import { getAllBlockIds, getBlockIdZoomMode, getManagedBlockIds, SYNC_DIAG_DETAIL } from './block-id-plugin';
import type { CitationAttrs } from './citation-plugin';
import { serializeCitation } from './citation-plugin';
import {
  applyOps,
  type BlockOp,
  drainUnderCover,
  noteDetected as noteReportDetected,
  noteSettled as noteReportSettled,
  setRealMapsProbe,
} from './report-outbox';
import { cleanupSerializedMarkdown } from './serialized-markdown-cleanup';
import { isSourceModeEnabled } from './source-mode-plugin';
import { syncLog } from './sync-debug';
import { isTraceTypingOn, noteRebuildReplacedPending } from './typing-trace';

export const blockSyncPluginKey = new PluginKey<BlockSyncPluginState>('block-sync');

// Block types that are synced (top-level only — no list_item)
const SYNC_BLOCK_TYPES = new Set([
  'paragraph',
  'heading',
  'bullet_list',
  'ordered_list',
  'blockquote',
  'code_block',
  'hr',
  'section_break',
  'table',
  'figure',
  'math_display',
]);

// Types for block changes
export interface BlockUpdate {
  id: string;
  textContent?: string;
  markdownFragment?: string;
  headingLevel?: number;
  /** The editor node's own type (same strings as BlockInsert.blockType), so Swift can store a paragraph turned into
   * a list (or back) as one. Swift applies it only within paragraph/lists/blockquote/code/table. */
  blockType?: string;
}

export interface BlockInsert {
  tempId: string;
  blockType: string;
  textContent: string;
  markdownFragment: string;
  headingLevel?: number;
  afterBlockId?: string;
  atDocumentStart?: boolean;
  /** The first top-level block after this one that Swift already has a row for: a real (non-`temp-`) id that is not Notes or
   * Bibliography (`getManagedBlockIds`). Two uses:
   *  - the zoomed view's first block (t-ef12ff75): it has no block before it (no `afterBlockId`) and zoom mode never claims
   *    `atDocumentStart`, so Swift puts it just before this block (here the managed set is not consulted, as before);
   *  - every other insert (t-e983bc1f / t-c51215b8, plan v2 F1): set ALONGSIDE `afterBlockId`. Swift uses it only when the
   *    `afterBlockId` has no row (an unresolved temp id, or a real id deleted with no tombstone): the block then goes just before
   *    this neighbour instead of after Notes at the end of the book, or being dropped. Undefined when no such block follows. */
  beforeBlockId?: string;
}

export interface BlockChanges {
  updates: BlockUpdate[];
  inserts: BlockInsert[];
  deletes: string[];
}

interface BlockSyncPluginState {
  // Snapshot of blocks from last sync
  lastSnapshot: Map<string, BlockSnapshot>;
  // Pending changes since last getBlockChanges() call
  pendingUpdates: Map<string, BlockUpdate>;
  pendingInserts: Map<string, BlockInsert>;
  pendingDeletes: Set<string>;
}

export interface BlockSnapshot {
  id: string;
  pos: number;
  blockType: string;
  textContent: string;
  nodeSize: number; // Detect atom node add/remove (citations)
  headingLevel?: number;
  node: Node; // Store node reference for markdown serialization
  /** The list nodes directly before this one at the top level of the document, in order (empty unless this block is a list, and
   * then empty unless a list or lists come right before it). Every top-level node counts, not only the blocks that are rows: any
   * node that is not a list ends the run, exactly as in the whole document. Needed because the whole-document text of a list
   * depends on the list before it (the other bullet), see `blockMarkdownFragment`. */
  listRunBefore: readonly Node[];
  /** `listRunBefore`'s count and node types as one string, so a list whose own node is unchanged is still seen as changed when the
   * run before it changed (a block between two lists was deleted). */
  listRunSignature: string;
  _cachedMarkdown: string | null; // Lazily computed markdown fragment
}

/** Get or compute the markdown fragment for a snapshot (lazy + cached) */
function getMarkdownFragment(snapshot: BlockSnapshot): string {
  if (snapshot._cachedMarkdown === null) {
    snapshot._cachedMarkdown = blockMarkdownFragment(snapshot.node, snapshot.listRunBefore);
  }
  return snapshot._cachedMarkdown;
}

// Current state for external access
// Note: Cleared when editor is destroyed via resetBlockSyncState()
let currentState: BlockSyncPluginState | null = null;

// Pause flag to suppress change detection during programmatic content replacement
let syncPaused = false;

/**
 * Pause or resume sync change detection.
 * Use during setContent/applyBlocks to prevent false insert/delete waves.
 */
export function setSyncPaused(paused: boolean): void {
  syncPaused = paused;
}

// Phase 5 job B3: a report (report-outbox.ts) takes these maps.
setRealMapsProbe(() => currentState);

/** Phase 5: a report is not posted while sync is paused (report-outbox.ts). */
export function isSyncPaused(): boolean {
  return syncPaused;
}

// ---------------------------------------------------------------------------
// Inline mark serialization
//
// Reconstructs markdown mark syntax (link, bold, italic, code, strike, highlight)
// from ProseMirror marks. See docs/plans/markdown-html-links-text-url-majestic-mountain.md
// for the design. This hand converter is no longer what a block change reports:
// `blockMarkdownFragment` (below) writes the stock Milkdown serializer's text for
// the block, the same text the whole-document save writes (t-4eb7bfa9). The hand
// converter stays as the fallback for a block the serializer cannot take (no
// ready editor for the node's schema, or the serializer throws), so a save path
// never drops a block.
//
// Mark names: Milkdown exposes two naming conventions depending on preset/version,
// so each mark accepts a primary name and optional alias. See the plan for the
// full rationale and precedent at `source-mode-plugin.ts:41-56`.
// ---------------------------------------------------------------------------

type CanonicalMarkKey = 'link' | 'strong' | 'emphasis' | 'inlineCode' | 'strike_through' | 'highlight';

const MARK_ALIASES: Record<CanonicalMarkKey, readonly string[]> = {
  link: ['link'],
  strong: ['strong'],
  emphasis: ['emphasis', 'em'],
  inlineCode: ['inlineCode', 'code_inline'],
  strike_through: ['strike_through', 'strikethrough'],
  highlight: ['highlight'],
};

/** Per-mark delimiter strings. Link's close is a function because href/title escape into it. */
const MARK_DELIMITERS: Record<CanonicalMarkKey, { open: string; close: string | ((mark: Mark) => string) }> = {
  link: {
    open: '[',
    close: (mark) => {
      const attrs = mark.attrs as { href?: string; title?: string };
      const href = escapeHref(attrs.href || '');
      const title = attrs.title ? ` "${escapeTitle(attrs.title)}"` : '';
      return `](${href}${title})`;
    },
  },
  highlight: { open: '==', close: '==' },
  strong: { open: '**', close: '**' },
  emphasis: { open: '*', close: '*' },
  strike_through: { open: '~~', close: '~~' },
  inlineCode: { open: '`', close: '`' }, // exclusive; not opened via openFor/closeFor
};

// Outermost-first rank for sort ordering. `inlineCode` is exclusive — not in the stack.
const MARK_RANK: Record<CanonicalMarkKey, number> = {
  link: 0,
  highlight: 1,
  strong: 2,
  emphasis: 3,
  strike_through: 4,
  inlineCode: -1, // unused; exclusive path bypasses the sort
};

// Flat alias → canonical-key lookup, precomputed once to avoid Object.entries scans on the hot path.
const CANONICAL_BY_NAME: Readonly<Record<string, CanonicalMarkKey>> = (() => {
  const map: Record<string, CanonicalMarkKey> = {};
  for (const [key, aliases] of Object.entries(MARK_ALIASES) as [CanonicalMarkKey, readonly string[]][]) {
    for (const alias of aliases) map[alias] = key;
  }
  return map;
})();

function isCodeMark(mark: Mark): boolean {
  return CANONICAL_BY_NAME[mark.type.name] === 'inlineCode';
}

/** Percent-encode href characters that would break CommonMark parsing. */
export function escapeHref(href: string): string {
  return href
    .replace(/\\/g, '%5C')
    .replace(/\(/g, '%28')
    .replace(/\)/g, '%29')
    .replace(/ /g, '%20')
    .replace(/</g, '%3C')
    .replace(/>/g, '%3E')
    .replace(/"/g, '%22');
}

/** Escape the link title portion: backslashes and double-quotes only. */
export function escapeTitle(title: string): string {
  return title.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

/**
 * Pad code-span inner text when it starts or ends with a backtick
 * (CommonMark requires spaces in that case to disambiguate the delimiter).
 * @deprecated — use codeSpanFor() which handles internal backtick sequences
 */
export function padCodeSpan(text: string): string {
  let inner = text;
  if (inner.startsWith('`')) inner = ` ${inner}`;
  if (inner.endsWith('`')) inner = `${inner} `;
  return inner;
}

/**
 * Build a CommonMark-correct code span for arbitrary inline-code content.
 * Implements §6.1: delimiter length = longest internal backtick run + 1;
 * space-pads when content starts or ends with a backtick so the delimiter
 * and content backtick are never adjacent (the parser strips those spaces).
 */
export function codeSpanFor(text: string): string {
  // Fast path for the common case: content has no backticks at all.
  // Skips the regex scan and String.repeat allocation that fire on every code-mark text node.
  if (!text.includes('`')) return `\`${text}\``;
  let maxRun = 0;
  for (const m of text.matchAll(/`+/g)) {
    if (m[0].length > maxRun) maxRun = m[0].length;
  }
  const delim = '`'.repeat(maxRun + 1);
  const inner = text.startsWith('`') || text.endsWith('`') ? ` ${text} ` : text;
  return `${delim}${inner}${delim}`;
}

/**
 * Escape inline text. Minimal — see plan for rationale. The leading-char
 * escapes (for `#` / `[^N]:`) apply only to the first text segment of a
 * paragraph, to prevent re-parse-as-heading / re-parse-as-footnote-def.
 */
export function escapeInlineText(text: string, opts: { insideLink: boolean; applyLeadingEscape: boolean }): string {
  let result = text.replace(/\\/g, '\\\\');
  if (opts.insideLink) {
    result = result.replace(/\[/g, '\\[').replace(/\]/g, '\\]');
  }
  if (opts.applyLeadingEscape) {
    result = result.replace(/^(#+\s)/, '\\$1');
    result = result.replace(/^(\[\^\d+\]:)/, '\\$1');
  }
  return result;
}

function openFor(mark: Mark): string {
  const key = CANONICAL_BY_NAME[mark.type.name];
  return key ? MARK_DELIMITERS[key].open : '';
}

function closeFor(mark: Mark): string {
  const key = CANONICAL_BY_NAME[mark.type.name];
  if (!key) return '';
  const close = MARK_DELIMITERS[key].close;
  return typeof close === 'function' ? close(mark) : close;
}

/** Canonical outermost-first comparator for non-code marks. Unknown marks sort last. */
function compareByCanonicalOrder(a: Mark, b: Mark): number {
  const ai = CANONICAL_BY_NAME[a.type.name];
  const bi = CANONICAL_BY_NAME[b.type.name];
  return (ai ? MARK_RANK[ai] : Number.MAX_SAFE_INTEGER) - (bi ? MARK_RANK[bi] : Number.MAX_SAFE_INTEGER);
}

/**
 * Return the known non-code marks of a text node, aligned with the current
 * `active` stack so that marks already open keep their relative order. New
 * marks are appended in canonical order. This mirrors prosemirror-markdown's
 * "mixable mark reorder" step and maximizes the shared prefix with `active`,
 * avoiding spurious close-reopen churn for cases like `**bold [link] bold**`.
 */
function alignedKnownNonCodeMarks(marks: readonly Mark[], active: readonly Mark[]): Mark[] {
  const known = marks.filter((m) => {
    const key = CANONICAL_BY_NAME[m.type.name];
    return key !== undefined && key !== 'inlineCode';
  });
  const inBoth: Mark[] = [];
  for (const a of active) {
    const match = known.find((m) => m.eq(a));
    if (match) inBoth.push(match);
  }
  const newOnes = known.filter((m) => !active.some((a) => a.eq(m)));
  newOnes.sort(compareByCanonicalOrder);
  return [...inBoth, ...newOnes];
}

// Module-scoped one-time-warn set for unknown marks.
const _warnedUnknownMarks = new Set<string>();
function warnUnknownMark(name: string): void {
  if (!_warnedUnknownMarks.has(name)) {
    _warnedUnknownMarks.add(name);
    // eslint-disable-next-line no-console
    console.warn(`block-sync: unknown mark "${name}" — emitting text without delimiters`);
  }
}

/**
 * Fail loud at plugin init if the editor schema is missing all aliases for any
 * mark we expect to serialize. Safer than silently dropping marks after a
 * future Milkdown upgrade retires one alias.
 */
function assertExpectedMarksRegistered(schema: { marks: Record<string, unknown> }): void {
  const missing: CanonicalMarkKey[] = [];
  for (const [key, aliases] of Object.entries(MARK_ALIASES) as [CanonicalMarkKey, readonly string[]][]) {
    const found = aliases.some((name) => name in schema.marks);
    if (!found) missing.push(key);
  }
  if (missing.length > 0) {
    const detail = missing.map((k) => `${k} (aliases: ${MARK_ALIASES[k].join(', ')})`).join('; ');
    const msg = `block-sync: editor schema is missing expected marks: ${detail}. Check Milkdown plugin loading order.`;
    // eslint-disable-next-line no-console
    console.error(msg);
    throw new Error(msg);
  }
}

/**
 * Block-level node types that can appear NESTED inside a list_item or
 * blockquote (both have "paragraph block*" / "block+" content models, so any
 * `block`-group node — not just paragraphs — can land there) but do NOT
 * themselves recurse via `serializeInlineContent`'s generic container walk.
 * `nodeToMarkdownFragment` already has a correct `case` for every one of
 * these at the TOP level; without this dispatch, `serializeInlineContent`'s
 * container-recursion branch below would treat one as a plain container,
 * find zero text/inline children (they're all atoms or have their own
 * self-contained content model), and silently serialize it as an EMPTY
 * STRING — the confirmed root cause of a pasted image vanishing from a
 * block's persisted `markdownFragment` when it lands nested inside a list
 * item (the deliberate "insert at end of item" placement in
 * `computeCursorAwareInsertPos`/`insert-pos.test.ts` produces exactly this
 * shape — a `figure` as a `list_item`'s second child, sibling to its
 * mandatory-first paragraph).
 *
 * `bullet_list`/`ordered_list` ARE in this set (unlike `list_item`, which
 * correctly stays on the recursive container path below): a nested sub-list
 * has its own marker-generation logic (bullet marker / ordered-list
 * numbering, including the `order`-attribute-driven start number — see
 * `ordered-list-order-plugin.ts`) that only the top-level
 * `case 'bullet_list'`/`case 'ordered_list'` in `nodeToMarkdownFragment`
 * implements; the generic recursive fallback below has none of that and
 * would silently emit the nested list's items with no `-`/`1.` markers at
 * all — this destroyed nested-list numbering/markers on ANY re-save of the
 * containing block, not just an image-paste split. This exclusion was never
 * actually validated against this serialization path: it predates the
 * `order`-attribute plumbing (introduced in commits `5f53c23`, `a85b571`),
 * and every prior "nested lists work" verification
 * (`repro-list-paste.test.ts`) exercised Milkdown's own stock
 * `getMarkdown()`/`toMarkdown` serializers, never `nodeToMarkdownFragment`
 * (this file's hand-rolled serializer — the one that actually persists to
 * SQLite via `getBlockChanges()`). `list_item` genuinely belongs on the
 * recursive path: it has no marker-generation logic of its own (its marker
 * is emitted by its PARENT list, not by recursing into the item itself), so
 * the plain container walk is correct for it.
 *
 * `blockquote` and `heading` are in this set for the identical reason:
 * `blockquote` has its own marker-generation logic (`> ` line-prefixing,
 * applied only in `nodeToMarkdownFragment`'s top-level `case 'blockquote'`),
 * and `heading` has its own (`'#'.repeat(level) + ' '`, applied only in the
 * top-level `case 'heading'`). Neither of those prefixes is reproduced by the
 * generic recursive container walk below, so without this dispatch a
 * blockquote or heading nested inside a list item (or inside another
 * blockquote) would hit the identical failure this set exists to prevent for
 * lists — silently losing its `> ` or `#` marker on re-save via this
 * serializer.
 */
const NESTED_BLOCK_ATOM_TYPES: ReadonlySet<string> = new Set([
  'figure',
  'table',
  'code_block',
  'hr',
  'math_display',
  'section_break',
  'bullet_list',
  'ordered_list',
  'blockquote',
  'heading',
]);

/**
 * Serialize inline content of a node, preserving citation/annotation/footnote
 * atoms AND inline marks (link, strong, emphasis, inlineCode, strike_through,
 * highlight). Unlike `node.textContent` which strips both atoms and marks.
 */
function serializeInlineContent(node: Node): string {
  if (node.isTextblock) {
    const applyLeadingForBlock = node.type.name === 'paragraph';
    const active: Mark[] = []; // stack, outermost first
    const parts: string[] = [];
    // Track whether we're still at the first visible text segment. Flips
    // false after the first non-empty emit (text or atom) within this block.
    let awaitingFirstEmit = applyLeadingForBlock;

    const closeAllActive = () => {
      while (active.length > 0) {
        parts.push(closeFor(active.pop() as Mark));
      }
    };

    node.forEach((child) => {
      if (child.isText) {
        // Hot-path fast exit: plain text with no marks and no active marks is the
        // overwhelming common case while typing. Skip mark alignment / keep-prefix
        // allocations and emit the escaped text directly.
        if (child.marks.length === 0 && active.length === 0) {
          parts.push(escapeInlineText(child.text || '', { insideLink: false, applyLeadingEscape: awaitingFirstEmit }));
          if (child.text && child.text.length > 0) awaitingFirstEmit = false;
          return;
        }

        // Warn once per unknown mark name.
        for (const m of child.marks) {
          if (!CANONICAL_BY_NAME[m.type.name]) warnUnknownMark(m.type.name);
        }

        const codeMark = child.marks.find(isCodeMark);

        // Code mark is exclusive — close ALL active marks, emit code span.
        // Do NOT reopen stashed marks here: the next child's prefix-matching
        // already opens whatever marks it needs, avoiding stray empty-delimiter
        // pairs when the following node has fewer (or no) marks.
        if (codeMark) {
          closeAllActive();
          parts.push(codeSpanFor(child.text || ''));
          if (child.text && child.text.length > 0) awaitingFirstEmit = false;
          return;
        }

        const desired = alignedKnownNonCodeMarks(child.marks, active);

        // Find longest shared prefix between `active` and `desired` using
        // deep equality. Everything beyond `keep` on `active` must close
        // (innermost first); everything beyond `keep` on `desired` must open.
        let keep = 0;
        while (keep < active.length && keep < desired.length && (active[keep] as Mark).eq(desired[keep] as Mark)) {
          keep++;
        }
        while (active.length > keep) {
          parts.push(closeFor(active.pop() as Mark));
        }
        for (let i = keep; i < desired.length; i++) {
          const m = desired[i] as Mark;
          active.push(m);
          parts.push(openFor(m));
        }

        // Emit escaped text.
        const innermost = active.length > 0 ? active[active.length - 1] : undefined;
        const insideLink = innermost !== undefined && CANONICAL_BY_NAME[innermost.type.name] === 'link';
        parts.push(
          escapeInlineText(child.text || '', {
            insideLink,
            applyLeadingEscape: awaitingFirstEmit,
          })
        );
        if (child.text && child.text.length > 0) awaitingFirstEmit = false;
      } else if (child.type.name === 'citation') {
        closeAllActive();
        const attrs = child.attrs as CitationAttrs;
        if (attrs.rawSyntax) {
          parts.push(attrs.rawSyntax);
        } else {
          try {
            parts.push(serializeCitation(attrs));
          } catch {
            parts.push(`[@${attrs.citekeys}]`);
          }
        }
        awaitingFirstEmit = false;
      } else if (child.type.name === 'annotation') {
        closeAllActive();
        const { type, isCompleted } = child.attrs;
        const text = (child.attrs.text || '')
          .replace(/[\r\n]+/g, ' ')
          .replace(/\s+/g, ' ')
          .trim();
        if (type === 'task') {
          parts.push(`<!-- ::task:: ${isCompleted ? '[x]' : '[ ]'} ${text} -->`);
        } else {
          parts.push(`<!-- ::${type}:: ${text} -->`);
        }
        awaitingFirstEmit = false;
      } else if (child.type.name === 'footnote_ref') {
        closeAllActive();
        parts.push(`[^${child.attrs.label}]`);
        awaitingFirstEmit = false;
      } else if (child.type.name === 'footnote_def') {
        closeAllActive();
        parts.push(`[^${child.attrs.label}]:`);
        // IMPORTANT: Inline atom nodes (citation, annotation, footnote_ref, footnote_def)
        // must be handled explicitly above — child.textContent returns '' for atom nodes.
        awaitingFirstEmit = false;
      } else if (child.type.name === 'math_inline') {
        closeAllActive();
        parts.push(`$${child.attrs.latex || ''}$`);
        awaitingFirstEmit = false;
      } else if (child.type.name === 'hard_break') {
        closeAllActive();
        parts.push('<br>');
        awaitingFirstEmit = false;
      } else if (child.type.name === 'image') {
        closeAllActive();
        // Plain (non-figure) inline image, reachable whenever an image lands
        // somewhere remarkFigurePlugin doesn't promote to `figure` (e.g. a
        // mid-paragraph paste/drop). Emit the CANONICAL src (node.attrs.src,
        // the raw media/... path) — never the display-rewritten
        // projectmedia:// value the live DOM shows (node.attrs.src is never
        // itself rewritten; see image-node-rewrite-plugin.ts's toDOM/data-src
        // split) — so markdownFragment stays a portable reference. Without
        // this case the generic fallback below silently produces '' for this
        // leaf atom (see the footnote_def comment above), dropping the image
        // from the database entirely.
        const alt = (child.attrs.alt as string) || '';
        const src = (child.attrs.src as string) || '';
        // Optional title, using the same escapeTitle helper (and the same
        // "only emit when present" idiom) the link mark's own closeFor()
        // uses above — ![alt](src "title") round-trips through the real
        // image schema's toMarkdown/parseMarkdown (image-node-rewrite-plugin.ts,
        // copied verbatim from upstream), so dropping it here would silently
        // lose a title a user's markdown source actually had.
        const title = (child.attrs.title as string) || '';
        const titleSuffix = title ? ` "${escapeTitle(title)}"` : '';
        parts.push(
          `![${escapeInlineText(alt, { insideLink: true, applyLeadingEscape: false })}](${src}${titleSuffix})`
        );
        awaitingFirstEmit = false;
      } else {
        closeAllActive();
        parts.push(child.textContent);
        if (child.textContent.length > 0) awaitingFirstEmit = false;
      }
    });

    // Close trailing marks.
    closeAllActive();
    return parts.join('');
  }
  // Container nodes (list_item, blockquote children): recurse.
  //
  // Adjacent children are normally joined with a single '\n', but whenever
  // either neighbor is a NESTED_BLOCK_ATOM_TYPES member (delegated to
  // nodeToMarkdownFragment below) they must be separated by a blank line
  // ('\n\n') instead. Without that blank line, CommonMark's lazy-continuation
  // rule reads the delegated child's markdown as a continuation of whatever
  // came before it on reparse — e.g. a nested list interrupted mid-list by a
  // dropped image with no blank line has the image swallowed back into list
  // content (demoted from `figure` to inline image) and the two split list
  // fragments re-merge into one list. This applies to every
  // NESTED_BLOCK_ATOM_TYPES member, not just lists.
  const parts: string[] = [];
  const isAtomPart: boolean[] = [];
  node.forEach((child) => {
    const isAtom = NESTED_BLOCK_ATOM_TYPES.has(child.type.name);
    // Delegate atom-type children to the top-level dispatcher
    // (nodeToMarkdownFragment is defined below and already handles all of
    // these correctly) instead of recursing — see NESTED_BLOCK_ATOM_TYPES for
    // why recursing here would silently drop the content.
    const rendered = isAtom ? nodeToMarkdownFragment(child) : serializeInlineContent(child);
    parts.push(rendered.replace(/\n+$/, '')); // defensive trim; no current case ends in '\n'
    isAtomPart.push(isAtom);
  });
  let result = parts[0] ?? '';
  for (let i = 1; i < parts.length; i++) {
    result += (isAtomPart[i - 1] || isAtomPart[i] ? '\n\n' : '\n') + parts[i];
  }
  return result;
}

/**
 * Indent every line AFTER the first in `text` by `pad` spaces. Used when a
 * list item's serialized content spans multiple lines (its mandatory-first
 * paragraph plus a nested block-atom sibling, e.g. a pasted figure) — the
 * continuation lines must be indented at least as far as the marker's own
 * content column, or a markdown re-parse (BlockParser.parse() on the Swift
 * side, or Pandoc at export) will read them as a new top-level block instead
 * of remaining part of this list item, silently un-nesting the content.
 */
function indentContinuationLines(text: string, pad: string): string {
  if (!text.includes('\n')) return text;
  return (
    text
      .split('\n')
      // Skip padding blank lines so the blank-line separator between
      // NESTED_BLOCK_ATOM_TYPES siblings (see serializeInlineContent) stays
      // genuinely empty instead of becoming whitespace-only once indented.
      .map((line, i) => (i === 0 || line === '' ? line : `${pad}${line}`))
      .join('\n')
  );
}

/**
 * Escape pipe characters (`|`) that appear outside of backtick code spans.
 * Inside code spans the pipe is part of the code content and must not be escaped.
 */
function escapePipesOutsideCode(text: string): string {
  const parts: string[] = [];
  const codeSpanPattern = /(`+)([\s\S]*?)\1/g;
  let lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = codeSpanPattern.exec(text)) !== null) {
    // Escape pipes in the text before this code span
    parts.push(text.slice(lastIndex, match.index).replace(/\|/g, '\\|'));
    // Keep the code span verbatim (no pipe escaping inside)
    parts.push(match[0]);
    lastIndex = match.index + match[0].length;
  }
  // Escape pipes in the remaining text after the last code span
  parts.push(text.slice(lastIndex).replace(/\|/g, '\\|'));
  return parts.join('');
}

/**
 * Build a markdown fragment from a ProseMirror node.
 * Inline-aware: preserves citations and annotations that node.textContent strips.
 * The hand converter. In production it is only the fallback of `blockMarkdownFragment` (no ready editor for the node's schema, or
 * the stock serializer threw); a block change reports the stock serializer's text. Exported for unit testing.
 */
export function nodeToMarkdownFragment(node: Node): string {
  const text = serializeInlineContent(node);
  switch (node.type.name) {
    case 'heading': {
      const level = node.attrs.level || 1;
      return `${'#'.repeat(level)} ${text}`;
    }
    case 'paragraph':
      return text;
    case 'blockquote':
      return text
        .split('\n')
        .map((line: string) => `> ${line}`)
        .join('\n');
    case 'code_block': {
      const lang = node.attrs.language || '';
      return `\`\`\`${lang}\n${node.textContent}\n\`\`\``;
    }
    case 'bullet_list': {
      const marker = '- ';
      const items: string[] = [];
      node.forEach((child) => {
        const itemText = serializeInlineContent(child);
        items.push(`${marker}${indentContinuationLines(itemText, ' '.repeat(marker.length))}`);
      });
      return items.join('\n');
    }
    case 'ordered_list': {
      const rawOrder = node.attrs.order;
      const start = typeof rawOrder === 'number' && Number.isFinite(rawOrder) ? rawOrder : 1;
      const oItems: string[] = [];
      node.forEach((child, _offset, index) => {
        const marker = `${start + index}. `;
        const itemText = serializeInlineContent(child);
        oItems.push(`${marker}${indentContinuationLines(itemText, ' '.repeat(marker.length))}`);
      });
      return oItems.join('\n');
    }
    case 'hr':
      return '---';
    case 'section_break':
      return '<!-- ::break:: -->';
    case 'figure': {
      const base = `![${node.attrs.alt || ''}](${node.attrs.src || ''})`;
      return node.attrs.width ? `${base}{width=${node.attrs.width}%}` : base;
    }
    case 'math_display':
      // Each `$$` fence on its own line — NOT glued onto the first latex line — so
      // Swift's BlockParser sees the same unglued shape the JS serializer now
      // produces (math-plugin.ts toMarkdown). A glued `$$latex` open is also
      // misread by remark-math as YAML-ish metadata on the JS parse side.
      return `$$\n${node.attrs.latex || ''}\n$$`;
    case 'table': {
      const header: string[] = [];
      const separator: Align[] = [];
      const bodyRows: string[][] = [];

      node.forEach((rowNode, _offset, rowIndex) => {
        const isHeaderRow = rowIndex === 0;
        const cells: string[] = [];

        rowNode.forEach((cellNode) => {
          const rawContent = serializeInlineContent(cellNode);
          cells.push(escapePipesOutsideCode(rawContent));
          if (isHeaderRow) {
            const align = (cellNode.attrs as { align?: string | null }).align;
            separator.push(align === 'left' || align === 'center' || align === 'right' ? align : null);
          }
        });

        if (isHeaderRow) {
          header.push(...cells);
        } else {
          bodyRows.push(cells);
        }
      });

      const parsedTable: ParsedTable = { header, separator, rows: bodyRows };
      return formatTable(parsedTable);
    }
    default:
      return text;
  }
}

/**
 * Each editor's context, by the schema its nodes belong to: a node is serialized by the editor that made it (tests build several
 * editors, a project switch builds a new schema), never by whichever editor was created last. Filled when the plugin is created
 * (`blockSyncPlugin`, below); a node of a schema that is not in here (the hand-made schemas of the unit tests) takes the hand
 * converter.
 */
const editorCtxBySchema = new WeakMap<Schema, Ctx>();

const isListNode = (node: Node): boolean => node.type.name === 'bullet_list' || node.type.name === 'ordered_list';

/** How many times `blockMarkdownFragment` has run the stock serializer. Read only by tests (they set `runs` to 0 and look at it after
 * a detection, to show that a block whose node did not change is never serialized); nothing in production reads it. */
export const blockSerializerStats = { runs: 0 };

/**
 * The text a block change reports for one top-level block (t-4eb7bfa9): the stock Milkdown serializer's text for the block, cleaned
 * up exactly as `getContent()` cleans the whole document, so the per-block text is the block's own piece of the whole-document save
 * and the close-time check (LifecycleWholeDocumentWrite+Check.swift) finds nothing to rebuild after typing. Escaping is shared too
 * (`minimalEscapePlugin`, registered once in main.ts).
 *
 * `listRunBefore` is the list nodes directly before this one in the document: the whole-document text of a list depends on the list
 * before it (mdast alternates the bullet `*` / `-` and the ordered marker `.` / `)` for two lists in a row, so they do not read back
 * as one list). The run is serialized with the node and its own text subtracted. If the run's text is not a prefix of the run plus
 * the node, the node is written alone and the surprise is logged.
 *
 * An EMPTY paragraph row holds '' wherever it sits. The stock serializer writes `<br />` for an empty paragraph that is not the last
 * node of the LIVE view's document (Milkdown's paragraph runner reads `editorViewCtx`), so its text would depend on where the
 * paragraph is and on a view that is not the node's own; the row stays empty, as the hand converter always wrote it. This is the one
 * stated exception to "equal to the whole-document piece".
 *
 * A save path never drops a block: with no ready editor for the node's schema, or if the serializer throws, the block is written by
 * the hand converter (`nodeToMarkdownFragment`), with a log line for a throw.
 */
export function blockMarkdownFragment(node: Node, listRunBefore: readonly Node[] = []): string {
  if (node.type.name === 'paragraph' && node.content.size === 0) return '';
  const editorCtx = editorCtxBySchema.get(node.type.schema);
  if (!editorCtx) return nodeToMarkdownFragment(node);
  try {
    const serialize = editorCtx.get(serializerCtx);
    const sourceEnabled = isSourceModeEnabled();
    const topNodeType = node.type.schema.topNodeType;
    const render = (nodes: readonly Node[]): string => {
      blockSerializerStats.runs++;
      return cleanupSerializedMarkdown(serialize(topNodeType.create(null, nodes)), sourceEnabled);
    };
    if (listRunBefore.length > 0) {
      const runText = render(listRunBefore);
      const withNode = render([...listRunBefore, node]);
      if (withNode.startsWith(runText)) {
        return withNode.slice(runText.length).replace(/^\n+/, '').replace(/\n+$/, '');
      }
      syncLog(
        'BlockSync:serializerRun',
        `run of ${listRunBefore.length} list(s) before ${node.type.name} is not a prefix of the run plus the block; serializing the block alone`
      );
    }
    return render([node]).replace(/\n+$/, '');
  } catch (error) {
    syncLog(
      'BlockSync:serializerFallback',
      `${node.type.name}: stock serializer failed, using the hand converter`,
      describeError(error)
    );
    return nodeToMarkdownFragment(node);
  }
}

/**
 * Get pending block changes and clear them
 * Called by the page calls that Swift makes for a section command, a zoom or a switch (the routes' drain); reports take the pending maps through report-outbox.ts instead.
 */
export function getBlockChanges(): BlockChanges {
  if (!currentState) {
    return { updates: [], inserts: [], deletes: [] };
  }

  // Phase 5 job B3: inside Swift's cover (a section command's or a zoom / switch begin's page call), the drain also returns every
  // report still on its way to Swift, folded with the maps, and posts the maps' part as a numbered report (report-outbox.ts).
  const covered = drainUnderCover(currentState);
  const changes: BlockChanges = covered ?? {
    updates: Array.from(currentState.pendingUpdates.values()),
    inserts: Array.from(currentState.pendingInserts.values()),
    deletes: Array.from(currentState.pendingDeletes),
  };

  if (changes.updates.length || changes.inserts.length || changes.deletes.length) {
    syncLog(
      'BlockSync:getChanges',
      `u=${changes.updates.length} i=${changes.inserts.length} d=${changes.deletes.length}`,
      changes.deletes.length > 0 ? `delIds=[${changes.deletes.map((d) => d.slice(0, 8)).join(',')}]` : '',
      changes.inserts.length > 0 ? `insIds=[${changes.inserts.map((i) => i.tempId.slice(0, 13)).join(',')}]` : ''
    );
  }

  // Clear pending changes
  currentState.pendingUpdates.clear();
  currentState.pendingInserts.clear();
  currentState.pendingDeletes.clear();

  return changes;
}

/**
 * Check if there are any pending changes
 */
export function hasPendingChanges(): boolean {
  if (!currentState) return false;
  return (
    currentState.pendingUpdates.size > 0 || currentState.pendingInserts.size > 0 || currentState.pendingDeletes.size > 0
  );
}

const NO_LISTS: readonly Node[] = [];

/**
 * Take a snapshot of current blocks
 */
export function snapshotBlocks(doc: Node, ids?: ReadonlyMap<number, string>): Map<string, BlockSnapshot> {
  const snapshot = new Map<string, BlockSnapshot>();
  // Review fix 2: the re-tag after a whole-document write snapshots the document AS IT WAS READ, under the ids the rows got.
  const blockIds = ids ?? getAllBlockIds();

  // [SYNC-DIAG Phase 0] Collect offsets where blockIds is missing an entry;
  // emit a SINGLE aggregated log line at end of the function (not per skip).
  const skippedOffsets: number[] = [];
  let syncBlockCount = 0;

  // The list nodes directly before the current node (every top-level node counts, rows or not; any other node ends the run).
  let listRun: Node[] = [];

  // Use doc.forEach() for top-level only traversal, matching BlockParser behavior
  doc.forEach((node, offset) => {
    const listRunBefore: readonly Node[] = listRun.length > 0 && isListNode(node) ? listRun.slice() : NO_LISTS;
    if (isListNode(node)) listRun.push(node);
    else if (listRun.length > 0) listRun = [];
    if (SYNC_BLOCK_TYPES.has(node.type.name)) {
      syncBlockCount++;
      const blockId = blockIds.get(offset);
      if (blockId) {
        // Detect heading syntax in paragraphs (paste creates paragraphs, not headings)
        const headingMatch = node.type.name === 'paragraph' ? node.textContent.match(/^(#{1,6})\s/) : null;
        const effectiveType = headingMatch
          ? 'heading'
          : node.type.name === 'figure'
            ? 'image'
            : node.type.name === 'hr'
              ? 'horizontal_rule'
              : node.type.name;
        const effectiveLevel = headingMatch
          ? headingMatch[1].length
          : node.type.name === 'heading'
            ? node.attrs.level
            : undefined;

        snapshot.set(blockId, {
          id: blockId,
          pos: offset,
          blockType: effectiveType,
          textContent: node.textContent,
          nodeSize: node.nodeSize,
          headingLevel: effectiveLevel,
          node,
          listRunBefore,
          listRunSignature: listRunBefore.map((n) => n.type.name).join(','),
          _cachedMarkdown: null, // Lazily computed only when needed
        });
      } else {
        skippedOffsets.push(offset);
      }
    }
  });

  if (SYNC_DIAG_DETAIL && skippedOffsets.length > 0) {
    syncLog(
      'BlockSync:snapshot',
      `SKIP count=${skippedOffsets.length} docBlockCount=${syncBlockCount} existingIdsSize=${blockIds.size} firstOffsets=[${skippedOffsets.slice(0, 5).join(',')}]`
    );
  }

  // [SYNC-DIAG Round 2] Dump all image entries (bounded by actual figure count,
  // typically 10-20) plus first 3 non-image entries for context. Targeted at the
  // figure↔paragraph ID-theft hypothesis.
  if (SYNC_DIAG_DETAIL) {
    const images: string[] = [];
    const nonImages: string[] = [];
    for (const entry of snapshot.values()) {
      const fmt = `(${entry.id.slice(0, 8)},pos=${entry.pos},textLen=${entry.textContent.length},size=${entry.nodeSize})`;
      if (entry.blockType === 'image') {
        images.push(fmt);
      } else if (nonImages.length < 3) {
        nonImages.push(`(${entry.id.slice(0, 8)},pos=${entry.pos},${entry.blockType})`);
      }
    }
    syncLog(
      'BlockSync:snapshot',
      `size=${snapshot.size} images=[${images.join(',')}] firstNonImage=[${nonImages.join(',')}]`
    );
  }

  return snapshot;
}

/**
 * Compare snapshots and detect changes
 */
export function detectChanges(
  oldSnapshot: Map<string, BlockSnapshot>,
  newSnapshot: Map<string, BlockSnapshot>,
  state: BlockSyncPluginState
): void {
  applyDetectedOps(state, computeChangeOps(oldSnapshot, newSnapshot));
}

/** Applies detected ops to the real maps (with the plugin's own log line for an update merged into a pending insert). */
function applyDetectedOps(state: BlockSyncPluginState, ops: readonly BlockOp[]): void {
  applyOps(
    state,
    ops,
    (id) => {
      const insert = state.pendingInserts.get(id);
      syncLog(
        'BlockSync:detect',
        `UPDATE-merged-into-INSERT id=${id.slice(0, 13)} len=${(insert?.textContent ?? '').length}`
      );
    },
    (id) => syncLog('BlockSync:detect', `INSERT-cancelled-by-DELETE id=${id.slice(0, 13)}`)
  );
}

/** Detection into the pending maps (Phase 5 job B3: and the note of when the oldest unreported change was detected, for the
 * report's typing-to-database delay). */
function detectIntoQueues(
  oldSnapshot: Map<string, BlockSnapshot>,
  newSnapshot: Map<string, BlockSnapshot>,
  state: BlockSyncPluginState
): void {
  const ops = computeChangeOps(oldSnapshot, newSnapshot);
  applyDetectedOps(state, ops);
  if (state === currentState && ops.length > 0) noteReportDetected();
}

/**
 * Whether the text a block change would report differs between two snapshots of one block. Two EQUAL nodes after the same run of
 * lists are written identically, so they are not serialized: a replace of the whole document by equal text (a Restore Entire Project
 * of an unchanged book) makes a new node object for every block, and serializing both sides of all of them took about 170 ms for
 * 2,000 blocks (measured in the parity test), where the structural comparison takes about 3 ms.
 */
function reportedTextChanged(oldBlock: BlockSnapshot, newBlock: BlockSnapshot): boolean {
  if (oldBlock.listRunSignature === newBlock.listRunSignature && oldBlock.node.eq(newBlock.node)) return false;
  return getMarkdownFragment(oldBlock) !== getMarkdownFragment(newBlock);
}

/**
 * The detection itself, as an ordered list of operations (no state is read or written): deletes and updates in the old snapshot's
 * order, then inserts. `applyOps` (report-outbox.ts) applies them with the merge rules this function used to apply inline.
 */
export function computeChangeOps(
  oldSnapshot: Map<string, BlockSnapshot>,
  newSnapshot: Map<string, BlockSnapshot>
): BlockOp[] {
  const ops: BlockOp[] = [];
  // Detect updates and deletes
  for (const [id, oldBlock] of oldSnapshot) {
    const newBlock = newSnapshot.get(id);
    if (!newBlock) {
      // Block was deleted (applyOps also removes a pending update of it, or cancels its pending insert: t-80274c66)
      ops.push({ kind: 'delete', id });
      syncLog(
        'BlockSync:detect',
        `DELETE id=${id.slice(0, 8)} type=${oldBlock.blockType} len=${oldBlock.textContent.length}`
      );
    } else if (oldBlock.node === newBlock.node && oldBlock.listRunSignature === newBlock.listRunSignature) {
      // Fast path: same ProseMirror node reference — nothing changed. (Not for a list whose run of lists before it changed: its
      // own node is the same object, but the whole-document text of a list depends on the list before it, so it is compared below.)
    } else if (
      oldBlock.textContent !== newBlock.textContent ||
      oldBlock.nodeSize !== newBlock.nodeSize ||
      oldBlock.headingLevel !== newBlock.headingLevel ||
      oldBlock.blockType !== newBlock.blockType ||
      reportedTextChanged(oldBlock, newBlock)
    ) {
      // Block was updated — lazily compute markdownFragment only for changed blocks. If this block is already pending as an
      // insert, applyOps merges the update into the insert instead of adding a separate update (prevents INSERT+UPDATE overlap
      // → orphan blocks).
      ops.push({
        kind: 'update',
        id,
        update: {
          id,
          textContent: newBlock.textContent,
          markdownFragment: getMarkdownFragment(newBlock),
          headingLevel: newBlock.headingLevel,
          blockType: newBlock.blockType,
        },
      });
      if (SYNC_DIAG_DETAIL) {
        const changes: string[] = [];
        if (oldBlock.textContent !== newBlock.textContent) changes.push('text');
        if (oldBlock.nodeSize !== newBlock.nodeSize) changes.push(`size:${oldBlock.nodeSize}→${newBlock.nodeSize}`);
        if (oldBlock.headingLevel !== newBlock.headingLevel)
          changes.push(`level:${oldBlock.headingLevel}→${newBlock.headingLevel}`);
        const typeStr =
          oldBlock.blockType !== newBlock.blockType
            ? `type:${oldBlock.blockType}→${newBlock.blockType}`
            : `type=${newBlock.blockType}`;
        syncLog(
          'BlockSync:detect',
          `UPDATE id=${id.slice(0, 8)} [${changes.join(',')}] ${typeStr} len=${newBlock.textContent.length}`
        );
      }
    }
  }

  // Detect inserts (new blocks not in old snapshot). Review fix 6: the order, the managed set and where the Notes/Bibliography
  // start are worked out once per detection, not once per insert.
  let insertContext: { sortedBlocks: Array<[string, BlockSnapshot]>; neighbourLimit: number } | null = null;
  const contextForInserts = (): { sortedBlocks: Array<[string, BlockSnapshot]>; neighbourLimit: number } => {
    if (insertContext) return insertContext;
    const sortedBlocks = Array.from(newSnapshot.entries()).sort((a, b) => a[1].pos - b[1].pos);
    const managed = getManagedBlockIds();
    // Review fix 3: a neighbour is never a Notes/Bibliography block nor anything at or after the first managed heading.
    const firstManagedHeading = sortedBlocks.findIndex(
      ([otherId, block]) => block.blockType === 'heading' && managed.has(otherId)
    );
    insertContext = {
      sortedBlocks,
      neighbourLimit: firstManagedHeading < 0 ? sortedBlocks.length : firstManagedHeading,
    };
    return insertContext;
  };
  for (const [id, newBlock] of newSnapshot) {
    if (!oldSnapshot.has(id) && id.startsWith('temp-')) {
      // New block with temporary ID
      // Find the block before this one for ordering
      let afterBlockId: string | undefined;
      let atDocumentStart: boolean | undefined;
      let beforeBlockId: string | undefined;
      const { sortedBlocks, neighbourLimit } = contextForInserts();
      const managed = getManagedBlockIds();

      for (let i = 0; i < sortedBlocks.length; i++) {
        if (sortedBlocks[i][0] === id) {
          if (i > 0 || !getBlockIdZoomMode()) {
            // Plan v2 F1: the neighbour that follows, for Swift's placement when the block before has no row.
            beforeBlockId = sortedBlocks
              .slice(i + 1, Math.max(i + 1, neighbourLimit))
              .find(([otherId]) => !otherId.startsWith('temp-') && !managed.has(otherId))?.[0];
          }
          if (i > 0) {
            afterBlockId = sortedBlocks[i - 1][0];
          } else if (!getBlockIdZoomMode()) {
            atDocumentStart = true;
          } else {
            // Zoomed, and the first block of the zoomed view: name the first block after it that Swift already has a row for
            // (t-ef12ff75). A temp block cannot be named (its row may not exist yet, and a chain of new blocks on top is placed by
            // the second one following the first, above). None left (every block after it is new too): no anchor, as before.
            beforeBlockId = sortedBlocks.slice(i + 1).find(([otherId]) => !otherId.startsWith('temp-'))?.[0];
          }
          break;
        }
      }

      ops.push({
        kind: 'insert',
        insert: {
          tempId: id,
          blockType: newBlock.blockType,
          textContent: newBlock.textContent,
          markdownFragment: getMarkdownFragment(newBlock),
          headingLevel: newBlock.headingLevel,
          afterBlockId,
          atDocumentStart,
          beforeBlockId,
        },
      });
      syncLog(
        'BlockSync:detect',
        `INSERT tempId=${id.slice(0, 13)} type=${newBlock.blockType} L${newBlock.headingLevel ?? '-'} after=${afterBlockId?.slice(0, 8) ?? 'none'}${beforeBlockId ? ` before=${beforeBlockId.slice(0, 8)}` : ''} len=${newBlock.textContent.length}`
      );
    }
  }
  return ops;
}

// Debounce state for detectChanges() — keeps snapshotBlocks() synchronous
let detectTimer: ReturnType<typeof setTimeout> | null = null;
let pendingOldSnapshot: Map<string, BlockSnapshot> | null = null;
// Always current as of the latest doc-changing transaction — lets a forced
// flush (flushPendingBlockChanges) run detection immediately instead of
// waiting on detectTimer, without needing the setTimeout closure's captured
// reference. See flushPendingBlockChanges() below.
let pendingNewSnapshot: Map<string, BlockSnapshot> | null = null;

// Accumulates temp→permanent ID remappings that arrive mid-debounce.
// Applied to closure-captured snapshots in the setTimeout callback
// before calling detectChanges(), preventing stale temp IDs from
// generating spurious INSERT/UPDATE pairs.
const pendingIdRemap: Map<string, string> = new Map();

/**
 * coder-cedar (break-zoom-notes; VM run-1795754140-81046, V1): the baselines a push holds across a frame for its paused-edit detection
 * (api-content.ts `deferredSnapshotAndUnpause`: a Notes/Bibliography rebuild push, a heading-level fix, a push with
 * `detectPausedEdits`). Swift's acknowledgement of a report can land inside that frame; `updateSnapshotIds` re-keys these too, as it
 * re-keys `lastSnapshot` and the debounce's snapshots (`pendingIdRemap`). Without it the detection found a just-confirmed temp id gone
 * from the page, reported it deleted (a real id new to a baseline is never an insert), and Swift, resolving the temp id to the row it
 * had just made, deleted that row while the page still showed the block.
 */
const heldBaselines: Set<Map<string, BlockSnapshot>> = new Set();

/** Hold `baseline` until its detection runs: every id confirmation that lands meanwhile re-keys it in place. */
export function holdBaselineForConfirmations(baseline: Map<string, BlockSnapshot>): void {
  heldBaselines.add(baseline);
}

/** The detection is about to run on `baseline`: confirmations no longer touch it. */
export function releaseHeldBaseline(baseline: Map<string, BlockSnapshot>): void {
  heldBaselines.delete(baseline);
}

/** Re-keys `snapshot` in place by `mapping` (temp id → confirmed id), keeping its order. */
function rekeySnapshotInPlace(snapshot: Map<string, BlockSnapshot>, mapping: ReadonlyMap<string, string>): void {
  let touched = false;
  for (const oldId of mapping.keys()) {
    if (snapshot.has(oldId)) {
      touched = true;
      break;
    }
  }
  if (!touched) return;
  const entries = [...snapshot];
  snapshot.clear();
  for (const [id, block] of entries) {
    const newId = mapping.get(id);
    if (newId) snapshot.set(newId, { ...block, id: newId });
    else snapshot.set(id, block);
  }
}

/**
 * Re-key a snapshot map using accumulated ID remappings.
 * Must be applied to BOTH capturedOld AND newSnapshot — applying only to one
 * would cause the permanent-ID block to fail the `id.startsWith('temp-')` guard
 * in insert detection, silently losing the insert.
 */
function remapSnapshot(snapshot: Map<string, BlockSnapshot>, remap: Map<string, string>): Map<string, BlockSnapshot> {
  if (remap.size === 0) return snapshot;
  const result = new Map<string, BlockSnapshot>();
  for (const [id, block] of snapshot) {
    const newId = remap.get(id);
    if (newId) {
      result.set(newId, { ...block, id: newId });
    } else {
      result.set(id, block);
    }
  }
  return result;
}

/**
 * Run change detection against the current pending snapshots immediately,
 * cancelling any scheduled debounce timer. Shared by the normal 100ms-debounce
 * path and flushPendingBlockChanges() (an out-of-band forced flush) so both
 * go through the exact same detection logic.
 */
function runPendingDetectChanges(): void {
  if (detectTimer !== null) {
    clearTimeout(detectTimer);
    detectTimer = null;
  }
  if (currentState && pendingOldSnapshot && pendingNewSnapshot) {
    const resolvedOld = remapSnapshot(pendingOldSnapshot, pendingIdRemap);
    const resolvedNew = remapSnapshot(pendingNewSnapshot, pendingIdRemap);
    detectIntoQueues(resolvedOld, resolvedNew, currentState);
  }
  pendingOldSnapshot = null;
  pendingNewSnapshot = null;
  pendingIdRemap.clear();
  // Phase 5 job B3: a settled detection; report-outbox.ts posts the maps now or at R.
  noteReportSettled();
}

/**
 * Force any debounced-but-not-yet-detected change to be processed right now.
 * Two callers:
 *  - Swift's `flushAndAck` (`flushReports`, api-content.ts; it was the forced poll until Phase 5 B4), to close a
 *    race where a confirming transaction (e.g. footnote-trigger → real footnote
 *    marker) lands just before its own 100ms detectTimer fires — posting what is
 *    pending does nothing about this JS-side timer on its own. Calling this first
 *    guarantees the report reflects the latest transaction, not a stale mid-burst one.
 *  - `decideLiveRouting` (undo-coordinator.ts), at the top of every Cmd-Z /
 *    Cmd-Shift-Z routing decision (t-dfc4fb02, sibling cause 1): the press that
 *    undid typing starts this timer, and a held or quickly tapped key repeats
 *    inside it; the pending edit is diffed into the pending maps before the
 *    press routes, instead of the press falling through to a text undo.
 */
export function flushPendingBlockChanges(): void {
  if (detectTimer === null) return; // nothing pending — the normal report cadence is untouched
  runPendingDetectChanges();
}

/**
 * True only in the narrow window between a docChanged transaction landing and its
 * diff being computed by the 100ms debounce above (`detectTimer !== null`) -- the
 * ONLY moment a just-made edit's content genuinely isn't reflected anywhere in
 * block-sync's bookkeeping yet.
 *
 * Deliberately NOT the same thing as `hasPendingChanges()`: that stays true from the
 * moment the debounce fires until a report (or a route's drain, `getBlockChanges()`)
 * takes it -- bounded by the report interval (at least 250 ms between reports; in the
 * 2-second poll's time, by that poll's fixed cadence), not by anything local. A
 * caller gating on `hasPendingChanges()` alone (as `undo-coordinator.ts`'s routing
 * check used to) would see a stale "non-empty" reading after a text
 * edit that had already fully settled, purely because it had not been reported yet --
 * see that file's `pendingMapsEmpty()` for the concrete bug this caused (a
 * mistimed redo silently falling through to a text-redo no-op). This function is
 * the race-free replacement: it settles within one 100ms debounce cycle,
 * independent of when the next report leaves.
 */
export function hasUnsettledLocalEdit(): boolean {
  return detectTimer !== null;
}

// Wrap ProseMirror plugin with $prose for Milkdown compatibility
export const blockSyncPlugin = $prose((ctx) => {
  // The editor this plugin belongs to, found again from the nodes' schema when a block's text is made (`blockMarkdownFragment`).
  editorCtxBySchema.set(ctx.get(schemaCtx), ctx);
  return new Plugin<BlockSyncPluginState>({
    key: blockSyncPluginKey,

    state: {
      init(_, state) {
        assertExpectedMarksRegistered(state.schema);
        const snapshot = snapshotBlocks(state.doc);
        const initialState: BlockSyncPluginState = {
          lastSnapshot: snapshot,
          pendingUpdates: new Map(),
          pendingInserts: new Map(),
          pendingDeletes: new Set(),
        };
        currentState = initialState;
        return initialState;
      },

      apply(tr, value, _oldState, newState) {
        noteTransactionForWholeWriteRead(tr); // review fix 2: every change since a whole-document write's read, paused or not
        if (!tr.docChanged || syncPaused) {
          return value;
        }

        // [SYNC-DIAG Round 2] doc.content.size delta — correlates "how much doc actually
        // changed" with the diff churn. Source is explicit (_oldState, not tr.before).
        if (SYNC_DIAG_DETAIL) {
          const pre = _oldState.doc.content.size;
          const post = newState.doc.content.size;
          syncLog('BlockSync:apply', `docSize pre=${pre} post=${post} delta=${post - pre}`);
        }

        // Snapshot is synchronous — needs current block IDs and doc positions
        const newSnapshot = snapshotBlocks(newState.doc);
        pendingNewSnapshot = newSnapshot;

        // Preserve the oldest un-processed snapshot across debounce resets.
        // Without this, rapid keystrokes A→B→C would only diff B→C,
        // losing an insert that happened at A (e.g., pressing Enter).
        if (detectTimer) {
          clearTimeout(detectTimer);
          // Keep existing pendingOldSnapshot from first keystroke in burst
        } else {
          // First keystroke in this debounce window
          pendingOldSnapshot = value.lastSnapshot;
        }

        // Return proper new state first (immutable contract)
        const newValue = {
          ...value,
          lastSnapshot: newSnapshot,
        };
        currentState = newValue;

        detectTimer = setTimeout(() => {
          runPendingDetectChanges();
        }, 100);

        return newValue;
      },
    },
  });
});

/**
 * Reset sync state (called when loading new content or destroying editor)
 * This clears all pending changes and the current state reference
 */
export function resetBlockSyncState(): void {
  // Cancel any pending detect timer — its captured snapshots are stale
  if (detectTimer) {
    clearTimeout(detectTimer);
    detectTimer = null;
    pendingOldSnapshot = null;
    pendingNewSnapshot = null;
  }
  pendingIdRemap.clear();
  heldBaselines.clear();
  if (currentState) {
    currentState.pendingUpdates.clear();
    currentState.pendingInserts.clear();
    currentState.pendingDeletes.clear();
    currentState.lastSnapshot.clear();
  }
  // Don't null out currentState here - it will be recreated on next editor init
}

/**
 * Update snapshot IDs after block ID confirmation (temp→permanent).
 * Re-keys lastSnapshot and pending changes so detectChanges() won't
 * see temp IDs as deleted and permanent IDs as new inserts.
 */
export function updateSnapshotIds(mapping: Map<string, string>): void {
  if (mapping.size === 0) return;
  for (const baseline of heldBaselines) rekeySnapshotInPlace(baseline, mapping);
  if (!currentState) return;
  // [SYNC-DIAG Round 2] One log per call, capped 5 pairs
  if (SYNC_DIAG_DETAIL) {
    const pairs = Array.from(mapping.entries())
      .slice(0, 5)
      .map(([oldId, newId]) => `(${oldId.slice(0, 10)}→${newId.slice(0, 8)})`);
    syncLog('BlockSync:updateSnapshotIds', `size=${mapping.size} firstFew=[${pairs.join(',')}]`);
  }
  const updated = new Map<string, BlockSnapshot>();
  for (const [oldId, snapshot] of currentState.lastSnapshot) {
    const newId = mapping.get(oldId);
    if (newId) {
      updated.set(newId, { ...snapshot, id: newId });
    } else {
      updated.set(oldId, snapshot);
    }
  }
  currentState.lastSnapshot = updated;
  // Accumulate for detectTimer — re-keys closure-captured snapshots mid-debounce
  for (const [oldId, newId] of mapping) {
    pendingIdRemap.set(oldId, newId);
  }
  // Re-key any pending changes that reference old temp IDs
  for (const [oldId, newId] of mapping) {
    if (currentState.pendingUpdates.has(oldId)) {
      const update = currentState.pendingUpdates.get(oldId)!;
      currentState.pendingUpdates.delete(oldId);
      currentState.pendingUpdates.set(newId, { ...update, id: newId });
    }
    currentState.pendingInserts.delete(oldId); // Already processed by Swift
    if (currentState.pendingDeletes.has(oldId)) {
      currentState.pendingDeletes.delete(oldId);
      currentState.pendingDeletes.add(newId);
    }
  }
}

/**
 * Re-point the module-level `currentState` cache to the plugin state actually embedded in
 * `view.state` (see docs/architecture/unified-undo.md's Checkpoints section). `currentState`
 * is normally kept in sync with the live view by `apply()` above -- but a checkpoint SWAP
 * (`view.updateState(checkpoint)`) replaces `view.state` wholesale without ever routing
 * through `apply()`, so after a swap `currentState` still points at the pre-swap EditorState's
 * plugin-state object, not the checkpoint's. Every function in this file that reads/writes
 * `currentState` (`resetAndSnapshot`, `detectPausedEditsAndSnapshot`, `updateSnapshotIds`,
 * `getBlockChanges`, ...) would then silently operate on a stale object: the first edit typed
 * after a structural undo would be diffed against the WRONG baseline and lost. Call this
 * immediately after every `updateState()`/`setState()` checkpoint swap, before pausing ends.
 */
export function rebindCurrentStateFromView(view: EditorView): void {
  currentState = blockSyncPluginKey.getState(view.state) ?? null;
}

/**
 * Reset sync state and rebuild snapshot from the current document.
 * Call after setContent() to prevent false insert/delete waves.
 * Unlike resetBlockSyncState() which clears lastSnapshot (causing all blocks
 * to appear as new on next transaction), this properly captures the current
 * document as the new baseline.
 */
// === Review fixes 1 and 2 (t-c51215b8): the re-tag after a whole-document write ===

/**
 * The document a whole-document write read (`getContentForWholeWrite`, api-content.ts), kept with a token and the mapping of every
 * document-changing transaction since. The re-tag that follows the write (`syncBlockIds` with `wholeDocumentWrite`) aligns the pushed
 * ids against THIS document, which the rows match by construction, and maps each block to the page as it is now, so a block added,
 * split or removed in between is placed by the mapping, never by position (review finding #3). `lastDoc` is the document the mapping
 * reaches: a state replaced without a transaction (setContent, a checkpoint swap) leaves it behind, and the re-tag then keeps the ids.
 */
interface WholeWriteRead {
  token: number;
  doc: Node;
  mapping: Mapping;
  lastDoc: Node;
}

let wholeWriteRead: WholeWriteRead | null = null;
let wholeWriteReadCounter = 0;

/** Records `doc` as the document a whole-document write is reading; returns the token Swift hands back with the re-tag. */
export function recordWholeWriteRead(doc: Node): number {
  wholeWriteReadCounter += 1;
  wholeWriteRead = { token: wholeWriteReadCounter, doc, mapping: new Mapping(), lastDoc: doc };
  return wholeWriteReadCounter;
}

/** The recorded read for `token` (and forgets it), or null when the token is not the latest read or the page changed without a
 * transaction since (nothing to map through). */
export function takeWholeWriteRead(token: number | undefined, currentDoc: Node): WholeWriteRead | null {
  const read = wholeWriteRead;
  wholeWriteRead = null;
  if (!read || token === undefined || read.token !== token || read.lastDoc !== currentDoc) return null;
  return read;
}

/** Every document-changing transaction extends the recorded read's mapping (called from the plugin's `apply`). */
function noteTransactionForWholeWriteRead(tr: Transaction): void {
  if (!wholeWriteRead || !tr.docChanged) return;
  if (tr.before !== wholeWriteRead.lastDoc) {
    // A transaction that does not start from the mapped document (a state was replaced in between): the mapping is broken.
    wholeWriteRead = null;
    return;
  }
  wholeWriteRead.mapping.appendMapping(tr.mapping);
  wholeWriteRead.lastDoc = tr.doc;
}

/**
 * Review fix 1: the insert and delete a whole-document re-tag queued must reach a report even when the outbox is holding (sync
 * paused, a press latched) and a settle resets the maps before it posts. The re-tag names them here; `resetAndSnapshot` and
 * `detectPausedEditsAndSnapshot` put back the ones still waiting in the maps after they clear them. Taken into a report (no longer in
 * the maps), they leave the carry.
 */
let retagCarry: { tempIds: Set<string>; deletes: Set<string> } | null = null;

/** Review fix 2: the temp ids whose insert has already been taken into a report and not yet acknowledged (in the baseline, no
 * longer pending): the re-tag must not send them again. */
export function reportedTempIds(): Set<string> {
  const out = new Set<string>();
  if (!currentState) return out;
  // While a detection waits for its debounce, the baseline already holds the newest blocks; only those that were in the snapshot
  // before the debounce began have been detected (and, not pending any more, reported).
  const detected = pendingOldSnapshot ?? currentState.lastSnapshot;
  for (const id of currentState.lastSnapshot.keys()) {
    if (id.startsWith('temp-') && detected.has(id) && !currentState.pendingInserts.has(id)) out.add(id);
  }
  return out;
}

/**
 * Round 4c (fix C; fb4b-verdict.md, second follow-up ruling): Swift refused a report whole for a stale write epoch (a whole-document
 * write bumped the epoch between the report's writer turn and its apply) and its acknowledgement said so. The inserts that report
 * carried were never written, and the page still counts them reported (`reportedTempIds`), so neither the re-tag nor a later
 * detection would send them again. Each one whose block still carries that temp id on the page goes back in the maps as an insert
 * built from the block as it is now (so it holds every later edit), and the next settle reports it under the current epoch. A block
 * gone from the page, or re-tagged with a row's id (it was in the write's read), or already pending, needs nothing. Returns how many
 * were put back.
 */
export function requeueRefusedInserts(tempIds: readonly string[]): number {
  if (!currentState || tempIds.length === 0) return 0;
  const state = currentState;
  const wanted = tempIds.filter(
    (id) => id.startsWith('temp-') && state.lastSnapshot.has(id) && !state.pendingInserts.has(id)
  );
  if (wanted.length === 0) return 0;
  const withoutThem = new Map(state.lastSnapshot);
  for (const id of wanted) withoutThem.delete(id);
  const inserts = computeChangeOps(withoutThem, state.lastSnapshot).filter(
    (op) => op.kind === 'insert' && wanted.includes(op.insert.tempId)
  );
  for (const op of inserts) {
    if (op.kind !== 'insert') continue;
    // The insert carries the block's current text: an update of it still waiting is folded in.
    state.pendingUpdates.delete(op.insert.tempId);
    state.pendingInserts.set(op.insert.tempId, op.insert);
  }
  if (inserts.length > 0) {
    noteReportDetected();
    noteReportSettled();
  }
  return inserts.length;
}

export function noteRetagCarry(tempIds: Iterable<string>, deletes: Iterable<string>): void {
  retagCarry = { tempIds: new Set(tempIds), deletes: new Set(deletes) };
  if (retagCarry.tempIds.size === 0 && retagCarry.deletes.size === 0) retagCarry = null;
}

function retagCarryStillPending(state: BlockSyncPluginState): { inserts: BlockInsert[]; deletes: string[] } | null {
  if (!retagCarry) return null;
  const inserts = [...retagCarry.tempIds].flatMap((id) => {
    const insert = state.pendingInserts.get(id);
    return insert ? [insert] : [];
  });
  const deletes = [...retagCarry.deletes].filter((id) => state.pendingDeletes.has(id));
  retagCarry =
    inserts.length + deletes.length > 0
      ? { tempIds: new Set(inserts.map((i) => i.tempId)), deletes: new Set(deletes) }
      : null;
  return retagCarry ? { inserts, deletes } : null;
}

function restoreRetagCarry(
  state: BlockSyncPluginState,
  carried: { inserts: BlockInsert[]; deletes: string[] } | null
): void {
  if (!carried) return;
  for (const insert of carried.inserts) {
    if (state.lastSnapshot.has(insert.tempId) && !state.pendingInserts.has(insert.tempId)) {
      // The block stays in the baseline: a later edit of it is detected as an update, which the maps merge into this insert.
      state.pendingInserts.set(insert.tempId, insert);
    }
  }
  for (const id of carried.deletes) {
    if (!state.lastSnapshot.has(id)) state.pendingDeletes.add(id);
  }
  syncLog(
    'BlockSync:retag',
    `carried ${carried.inserts.length} insert(s) and ${carried.deletes.length} delete(s) across a reset`
  );
}

export function resetAndSnapshot(doc: Node): void {
  if (!currentState) return;
  const carried = retagCarryStillPending(currentState);
  // Cancel any pending detect timer — its captured snapshots are stale
  if (detectTimer) {
    clearTimeout(detectTimer);
    detectTimer = null;
    pendingOldSnapshot = null;
    pendingNewSnapshot = null;
  }
  pendingIdRemap.clear();
  currentState.pendingUpdates.clear();
  currentState.pendingInserts.clear();
  currentState.pendingDeletes.clear();
  currentState.lastSnapshot = snapshotBlocks(doc);
  restoreRetagCarry(currentState, carried);
}

/**
 * Like resetAndSnapshot, but first detects any edits that happened while sync
 * was paused (comparing an EXPLICITLY CAPTURED baseline against the current
 * doc) and queues them as genuine pending changes instead of silently
 * discarding them.
 *
 * `baseline` must be a snapshot taken by the caller at the precise moment the
 * paused content push finished settling (e.g. right after setBlockIdsForTopLevel
 * assigns real IDs to freshly-pushed restored content) — NOT the ambient
 * `currentState.lastSnapshot`. That ambient value reflects whatever the doc
 * looked like *before* this pause began, which for a version-history restore
 * is typically an unrelated, already-reset-to-empty document (a separate,
 * unconditional project-switch reset runs immediately beforehand) — comparing
 * against it can never detect an edit to content that didn't exist until the
 * paused push itself. Requiring an explicit, correctly-timed baseline from the
 * caller avoids that entirely, regardless of what else may have mutated
 * ambient state before the pause started.
 *
 * Use ONLY when old and new doc represent the SAME logical document scope
 * (e.g. a version-history restore refreshing the full document) — NEVER when
 * scope is intentionally changing (zoom in/out, project switch), where the
 * two snapshots are expected to differ wholesale and diffing them would risk
 * spurious mass deletes/inserts.
 */
export function detectPausedEditsAndSnapshot(doc: Node, baseline: Map<string, BlockSnapshot>): void {
  if (!currentState) return;
  const carried = retagCarryStillPending(currentState);
  if (detectTimer) {
    clearTimeout(detectTimer);
    detectTimer = null;
    pendingOldSnapshot = null;
    pendingNewSnapshot = null;
  }
  pendingIdRemap.clear();
  currentState.pendingUpdates.clear();
  currentState.pendingInserts.clear();
  currentState.pendingDeletes.clear();

  const newSnapshot = snapshotBlocks(doc);
  detectChanges(baseline, newSnapshot, currentState);
  currentState.lastSnapshot = newSnapshot;
  restoreRetagCarry(currentState, carried);
  noteReportSettled();
}

/**
 * Like `detectPausedEditsAndSnapshot`, but deliberately does NOT clear
 * `pendingUpdates`/`pendingInserts`/`pendingDeletes` before diffing. Two callers, two
 * different reasons to keep the existing queue intact:
 *
 * 1. `setContentWithBlockIds`'s `preserveUserBlocks` push (api-content.ts, t-6a0d195d):
 *    that push already reconciled the EXISTING pending queue itself, surgically, via
 *    `reconcilePendingQueueAfterManagedRebuild` below (stripping only entries keyed by
 *    a managed id, and re-pointing any pending insert's stale `afterBlockId`) — a plain
 *    user edit queued before the rebuild landed, on a block that isn't part of the
 *    managed run, must survive this call untouched, not be wiped the way a wholesale
 *    `.clear()` would.
 * 2. `updateHeadingLevels` (api-content.ts, t-94369a83 Phase 2 §3): a SECOND caller
 *    that, unlike the first, does NOT pre-reconcile the pending queue at all — there is
 *    no managed-id rebuild here to reconcile against, just a surgical heading-level
 *    edit. It deliberately relies on the RAW diff against `baseline` to pick up the
 *    heading-level change itself as an ordinary pending update: this is exactly what
 *    lets the corrected level survive and later persist through the normal report
 *    write path even when the Swift-side system write that's supposed to persist it
 *    directly fails (see `ContentView+HierarchyEnforcement.swift`'s
 *    `persistEnforcedSections`, review findings #5/#6) — and it's also the reason a
 *    successful direct persist is followed by a second, ordinary edit-serialization
 *    write of the same row (finding #6, ruled a deliberate and safe consequence, not a
 *    defect, in `docs/architecture/document-writer.md`).
 *
 * `baseline` has the same contract as `detectPausedEditsAndSnapshot`'s: a snapshot the caller
 * captured at the moment its own paused push settled.
 */
export function detectPausedEditsKeepingPending(doc: Node, baseline: Map<string, BlockSnapshot>): void {
  if (!currentState) return;
  if (detectTimer) {
    clearTimeout(detectTimer);
    detectTimer = null;
    pendingOldSnapshot = null;
    pendingNewSnapshot = null;
  }
  pendingIdRemap.clear();

  const newSnapshot = snapshotBlocks(doc);
  detectIntoQueues(baseline, newSnapshot, currentState);
  currentState.lastSnapshot = newSnapshot;
  noteReportSettled();
}

/**
 * Queue the edits made since block-sync's own last baseline, then re-baseline (quick undo of a section delete, plan C1).
 *
 * `resetAndSnapshot` set the baseline when the restore finished, and `setSyncPaused(true)` kept `apply` from touching it
 * afterwards (it returns the state untouched while paused), so `currentState.lastSnapshot` still IS the restored document with
 * the ids it had then (re-keyed by `updateSnapshotIds` when Swift confirmed temp ids in the meantime). Whatever the document
 * differs by now is what the user typed while sync was paused. Same diff and same keep-the-queue rule as
 * `detectPausedEditsKeepingPending`; only the baseline comes from the plugin instead of the caller.
 */
export function detectEditsSinceSnapshot(doc: Node): { updates: number; inserts: number; deletes: number } {
  if (!currentState) return { updates: 0, inserts: 0, deletes: 0 };
  const before = currentState;
  const [u, i, d] = [before.pendingUpdates.size, before.pendingInserts.size, before.pendingDeletes.size];
  detectPausedEditsKeepingPending(doc, before.lastSnapshot);
  // Counts of what the diff added to the queue (diagnostics only). The queue is edited in place, so `before` is still the state.
  return {
    updates: Math.max(0, before.pendingUpdates.size - u),
    inserts: Math.max(0, before.pendingInserts.size - i),
    deletes: Math.max(0, before.pendingDeletes.size - d),
  };
}

/**
 * Reconciles the pending block-sync queue after a `preserveUserBlocks` rebuild push
 * (`setContentWithBlockIds`'s merge-then-diff path, api-content.ts, via `mergeManagedBlocks`,
 * t-6a0d195d). Two independent corrections:
 *
 * 1. Any pending update/delete keyed by an id that was managed in THIS push (old or new —
 *    `managedIdsThisPush`) is dropped: that block's content was just authoritatively replaced
 *    by the rebuild itself, so a stale pending update/delete referencing it would be wrong to
 *    replay against whatever the rebuild just wrote.
 * 2. Any pending INSERT whose `afterBlockId` names an id that is no longer present in the
 *    merged document (`mergedIds`, the final top-level id array in doc order) is re-pointed to
 *    the id immediately preceding the insert's OWN tempId in that same array — i.e. the nearest
 *    surviving id, found by walking backward from the insert's actual position in the merged
 *    document, not from wherever its old `afterBlockId` used to sit. `undefined` when the
 *    insert's tempId is now first in `mergedIds` (doc start) or isn't found there at all
 *    (shouldn't happen — a pending insert's temp id is always a user id, which
 *    `mergeManagedBlocks` always preserves).
 */
export function reconcilePendingQueueAfterManagedRebuild(
  managedIdsThisPush: ReadonlySet<string>,
  mergedIds: readonly string[],
  // Slice 0 measurement only: what Swift said this rebuild was ('notes' | 'bibliography' | 'footnote'), for the typing trace.
  traceKind?: string
): void {
  if (!currentState) return;
  const tracing = isTraceTypingOn();
  for (const id of managedIdsThisPush) {
    // Typing trace (typing-trace.ts): a queued, unsaved edit to this block is dropped here because the rebuild replaced the
    // block. Reports only; the drop below is unchanged.
    if (tracing && currentState.pendingUpdates.has(id)) noteRebuildReplacedPending(traceKind, id);
    currentState.pendingUpdates.delete(id);
    currentState.pendingDeletes.delete(id);
  }
  repointPendingInsertsAfterManagedRebuild(mergedIds);
}

/** The second correction of `reconcilePendingQueueAfterManagedRebuild` (its doc comment, item 2). */
function repointPendingInsertsAfterManagedRebuild(mergedIds: readonly string[]): void {
  if (!currentState || currentState.pendingInserts.size === 0) return;
  const survivingSet = new Set(mergedIds);
  // Plan v2 F1: a `beforeBlockId` the rebuild took away is re-pointed to the next surviving id after the insert's own position
  // that is real and not managed (the rule computeChangeOps uses), or cleared when there is none.
  const managed = getManagedBlockIds();
  for (const [tempId, insert] of currentState.pendingInserts) {
    if (insert.beforeBlockId === undefined || survivingSet.has(insert.beforeBlockId)) continue;
    const idx = mergedIds.indexOf(tempId);
    const follower =
      idx < 0 ? undefined : mergedIds.slice(idx + 1).find((id) => !id.startsWith('temp-') && !managed.has(id));
    currentState.pendingInserts.set(tempId, { ...insert, beforeBlockId: follower });
    syncLog(
      'BlockSync:reconcile',
      `re-pointed pending insert tempId=${tempId.slice(0, 13)} beforeBlockId ` +
        `${insert.beforeBlockId.slice(0, 8)}→${follower?.slice(0, 8) ?? 'none'}`
    );
  }
  for (const [tempId, insert] of currentState.pendingInserts) {
    if (insert.afterBlockId === undefined || survivingSet.has(insert.afterBlockId)) continue;
    const idx = mergedIds.indexOf(tempId);
    if (idx <= 0) {
      // #6 (round-3 review): re-pointing to "no afterBlockId" alone isn't enough -- Swift's
      // insert-placement (BlockSyncService) reads atDocumentStart, not merely an absent
      // afterBlockId, to mean "insert at the start of the document." Without this, a
      // re-pointed insert that lands at index 0 gets appended at the END of the document
      // instead.
      currentState.pendingInserts.set(tempId, { ...insert, afterBlockId: undefined, atDocumentStart: true });
      syncLog(
        'BlockSync:reconcile',
        `re-pointed pending insert tempId=${tempId.slice(0, 13)} afterBlockId ${insert.afterBlockId.slice(0, 8)}→(doc start, atDocumentStart=true)`
      );
    } else {
      const repointed = mergedIds[idx - 1];
      currentState.pendingInserts.set(tempId, { ...insert, afterBlockId: repointed });
      syncLog(
        'BlockSync:reconcile',
        `re-pointed pending insert tempId=${tempId.slice(0, 13)} afterBlockId ${insert.afterBlockId.slice(0, 8)}→${repointed.slice(0, 8)}`
      );
    }
  }
}

/** #8 (round-3 review): whether `id` currently has a pending, not-yet-synced update queued.
 * `mergeManagedBlocks`'s caller (api-content.ts) uses this to keep an in-window local edit to a
 * managed-FLAGGED node (a footnote-definition body, or ordinary user prose that happens to live
 * inside the Notes section -- `managedBlockIds` today covers the whole `isBibliography ||
 * isNotes` row set, not just the machine-generated heading/entries) from being silently
 * discarded the same way this task's own bug discarded edits before the fix. */
export function hasPendingUpdateForId(id: string): boolean {
  return currentState?.pendingUpdates.has(id) ?? false;
}

/**
 * Fully clear module state (call when destroying editor instance)
 */
export function destroyBlockSyncState(): void {
  // Cancel any pending detect timer — prevents stale snapshot from leaking into next editor
  if (detectTimer) {
    clearTimeout(detectTimer);
    detectTimer = null;
    pendingOldSnapshot = null;
    pendingNewSnapshot = null;
  }
  pendingIdRemap.clear();
  heldBaselines.clear();
  if (currentState) {
    currentState.pendingUpdates.clear();
    currentState.pendingInserts.clear();
    currentState.pendingDeletes.clear();
    currentState.lastSnapshot.clear();
  }
  currentState = null;
}
