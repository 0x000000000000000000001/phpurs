use std::sync::OnceLock;
use std::time::Instant;

static START: OnceLock<Instant> = OnceLock::new();

pub fn now() -> f64 {
    START.get_or_init(Instant::now).elapsed().as_nanos() as f64 / 1_000_000.0
}
