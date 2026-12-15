use purust_core::Value;

pub fn refEq(a: &Value, b: &Value) -> bool {
    let ra = a.resolve();
    let rb = b.resolve();
    if let (Some(pa), Some(pb)) = (ra.ptr_identity(), rb.ptr_identity()) {
        return pa == pb;
    }
    match (ra, rb) {
        (Value::Unit, Value::Unit) | (Value::Null, Value::Null) => true,
        (Value::Int(x), Value::Int(y)) => x == y,
        (Value::Number(x), Value::Number(y)) => x.to_bits() == y.to_bits(),
        (Value::Bool(x), Value::Bool(y)) => x == y,
        (Value::Char(x), Value::Char(y)) => x == y,
        (Value::SharedString(x), Value::SharedString(y)) => x.as_str() == y.as_str(),
        (Value::String(x), Value::String(y)) => x == y,
        _ => false,
    }
}
