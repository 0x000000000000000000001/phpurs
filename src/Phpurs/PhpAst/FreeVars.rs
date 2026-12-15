use purust_core::{Func1, Func2, Value};
use rustc_hash::FxHashMap;
use std::sync::{Arc, Mutex, OnceLock, Weak};

fn run_memo(step: Func2<Func1<Value, Value>, Value, Value>, root: Value) -> Value {
    let cache: Arc<Mutex<FxHashMap<usize, (Value, Value)>>> =
        Arc::new(Mutex::new(FxHashMap::with_capacity_and_hasher(32, Default::default())));
    let step_arc = Arc::new(step);
    let weak_slot: Arc<OnceLock<Weak<dyn Fn(Value) -> Value + Send + Sync>>> =
        Arc::new(OnceLock::new());
    let weak_r = weak_slot.clone();
    let cache_r = cache.clone();
    let step_r = step_arc.clone();
    let recur_arc: Arc<dyn Fn(Value) -> Value + Send + Sync> = Arc::new(move |expr: Value| -> Value {
        let me = weak_r
            .get()
            .expect("freeVars recur initialized")
            .upgrade()
            .expect("freeVars recur alive");
        let recur = Func1::Shared(me);
        if let Some(id) = expr.ptr_identity() {
            if let Some((_, val)) = cache_r.lock().unwrap().get(&id) {
                return val.clone();
            }
            let res = step_r.invoke(recur, expr.clone());
            cache_r.lock().unwrap().insert(id, (expr, res.clone()));
            res
        } else {
            step_r.invoke(recur, expr)
        }
    });
    let _ = weak_slot.set(Arc::downgrade(&recur_arc));
    Func1::Shared(recur_arc).invoke(root)
}

pub fn Phpurs_PhpAst_FreeVars_memoizeFreeVars(
    step: Func2<Func1<Value, Value>, Value, Value>,
    root: Value,
) -> Value {
    run_memo(step, root)
}

pub fn Phpurs_PhpAst_FreeVars_newFreeVarsImpl(
    step: Func2<Func1<Value, Value>, Value, Value>,
    _unit: (),
    root: Value,
) -> Value {
    run_memo(step, root)
}
