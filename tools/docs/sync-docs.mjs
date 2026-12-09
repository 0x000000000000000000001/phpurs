#!/usr/bin/env node
// Synchronize (or --check) the package.json version across compiler source,
// Nix flake, installer, README, and governance docs.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));
const checkOnly = process.argv.includes('--check');

const pkg = JSON.parse(fs.readFileSync(path.join(rootDir, 'package.json'), 'utf8'));
const ver = pkg.version;
if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(ver)) {
  throw new Error(`Invalid SemVer in package.json: ${ver}`);
}

const VER_RE = '\\d+\\.\\d+\\.\\d+(?:-[0-9A-Za-z.-]+)?';

const IDENTITY_BLOCK = [
  '<!-- phpurs:identity:start -->',
  '| Item | Source of truth |',
  '| --- | --- |',
  '| Package | `phpurs` |',
  `| Documentation target | \`${ver}\`, the version in this checkout |`,
  '| Published release | [Latest GitHub release](https://github.com/0x000000000000000000001/phpurs/releases/latest) |',
  '| npm registry | [Current npm versions](https://www.npmjs.com/package/phpurs?activeTab=versions) |',
  '| Source version | [`package.json`](../package.json) |',
  '| Versioning | [Semantic Versioning 2.0.0](https://semver.org/) |',
  `| Version tag | \`v${ver}\` (annotated tag, SHA-256 checksums, GitHub build provenance) |`,
  '<!-- phpurs:identity:end -->',
].join('\n');

const rules = [
  {
    file: 'src/Main/Options.purs',
    update: (s) => s.replace(new RegExp(`(phpursVersion = ")${VER_RE}(")`), `$1${ver}$2`),
  },
  {
    file: 'flake.nix',
    update: (s) =>
      s
        .replace(new RegExp(`(version = ")${VER_RE}(";)`), `$1${ver}$2`)
        .replace(new RegExp(`(grep -q 'phpurs )${VER_RE}(' version\\.log)`), `$1${ver}$2`),
  },
  {
    file: 'install.sh',
    update: (s) =>
      s
        .replace(new RegExp(`(PHPURS_VERSION=)${VER_RE}`, 'g'), `$1${ver}`)
        .replace(new RegExp(`(\\(e\\.g\\. )${VER_RE}( or v)${VER_RE}(\\))`), `$1${ver}$2${ver}$3`),
  },
  {
    file: 'README.md',
    update: (s) =>
      s
        .replace(new RegExp(`(Pin a specific version \\(\`)${VER_RE}(\`)`, 'g'), `$1${ver}$2`)
        .replace(new RegExp(`(PHPURS_VERSION=)${VER_RE}`, 'g'), `$1${ver}`)
        .replace(new RegExp(`(phpurs@)${VER_RE}`, 'g'), `$1${ver}`)
        .replace(new RegExp(`(github:0x000000000000000000001/phpurs/v)${VER_RE}`, 'g'), `$1${ver}`)
        .replace(new RegExp(`(git checkout v)${VER_RE}`, 'g'), `$1${ver}`)
        .replace(new RegExp(`(phpurs-)${VER_RE}(-<target>)`, 'g'), `$1${ver}$2`)
        .replace(
          new RegExp(
            `(\\[release \`v)${VER_RE}(\`\\]\\(https://github\\.com/0x000000000000000000001/phpurs/releases/tag/v)${VER_RE}(\\))`,
            'g',
          ),
          `$1${ver}$2${ver}$3`,
        )
        .replace(
          new RegExp(`((?:Thoroughly tested|Production-ready) \\(\`v)${VER_RE}(\`\\))`),
          `$1${ver}$2`,
        ),
  },
  {
    file: 'docs/quality.md',
    update: (s) =>
      s
        .replace(new RegExp(`(# Quality record \\(\`v)${VER_RE}(\`\\))`), `$1${ver}$2`)
        .replace(new RegExp(`(for \`phpurs\` \`v)${VER_RE}(\`\\.)`), `$1${ver}$2`),
  },
  {
    file: 'docs/publication-scope.md',
    update: (s) =>
      s.replace(
        /<!-- phpurs:identity:start -->[\s\S]*?<!-- phpurs:identity:end -->/,
        IDENTITY_BLOCK,
      ),
  },
];

const stale = [];
for (const { file, update } of rules) {
  const fullPath = path.join(rootDir, file);
  const before = fs.readFileSync(fullPath, 'utf8');
  const after = update(before);
  if (after !== before) {
    stale.push(file);
    if (!checkOnly) {
      fs.writeFileSync(fullPath, after);
    }
  }
}

if (checkOnly) {
  if (stale.length > 0) {
    console.error(`Version sync drift detected (package.json is ${ver}):`);
    for (const f of stale) console.error(`  - ${f}`);
    console.error('Run `node tools/docs/sync-docs.mjs` to synchronize.');
    process.exit(1);
  }
  console.log(`sync-docs: ${rules.length} files synchronized with phpurs ${ver}.`);
} else if (stale.length > 0) {
  console.log(`sync-docs: updated ${stale.length} file(s) to phpurs ${ver}: ${stale.join(', ')}`);
} else {
  console.log(`sync-docs: all ${rules.length} files already match phpurs ${ver}.`);
}
