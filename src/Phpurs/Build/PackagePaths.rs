use std::collections::HashSet;
use std::path::{Path, PathBuf};

pub struct PackagePathsInput {
    pub ffiDir: Option<String>,
    pub modulePaths: Vec<String>,
}

pub struct PackagePathsResult {
    pub composerRoots: Vec<String>,
    pub ffiRoots: Vec<String>,
}

fn is_dir(p: &Path) -> bool {
    std::fs::metadata(p).map(|m| m.is_dir()).unwrap_or(false)
}

fn clean_path(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in p.components() {
        match comp {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

fn abs_or_clean(p: &Path) -> String {
    let full = if p.is_absolute() {
        clean_path(p)
    } else if let Ok(cwd) = std::env::current_dir() {
        clean_path(&cwd.join(p))
    } else {
        clean_path(p)
    };
    full.to_string_lossy().into_owned()
}

fn scan_spago_root(spago_dir: &Path, is_dot_spago: bool, out: &mut Vec<String>) {
    if !is_dir(spago_dir) {
        return;
    }
    let Ok(rd) = std::fs::read_dir(spago_dir) else { return; };
    let mut entries: Vec<_> = rd.filter_map(Result::ok).collect();
    entries.sort_by_key(|e| e.file_name());
    for ent in entries {
        let pkg_dir = ent.path();
        if !is_dir(&pkg_dir) {
            continue;
        }
        let name = ent.file_name();
        if is_dot_spago && name == "p" {
            if let Ok(sub_rd) = std::fs::read_dir(&pkg_dir) {
                let mut subs: Vec<_> = sub_rd.filter_map(Result::ok).collect();
                subs.sort_by_key(|e| e.file_name());
                for sub in subs {
                    let p = sub.path();
                    if is_dir(&p) {
                        out.push(p.to_string_lossy().into_owned());
                    }
                }
            }
            continue;
        }
        let mut has_version = false;
        if let Ok(sub_rd) = std::fs::read_dir(&pkg_dir) {
            let mut subs: Vec<_> = sub_rd.filter_map(Result::ok).collect();
            subs.sort_by_key(|e| e.file_name());
            for sub in subs {
                if sub.file_name().to_string_lossy().starts_with('v') && is_dir(&sub.path()) {
                    out.push(sub.path().to_string_lossy().into_owned());
                    has_version = true;
                }
            }
        }
        if !has_version {
            out.push(pkg_dir.to_string_lossy().into_owned());
        }
    }
}

fn dedup(xs: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::with_capacity(xs.len());
    let mut out = Vec::with_capacity(xs.len());
    for x in xs {
        if seen.insert(x.clone()) {
            out.push(x);
        }
    }
    out
}

pub fn resolvePackagePathsImpl(input: PackagePathsInput) -> PackagePathsResult {
    let root_dir = std::env::current_dir().expect("cwd");
    let mut scan_dirs = Vec::new();
    scan_spago_root(&root_dir.join(".spago"), true, &mut scan_dirs);
    scan_spago_root(&root_dir.join("spago.d"), false, &mut scan_dirs);
    if let Some(ffi_dir) = input.ffiDir.as_deref().filter(|s| !s.is_empty()) {
        let p = Path::new(ffi_dir);
        let full = if p.is_absolute() { clean_path(p) } else { clean_path(&root_dir.join(p)) };
        scan_dirs.push(full.to_string_lossy().into_owned());
    }

    let mut sibling_roots = Vec::new();
    if let Some(parent) = root_dir.parent() {
        let resolved_root = abs_or_clean(&root_dir);
        if let Ok(rd) = std::fs::read_dir(parent) {
            let mut ents: Vec<_> = rd.filter_map(Result::ok).collect();
            ents.sort_by_key(|e| e.file_name());
            for ent in ents {
                if !ent.file_name().to_string_lossy().starts_with("phpurs-") {
                    continue;
                }
                let cand = abs_or_clean(&ent.path());
                if cand == resolved_root {
                    continue;
                }
                let cand_p = Path::new(&cand);
                if cand_p.join("spago.yaml").exists() && is_dir(cand_p) {
                    sibling_roots.push(cand);
                }
            }
        }
    }

    let mut ffi_list = Vec::with_capacity(sibling_roots.len() + scan_dirs.len() + 1);
    ffi_list.extend(sibling_roots);
    ffi_list.extend(scan_dirs.iter().cloned());
    ffi_list.push(root_dir.to_string_lossy().into_owned());

    let mut composer_list = scan_dirs;
    for mp in &input.modulePaths {
        if mp.is_empty() {
            continue;
        }
        let base = if let Some(idx) = mp.find("/src/") {
            PathBuf::from(&mp[..idx])
        } else if let Some(idx) = mp.find("/test/") {
            PathBuf::from(&mp[..idx])
        } else {
            Path::new(mp).parent().unwrap_or(Path::new(".")).to_path_buf()
        };
        let full = if base.is_absolute() {
            clean_path(&base)
        } else {
            clean_path(&root_dir.join(&base))
        };
        composer_list.push(full.to_string_lossy().into_owned());
    }

    PackagePathsResult {
        ffiRoots: dedup(ffi_list),
        composerRoots: dedup(composer_list),
    }
}

pub fn findForeignFileImpl(
    roots: &[String],
    module_name: &str,
    module_path: &str,
) -> Option<String> {
    let mut seen = HashSet::new();
    let mut exists = |cand: &str| -> bool {
        let abs = abs_or_clean(Path::new(cand));
        if !seen.insert(abs) {
            return false;
        }
        std::fs::metadata(cand).is_ok()
    };

    if !module_path.is_empty() {
        let adj = match module_path.strip_suffix(".purs") {
            Some(base) => format!("{base}.php"),
            None => module_path.to_owned(),
        };
        if exists(&adj) {
            return Some(adj);
        }
    }

    let mod_rel = module_name.replace('.', "/");
    for root in roots {
        let rp = Path::new(root);
        let cands = [
            rp.join("src").join(format!("{mod_rel}.php")),
            rp.join("src").join(format!("{module_name}.php")),
            rp.join(format!("{module_name}.php")),
        ];
        for cand in cands {
            let s = cand.to_string_lossy().into_owned();
            if exists(&s) {
                return Some(s);
            }
        }
    }
    None
}
