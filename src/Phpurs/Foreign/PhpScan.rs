pub fn rawLen(s: &str) -> i64 {
    s.len() as i64
}

pub fn rawCodeAt(s: &str, i: i64) -> i64 {
    let b = s.as_bytes();
    if i < 0 || (i as usize) >= b.len() {
        -1
    } else {
        b[i as usize] as i64
    }
}

pub fn rawSlice(s: &str, start: i64, end: i64) -> String {
    let n = s.len() as i64;
    let st = start.max(0) as usize;
    let en = end.min(n) as usize;
    if st >= en {
        return String::new();
    }
    if s.is_char_boundary(st) && s.is_char_boundary(en) {
        s[st..en].to_owned()
    } else {
        String::from_utf8_lossy(&s.as_bytes()[st..en]).into_owned()
    }
}
