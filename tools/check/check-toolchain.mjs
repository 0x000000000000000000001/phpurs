// Verify the source dependencies used by both the JS and native hosts.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const config = JSON.parse(fs.readFileSync(path.join(root, 'tools/check/toolchain.json'), 'utf8'));
const bootstrap = JSON.parse(fs.readFileSync(path.join(root, 'bootstrap-sources.json'), 'utf8'));
const spago = fs.readFileSync(path.join(root, 'spago.yaml'), 'utf8');
const flake = fs.readFileSync(path.join(root, 'flake.nix'), 'utf8');
const flakeLock = JSON.parse(fs.readFileSync(path.join(root, 'flake.lock'), 'utf8'));
const workflow = fs.readFileSync(path.join(root, '.github/workflows/check.yml'), 'utf8');
const ciRevisions = new Map(
  [...workflow.matchAll(/repository: ([^\r\n]+)\r?\n\s+ref: ([^\r\n]+)/g)].map((match) => [
    match[1].trim(),
    match[2].trim(),
  ]),
);
const declaredPaths = new Map(
  [...spago.matchAll(/^    ([a-z0-9-]+):\r?\n      path: ['"]?([^'"\r\n]+)['"]?\s*$/gm)].map(
    (match) => [match[1], match[2].trim()],
  ),
);
const errors = [];
for (const [name, dependency] of Object.entries(config)) {
  const checkout = path.resolve(root, dependency.path);
  if (!fs.existsSync(checkout)) {
    errors.push(`${dependency.path} is missing; run ./bin/setup`);
  } else {
    const actual = execFileSync('git', ['-C', checkout, 'rev-parse', 'HEAD'], {
      encoding: 'utf8',
    }).trim();
    if (actual !== dependency.revision) {
      errors.push(
        `${name} checkout is at ${actual.slice(0, 12)}, expected ${dependency.revision.slice(0, 12)}; update tools/check/toolchain.json with the reviewed revision`,
      );
    }
  }
  if (declaredPaths.get(dependency.package) !== dependency.path) {
    errors.push(`spago.yaml does not point ${dependency.package} at ${dependency.path}`);
  }
  const locked = flakeLock.nodes[name]?.locked;
  if (
    locked?.rev !== dependency.revision ||
    `${locked?.owner}/${locked?.repo}` !== dependency.repository ||
    !flake.includes(`"github:${dependency.repository}/${dependency.revision}"`)
  ) {
    errors.push(`flake.nix and flake.lock must pin ${name} to the reviewed toolchain revision`);
  }
  if (ciRevisions.get(dependency.repository) !== dependency.revision) {
    errors.push(`.github/workflows/check.yml must pin ${name} to the reviewed toolchain revision`);
  }
  if (bootstrap.compiler?.[name]?.rev !== dependency.revision) {
    errors.push(`bootstrap-sources.json must pin compiler.${name} to ${dependency.revision}`);
  }
}
const pursTastLocked = flakeLock.nodes['purs-tast']?.locked?.rev;
if (pursTastLocked && bootstrap.compiler?.pursTast?.rev !== pursTastLocked) {
  errors.push(
    `bootstrap-sources.json compiler.pursTast.rev must match flake.lock (${pursTastLocked})`,
  );
}
let checkedLibs = 0;
for (const [repo, ciRef] of ciRevisions.entries()) {
  const match = /^0x000000000000000000001\/phpurs-([a-z0-9-]+)$/.exec(repo);
  if (!match) continue;
  const libName = match[1];
  const pinned = bootstrap.libraries?.[libName];
  if (!pinned) {
    errors.push(
      `.github/workflows/check.yml checks out phpurs-${libName}, which is missing from bootstrap-sources.json`,
    );
    continue;
  }
  if (ciRef !== pinned.rev) {
    errors.push(
      `.github/workflows/check.yml pins phpurs-${libName} to ${ciRef.slice(0, 12)}, expected ${pinned.rev.slice(0, 12)} (bootstrap-sources.json)`,
    );
  }
  checkedLibs += 1;
}
if (checkedLibs === 0) {
  errors.push('.github/workflows/check.yml has no phpurs-* library checkouts to verify');
}
if (errors.length > 0) {
  for (const error of errors) console.error(`toolchain: ${error}`);
  process.exitCode = 1;
} else {
  for (const [name, dependency] of Object.entries(config)) {
    console.log(`Toolchain: ${name} ${dependency.revision.slice(0, 12)} at ${dependency.path}`);
  }
  console.log(`Toolchain CI pins: ${checkedLibs} phpurs-* checkouts match bootstrap-sources.json`);
}
