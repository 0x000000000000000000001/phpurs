// Fixture skip lists, selection/sharding, workspace setup, and process helpers
// for `tools/test/run-passing.mjs`.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

// Fixtures excluded due to documented PHP runtime semantics (see docs/limitations.md).
export const EXCLUDED_PHP_SEMANTICS = new Map([
  ['2136.purs', 'PHP integers are 64-bit platform ints, not signed 32-bit overflow'],
  ['4179.purs', 'PHP lazy loading does not throw cyclic InitializationError'],
  ['StringEdgeCases.purs', 'PHP strings are UTF-8, not UTF-16 code units with lone surrogates'],
  ['StringEscapes.purs', 'PHP strings are UTF-8, not UTF-16 surrogate pairs'],
]);

// Fixtures relying on upstream purs-only syntax/typechecker/deriving edge cases
// not yet supported by the embedded `mu` frontend.
export const EXCLUDED_MU_FRONTEND = new Map([
  ['DerivingClause.purs', 'upstream purs deriving syntax'],
  ['DerivingContravariant.purs', 'upstream purs deriving syntax'],
  ['DerivingFunctorFromBi.purs', 'upstream purs deriving syntax'],
  ['DerivingFunctorFromPro.purs', 'upstream purs deriving syntax'],
  ['DerivingProfunctor.purs', 'upstream purs deriving syntax'],
  ['DerivingBifunctor.purs', 'mu: derive Bifunctor unsupported'],
  ['DerivingFoldable.purs', 'mu: derived Foldable record field order'],
  ['DerivingFunctor.purs', 'mu: derived Functor edge case'],
  ['DerivingFunctorFromContra.purs', 'mu: derived Functor contravariant edge case'],
  ['DerivingFunctorPrefersSimplerClasses.purs', 'mu: derive Bifunctor unsupported'],
  ['2197-1.purs', 'mu: qualified Prim synonym unification'],
  ['2626.purs', 'mu: typechecker edge case'],
  ['2803.purs', 'mu: typechecker edge case'],
  ['2941.purs', 'mu: skolem scoping edge case'],
  ['3238.purs', 'mu: fundep solving edge case'],
  ['3510.purs', 'mu: derive Eq on imported/local alias'],
  ['3595.purs', 'mu: qualified Unit unification'],
  ['4483.purs', 'mu: instance member check edge case'],
  ['4500.purs', 'mu: row Show solving edge case'],
  ['Ado.purs', 'mu: Ado Applicative constraint'],
  ['AppendInReverse.purs', 'mu: Symbol.Append reverse fundep'],
  ['BigFunction.purs', 'mu: 140-clause pattern-guard desugaring complexity'],
  ['BlockStringEdgeCases.purs', 'mu: triple-quote edge case'],
  ['Coercible.purs', 'mu: Coercible solving'],
  ['ConstraintInference.purs', 'mu: constraint inference'],
  ['ContextSimplification.purs', 'mu: context simplification'],
  ['DctorOperatorAlias.purs', 'mu: data constructor operator alias'],
  ['Do.purs', 'mu: partial case check inside do'],
  ['EntailsKindedType.purs', 'mu: kinded constraint entailment'],
  ['ExtendedInfixOperators.purs', 'mu: extended infix operator syntax'],
  ['FinalTagless.purs', 'mu: final tagless class lookup'],
  ['Generalization1.purs', 'mu: let generalization'],
  ['GenericsRep.purs', 'mu: GenericsRep edge case'],
  ['Let.purs', 'mu: partial case check in let'],
  ['MonadState.purs', 'mu: MonadState instance solving'],
  ['NestedRecordUpdate.purs', 'mu: nested record update'],
  ['NestedRecordUpdateWildcards.purs', 'mu: nested record update wildcards'],
  ['NewtypeClass.purs', 'mu: Newtype class deriving'],
  ['NumberLiterals.purs', 'mu: numeric literal syntax'],
  ['OptionalQualified.purs', 'mu: optional qualified do'],
  ['ParseTypeInt.purs', 'mu: type-level Int parsing'],
  ['PolykindBindingGroup2.purs', 'mu: polykind binding group'],
  ['PolykindInstanceDispatch.purs', 'mu: polykind instance dispatch'],
  ['QualifiedAdo.purs', 'mu: qualified ado'],
  ['RowPolyInstanceContext.purs', 'mu: row-polymorphic instance context'],
  ['RowsInInstanceContext.purs', 'mu: rows in instance context'],
  ['ScopedTypeVariables.purs', 'mu: scoped type variable skolem'],
  ['ShadowedTCOLet.purs', 'mu: partial case check in shadowed TCO let'],
  ['SolvingCompareInt.purs', 'mu: Prim.Int.Compare solving'],
  ['SolvingReflectable.purs', 'mu: Data.Reflectable Prim.Int'],
  ['TopLevelCase.purs', 'mu: partial case check in top-level case'],
  ['TransitiveImport.purs', 'mu: transitive instance import'],
  ['TransitiveImportUnnamedInstance.purs', 'mu: transitive unnamed instance import'],
  ['TypeOperators.purs', 'mu: type operator unification'],
  ['TypeSynonymInData.purs', 'mu: partial case check with type synonym'],
  ['TypeWildcards.purs', 'mu: type wildcard solving'],
  ['UnifyInTypeInstanceLookup.purs', 'mu: instance lookup unification'],
  ['Where.purs', 'mu: partial case check in where'],
  ['WildcardType.purs', 'mu: wildcard type unification'],
]);

export const EXCLUDED = new Map([...EXCLUDED_PHP_SEMANTICS, ...EXCLUDED_MU_FRONTEND]);

export const CORE_PACKAGES = [
  'assert',
  'prelude',
  'effect',
  'console',
  'arrays',
  'partial',
  'foldable-traversable',
  'st',
  'exceptions',
  'integers',
  'strings',
  'enums',
  'foreign',
  'foreign-object',
  'numbers',
  'refs',
  'unsafe-coerce',
  'functions',
  'unfoldable',
  'record',
];

export const selectFixtures = (opts, passingDir) => {
  let files;
  if (opts.fixtures.length > 0) {
    files = opts.fixtures.map((arg) => {
      const candidates = [
        path.resolve(arg),
        path.join(passingDir, arg),
        path.join(passingDir, `${arg}.purs`),
      ];
      const found = candidates.find((c) => fs.existsSync(c) && c.endsWith('.purs'));
      if (!found) throw new Error(`Fixture not found: ${arg}`);
      return found;
    });
  } else {
    files = fs
      .readdirSync(passingDir)
      .filter((name) => name.endsWith('.purs'))
      .sort()
      .map((name) => path.join(passingDir, name));
  }
  if (opts.filter) {
    files = files.filter((f) => path.basename(f).includes(opts.filter));
  }
  if (opts.shard) {
    files = files.filter((_, idx) => idx % opts.shard.total === opts.shard.index - 1);
  }
  return files;
};

export const partitionFixtures = (selected) => {
  const active = [];
  const skipped = [];
  for (const file of selected) {
    const name = path.basename(file);
    if (EXCLUDED.has(name)) skipped.push({ name, reason: EXCLUDED.get(name) });
    else active.push(file);
  }
  return { active, skipped };
};

export const writeRunnerManifest = (workDir, libRoot, { rootDir, runnerDir }) => {
  const missing = CORE_PACKAGES.filter(
    (pkg) => !fs.existsSync(path.join(libRoot, `phpurs-${pkg}`)),
  );
  if (missing.length > 0) {
    throw new Error(
      `Missing sibling phpurs-* checkout(s) in ${libRoot}: ${missing.map((p) => `phpurs-${p}`).join(', ')}`,
    );
  }
  const spagoYaml = [
    'package:',
    '  name: runner',
    '  dependencies:',
    ...CORE_PACKAGES.map((p) => `    - ${p}`),
    'workspace:',
    '  packageSet:',
    '    registry: 73.3.0',
    '  extraPackages:',
    ...CORE_PACKAGES.flatMap((p) => [
      `    ${p}:`,
      `      path: ${JSON.stringify(path.join(libRoot, `phpurs-${p}`))}`,
    ]),
    '',
  ].join('\n');
  fs.writeFileSync(path.join(workDir, 'spago.yaml'), spagoYaml);

  // Rewrite relative local paths inside tests/runner/spago.lock to absolute paths
  // pointing at `libRoot`, and reuse tests/runner/.spago if present.
  const lockSrc = path.join(runnerDir, 'spago.lock');
  if (fs.existsSync(lockSrc)) {
    const lockJson = JSON.parse(fs.readFileSync(lockSrc, 'utf8'));
    if (lockJson.workspace?.extra_packages) {
      for (const pkg of CORE_PACKAGES) {
        if (lockJson.workspace.extra_packages[pkg]) {
          lockJson.workspace.extra_packages[pkg].path = path.join(libRoot, `phpurs-${pkg}`);
        }
      }
    }
    if (lockJson.packages) {
      for (const pkg of CORE_PACKAGES) {
        if (lockJson.packages[pkg]?.type === 'local') {
          lockJson.packages[pkg].path = path.join(libRoot, `phpurs-${pkg}`);
        }
      }
    }
    fs.writeFileSync(path.join(workDir, 'spago.lock'), JSON.stringify(lockJson, null, 2));
  }
  const spagoDir = path.join(runnerDir, '.spago');
  if (fs.existsSync(spagoDir)) {
    fs.symlinkSync(spagoDir, path.join(workDir, '.spago'));
  } else {
    const spagoBin = fs.existsSync(path.join(rootDir, 'node_modules/.bin/spago'))
      ? path.join(rootDir, 'node_modules/.bin/spago')
      : 'spago';
    const shimDir = path.join(workDir, '.purs-version-shim');
    fs.mkdirSync(shimDir, { recursive: true });
    fs.writeFileSync(path.join(shimDir, 'purs'), '#!/bin/sh\necho 0.15.16\n', { mode: 0o755 });
    const fetched = spawnSync(spagoBin, ['fetch'], {
      cwd: workDir,
      encoding: 'utf8',
      timeout: 180000,
      env: { ...process.env, PATH: `${shimDir}${path.delimiter}${process.env.PATH || ''}` },
    });
    fs.rmSync(shimDir, { recursive: true, force: true });
    if (fetched.status !== 0) {
      throw new Error(
        `spago fetch failed in passing workspace:\n${fetched.stderr || fetched.stdout}`,
      );
    }
  }
};

export const warmMuCache = (baseDir, opts) => {
  fs.mkdirSync(path.join(baseDir, 'src'), { recursive: true });
  fs.writeFileSync(
    path.join(baseDir, 'src/Main.purs'),
    'module Main where\nimport Prelude\nimport Effect (Effect)\nmain :: Effect Unit\nmain = pure unit\n',
  );
  // Pre-warm .mu-cache across all core packages (no --main pruning).
  const res = spawnSync(opts.bin, ['--spago', '--output', 'output', '-q'], {
    cwd: baseDir,
    encoding: 'utf8',
    timeout: 120000,
  });
  if (res.status !== 0) {
    throw new Error(`Failed to pre-warm .mu-cache:\n${res.stdout}\n${res.stderr}`);
  }
  // Remove warmed Main cache artifacts so fixtures always compile fresh Main.
  fs.rmSync(path.join(baseDir, 'output/Main'), { recursive: true, force: true });
};

export const phpFlags = (jit) =>
  jit
    ? ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=1', '-d', 'opcache.jit=tracing']
    : ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=0'];

export const spawnAsync = (cmd, args, { cwd, timeout }) =>
  new Promise((resolve) => {
    const child = spawn(cmd, args, { cwd, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => {
      stdout += d;
    });
    child.stderr.on('data', (d) => {
      stderr += d;
    });
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, timeout);
    child.on('error', (error) => {
      clearTimeout(timer);
      resolve({ status: -1, stdout, stderr, error });
    });
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({
        status,
        stdout,
        stderr,
        error: timedOut ? new Error(`Timed out after ${timeout} ms`) : undefined,
      });
    });
  });
