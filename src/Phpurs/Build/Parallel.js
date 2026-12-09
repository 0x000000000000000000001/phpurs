import fs from 'node:fs';

export const defaultJobs = () => 1;

export const newJobPool = () => () => ({ queue: [] });

export const forkRaw = (_pool) => (action) => () => {
  action();
};

export const completeJobImpl = (pool) => (val) => () => {
  pool.queue.push({ ok: true, val });
};

export const failJob = (pool) => (msg) => () => {
  pool.queue.push({ ok: false, msg });
};

export const awaitJobImpl = (pool) => () => {
  const item = pool.queue.shift();
  if (!item.ok) throw new Error(item.msg);
  return item.val;
};

export const spawnFutureImpl = (_pool) => (thunk) => () => ({ value: thunk(undefined)() });

export const awaitFutureImpl = (fut) => () => fut.value;

export const newFutureMapImpl = () => new Map();

export const putFutureImpl = (m) => (key) => (fut) => () => {
  m.set(key, fut);
};

export const takeOrSpawnFutureImpl = (_pool) => (m) => (key) => (thunk) => () => {
  if (m.has(key)) {
    const val = m.get(key);
    m.delete(key);
    return val;
  }
  return { value: thunk(undefined)() };
};

export const parMapEffectImpl = (_jobs) => (fn) => (xs) => () => xs.map((x) => fn(x)());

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
