pub fn moduleReadConcurrency() -> i64 {
    let configured = std::env::var("PHPURS_JOBS")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("GOPURS_JOBS").ok().filter(|s| !s.is_empty()));
    let Some(s) = configured else { return 1; };
    if !s.bytes().all(|b| b.is_ascii_digit()) {
        return 1;
    }
    match s.parse::<i64>() {
        Ok(n) if (1..=64).contains(&n) => n,
        _ => 1,
    }
}
