// Build the PureScript JS host into `output/`, honoring sibling `-phpurs`
// worktrees (`../../mu-phpurs`, `../../purescript-backend-optimizer-phpurs`) or
// `PHPURS_MU_DIR` / `PHPURS_PBO_DIR` / `PHPURS_PURLOG_DIR` overrides when
// present, while leaving `spago.yaml` and `spago.lock` untouched for CI and Nix.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const htdocs = path.resolve(root, '../..');
const PURLOG_GIT = 'https://github.com/0x000000000000000000001/purlog.git';
const PURLOG_REF = 'ab8023cc7a832726b90942d65002c73085f0842d';

function resolveDep(envVar, worktreeName, fallbackName) {
  if (process.env[envVar]) return path.resolve(process.env[envVar]);
  const worktree = path.join(htdocs, worktreeName);
  if (fs.existsSync(path.join(worktree, 'spago.yaml'))) return worktree;
  return path.join(htdocs, fallbackName);
}

const defaultMu = path.join(htdocs, 'mu');
const defaultPbo = path.join(htdocs, 'purescript-backend-optimizer');
const muDir = resolveDep('PHPURS_MU_DIR', 'mu-phpurs', 'mu');
const pboDir = resolveDep(
  'PHPURS_PBO_DIR',
  'purescript-backend-optimizer-phpurs',
  'purescript-backend-optimizer',
);
const purlogDir = process.env.PHPURS_PURLOG_DIR
  ? path.resolve(process.env.PHPURS_PURLOG_DIR)
  : null;

const spagoBin = path.join(root, 'node_modules', '.bin', 'spago');
const spagoCmd = fs.existsSync(spagoBin) ? spagoBin : 'spago';

function runSpago(cwd, extraArgs) {
  const res = spawnSync(spagoCmd, ['build', ...extraArgs], {
    cwd,
    stdio: 'inherit',
  });
  if (res.error) throw res.error;
  if (res.status !== 0) process.exit(res.status ?? 1);
}

function patchYaml(text) {
  let out = text
    .replaceAll('../../purescript-backend-optimizer', pboDir)
    .replaceAll('../../mu', muDir);
  if (purlogDir) {
    const pinnedBlock = `    purlog:\n      git: ${PURLOG_GIT}\n      ref: ${PURLOG_REF}`;
    const localBlock = `    purlog:\n      path: ${JSON.stringify(purlogDir)}`;
    if (!out.includes(pinnedBlock)) {
      throw new Error('Expected pinned purlog block in spago.yaml');
    }
    out = out.replace(pinnedBlock, localBlock);
  }
  return out;
}

function patchLock(text) {
  const patched = text
    .replaceAll('../../purescript-backend-optimizer', pboDir)
    .replaceAll('../../mu', muDir);
  if (!purlogDir) return patched;
  const lock = JSON.parse(patched);
  if (lock.workspace?.extraPackages?.purlog) {
    lock.workspace.extraPackages.purlog = { path: purlogDir };
  }
  if (lock.packages?.purlog) {
    lock.packages.purlog = {
      type: 'local',
      path: purlogDir,
      dependencies: lock.packages.purlog.dependencies ?? [],
    };
  }
  return `${JSON.stringify(lock, null, 2)}\n`;
}

if (muDir === defaultMu && pboDir === defaultPbo && !purlogDir) {
  runSpago(root, []);
} else {
  const workDir = path.join(os.tmpdir(), 'phpurs-spago-js-build');
  fs.rmSync(workDir, { recursive: true, force: true });
  fs.mkdirSync(workDir, { recursive: true });
  try {
    fs.symlinkSync(path.join(root, 'src'), path.join(workDir, 'src'));
    const spagoCache = path.join(root, '.spago');
    fs.mkdirSync(spagoCache, { recursive: true });
    fs.symlinkSync(spagoCache, path.join(workDir, '.spago'));
    fs.writeFileSync(
      path.join(workDir, 'spago.yaml'),
      patchYaml(fs.readFileSync(path.join(root, 'spago.yaml'), 'utf8')),
    );
    fs.writeFileSync(
      path.join(workDir, 'spago.lock'),
      patchLock(fs.readFileSync(path.join(root, 'spago.lock'), 'utf8')),
    );
    runSpago(workDir, ['--output', path.join(root, 'output')]);
  } finally {
    fs.rmSync(workDir, { recursive: true, force: true });
  }
}
