use std::time::{Duration, UNIX_EPOCH};

pub async fn waitForSourceChangeImpl(
    mut cancel: tokio::sync::oneshot::Receiver<()>,
    paths: Vec<String>,
    poll_ms: i64,
) -> Result<bool, String> {
    let poll = Duration::from_millis(poll_ms.max(50) as u64);
    let stamp_of = |p: &str| -> (bool, u128, u64) {
        match std::fs::metadata(p) {
            Ok(m) => {
                let mt = m
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                (true, mt, m.len())
            }
            Err(_) => (false, 0, 0),
        }
    };
    let base: Vec<_> = paths.iter().map(|p| stamp_of(p)).collect();
    loop {
        tokio::select! {
            _ = &mut cancel => return Err("cancelled".to_owned()),
            _ = tokio::time::sleep(poll) => {
                for (i, p) in paths.iter().enumerate() {
                    if stamp_of(p) != base[i] {
                        return Ok(true);
                    }
                }
            }
        }
    }
}
