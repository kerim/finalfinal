// The import graph of web/codemirror/src has no loop (t-1ea8e72b).
//
// Until this test, the structural-undo files formed one: api.ts imported api-structural-markdown.ts (for `installState` and `trace`),
// api-structural-markdown.ts imported undo-coordinator.ts, and undo-coordinator.ts imported api.ts (for `clearHistory`). A loop like that
// works until the load order changes, and then a `const` or a class from the file still loading is read too early. The shared pieces now
// live in state-install.ts, which imports none of those files.
//
// The imports are read with the TypeScript compiler's own parser, not a regular expression: a lazy multi-line pattern once ran one import
// into the next line and reported a loop that was not there.
//
// What counts as an edge (what the bundler loads at run time):
//   * `import x from './a'`, `import { x } from './a'`, `import * as x from './a'`, `import './a'` (a side-effect import),
//   * `export { x } from './a'`, `export * from './a'`, `export * as x from './a'`,
//   * a real `import('./a')` call.
// What does not: `import type ...`, `export type ...`, a named list whose every item is `type` (and no default or namespace binding), and
// `import('./a')` written in a TYPE position (types.ts does this for api-structural-markdown.ts), which TypeScript erases.
// A value import that is only ever used as a type counts as an edge here; write `import type` for it.
//
// Break patch: in undo-coordinator.ts put `import { clearHistory } from './api';` back in place of the `./state-install` import.
// Predicted failure: `the import graph of web/codemirror/src has a loop`.

import { readdirSync, readFileSync } from 'node:fs';
import { posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import ts from 'typescript';
import { describe, expect, it } from 'vitest';

/** The module specifiers a file loads at run time, in source order (relative or not, as written). */
export function runtimeSpecifiers(fileName: string, text: string): string[] {
  const source = ts.createSourceFile(fileName, text, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
  const found: string[] = [];
  const specifierOf = (node: ts.Expression | undefined): string | null =>
    node && (ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node)) ? node.text : null;

  const visit = (node: ts.Node): void => {
    if (ts.isImportDeclaration(node)) {
      const specifier = specifierOf(node.moduleSpecifier);
      const clause = node.importClause;
      if (specifier !== null) {
        let typeOnly = false;
        if (clause) {
          const named = clause.namedBindings;
          const allNamedAreTypes =
            named !== undefined &&
            ts.isNamedImports(named) &&
            named.elements.length > 0 &&
            named.elements.every((e) => e.isTypeOnly);
          // `import type X from`, or `import { type A, type B } from` with no default and no namespace binding.
          typeOnly = clause.isTypeOnly || (clause.name === undefined && allNamedAreTypes);
        }
        if (!typeOnly) found.push(specifier);
      }
    } else if (ts.isExportDeclaration(node)) {
      const specifier = specifierOf(node.moduleSpecifier);
      if (specifier !== null) {
        const clause = node.exportClause;
        const allNamedAreTypes =
          clause !== undefined &&
          ts.isNamedExports(clause) &&
          clause.elements.length > 0 &&
          clause.elements.every((e) => e.isTypeOnly);
        if (!node.isTypeOnly && !allNamedAreTypes) found.push(specifier);
      }
    } else if (ts.isImportEqualsDeclaration(node)) {
      const reference = node.moduleReference;
      if (!node.isTypeOnly && ts.isExternalModuleReference(reference)) {
        const specifier = specifierOf(reference.expression);
        if (specifier !== null) found.push(specifier);
      }
    } else if (ts.isCallExpression(node) && node.expression.kind === ts.SyntaxKind.ImportKeyword) {
      // `import('./a')` as an expression. (`import('./a')` in a type position is an ImportTypeNode, a different node kind: never reached here.)
      const specifier = specifierOf(node.arguments[0]);
      if (specifier !== null) found.push(specifier);
    }
    ts.forEachChild(node, visit);
  };
  visit(source);
  return found;
}

/**
 * The file a relative specifier names, as a module id (the file name without `.ts`), or null when it leaves the folder or names nothing
 * in it. Accepts './x', './x.ts', './x.js' and './x/index'. `fromId` is the importing file's own id.
 */
export function resolveSpecifier(specifier: string, fromId: string, known: ReadonlySet<string>): string | null {
  if (!specifier.startsWith('.')) return null;
  const joined = posix.normalize(posix.join(posix.dirname(fromId), specifier));
  const stripped = joined.replace(/\.(ts|js)$/, '');
  if (known.has(stripped)) return stripped;
  const index = posix.join(stripped, 'index');
  return known.has(index) ? index : null;
}

/** Tarjan's strongly connected components. Each returned component is a list of node ids; a lone node with no self-edge is a size-1 component. */
export function stronglyConnected(graph: ReadonlyMap<string, ReadonlySet<string>>): string[][] {
  let counter = 0;
  const index = new Map<string, number>();
  const low = new Map<string, number>();
  const onStack = new Set<string>();
  const stack: string[] = [];
  const components: string[][] = [];

  const connect = (node: string): void => {
    index.set(node, counter);
    low.set(node, counter);
    counter += 1;
    stack.push(node);
    onStack.add(node);
    for (const next of graph.get(node) ?? []) {
      if (!index.has(next)) {
        connect(next);
        low.set(node, Math.min(low.get(node)!, low.get(next)!));
      } else if (onStack.has(next)) {
        low.set(node, Math.min(low.get(node)!, index.get(next)!));
      }
    }
    if (low.get(node) === index.get(node)) {
      const component: string[] = [];
      let member: string;
      do {
        member = stack.pop()!;
        onStack.delete(member);
        component.push(member);
      } while (member !== node);
      components.push(component);
    }
  };

  for (const node of graph.keys()) if (!index.has(node)) connect(node);
  return components;
}

/** The graph of the real folder: module id -> the module ids it loads at run time. Also the relative specifiers that named nothing. */
function readFolderGraph(): { graph: Map<string, Set<string>>; unresolved: string[] } {
  const folder = fileURLToPath(new URL('../', import.meta.url));
  const files = readdirSync(folder, { withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name.endsWith('.ts') && !entry.name.endsWith('.d.ts'))
    .map((entry) => entry.name);
  const known = new Set(files.map((name) => name.replace(/\.ts$/, '')));
  const graph = new Map<string, Set<string>>();
  const unresolved: string[] = [];
  for (const name of files) {
    const id = name.replace(/\.ts$/, '');
    const targets = new Set<string>();
    for (const specifier of runtimeSpecifiers(name, readFileSync(`${folder}${name}`, 'utf8'))) {
      const target = resolveSpecifier(specifier, id, known);
      if (target !== null) targets.add(target);
      // A relative specifier that stays inside this folder, names a script, and still resolves to nothing is a parser or resolver fault.
      else if (specifier.startsWith('./') && !/\.(css|json|svg|png)$/.test(specifier))
        unresolved.push(`${name}: ${specifier}`);
    }
    graph.set(id, targets);
  }
  return { graph, unresolved };
}

describe('the import-cycle check itself (so a green result means something)', () => {
  const specs = (text: string): string[] => runtimeSpecifiers('x.ts', text);

  it('IC1 counts value imports, side-effect imports, re-exports and a real import() call', () => {
    const text = [
      "import a from './a';",
      "import { b } from './b';",
      "import * as c from './c';",
      "import './d';",
      "export { e } from './e';",
      "export * from './f';",
      "export * as g from './g';",
      "const lazy = () => import('./h');",
      "import { type T, value } from './i';",
      "import Default, { type U } from './j';",
    ].join('\n');
    expect(specs(text)).toEqual(['./a', './b', './c', './d', './e', './f', './g', './h', './i', './j']);
  });

  it('IC2 skips every type-only form and an import() written in a type position', () => {
    const text = [
      "import type { A } from './a';",
      "import type Whole from './b';",
      "import { type C, type D } from './c';",
      "export type { E } from './e';",
      "export { type F } from './f';",
      "export type * from './g';",
      "type Lazy = import('./h').Thing;",
      "let probe: typeof import('./i');",
    ].join('\n');
    expect(specs(text)).toEqual([]);
  });

  it('IC3 reads a multi-line import list as one import and never runs it into the next line', () => {
    const text = [
      'import {',
      '  one,',
      '  type Two,',
      "} from './first';",
      "import type { Three } from './second';",
      "import { four } from './third';",
    ].join('\n');
    expect(specs(text)).toEqual(['./first', './third']);
  });

  it('IC4 resolves ./x, ./x.ts, ./x.js and ./x/index to the same module and ignores what is not in the folder', () => {
    const known = new Set(['a', 'x', 'dir/index']);
    expect(resolveSpecifier('./x', 'a', known)).toBe('x');
    expect(resolveSpecifier('./x.ts', 'a', known)).toBe('x');
    expect(resolveSpecifier('./x.js', 'a', known)).toBe('x');
    expect(resolveSpecifier('./dir', 'a', known)).toBe('dir/index');
    expect(resolveSpecifier('./dir/index.ts', 'a', known)).toBe('dir/index');
    expect(resolveSpecifier('../../shared/log-safe', 'a', known)).toBeNull();
    expect(resolveSpecifier('@codemirror/state', 'a', known)).toBeNull();
    expect(resolveSpecifier('./missing', 'a', known)).toBeNull();
  });

  it('IC5 finds a loop of three files and a self-import, and reports a chain as no loop', () => {
    const loop = new Map<string, Set<string>>([
      ['a', new Set(['b'])],
      ['b', new Set(['c'])],
      ['c', new Set(['a', 'd'])],
      ['d', new Set()],
    ]);
    const loops = stronglyConnected(loop).filter((component) => component.length > 1);
    expect(loops).toHaveLength(1);
    expect([...loops[0]].sort()).toEqual(['a', 'b', 'c']);

    const chain = new Map<string, Set<string>>([
      ['a', new Set(['b'])],
      ['b', new Set(['c'])],
      ['c', new Set()],
    ]);
    expect(stronglyConnected(chain).filter((component) => component.length > 1)).toEqual([]);
  });
});

describe('web/codemirror/src import graph', () => {
  const { graph, unresolved } = readFolderGraph();

  it('IC6 read the real folder: many files, the known edges, every script import resolved', () => {
    // A parser that read nothing, or lost every edge, would find no loop. These are the premises the loop check stands on.
    expect(graph.size).toBeGreaterThan(20);
    const edgeCount = [...graph.values()].reduce((sum, targets) => sum + targets.size, 0);
    expect(edgeCount).toBeGreaterThan(40);
    expect(graph.get('api')).toContain('state-install');
    expect(graph.get('api-structural-markdown')).toContain('state-install');
    expect(graph.get('api-structural-markdown-reorder')).toContain('api-structural-markdown');
    expect(graph.get('main')).toContain('api');
    // types.ts only names api-structural-markdown in a type position, so it is not an edge.
    expect(graph.get('types')).not.toContain('api-structural-markdown');
    expect(unresolved).toEqual([]);
  });

  it('IC7 the leaf state-install.ts imports none of the files it sits below', () => {
    const targets = [...(graph.get('state-install') ?? [])];
    for (const forbidden of ['api', 'api-structural-markdown', 'undo-coordinator', 'notes-region-sort']) {
      expect(targets).not.toContain(forbidden);
    }
  });

  it('IC8 no file is part of an import loop', () => {
    const loops = stronglyConnected(graph)
      .filter((component) => component.length > 1)
      .map((component) => component.sort());
    expect(
      loops,
      `the import graph of web/codemirror/src has a loop; the files in it: ${loops.map((l) => l.join(' <-> ')).join(' | ')}`
    ).toEqual([]);
    // A file that imports itself is a one-file loop.
    const selfImports = [...graph.entries()].filter(([id, targets]) => targets.has(id)).map(([id]) => id);
    expect(selfImports).toEqual([]);
  });
});
