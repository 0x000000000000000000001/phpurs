#!/usr/bin/env node
// Large-corpus public stress test: compile phpurs's full compiler workspace
// (mu + backend-optimizer + phpurs, ~600 modules) into an isolated temporary
// directory in both Release and --dev modes, then run `php -l` on every
// emitted PHP file.
import { execFile, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const root = fileURLToPath(new URL('../..', import.meta.url));

function usage() {
  console.log(
    `Usage: node tools/test/self-compile-corpus.mjs [--bin <path>] [--skip-dev] [--min-files <n>] [--jobs <n>]

Options:
  --bin <path>       Compiler executable (default: bin/phpurs-native or bin/phpurs.js)
  --skip-dev         Compile Release profile only
  --min-files <n>    Minimum expected emitted .php files (default: 400)
  --jobs <n>         Parallel php -l workers (default: min(8, cpu count))
  --help             Show this help message`,
  );
}

function parseArgs(argv) {
  const defaultNative = path.join(root, 'bin/phpurs-native');
  const defaultJs = path.join(root, 'bin/phpurs.js');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    skipDev: false,
    minFiles: 400,
    jobs: Math.max(1, Math.min(8, os.cpus().length || 4)),
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--help' || arg === '-h') {
      usage();
      process.exit(0);
    } else if (arg === '--bin' && argv[i + 1]) {
      opts.bin = path.resolve(argv[++i]);
    } else if (arg === '--skip-dev') {
      opts.skipDev = true;
    } else if (arg === '--min-files' && argv[i + 1]) {
      opts.minFiles = Number.parseInt(argv[++i], 10);
    } else if (arg === '--jobs' && argv[i + 1]) {
      opts.jobs = Math.max(1, Number.parseInt(argv[++i], 10) || 4);
    } else {
      throw new Error(`Unknown or incomplete option: ${arg}`);
    }
  }
  return opts;
}

function collectPhpFiles(dir, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) collectPhpFiles(full, out);
    else if (entry.isFile() && entry.name.endsWith('.php')) out.push(full);
  }
  return out;
}

async function lintPhpFiles(files, jobs) {
  let next = 0;
  const failures = [];
  async function worker() {
    while (next < files.length) {
      const file = files[next++];
      try {
        await execFileAsync('php', ['-l', file], { maxBuffer: 4 * 1024 * 1024 });
      } catch (error) {
        failures.push(`${file}: ${(error.stderr || error.stdout || error.message).trim()}`);
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(jobs, Math.max(1, files.length)) }, worker));
  if (failures.length > 0) {
    throw new Error(
      `php -l failed on ${failures.length} file(s):\n${failures.slice(0, 10).join('\n')}`,
    );
  }
}

function runCompiler(bin, args) {
  const isJs = bin.endsWith('.js') || bin.endsWith('.mjs');
  const cmd = isJs ? process.execPath : bin;
  const cmdArgs = isJs ? [bin, ...args] : args;
  const res = spawnSync(cmd, cmdArgs, { cwd: root, stdio: 'inherit', maxBuffer: 64 * 1024 * 1024 });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error(`Compiler exited with status ${res.status}: ${cmd} ${cmdArgs.join(' ')}`);
  }
}

async function runProfile(label, opts, extraArgs, outDir) {
  const start = Date.now();
  console.log(`[self-compile-corpus] ${label}: compiling workspace into ${outDir}...`);
  runCompiler(opts.bin, ['--spago', ...extraArgs, '--output', outDir]);
  const phpFiles = collectPhpFiles(outDir);
  if (phpFiles.length < opts.minFiles) {
    throw new Error(`${label}: expected >= ${opts.minFiles} PHP files, found ${phpFiles.length}`);
  }
  console.log(
    `[self-compile-corpus] ${label}: running php -l on ${phpFiles.length} files (${opts.jobs} workers)...`,
  );
  await lintPhpFiles(phpFiles, opts.jobs);
  console.log(
    `[self-compile-corpus] ${label} PASS (${phpFiles.length} PHP files in ${((Date.now() - start) / 1000).toFixed(1)}s)`,
  );
}

const opts = parseArgs(process.argv.slice(2));
if (!fs.existsSync(opts.bin)) {
  throw new Error(`Compiler executable not found: ${opts.bin}`);
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-self-corpus-'));
try {
  await runProfile('release', opts, [], path.join(tmpDir, 'release'));
  if (!opts.skipDev) {
    await runProfile('dev', opts, ['--dev'], path.join(tmpDir, 'dev'));
  }
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
