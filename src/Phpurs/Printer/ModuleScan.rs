pub fn Phpurs_Printer_ModuleScan_rawLen(s: purust_core::PursString) -> i64 {
    s.as_str().len() as i64
}

pub fn Phpurs_Printer_ModuleScan_rawCodeAt(s: purust_core::PursString, i: i64) -> i64 {
    let b = s.as_str().as_bytes();
    if i < 0 || (i as usize) >= b.len() {
        -1
    } else {
        b[i as usize] as i64
    }
}

pub fn Phpurs_Printer_ModuleScan_rawIndexOfByte(
    s: purust_core::PursString,
    needle: i64,
    start: i64,
) -> i64 {
    let b = s.as_str().as_bytes();
    let st = start.max(0) as usize;
    if st >= b.len() || !(0..=255).contains(&needle) {
        return -1;
    }
    let target = needle as u8;
    match b[st..].iter().position(|&x| x == target) {
        Some(rel) => (st + rel) as i64,
        None => -1,
    }
}

pub fn Phpurs_Printer_ModuleScan_rawSlice(
    s: purust_core::PursString,
    start: i64,
    end: i64,
) -> purust_core::PursString {
    let raw = s.as_str();
    let n = raw.len() as i64;
    let st = start.max(0) as usize;
    let en = end.min(n) as usize;
    if st >= en {
        return purust_core::PursString::EMPTY;
    }
    if raw.is_char_boundary(st) && raw.is_char_boundary(en) {
        s.slice_bytes(st, en)
    } else {
        purust_core::PursString::from_std_string(
            String::from_utf8_lossy(&raw.as_bytes()[st..en]).into_owned(),
        )
    }
}
