// Handwritten FFI for Phpurs.Frontend.MuHost.Fs (Node.js host fallback).
import fs from 'node:fs';
import path from 'node:path';

export const readTextFile = (p) => () => {
  try {
    return { ok: true, value: fs.readFileSync(p, 'utf8'), error: '' };
  } catch (err) {
    return { ok: false, value: '', error: String(err?.message ?? err) };
  }
};

export const readTextFilesPar = (paths) => () =>
  paths.map((p) => {
    try {
      return { path: p, ok: true, value: fs.readFileSync(p, 'utf8'), error: '' };
    } catch (err) {
      return { path: p, ok: false, value: '', error: String(err?.message ?? err) };
    }
  });

export const statFilesPar = (paths) => () =>
  paths.map((p) => {
    try {
      const st = fs.statSync(p, { bigint: true });
      return { path: p, exists: true, mtimeNs: st.mtimeNs.toString(), size: Number(st.size) };
    } catch {
      return { path: p, exists: false, mtimeNs: '', size: 0 };
    }
  });

export const writeTextFile = (p) => (content) => () => {
  try {
    fs.writeFileSync(p, content, 'utf8');
    return { ok: true, error: '' };
  } catch (err) {
    return { ok: false, error: String(err?.message ?? err) };
  }
};

export const writeFilesPar = (items) => () => {
  try {
    for (const it of items) {
      fs.mkdirSync(path.dirname(it.path), { recursive: true });
      fs.writeFileSync(it.path, it.content, 'utf8');
    }
    return { ok: true, error: '' };
  } catch (err) {
    return { ok: false, error: String(err?.message ?? err) };
  }
};

export const writeOutputsPar = (outputDir) => (compactStderr) => (items) => () => {
  try {
    fs.mkdirSync(outputDir, { recursive: true });
    for (const it of items) {
      const modDir = path.join(outputDir, it.modName);
      fs.mkdirSync(modDir, { recursive: true });
      fs.writeFileSync(path.join(modDir, 'corefn.json'), it.json, 'utf8');
    }
    printCompiledSummary(outputDir)(compactStderr)(items.map((it) => it.modName))();
    return { ok: true, error: '' };
  } catch (err) {
    return { ok: false, error: String(err?.message ?? err) };
  }
};

export const mkdirAll = (p) => () => {
  try {
    fs.mkdirSync(p, { recursive: true });
    return { ok: true, error: '' };
  } catch (err) {
    return { ok: false, error: String(err?.message ?? err) };
  }
};

export const fileExists = (p) => () => fs.existsSync(p);

function isTastCorefnFile(filePath) {
  try {
    const raw = fs.readFileSync(filePath, 'utf8');
    if (
      !raw.includes('"dataDecls"') &&
      !raw.includes('"classDecls"') &&
      !raw.includes('"typeTable"')
    ) {
      return false;
    }
    const parsed = JSON.parse(raw);
    return Boolean(
      parsed &&
      (Array.isArray(parsed.dataDecls) ||
        Array.isArray(parsed.classDecls) ||
        Array.isArray(parsed.typeTable)),
    );
  } catch {
    return false;
  }
}

export const hasCorefnOutput = (outputDir) => () => {
  try {
    if (fs.existsSync(path.join(outputDir, '.mu-cache'))) return false;
    for (const ent of fs.readdirSync(outputDir, { withFileTypes: true })) {
      if (!ent.isDirectory() || ent.name.startsWith('.')) continue;
      if (isTastCorefnFile(path.join(outputDir, ent.name, 'corefn.json'))) return true;
    }
    return false;
  } catch {
    return false;
  }
};

export const printLine = (s) => () => {
  process.stdout.write(s + '\n');
};

export const printErrLine = (s) => () => {
  process.stderr.write(s + '\n');
};

// `compactStderr` corresponds to `mu`'s `quiet` flag: compact progress on stderr vs verbose stdout.
export const printCompiledSummary = (outputDir) => (compactStderr) => (modNames) => () => {
  const n = modNames.length;
  for (let i = 0; i < n; i++) {
    if (compactStderr) process.stderr.write(`[${i + 1} of ${n}] Compiling ${modNames[i]}\n`);
    else
      process.stdout.write(
        `mu: compiled ${modNames[i]} -> ${outputDir}/${modNames[i]}/corefn.json\n`,
      );
  }
};

export const startAsyncOutputWriter = (_outputDir) => () => 0;
export const enqueueOutputFile = (_tok) => (_modName) => (_jsonStr) => '';
export const flushAsyncOutputWriter = (_res) => () => ({ ok: true, error: '' });

function compileSimpleGlob(pattern) {
  return new RegExp(
    '^' +
      pattern
        .replace(/[.+^${}()|[\]\\]/g, '\\$&')
        .replace(/\*/g, '[^/]*')
        .replace(/\?/g, '[^/]') +
      '$',
  );
}

function matchDoubleStarSuffix(suffix, suffixRe, hasSlash, baseName, relSlash) {
  if (!suffix) return true;
  if (!hasSlash) return suffixRe.test(baseName);
  if (suffixRe.test(relSlash)) return true;
  for (let i = 0; i < relSlash.length; i++) {
    if (relSlash[i] === '/' && suffixRe.test(relSlash.slice(i + 1))) return true;
  }
  return false;
}

function expandDoubleStarGlob(pat, idx, add) {
  const rawPrefix = pat.slice(0, idx);
  const prefix = rawPrefix.replace(/\/+$/, '') || (rawPrefix.startsWith('/') ? '/' : '.');
  const suffix = pat.slice(idx + 2).replace(/^\/+/, '');
  const hasSlash = suffix.includes('/');
  const suffixRe = suffix ? compileSimpleGlob(suffix) : null;
  const visitedDirs = new Set();
  try {
    visitedDirs.add(fs.realpathSync(prefix));
  } catch {
    return;
  }
  const matched = [];
  const walk = (dir) => {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        walk(full);
      } else if (ent.isSymbolicLink()) {
        let st;
        try {
          st = fs.statSync(full);
        } catch {
          continue;
        }
        if (st.isDirectory()) {
          let realDir;
          try {
            realDir = fs.realpathSync(full);
          } catch {
            continue;
          }
          if (!visitedDirs.has(realDir)) {
            visitedDirs.add(realDir);
            walk(full);
          }
        } else if (st.isFile()) {
          const rel = path.relative(prefix, full).split(path.sep).join('/');
          if (matchDoubleStarSuffix(suffix, suffixRe, hasSlash, ent.name, rel)) matched.push(full);
        }
      } else if (ent.isFile()) {
        const rel = path.relative(prefix, full).split(path.sep).join('/');
        if (matchDoubleStarSuffix(suffix, suffixRe, hasSlash, ent.name, rel)) matched.push(full);
      }
    }
  };
  walk(prefix);
  matched.sort();
  for (const m of matched) add(m);
}

export const expandGlobs = (patterns) => () => {
  const seen = new Set();
  const out = [];
  const add = (p) => {
    if (!seen.has(p)) {
      seen.add(p);
      out.push(p);
    }
  };
  for (const pat of patterns) {
    if (!/[*?\[]/.test(pat)) {
      add(pat);
      continue;
    }
    const idx = pat.indexOf('**');
    if (idx >= 0) {
      expandDoubleStarGlob(pat, idx, add);
    } else {
      const dir = path.dirname(pat);
      const baseRe = compileSimpleGlob(path.basename(pat));
      try {
        const entries = fs
          .readdirSync(dir)
          .filter((f) => baseRe.test(f))
          .sort();
        for (const f of entries) add(dir === '.' ? f : path.join(dir, f));
      } catch {
        // ignore missing dir
      }
    }
  }
  return out;
};

function fileStampToken(p) {
  try {
    const st = fs.statSync(p);
    if (!st.isFile()) return '';
    return `${st.size}:${st.mtimeMs}`;
  } catch {
    return '';
  }
}

export const tryFastSpagoScope =
  (cachePath) =>
  (scopePath) =>
  (scopeKey) =>
  (spagoYaml) =>
  (spagoLock) =>
  (includeTests) =>
  (pkgName) =>
  () => {
    const empty = { ok: false, files: [], packageDirs: [], censorWarnings: [] };
    if (!scopeKey) return empty;
    try {
      if (fs.readFileSync(scopePath, 'utf8') !== scopeKey) return empty;
      const disk = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
      if (
        !disk ||
        disk.schema !== 1 ||
        disk.scopeKey !== scopeKey ||
        disk.includeTests !== includeTests ||
        disk.packageName !== pkgName ||
        !Array.isArray(disk.files) ||
        disk.files.length === 0
      ) {
        return empty;
      }
      const yStamp = fileStampToken(spagoYaml);
      const lStamp = fileStampToken(spagoLock);
      if (!yStamp || !lStamp || yStamp !== disk.yamlStamp || lStamp !== disk.lockStamp) {
        return empty;
      }
      return {
        ok: true,
        files: disk.files,
        packageDirs: Array.isArray(disk.packageDirs) ? disk.packageDirs : [],
        censorWarnings: Array.isArray(disk.censorWarnings) ? disk.censorWarnings : [],
      };
    } catch {
      return empty;
    }
  };

export const saveFastSpagoScope =
  (cachePath) =>
  (scopeKey) =>
  (spagoYaml) =>
  (spagoLock) =>
  (includeTests) =>
  (pkgName) =>
  (packageDirs) =>
  (censorWarnings) =>
  (files) =>
  () => {
    if (!scopeKey || files.length === 0) return { ok: true, error: '' };
    const yStamp = fileStampToken(spagoYaml);
    const lStamp = fileStampToken(spagoLock);
    if (!yStamp || !lStamp) return { ok: true, error: '' };
    try {
      fs.mkdirSync(path.dirname(cachePath), { recursive: true });
      fs.writeFileSync(
        cachePath,
        JSON.stringify({
          schema: 1,
          scopeKey,
          includeTests,
          packageName: pkgName,
          yamlStamp: yStamp,
          lockStamp: lStamp,
          packageDirs,
          censorWarnings,
          files,
        }),
        'utf8',
      );
      return { ok: true, error: '' };
    } catch (e) {
      return { ok: false, error: String(e) };
    }
  };

export const newMuLock = () => ({});

export const withMuLockImpl = (_lock) => (action) => () => action(undefined)();
