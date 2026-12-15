use purust_core::{Func1, Func2, Value};
use rustc_hash::FxHashMap;
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex};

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
    let workers = std::thread::available_parallelism()
        .map(|p| p.get())
        .unwrap_or(1)
        .min(n);
    let next = AtomicUsize::new(0);
    let out: Vec<Mutex<Option<Value>>> = (0..n).map(|_| Mutex::new(None)).collect();
    std::thread::scope(|s| {
        for _ in 0..workers {
            let f_ref = &f;
            let next_ref = &next;
            let out_ref = &out;
            std::thread::Builder::new()
                .stack_size(32 * 1024 * 1024)
                .spawn_scoped(s, move || loop {
                    let i = next_ref.fetch_add(1, Ordering::Relaxed);
                    if i >= n {
                        return;
                    }
                    let v = f_ref(xs[i].clone());
                    *out_ref[i].lock().unwrap() = Some(v);
                })
                .expect("spawn parMap worker");
        }
    });
    out.into_iter()
        .map(|slot| slot.into_inner().unwrap().unwrap())
        .collect()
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
    let mut cp_height = vec![0i64; n];
    let mut cp_weight = vec![0i64; n];
    for i in (0..n).rev() {
        let mut max_h = 0i64;
        for k in rev_offs[i]..rev_offs[i + 1] {
            let h = cp_height[rev_flat[k as usize] as usize];
            if h > max_h {
                max_h = h;
            }
        }
        cp_height[i] = max_h + 1;
        cp_weight[i] = cp_height[i] * 10_000_000 + priorities[i];
    }
    let higher = |a: usize, b: usize| cp_weight[a] > cp_weight[b];
    let mut ready = Vec::with_capacity(n);
    for i in 0..n {
        if indegree[i] == 0 {
            heap_push(&mut ready, i, &higher);
        }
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
    let workers = std::thread::available_parallelism()
        .map(|p| p.get())
        .unwrap_or(1)
        .min(n);

    std::thread::scope(|s| {
        for _ in 0..workers {
            let state_ref = &state;
            let cond_ref = &cond;
            let rev_offs_ref = &rev_offs;
            let rev_flat_ref = &rev_flat;
            let cp_weight_ref = &cp_weight;
            let worker_ref = &worker_fn;
            let commit_ref = &commit_fn;
            let is_err_ref = &is_err_fn;
            std::thread::Builder::new()
                .stack_size(32 * 1024 * 1024)
                .spawn_scoped(s, move || {
                    let higher_w = |a: usize, b: usize| cp_weight_ref[a] > cp_weight_ref[b];
                    loop {
                        let (node, snap) = {
                            let mut g = state_ref.lock().unwrap();
                            while g.ready.is_empty() && g.remaining > 0 && !g.had_err {
                                g = cond_ref.wait(g).unwrap();
                            }
                            if g.had_err || g.remaining == 0 {
                                return;
                            }
                            let node = heap_pop(&mut g.ready, &higher_w);
                            let snap = g.shared_env.clone();
                            (node, snap)
                        };
                        let res = worker_ref(snap, node as i64);
                        let is_err = is_err_ref(res.clone());
                        let mut g = state_ref.lock().unwrap();
                        if is_err {
                            if !g.had_err {
                                g.had_err = true;
                                g.first_err = Some(res);
                            }
                            cond_ref.notify_all();
                            return;
                        }
                        g.results[node] = Some(res.clone());
                        let prev_env = std::mem::replace(&mut g.shared_env, Value::Unit);
                        g.shared_env = commit_ref(res, prev_env);
                        g.remaining -= 1;
                        let mut pushed = 0usize;
                        for k in rev_offs_ref[node]..rev_offs_ref[node + 1] {
                            let dep = rev_flat_ref[k as usize] as usize;
                            g.indegree[dep] -= 1;
                            if g.indegree[dep] == 0 {
                                heap_push(&mut g.ready, dep, &higher_w);
                                pushed += 1;
                            }
                        }
                        if g.remaining == 0 || pushed > 1 {
                            cond_ref.notify_all();
                        } else if pushed == 1 {
                            cond_ref.notify_one();
                        }
                    }
                })
                .expect("spawn runDag worker");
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
