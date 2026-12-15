use sha2::{Digest, Sha256};
use std::io::Read;
use std::sync::OnceLock;

static HOST_IDENTITY: OnceLock<String> = OnceLock::new();

pub fn cliArgs() -> Vec<String> {
    std::env::args().skip(1).collect()
}

pub fn exitFailure() {
    std::process::exit(1);
}

pub fn nativeHostIdentity() -> String {
    HOST_IDENTITY
        .get_or_init(|| {
            let Ok(exe) = std::env::current_exe() else {
                return String::new();
            };
            let Ok(mut f) = std::fs::File::open(exe) else {
                return String::new();
            };
            let mut h = Sha256::new();
            let mut buf = [0u8; 65536];
            loop {
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => h.update(&buf[..n]),
                    Err(_) => return String::new(),
                }
            }
            format!(
                "{}|rustc|{}|{}",
                hex::encode(h.finalize()),
                std::env::consts::OS,
                std::env::consts::ARCH
            )
        })
        .clone()
}
