use purust_core::{Func1, Func2, Value};
use rustc_hash::FxHashMap;
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

fn perf_core_count() -> usize {
    #[cfg(target_os = "macos")]
    {
        unsafe extern "C" {
            fn sysctlbyname(
                name: *const i8,
                oldp: *mut std::ffi::c_void,
                oldlenp: *mut usize,
                newp: *const std::ffi::c_void,
                newlen: usize,
            ) -> i32;
        }
        let mut val: u32 = 0;
        let mut len = std::mem::size_of::<u32>();
        let rc = unsafe {
            sysctlbyname(
                b"hw.perflevel0.physicalcpu\0".as_ptr() as *const i8,
                (&mut val as *mut u32).cast(),
                &mut len,
                std::ptr::null(),
                0,
            )
        };
        if rc == 0 && val > 0 {
            return val as usize;
        }
    }
    std::thread::available_parallelism()
        .map(|p| p.get())
        .unwrap_or(1)
}

struct PoolJob {
    func: *const (dyn Fn(usize) + Sync),
    workers: usize,
    done_lock: *const Mutex<usize>,
    done_cv: *const Condvar,
    panic: *const Mutex<Option<Box<dyn std::any::Any + Send>>>,
}

unsafe impl Send for PoolJob {}

struct PoolState {
    epoch: u64,
    job: Option<PoolJob>,
}

struct MuWorkerPool {
    num_workers: usize,
    dispatch_lock: Mutex<()>,
    state: Arc<(Mutex<PoolState>, Condvar)>,
}

std::thread_local! {
    static IN_MU_POOL: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

static MU_POOL: OnceLock<MuWorkerPool> = OnceLock::new();
static BATCH_IMMORTAL: AtomicBool = AtomicBool::new(false);

pub fn enableBatchMode() {
    let enabled = std::env::var("MU_NO_IMMORTAL").ok().as_deref() != Some("1");
    BATCH_IMMORTAL.store(enabled, Ordering::Relaxed);
}

impl MuWorkerPool {
    fn global() -> &'static Self {
        MU_POOL.get_or_init(|| {
            let num_workers = std::env::var("MU_WORKERS")
                .ok()
                .and_then(|s| s.parse::<usize>().ok())
                .filter(|&n| n >= 1)
                .unwrap_or_else(perf_core_count);
            let state = Arc::new((
                Mutex::new(PoolState { epoch: 0, job: None }),
                Condvar::new(),
            ));
            for wid in 0..num_workers {
                let st = Arc::clone(&state);
                std::thread::Builder::new()
                    .name(format!("phpurs-mu-{wid}"))
                    .stack_size(32 * 1024 * 1024)
                    .spawn(move || {
                        IN_MU_POOL.with(|c| c.set(true));
                        let mut seen_epoch = 0u64;
                        let (lock, cv) = &*st;
                        loop {
                            let job = {
                                let mut g = lock.lock().unwrap();
                                while g.epoch == seen_epoch {
                                    g = cv.wait(g).unwrap();
                                }
                                seen_epoch = g.epoch;
                                match g.job.as_ref() {
                                    Some(j) if wid < j.workers => Some(PoolJob {
                                        func: j.func,
                                        workers: j.workers,
                                        done_lock: j.done_lock,
                                        done_cv: j.done_cv,
                                        panic: j.panic,
                                    }),
                                    _ => None,
                                }
                            };
                            if let Some(j) = job {
                                let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                                    || unsafe { (&*j.func)(wid) },
                                ));
                                if let Err(p) = res {
                                    let mut pg = unsafe { (&*j.panic).lock().unwrap() };
                                    if pg.is_none() {
                                        *pg = Some(p);
                                    }
                                }
                                let mut rem = unsafe { (&*j.done_lock).lock().unwrap() };
                                *rem -= 1;
                                if *rem == 0 {
                                    unsafe { (&*j.done_cv).notify_one() };
                                }
                            }
                        }
                    })
                    .expect("spawn phpurs mu worker");
            }
            MuWorkerPool {
                num_workers,
                dispatch_lock: Mutex::new(()),
                state,
            }
        })
    }

    fn run<F: Fn(usize) + Sync>(&self, workers: usize, f: F) {
        let w = workers.min(self.num_workers);
        if w <= 1 {
            f(0);
            return;
        }
        if IN_MU_POOL.with(|c| c.get()) {
            std::thread::scope(|s| {
                for wid in 0..w {
                    let f_ref = &f;
                    s.spawn(move || f_ref(wid));
                }
            });
            return;
        }
        let _dispatch = self.dispatch_lock.lock().unwrap();
        let f_dyn: &(dyn Fn(usize) + Sync) = &f;
        let f_ptr: *const (dyn Fn(usize) + Sync) = unsafe { std::mem::transmute(f_dyn) };
        let done_lock = Mutex::new(w);
        let done_cv = Condvar::new();
        let panic_slot: Mutex<Option<Box<dyn std::any::Any + Send>>> = Mutex::new(None);
        {
            let (lock, cv) = &*self.state;
            let mut g = lock.lock().unwrap();
            g.job = Some(PoolJob {
                func: f_ptr,
                workers: w,
                done_lock: &done_lock,
                done_cv: &done_cv,
                panic: &panic_slot,
            });
            g.epoch += 1;
            cv.notify_all();
        }
        {
            let mut rem = done_lock.lock().unwrap();
            while *rem > 0 {
                rem = done_cv.wait(rem).unwrap();
            }
        }
        {
            let (lock, _) = &*self.state;
            lock.lock().unwrap().job = None;
        }
        if let Some(p) = panic_slot.into_inner().unwrap() {
            std::panic::resume_unwind(p);
        }
    }
}

pub struct DagPlan {
    pub depFlat: Vec<i64>,
    pub depOffsets: Vec<i64>,
    pub order: Vec<i64>,
}

pub fn sha256Hex(s: &str) -> String {
    hex::encode(Sha256::digest(s.as_bytes()))
}

pub fn parMap(f: Func1<Value, Value>, xs: &[Value]) -> Vec<Value> {
    let n = xs.len();
    if n == 0 {
        return Vec::new();
    }
    if n == 1 {
        return vec![f(xs[0].clone())];
    }
    let pool = MuWorkerPool::global();
    let workers = pool.num_workers.min(n);
    let next = AtomicUsize::new(0);
    let buckets: Vec<Mutex<Vec<(usize, Value)>>> = (0..workers)
        .map(|_| Mutex::new(Vec::with_capacity(n / workers + 8)))
        .collect();
    pool.run(workers, |wid| {
        let mut local = Vec::with_capacity(n / workers + 8);
        loop {
            let i = next.fetch_add(1, Ordering::Relaxed);
            if i >= n {
                break;
            }
            local.push((i, f(xs[i].clone())));
        }
        *buckets[wid].lock().unwrap() = local;
    });
    let mut slots: Vec<Option<Value>> = (0..n).map(|_| None).collect();
    for b in buckets {
        for (i, val) in b.into_inner().unwrap() {
            slots[i] = Some(val);
        }
    }
    slots.into_iter().map(|s| s.unwrap()).collect()
}

fn alloc_reverse_csr(rev_count: &[i32]) -> (Vec<i32>, Vec<i32>, Vec<i32>) {
    let n = rev_count.len();
    let mut rev_offs = vec![0i32; n + 1];
    for i in 0..n {
        rev_offs[i + 1] = rev_offs[i] + rev_count[i];
    }
    let rev_flat = vec![0i32; rev_offs[n] as usize];
    let cursor = rev_offs[..n].to_vec();
    (rev_offs, rev_flat, cursor)
}

fn build_reverse_from_64(
    n: usize,
    dep_offsets: &[i64],
    dep_flat: &[i64],
) -> (Vec<i32>, Vec<i32>, Vec<i32>) {
    let mut indegree = vec![0i32; n];
    let mut rev_count = vec![0i32; n];
    for i in 0..n {
        let start = dep_offsets[i] as usize;
        let end = dep_offsets[i + 1] as usize;
        indegree[i] = (end - start) as i32;
        for &d in &dep_flat[start..end] {
            rev_count[d as usize] += 1;
        }
    }
    let (rev_offs, mut rev_flat, mut cursor) = alloc_reverse_csr(&rev_count);
    for i in 0..n {
        let start = dep_offsets[i] as usize;
        let end = dep_offsets[i + 1] as usize;
        for &d in &dep_flat[start..end] {
            let du = d as usize;
            rev_flat[cursor[du] as usize] = i as i32;
            cursor[du] += 1;
        }
    }
    (indegree, rev_offs, rev_flat)
}

fn heap_push<F: Fn(usize, usize) -> bool>(heap: &mut Vec<usize>, node: usize, better: &F) {
    heap.push(node);
    let mut i = heap.len() - 1;
    while i > 0 {
        let p = (i - 1) >> 1;
        if !better(heap[i], heap[p]) {
            break;
        }
        heap.swap(p, i);
        i = p;
    }
}

fn heap_pop<F: Fn(usize, usize) -> bool>(heap: &mut Vec<usize>, better: &F) -> usize {
    let top = heap[0];
    let last = heap.pop().unwrap();
    if !heap.is_empty() {
        heap[0] = last;
        let mut i = 0;
        let sz = heap.len();
        loop {
            let l = 2 * i + 1;
            if l >= sz {
                break;
            }
            let mut best = l;
            let r = l + 1;
            if r < sz && better(heap[r], heap[l]) {
                best = r;
            }
            if !better(heap[best], heap[i]) {
                break;
            }
            heap.swap(i, best);
            i = best;
        }
    }
    top
}

pub fn runDag(
    _jobs: i64,
    dep_offsets: &[i64],
    dep_flat: &[i64],
    priorities: &[i64],
    init_env: Value,
    worker_fn: Func2<Value, i64, Value>,
    commit_fn: Func2<Value, Value, Value>,
    is_err_fn: Func1<Value, bool>,
) -> Vec<Value> {
    let n = priorities.len();
    if n == 0 {
        return Vec::new();
    }
    let (indegree, rev_offs, rev_flat) = build_reverse_from_64(n, dep_offsets, dep_flat);
    let mut cp_weight = vec![0i64; n];
    for i in (0..n).rev() {
        let mut max_w = 0i64;
        for k in rev_offs[i]..rev_offs[i + 1] {
            let w = cp_weight[rev_flat[k as usize] as usize];
            if w > max_w {
                max_w = w;
            }
        }
        cp_weight[i] = priorities[i].max(256) + max_w;
    }
    let higher = |a: usize, b: usize| cp_weight[a] > cp_weight[b];
    let mut ready = Vec::with_capacity(n);
    for i in 0..n {
        if indegree[i] == 0 {
            heap_push(&mut ready, i, &higher);
        }
    }

    let immortal = BATCH_IMMORTAL.load(Ordering::Relaxed);
    if immortal {
        purust_core::freeze_immortal(&init_env);
    }

    struct State {
        ready: Vec<usize>,
        indegree: Vec<i32>,
        shared_env: Value,
        results: Vec<Option<Value>>,
        remaining: usize,
        had_err: bool,
        first_err: Option<Value>,
    }

    let state = Mutex::new(State {
        ready,
        indegree,
        shared_env: init_env,
        results: (0..n).map(|_| None).collect(),
        remaining: n,
        had_err: false,
        first_err: None,
    });
    let cond = Condvar::new();
    let pool = MuWorkerPool::global();
    let workers = pool.num_workers.min(n);

    pool.run(workers, |_wid| {
        let higher_w = |a: usize, b: usize| cp_weight[a] > cp_weight[b];
        loop {
            let (node, snap) = {
                let mut g = state.lock().unwrap();
                while g.ready.is_empty() && g.remaining > 0 && !g.had_err {
                    g = cond.wait(g).unwrap();
                }
                if g.had_err || g.remaining == 0 {
                    return;
                }
                let node = heap_pop(&mut g.ready, &higher_w);
                let snap = g.shared_env.clone();
                (node, snap)
            };
            let res = worker_fn(snap, node as i64);
            let is_err = is_err_fn(res.clone());
            let mut g = state.lock().unwrap();
            if is_err {
                if !g.had_err {
                    g.had_err = true;
                    g.first_err = Some(res);
                }
                cond.notify_all();
                return;
            }
            g.results[node] = Some(res.clone());
            let prev_env = std::mem::replace(&mut g.shared_env, Value::Unit);
            g.shared_env = commit_fn(res, prev_env);
            if immortal {
                purust_core::freeze_immortal(&g.shared_env);
            }
            g.remaining -= 1;
            let mut pushed = 0usize;
            for k in rev_offs[node]..rev_offs[node + 1] {
                let dep = rev_flat[k as usize] as usize;
                g.indegree[dep] -= 1;
                if g.indegree[dep] == 0 {
                    heap_push(&mut g.ready, dep, &higher_w);
                    pushed += 1;
                }
            }
            if g.remaining == 0 || pushed > 1 {
                cond.notify_all();
            } else if pushed == 1 {
                cond.notify_one();
            }
        }
    });

    let st = state.into_inner().unwrap();
    if st.had_err {
        return vec![st.first_err.unwrap()];
    }
    st.results.into_iter().map(|v| v.unwrap()).collect()
}

pub fn buildDagPlan(names: &[String], dep_csvs: &[String]) -> DagPlan {
    let n = names.len();
    if n == 0 {
        return DagPlan {
            order: Vec::new(),
            depOffsets: vec![0],
            depFlat: Vec::new(),
        };
    }
    let mut name_to_idx: FxHashMap<&str, usize> =
        FxHashMap::with_capacity_and_hasher(n, Default::default());
    for (i, name) in names.iter().enumerate() {
        name_to_idx.insert(name.as_str(), i);
    }
    let mut indegree = vec![0i32; n];
    let mut rev_count = vec![0i32; n];
    let mut seen = vec![0i32; n];
    let mut local_deps = Vec::with_capacity(n * 8);
    let mut local_offs = vec![0i32; n + 1];
    for i in 0..n {
        let stamp = (i + 1) as i32;
        seen[i] = stamp;
        for dep_name in dep_csvs[i].split(',') {
            if !dep_name.is_empty() {
                if let Some(&d_idx) = name_to_idx.get(dep_name) {
                    if seen[d_idx] != stamp {
                        seen[d_idx] = stamp;
                        local_deps.push(d_idx as i32);
                        indegree[i] += 1;
                        rev_count[d_idx] += 1;
                    }
                }
            }
        }
        local_offs[i + 1] = local_deps.len() as i32;
    }
    let (rev_offs, mut rev_flat, mut cursor) = alloc_reverse_csr(&rev_count);
    for i in 0..n {
        for k in local_offs[i]..local_offs[i + 1] {
            let d = local_deps[k as usize] as usize;
            rev_flat[cursor[d] as usize] = i as i32;
            cursor[d] += 1;
        }
    }
    let earlier = |a: usize, b: usize| names[a] < names[b];
    let mut ready = Vec::with_capacity(n);
    for i in 0..n {
        if indegree[i] == 0 {
            heap_push(&mut ready, i, &earlier);
        }
    }
    let mut order = Vec::with_capacity(n);
    let mut pos_in_order = vec![0i64; n];
    while !ready.is_empty() {
        let u = heap_pop(&mut ready, &earlier);
        pos_in_order[u] = order.len() as i64;
        order.push(u as i64);
        for k in rev_offs[u]..rev_offs[u + 1] {
            let v = rev_flat[k as usize] as usize;
            indegree[v] -= 1;
            if indegree[v] == 0 {
                heap_push(&mut ready, v, &earlier);
            }
        }
    }
    if order.len() < n {
        return DagPlan {
            order: vec![-1],
            depOffsets: vec![0],
            depFlat: Vec::new(),
        };
    }
    let mut dag_offs = vec![0i64; n + 1];
    let mut dag_flat = Vec::with_capacity(local_deps.len());
    for new_idx in 0..n {
        let orig_idx = order[new_idx] as usize;
        for k in local_offs[orig_idx]..local_offs[orig_idx + 1] {
            dag_flat.push(pos_in_order[local_deps[k as usize] as usize]);
        }
        dag_offs[new_idx + 1] = dag_flat.len() as i64;
    }
    DagPlan {
        order,
        depOffsets: dag_offs,
        depFlat: dag_flat,
    }
}

pub fn computeAncestors(dep_offsets: &[i64], dep_flat: &[i64], seeds: &[i64]) -> Vec<bool> {
    let n = dep_offsets.len().saturating_sub(1);
    if n == 0 {
        return Vec::new();
    }
    let mut visited = vec![false; n];
    let mut stack = Vec::with_capacity(seeds.len() * 2 + 16);
    for &s in seeds {
        if s >= 0 && (s as usize) < n && !visited[s as usize] {
            visited[s as usize] = true;
            stack.push(s as usize);
        }
    }
    while let Some(u) = stack.pop() {
        let start = dep_offsets[u] as usize;
        let end = dep_offsets[u + 1] as usize;
        for &d in &dep_flat[start..end] {
            if d >= 0 && (d as usize) < n && !visited[d as usize] {
                visited[d as usize] = true;
                stack.push(d as usize);
            }
        }
    }
    visited
}
