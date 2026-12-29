use purust_core::{Func1, Value};
use rustc_hash::{FxHashMap, FxHashSet};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

const CACHE_V2_MAGIC: &[u8] = b"PHPURS-CACHE-V5\n";
const BIN_BLOB_MAGIC: &[u8] = b"PHPURS-BINBLOB1\n";
const META_INDEX_FILE: &str = "meta-index-v5.bin";
const DISK_STAT_FILE: &str = "disk-stat-v1.bin";

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn resolve_abs_path(p: &Path) -> PathBuf {
    if p.is_absolute() {
        p.to_path_buf()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(p)
    } else {
        p.to_path_buf()
    }
}

fn file_stat_token(p: &Path) -> Option<(u128, u64)> {
    let meta = fs::metadata(p).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mt = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    Some((mt, meta.len()))
}

struct MetaIndexDiskCache {
    abs_path: PathBuf,
    mtime_ns: u128,
    file_len: u64,
    metas: Arc<FxHashMap<String, MetaIndexEntry>>,
}

struct DiskStatDiskCache {
    abs_path: PathBuf,
    mtime_ns: u128,
    file_len: u64,
    saved_unix_nano: i64,
    stats: Arc<FxHashMap<String, DiskStatEntry>>,
}

static META_INDEX_CACHE: Mutex<Option<MetaIndexDiskCache>> = Mutex::new(None);
static DISK_STAT_CACHE: Mutex<Option<DiskStatDiskCache>> = Mutex::new(None);

fn ensure_cache_dir(dir: &Path) -> std::io::Result<()> {
    if dir.is_dir() {
        return Ok(());
    }
    fs::create_dir_all(dir)
}

fn random_tmp_suffix() -> String {
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed) + 1;
    format!("{}.{:x}", std::process::id(), seq)
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let digest = Sha256::digest(data);
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

fn valid_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}

fn decode_hex32(s: &str) -> Option<[u8; 32]> {
    if !valid_hex64(s) {
        return None;
    }
    let mut out = [0u8; 32];
    hex::decode_to_slice(s.as_bytes(), &mut out).ok()?;
    Some(out)
}

fn cache_file_path(dir: &str, key: &str) -> Option<std::path::PathBuf> {
    if !valid_hex64(key) {
        return None;
    }
    Some(Path::new(dir).join("v2").join(format!("{key}.bin")))
}

fn push_uvarint(buf: &mut Vec<u8>, mut u: u64) {
    while u >= 0x80 {
        buf.push((u as u8) | 0x80);
        u >>= 7;
    }
    buf.push(u as u8);
}

fn decode_uvarint(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut x: u64 = 0;
    let mut s: u32 = 0;
    for i in 0..10 {
        let b = *data.get(*pos + i)?;
        if b < 0x80 {
            if i == 9 && b > 1 {
                return None;
            }
            *pos += i + 1;
            return Some(x | ((b as u64) << s));
        }
        x |= ((b & 0x7f) as u64) << s;
        s += 7;
    }
    None
}

// ===========================================================================
// TypeHashCache, BinWriter, BinReader, BinBytes
// ===========================================================================

struct TypeHashCacheInner {
    ptrs: FxHashMap<usize, i32>,
    keep_alive: Vec<Value>,
    hashes: Vec<[u8; 32]>,
}

pub struct TypeHashCache {
    inner: Mutex<TypeHashCacheInner>,
}

struct BinWriterInner {
    buf: Vec<u8>,
    str_idx: FxHashMap<String, i32>,
    is_type_node: bool,
    parent: Option<Arc<BinWriter>>,
    hash_cache: Option<Arc<TypeHashCache>>,

    dual_hash: bool,
    hashing: bool,
    hbuf: Vec<u8>,
    hstr_idx: FxHashMap<String, i32>,
    type_hashes: Vec<[u8; 32]>,

    type_ptrs: FxHashMap<usize, i32>,
    type_keep_alive: Vec<Value>,
    type_bytes: FxHashMap<Vec<u8>, i32>,
    type_strs: Vec<String>,
    type_str_idx: FxHashMap<String, i32>,
    type_defs: Vec<u8>,
    type_count: i32,
    node_w: Option<Arc<BinWriter>>,
}

pub struct BinWriter {
    inner: Mutex<BinWriterInner>,
}

impl BinWriterInner {
    fn new(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
            str_idx: FxHashMap::with_capacity_and_hasher(32, Default::default()),
            is_type_node: false,
            parent: None,
            hash_cache: None,
            dual_hash: false,
            hashing: false,
            hbuf: Vec::new(),
            hstr_idx: FxHashMap::default(),
            type_hashes: Vec::new(),
            type_ptrs: FxHashMap::default(),
            type_keep_alive: Vec::new(),
            type_bytes: FxHashMap::default(),
            type_strs: Vec::new(),
            type_str_idx: FxHashMap::default(),
            type_defs: Vec::new(),
            type_count: 0,
            node_w: None,
        }
    }
}

struct BinReaderInner {
    data: Arc<Vec<u8>>,
    start: usize,
    end: usize,
    pos: usize,
    ok: bool,
    strings: Vec<String>,
    preset_strings: Option<Vec<String>>,
    type_count: usize,
    type_reader: Option<Arc<BinReader>>,
}

impl BinReaderInner {
    fn slice(&self) -> &[u8] {
        &self.data[self.start..self.end]
    }

    fn read_uvarint(&mut self) -> u64 {
        if !self.ok {
            return 0;
        }
        let mut p = self.pos;
        let sl = &self.data[self.start..self.end];
        match decode_uvarint(sl, &mut p) {
            Some(v) => {
                self.pos = p;
                v
            }
            None => {
                self.ok = false;
                0
            }
        }
    }
}

pub struct BinReader {
    inner: Mutex<BinReaderInner>,
}

pub struct BinBytes {
    ok: bool,
    data: Arc<Vec<u8>>,
}

pub fn newWriter() -> BinWriter {
    BinWriter {
        inner: Mutex::new(BinWriterInner::new(256)),
    }
}

pub fn newDualWriter() -> BinWriter {
    let mut inner = BinWriterInner::new(1024);
    inner.str_idx = FxHashMap::with_capacity_and_hasher(64, Default::default());
    inner.dual_hash = true;
    inner.hbuf = Vec::with_capacity(256);
    inner.hstr_idx = FxHashMap::with_capacity_and_hasher(32, Default::default());
    inner.type_hashes = Vec::with_capacity(64);
    BinWriter {
        inner: Mutex::new(inner),
    }
}

pub fn beginBindingHash(w: &BinWriter) {
    let mut g = w.inner.lock().unwrap();
    g.hbuf.clear();
    g.hbuf.push(0);
    g.hstr_idx.clear();
    g.hashing = true;
}

pub fn endBindingHash(w: &BinWriter) -> String {
    let mut g = w.inner.lock().unwrap();
    g.hashing = false;
    hex::encode(sha256_bytes(&g.hbuf))
}

pub fn newTypeHashCache() -> TypeHashCache {
    TypeHashCache {
        inner: Mutex::new(TypeHashCacheInner {
            ptrs: FxHashMap::with_capacity_and_hasher(64, Default::default()),
            keep_alive: Vec::with_capacity(64),
            hashes: Vec::with_capacity(64),
        }),
    }
}

pub fn newHashWriter(cache: Arc<TypeHashCache>) -> BinWriter {
    let mut inner = BinWriterInner::new(256);
    inner.hash_cache = Some(cache);
    BinWriter {
        inner: Mutex::new(inner),
    }
}

pub fn writeU8(w: &BinWriter, v: i64) {
    let mut g = w.inner.lock().unwrap();
    let b = v as u8;
    g.buf.push(b);
    if g.hashing {
        g.hbuf.push(b);
    }
}

pub fn writeVarInt(w: &BinWriter, v: i64) {
    let mut g = w.inner.lock().unwrap();
    let u = ((v << 1) ^ (v >> 63)) as u64;
    push_uvarint(&mut g.buf, u);
    if g.hashing {
        push_uvarint(&mut g.hbuf, u);
    }
}

pub fn writeF64(w: &BinWriter, v: f64) {
    let mut g = w.inner.lock().unwrap();
    let bytes = v.to_bits().to_le_bytes();
    g.buf.extend_from_slice(&bytes);
    if g.hashing {
        g.hbuf.extend_from_slice(&bytes);
    }
}

pub fn writeStr(w: &BinWriter, s: &str) {
    let mut g = w.inner.lock().unwrap();
    if g.is_type_node {
        let parent = g.parent.clone().unwrap();
        let mut pg = parent.inner.lock().unwrap();
        if pg.hash_cache.is_some() {
            drop(pg);
            push_uvarint(&mut g.buf, s.len() as u64);
            g.buf.extend_from_slice(s.as_bytes());
            return;
        }
        let idx = if let Some(&i) = pg.type_str_idx.get(s) {
            i
        } else {
            let i = pg.type_strs.len() as i32;
            pg.type_strs.push(s.to_owned());
            pg.type_str_idx.insert(s.to_owned(), i);
            i
        };
        drop(pg);
        push_uvarint(&mut g.buf, idx as u64);
        if g.hashing {
            push_uvarint(&mut g.hbuf, s.len() as u64);
            g.hbuf.extend_from_slice(s.as_bytes());
        }
        return;
    }
    if let Some(&idx) = g.str_idx.get(s) {
        push_uvarint(&mut g.buf, (idx as u64) << 1);
    } else {
        let idx = g.str_idx.len() as i32;
        g.str_idx.insert(s.to_owned(), idx);
        push_uvarint(&mut g.buf, ((s.len() as u64) << 1) | 1);
        g.buf.extend_from_slice(s.as_bytes());
    }
    if g.hashing {
        if let Some(&hidx) = g.hstr_idx.get(s) {
            push_uvarint(&mut g.hbuf, (hidx as u64) << 1);
        } else {
            let hidx = g.hstr_idx.len() as i32;
            g.hstr_idx.insert(s.to_owned(), hidx);
            push_uvarint(&mut g.hbuf, ((s.len() as u64) << 1) | 1);
            g.hbuf.extend_from_slice(s.as_bytes());
        }
    }
}

pub fn writeTypeRef(w: &BinWriter, idx: i64) {
    let mut g = w.inner.lock().unwrap();
    let hc = g.hash_cache.clone().or_else(|| {
        g.parent
            .as_ref()
            .and_then(|p| p.inner.lock().unwrap().hash_cache.clone())
    });
    if let Some(cache) = hc {
        let cg = cache.inner.lock().unwrap();
        if idx >= 0 && (idx as usize) < cg.hashes.len() {
            g.buf.extend_from_slice(&cg.hashes[idx as usize]);
        }
        return;
    }
    let u = ((idx << 1) ^ (idx >> 63)) as u64;
    push_uvarint(&mut g.buf, u);
    if g.hashing {
        if g.is_type_node {
            if let Some(parent) = g.parent.clone() {
                let pg = parent.inner.lock().unwrap();
                if idx >= 0 && (idx as usize) < pg.type_hashes.len() {
                    let h = pg.type_hashes[idx as usize];
                    drop(pg);
                    g.hbuf.extend_from_slice(&h);
                }
            }
        } else if idx >= 0 && (idx as usize) < g.type_hashes.len() {
            let h = g.type_hashes[idx as usize];
            g.hbuf.extend_from_slice(&h);
        }
    }
}

pub fn lookupTypePtr(w: &BinWriter, ty: Value) -> i64 {
    let Some(ptr) = ty.ptr_identity() else {
        return -1;
    };
    let g = w.inner.lock().unwrap();
    if let Some(ref cache) = g.hash_cache {
        let cg = cache.inner.lock().unwrap();
        return cg.ptrs.get(&ptr).copied().map(|i| i as i64).unwrap_or(-1);
    }
    g.type_ptrs.get(&ptr).copied().map(|i| i as i64).unwrap_or(-1)
}

pub fn beginTypeNode(w: Arc<BinWriter>) -> Arc<BinWriter> {
    let nw = {
        let mut g = w.inner.lock().unwrap();
        if let Some(ref existing) = g.node_w {
            existing.clone()
        } else {
            let mut nwi = BinWriterInner::new(64);
            nwi.is_type_node = true;
            nwi.parent = Some(w.clone());
            if g.dual_hash {
                nwi.hashing = true;
                nwi.hbuf = Vec::with_capacity(64);
            }
            let nw = Arc::new(BinWriter {
                inner: Mutex::new(nwi),
            });
            g.node_w = Some(nw.clone());
            nw
        }
    };
    {
        let mut ng = nw.inner.lock().unwrap();
        ng.buf.clear();
        if ng.hashing {
            ng.hbuf.clear();
        }
    }
    nw
}

pub fn commitTypeNode(w: &BinWriter, ty: Value) -> i64 {
    let ptr = ty.ptr_identity();
    let mut g = w.inner.lock().unwrap();
    let (raw, hraw) = {
        let nw = g.node_w.as_ref().expect("beginTypeNode before commitTypeNode");
        let ng = nw.inner.lock().unwrap();
        (ng.buf.clone(), if g.dual_hash { Some(ng.hbuf.clone()) } else { None })
    };
    if let Some(ref cache) = g.hash_cache {
        let mut cg = cache.inner.lock().unwrap();
        let sum = sha256_bytes(&raw);
        let idx = cg.hashes.len() as i32;
        cg.hashes.push(sum);
        if let Some(p) = ptr {
            if cg.ptrs.insert(p, idx).is_none() {
                cg.keep_alive.push(ty);
            }
        }
        return idx as i64;
    }
    if let Some(&idx) = g.type_bytes.get(&raw) {
        if let Some(p) = ptr {
            if g.type_ptrs.insert(p, idx).is_none() {
                g.type_keep_alive.push(ty);
            }
        }
        return idx as i64;
    }
    let idx = g.type_count;
    g.type_count += 1;
    g.type_defs.extend_from_slice(&raw);
    g.type_bytes.insert(raw, idx);
    if let Some(p) = ptr {
        if g.type_ptrs.insert(p, idx).is_none() {
            g.type_keep_alive.push(ty);
        }
    }
    if let Some(hr) = hraw {
        g.type_hashes.push(sha256_bytes(&hr));
    }
    idx as i64
}

pub fn finishWriter(w: &BinWriter) -> BinBytes {
    let g = w.inner.lock().unwrap();
    if g.type_count == 0 {
        let mut out = Vec::with_capacity(1 + g.buf.len());
        out.push(0);
        out.extend_from_slice(&g.buf);
        return BinBytes {
            ok: true,
            data: Arc::new(out),
        };
    }
    let est = 16 + g.type_defs.len() + g.buf.len() + g.type_strs.len() * 12;
    let mut out = Vec::with_capacity(est);
    push_uvarint(&mut out, g.type_count as u64);
    push_uvarint(&mut out, g.type_strs.len() as u64);
    for s in &g.type_strs {
        push_uvarint(&mut out, s.len() as u64);
        out.extend_from_slice(s.as_bytes());
    }
    push_uvarint(&mut out, g.type_defs.len() as u64);
    out.extend_from_slice(&g.type_defs);
    out.extend_from_slice(&g.buf);
    BinBytes {
        ok: true,
        data: Arc::new(out),
    }
}

fn bad_reader() -> BinReader {
    BinReader {
        inner: Mutex::new(BinReaderInner {
            data: Arc::new(Vec::new()),
            start: 0,
            end: 0,
            pos: 0,
            ok: false,
            strings: Vec::new(),
            preset_strings: None,
            type_count: 0,
            type_reader: None,
        }),
    }
}

pub fn newReader(b: &BinBytes) -> BinReader {
    if !b.ok {
        return bad_reader();
    }
    let end = b.data.len();
    let mut r = BinReaderInner {
        data: b.data.clone(),
        start: 0,
        end,
        pos: 0,
        ok: true,
        strings: Vec::new(),
        preset_strings: None,
        type_count: 0,
        type_reader: None,
    };
    let tc = r.read_uvarint();
    if !r.ok || tc == 0 {
        return BinReader {
            inner: Mutex::new(r),
        };
    }
    let str_count = r.read_uvarint();
    if !r.ok || str_count > (r.end - r.start - r.pos) as u64 {
        r.ok = false;
        return BinReader {
            inner: Mutex::new(r),
        };
    }
    let mut strs = Vec::with_capacity(str_count as usize);
    for _ in 0..str_count {
        let slen = r.read_uvarint() as usize;
        if !r.ok || slen > (r.end - r.start - r.pos) {
            r.ok = false;
            return BinReader {
                inner: Mutex::new(r),
            };
        }
        let s = String::from_utf8_lossy(&r.slice()[r.pos..r.pos + slen]).into_owned();
        r.pos += slen;
        strs.push(s);
    }
    let defs_len = r.read_uvarint() as usize;
    if !r.ok || defs_len > (r.end - r.start - r.pos) {
        r.ok = false;
        return BinReader {
            inner: Mutex::new(r),
        };
    }
    let defs_start = r.start + r.pos;
    let defs_end = defs_start + defs_len;
    r.type_count = tc as usize;
    r.type_reader = Some(Arc::new(BinReader {
        inner: Mutex::new(BinReaderInner {
            data: r.data.clone(),
            start: defs_start,
            end: defs_end,
            pos: 0,
            ok: true,
            strings: Vec::new(),
            preset_strings: Some(strs),
            type_count: 0,
            type_reader: None,
        }),
    }));
    r.pos += defs_len;
    BinReader {
        inner: Mutex::new(r),
    }
}

pub fn readerTypeCount(r: &BinReader) -> i64 {
    let g = r.inner.lock().unwrap();
    if !g.ok {
        0
    } else {
        g.type_count as i64
    }
}

pub fn readerTypeStream(r: &BinReader) -> Arc<BinReader> {
    let g = r.inner.lock().unwrap();
    g.type_reader.clone().unwrap_or_else(|| Arc::new(bad_reader()))
}

pub fn checkTypeStreamEnd(r: &BinReader) {
    let mut g = r.inner.lock().unwrap();
    if !g.ok {
        return;
    }
    let bad = g.type_reader.as_ref().is_some_and(|tr| {
        let tg = tr.inner.lock().unwrap();
        !tg.ok || tg.pos != (tg.end - tg.start)
    });
    if bad {
        g.ok = false;
    }
}

pub fn readU8(r: &BinReader) -> i64 {
    let mut g = r.inner.lock().unwrap();
    if !g.ok || g.pos >= (g.end - g.start) {
        g.ok = false;
        return 0;
    }
    let v = g.slice()[g.pos];
    g.pos += 1;
    v as i64
}

pub fn readVarInt(r: &BinReader) -> i64 {
    let mut g = r.inner.lock().unwrap();
    let u = g.read_uvarint();
    if !g.ok {
        return 0;
    }
    ((u >> 1) as i64) ^ -((u & 1) as i64)
}

pub fn readF64(r: &BinReader) -> f64 {
    let mut g = r.inner.lock().unwrap();
    if !g.ok || g.pos + 8 > (g.end - g.start) {
        g.ok = false;
        return 0.0;
    }
    let bits = u64::from_le_bytes(g.slice()[g.pos..g.pos + 8].try_into().unwrap());
    g.pos += 8;
    f64::from_bits(bits)
}

pub fn readStr(r: &BinReader) -> String {
    let mut g = r.inner.lock().unwrap();
    if g.preset_strings.is_some() {
        let idx = g.read_uvarint() as usize;
        if !g.ok {
            return String::new();
        }
        let preset = g.preset_strings.as_ref().unwrap();
        if idx >= preset.len() {
            g.ok = false;
            return String::new();
        }
        return preset[idx].clone();
    }
    let code = g.read_uvarint();
    if !g.ok {
        return String::new();
    }
    if (code & 1) == 0 {
        let idx = (code >> 1) as usize;
        if idx >= g.strings.len() {
            g.ok = false;
            return String::new();
        }
        return g.strings[idx].clone();
    }
    let slen = (code >> 1) as usize;
    if slen > (g.end - g.start - g.pos) {
        g.ok = false;
        return String::new();
    }
    let s = String::from_utf8_lossy(&g.slice()[g.pos..g.pos + slen]).into_owned();
    g.pos += slen;
    g.strings.push(s.clone());
    s
}

pub fn readerOk(r: &BinReader) -> bool {
    r.inner.lock().unwrap().ok
}

pub fn readerAtEnd(r: &BinReader) -> bool {
    let g = r.inner.lock().unwrap();
    g.ok && g.pos == (g.end - g.start)
}

pub fn failReader(r: &BinReader) {
    r.inner.lock().unwrap().ok = false;
}

pub fn binBytesOk(b: &BinBytes) -> bool {
    b.ok
}

// ===========================================================================
// Sectioned v4 cache files and binary blobs
// ===========================================================================

fn empty_bad_bytes() -> BinBytes {
    BinBytes {
        ok: false,
        data: Arc::new(Vec::new()),
    }
}

fn write_atomic_raw(file: &Path, buf: &[u8]) -> bool {
    let tmp = Path::new(&format!("{}.{}.tmp", file.display(), random_tmp_suffix())).to_path_buf();
    let res = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp)
        .and_then(|mut f| f.write_all(buf));
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    if fs::rename(&tmp, file).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

pub fn saveCacheFile(
    dir: &str,
    key: &str,
    mod_name: &str,
    meta: &BinBytes,
    php: &BinBytes,
    impl_b: &BinBytes,
) -> bool {
    let Some(file) = cache_file_path(dir, key) else {
        return false;
    };
    if !meta.ok || !php.ok || !impl_b.ok {
        return false;
    }
    if mod_name.len() > 0xffff
        || meta.data.len() > 0x7fff_ffff
        || php.data.len() > 0x7fff_ffff
        || impl_b.data.len() > 0x7fff_ffff
    {
        return false;
    }
    if let Some(parent) = file.parent() {
        if ensure_cache_dir(parent).is_err() {
            return false;
        }
    }
    let meta_sum = sha256_bytes(&meta.data);
    let php_sum = sha256_bytes(&php.data);
    let impl_sum = sha256_bytes(&impl_b.data);

    let header_len = CACHE_V2_MAGIC.len() + 64 + 4 + mod_name.len() + 12 + 96;
    let mut buf = Vec::with_capacity(header_len + meta.data.len() + php.data.len() + impl_b.data.len());
    buf.extend_from_slice(CACHE_V2_MAGIC);
    buf.extend_from_slice(key.as_bytes());
    buf.extend_from_slice(&(mod_name.len() as u32).to_le_bytes());
    buf.extend_from_slice(mod_name.as_bytes());
    buf.extend_from_slice(&(meta.data.len() as u32).to_le_bytes());
    buf.extend_from_slice(&(php.data.len() as u32).to_le_bytes());
    buf.extend_from_slice(&(impl_b.data.len() as u32).to_le_bytes());
    buf.extend_from_slice(&meta_sum);
    buf.extend_from_slice(&php_sum);
    buf.extend_from_slice(&impl_sum);
    buf.extend_from_slice(&meta.data);
    buf.extend_from_slice(&php.data);
    buf.extend_from_slice(&impl_b.data);
    write_atomic_raw(&file, &buf)
}

struct ParsedHeader {
    header_len: u64,
    meta_len: u64,
    php_len: u64,
    impl_len: u64,
    meta_sha: [u8; 32],
    php_sha: [u8; 32],
    impl_sha: [u8; 32],
}

fn read_and_check_header(f: &mut File, key: &str, mod_name: &str) -> Option<ParsedHeader> {
    let info = f.metadata().ok()?;
    if !info.is_file() {
        return None;
    }
    let expected_hdr_len = CACHE_V2_MAGIC.len() + 64 + 4 + mod_name.len() + 12 + 96;
    if (info.len() as usize) < expected_hdr_len {
        return None;
    }
    let mut hdr = vec![0u8; expected_hdr_len];
    f.read_exact(&mut hdr).ok()?;
    let mut off = 0usize;
    if &hdr[off..off + CACHE_V2_MAGIC.len()] != CACHE_V2_MAGIC {
        return None;
    }
    off += CACHE_V2_MAGIC.len();
    if &hdr[off..off + 64] != key.as_bytes() {
        return None;
    }
    off += 64;
    let name_len = u32::from_le_bytes(hdr[off..off + 4].try_into().unwrap()) as usize;
    off += 4;
    if name_len != mod_name.len() || &hdr[off..off + name_len] != mod_name.as_bytes() {
        return None;
    }
    off += name_len;
    let meta_len = u32::from_le_bytes(hdr[off..off + 4].try_into().unwrap()) as u64;
    let php_len = u32::from_le_bytes(hdr[off + 4..off + 8].try_into().unwrap()) as u64;
    let impl_len = u32::from_le_bytes(hdr[off + 8..off + 12].try_into().unwrap()) as u64;
    off += 12;
    let mut meta_sha = [0u8; 32];
    let mut php_sha = [0u8; 32];
    let mut impl_sha = [0u8; 32];
    meta_sha.copy_from_slice(&hdr[off..off + 32]);
    php_sha.copy_from_slice(&hdr[off + 32..off + 64]);
    impl_sha.copy_from_slice(&hdr[off + 64..off + 96]);
    let header_len = expected_hdr_len as u64;
    if header_len + meta_len + php_len + impl_len != info.len() {
        return None;
    }
    Some(ParsedHeader {
        header_len,
        meta_len,
        php_len,
        impl_len,
        meta_sha,
        php_sha,
        impl_sha,
    })
}

fn load_section(dir: &str, key: &str, mod_name: &str, which: u8) -> BinBytes {
    let Some(file) = cache_file_path(dir, key) else {
        return empty_bad_bytes();
    };
    let Ok(mut f) = File::open(&file) else {
        return empty_bad_bytes();
    };
    let Some(h) = read_and_check_header(&mut f, key, mod_name) else {
        return empty_bad_bytes();
    };
    let (offset, length, expected) = match which {
        0 => (h.header_len, h.meta_len, h.meta_sha),
        1 => (h.header_len + h.meta_len, h.php_len, h.php_sha),
        _ => (h.header_len + h.meta_len + h.php_len, h.impl_len, h.impl_sha),
    };
    if offset != h.header_len && f.seek(SeekFrom::Start(offset)).is_err() {
        return empty_bad_bytes();
    }
    let mut buf = vec![0u8; length as usize];
    if f.read_exact(&mut buf).is_err() {
        return empty_bad_bytes();
    }
    if sha256_bytes(&buf) != expected {
        return empty_bad_bytes();
    }
    BinBytes {
        ok: true,
        data: Arc::new(buf),
    }
}

pub fn loadCacheMeta(dir: &str, key: &str, mod_name: &str) -> BinBytes {
    load_section(dir, key, mod_name, 0)
}

pub fn loadCachePhp(dir: &str, key: &str, mod_name: &str) -> BinBytes {
    load_section(dir, key, mod_name, 1)
}

pub fn loadCacheImpl(dir: &str, key: &str, mod_name: &str) -> BinBytes {
    load_section(dir, key, mod_name, 2)
}

pub fn removeCacheFile(dir: &str, key: &str) {
    if let Some(file) = cache_file_path(dir, key) {
        let _ = fs::remove_file(file);
    }
    let _ = fs::remove_file(Path::new(dir).join(META_INDEX_FILE));
    *META_INDEX_CACHE.lock().unwrap() = None;
}

pub fn readBinFile(path: &str) -> BinBytes {
    let Ok(data) = fs::read(path) else {
        return empty_bad_bytes();
    };
    let hdr_len = BIN_BLOB_MAGIC.len() + 32;
    if data.len() < hdr_len || &data[..BIN_BLOB_MAGIC.len()] != BIN_BLOB_MAGIC {
        return empty_bad_bytes();
    }
    let payload = &data[hdr_len..];
    if sha256_bytes(payload) != data[BIN_BLOB_MAGIC.len()..hdr_len] {
        return empty_bad_bytes();
    }
    BinBytes {
        ok: true,
        data: Arc::new(payload.to_vec()),
    }
}

pub fn writeBinFileAtomic(file: &str, b: &BinBytes) -> bool {
    if !b.ok {
        return false;
    }
    let p = Path::new(file);
    if let Some(parent) = p.parent() {
        if fs::create_dir_all(parent).is_err() {
            return false;
        }
    }
    let sum = sha256_bytes(&b.data);
    let mut buf = Vec::with_capacity(BIN_BLOB_MAGIC.len() + 32 + b.data.len());
    buf.extend_from_slice(BIN_BLOB_MAGIC);
    buf.extend_from_slice(&sum);
    buf.extend_from_slice(&b.data);
    write_atomic_raw(p, &buf)
}

// ===========================================================================
// CacheIndex (meta-index-v5.bin + disk-stat-v1.bin)
// ===========================================================================

#[derive(Clone)]
struct MetaIndexEntry {
    mod_name: String,
    data: Arc<Vec<u8>>,
}

#[derive(Clone)]
struct DiskStatEntry {
    size: i64,
    mtime_sec: i64,
    mtime_nsec: i32,
    mode: u32,
    sha256: [u8; 32],
}

struct CacheIndexMut {
    added_metas: FxHashMap<String, MetaIndexEntry>,
    added_stats: FxHashMap<String, DiskStatEntry>,
    meta_dirty: bool,
    stat_dirty: bool,
}

pub struct CacheIndex {
    loaded_metas: Arc<FxHashMap<String, MetaIndexEntry>>,
    loaded_stats: Arc<FxHashMap<String, DiskStatEntry>>,
    saved_unix_nano: i64,
    mut_state: Mutex<CacheIndexMut>,
}

fn load_meta_index_file(path: &Path) -> FxHashMap<String, MetaIndexEntry> {
    let b = readBinFile(&path.to_string_lossy());
    if !b.ok {
        return FxHashMap::default();
    }
    let data = &b.data;
    let mut pos = 0usize;
    let Some(count) = decode_uvarint(data, &mut pos) else {
        return FxHashMap::default();
    };
    if count > (1 << 20) {
        return FxHashMap::default();
    }
    let mut metas = FxHashMap::with_capacity_and_hasher(count as usize, Default::default());
    for _ in 0..count {
        if pos + 64 > data.len() {
            return FxHashMap::default();
        }
        let key = String::from_utf8_lossy(&data[pos..pos + 64]).into_owned();
        pos += 64;
        let Some(nlen) = decode_uvarint(data, &mut pos) else {
            return FxHashMap::default();
        };
        let nlen = nlen as usize;
        if nlen > data.len() - pos {
            return FxHashMap::default();
        }
        let mod_name = String::from_utf8_lossy(&data[pos..pos + nlen]).into_owned();
        pos += nlen;
        let Some(dlen) = decode_uvarint(data, &mut pos) else {
            return FxHashMap::default();
        };
        let dlen = dlen as usize;
        if dlen > data.len() - pos {
            return FxHashMap::default();
        }
        let slice = Arc::new(data[pos..pos + dlen].to_vec());
        pos += dlen;
        metas.insert(key, MetaIndexEntry { mod_name, data: slice });
    }
    if pos != data.len() {
        return FxHashMap::default();
    }
    metas
}

fn load_disk_stat_file(path: &Path) -> (i64, FxHashMap<String, DiskStatEntry>) {
    let b = readBinFile(&path.to_string_lossy());
    if !b.ok || b.data.len() < 8 {
        return (0, FxHashMap::default());
    }
    let data = &b.data;
    let saved_nano = u64::from_le_bytes(data[0..8].try_into().unwrap()) as i64;
    let mut pos = 8usize;
    let Some(count) = decode_uvarint(data, &mut pos) else {
        return (0, FxHashMap::default());
    };
    if count > (1 << 20) {
        return (0, FxHashMap::default());
    }
    let mut stats = FxHashMap::with_capacity_and_hasher(count as usize, Default::default());
    for _ in 0..count {
        let Some(plen) = decode_uvarint(data, &mut pos) else {
            return (0, FxHashMap::default());
        };
        let plen = plen as usize;
        if plen > data.len() - pos {
            return (0, FxHashMap::default());
        }
        let rel = String::from_utf8_lossy(&data[pos..pos + plen]).into_owned();
        pos += plen;
        if pos + 56 > data.len() {
            return (0, FxHashMap::default());
        }
        let size = u64::from_le_bytes(data[pos..pos + 8].try_into().unwrap()) as i64;
        let mtime_sec = u64::from_le_bytes(data[pos + 8..pos + 16].try_into().unwrap()) as i64;
        let mtime_nsec = u32::from_le_bytes(data[pos + 16..pos + 20].try_into().unwrap()) as i32;
        let mode = u32::from_le_bytes(data[pos + 20..pos + 24].try_into().unwrap());
        let mut sha = [0u8; 32];
        sha.copy_from_slice(&data[pos + 24..pos + 56]);
        pos += 56;
        stats.insert(
            rel,
            DiskStatEntry {
                size,
                mtime_sec,
                mtime_nsec,
                mode,
                sha256: sha,
            },
        );
    }
    if pos != data.len() {
        return (0, FxHashMap::default());
    }
    (saved_nano, stats)
}

fn load_meta_index_cached(path: &Path) -> Arc<FxHashMap<String, MetaIndexEntry>> {
    let abs = resolve_abs_path(path);
    let Some((mt, len)) = file_stat_token(&abs) else {
        return Arc::new(FxHashMap::default());
    };
    {
        let g = META_INDEX_CACHE.lock().unwrap();
        if let Some(ref c) = *g {
            if c.abs_path == abs && c.mtime_ns == mt && c.file_len == len {
                return Arc::clone(&c.metas);
            }
        }
    }
    let metas = Arc::new(load_meta_index_file(&abs));
    *META_INDEX_CACHE.lock().unwrap() = Some(MetaIndexDiskCache {
        abs_path: abs,
        mtime_ns: mt,
        file_len: len,
        metas: Arc::clone(&metas),
    });
    metas
}

fn load_disk_stat_cached(path: &Path) -> (i64, Arc<FxHashMap<String, DiskStatEntry>>) {
    let abs = resolve_abs_path(path);
    let Some((mt, len)) = file_stat_token(&abs) else {
        return (0, Arc::new(FxHashMap::default()));
    };
    {
        let g = DISK_STAT_CACHE.lock().unwrap();
        if let Some(ref c) = *g {
            if c.abs_path == abs && c.mtime_ns == mt && c.file_len == len {
                return (c.saved_unix_nano, Arc::clone(&c.stats));
            }
        }
    }
    let (saved_unix_nano, stats_map) = load_disk_stat_file(&abs);
    let stats = Arc::new(stats_map);
    *DISK_STAT_CACHE.lock().unwrap() = Some(DiskStatDiskCache {
        abs_path: abs,
        mtime_ns: mt,
        file_len: len,
        saved_unix_nano,
        stats: Arc::clone(&stats),
    });
    (saved_unix_nano, stats)
}

pub fn openCacheIndex(cache_dir: &str, _output_dir: &str) -> CacheIndex {
    let dir = Path::new(cache_dir);
    let loaded_metas = load_meta_index_cached(&dir.join(META_INDEX_FILE));
    let (saved_unix_nano, loaded_stats) = load_disk_stat_cached(&dir.join(DISK_STAT_FILE));
    CacheIndex {
        loaded_metas,
        loaded_stats,
        saved_unix_nano,
        mut_state: Mutex::new(CacheIndexMut {
            added_metas: FxHashMap::default(),
            added_stats: FxHashMap::default(),
            meta_dirty: false,
            stat_dirty: false,
        }),
    }
}

pub fn loadCacheMetaIndexed(idx: &CacheIndex, dir: &str, key: &str, mod_name: &str) -> BinBytes {
    if let Some(entry) = idx.loaded_metas.get(key) {
        if entry.mod_name == mod_name {
            return BinBytes {
                ok: true,
                data: entry.data.clone(),
            };
        }
    }
    let b = load_section(dir, key, mod_name, 0);
    if b.ok {
        let mut g = idx.mut_state.lock().unwrap();
        g.added_metas.insert(
            key.to_owned(),
            MetaIndexEntry {
                mod_name: mod_name.to_owned(),
                data: b.data.clone(),
            },
        );
        g.meta_dirty = true;
    }
    b
}

pub fn saveCacheFileIndexed(
    idx: &CacheIndex,
    dir: &str,
    key: &str,
    mod_name: &str,
    meta: &BinBytes,
    php: &BinBytes,
    impl_b: &BinBytes,
) -> bool {
    if !saveCacheFile(dir, key, mod_name, meta, php, impl_b) {
        return false;
    }
    if meta.ok {
        let mut g = idx.mut_state.lock().unwrap();
        g.added_metas.insert(
            key.to_owned(),
            MetaIndexEntry {
                mod_name: mod_name.to_owned(),
                data: meta.data.clone(),
            },
        );
        g.meta_dirty = true;
    }
    true
}

fn stat_not_racy(mtime_sec: i64, mtime_nsec: i32, saved_unix_nano: i64) -> bool {
    if saved_unix_nano <= 0 {
        return false;
    }
    if mtime_nsec == 0 {
        return mtime_sec < saved_unix_nano / 1_000_000_000;
    }
    let mtime_nano = mtime_sec
        .saturating_mul(1_000_000_000)
        .saturating_add(mtime_nsec as i64);
    mtime_nano < saved_unix_nano.saturating_sub(10_000_000)
}

fn stat_regular(p: &Path) -> Option<(i64, i64, i32, u32)> {
    let info = fs::symlink_metadata(p).ok()?;
    if !info.file_type().is_file() {
        return None;
    }
    Some((
        info.len() as i64,
        info.mtime(),
        info.mtime_nsec() as i32,
        info.mode() & 0o777,
    ))
}

pub fn fileMatchesSha256(path: &str, expected_hex: &str) -> bool {
    let Some(expected) = decode_hex32(expected_hex) else {
        return false;
    };
    let p = Path::new(path);
    if stat_regular(p).is_none() {
        return false;
    }
    fs::read(p)
        .map(|data| sha256_bytes(&data) == expected)
        .unwrap_or(false)
}

pub fn fileMatchesSha256Indexed(
    idx: &CacheIndex,
    output_dir: &str,
    rel_path: &str,
    expected_hex: &str,
) -> bool {
    let Some(expected) = decode_hex32(expected_hex) else {
        return false;
    };
    let full = Path::new(output_dir).join(rel_path);
    let Some((cur_size, cur_sec, cur_nsec, cur_mode)) = stat_regular(&full) else {
        return false;
    };
    if let Some(entry) = idx.loaded_stats.get(rel_path) {
        if entry.size == cur_size
            && entry.mtime_sec == cur_sec
            && entry.mtime_nsec == cur_nsec
            && entry.mode == cur_mode
            && entry.sha256 == expected
            && stat_not_racy(cur_sec, cur_nsec, idx.saved_unix_nano)
        {
            return true;
        }
    }
    let Ok(data) = fs::read(&full) else {
        return false;
    };
    let sum = sha256_bytes(&data);
    if sum != expected {
        return false;
    }
    let mut g = idx.mut_state.lock().unwrap();
    g.added_stats.insert(
        rel_path.to_owned(),
        DiskStatEntry {
            size: cur_size,
            mtime_sec: cur_sec,
            mtime_nsec: cur_nsec,
            mode: cur_mode,
            sha256: sum,
        },
    );
    g.stat_dirty = true;
    true
}

pub fn recordDiskStat(idx: &CacheIndex, output_dir: &str, rel_path: &str, sha256_hex: &str) {
    let Some(sum) = decode_hex32(sha256_hex) else {
        return;
    };
    let full = Path::new(output_dir).join(rel_path);
    let Some((size, mtime_sec, mtime_nsec, mode)) = stat_regular(&full) else {
        return;
    };
    let mut g = idx.mut_state.lock().unwrap();
    g.added_stats.insert(
        rel_path.to_owned(),
        DiskStatEntry {
            size,
            mtime_sec,
            mtime_nsec,
            mode,
            sha256: sum,
        },
    );
    g.stat_dirty = true;
}

pub fn flushCacheIndex(
    idx: &CacheIndex,
    cache_dir: &str,
    active_keys: &[String],
    active_rel_paths: &[String],
) {
    let (meta_dirty, stat_dirty, added_metas, added_stats) = {
        let g = idx.mut_state.lock().unwrap();
        (
            g.meta_dirty,
            g.stat_dirty,
            g.added_metas.clone(),
            g.added_stats.clone(),
        )
    };
    let dir = Path::new(cache_dir);
    let overwrote_loaded = added_metas
        .keys()
        .any(|k| idx.loaded_metas.contains_key(k));
    if meta_dirty
        && (idx.loaded_metas.is_empty()
            || overwrote_loaded
            || added_metas.len() >= 32
            || idx.loaded_metas.len() > active_keys.len() + 64)
    {
        let mut merged: Vec<(&str, &MetaIndexEntry)> = Vec::with_capacity(active_keys.len());
        let mut est = 16usize;
        let mut seen: HashSet<&str> = HashSet::with_capacity(active_keys.len());
        for key in active_keys {
            if key.len() != 64 || !seen.insert(key.as_str()) {
                continue;
            }
            if let Some(e) = added_metas.get(key).or_else(|| idx.loaded_metas.get(key)) {
                est += 64 + 10 + e.mod_name.len() + 10 + e.data.len();
                merged.push((key.as_str(), e));
            }
        }
        let mut buf = Vec::with_capacity(est);
        push_uvarint(&mut buf, merged.len() as u64);
        for (key, e) in &merged {
            buf.extend_from_slice(key.as_bytes());
            push_uvarint(&mut buf, e.mod_name.len() as u64);
            buf.extend_from_slice(e.mod_name.as_bytes());
            push_uvarint(&mut buf, e.data.len() as u64);
            buf.extend_from_slice(&e.data);
        }
        let meta_path = dir.join(META_INDEX_FILE);
        let ok = writeBinFileAtomic(
            &meta_path.to_string_lossy(),
            &BinBytes {
                ok: true,
                data: Arc::new(buf),
            },
        );
        let next_cache = if ok {
            let abs = resolve_abs_path(&meta_path);
            file_stat_token(&abs).map(|(mtime_ns, file_len)| {
                let mut map = FxHashMap::with_capacity_and_hasher(merged.len(), Default::default());
                for (key, e) in merged {
                    map.insert(
                        key.to_owned(),
                        MetaIndexEntry {
                            mod_name: e.mod_name.clone(),
                            data: Arc::clone(&e.data),
                        },
                    );
                }
                MetaIndexDiskCache {
                    abs_path: abs,
                    mtime_ns,
                    file_len,
                    metas: Arc::new(map),
                }
            })
        } else {
            None
        };
        *META_INDEX_CACHE.lock().unwrap() = next_cache;
    }

    if stat_dirty {
        let mut merged: Vec<(&str, &DiskStatEntry)> = Vec::with_capacity(active_rel_paths.len());
        let mut est = 24usize;
        let mut seen: HashSet<&str> = HashSet::with_capacity(active_rel_paths.len());
        for rel in active_rel_paths {
            if !seen.insert(rel.as_str()) {
                continue;
            }
            if let Some(e) = added_stats.get(rel).or_else(|| idx.loaded_stats.get(rel)) {
                est += 10 + rel.len() + 56;
                merged.push((rel.as_str(), e));
            }
        }
        let saved_nano = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos() as i64)
            .unwrap_or(0);
        let mut buf = Vec::with_capacity(est);
        buf.extend_from_slice(&(saved_nano as u64).to_le_bytes());
        push_uvarint(&mut buf, merged.len() as u64);
        for (rel, e) in &merged {
            push_uvarint(&mut buf, rel.len() as u64);
            buf.extend_from_slice(rel.as_bytes());
            buf.extend_from_slice(&(e.size as u64).to_le_bytes());
            buf.extend_from_slice(&(e.mtime_sec as u64).to_le_bytes());
            buf.extend_from_slice(&(e.mtime_nsec as u32).to_le_bytes());
            buf.extend_from_slice(&e.mode.to_le_bytes());
            buf.extend_from_slice(&e.sha256);
        }
        let stat_path = dir.join(DISK_STAT_FILE);
        let ok = writeBinFileAtomic(
            &stat_path.to_string_lossy(),
            &BinBytes {
                ok: true,
                data: Arc::new(buf),
            },
        );
        let next_cache = if ok {
            let abs = resolve_abs_path(&stat_path);
            file_stat_token(&abs).map(|(mtime_ns, file_len)| {
                let mut map = FxHashMap::with_capacity_and_hasher(merged.len(), Default::default());
                for (rel, e) in merged {
                    map.insert(rel.to_owned(), e.clone());
                }
                DiskStatDiskCache {
                    abs_path: abs,
                    mtime_ns,
                    file_len,
                    saved_unix_nano: saved_nano,
                    stats: Arc::new(map),
                }
            })
        } else {
            None
        };
        *DISK_STAT_CACHE.lock().unwrap() = next_cache;
    }
}

pub fn sha256Utf8(s: &str) -> String {
    hex::encode(sha256_bytes(s.as_bytes()))
}

pub fn sha256BinBytes(b: &BinBytes) -> String {
    if !b.ok {
        return String::new();
    }
    hex::encode(sha256_bytes(&b.data))
}

// ===========================================================================
// LiveState & single-flight ImplMemo
// ===========================================================================

pub struct LiveState {
    frozen: AtomicBool,
    impls: RwLock<FxHashMap<String, FxHashMap<String, String>>>,
    arities: RwLock<FxHashMap<String, FxHashMap<String, i64>>>,
    hits: RwLock<FxHashSet<String>>,
}

pub fn newLiveState() -> LiveState {
    LiveState {
        frozen: AtomicBool::new(false),
        impls: RwLock::new(FxHashMap::with_capacity_and_hasher(256, Default::default())),
        arities: RwLock::new(FxHashMap::with_capacity_and_hasher(256, Default::default())),
        hits: RwLock::new(FxHashSet::with_capacity_and_hasher(256, Default::default())),
    }
}

pub fn freezeLiveState(s: &LiveState) {
    s.frozen.store(true, Ordering::Release);
}

pub fn setOwnerImplHashes(s: &LiveState, owner: &str, names: &[String], hashes: &[String]) {
    let mut map = FxHashMap::with_capacity_and_hasher(names.len(), Default::default());
    for (n, h) in names.iter().zip(hashes.iter()) {
        map.insert(n.clone(), h.clone());
    }
    s.impls.write().unwrap().insert(owner.to_owned(), map);
}

pub fn lookupImplHash(s: &LiveState, owner: &str, name: &str) -> String {
    s.impls
        .read()
        .unwrap()
        .get(owner)
        .and_then(|m| m.get(name))
        .cloned()
        .unwrap_or_default()
}

pub fn setOwnerArities(s: &LiveState, owner: &str, names: &[String], arities: &[i64]) {
    let mut map = FxHashMap::with_capacity_and_hasher(names.len(), Default::default());
    for (n, &a) in names.iter().zip(arities.iter()) {
        map.insert(n.clone(), a);
    }
    s.arities.write().unwrap().insert(owner.to_owned(), map);
}

pub fn checkOwnerArity(
    s: &LiveState,
    owner: &str,
    name: &str,
    expected_ok: bool,
    expected_val: i64,
) -> bool {
    let guard = s.arities.read().unwrap();
    match guard.get(owner).and_then(|m| m.get(name)) {
        Some(&actual) => expected_ok && actual == expected_val,
        None => !expected_ok,
    }
}

pub fn recordHit(s: &LiveState, name: &str) {
    s.hits.write().unwrap().insert(name.to_owned());
}

pub fn wasHit(s: &LiveState, name: &str) -> bool {
    s.hits.read().unwrap().contains(name)
}

enum MemoState {
    Loading,
    Ready(Value),
    Exception(Arc<purust_core::PurustExceptionError>),
    Panicked(String),
}

struct MemoSlot {
    state: Mutex<MemoState>,
    cvar: Condvar,
}

pub struct ImplMemo {
    slots: Mutex<FxHashMap<String, Arc<MemoSlot>>>,
}

pub fn newImplMemo() -> ImplMemo {
    ImplMemo {
        slots: Mutex::new(FxHashMap::with_capacity_and_hasher(64, Default::default())),
    }
}

pub fn getOrLoadImpl(m: &ImplMemo, key: &str, loader: Func1<(), Value>) -> Value {
    let (slot, is_owner) = {
        let mut map = m.slots.lock().unwrap();
        if let Some(existing) = map.get(key) {
            (existing.clone(), false)
        } else {
            let s = Arc::new(MemoSlot {
                state: Mutex::new(MemoState::Loading),
                cvar: Condvar::new(),
            });
            map.insert(key.to_owned(), s.clone());
            (s, true)
        }
    };
    if !is_owner {
        let mut g = slot.state.lock().unwrap();
        loop {
            match &*g {
                MemoState::Loading => g = slot.cvar.wait(g).unwrap(),
                MemoState::Ready(v) => return v.clone(),
                MemoState::Exception(err) => {
                    let err = Arc::clone(err);
                    drop(g);
                    std::panic::resume_unwind(Box::new(err));
                }
                MemoState::Panicked(msg) => panic!("{msg}"),
            }
        }
    }
    let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _pure = purust_core::fast_exn::PureBoundaryGuard::enter();
        loader(()).call_effect_ref()
    }));
    match res {
        Ok(v) => {
            *slot.state.lock().unwrap() = MemoState::Ready(v.clone());
            slot.cvar.notify_all();
            v
        }
        Err(payload) => {
            m.slots.lock().unwrap().remove(key);
            if let Some(err) = payload.downcast_ref::<Arc<purust_core::PurustExceptionError>>() {
                *slot.state.lock().unwrap() = MemoState::Exception(Arc::clone(err));
                slot.cvar.notify_all();
                std::panic::resume_unwind(payload);
            }
            let msg = if let Some(s) = payload.downcast_ref::<&str>() {
                (*s).to_owned()
            } else if let Some(s) = payload.downcast_ref::<String>() {
                s.clone()
            } else {
                "getOrLoadImpl loader panicked".to_owned()
            };
            *slot.state.lock().unwrap() = MemoState::Panicked(msg);
            slot.cvar.notify_all();
            std::panic::resume_unwind(payload);
        }
    }
}
