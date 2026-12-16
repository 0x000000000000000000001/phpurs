// Handwritten FFI for Phpurs.Frontend.MuHost.Dag (Node.js host fallback).
import crypto from 'node:crypto';

export const sha256Hex = (s) => crypto.createHash('sha256').update(s, 'utf8').digest('hex');

export const enableBatchMode = () => {};

export const parMap = (f) => (xs) => xs.map(f);

export const runDag =
  (_tok) =>
  (_depOffsets) =>
  (_depFlat) =>
  (priorities) =>
  (initEnv) =>
  (worker) =>
  (commit) =>
  (isErr) => {
    const n = priorities.length;
    const results = new Array(n);
    let env = initEnv;
    for (let i = 0; i < n; i++) {
      const res = worker(env)(i);
      if (isErr(res)) return [res];
      results[i] = res;
      env = commit(res)(env);
    }
    return results;
  };

export const buildDagPlan = (names) => (depCsvs) => {
  const n = names.length;
  if (n === 0) return { order: [], depOffsets: [0], depFlat: [] };
  const nameToIdx = new Map();
  for (let i = 0; i < n; i++) nameToIdx.set(names[i], i);
  const indegree = new Int32Array(n);
  const localDeps = Array.from({ length: n }, () => []);
  const rev = Array.from({ length: n }, () => []);
  for (let i = 0; i < n; i++) {
    const seen = new Set([i]);
    if (depCsvs[i].length > 0) {
      for (const depName of depCsvs[i].split(',')) {
        const d = nameToIdx.get(depName);
        if (d !== undefined && !seen.has(d)) {
          seen.add(d);
          localDeps[i].push(d);
          indegree[i]++;
          rev[d].push(i);
        }
      }
    }
  }
  const ready = [];
  for (let i = 0; i < n; i++) if (indegree[i] === 0) ready.push(i);
  ready.sort((a, b) => (names[a] < names[b] ? -1 : names[a] > names[b] ? 1 : 0));
  const order = [];
  const posInOrder = new Int32Array(n);
  while (ready.length > 0) {
    const u = ready.shift();
    posInOrder[u] = order.length;
    order.push(u);
    let added = false;
    for (const v of rev[u]) {
      indegree[v]--;
      if (indegree[v] === 0) {
        ready.push(v);
        added = true;
      }
    }
    if (added) ready.sort((a, b) => (names[a] < names[b] ? -1 : names[a] > names[b] ? 1 : 0));
  }
  if (order.length < n) return { order: [-1], depOffsets: [0], depFlat: [] };
  const depOffsets = [0];
  const depFlat = [];
  for (let ni = 0; ni < n; ni++) {
    const orig = order[ni];
    for (const d of localDeps[orig]) depFlat.push(posInOrder[d]);
    depOffsets.push(depFlat.length);
  }
  return { order, depOffsets, depFlat };
};

export const computeAncestors = (depOffsets) => (depFlat) => (seeds) => {
  const n = depOffsets.length - 1;
  if (n <= 0) return [];
  const visited = new Array(n).fill(false);
  const stack = [];
  for (const s of seeds) {
    if (s >= 0 && s < n && !visited[s]) {
      visited[s] = true;
      stack.push(s);
    }
  }
  while (stack.length > 0) {
    const u = stack.pop();
    const start = depOffsets[u];
    const end = depOffsets[u + 1];
    for (let k = start; k < end; k++) {
      const d = depFlat[k];
      if (d >= 0 && d < n && !visited[d]) {
        visited[d] = true;
        stack.push(d);
      }
    }
  }
  return visited;
};
