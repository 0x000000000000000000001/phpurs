use purust_core::{Func1, PurustExceptionError, Value};
use rustc_hash::FxHashMap;
use std::any::Any;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

struct ParJob {
    func: *const (dyn Fn(usize) + Sync),
    workers: usize,
    done_lock: *const Mutex<usize>,
    done_cv: *const Condvar,
}

unsafe impl Send for ParJob {}

struct ParPoolState {
    epoch: u64,
    job: Option<ParJob>,
}

struct ParEffectPool {
    num_workers: usize,
    dispatch_lock: Mutex<()>,
    state: Arc<(Mutex<ParPoolState>, Condvar)>,
}

std::thread_local! {
    static IN_PAR_POOL: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

static PAR_POOL: OnceLock<ParEffectPool> = OnceLock::new();

impl ParEffectPool {
    fn global() -> &'static Self {
        PAR_POOL.get_or_init(|| {
            let num_workers = (defaultJobs() as usize).max(1);
            let state = Arc::new((
                Mutex::new(ParPoolState { epoch: 0, job: None }),
                Condvar::new(),
            ));
            for wid in 0..num_workers {
                let st = Arc::clone(&state);
                std::thread::Builder::new()
                    .name(format!("phpurs-par-{wid}"))
                    .stack_size(32 * 1024 * 1024)
                    .spawn(move || {
                        IN_PAR_POOL.with(|c| c.set(true));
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
                                    Some(j) if wid < j.workers => Some(ParJob {
                                        func: j.func,
                                        workers: j.workers,
                                        done_lock: j.done_lock,
                                        done_cv: j.done_cv,
                                    }),
                                    _ => None,
                                }
                            };
                            if let Some(j) = job {
                                unsafe { (&*j.func)(wid) };
                                let mut rem = unsafe { (&*j.done_lock).lock().unwrap() };
                                *rem -= 1;
                                if *rem == 0 {
                                    unsafe { (&*j.done_cv).notify_one() };
                                }
                            }
                        }
                    })
                    .expect("spawn phpurs par worker");
            }
            ParEffectPool {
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
        if IN_PAR_POOL.with(|c| c.get()) {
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
        {
            let (lock, cv) = &*self.state;
            let mut g = lock.lock().unwrap();
            g.job = Some(ParJob {
                func: f_ptr,
                workers: w,
                done_lock: &done_lock,
                done_cv: &done_cv,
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
    }
}

enum PoolResult {
    Ok(Value),
    PursErr(Arc<PurustExceptionError>),
    Panic(Box<dyn Any + Send>),
}

fn payload_to_result(payload: Box<dyn Any + Send>) -> PoolResult {
    match payload.downcast::<Arc<PurustExceptionError>>() {
        Ok(err) => PoolResult::PursErr(*err),
        Err(other) => PoolResult::Panic(other),
    }
}

fn raise_result(res: PoolResult) -> Value {
    match res {
        PoolResult::Ok(v) => v,
        PoolResult::PursErr(err) => std::panic::resume_unwind(Box::new(err)),
        PoolResult::Panic(payload) => std::panic::resume_unwind(payload),
    }
}

type Task = Box<dyn FnOnce() + Send + 'static>;

pub struct JobPool {
    tasks: Arc<(Mutex<(VecDeque<Task>, bool)>, Condvar)>,
    results: Arc<(Mutex<VecDeque<PoolResult>>, Condvar)>,
}

impl Drop for JobPool {
    fn drop(&mut self) {
        let (lock, cvar) = &*self.tasks;
        lock.lock().unwrap().1 = true;
        cvar.notify_all();
    }
}

pub struct AnyFuture {
    state: Arc<(Mutex<Option<PoolResult>>, Condvar)>,
}

pub struct AnyFutureMap {
    items: Mutex<FxHashMap<i64, Arc<AnyFuture>>>,
}

fn spawn_pool_workers(workers: usize) -> Arc<(Mutex<(VecDeque<Task>, bool)>, Condvar)> {
    let tasks: Arc<(Mutex<(VecDeque<Task>, bool)>, Condvar)> =
        Arc::new((Mutex::new((VecDeque::new(), false)), Condvar::new()));
    for _ in 0..workers {
        let q = tasks.clone();
        let _ = std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(move || loop {
                let task = {
                    let (lock, cvar) = &*q;
                    let mut guard = lock.lock().unwrap();
                    while guard.0.is_empty() && !guard.1 {
                        guard = cvar.wait(guard).unwrap();
                    }
                    if let Some(t) = guard.0.pop_front() {
                        t
                    } else if guard.1 {
                        return;
                    } else {
                        continue;
                    }
                };
                task();
            });
    }
    tasks
}

fn push_task(tasks: &(Mutex<(VecDeque<Task>, bool)>, Condvar), t: Task) {
    let (lock, cvar) = tasks;
    lock.lock().unwrap().0.push_back(t);
    cvar.notify_one();
}

fn perf_core_count() -> i64 {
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
            return val as i64;
        }
    }
    std::thread::available_parallelism()
        .map(|p| p.get() as i64)
        .unwrap_or(1)
}

pub fn defaultJobs() -> i64 {
    if let Ok(raw) = std::env::var("PHPURS_JOBS") {
        if let Ok(n) = raw.parse::<i64>() {
            if (1..=32).contains(&n) {
                return n;
            }
        }
    }
    perf_core_count().clamp(1, 16)
}

pub fn newJobPool(jobs: i64) -> JobPool {
    let workers = jobs.max(1) as usize;
    JobPool {
        tasks: spawn_pool_workers(workers),
        results: Arc::new((Mutex::new(VecDeque::with_capacity(workers * 4 + 16)), Condvar::new())),
    }
}

pub fn forkRaw(pool: &JobPool, action: Value) {
    let results = pool.results.clone();
    push_task(
        &pool.tasks,
        Box::new(move || {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let _ = action.call_effect_ref();
            }));
            if let Err(payload) = res {
                let (lock, cvar) = &*results;
                lock.lock().unwrap().push_back(payload_to_result(payload));
                cvar.notify_one();
            }
        }),
    );
}

pub fn completeJobImpl(pool: &JobPool, val: Value) {
    let (lock, cvar) = &*pool.results;
    lock.lock().unwrap().push_back(PoolResult::Ok(val));
    cvar.notify_one();
}

pub fn failJob(pool: &JobPool, msg: &str) {
    let (lock, cvar) = &*pool.results;
    lock.lock()
        .unwrap()
        .push_back(PoolResult::PursErr(Arc::new(PurustExceptionError::new(msg))));
    cvar.notify_one();
}

pub fn awaitJobImpl(pool: &JobPool) -> Value {
    let (lock, cvar) = &*pool.results;
    let mut guard = lock.lock().unwrap();
    while guard.is_empty() {
        guard = cvar.wait(guard).unwrap();
    }
    raise_result(guard.pop_front().unwrap())
}

fn spawn_future_arc(pool: &JobPool, thunk: Func1<(), Value>) -> Arc<AnyFuture> {
    let state: Arc<(Mutex<Option<PoolResult>>, Condvar)> =
        Arc::new((Mutex::new(None), Condvar::new()));
    let state_w = state.clone();
    push_task(
        &pool.tasks,
        Box::new(move || {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let eff = thunk(());
                eff.call_effect_ref()
            }));
            let out = match res {
                Ok(v) => PoolResult::Ok(v),
                Err(payload) => payload_to_result(payload),
            };
            let (lock, cvar) = &*state_w;
            *lock.lock().unwrap() = Some(out);
            cvar.notify_all();
        }),
    );
    Arc::new(AnyFuture { state })
}

pub fn spawnFutureImpl(pool: &JobPool, thunk: Func1<(), Value>) -> Arc<AnyFuture> {
    spawn_future_arc(pool, thunk)
}

pub fn resolvedFutureImpl(val: Value) -> Arc<AnyFuture> {
    Arc::new(AnyFuture {
        state: Arc::new((Mutex::new(Some(PoolResult::Ok(val))), Condvar::new())),
    })
}

pub fn awaitFutureImpl(fut: &AnyFuture) -> Value {
    let (lock, cvar) = &*fut.state;
    let mut guard = lock.lock().unwrap();
    while guard.is_none() {
        guard = cvar.wait(guard).unwrap();
    }
    match guard.as_ref().unwrap() {
        PoolResult::Ok(v) => v.clone(),
        PoolResult::PursErr(err) => {
            let cloned = err.clone();
            drop(guard);
            std::panic::resume_unwind(Box::new(cloned));
        }
        PoolResult::Panic(_) => {
            let taken = guard.take().unwrap();
            drop(guard);
            raise_result(taken)
        }
    }
}

pub fn newFutureMapImpl() -> AnyFutureMap {
    AnyFutureMap {
        items: Mutex::new(FxHashMap::with_capacity_and_hasher(64, Default::default())),
    }
}

pub fn putFutureImpl(m: &AnyFutureMap, key: i64, fut: Arc<AnyFuture>) {
    m.items.lock().unwrap().insert(key, fut);
}

pub fn takeOrSpawnFutureImpl(
    pool: &JobPool,
    m: &AnyFutureMap,
    key: i64,
    thunk: Func1<(), Value>,
) -> Arc<AnyFuture> {
    if let Some(fut) = m.items.lock().unwrap().remove(&key) {
        return fut;
    }
    spawn_future_arc(pool, thunk)
}

pub fn parMapEffectImpl(jobs: i64, f: Func1<Value, Value>, xs: &[Value]) -> Vec<Value> {
    let n = xs.len();
    if n == 0 {
        return Vec::new();
    }
    if n == 1 || jobs <= 1 {
        return xs
            .iter()
            .map(|x| f(x.clone()).call_effect_ref())
            .collect();
    }
    let pool = ParEffectPool::global();
    let workers = (jobs as usize).min(n).min(pool.num_workers);
    let next = AtomicUsize::new(0);
    let out: Vec<Mutex<Option<Value>>> = (0..n).map(|_| Mutex::new(None)).collect();
    let first_err: Mutex<Option<PoolResult>> = Mutex::new(None);
    pool.run(workers, |_wid| loop {
        let i = next.fetch_add(1, Ordering::Relaxed);
        if i >= n {
            return;
        }
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            f(xs[i].clone()).call_effect_ref()
        }));
        match res {
            Ok(v) => *out[i].lock().unwrap() = Some(v),
            Err(payload) => {
                let mut g = first_err.lock().unwrap();
                if g.is_none() {
                    *g = Some(payload_to_result(payload));
                }
                return;
            }
        }
    });
    if let Some(err) = first_err.into_inner().unwrap() {
        raise_result(err);
    }
    out.into_iter()
        .map(|slot| slot.into_inner().unwrap().unwrap_or(Value::Unit))
        .collect()
}
