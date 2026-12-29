// Build the PureScript JS host into `output/`, honoring sibling `-phpurs`
// worktrees (`../../mu-phpurs`, `../../purescript-backend-optimizer-phpurs`) or
// `PHPURS_MU_DIR` / `PHPURS_PBO_DIR` overrides when present, while leaving
// `spago.yaml` and `spago.lock` untouched for CI and Nix.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const htdocs = path.resolve(root, '../..');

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

if (muDir === defaultMu && pboDir === defaultPbo) {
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
    const patch = (text) =>
      text
        .replaceAll('../../purescript-backend-optimizer', pboDir)
        .replaceAll('../../mu', muDir)
        .replaceAll('../../purlog', path.join(htdocs, 'purlog'));
    fs.writeFileSync(
      path.join(workDir, 'spago.yaml'),
      patch(fs.readFileSync(path.join(root, 'spago.yaml'), 'utf8')),
    );
    fs.writeFileSync(
      path.join(workDir, 'spago.lock'),
      patch(fs.readFileSync(path.join(root, 'spago.lock'), 'utf8')),
    );
    runSpago(workDir, ['--output', path.join(root, 'output')]);
  } finally {
    fs.rmSync(workDir, { recursive: true, force: true });
  }
}
