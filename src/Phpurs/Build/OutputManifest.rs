use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

const MANIFEST_NAME: &str = ".phpurs-outputs.json";
static TMP_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Serialize, Deserialize)]
struct ManifestEntry {
    path: String,
    family: String,
    sha256: String,
}

#[derive(Serialize, Deserialize)]
struct ManifestFile {
    version: i64,
    files: Vec<ManifestEntry>,
}

pub struct OutputTracker {
    entries: Mutex<HashMap<String, ManifestEntry>>,
}

pub struct EmissionFlags {
    pub emitModules: bool,
    pub emitBundle: bool,
}

fn sha_hex(b: &[u8]) -> String {
    hex::encode(Sha256::digest(b))
}

fn valid_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}

fn valid_entry(e: &ManifestEntry) -> bool {
    if (e.family != "modules" && e.family != "bundles") || !valid_hex64(&e.sha256) {
        return false;
    }
    if e.path == "bundle.php" {
        return e.family == "bundles";
    }
    if e.path == "runtime.php" {
        return e.family == "modules";
    }
    let parts: Vec<&str> = e.path.split('/').collect();
    if parts.len() != 2
        || parts[0].is_empty()
        || parts[0] == "."
        || parts[0] == ".."
        || parts[0].contains(['\\', ':', '\0'])
    {
        return false;
    }
    if e.family == "modules" {
        parts[1] == "index.php" || parts[1] == "main.mod.php"
    } else {
        parts[1] == "main.bundle.php"
    }
}

pub fn newOutputTracker() -> OutputTracker {
    OutputTracker {
        entries: Mutex::new(HashMap::new()),
    }
}

pub fn rememberOutput(tracker: &OutputTracker, bundle: bool, relative: &str, contents: &str) {
    rememberOutputHash(tracker, bundle, relative, &sha_hex(contents.as_bytes()));
}

pub fn rememberOutputHash(tracker: &OutputTracker, bundle: bool, relative: &str, sha256_hex: &str) {
    let entry = ManifestEntry {
        path: relative.to_owned(),
        family: if bundle { "bundles" } else { "modules" }.to_owned(),
        sha256: sha256_hex.to_owned(),
    };
    if valid_entry(&entry) {
        tracker.entries.lock().unwrap().insert(relative.to_owned(), entry);
    }
}

fn remove_unchanged(root: &Path, entry: &ManifestEntry) {
    let target = root.join(&entry.path);
    if let Some(parent) = target.parent() {
        if parent != root {
            match std::fs::symlink_metadata(parent) {
                Ok(m) if m.is_dir() => {}
                Ok(_) => return,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
                Err(e) => panic!("{e}"),
            }
        }
    }
    match std::fs::symlink_metadata(&target) {
        Ok(m) if m.is_file() => {}
        Ok(_) => return,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
        Err(e) => panic!("{e}"),
    }
    if let Ok(data) = std::fs::read(&target) {
        if sha_hex(&data) == entry.sha256 {
            let _ = std::fs::remove_file(&target);
        }
    }
}

pub fn finalizeOutputs(
    tracker: &OutputTracker,
    output_dir: &str,
    emission: EmissionFlags,
    complete: bool,
) {
    let root = std::fs::canonicalize(output_dir).expect("canonicalize outputDir");
    let file = root.join(MANIFEST_NAME);
    let prev_bytes = std::fs::read(&file).ok();
    let prev_entries: Vec<ManifestEntry> = prev_bytes
        .as_deref()
        .and_then(|raw| serde_json::from_slice::<ManifestFile>(raw).ok())
        .filter(|m| m.version == 1)
        .and_then(|m| {
            let mut seen = HashSet::with_capacity(m.files.len());
            for e in &m.files {
                if !valid_entry(e) || !seen.insert(e.path.clone()) {
                    return None;
                }
            }
            Some(m.files)
        })
        .unwrap_or_default();

    let mut next: HashMap<String, ManifestEntry> = tracker.entries.lock().unwrap().clone();
    for entry in prev_entries {
        if next.contains_key(&entry.path) {
            continue;
        }
        let active = if entry.family == "bundles" {
            emission.emitBundle
        } else {
            emission.emitModules
        };
        if !complete || !active {
            next.insert(entry.path.clone(), entry);
        } else {
            remove_unchanged(&root, &entry);
        }
    }
    let mut files: Vec<ManifestEntry> = next.into_values().collect();
    files.sort_by(|a, b| a.path.cmp(&b.path));
    let mut payload = serde_json::to_vec_pretty(&ManifestFile { version: 1, files })
        .expect("encode manifest");
    payload.push(b'\n');
    if prev_bytes.as_deref() == Some(payload.as_slice()) {
        return;
    }
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = file.with_extension(format!("json.{}.{}.tmp", std::process::id(), seq));
    std::fs::write(&tmp, &payload).expect("write manifest tmp");
    std::fs::rename(&tmp, &file).expect("rename manifest");
}
