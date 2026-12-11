// Check documentation links, anchors, reachability, language consistency, and
// hygiene across maintained Markdown docs.
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const strict = process.argv.includes('--strict');

const errors = [];
const warnings = [];
const report = (list, file, line, rule, message) => list.push({ file, line, rule, message });

async function walk(directory) {
  if (!fsExists(directory)) return [];
  const entries = await fsp.readdir(directory, { withFileTypes: true });
  const files = [];
  for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(directory, entry.name);
    if (entry.isDirectory()) files.push(...(await walk(full)));
    else if (entry.isFile() && entry.name.endsWith('.md')) files.push(full);
  }
  return files;
}

// Blank out fenced code blocks while keeping exact 1-based line numbers.
function stripCodeFences(source) {
  const lines = source.split('\n');
  let fence = null;
  return lines
    .map((line) => {
      if (fence) {
        const closeRe = new RegExp(`^\\s*${fence.char}{${fence.len},}\\s*$`);
        if (closeRe.test(line)) fence = null;
        return '';
      }
      const open = line.match(/^\s*(`{3,}|~{3,})/);
      if (open) {
        fence = { char: open[1][0], len: open[1].length };
        return '';
      }
      return line;
    })
    .join('\n');
}

function slug(heading) {
  return heading
    .trim()
    .toLowerCase()
    .replace(/<[^>]*>/g, '')
    .replace(/[`*_~]/g, '')
    .replace(/[^\p{L}\p{N}\s-]/gu, '')
    .replace(/\s+/g, '-');
}

function headingsOf(source) {
  const prose = stripCodeFences(source);
  return new Set([...prose.matchAll(/^#{1,6}\s+(.+)$/gm)].map((match) => slug(match[1])));
}

function linksOf(source) {
  const prose = stripCodeFences(source);
  const links = [];
  for (const match of prose.matchAll(/!?\[[^\]]*\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g)) {
    links.push({ target: match[1], index: match.index });
  }
  for (const match of prose.matchAll(/^\s*\[[^\]]+\]:\s*(\S+)/gm)) {
    links.push({ target: match[1], index: match.index });
  }
  return links;
}

const languageHints = {
  fr: /\b(le|la|les|des|une|est|pour|avec|dans|sur|par|pas|plus|sans|chaque|être|doit|peut)\b/gi,
  en: /\b(the|and|with|this|that|from|are|is|not|into|each|must|when|which)\b/gi,
};

const docsRoot = path.join(root, 'docs');
const docsFiles = await walk(docsRoot);
const rootFiles = [
  'README.md',
  'CONTRIBUTING.md',
  'SECURITY.md',
  'CHANGELOG.md',
  'CODE_OF_CONDUCT.md',
  'THIRD_PARTY_NOTICES.md',
  'tools/README.md',
  'tests/codegen/README.md',
  'tests/golden/README.md',
  'tests/runner/README.md',
]
  .map((rel) => path.join(root, rel))
  .filter((full) => fsExists(full));

const files = [
  ...docsFiles,
  ...(await walk(path.join(root, 'examples'))),
  ...(await walk(path.join(root, '.github'))),
  ...rootFiles,
];

const sourceCache = new Map();
async function readCached(filePath) {
  if (!sourceCache.has(filePath)) {
    sourceCache.set(filePath, await fsp.readFile(filePath, 'utf8'));
  }
  return sourceCache.get(filePath);
}

for (const file of files) {
  const rel = path.relative(root, file).split(path.sep).join('/');
  const source = await readCached(file);
  const prose = stripCodeFences(source);
  const directory = path.dirname(file);

  source.split('\n').forEach((line, idx) => {
    if (line.includes('\u2014')) {
      report(
        errors,
        rel,
        idx + 1,
        'em-dash',
        'em-dash (U+2014) is forbidden; use standard punctuation',
      );
    }
  });

  for (const { target, index } of linksOf(source)) {
    const line = source.slice(0, index).split('\n').length;
    if (/^(https?:|mailto:|tel:)/.test(target)) continue;
    const [beforeHash, anchor] = target.split('#');
    const rawPath = beforeHash.split('?')[0];
    const targetPath = rawPath ? path.resolve(directory, decodeURIComponent(rawPath)) : file;
    if (!fsExists(targetPath)) {
      report(errors, rel, line, 'link', `missing target ${target}`);
      continue;
    }
    if (!anchor || /^L\d+(-L\d+)?$/.test(anchor)) continue;
    const targetSource = targetPath === file ? source : await readCached(targetPath);
    if (!headingsOf(targetSource).has(anchor.toLowerCase())) {
      report(errors, rel, line, 'anchor', `missing heading #${anchor} in ${rawPath || rel}`);
    }
  }

  // Flag both purely French docs and mixed FR/EN docs in the English docs tree.
  const fr = (prose.match(languageHints.fr) ?? []).length;
  const en = (prose.match(languageHints.en) ?? []).length;
  const smaller = Math.min(fr, en);
  const larger = Math.max(fr, en);
  if (fr >= 10 && fr > en) {
    report(
      warnings,
      rel,
      1,
      'language',
      `French documentation in English docs tree (${fr} fr, ${en} en)`,
    );
  } else if (smaller >= 20 && smaller / larger >= 0.2) {
    report(warnings, rel, 1, 'language', `mixed French/English hints (${fr} fr, ${en} en)`);
  }
}

const indexDoc = path.join(docsRoot, 'index.md');
if (!fsExists(indexDoc)) {
  report(warnings, 'docs/index.md', 1, 'index', 'missing docs index');
} else {
  const reachable = new Set([indexDoc]);
  const queue = [indexDoc];
  while (queue.length > 0) {
    const current = queue.shift();
    const currentSource = await readCached(current);
    const currentDir = path.dirname(current);
    for (const { target } of linksOf(currentSource)) {
      if (/^(https?:|mailto:|tel:)/.test(target)) continue;
      const [beforeHash] = target.split('#');
      const rawPath = beforeHash.split('?')[0];
      if (!rawPath) continue;
      const resolved = path.resolve(currentDir, decodeURIComponent(rawPath));
      if (
        resolved.startsWith(`${docsRoot}${path.sep}`) &&
        resolved.endsWith('.md') &&
        fsExists(resolved) &&
        !reachable.has(resolved)
      ) {
        reachable.add(resolved);
        queue.push(resolved);
      }
    }
  }
  for (const docFile of docsFiles) {
    if (!reachable.has(docFile)) {
      const rel = path.relative(root, docFile).split(path.sep).join('/');
      report(warnings, rel, 1, 'orphan', 'document is not reachable from docs/index.md');
    }
  }
}

const compilerDoc = path.join(docsRoot, 'compiler.md');
if (fsExists(compilerDoc)) {
  const lines = (await readCached(compilerDoc)).split('\n').length;
  if (lines > 250) {
    report(
      warnings,
      'docs/compiler.md',
      1,
      'compiler-size',
      `${lines} lines; split into docs/compiler/`,
    );
  }
}

for (const list of [errors, warnings]) {
  for (const entry of list) {
    (list === errors ? console.error : console.warn)(
      `${entry.file}:${entry.line}: ${entry.rule}: ${entry.message}`,
    );
  }
}

console.log(`${files.length} docs checked: ${errors.length} errors, ${warnings.length} warnings.`);
if (errors.length > 0 || (strict && warnings.length > 0)) process.exitCode = 1;

function fsExists(target) {
  try {
    fs.statSync(target);
    return true;
  } catch {
    return false;
  }
}
