use sha2::{Digest, Sha256};
use std::io::Read;
use std::sync::OnceLock;
use std::time::UNIX_EPOCH;

static HOST_IDENTITY: OnceLock<String> = OnceLock::new();

pub fn cliArgs() -> Vec<String> {
    std::env::args().skip(1).collect()
}

pub fn exitFailure() {
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().flush();
    std::process::exit(1);
}

pub fn exitSuccess() {
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().flush();
    std::process::exit(0);
}

fn exe_sha256_cached(exe: &std::path::Path) -> Option<String> {
    let resolved = std::fs::canonicalize(exe).unwrap_or_else(|_| exe.to_path_buf());
    let meta = std::fs::metadata(&resolved).ok()?;
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let stamp = format!("{}:{}:{mtime_ns}", resolved.to_string_lossy(), meta.len());
    let key = hex::encode(Sha256::digest(stamp.as_bytes()));
    let cache_path = std::env::temp_dir().join(format!("phpurs-exe-id-{}.hex", &key[..24]));
    if let Ok(cached) = std::fs::read_to_string(&cache_path) {
        let trimmed = cached.trim();
        if trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Some(trimmed.to_owned());
        }
    }
    let mut f = std::fs::File::open(&resolved).ok()?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 65536];
    loop {
        match f.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => h.update(&buf[..n]),
            Err(_) => return None,
        }
    }
    let digest = hex::encode(h.finalize());
    let _ = std::fs::write(&cache_path, &digest);
    Some(digest)
}

pub fn nativeHostIdentity() -> String {
    HOST_IDENTITY
        .get_or_init(|| {
            let Ok(exe) = std::env::current_exe() else {
                return String::new();
            };
            let Some(digest) = exe_sha256_cached(&exe) else {
                return String::new();
            };
            format!(
                "{digest}|rustc|{}|{}",
                std::env::consts::OS,
                std::env::consts::ARCH
            )
        })
        .clone()
}
