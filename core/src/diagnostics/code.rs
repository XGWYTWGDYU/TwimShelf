//! A short, stable name for what went wrong: error messages are in the user's language and change,
//! codes can be counted and searched for.

pub fn of(e: &anyhow::Error) -> String {
    for c in e.chain() {
        if let Some(f) = c.downcast_ref::<crate::download::Failure>() { return format!("DOWNLOAD_{}", f.0.code().to_uppercase()); }
        if let Some(a) = c.downcast_ref::<crate::ai::error::AiError>() { return format!("AI_{}", screaming(&format!("{:?}", a.kind))); }
        if c.is::<crate::download::protected::ProtectedError>() { return format!("DOWNLOAD_{}", crate::download::FailReason::of(e).code().to_uppercase()); }
        if let Some(d) = c.downcast_ref::<rusqlite::Error>() {
            use rusqlite::ErrorCode as C;
            return match d.sqlite_error_code() {
                Some(C::DatabaseBusy | C::DatabaseLocked) => "DB_LOCKED",
                Some(C::DatabaseCorrupt | C::NotADatabase) => "DB_CORRUPT",
                Some(C::DiskFull) => "DB_FULL",
                Some(C::ReadOnly | C::PermissionDenied | C::CannotOpen) => "DB_ACCESS",
                Some(C::ConstraintViolation) => "DB_CONSTRAINT",
                Some(C::SystemIoFailure) => "DB_IO",
                _ => "DB_OTHER",
            }.into();
        }
        if let Some(n) = c.downcast_ref::<reqwest::Error>() {
            return if let Some(s) = n.status() { format!("NET_HTTP_{}", s.as_u16()) }
                else if n.is_timeout() { "NET_TIMEOUT".into() }
                else if n.is_connect() { "NET_CONNECT".into() }
                else { "NET_OTHER".into() };
        }
        if let Some(i) = c.downcast_ref::<std::io::Error>() {
            use std::io::ErrorKind as K;
            return match i.kind() {
                K::NotFound => "IO_NOT_FOUND",
                K::PermissionDenied => "IO_DENIED",
                K::StorageFull => "IO_FULL",
                K::TimedOut => "IO_TIMEOUT",
                K::UnexpectedEof => "IO_TRUNCATED",
                K::ConnectionRefused | K::ConnectionReset | K::ConnectionAborted | K::BrokenPipe | K::NotConnected => "NET_CONNECT",
                _ => "IO_OTHER",
            }.into();
        }
        if c.is::<zip::result::ZipError>() { return "ARCHIVE_INVALID".into(); }
        if c.is::<serde_json::Error>() { return "DATA_INVALID".into(); }
    }
    "OTHER".into()
}

/// `RateLimited` → `RATE_LIMITED`; what a variant carries is left out.
fn screaming(s: &str) -> String {
    let mut out = String::new();
    for c in s.chars().take_while(|c| c.is_ascii_alphanumeric()) {
        if c.is_ascii_uppercase() && !out.is_empty() { out.push('_'); }
        out.push(c.to_ascii_uppercase());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn codes_look_through_context() {
        let io = anyhow::Error::from(std::io::Error::from(std::io::ErrorKind::NotFound)).context("opening the file");
        assert_eq!(of(&io), "IO_NOT_FOUND");
        assert_eq!(of(&crate::download::fail(crate::download::FailReason::RateLimited, "x")), "DOWNLOAD_RATE_LIMITED");
        let db = rusqlite::Connection::open_in_memory().unwrap().execute("nonsense", []).unwrap_err();
        assert_eq!(of(&db.into()), "DB_OTHER");
        assert_eq!(of(&anyhow::anyhow!("x")), "OTHER");
        assert_eq!(screaming("RateLimited { a: 1 }"), "RATE_LIMITED");
    }
}
