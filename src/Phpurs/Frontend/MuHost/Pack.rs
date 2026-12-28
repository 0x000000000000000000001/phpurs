use rustc_hash::FxHashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::UNIX_EPOCH;

pub struct ReadFileItem {
    pub error: String,
    pub ok: bool,
    pub path: String,
    pub value: String,
}

pub struct WriteResult {
    pub error: String,
    pub ok: bool,
}

pub struct WriteFileItem {
    pub content: String,
    pub path: String,
}

struct PackCache {
    abs_path: PathBuf,
    mtime_ns: u128,
    file_len: u64,
    bytes: Vec<u8>,
    index: Option<FxHashMap<String, (usize, usize)>>,
}

static PACK_CACHE: Mutex<PackCache> = Mutex::new(PackCache {
    abs_path: PathBuf::new(),
    mtime_ns: 0,
    file_len: 0,
    bytes: Vec::new(),
    index: None,
});

fn resolve_abs_path(p: &str) -> PathBuf {
    let path = Path::new(p);
    if path.is_absolute() {
        path.to_path_buf()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(path)
    } else {
        path.to_path_buf()
    }
}

fn stat_token(p: &Path) -> Option<(u128, u64)> {
    let meta = std::fs::metadata(p).ok()?;
    let mt = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    Some((mt, meta.len()))
}

fn invalidate(c: &mut PackCache) {
    c.abs_path.clear();
    c.mtime_ns = 0;
    c.file_len = 0;
    c.bytes.clear();
    c.index = None;
}

fn load_locked(c: &mut PackCache, pack_path: &str) {
    let abs = resolve_abs_path(pack_path);
    let Some((mt, len)) = stat_token(&abs) else {
        c.abs_path = abs;
        c.mtime_ns = 0;
        c.file_len = 0;
        c.bytes.clear();
        c.index = Some(FxHashMap::default());
        return;
    };
    if c.abs_path == abs && c.mtime_ns == mt && c.file_len == len && c.index.is_some() {
        return;
    }
    let Ok(data) = std::fs::read(&abs) else {
        c.abs_path = abs;
        c.mtime_ns = 0;
        c.file_len = 0;
        c.bytes.clear();
        c.index = Some(FxHashMap::default());
        return;
    };
    let mut idx = FxHashMap::with_capacity_and_hasher(512, Default::default());
    let mut pos = 0usize;
    let n = data.len();
    while pos + 8 <= n {
        let k_len = u32::from_be_bytes(data[pos..pos + 4].try_into().unwrap()) as usize;
        let v_len = u32::from_be_bytes(data[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        let rem = n - pos;
        if k_len > rem || v_len > rem - k_len {
            break;
        }
        let k_end = pos + k_len;
        let v_end = k_end + v_len;
        let key = String::from_utf8_lossy(&data[pos..k_end]).into_owned();
        idx.insert(key, (k_end, v_end));
        pos = v_end;
    }
    c.abs_path = abs;
    c.mtime_ns = mt;
    c.file_len = len;
    c.bytes = data;
    c.index = Some(idx);
}

fn push_frame(buf: &mut Vec<u8>, k_prefix: &str, k_suffix: &str, val: &str) {
    let k_len = (k_prefix.len() + k_suffix.len()) as u32;
    let v_len = val.len() as u32;
    buf.extend_from_slice(&k_len.to_be_bytes());
    buf.extend_from_slice(&v_len.to_be_bytes());
    buf.extend_from_slice(k_prefix.as_bytes());
    buf.extend_from_slice(k_suffix.as_bytes());
    buf.extend_from_slice(val.as_bytes());
}

pub fn packExistingKeys(pack_path: &str) -> Vec<String> {
    let mut c = PACK_CACHE.lock().unwrap();
    load_locked(&mut c, pack_path);
    c.index.as_ref().unwrap().keys().cloned().collect()
}

pub fn readPackEntries(pack_path: &str, keys: &[String]) -> Vec<ReadFileItem> {
    let mut c = PACK_CACHE.lock().unwrap();
    load_locked(&mut c, pack_path);
    let idx = c.index.as_ref().unwrap();
    keys.iter()
        .map(|k| match idx.get(k) {
            Some(&(s, e)) => ReadFileItem {
                path: k.clone(),
                ok: true,
                value: String::from_utf8_lossy(&c.bytes[s..e]).into_owned(),
                error: String::new(),
            },
            None => ReadFileItem {
                path: k.clone(),
                ok: false,
                value: String::new(),
                error: format!("missing pack entry: {k}"),
            },
        })
        .collect()
}

pub fn writePackEntries(pack_path: &str, reset: bool, items: &[WriteFileItem]) -> WriteResult {
    let mut c = PACK_CACHE.lock().unwrap();
    if items.is_empty() && !reset {
        return WriteResult { ok: true, error: String::new() };
    }
    let abs = resolve_abs_path(pack_path);
    if let Some(d) = Path::new(pack_path).parent() {
        if let Err(e) = std::fs::create_dir_all(d) {
            invalidate(&mut c);
            return WriteResult {
                ok: false,
                error: format!("mu: failed to create {}: {e}", d.display()),
            };
        }
    }
    let total: usize = items.iter().map(|it| 8 + it.path.len() + it.content.len()).sum();
    let mut buf = Vec::with_capacity(total);
    for it in items {
        push_frame(&mut buf, &it.path, "", &it.content);
    }
    if reset {
        invalidate(&mut c);
        return match std::fs::write(pack_path, &buf) {
            Ok(()) => WriteResult { ok: true, error: String::new() },
            Err(e) => WriteResult { ok: false, error: format!("mu: failed to write {pack_path}: {e}") },
        };
    }
    let res = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(pack_path)
        .and_then(|mut f| f.write_all(&buf));
    match res {
        Ok(()) => {
            if c.abs_path == abs && c.index.is_some() {
                let cache = &mut *c;
                let mut pos = cache.bytes.len();
                cache.bytes.extend_from_slice(&buf);
                let n = cache.bytes.len();
                let idx = cache.index.as_mut().unwrap();
                while pos + 8 <= n {
                    let k_len = u32::from_be_bytes(cache.bytes[pos..pos + 4].try_into().unwrap()) as usize;
                    let v_len = u32::from_be_bytes(cache.bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
                    pos += 8;
                    let rem = n - pos;
                    if k_len > rem || v_len > rem - k_len {
                        break;
                    }
                    let k_end = pos + k_len;
                    let v_end = k_end + v_len;
                    let key = String::from_utf8_lossy(&cache.bytes[pos..k_end]).into_owned();
                    idx.insert(key, (k_end, v_end));
                    pos = v_end;
                }
                if let Some((mt, len)) = stat_token(&abs) {
                    if len as usize == cache.bytes.len() {
                        cache.mtime_ns = mt;
                        cache.file_len = len;
                    } else {
                        invalidate(cache);
                    }
                } else {
                    invalidate(cache);
                }
            } else {
                invalidate(&mut c);
            }
            WriteResult { ok: true, error: String::new() }
        }
        Err(e) => {
            invalidate(&mut c);
            WriteResult { ok: false, error: format!("mu: failed to append {pack_path}: {e}") }
        }
    }
}

pub fn writeColdCache(
    pack_path: &str,
    manifest_path: &str,
    mod_keys: &[String],
    iface_strs: &[String],
    insts_strs: &[String],
    manifest_entries: &[String],
) -> WriteResult {
    let n = mod_keys.len();
    if iface_strs.len() != n || insts_strs.len() != n {
        return WriteResult { ok: false, error: "mu: WriteColdCache length mismatch".to_owned() };
    }
    if let Some(d) = Path::new(pack_path).parent() {
        if let Err(e) = std::fs::create_dir_all(d) {
            return WriteResult { ok: false, error: format!("mu: failed to create {}: {e}", d.display()) };
        }
    }
    if let Some(d) = Path::new(manifest_path).parent() {
        if let Err(e) = std::fs::create_dir_all(d) {
            return WriteResult { ok: false, error: format!("mu: failed to create {}: {e}", d.display()) };
        }
    }
    let mut pack_err = String::new();
    let mut man_err = String::new();
    std::thread::scope(|s| {
        let pe = &mut pack_err;
        let me = &mut man_err;
        s.spawn(move || {
            let mut total = 0usize;
            for i in 0..n {
                let k_len = mod_keys[i].len() + 6;
                total += 8 + k_len + iface_strs[i].len();
                if !insts_strs[i].is_empty() {
                    total += 8 + k_len + insts_strs[i].len();
                }
            }
            let mut buf = Vec::with_capacity(total);
            for i in 0..n {
                push_frame(&mut buf, &mod_keys[i], ".iface", &iface_strs[i]);
                if !insts_strs[i].is_empty() {
                    push_frame(&mut buf, &mod_keys[i], ".insts", &insts_strs[i]);
                }
            }
            let mut c = PACK_CACHE.lock().unwrap();
            invalidate(&mut c);
            if let Err(e) = std::fs::write(pack_path, &buf) {
                *pe = format!("mu: failed to write {pack_path}: {e}");
            }
        });
        s.spawn(move || {
            let mut sb = String::with_capacity(32 + manifest_entries.len() * 256);
            sb.push_str("mu-externs-v3\n");
            sb.push_str(&manifest_entries.len().to_string());
            for e in manifest_entries {
                sb.push('\n');
                sb.push_str(e);
            }
            if let Err(e) = std::fs::write(manifest_path, &sb) {
                *me = format!("mu: failed to write {manifest_path}: {e}");
            }
        });
    });
    if !pack_err.is_empty() {
        return WriteResult { ok: false, error: pack_err };
    }
    if !man_err.is_empty() {
        return WriteResult { ok: false, error: man_err };
    }
    WriteResult { ok: true, error: String::new() }
}
