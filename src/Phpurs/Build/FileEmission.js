import fs from 'node:fs';

export const isMissingFile = (error) => error.code === 'ENOENT';

export const mkdirAndWriteIfChanged = (dir) => (filePath) => (contents) => () => {
  fs.mkdirSync(dir, { recursive: true });
  const next = Buffer.from(contents, 'utf8');
  try {
    const prev = fs.readFileSync(filePath);
    if (prev.equals(next)) return;
  } catch (err) {
    if (err && err.code !== 'ENOENT') throw err;
  }
  fs.writeFileSync(filePath, next);
};
