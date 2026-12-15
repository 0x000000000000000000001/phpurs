pub fn Phpurs_Printer_Expr_showInt32Impl(i: i64) -> purust_core::PursString {
    purust_core::PursString::from_std_string((i as i32 as i64).to_string())
}

// Escape characters special inside PHP double-quoted literals, emitting lone
// UTF-16 surrogates as WTF-8 \xHH\xHH\xHH bytes (matching Expr.js and Expr.go).
pub fn Phpurs_Printer_Expr_escapePhpStringImpl(
    s: purust_core::PursString,
) -> purust_core::PursString {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let raw = s.as_str();
    if s.is_ascii_fast() {
        let bytes = raw.as_bytes();
        let mut needs = false;
        for &b in bytes {
            if matches!(b, b'"' | b'\\' | b'$') {
                needs = true;
                break;
            }
        }
        if !needs {
            return s;
        }
        let mut out = String::with_capacity(bytes.len() + 8);
        for &b in bytes {
            match b {
                b'"' => out.push_str("\\\""),
                b'\\' => out.push_str("\\\\"),
                b'$' => out.push_str("\\$"),
                _ => out.push(b as char),
            }
        }
        return purust_core::PursString::from_std_string(out);
    }
    let units: Vec<u16> = raw.chars().map(purust_core::purust_char_to_code_unit).collect();
    let mut out = String::with_capacity(raw.len() + 16);
    let mut i = 0usize;
    while i < units.len() {
        let u = units[i];
        match u {
            0x22 => {
                out.push_str("\\\"");
                i += 1;
            }
            0x5C => {
                out.push_str("\\\\");
                i += 1;
            }
            0x24 => {
                out.push_str("\\$");
                i += 1;
            }
            0xD800..=0xDBFF => {
                if i + 1 < units.len() && (0xDC00..=0xDFFF).contains(&units[i + 1]) {
                    // Valid surrogate pair: keep as 2 internal code units (renders as 4-byte UTF-8)
                    out.push(purust_core::purust_char_from_code_unit(u));
                    out.push(purust_core::purust_char_from_code_unit(units[i + 1]));
                    i += 2;
                } else {
                    let b0 = (0xE0 | (u >> 12)) as u8;
                    let b1 = (0x80 | ((u >> 6) & 0x3F)) as u8;
                    let b2 = (0x80 | (u & 0x3F)) as u8;
                    for b in [b0, b1, b2] {
                        out.push_str("\\x");
                        out.push(HEX[(b >> 4) as usize] as char);
                        out.push(HEX[(b & 0x0F) as usize] as char);
                    }
                    i += 1;
                }
            }
            0xDC00..=0xDFFF => {
                let b0 = (0xE0 | (u >> 12)) as u8;
                let b1 = (0x80 | ((u >> 6) & 0x3F)) as u8;
                let b2 = (0x80 | (u & 0x3F)) as u8;
                for b in [b0, b1, b2] {
                    out.push_str("\\x");
                    out.push(HEX[(b >> 4) as usize] as char);
                    out.push(HEX[(b & 0x0F) as usize] as char);
                }
                i += 1;
            }
            _ => {
                out.push(purust_core::purust_char_from_code_unit(u));
                i += 1;
            }
        }
    }
    purust_core::PursString::from_std_string(out)
}
