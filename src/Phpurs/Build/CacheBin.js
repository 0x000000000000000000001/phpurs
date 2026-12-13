import fs from 'node:fs';
import path from 'node:path';
import { createHash, randomBytes } from 'node:crypto';

const MAGIC = Buffer.from('PHPURS-CACHE-V4\n', 'ascii');

const sha256Buf = (buf) => createHash('sha256').update(buf).digest();
const sha256HexBuf = (buf) => createHash('sha256').update(buf).digest('hex');

function validHex64(s) {
  return typeof s === 'string' && /^[0-9a-f]{64}$/.test(s);
}

function cacheFilePath(dir, key) {
  if (!validHex64(key)) return null;
  return path.join(dir, 'v2', `${key}.bin`);
}

function grow(w, need) {
  if (w.pos + need <= w.buf.length) return;
  let nextLen = w.buf.length * 2;
  while (nextLen < w.pos + need) nextLen *= 2;
  const next = Buffer.allocUnsafe(nextLen);
  w.buf.copy(next, 0, 0, w.pos);
  w.buf = next;
}

function writeUvarint(w, uBig) {
  let u = uBig;
  grow(w, 10);
  while (u >= 0x80n) {
    w.buf[w.pos++] = Number((u & 0x7fn) | 0x80n);
    u >>= 7n;
  }
  w.buf[w.pos++] = Number(u);
}

function readUvarint(r) {
  let x = 0n;
  let s = 0n;
  for (let i = 0; i < 10; i++) {
    if (r.pos >= r.data.length) {
      r.ok = false;
      return 0n;
    }
    const b = r.data[r.pos++];
    if (b < 0x80) {
      if (i === 9 && b > 1) {
        r.ok = false;
        return 0n;
      }
      return x | (BigInt(b) << s);
    }
    x |= BigInt(b & 0x7f) << s;
    s += 7n;
  }
  r.ok = false;
  return 0n;
}

export const newWriter = () => ({
  buf: Buffer.allocUnsafe(256),
  pos: 0,
  strIdx: new Map(),
  isTypeNode: false,
  parent: null,
  hashCache: null,
  dualHash: false,
  hashing: false,
  hbuf: null,
  hpos: 0,
  hstrIdx: null,
  typeHashes: null,
  typePtrs: null,
  typeBytes: null,
  typeStrs: null,
  typeStrIdx: null,
  typeDefs: null,
  typeCount: 0,
  nodeW: null,
});

export const newDualWriter = () => ({
  buf: Buffer.allocUnsafe(1024),
  pos: 0,
  strIdx: new Map(),
  isTypeNode: false,
  parent: null,
  hashCache: null,
  dualHash: true,
  hashing: false,
  hbuf: { buf: Buffer.allocUnsafe(256), pos: 0 },
  hstrIdx: new Map(),
  typeHashes: [],
  typePtrs: null,
  typeBytes: null,
  typeStrs: null,
  typeStrIdx: null,
  typeDefs: null,
  typeCount: 0,
  nodeW: null,
});

export const beginBindingHash = (w) => () => {
  w.hbuf.pos = 0;
  grow(w.hbuf, 1);
  w.hbuf.buf[w.hbuf.pos++] = 0;
  w.hstrIdx.clear();
  w.hashing = true;
};

export const endBindingHash = (w) => () => {
  w.hashing = false;
  return sha256HexBuf(w.hbuf.buf.subarray(0, w.hbuf.pos));
};

export const newTypeHashCache = () => ({
  ptrs: new Map(),
  hashes: [],
});

export const newHashWriter = (cache) => () => ({
  buf: Buffer.allocUnsafe(256),
  pos: 0,
  strIdx: new Map(),
  isTypeNode: false,
  parent: null,
  hashCache: cache,
  typePtrs: null,
  typeBytes: null,
  typeStrs: null,
  typeStrIdx: null,
  typeDefs: null,
  typeCount: 0,
  nodeW: null,
});

export const writeU8 = (w) => (v) => () => {
  grow(w, 1);
  w.buf[w.pos++] = v & 0xff;
  if (w.hashing) {
    grow(w.hbuf, 1);
    w.hbuf.buf[w.hbuf.pos++] = v & 0xff;
  }
};

export const writeVarInt = (w) => (v) => () => {
  const b = BigInt.asIntN(64, BigInt(v));
  const u = BigInt.asUintN(64, (b << 1n) ^ (b >> 63n));
  writeUvarint(w, u);
  if (w.hashing) {
    writeUvarint(w.hbuf, u);
  }
};

export const writeF64 = (w) => (v) => () => {
  grow(w, 8);
  w.buf.writeDoubleLE(v, w.pos);
  w.pos += 8;
  if (w.hashing) {
    grow(w.hbuf, 8);
    w.hbuf.buf.writeDoubleLE(v, w.hbuf.pos);
    w.hbuf.pos += 8;
  }
};

export const writeStr = (w) => (s) => () => {
  if (w.isTypeNode) {
    const p = w.parent;
    if (p.hashCache) {
      const bytes = Buffer.from(s, 'utf8');
      writeUvarint(w, BigInt(bytes.length));
      grow(w, bytes.length);
      bytes.copy(w.buf, w.pos);
      w.pos += bytes.length;
      return;
    }
    let idx = p.typeStrIdx.get(s);
    if (idx === undefined) {
      idx = p.typeStrs.length;
      p.typeStrs.push(s);
      p.typeStrIdx.set(s, idx);
    }
    writeUvarint(w, BigInt(idx));
    if (w.hashing) {
      const bytes = Buffer.from(s, 'utf8');
      writeUvarint(w.hbuf, BigInt(bytes.length));
      grow(w.hbuf, bytes.length);
      bytes.copy(w.hbuf.buf, w.hbuf.pos);
      w.hbuf.pos += bytes.length;
    }
    return;
  }
  const existing = w.strIdx.get(s);
  if (existing !== undefined) {
    writeUvarint(w, BigInt(existing) << 1n);
  } else {
    const idx = w.strIdx.size;
    w.strIdx.set(s, idx);
    const bytes = Buffer.from(s, 'utf8');
    writeUvarint(w, (BigInt(bytes.length) << 1n) | 1n);
    grow(w, bytes.length);
    bytes.copy(w.buf, w.pos);
    w.pos += bytes.length;
  }
  if (w.hashing) {
    const hexisting = w.hstrIdx.get(s);
    if (hexisting !== undefined) {
      writeUvarint(w.hbuf, BigInt(hexisting) << 1n);
    } else {
      const hidx = w.hstrIdx.size;
      w.hstrIdx.set(s, hidx);
      const bytes = Buffer.from(s, 'utf8');
      writeUvarint(w.hbuf, (BigInt(bytes.length) << 1n) | 1n);
      grow(w.hbuf, bytes.length);
      bytes.copy(w.hbuf.buf, w.hbuf.pos);
      w.hbuf.pos += bytes.length;
    }
  }
};

export const writeTypeRef = (w) => (idx) => () => {
  const hc = w.hashCache || (w.parent ? w.parent.hashCache : null);
  if (hc) {
    const h = hc.hashes[idx];
    if (h) {
      grow(w, 32);
      h.copy(w.buf, w.pos);
      w.pos += 32;
    }
    return;
  }
  const b = BigInt.asIntN(64, BigInt(idx));
  const u = BigInt.asUintN(64, (b << 1n) ^ (b >> 63n));
  writeUvarint(w, u);
  if (w.hashing) {
    const hashes = w.isTypeNode && w.parent ? w.parent.typeHashes : w.typeHashes;
    const h = hashes && hashes[idx];
    if (h) {
      grow(w.hbuf, 32);
      h.copy(w.hbuf.buf, w.hbuf.pos);
      w.hbuf.pos += 32;
    }
  }
};

export const lookupTypePtr = (w) => (ty) => () => {
  if (w.hashCache) {
    const idx = w.hashCache.ptrs.get(ty);
    return idx === undefined ? -1 : idx;
  }
  if (!w.typePtrs) return -1;
  const idx = w.typePtrs.get(ty);
  return idx === undefined ? -1 : idx;
};

export const beginTypeNode = (w) => () => {
  if (!w.nodeW) {
    if (!w.hashCache) {
      w.typePtrs = new Map();
      w.typeBytes = new Map();
      w.typeStrs = [];
      w.typeStrIdx = new Map();
      w.typeDefs = { buf: Buffer.allocUnsafe(256), pos: 0 };
    }
    w.nodeW = {
      buf: Buffer.allocUnsafe(64),
      pos: 0,
      isTypeNode: true,
      parent: w,
      hashing: Boolean(w.dualHash),
      hbuf: w.dualHash ? { buf: Buffer.allocUnsafe(64), pos: 0 } : null,
    };
  }
  w.nodeW.pos = 0;
  if (w.dualHash) {
    w.nodeW.hbuf.pos = 0;
  }
  return w.nodeW;
};

export const commitTypeNode = (w) => (ty) => () => {
  const raw = w.nodeW.buf.subarray(0, w.nodeW.pos);
  if (w.hashCache) {
    const idx = w.hashCache.hashes.length;
    w.hashCache.hashes.push(sha256Buf(raw));
    w.hashCache.ptrs.set(ty, idx);
    return idx;
  }
  if (!w.typePtrs) w.typePtrs = new Map();
  const key = raw.toString('latin1');
  const existing = w.typeBytes.get(key);
  if (existing !== undefined) {
    w.typePtrs.set(ty, existing);
    return existing;
  }
  const idx = w.typeCount++;
  w.typeBytes.set(key, idx);
  w.typePtrs.set(ty, idx);
  grow(w.typeDefs, raw.length);
  raw.copy(w.typeDefs.buf, w.typeDefs.pos);
  w.typeDefs.pos += raw.length;
  if (w.dualHash) {
    w.typeHashes.push(sha256Buf(w.nodeW.hbuf.buf.subarray(0, w.nodeW.hbuf.pos)));
  }
  return idx;
};

export const finishWriter = (w) => () => {
  if (w.typeCount === 0) {
    const out = Buffer.allocUnsafe(1 + w.pos);
    out[0] = 0;
    w.buf.copy(out, 1, 0, w.pos);
    return { ok: true, data: out };
  }
  const hdr = { buf: Buffer.allocUnsafe(256), pos: 0 };
  writeUvarint(hdr, BigInt(w.typeCount));
  writeUvarint(hdr, BigInt(w.typeStrs.length));
  for (const s of w.typeStrs) {
    const bytes = Buffer.from(s, 'utf8');
    writeUvarint(hdr, BigInt(bytes.length));
    grow(hdr, bytes.length);
    bytes.copy(hdr.buf, hdr.pos);
    hdr.pos += bytes.length;
  }
  writeUvarint(hdr, BigInt(w.typeDefs.pos));
  const out = Buffer.concat([
    hdr.buf.subarray(0, hdr.pos),
    w.typeDefs.buf.subarray(0, w.typeDefs.pos),
    w.buf.subarray(0, w.pos),
  ]);
  return { ok: true, data: out };
};

export const newReader = (b) => () => {
  if (!b || !b.ok) {
    return {
      data: Buffer.alloc(0),
      pos: 0,
      ok: false,
      strings: [],
      presetStrings: null,
      typeCount: 0,
      typeReader: null,
    };
  }
  const r = {
    data: b.data,
    pos: 0,
    ok: true,
    strings: [],
    presetStrings: null,
    typeCount: 0,
    typeReader: null,
  };
  const tc = readUvarint(r);
  if (!r.ok || tc === 0n) return r;
  const strCount = readUvarint(r);
  if (!r.ok || strCount > BigInt(r.data.length - r.pos)) {
    r.ok = false;
    return r;
  }
  const strs = new Array(Number(strCount));
  for (let i = 0; i < strs.length; i++) {
    const slen = readUvarint(r);
    if (!r.ok || slen > BigInt(r.data.length - r.pos)) {
      r.ok = false;
      return r;
    }
    const len = Number(slen);
    strs[i] = r.data.toString('utf8', r.pos, r.pos + len);
    r.pos += len;
  }
  const defsLen = readUvarint(r);
  if (!r.ok || defsLen > BigInt(r.data.length - r.pos)) {
    r.ok = false;
    return r;
  }
  const dLen = Number(defsLen);
  r.typeCount = Number(tc);
  r.typeReader = {
    data: r.data.subarray(r.pos, r.pos + dLen),
    pos: 0,
    ok: true,
    strings: [],
    presetStrings: strs,
    typeCount: 0,
    typeReader: null,
  };
  r.pos += dLen;
  return r;
};

export const readerTypeCount = (r) => () => (r && r.ok ? r.typeCount : 0);

export const readerTypeStream = (r) => () =>
  r && r.typeReader
    ? r.typeReader
    : { data: Buffer.alloc(0), pos: 0, ok: false, strings: [], presetStrings: null };

export const checkTypeStreamEnd = (r) => () => {
  if (!r || !r.ok) return;
  if (r.typeReader && (!r.typeReader.ok || r.typeReader.pos !== r.typeReader.data.length)) {
    r.ok = false;
  }
};

export const readU8 = (r) => () => {
  if (!r.ok || r.pos >= r.data.length) {
    r.ok = false;
    return 0;
  }
  return r.data[r.pos++];
};

export const readVarInt = (r) => () => {
  if (!r.ok) return 0;
  const u = readUvarint(r);
  if (!r.ok) return 0;
  const signed = (u >> 1n) ^ -(u & 1n);
  return Number(signed);
};

export const readF64 = (r) => () => {
  if (!r.ok || r.pos + 8 > r.data.length) {
    r.ok = false;
    return 0;
  }
  const v = r.data.readDoubleLE(r.pos);
  r.pos += 8;
  return v;
};

export const readStr = (r) => () => {
  if (!r.ok) return '';
  if (r.presetStrings !== null) {
    const idx = readUvarint(r);
    if (!r.ok || idx >= BigInt(r.presetStrings.length)) {
      r.ok = false;
      return '';
    }
    return r.presetStrings[Number(idx)];
  }
  const code = readUvarint(r);
  if (!r.ok) return '';
  if ((code & 1n) === 0n) {
    const idx = code >> 1n;
    if (idx >= BigInt(r.strings.length)) {
      r.ok = false;
      return '';
    }
    return r.strings[Number(idx)];
  }
  const slen = code >> 1n;
  if (slen > BigInt(r.data.length - r.pos)) {
    r.ok = false;
    return '';
  }
  const len = Number(slen);
  const s = r.data.toString('utf8', r.pos, r.pos + len);
  r.pos += len;
  r.strings.push(s);
  return s;
};

export const readerOk = (r) => () => Boolean(r && r.ok);
export const readerAtEnd = (r) => () => Boolean(r && r.ok && r.pos === r.data.length);
export const failReader = (r) => () => {
  if (r) r.ok = false;
};
export const binBytesOk = (b) => Boolean(b && b.ok);

export const saveCacheFile = (dir) => (key) => (modName) => (meta) => (php) => (impl) => () => {
  const file = cacheFilePath(dir, key);
  if (!file || !binBytesOk(meta) || !binBytesOk(php) || !binBytesOk(impl)) return false;
  const nameBuf = Buffer.from(modName, 'utf8');
  if (nameBuf.length > 0xffff) return false;
  let tmp;
  let fd;
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const headerLen = MAGIC.length + 64 + 4 + nameBuf.length + 12 + 96;
    const hdr = Buffer.allocUnsafe(headerLen);
    let off = 0;
    MAGIC.copy(hdr, off);
    off += MAGIC.length;
    hdr.write(key, off, 'ascii');
    off += 64;
    hdr.writeUInt32LE(nameBuf.length, off);
    off += 4;
    nameBuf.copy(hdr, off);
    off += nameBuf.length;
    hdr.writeUInt32LE(meta.data.length, off);
    hdr.writeUInt32LE(php.data.length, off + 4);
    hdr.writeUInt32LE(impl.data.length, off + 8);
    off += 12;
    sha256Buf(meta.data).copy(hdr, off);
    sha256Buf(php.data).copy(hdr, off + 32);
    sha256Buf(impl.data).copy(hdr, off + 64);

    tmp = `${file}.${randomBytes(12).toString('hex')}.tmp`;
    fd = fs.openSync(tmp, 'wx', 0o644);
    fs.writeFileSync(fd, Buffer.concat([hdr, meta.data, php.data, impl.data]));
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmp, file);
    tmp = undefined;
    return true;
  } catch {
    return false;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
    if (tmp !== undefined) {
      try {
        fs.unlinkSync(tmp);
      } catch {}
    }
  }
};

function loadSection(dir, key, modName, which) {
  const file = cacheFilePath(dir, key);
  if (!file) return { ok: false, data: Buffer.alloc(0) };
  let fd;
  try {
    const stat = fs.lstatSync(file);
    if (!stat.isFile()) return { ok: false, data: Buffer.alloc(0) };
    const nameBuf = Buffer.from(modName, 'utf8');
    const headerLen = MAGIC.length + 64 + 4 + nameBuf.length + 12 + 96;
    if (stat.size < headerLen) return { ok: false, data: Buffer.alloc(0) };
    fd = fs.openSync(file, 'r');
    const hdr = Buffer.allocUnsafe(headerLen);
    if (fs.readSync(fd, hdr, 0, headerLen, 0) !== headerLen) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    let off = 0;
    if (!hdr.subarray(off, off + MAGIC.length).equals(MAGIC)) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    off += MAGIC.length;
    if (hdr.toString('ascii', off, off + 64) !== key) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    off += 64;
    const nameLen = hdr.readUInt32LE(off);
    off += 4;
    if (nameLen !== nameBuf.length || !hdr.subarray(off, off + nameLen).equals(nameBuf)) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    off += nameLen;
    const metaLen = hdr.readUInt32LE(off);
    const phpLen = hdr.readUInt32LE(off + 4);
    const implLen = hdr.readUInt32LE(off + 8);
    off += 12;
    if (headerLen + metaLen + phpLen + implLen !== stat.size) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    const metaSha = hdr.subarray(off, off + 32);
    const phpSha = hdr.subarray(off + 32, off + 64);
    const implSha = hdr.subarray(off + 64, off + 96);

    const offset =
      which === 0 ? headerLen : which === 1 ? headerLen + metaLen : headerLen + metaLen + phpLen;
    const length = which === 0 ? metaLen : which === 1 ? phpLen : implLen;
    const expected = which === 0 ? metaSha : which === 1 ? phpSha : implSha;
    const buf = Buffer.allocUnsafe(length);
    if (length > 0 && fs.readSync(fd, buf, 0, length, offset) !== length) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    if (!sha256Buf(buf).equals(expected)) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    return { ok: true, data: buf };
  } catch {
    return { ok: false, data: Buffer.alloc(0) };
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
  }
}

export const loadCacheMeta = (dir) => (key) => (modName) => () => loadSection(dir, key, modName, 0);
export const loadCacheMetaIndexed = (_idx) => (dir) => (key) => (modName) => () =>
  loadSection(dir, key, modName, 0);
export const saveCacheFileIndexed =
  (_idx) => (dir) => (key) => (modName) => (meta) => (php) => (impl) => () =>
    saveCacheFile(dir)(key)(modName)(meta)(php)(impl)();
export const loadCachePhp = (dir) => (key) => (modName) => () => loadSection(dir, key, modName, 1);
export const loadCacheImpl = (dir) => (key) => (modName) => () => loadSection(dir, key, modName, 2);

export const openCacheIndex = (_cacheDir) => (_outputDir) => () => ({});
export const fileMatchesSha256Indexed = (_idx) => (outputDir) => (relPath) => (expectedHex) => () =>
  fileMatchesSha256(path.join(outputDir, relPath))(expectedHex)();
export const recordDiskStat = (_idx) => (_outputDir) => (_relPath) => (_sha256Hex) => () => {};
export const flushCacheIndex =
  (_idx) => (_cacheDir) => (_activeKeys) => (_activeRelPaths) => () => {};

export const removeCacheFile = (dir) => (key) => () => {
  const file = cacheFilePath(dir, key);
  if (!file) return;
  try {
    fs.unlinkSync(file);
  } catch {}
};

const BLOB_MAGIC = Buffer.from('PHPURS-BINBLOB1\n', 'ascii');

export const readBinFile = (filePath) => () => {
  try {
    const data = fs.readFileSync(filePath);
    const hdrLen = BLOB_MAGIC.length + 32;
    if (data.length < hdrLen || !data.subarray(0, BLOB_MAGIC.length).equals(BLOB_MAGIC)) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    const payload = data.subarray(hdrLen);
    if (!sha256Buf(payload).equals(data.subarray(BLOB_MAGIC.length, hdrLen))) {
      return { ok: false, data: Buffer.alloc(0) };
    }
    return { ok: true, data: payload };
  } catch {
    return { ok: false, data: Buffer.alloc(0) };
  }
};

export const writeBinFileAtomic = (file) => (b) => () => {
  if (!binBytesOk(b)) return false;
  let tmp;
  let fd;
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    tmp = `${file}.${randomBytes(12).toString('hex')}.tmp`;
    fd = fs.openSync(tmp, 'wx', 0o644);
    fs.writeFileSync(fd, Buffer.concat([BLOB_MAGIC, sha256Buf(b.data), b.data]));
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmp, file);
    tmp = undefined;
    return true;
  } catch {
    return false;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
    if (tmp !== undefined) {
      try {
        fs.unlinkSync(tmp);
      } catch {}
    }
  }
};

export const fileMatchesSha256 = (filePath) => (expectedHex) => () => {
  if (!validHex64(expectedHex)) return false;
  try {
    const stat = fs.lstatSync(filePath);
    if (!stat.isFile()) return false;
    return sha256HexBuf(fs.readFileSync(filePath)) === expectedHex;
  } catch {
    return false;
  }
};

export const sha256Utf8 = (s) => sha256HexBuf(Buffer.from(s, 'utf8'));
export const sha256BinBytes = (b) => (binBytesOk(b) ? sha256HexBuf(b.data) : '');

export const newLiveState = () => ({
  impls: new Map(),
  arities: new Map(),
  hits: new Set(),
});

export const freezeLiveState = () => () => {};

export const setOwnerImplHashes = (st) => (owner) => (keys) => (hashes) => () => {
  const m = new Map();
  for (let i = 0; i < keys.length && i < hashes.length; i++) m.set(keys[i], hashes[i]);
  st.impls.set(owner, m);
};

export const lookupImplHash = (st) => (owner) => (ident) => () => {
  const m = st.impls.get(owner);
  return m ? (m.get(ident) ?? '') : '';
};

export const setOwnerArities = (st) => (owner) => (keys) => (vals) => () => {
  const m = new Map();
  for (let i = 0; i < keys.length && i < vals.length; i++) m.set(keys[i], vals[i]);
  st.arities.set(owner, m);
};

export const checkOwnerArity = (st) => (owner) => (key) => (expectedOk) => (expectedVal) => () => {
  const m = st.arities.get(owner);
  const has = Boolean(m && m.has(key));
  if (!expectedOk) return !has;
  return has && m.get(key) === expectedVal;
};

export const recordHit = (st) => (modName) => () => {
  st.hits.add(modName);
};

export const wasHit = (st) => (modName) => () => st.hits.has(modName);

export const newImplMemo = () => new Map();

export const getOrLoadImpl = (m) => (key) => (loader) => () => {
  if (m.has(key)) return m.get(key);
  const val = loader()();
  m.set(key, val);
  return val;
};
