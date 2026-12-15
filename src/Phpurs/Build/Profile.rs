use purust_core::{Func1, Value};
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

const LABELS: &[&str] = &[
    "corefn.read",
    "corefn.decode",
    "corefn.sort",
    "ffi",
    "cache.plan",
    "cache.load",
    "optimize",
    "translate",
    "print",
    "php.mkdir",
    "php.write",
    "cache.store",
    "composer",
    "cleanup",
    "diagnostics",
];

static NEXT_SPAN_ID: AtomicU64 = AtomicU64::new(1);

#[derive(Default, Clone, Serialize)]
struct PhaseMetric {
    calls: usize,
    completed: usize,
    failed: usize,
    cancelled: usize,
    ms: f64,
    #[serde(rename = "maxMs")]
    max_ms: f64,
}

#[derive(Clone, Serialize)]
struct ModuleRow {
    name: String,
    source: Option<String>,
    phases: HashMap<String, PhaseMetric>,
}

struct ProfileInner {
    started: Instant,
    active: HashSet<u64>,
    active_spans: HashMap<u64, Arc<SpanInner>>,
    optimization: Option<Arc<Span>>,
    phases: HashMap<String, PhaseMetric>,
    modules: HashMap<String, ModuleRow>,
    module_order: Vec<String>,
}

pub struct Profile {
    inner: Option<Mutex<ProfileInner>>,
}

struct SpanInner {
    id: u64,
    profile: Arc<Profile>,
    label: String,
    name: String,
    started: Instant,
}

pub struct Span {
    inner: Option<Arc<SpanInner>>,
}

fn add_metric(phases: &mut HashMap<String, PhaseMetric>, label: &str, status: &str, elapsed: f64) {
    let m = phases.entry(label.to_owned()).or_default();
    m.calls += 1;
    match status {
        "completed" => m.completed += 1,
        "failed" => m.failed += 1,
        "cancelled" => m.cancelled += 1,
        _ => {}
    }
    m.ms += elapsed;
    if elapsed > m.max_ms {
        m.max_ms = elapsed;
    }
}

fn mod_row_mut<'a>(st: &'a mut ProfileInner, name: &str) -> &'a mut ModuleRow {
    if !st.modules.contains_key(name) {
        st.module_order.push(name.to_owned());
        st.modules.insert(
            name.to_owned(),
            ModuleRow {
                name: name.to_owned(),
                source: None,
                phases: HashMap::new(),
            },
        );
    }
    st.modules.get_mut(name).unwrap()
}

pub fn disabled() -> Profile {
    Profile { inner: None }
}

pub fn enabled(profile: &Profile) -> bool {
    profile.inner.is_some()
}

pub fn create() -> Profile {
    let mut phases = HashMap::with_capacity(LABELS.len());
    for &l in LABELS {
        phases.insert(l.to_owned(), PhaseMetric::default());
    }
    Profile {
        inner: Some(Mutex::new(ProfileInner {
            started: Instant::now(),
            active: HashSet::new(),
            active_spans: HashMap::new(),
            optimization: None,
            phases,
            modules: HashMap::new(),
            module_order: Vec::new(),
        })),
    }
}

pub fn begin(profile: Arc<Profile>, label: &str, name: &str) -> Span {
    let Some(ref lock) = profile.inner else {
        return Span { inner: None };
    };
    let id = NEXT_SPAN_ID.fetch_add(1, Ordering::Relaxed);
    let sp = Arc::new(SpanInner {
        id,
        profile: profile.clone(),
        label: label.to_owned(),
        name: name.to_owned(),
        started: Instant::now(),
    });
    let mut st = lock.lock().unwrap();
    st.active.insert(id);
    st.active_spans.insert(id, sp.clone());
    Span { inner: Some(sp) }
}

fn finish_inner(sp: &SpanInner, status: &str) {
    let Some(ref lock) = sp.profile.inner else { return; };
    let elapsed = sp.started.elapsed().as_nanos() as f64 / 1_000_000.0;
    let mut st = lock.lock().unwrap();
    if !st.active.remove(&sp.id) {
        return;
    }
    st.active_spans.remove(&sp.id);
    add_metric(&mut st.phases, &sp.label, status, elapsed);
    if !sp.name.is_empty() {
        let name = sp.name.clone();
        let row = mod_row_mut(&mut st, &name);
        add_metric(&mut row.phases, &sp.label, status, elapsed);
    }
}

pub fn finish(span: &Span, status: &str) {
    if let Some(ref sp) = span.inner {
        finish_inner(sp, status);
    }
}

pub fn recordOptimization(profile: &Profile, name: &str, elapsed_ms: f64) {
    let Some(ref lock) = profile.inner else { return; };
    let mut st = lock.lock().unwrap();
    add_metric(&mut st.phases, "optimize", "completed", elapsed_ms);
    let row = mod_row_mut(&mut st, name);
    row.source = Some("optimized".to_owned());
    add_metric(&mut row.phases, "optimize", "completed", elapsed_ms);
}

pub fn measurePure(profile: Arc<Profile>, label: &str, name: &str, action: Func1<(), Value>) -> Value {
    if profile.inner.is_none() {
        return action(());
    }
    let sp = begin(profile, label, name);
    let res = action(());
    finish(&sp, "completed");
    res
}

pub fn beginOptimization(profile: Arc<Profile>, name: &str) {
    let Some(ref lock) = profile.inner else { return; };
    {
        let mut st = lock.lock().unwrap();
        mod_row_mut(&mut st, name).source = Some("optimized".to_owned());
    }
    let sp = Arc::new(begin(profile.clone(), "optimize", name));
    lock.lock().unwrap().optimization = Some(sp);
}

pub fn endOptimization(profile: &Profile) {
    let Some(ref lock) = profile.inner else { return; };
    let opt = lock.lock().unwrap().optimization.take();
    if let Some(sp) = opt {
        finish(&sp, "completed");
    }
}

pub fn restoredModule(profile: &Profile, name: &str) {
    let Some(ref lock) = profile.inner else { return; };
    let mut st = lock.lock().unwrap();
    mod_row_mut(&mut st, name).source = Some("cache".to_owned());
}

pub fn reportJson(profile: &Profile, status: &str) -> String {
    let Some(ref lock) = profile.inner else {
        return "{}".to_owned();
    };
    let active: Vec<Arc<SpanInner>> = lock
        .lock()
        .unwrap()
        .active_spans
        .values()
        .cloned()
        .collect();
    for sp in active {
        finish_inner(&sp, status);
    }
    let st = lock.lock().unwrap();
    let mods: Vec<&ModuleRow> = st
        .module_order
        .iter()
        .filter_map(|n| st.modules.get(n))
        .collect();
    let out = serde_json::json!({
        "version": 1,
        "status": status,
        "totalMs": st.started.elapsed().as_nanos() as f64 / 1_000_000.0,
        "phases": &st.phases,
        "modules": mods,
    });
    serde_json::to_string(&out).unwrap_or_else(|_| "{}".to_owned())
}
