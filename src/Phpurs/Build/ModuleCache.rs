use purust_core::Value;

pub fn persistentCacheSupported() -> bool {
    false
}

pub fn nativeCacheSupported() -> bool {
    true
}

pub fn loadModuleStateImpl(
    _just: Value,
    nothing: Value,
    _dir: &str,
    _mod_name: &str,
    _key: &str,
) -> Value {
    nothing
}

pub fn saveModuleStateImpl(_dir: &str, _key: &str, _state: Value) -> bool {
    false
}
