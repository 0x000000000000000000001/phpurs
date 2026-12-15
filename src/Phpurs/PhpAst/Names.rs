fn mangle_ident(s: &str, escape_upper: bool) -> String {
    let bytes = s.as_bytes();
    let mut needs = false;
    for &c in bytes {
        if (escape_upper && c.is_ascii_uppercase())
            || matches!(c, b'\'' | b'"' | b'$' | b'\\' | b'/')
        {
            needs = true;
            break;
        }
    }
    if !needs {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        if escape_upper && ch.is_ascii_uppercase() {
            out.push_str("maj");
            out.push(ch);
            continue;
        }
        match ch {
            '\'' => out.push_str("__prime__"),
            '"' => out.push_str("dquote"),
            '$' => out.push_str("dollar"),
            '\\' => out.push_str("bslash"),
            '/' => out.push_str("slash"),
            _ => out.push(ch),
        }
    }
    out
}

pub fn safeName(s: &str) -> String {
    mangle_ident(s, false)
}

pub fn safeFuncName(s: &str) -> String {
    mangle_ident(s, true)
}
