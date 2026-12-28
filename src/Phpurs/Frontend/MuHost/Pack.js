// Handwritten FFI for Phpurs.Frontend.MuHost.Pack (Node.js host fallback).
import fs from 'node:fs';
import path from 'node:path';

let packCachePath = '';
let packCacheMtimeNs = 0n;
let packCacheSize = 0n;
let packCacheBuf = null;
let packCacheIndex = null;

function invalidatePackCache() {
  packCachePath = '';
  packCacheMtimeNs = 0n;
  packCacheSize = 0n;
  packCacheBuf = null;
  packCacheIndex = null;
}

function loadPack(packPath) {
  const absPath = path.resolve(packPath);
  let st;
  try {
    st = fs.statSync(absPath, { bigint: true });
  } catch {
    packCachePath = absPath;
    packCacheMtimeNs = 0n;
    packCacheSize = 0n;
    packCacheBuf = null;
    packCacheIndex = new Map();
    return;
  }
  if (
    packCachePath === absPath &&
    packCacheMtimeNs === st.mtimeNs &&
    packCacheSize === st.size &&
    packCacheIndex !== null
  ) {
    return;
  }
  let data;
  try {
    data = fs.readFileSync(absPath);
  } catch {
    packCachePath = absPath;
    packCacheMtimeNs = 0n;
    packCacheSize = 0n;
    packCacheBuf = null;
    packCacheIndex = new Map();
    return;
  }
  const idx = new Map();
  let pos = 0;
  while (pos + 8 <= data.length) {
    const kLen = data.readUInt32BE(pos);
    const vLen = data.readUInt32BE(pos + 4);
    pos += 8;
    const rem = data.length - pos;
    if (kLen > rem || vLen > rem - kLen) break;
    const k = data.subarray(pos, pos + kLen).toString('utf8');
    const vStart = pos + kLen;
    const vEnd = vStart + vLen;
    idx.set(k, [vStart, vEnd]);
    pos = vEnd;
  }
  packCachePath = absPath;
  packCacheMtimeNs = st.mtimeNs;
  packCacheSize = st.size;
  packCacheBuf = data;
  packCacheIndex = idx;
}

function encodePackItems(items) {
  const chunks = [];
  for (const it of items) {
    const kb = Buffer.from(it.path, 'utf8');
    const vb = Buffer.from(it.content, 'utf8');
    const hdr = Buffer.allocUnsafe(8);
    hdr.writeUInt32BE(kb.length, 0);
    hdr.writeUInt32BE(vb.length, 4);
    chunks.push(hdr, kb, vb);
  }
  return Buffer.concat(chunks);
}

export const packExistingKeys = (packPath) => () => {
  loadPack(packPath);
  return Array.from(packCacheIndex.keys());
};

export const readPackEntries = (packPath) => (keys) => () => {
  loadPack(packPath);
  return keys.map((k) => {
    const span = packCacheIndex.get(k);
    if (!span) return { path: k, ok: false, value: '', error: `missing pack entry: ${k}` };
    return {
      path: k,
      ok: true,
      value: packCacheBuf.subarray(span[0], span[1]).toString('utf8'),
      error: '',
    };
  });
};

export const writePackEntries = (packPath) => (reset) => (items) => () => {
  invalidatePackCache();
  if (items.length === 0 && !reset) return { ok: true, error: '' };
  try {
    fs.mkdirSync(path.dirname(packPath), { recursive: true });
    const buf = encodePackItems(items);
    if (reset) fs.writeFileSync(packPath, buf);
    else fs.appendFileSync(packPath, buf);
    return { ok: true, error: '' };
  } catch (err) {
    return { ok: false, error: String(err?.message ?? err) };
  }
};

export const writeColdCache =
  (packPath) =>
  (manifestPath) =>
  (modKeys) =>
  (ifaceStrs) =>
  (instsStrs) =>
  (manifestEntries) =>
  () => {
    if (ifaceStrs.length !== modKeys.length || instsStrs.length !== modKeys.length) {
      return { ok: false, error: 'mu: writeColdCache length mismatch' };
    }
    const items = [];
    for (let i = 0; i < modKeys.length; i++) {
      items.push({ path: modKeys[i] + '.iface', content: ifaceStrs[i] });
      if (instsStrs[i].length > 0) {
        items.push({ path: modKeys[i] + '.insts', content: instsStrs[i] });
      }
    }
    const wr1 = writePackEntries(packPath)(true)(items)();
    if (!wr1.ok) return wr1;
    const manContent =
      'mu-externs-v3\n' +
      String(manifestEntries.length) +
      (manifestEntries.length > 0 ? '\n' + manifestEntries.join('\n') : '');
    try {
      fs.mkdirSync(path.dirname(manifestPath), { recursive: true });
      fs.writeFileSync(manifestPath, manContent, 'utf8');
      return { ok: true, error: '' };
    } catch (err) {
      return { ok: false, error: String(err?.message ?? err) };
    }
  };
