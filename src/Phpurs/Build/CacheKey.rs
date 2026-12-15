use purust_core::Value;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;

pub struct Toolchain {
    pub arch: String,
    pub backend: String,
    pub nodeVersion: String,
    pub pboVersion: String,
    pub phpursVersion: String,
    pub platform: String,
    pub v8Version: String,
}

pub struct OptionsImpl {
    pub autoloadPath: Option<String>,
    pub cwd: String,
    pub devMode: bool,
    pub emitBundle: bool,
    pub emitModules: bool,
    pub ffiRoots: Vec<String>,
    pub mainModule: Option<String>,
    pub outputDir: String,
    pub rewriteLimit: i64,
}

pub struct PlanContext {
    pub directives: String,
    pub options: OptionsImpl,
    pub toolchain: Toolchain,
}

pub struct ForeignImpl {
    pub content: Option<String>,
    pub kind: String,
    pub path: Option<String>,
}

pub struct ModuleInputImpl {
    pub coreFn: String,
    pub dependencies: Vec<String>,
    pub foreignInput: ForeignImpl,
    pub name: String,
}

pub struct ModuleKey {
    pub key: String,
    pub name: String,
}

pub struct KeyPlan {
    pub context: String,
    pub key: String,
    pub modules: Vec<ModuleKey>,
}

fn ck_hash(tag: &str, fields: Vec<serde_json::Value>) -> String {
    let mut arr = Vec::with_capacity(3 + fields.len());
    arr.push(serde_json::json!("phpurs/module-cache-key"));
    arr.push(serde_json::json!(1));
    arr.push(serde_json::json!(tag));
    arr.extend(fields);
    let raw = serde_json::to_vec(&arr).expect("json encode");
    hex::encode(Sha256::digest(&raw))
}

pub fn planKeysImpl(
    _left: Value,
    _right: Value,
    ctx: PlanContext,
    modules: Vec<ModuleInputImpl>,
) -> Result<KeyPlan, String> {
    let o = &ctx.options;
    let t = &ctx.toolchain;
    if !Path::new(&o.cwd).is_absolute() {
        return Err("Cache keys require an absolute working directory".to_string());
    }
    let mut names: HashMap<&str, usize> = HashMap::with_capacity(modules.len());
    let mut mod_names: Vec<&str> = Vec::with_capacity(modules.len());
    for (i, m) in modules.iter().enumerate() {
        if m.name.is_empty() || names.insert(m.name.as_str(), i).is_some() {
            return Err(format!("Empty or duplicate cache module: {}", m.name));
        }
        mod_names.push(m.name.as_str());
    }
    let mut deps_sorted: Vec<Vec<&str>> = Vec::with_capacity(modules.len());
    for (i, m) in modules.iter().enumerate() {
        let mut seen = HashSet::with_capacity(m.dependencies.len());
        let mut ds: Vec<&str> = Vec::with_capacity(m.dependencies.len());
        for d in &m.dependencies {
            if d != &m.name && seen.insert(d.as_str()) {
                ds.push(d.as_str());
            }
        }
        ds.sort_unstable();
        for &d in &ds {
            if let Some(&dep_idx) = names.get(d) {
                if dep_idx >= i {
                    return Err(format!("Cache dependency {} must precede {}", d, m.name));
                }
            }
        }
        deps_sorted.push(ds);
    }

    let context_key = ck_hash(
        "context",
        vec![
            serde_json::json!([
                t.phpursVersion, t.pboVersion, t.backend, t.nodeVersion,
                t.v8Version, t.platform, t.arch
            ]),
            serde_json::json!([
                o.cwd, o.outputDir, o.ffiRoots, o.emitModules, o.emitBundle,
                o.mainModule, o.autoloadPath, o.rewriteLimit, o.devMode
            ]),
            serde_json::json!(ctx.directives),
            serde_json::json!(mod_names),
        ],
    );
    let mut prefix = ck_hash("prefix-start", vec![serde_json::json!(&context_key)]);
    let mut completed: HashMap<&str, String> = HashMap::with_capacity(modules.len());
    let mut key_vals: Vec<ModuleKey> = Vec::with_capacity(modules.len());
    for (i, m) in modules.iter().enumerate() {
        let ffi = &m.foreignInput;
        let local_key = ck_hash(
            "input",
            vec![
                serde_json::json!(&m.name),
                serde_json::json!(&m.coreFn),
                serde_json::json!([ffi.kind, ffi.path, ffi.content]),
            ],
        );
        let dep_pairs: Vec<serde_json::Value> = deps_sorted[i]
            .iter()
            .map(|&d| match completed.get(d) {
                Some(prev) => serde_json::json!([d, prev]),
                None => serde_json::json!([d, serde_json::Value::Null]),
            })
            .collect();
        let mod_key = ck_hash(
            "module",
            vec![
                serde_json::json!(&context_key),
                serde_json::json!(&local_key),
                serde_json::json!(&prefix),
                serde_json::Value::Array(dep_pairs),
            ],
        );
        completed.insert(m.name.as_str(), mod_key.clone());
        prefix = ck_hash(
            "prefix-step",
            vec![
                serde_json::json!(&prefix),
                serde_json::json!(&m.name),
                serde_json::json!(&mod_key),
            ],
        );
        key_vals.push(ModuleKey {
            key: mod_key,
            name: m.name.clone(),
        });
    }
    let plan_key = ck_hash(
        "plan",
        vec![serde_json::json!(&context_key), serde_json::json!(&prefix)],
    );
    Ok(KeyPlan {
        context: context_key,
        key: plan_key,
        modules: key_vals,
    })
}
