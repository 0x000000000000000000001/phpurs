#!/usr/bin/env node
// Synchronize (or --check) the package.json version across compiler source,
// Nix flake, installer, README, and governance docs.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));
const checkOnly = process.argv.includes('--check');

const pkg = JSON.parse(fs.readFileSync(path.join(rootDir, 'package.json'), 'utf8'));
const sources = JSON.parse(fs.readFileSync(path.join(rootDir, 'bootstrap-sources.json'), 'utf8'));
const ver = pkg.version;
if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(ver)) {
  throw new Error(`Invalid SemVer in package.json: ${ver}`);
}

const VER_RE = '\\d+\\.\\d+\\.\\d+(?:-[0-9A-Za-z.-]+)?';
const REPO = 'https://github.com/0x000000000000000000001/phpurs';
const TAG = `v${ver}`;
const fence = (lang, lines) => '```' + lang + '\n' + lines.join('\n') + '\n```';

const libraryEntries = Object.entries(sources.libraries ?? {}).sort(([a], [b]) =>
  a.localeCompare(b),
);
const libPin = (name) => {
  const pin = sources.libraries?.[name];
  if (!pin || !/^[a-f0-9]{40}$/.test(pin.rev) || !pin.url) {
    throw new Error(`bootstrap-sources.json: invalid library pin for ${name}`);
  }
  return pin;
};
const extraPackagesLines = (entries) => [
  '  extraPackages:',
  ...entries.flatMap(([name, pin]) => [
    `    ${name}:`,
    `      git: ${pin.url}`,
    `      ref: ${pin.rev}`,
  ]),
];

const QUICKSTART_SPAGO_BLOCK = [
  '<!-- phpurs:libraries-spago:start -->',
  fence('yaml', [
    'package:',
    '  name: my-app',
    '  dependencies:',
    '    - prelude',
    '    - effect',
    '    - console',
    '',
    'workspace:',
    '  packageSet:',
    '    registry: 77.10.1',
    ...extraPackagesLines(['prelude', 'effect', 'console'].map((name) => [name, libPin(name)])),
  ]),
  '<!-- phpurs:libraries-spago:end -->',
].join('\n');

const QUICKSTART_CLONE_BLOCK = [
  '<!-- phpurs:libraries-clone:start -->',
  fence('bash', [
    'cd ..',
    ...['prelude', 'effect', 'console'].flatMap((name) => {
      const pin = libPin(name);
      return [`git clone ${pin.url}`, `git -C phpurs-${name} checkout --detach ${pin.rev}`];
    }),
    'cd hello',
  ]),
  '<!-- phpurs:libraries-clone:end -->',
].join('\n');

const MIGRATION_LIBRARIES_BLOCK = [
  '<!-- phpurs:libraries-migration:start -->',
  `Pinned revisions for \`${TAG}\` from [\`bootstrap-sources.json\`](${REPO}/blob/${TAG}/bootstrap-sources.json) (see the [Libraries guide](libraries.md) for all ${libraryEntries.length} pinned core ports):`,
  '',
  fence('yaml', [
    'workspace:',
    '  packageSet:',
    '    registry: 77.10.1',
    ...extraPackagesLines(
      ['prelude', 'effect', 'console', 'arrays', 'strings', 'aff'].map((name) => [
        name,
        libPin(name),
      ]),
    ),
  ]),
  '<!-- phpurs:libraries-migration:end -->',
].join('\n');

const LIBRARIES_CATALOG_BLOCK = [
  '<!-- phpurs:libraries-catalog:start -->',
  `Pinned revisions for \`${TAG}\` from [\`bootstrap-sources.json\`](${REPO}/blob/${TAG}/bootstrap-sources.json) (${libraryEntries.length} core ports):`,
  '',
  '<details>',
  `<summary>Copy-pasteable <code>workspace.extraPackages</code> snippet (all ${libraryEntries.length} pinned core ports)</summary>`,
  '',
  fence('yaml', [
    'workspace:',
    '  packageSet:',
    '    registry: 77.10.1',
    ...extraPackagesLines(libraryEntries),
  ]),
  '',
  '</details>',
  '',
  '| Package | Repository | Pinned commit |',
  '| --- | --- | --- |',
  ...libraryEntries.map(([name, pin]) => {
    const repoUrl = pin.url.replace(/\.git$/, '');
    const repoName = repoUrl.split('/').pop();
    return `| \`${name}\` | [${repoName}](${repoUrl}) | \`${pin.rev.slice(0, 12)}\` |`;
  }),
  '<!-- phpurs:libraries-catalog:end -->',
].join('\n');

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

function replaceRequired(text, pattern, replacement, file, label) {
  const probe = new RegExp(pattern.source, pattern.flags.replace('g', ''));
  if (!probe.test(text)) {
    throw new Error(`sync-docs: expected pattern (${label}) did not match in ${file}`);
  }
  return text.replace(pattern, replacement);
}

const rules = [
  {
    file: 'src/Main/Options.purs',
    update: (s, file) =>
      replaceRequired(
        s,
        new RegExp(`(phpursVersion = ")${VER_RE}(")`),
        `$1${ver}$2`,
        file,
        'phpursVersion',
      ),
  },
  {
    file: 'flake.nix',
    update: (s, file) => {
      let out = replaceRequired(
        s,
        new RegExp(`(version = ")${VER_RE}(";)`),
        `$1${ver}$2`,
        file,
        'flake package version',
      );
      out = replaceRequired(
        out,
        new RegExp(`(grep -q 'phpurs )${VER_RE}(' version\\.log)`),
        `$1${ver}$2`,
        file,
        'flake version check',
      );
      return out;
    },
  },
  {
    file: 'install.sh',
    update: (s, file) => {
      let out = replaceRequired(
        s,
        new RegExp(`(PHPURS_VERSION=)${VER_RE}`, 'g'),
        `$1${ver}`,
        file,
        'PHPURS_VERSION example',
      );
      out = replaceRequired(
        out,
        new RegExp(`(\\(e\\.g\\. )${VER_RE}( or v)${VER_RE}(\\))`),
        `$1${ver}$2${ver}$3`,
        file,
        'version usage example',
      );
      return out;
    },
  },
  {
    file: 'README.md',
    update: (s, file) => {
      const steps = [
        [
          new RegExp(`(Pin a specific version \\(\`)${VER_RE}(\`)`, 'g'),
          `$1${ver}$2`,
          'pin version',
        ],
        [new RegExp(`(PHPURS_VERSION=)${VER_RE}`, 'g'), `$1${ver}`, 'PHPURS_VERSION'],
        [new RegExp(`(phpurs@)${VER_RE}`, 'g'), `$1${ver}`, 'npm phpurs@ver'],
        [
          new RegExp(`(github:0x000000000000000000001/phpurs/v)${VER_RE}`, 'g'),
          `$1${ver}`,
          'nix flake tag',
        ],
        [new RegExp(`(git checkout v)${VER_RE}`, 'g'), `$1${ver}`, 'git checkout tag'],
        [new RegExp(`(phpurs-)${VER_RE}(-<target>)`, 'g'), `$1${ver}$2`, 'release asset name'],
        [
          new RegExp(
            `(\\[release \`v)${VER_RE}(\`\\]\\(https://github\\.com/0x000000000000000000001/phpurs/releases/tag/v)${VER_RE}(\\))`,
            'g',
          ),
          `$1${ver}$2${ver}$3`,
          'release tag link',
        ],
        [
          new RegExp(`((?:Thoroughly tested|Production-ready) \\(\`v)${VER_RE}(\`\\))`),
          `$1${ver}$2`,
          'status version badge',
        ],
      ];
      let out = s;
      for (const [pattern, replacement, label] of steps) {
        out = replaceRequired(out, pattern, replacement, file, label);
      }
      return out;
    },
  },
  {
    file: 'docs/quality.md',
    update: (s, file) => {
      let out = replaceRequired(
        s,
        new RegExp(`(# Quality record \\(\`v)${VER_RE}(\`\\))`),
        `$1${ver}$2`,
        file,
        'quality heading version',
      );
      out = replaceRequired(
        out,
        new RegExp(`(for \`phpurs\` \`v)${VER_RE}(\`\\.)`),
        `$1${ver}$2`,
        file,
        'quality lead version',
      );
      return out;
    },
  },
  {
    file: 'docs/publication-scope.md',
    update: (s, file) =>
      replaceRequired(
        s,
        /<!-- phpurs:identity:start -->[\s\S]*?<!-- phpurs:identity:end -->/,
        IDENTITY_BLOCK,
        file,
        'identity block markers',
      ),
  },
  {
    file: 'docs/quickstart.md',
    update: (s, file) => {
      let out = replaceRequired(
        s,
        /<!-- phpurs:libraries-spago:start -->[\s\S]*?<!-- phpurs:libraries-spago:end -->/,
        QUICKSTART_SPAGO_BLOCK,
        file,
        'quickstart libraries-spago block markers',
      );
      out = replaceRequired(
        out,
        /<!-- phpurs:libraries-clone:start -->[\s\S]*?<!-- phpurs:libraries-clone:end -->/,
        QUICKSTART_CLONE_BLOCK,
        file,
        'quickstart libraries-clone block markers',
      );
      return out;
    },
  },
  {
    file: 'docs/migration.md',
    update: (s, file) =>
      replaceRequired(
        s,
        /<!-- phpurs:libraries-migration:start -->[\s\S]*?<!-- phpurs:libraries-migration:end -->/,
        MIGRATION_LIBRARIES_BLOCK,
        file,
        'migration libraries block markers',
      ),
  },
  {
    file: 'docs/libraries.md',
    update: (s, file) =>
      replaceRequired(
        s,
        /<!-- phpurs:libraries-catalog:start -->[\s\S]*?<!-- phpurs:libraries-catalog:end -->/,
        LIBRARIES_CATALOG_BLOCK,
        file,
        'libraries catalog block markers',
      ),
  },
];

const stale = [];
for (const { file, update } of rules) {
  const fullPath = path.join(rootDir, file);
  const before = fs.readFileSync(fullPath, 'utf8');
  const after = update(before, file);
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
