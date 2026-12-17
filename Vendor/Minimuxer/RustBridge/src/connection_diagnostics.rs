//! Bounded RSD lifecycle events, never protocol payloads.
use std::{collections::VecDeque, ffi::CString, os::raw::c_char, sync::{Mutex, Once}};
struct ConnectionLogger;
static LOGGER: ConnectionLogger = ConnectionLogger;
static INIT: Once = Once::new();
static RECORDS: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());
impl log::Log for ConnectionLogger {
    fn enabled(&self, m: &log::Metadata<'_>) -> bool {
        m.level() <= log::Level::Info && m.target().ends_with("idevice_support::rsd")
    }
    fn log(&self, r: &log::Record<'_>) {
        if !self.enabled(r.metadata()) { return; }
        let timestamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis();
        let mut records = RECORDS.lock().unwrap_or_else(|p| p.into_inner());
        if records.len() >= 256 { records.pop_front(); }
        records.push_back(format!("{timestamp} {} {}", r.level(), r.args()));
    }
    fn flush(&self) {}
}
#[no_mangle]
pub extern "C" fn rust_bridge_connection_log_initialize() {
    INIT.call_once(|| {
        if log::set_logger(&LOGGER).is_ok() { log::set_max_level(log::LevelFilter::Info); }
    });
}
#[no_mangle]
pub extern "C" fn rust_bridge_connection_log_drain() -> *mut c_char {
    let mut records = RECORDS.lock().unwrap_or_else(|p| p.into_inner());
    if records.is_empty() { return std::ptr::null_mut(); }
    let text = records.drain(..).collect::<Vec<_>>().join("\n");
    CString::new(text).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}
