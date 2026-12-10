// Structural rules, layer boundaries, and PureScript source parsers for
// `tools/check/check-conventions.mjs`.

export const moduleLimit = 400;
export const functionLimit = 60;

// Safety valves are not pass settings: numeric thresholds belong to
// Phpurs.Budget. CLI numeric option bounds stay exempt.
export const budgetExempt = new Set([
  'src/Phpurs/Budget.purs',
  'src/Phpurs/Build/PurmetaBudget.purs',
  'src/Phpurs/Build/RewriteLimit.purs',
]);

const skipKeywords = new Set([
  'module',
  'import',
  'type',
  'data',
  'newtype',
  'class',
  'instance',
  'derive',
  'foreign',
  'infix',
  'infixl',
  'infixr',
]);

// Layer boundaries: lower layers never depend on orchestration or printing.
export const layerRules = [
  {
    layer: /^Phpurs\.(Budget|Hash|RuntimeNames)$/,
    allows: () => false,
    message: 'core leaf modules must not depend on internal compiler modules',
  },
  {
    layer: /^Phpurs\.PhpAst(\.|$)/,
    allows: (name) => /^Phpurs\.PhpAst(\.|$)/.test(name),
    message: 'PhpAst is a base layer and may only depend on PhpAst modules',
  },
  {
    layer: /^Phpurs\.Frontend(\.|$)/,
    allows: (name) => /^Phpurs\.Frontend(\.|$)/.test(name),
    message: 'Frontend may only depend on Frontend modules',
  },
  {
    layer: /^Phpurs\.TastPass\.Common(\.|$)/,
    allows: (name) => /^Phpurs\.TastPass\.Common(\.|$)/.test(name),
    message: 'TastPass.Common helpers may only depend on TastPass.Common modules',
  },
  {
    layer: /^Phpurs\.PhpPass\.ArrayRefs(\.|$)/,
    allows: (name) => /^(Phpurs\.PhpPass\.ArrayRefs|Phpurs\.PhpAst)(\.|$)/.test(name),
    message: 'PhpPass.ArrayRefs may only depend on ArrayRefs and PhpAst modules',
  },
  {
    layer: /^Phpurs\.PhpPass(\.|$)/,
    allows: (name) =>
      /^(Phpurs\.PhpPass|Phpurs\.PhpAst)(\.|$)/.test(name) || name === 'Phpurs.RuntimeNames',
    message: 'PhpPass may only depend on PhpPass, PhpAst and RuntimeNames',
  },
  {
    layer: /^Phpurs\.Printer(\.|$)/,
    allows: (name) =>
      /^(Phpurs\.Printer|Phpurs\.PhpAst)(\.|$)/.test(name) || name === 'Phpurs.RuntimeNames',
    message: 'Printer may only depend on Printer, PhpAst and RuntimeNames',
  },
];

export const forbiddenImports = [
  {
    from: /^Phpurs\./,
    to: /^Main(\.|$)/,
    message: 'compiler modules must not depend on the Main orchestration layer',
  },
  {
    from: /^Phpurs\.CodeGen(\.|$)/,
    to: /^Phpurs\.(Printer|Frontend|Build)(\.|$)/,
    message: 'CodeGen must not depend on Printer, Frontend or Build',
  },
  {
    from: /^Phpurs\.TastPass(\.|$)/,
    to: /^Phpurs\.(CodeGen\.(Expr|Declarations|Bindings|Context|Tco|Effects|Intrinsics|Loops)|Frontend|Build)(\.|$)/,
    message: 'TAST passes must not depend on CodeGen lowering internals, Frontend or Build',
  },
  {
    from: /^Main\.(Selection|Options|Prepare|Init)$/,
    to: /^Main(\.|$)/,
    message: 'leaf Main modules must not depend on other Main modules',
  },
];

// Count physical lines without an extra empty line for the trailing newline.
export function lineCount(source) {
  const lines = source.split('\n');
  return source.endsWith('\n') ? lines.length - 1 : lines.length;
}

// Return top-level declarations with their measured span. Only the first line
// of a declaration and its final content line matter: comments and blank lines
// between declarations are attributed to neither side.
export function declarations(source) {
  const lines = source.split('\n');
  const found = [];
  let current = null;
  let blockComment = false;

  const close = () => {
    if (current === null) return;
    found.push({
      name: current.name,
      line: current.line,
      length: current.lastContent - current.line + 1,
    });
    current = null;
  };

  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    const trimmed = line.trim();

    if (blockComment) {
      if (line.includes('-}')) blockComment = false;
      continue;
    }
    if (trimmed === '') continue;
    if (line.trimStart().startsWith('{-') && !line.includes('-}')) {
      blockComment = true;
      if (!/^\s/.test(line)) close();
      continue;
    }
    if (/^\s/.test(line)) {
      if (current !== null) current.lastContent = index + 1;
      continue;
    }
    if (line.startsWith('--') || line.startsWith('|')) {
      close();
      continue;
    }

    const keyword = line.match(/^([a-z]+)/)?.[1];
    if (keyword && skipKeywords.has(keyword)) {
      close();
      continue;
    }

    const nameMatch = line.match(/^([A-Za-z_][\w']*|\([^)]*\))/);
    if (!nameMatch) {
      close();
      continue;
    }
    const name = nameMatch[1];
    if (current !== null && current.name === name) {
      current.lastContent = index + 1;
      continue;
    }
    close();
    current = { name, line: index + 1, lastContent: index + 1 };
  }
  close();
  return found;
}

export function importsOf(source) {
  return [...source.matchAll(/^import\s+([\w.]+)/gm)].map((match) => ({
    name: match[1],
    line: source.slice(0, match.index).split('\n').length,
  }));
}

export function moduleNameOf(source) {
  return source.match(/^module\s+([\w.]+)/m)?.[1] ?? '<unknown>';
}

export function rawSentinelsOf(lines) {
  return lines
    .map((line, index) => ({ line, index }))
    .filter(({ line }) => /PhpRaw\s+""/.test(line) && !/\bPhpRaw\s+""\s*->/.test(line));
}

export function findBudgetLiterals(source) {
  const hits = [];
  source.split('\n').forEach((line, index) => {
    const code = line.replace(/"(?:[^"\\]|\\.)*"/g, '""').replace(/--.*$/, '');
    for (const match of code.matchAll(/\b(?:[1-9][0-9]{2,}|[7-9][0-9]|6[4-9])\b/g)) {
      hits.push({ line: index + 1, literal: match[0] });
    }
  });
  return hits;
}

export function emDashLinesOf(source) {
  const lines = [];
  source.split('\n').forEach((line, index) => {
    if (line.includes('\u2014')) lines.push(index + 1);
  });
  return lines;
}

export function hasForeignImport(source) {
  return /^foreign import\s+(?!data\b)/m.test(source);
}
