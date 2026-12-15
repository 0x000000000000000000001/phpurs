use purust_core::{Func1, Value};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::UNIX_EPOCH;

pub struct ReadResult {
    pub error: String,
    pub ok: bool,
    pub value: String,
}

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

pub struct WriteOutputItem {
    pub json: String,
    pub modName: String,
}

pub struct WriteFileItem {
    pub content: String,
    pub path: String,
}

pub struct StatItem {
    pub exists: bool,
    pub mtimeNs: String,
    pub path: String,
    pub size: i64,
}

pub struct FastSpagoResult {
    pub censorWarnings: Vec<String>,
    pub files: Vec<String>,
    pub ok: bool,
    pub packageDirs: Vec<String>,
}

pub struct MuLock {
    mu: Mutex<()>,
}

fn parallel_for<F: Fn(usize) + Sync>(n: usize, seq_threshold: usize, f: F) {
    if n == 0 {
        return;
    }
    if n <= seq_threshold {
        for i in 0..n {
            f(i);
        }
        return;
    }
    let workers = (std::thread::available_parallelism()
        .map(|p| p.get())
        .unwrap_or(1)
        * 2)
        .min(32)
        .min(n);
    let next = AtomicUsize::new(0);
    std::thread::scope(|s| {
        for _ in 0..workers {
            let next_ref = &next;
            let f_ref = &f;
            s.spawn(move || loop {
                let i = next_ref.fetch_add(1, Ordering::Relaxed);
                if i >= n {
                    return;
                }
                f_ref(i);
            });
        }
    });
}

pub fn readTextFile(path: &str) -> ReadResult {
    match std::fs::read_to_string(path) {
        Ok(value) => ReadResult { ok: true, value, error: String::new() },
        Err(e) => ReadResult { ok: false, value: String::new(), error: e.to_string() },
    }
}

pub fn readTextFilesPar(paths: &[String]) -> Vec<ReadFileItem> {
    let n = paths.len();
    if n == 0 {
        return Vec::new();
    }
    let out: Vec<Mutex<Option<ReadFileItem>>> = (0..n).map(|_| Mutex::new(None)).collect();
    parallel_for(n, 4, |i| {
        let p = &paths[i];
        let item = match std::fs::read_to_string(p) {
            Ok(value) => ReadFileItem { path: p.clone(), ok: true, value, error: String::new() },
            Err(e) => ReadFileItem { path: p.clone(), ok: false, value: String::new(), error: e.to_string() },
        };
        *out[i].lock().unwrap() = Some(item);
    });
    out.into_iter().map(|s| s.into_inner().unwrap().unwrap()).collect()
}

pub fn writeTextFile(path: &str, content: &str) -> WriteResult {
    match std::fs::write(path, content) {
        Ok(()) => WriteResult { ok: true, error: String::new() },
        Err(e) => WriteResult { ok: false, error: e.to_string() },
    }
}

pub fn statFilesPar(paths: &[String]) -> Vec<StatItem> {
    let n = paths.len();
    if n == 0 {
        return Vec::new();
    }
    let out: Vec<Mutex<Option<StatItem>>> = (0..n).map(|_| Mutex::new(None)).collect();
    parallel_for(n, 8, |i| {
        let p = &paths[i];
        let item = match std::fs::metadata(p) {
            Ok(info) => {
                let mtime_ns = info
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos().to_string())
                    .unwrap_or_default();
                StatItem {
                    path: p.clone(),
                    exists: true,
                    mtimeNs: mtime_ns,
                    size: info.len() as i64,
                }
            }
            Err(_) => StatItem {
                path: p.clone(),
                exists: false,
                mtimeNs: String::new(),
                size: 0,
            },
        };
        *out[i].lock().unwrap() = Some(item);
    });
    out.into_iter().map(|s| s.into_inner().unwrap().unwrap()).collect()
}

pub fn writeFilesPar(items: &[WriteFileItem]) -> WriteResult {
    let n = items.len();
    if n == 0 {
        return WriteResult { ok: true, error: String::new() };
    }
    let mut dirs = HashSet::new();
    for it in items {
        if let Some(d) = Path::new(&it.path).parent() {
            if dirs.insert(d.to_path_buf()) {
                if let Err(e) = std::fs::create_dir_all(d) {
                    return WriteResult {
                        ok: false,
                        error: format!("mu: failed to create {}: {e}", d.display()),
                    };
                }
            }
        }
    }
    let errs: Vec<Mutex<Option<String>>> = (0..n).map(|_| Mutex::new(None)).collect();
    parallel_for(n, 4, |i| {
        let it = &items[i];
        if let Err(e) = std::fs::write(&it.path, &it.content) {
            *errs[i].lock().unwrap() = Some(format!("mu: failed to write {}: {e}", it.path));
        }
    });
    for e in errs {
        if let Some(msg) = e.into_inner().unwrap() {
            return WriteResult { ok: false, error: msg };
        }
    }
    WriteResult { ok: true, error: String::new() }
}

pub fn writeOutputsPar(
    output_dir: &str,
    compact_stderr: bool,
    items: &[WriteOutputItem],
) -> WriteResult {
    let n = items.len();
    if n == 0 {
        return WriteResult { ok: true, error: String::new() };
    }
    if let Err(e) = std::fs::create_dir_all(output_dir) {
        return WriteResult {
            ok: false,
            error: format!("mu: failed to create {output_dir}: {e}"),
        };
    }
    let errs: Vec<Mutex<Option<String>>> = (0..n).map(|_| Mutex::new(None)).collect();
    parallel_for(n, 1, |i| {
        let it = &items[i];
        let mod_dir = format!("{output_dir}/{}", it.modName);
        if let Err(e) = std::fs::create_dir_all(&mod_dir) {
            *errs[i].lock().unwrap() = Some(format!("mu: failed to create {mod_dir}: {e}"));
            return;
        }
        let out_path = format!("{mod_dir}/corefn.json");
        if let Err(e) = std::fs::write(&out_path, &it.json) {
            *errs[i].lock().unwrap() = Some(format!("mu: failed to write {out_path}: {e}"));
        }
    });
    for e in errs {
        if let Some(msg) = e.into_inner().unwrap() {
            return WriteResult { ok: false, error: msg };
        }
    }
    let names: Vec<String> = items.iter().map(|it| it.modName.clone()).collect();
    printCompiledSummary(output_dir, compact_stderr, &names);
    WriteResult { ok: true, error: String::new() }
}

pub fn mkdirAll(path: &str) -> WriteResult {
    match std::fs::create_dir_all(path) {
        Ok(()) => WriteResult { ok: true, error: String::new() },
        Err(e) => WriteResult { ok: false, error: e.to_string() },
    }
}

pub fn fileExists(path: &str) -> bool {
    std::fs::metadata(path).is_ok()
}

pub fn hasCorefnOutput(output_dir: &str) -> bool {
    if Path::new(output_dir).join(".mu-cache").exists() {
        return false;
    }
    let Ok(rd) = std::fs::read_dir(output_dir) else { return false; };
    for ent in rd.filter_map(Result::ok) {
        if !ent.file_type().map(|t| t.is_dir()).unwrap_or(false) {
            continue;
        }
        if ent.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let p = ent.path().join("corefn.json");
        if let Ok(data) = std::fs::read(&p) {
            if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&data) {
                if v.get("dataDecls").is_some_and(|x| x.is_array())
                    || v.get("classDecls").is_some_and(|x| x.is_array())
                    || v.get("typeTable").is_some_and(|x| x.is_array())
                {
                    return true;
                }
            }
        }
    }
    false
}

pub fn printLine(message: &str) {
    println!("{message}");
}

pub fn printErrLine(message: &str) {
    eprintln!("{message}");
}

pub fn printCompiledSummary(output_dir: &str, compact_stderr: bool, mod_names: &[String]) {
    let n = mod_names.len();
    if n == 0 {
        return;
    }
    if compact_stderr {
        let mut out = std::io::BufWriter::new(std::io::stderr().lock());
        for (i, m) in mod_names.iter().enumerate() {
            let _ = writeln!(out, "[{} of {}] Compiling {}", i + 1, n, m);
        }
        let _ = out.flush();
    } else {
        let mut out = std::io::BufWriter::new(std::io::stdout().lock());
        for m in mod_names {
            let _ = writeln!(out, "mu: compiled {} -> {}/{}/corefn.json", m, output_dir, m);
        }
        let _ = out.flush();
    }
}

struct AsyncWriter {
    tx: Option<mpsc::SyncSender<(String, String)>>,
    handles: Vec<std::thread::JoinHandle<()>>,
    err: Arc<Mutex<Option<String>>>,
}

static ASYNC_WRITER: Mutex<Option<(String, AsyncWriter)>> = Mutex::new(None);

fn write_output_sync(output_dir: &str, mod_name: &str, json_str: &str) -> String {
    let mod_dir = format!("{output_dir}/{mod_name}");
    if let Err(e) = std::fs::create_dir(&mod_dir) {
        if e.kind() != std::io::ErrorKind::AlreadyExists {
            if let Err(e2) = std::fs::create_dir_all(&mod_dir) {
                return format!("mu: failed to create {mod_dir}: {e2}");
            }
        }
    }
    let out_path = format!("{mod_dir}/corefn.json");
    match std::fs::write(&out_path, json_str) {
        Ok(()) => String::new(),
        Err(e) => format!("mu: failed to write {out_path}: {e}"),
    }
}

fn close_writer(mut w: AsyncWriter) -> Option<String> {
    drop(w.tx.take());
    for h in w.handles.drain(..) {
        let _ = h.join();
    }
    w.err.lock().unwrap().clone()
}

pub fn startAsyncOutputWriter(output_dir: &str) -> i64 {
    if let Some((_, prev)) = ASYNC_WRITER.lock().unwrap().take() {
        let _ = close_writer(prev);
    }
    let err_slot = Arc::new(Mutex::new(None));
    if let Err(e) = std::fs::create_dir_all(output_dir) {
        *err_slot.lock().unwrap() = Some(format!("mu: failed to create {output_dir}: {e}"));
    }
    let (tx, rx) = mpsc::sync_channel::<(String, String)>(256);
    let rx = Arc::new(Mutex::new(rx));
    let mut handles = Vec::with_capacity(8);
    for _ in 0..8 {
        let rx_c = rx.clone();
        let dir_c = output_dir.to_owned();
        let err_c = err_slot.clone();
        handles.push(std::thread::spawn(move || loop {
            let job = { rx_c.lock().unwrap().recv() };
            let Ok((m, j)) = job else { return; };
            let e = write_output_sync(&dir_c, &m, &j);
            if !e.is_empty() {
                let mut g = err_c.lock().unwrap();
                if g.is_none() {
                    *g = Some(e);
                }
            }
        }));
    }
    *ASYNC_WRITER.lock().unwrap() = Some((
        output_dir.to_owned(),
        AsyncWriter {
            tx: Some(tx),
            handles,
            err: err_slot,
        },
    ));
    1
}

pub fn enqueueOutputFile(_h: i64, mod_name: &str, json_str: &str) -> String {
    let tx_and_dir = {
        let g = ASYNC_WRITER.lock().unwrap();
        g.as_ref().map(|(d, w)| (d.clone(), w.tx.clone()))
    };
    if let Some((dir, Some(tx))) = tx_and_dir {
        if tx.send((mod_name.to_owned(), json_str.to_owned())).is_ok() {
            return String::new();
        }
        return write_output_sync(&dir, mod_name, json_str);
    }
    String::new()
}

pub fn flushAsyncOutputWriter(_x: Value) -> WriteResult {
    let prev = ASYNC_WRITER.lock().unwrap().take();
    if let Some((_, w)) = prev {
        if let Some(err) = close_writer(w) {
            return WriteResult { ok: false, error: err };
        }
    }
    WriteResult { ok: true, error: String::new() }
}

fn match_wildcard(pat: &str, text: &str) -> bool {
    glob::Pattern::new(pat)
        .map(|p| p.matches(text))
        .unwrap_or(false)
}

fn expand_double_star(pat: &str, idx: usize, add: &mut impl FnMut(String)) {
    let raw_prefix = &pat[..idx];
    let prefix = raw_prefix.trim_end_matches('/');
    let prefix = if prefix.is_empty() {
        if raw_prefix.starts_with('/') { "/" } else { "." }
    } else {
        prefix
    };
    let suffix = pat[idx + 2..].trim_start_matches('/');
    let has_slash = suffix.contains('/');
    let Ok(real_root) = std::fs::canonicalize(prefix) else { return; };
    let mut visited = HashSet::new();
    visited.insert(real_root);
    let mut matched = Vec::new();
    fn walk(
        root: &Path,
        dir: &Path,
        suffix: &str,
        has_slash: bool,
        visited: &mut HashSet<PathBuf>,
        matched: &mut Vec<String>,
    ) {
        let Ok(rd) = std::fs::read_dir(dir) else { return; };
        for ent in rd.filter_map(Result::ok) {
            let full = ent.path();
            let Ok(ft) = ent.file_type() else { continue; };
            if ft.is_dir() {
                walk(root, &full, suffix, has_slash, visited, matched);
                continue;
            }
            if ft.is_symlink() {
                let Ok(meta) = std::fs::metadata(&full) else { continue; };
                if meta.is_dir() {
                    if let Ok(real_dir) = std::fs::canonicalize(&full) {
                        if visited.insert(real_dir) {
                            walk(root, &full, suffix, has_slash, visited, matched);
                        }
                    }
                    continue;
                }
                if !meta.is_file() {
                    continue;
                }
            }
            let rel = full.strip_prefix(root).unwrap_or(&full);
            let rel_s = rel.to_string_lossy().replace('\\', "/");
            let base = ent.file_name().to_string_lossy().into_owned();
            let ok = if suffix.is_empty() {
                true
            } else if !has_slash {
                match_wildcard(suffix, &base)
            } else if match_wildcard(suffix, &rel_s) {
                true
            } else {
                rel_s.match_indices('/').any(|(i, _)| match_wildcard(suffix, &rel_s[i + 1..]))
            };
            if ok {
                matched.push(full.to_string_lossy().into_owned());
            }
        }
    }
    walk(Path::new(prefix), Path::new(prefix), suffix, has_slash, &mut visited, &mut matched);
    matched.sort();
    for m in matched {
        add(m);
    }
}

pub fn expandGlobs(patterns: &[String]) -> Vec<String> {
    let mut seen = HashSet::with_capacity(patterns.len() * 4);
    let mut out = Vec::with_capacity(patterns.len() * 4);
    let mut add = |p: String| {
        if seen.insert(p.clone()) {
            out.push(p);
        }
    };
    for pat in patterns {
        if !pat.contains(['*', '?', '[']) {
            add(pat.clone());
            continue;
        }
        if let Some(idx) = pat.find("**") {
            expand_double_star(pat, idx, &mut add);
            continue;
        }
        if let Ok(paths) = glob::glob(pat) {
            let mut ms: Vec<String> = paths
                .filter_map(Result::ok)
                .map(|p| p.to_string_lossy().into_owned())
                .collect();
            ms.sort();
            for m in ms {
                add(m);
            }
        }
    }
    out
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FastSpagoDisk {
    schema: i64,
    scope_key: String,
    include_tests: bool,
    package_name: String,
    yaml_stamp: String,
    lock_stamp: String,
    package_dirs: Vec<String>,
    censor_warnings: Vec<String>,
    files: Vec<String>,
}

fn file_stamp_token(p: &str) -> String {
    match std::fs::metadata(p) {
        Ok(m) if m.is_file() => {
            let mt = m
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            format!("{}:{}", m.len(), mt)
        }
        _ => String::new(),
    }
}

pub fn tryFastSpagoScope(
    cache_path: &str,
    scope_path: &str,
    scope_key: &str,
    spago_yaml: &str,
    spago_lock: &str,
    include_tests: bool,
    pkg_name: &str,
) -> FastSpagoResult {
    let empty = FastSpagoResult {
        censorWarnings: Vec::new(),
        files: Vec::new(),
        ok: false,
        packageDirs: Vec::new(),
    };
    if scope_key.is_empty() {
        return empty;
    }
    if std::fs::read_to_string(scope_path).ok().as_deref() != Some(scope_key) {
        return empty;
    }
    let Ok(raw) = std::fs::read(cache_path) else { return empty; };
    let Ok(disk) = serde_json::from_slice::<FastSpagoDisk>(&raw) else { return empty; };
    if disk.schema != 1
        || disk.scope_key != scope_key
        || disk.include_tests != include_tests
        || disk.package_name != pkg_name
        || disk.files.is_empty()
    {
        return empty;
    }
    let y = file_stamp_token(spago_yaml);
    let l = file_stamp_token(spago_lock);
    if y.is_empty() || l.is_empty() || y != disk.yaml_stamp || l != disk.lock_stamp {
        return empty;
    }
    FastSpagoResult {
        censorWarnings: disk.censor_warnings,
        files: disk.files,
        ok: true,
        packageDirs: disk.package_dirs,
    }
}

pub fn saveFastSpagoScope(
    cache_path: &str,
    scope_key: &str,
    spago_yaml: &str,
    spago_lock: &str,
    include_tests: bool,
    pkg_name: &str,
    package_dirs: Vec<String>,
    censor_warnings: Vec<String>,
    files: Vec<String>,
) -> WriteResult {
    if scope_key.is_empty() || files.is_empty() {
        return WriteResult { ok: true, error: String::new() };
    }
    let y = file_stamp_token(spago_yaml);
    let l = file_stamp_token(spago_lock);
    if y.is_empty() || l.is_empty() {
        return WriteResult { ok: true, error: String::new() };
    }
    let disk = FastSpagoDisk {
        schema: 1,
        scope_key: scope_key.to_owned(),
        include_tests,
        package_name: pkg_name.to_owned(),
        yaml_stamp: y,
        lock_stamp: l,
        package_dirs,
        censor_warnings,
        files,
    };
    let raw = match serde_json::to_vec(&disk) {
        Ok(b) => b,
        Err(e) => return WriteResult { ok: false, error: e.to_string() },
    };
    if let Some(d) = Path::new(cache_path).parent() {
        let _ = std::fs::create_dir_all(d);
    }
    match std::fs::write(cache_path, raw) {
        Ok(()) => WriteResult { ok: true, error: String::new() },
        Err(e) => WriteResult { ok: false, error: e.to_string() },
    }
}

pub fn newMuLock() -> MuLock {
    MuLock { mu: Mutex::new(()) }
}

pub fn withMuLockImpl(l: &MuLock, action: Func1<(), Value>) -> Value {
    let _g = l.mu.lock().unwrap();
    action(()).call_effect_ref()
}
