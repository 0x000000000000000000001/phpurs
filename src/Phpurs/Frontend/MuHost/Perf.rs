use purust_core::{Func1, Value};
use rustc_hash::FxHashMap;
use std::sync::Mutex;
use unicode_general_category::{get_general_category, GeneralCategory};

pub struct NumberResult {
    pub ok: bool,
    pub value: f64,
}

pub struct IntResult {
    pub ok: bool,
    pub value: i64,
}

struct PtrMemoInner {
    small: Vec<(usize, Value, Value)>,
    map: Option<FxHashMap<usize, (Value, Value)>>,
}

pub struct NativePtrMemo {
    inner: Mutex<PtrMemoInner>,
}

pub fn newNativePtrMemo(_cap: i64) -> NativePtrMemo {
    NativePtrMemo {
        inner: Mutex::new(PtrMemoInner {
            small: Vec::with_capacity(4),
            map: None,
        }),
    }
}

pub fn nativePtrMemoApply(m: &NativePtrMemo, f: Func1<Value, Value>, v: Value) -> Value {
    let Some(id) = v.ptr_identity() else {
        return f(v);
    };
    {
        let st = m.inner.lock().unwrap();
        if let Some(ref mp) = st.map {
            if let Some((_, val)) = mp.get(&id) {
                return val.clone();
            }
        } else {
            for (k, _, val) in &st.small {
                if *k == id {
                    return val.clone();
                }
            }
        }
    }
    let res = f(v.clone());
    let mut st = m.inner.lock().unwrap();
    if let Some(ref mut mp) = st.map {
        mp.insert(id, (v, res.clone()));
        return res;
    }
    for (k, _, val) in &mut st.small {
        if *k == id {
            *val = res.clone();
            return res;
        }
    }
    if st.small.len() < 4 {
        st.small.push((id, v, res.clone()));
        return res;
    }
    let mut mp = FxHashMap::with_capacity_and_hasher(8, Default::default());
    for (k, kv, vv) in st.small.drain(..) {
        mp.insert(k, (kv, vv));
    }
    mp.insert(id, (v, res.clone()));
    st.map = Some(mp);
    res
}

pub struct NativeStrInterner {
    by_str: Mutex<FxHashMap<String, String>>,
}

pub fn newNativeStrInterner(cap_hint: i64) -> NativeStrInterner {
    let cap = (cap_hint.max(16)) as usize;
    NativeStrInterner {
        by_str: Mutex::new(FxHashMap::with_capacity_and_hasher(cap, Default::default())),
    }
}

pub fn nativeStrIntern(m: &NativeStrInterner, s: &str) -> String {
    let mut map = m.by_str.lock().unwrap();
    if let Some(id) = map.get(s) {
        return id.clone();
    }
    let id = format!("#{}", map.len());
    map.insert(s.to_owned(), id.clone());
    id
}

pub fn joinStrings(sep: &str, xs: &[String]) -> String {
    xs.join(sep)
}

pub fn joinInts(sep: &str, xs: &[i64]) -> String {
    if xs.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(xs.len() * 4);
    use std::fmt::Write;
    let _ = write!(out, "{}", xs[0]);
    for &x in &xs[1..] {
        out.push_str(sep);
        let _ = write!(out, "{}", x);
    }
    out
}

pub fn escapeJsonString(s: &str) -> String {
    let bytes = s.as_bytes();
    if !bytes.iter().any(|&c| c < 0x20 || c == b'"' || c == b'\\') {
        return s.to_owned();
    }
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let b = c as u8;
                out.push_str("\\u00");
                out.push(HEX[(b >> 4) as usize] as char);
                out.push(HEX[(b & 0x0f) as usize] as char);
            }
            c => out.push(c),
        }
    }
    out
}

pub fn escapeLine(s: &str) -> String {
    if !s.bytes().any(|c| matches!(c, b'\\' | b'\n' | b'\r' | b'\t')) {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

pub fn unescapeLine(s: &str) -> String {
    if !s.contains('\\') {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            if let Some(n) = chars.next() {
                match n {
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    '\\' => out.push('\\'),
                    other => {
                        out.push('\\');
                        out.push(other);
                    }
                }
            } else {
                out.push('\\');
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub fn splitLines(s: &str) -> Vec<String> {
    s.split('\n').map(|p| p.to_owned()).collect()
}

pub fn parseNumberImpl(s: &str) -> NumberResult {
    match s.parse::<f64>() {
        Ok(v) if v.is_finite() => NumberResult { ok: true, value: v },
        _ => NumberResult { ok: false, value: 0.0 },
    }
}

pub fn parseHexIntImpl(s: &str) -> IntResult {
    match i64::from_str_radix(s, 16) {
        Ok(v) => IntResult { ok: true, value: v },
        Err(_) => IntResult { ok: false, value: 0 },
    }
}

pub fn charFromCode(code: i64) -> char {
    purust_core::purust_char_from_code_unit((code & 0xFFFF) as u16)
}

pub struct NativeCodePoints {
    ascii: Option<String>,
    cps: Vec<u32>,
}

pub fn newNativeCodePoints(s: &purust_core::RawString) -> NativeCodePoints {
    let raw = s.as_str();
    if raw.is_ascii() {
        return NativeCodePoints {
            ascii: Some(raw.to_owned()),
            cps: Vec::new(),
        };
    }
    let units: Vec<u16> = raw.chars().map(purust_core::purust_char_to_code_unit).collect();
    let mut cps = Vec::with_capacity(units.len());
    let mut i = 0;
    while i < units.len() {
        let u = units[i] as u32;
        if (0xD800..=0xDBFF).contains(&u) && i + 1 < units.len() {
            let lo = units[i + 1] as u32;
            if (0xDC00..=0xDFFF).contains(&lo) {
                cps.push(0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00));
                i += 2;
                continue;
            }
        }
        cps.push(u);
        i += 1;
    }
    NativeCodePoints { ascii: None, cps }
}

pub fn nativeCodePointsArray(ncp: &NativeCodePoints) -> Vec<i64> {
    if let Some(ref s) = ncp.ascii {
        s.as_bytes().iter().map(|&b| b as i64).collect()
    } else {
        ncp.cps.iter().map(|&c| c as i64).collect()
    }
}

fn encode_cps_to_raw(cps: &[u32]) -> purust_core::RawString {
    let mut out = String::with_capacity(cps.len() * 2);
    for &cp in cps {
        if cp <= 0xFFFF {
            out.push(purust_core::purust_char_from_code_unit(cp as u16));
        } else if let Some(ch) = char::from_u32(cp) {
            let mut buf = [0u16; 2];
            for &mut u in ch.encode_utf16(&mut buf) {
                out.push(purust_core::purust_char_from_code_unit(u));
            }
        }
    }
    purust_core::RawString::from(out)
}

pub fn nativeCodePointsSlice(
    ncp: &NativeCodePoints,
    start: i64,
    end: i64,
) -> purust_core::RawString {
    let n = if let Some(ref s) = ncp.ascii {
        s.len() as i64
    } else {
        ncp.cps.len() as i64
    };
    let st = start.max(0) as usize;
    let en = end.min(n) as usize;
    if st >= en {
        return purust_core::RawString::from(String::new());
    }
    if let Some(ref s) = ncp.ascii {
        purust_core::RawString::from(s[st..en].to_owned())
    } else {
        encode_cps_to_raw(&ncp.cps[st..en])
    }
}

pub fn codePointsToString(cps: &[i64]) -> purust_core::RawString {
    if cps.is_empty() {
        return purust_core::RawString::from(String::new());
    }
    if cps.iter().all(|&cp| (0..0x80).contains(&cp)) {
        let bytes: Vec<u8> = cps.iter().map(|&cp| cp as u8).collect();
        return purust_core::RawString::from(unsafe { String::from_utf8_unchecked(bytes) });
    }
    let u32s: Vec<u32> = cps.iter().map(|&cp| cp.max(0) as u32).collect();
    encode_cps_to_raw(&u32s)
}

pub fn isUnicodeLower(cp: i64) -> bool {
    let Some(ch) = char::from_u32(cp as u32) else { return false; };
    matches!(
        get_general_category(ch),
        GeneralCategory::LowercaseLetter
            | GeneralCategory::ModifierLetter
            | GeneralCategory::OtherLetter
    )
}

pub fn isUnicodeUpper(cp: i64) -> bool {
    let Some(ch) = char::from_u32(cp as u32) else { return false; };
    matches!(
        get_general_category(ch),
        GeneralCategory::UppercaseLetter | GeneralCategory::TitlecaseLetter
    )
}

pub fn isUnicodeOp(cp: i64) -> bool {
    let Some(ch) = char::from_u32(cp as u32) else { return false; };
    matches!(
        get_general_category(ch),
        GeneralCategory::MathSymbol
            | GeneralCategory::CurrencySymbol
            | GeneralCategory::ModifierSymbol
            | GeneralCategory::OtherSymbol
            | GeneralCategory::ConnectorPunctuation
            | GeneralCategory::DashPunctuation
            | GeneralCategory::OpenPunctuation
            | GeneralCategory::ClosePunctuation
            | GeneralCategory::InitialPunctuation
            | GeneralCategory::FinalPunctuation
            | GeneralCategory::OtherPunctuation
    )
}
