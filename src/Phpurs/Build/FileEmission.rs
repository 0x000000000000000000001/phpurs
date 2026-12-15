use purust_core::{PurustExceptionError, Value};
use std::sync::Arc;

pub fn Phpurs_Build_FileEmission_isMissingFile(err: Value) -> bool {
    let msg = if let Value::Class(ref payload) = *err.resolve() {
        if let Some(e) = payload.downcast_ref::<Arc<PurustExceptionError>>() {
            e.message.clone()
        } else if let Some(e) = payload.downcast_ref::<PurustExceptionError>() {
            e.message.clone()
        } else {
            String::new()
        }
    } else {
        String::new()
    };
    msg.contains("ENOENT")
        || msg.contains("No such file or directory")
        || msg.contains("no such file or directory")
}

pub fn Phpurs_Build_FileEmission_mkdirAndWriteIfChanged(
    dir: purust_core::PursString,
    file_path: purust_core::PursString,
    contents: purust_core::PursString,
) -> Value {
    Value::Func1(purust_core::Func1::Shared(Arc::new(move |_| {
        let dir_s = purust_core::purust_string_to_utf8_cow(dir.as_str());
        let path_s = purust_core::purust_string_to_utf8_cow(file_path.as_str());
        let body_s = purust_core::purust_string_to_utf8_cow(contents.as_str());
        let next = body_s.as_bytes();
        match std::fs::metadata(path_s.as_ref()) {
            Ok(meta) => {
                if meta.is_file() && meta.len() == next.len() as u64 {
                    if let Ok(prev) = std::fs::read(path_s.as_ref()) {
                        if prev == next {
                            return Value::Unit;
                        }
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                std::fs::create_dir_all(dir_s.as_ref()).expect("mkdirAll failed");
            }
            Err(e) => panic!("{e}"),
        }
        std::fs::write(path_s.as_ref(), next).expect("writeFile failed");
        Value::Unit
    })))
}
