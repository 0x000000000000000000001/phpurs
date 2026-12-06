// Compile and execute a language fixture using the actual TAST compiler.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../', import.meta.url));
const configured = process.env.PHPURS_TAST_PURS;
const fork = configured ? path.resolve(configured) : path.resolve(root, '../../purescript');
let compiler;
if (fs.statSync(fork, { throwIfNoEntry: false })?.isFile()) {
  compiler = fork;
} else {
  const dist = path.join(fork, '.stack-work/dist');
  const candidates = [];
  if (fs.existsSync(dist)) {
    for (const platform of fs.readdirSync(dist, { withFileTypes: true })) {
      if (!platform.isDirectory()) continue;
      for (const build of fs.readdirSync(path.join(dist, platform.name), { withFileTypes: true })) {
        if (!build.isDirectory()) continue;
        const executable = path.join(dist, platform.name, build.name, 'build/purs/purs');
        const stat = fs.statSync(executable, { throwIfNoEntry: false });
        if (stat?.isFile()) candidates.push({ executable, modified: stat.mtimeMs });
      }
    }
  }
  compiler = candidates.sort((a, b) => b.modified - a.modified)[0]?.executable;
}
if (!compiler) {
  const message = `No built TAST compiler found at ${fork}. Set PHPURS_TAST_PURS to its executable.`;
  if (configured) console.error(message);
  else console.log(`TAST smoke skipped: ${message}`);
  process.exit(configured ? 1 : 0);
}
fs.accessSync(compiler, fs.constants.X_OK);
// A configured binary need not itself be named "purs". Spago resolves that
// name on PATH, so give it a private shim and leave the user's PATH untouched.
const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-tast-compiler-'));
try {
  fs.symlinkSync(compiler, path.join(directory, 'purs'));
  console.log(`TAST compiler: ${compiler}`);
  const result = spawnSync('bash', ['bin/test', process.env.PHPURS_TAST_FIXTURE ?? '1110.purs'], {
    cwd: root,
    stdio: 'inherit',
    env: {
      ...process.env,
      PATH: [directory, path.join(root, 'node_modules/.bin'), process.env.PATH ?? ''].join(
        path.delimiter,
      ),
    },
  });
  if (result.error) console.error(result.error.message);
  process.exitCode = result.status ?? 1;
} finally {
  fs.rmSync(directory, { recursive: true, force: true });
}
