import fs from 'node:fs';
import path from 'node:path';

function isDirectory(p) {
  try {
    return fs.statSync(p).isDirectory();
  } catch {
    return false;
  }
}

function readDirSafe(dir) {
  try {
    return fs.readdirSync(dir);
  } catch {
    return [];
  }
}

function scanSpagoRoot(spagoDir, isDotSpago, scanDirs) {
  if (!isDirectory(spagoDir)) return;
  for (const pkg of readDirSafe(spagoDir)) {
    const pkgDir = path.join(spagoDir, pkg);
    if (!isDirectory(pkgDir)) continue;
    if (isDotSpago && pkg === 'p') {
      for (const entry of readDirSafe(pkgDir)) {
        const entryDir = path.join(pkgDir, entry);
        if (isDirectory(entryDir)) scanDirs.push(entryDir);
      }
      continue;
    }
    let hasVersion = false;
    for (const subdir of readDirSafe(pkgDir)) {
      const versionDir = path.join(pkgDir, subdir);
      if (subdir.startsWith('v') && isDirectory(versionDir)) {
        scanDirs.push(versionDir);
        hasVersion = true;
      }
    }
    if (!hasVersion) scanDirs.push(pkgDir);
  }
}

function getScanDirs(rootDir, ffiDir) {
  const scanDirs = [];
  const spagoDirs = [
    [path.join(rootDir, '.spago'), true],
    [path.join(rootDir, 'spago.d'), false],
  ];

  for (const [spagoDir, isDotSpago] of spagoDirs) {
    scanSpagoRoot(spagoDir, isDotSpago, scanDirs);
  }

  if (ffiDir) scanDirs.push(path.resolve(rootDir, ffiDir));
  return scanDirs;
}

export const resolvePackagePathsImpl = function ({ ffiDir, modulePaths }) {
  return function () {
    const rootDir = process.cwd();
    const scanDirs = getScanDirs(rootDir, ffiDir);
    const composerRoots = new Set(scanDirs);

    // Local phpurs-* checkouts are siblings of each test/application
    // workspace. Spago copies only PureScript/JS sources into .spago, so
    // their .php FFI files are not visible through the copied roots.
    // Keep sibling checkouts as FFI-only roots; Composer roots remain the
    // declared workspace packages and module roots.
    const siblingRoots = [];
    try {
      const parent = path.dirname(rootDir);
      const resolvedRoot = path.resolve(rootDir);
      for (const entry of fs.readdirSync(parent)) {
        if (!entry.startsWith('phpurs-')) continue;
        const candidate = path.resolve(parent, entry);
        if (candidate === resolvedRoot) continue;
        if (!fs.existsSync(path.join(candidate, 'spago.yaml'))) continue;
        if (isDirectory(candidate)) siblingRoots.push(candidate);
      }
    } catch {
      // A flat or isolated workspace simply has no sibling checkouts.
    }

    // Module roots contribute Composer requirements in module-name order.
    // Their FFI already has a direct path through the adjacent-file lookup.
    for (const modulePath of modulePaths) {
      if (!modulePath) continue;
      const match = modulePath.match(/^(.*?)\/(?:src|test)\//);
      composerRoots.add(path.resolve(rootDir, match ? match[1] : path.dirname(modulePath)));
    }

    return {
      ffiRoots: [...new Set([...siblingRoots, ...scanDirs, rootDir])],
      composerRoots: [...composerRoots],
    };
  };
};

export const findForeignFileImpl = (roots) => (moduleName) => (modulePath) => () => {
  const seen = new Set();
  const exists = (candidate) => {
    const key = path.resolve(candidate);
    if (seen.has(key)) return false;
    seen.add(key);
    return fs.existsSync(candidate);
  };

  if (modulePath) {
    const adjacent = modulePath.replace(/\.purs$/, '.php');
    if (exists(adjacent)) return adjacent;
  }

  for (const root of roots) {
    const candidates = [
      path.join(root, 'src', ...moduleName.split('.')) + '.php',
      path.join(root, 'src', moduleName + '.php'),
      path.join(root, moduleName + '.php'),
    ];
    for (const candidate of candidates) {
      if (exists(candidate)) return candidate;
    }
  }
  return null;
};
