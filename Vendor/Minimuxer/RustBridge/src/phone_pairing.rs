//! RPPairing host: generates a pairing file in-process, as StikPair does.
//!
//! mDNS advertising is done in Swift, which avoids needing the iOS multicast
//! entitlement: before `accept()`, the service ID, port and TXT records are
//! passed to Swift through the `ready` callback. Needs Local Network permission
//! and Developer Mode, not the tunnel.

use std::ffi::{c_char, c_void, CStr, CString};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::ptr;
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc, Mutex, OnceLock,
};
use std::time::Duration;

use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket,
};
use tokio::net::TcpListener;

static NEXT_CANCEL_TOKEN: AtomicU64 = AtomicU64::new(1);
static CANCEL_TOKENS: OnceLock<Mutex<HashMap<u64, Arc<AtomicBool>>>> = OnceLock::new();
const DISCOVERY_TIMEOUT_SECS: u64 = 180;
const CONFIRMATION_TIMEOUT_SECS: u64 = 120;
const HOST_TIMEOUT_SECS: u64 = DISCOVERY_TIMEOUT_SECS + CONFIRMATION_TIMEOUT_SECS + 10;

fn cancel_tokens() -> &'static Mutex<HashMap<u64, Arc<AtomicBool>>> {
    CANCEL_TOKENS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn create_cancel_token() -> u64 {
    let token = NEXT_CANCEL_TOKEN.fetch_add(1, Ordering::Relaxed);
    cancel_tokens()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(token, Arc::new(AtomicBool::new(false)));
    token
}

pub fn cancel_host(token: u64) {
    if let Some(cancelled) = cancel_tokens()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(&token)
    {
        cancelled.store(true, Ordering::Release);
    }
}

pub fn free_cancel_token(token: u64) {
    cancel_tokens()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .remove(&token);
}

fn cstr(value: impl AsRef<str>) -> *mut c_char {
    CString::new(value.as_ref()).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

unsafe fn opt_str(value: *const c_char, fallback: &str) -> String {
    if value.is_null() {
        return fallback.to_string()
    }
    CStr::from_ptr(value).to_str().unwrap_or(fallback).to_string()
}

pub type ReadyCb = Option<
    extern "C" fn(
        ctx: *mut c_void,
        service_id: *const c_char,
        port: u16,
        txt_keys: *const *const c_char,
        txt_vals: *const *const c_char,
        txt_count: usize,
    ),
>;

pub type PinCb = Option<extern "C" fn(pin: *const c_char, ctx: *mut c_void)>;

#[repr(C)]
pub struct PairResult {
    pub error: *mut c_char,
    pub device_name: *mut c_char,
    pub device_model: *mut c_char,
    pub device_udid: *mut c_char,
    pub pairing_file_path: *mut c_char,
    pub host_alt_irk_hex: *mut c_char,
}

impl PairResult {
    fn empty() -> Self {
        Self {
            error: ptr::null_mut(),
            device_name: ptr::null_mut(),
            device_model: ptr::null_mut(),
            device_udid: ptr::null_mut(),
            pairing_file_path: ptr::null_mut(),
            host_alt_irk_hex: ptr::null_mut(),
        }
    }
}

struct Callbacks {
    ready: ReadyCb,
    pin: PinCb,
    ctx: *mut c_void,
}
unsafe impl Send for Callbacks {}

/// Bind a listener, hand the advertising details to Swift, wait for the device,
/// drive pairing through `pin_cb`, and write the pairing file to `out_path`.
///
/// # Safety
/// All `*const c_char` args must be null or valid C strings; `out` must be a
/// valid, writable `PairResult`.
#[allow(clippy::too_many_arguments)]
pub unsafe fn run_host(
    bind_addr: *const c_char,
    port: u16,
    name: *const c_char,
    model: *const c_char,
    out_path: *const c_char,
    cancel_token: u64,
    host_alt_irk_hex: *const c_char,
    ready_cb: ReadyCb,
    pin_cb: PinCb,
    ctx: *mut c_void,
    out: *mut PairResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = PairResult::empty();

    let cancelled = cancel_tokens()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(&cancel_token)
        .cloned();
    let Some(cancelled) = cancelled else {
        (*out).error = cstr("pairing cancellation token is unavailable");
        return 4;
    };

    let bind_addr = opt_str(bind_addr, "0.0.0.0");
    let name = opt_str(name, "SideInstaller");
    let model = opt_str(model, "Mac17,7");
    let out_path = opt_str(out_path, "rp_pairing_file.plist");
    let saved_alt_irk = parse_alt_irk(&opt_str(host_alt_irk_hex, ""));
    let cbs = Callbacks { ready: ready_cb, pin: pin_cb, ctx };

    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            (*out).error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    let outcome = rt.block_on(async {
        tokio::select! {
            biased;
            _ = wait_for_cancellation(cancelled.clone()) => HostRunOutcome::Cancelled,
            _ = tokio::time::sleep(Duration::from_secs(HOST_TIMEOUT_SECS)) => HostRunOutcome::Finished(Err(HostRunError::TimedOut)),
            result = run(bind_addr, port, name, model, out_path, saved_alt_irk, cbs) => {
                HostRunOutcome::Finished(result)
            }
        }
    });
    match outcome {
        HostRunOutcome::Finished(Ok(res)) => {
            (*out).device_name = cstr(res.name);
            (*out).device_model = cstr(res.model);
            (*out).device_udid = cstr(res.udid);
            (*out).pairing_file_path = cstr(res.path);
            (*out).host_alt_irk_hex = cstr(res.host_alt_irk_hex);
            0
        }
        HostRunOutcome::Finished(Err(HostRunError::Failed(e))) => {
            (*out).error = cstr(e);
            1
        }
        HostRunOutcome::Cancelled => {
            (*out).error = cstr("phone pairing cancelled");
            2
        }
        HostRunOutcome::Finished(Err(HostRunError::TimedOut)) => {
            (*out).error = cstr("phone pairing timed out");
            3
        }
    }
}

enum HostRunOutcome {
    Finished(Result<Paired, HostRunError>),
    Cancelled,
}

enum HostRunError {
    TimedOut,
    Failed(String),
}

impl From<String> for HostRunError {
    fn from(message: String) -> Self {
        Self::Failed(message)
    }
}

async fn wait_for_cancellation(cancelled: Arc<AtomicBool>) {
    loop {
        if cancelled.load(Ordering::Acquire) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

struct Paired {
    name: String,
    model: String,
    udid: String,
    path: String,
    host_alt_irk_hex: String,
}

#[allow(clippy::too_many_arguments)]
async fn run(
    bind_addr: String,
    port: u16,
    name: String,
    model: String,
    out_path: String,
    saved_alt_irk: Option<[u8; 16]>,
    cbs: Callbacks,
) -> Result<Paired, HostRunError> {
    log::info!("RPPairing: binding listener on {bind_addr}:{port}");
    let ip: IpAddr = bind_addr.parse().unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
    let listener = TcpListener::bind(SocketAddr::new(ip, port))
        .await
        .map_err(|e| format!("failed to bind {bind_addr}:{port}: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("no local addr: {e}"))?
        .port();
    log::info!("RPPairing: listening on port {port}");

    // Reuse the host identity (key pair and altIRK) across pairings:
    //
    // - The Bonjour `authTag` is derived from `alt_irk`; a new one each run
    //   means an already-paired device won't recognize this host.
    // - Pairing files already written into other apps (SideStore, Feather,
    //   StikDebug) use this Ed25519 key pair. A new key would invalidate them.
    //
    // Re-pairing with the same key works like a Mac re-pairing: the device
    // replaces its record for this identifier, and existing files stay valid.
    let mut pairing_file = match RpPairingFile::read_from_file(&out_path).await {
        Ok(mut existing) => {
            // Clear the previous device's altIRK so pairing with a different
            // iPhone doesn't inherit it.
            existing.alt_irk = None;
            log::info!(
                "RPPairing: reusing the host key pair from {out_path} — files already placed in other apps stay valid"
            );
            existing
        }
        Err(_) => {
            log::info!("RPPairing: no reusable host key pair at {out_path}; generating one");
            RpPairingFile::generate(&name)
        }
    };
    let mut host_info = PairableHostInfo::generate(&name, &model);
    if let Some(alt_irk) = saved_alt_irk {
        host_info.alt_irk = alt_irk;
        log::info!("RPPairing: reusing this host's stored altIRK, so the device knows us");
    }
    let host_alt_irk = host_info.alt_irk;
    let service_identifier = pairing_file.identifier.clone();

    log::info!("RPPairing: advertising service {service_identifier}");
    emit_ready(&cbs, &service_identifier, port, &host_info);

    log::info!("RPPairing: MILESTONE waiting for a device to connect on advertised port {port}…");
    let (stream, peer_addr) =
        tokio::time::timeout(Duration::from_secs(DISCOVERY_TIMEOUT_SECS), listener.accept())
            .await
            .map_err(|_| HostRunError::TimedOut)?
            .map_err(|e| format!("accept failed: {e}"))?;
    log::info!("RPPairing: MILESTONE device connected on advertised port (from {peer_addr})");

    let socket = RpPairingSocket::new_device(stream);
    let mut host = PairableHost::new(socket, host_info);

    let peer = tokio::time::timeout(
        Duration::from_secs(CONFIRMATION_TIMEOUT_SECS),
        host.accept(&mut pairing_file, move |pin| async move {
            log::info!("RPPairing: MILESTONE PIN issued");
            if let Some(cb) = cbs.pin {
                if let Ok(c) = CString::new(pin) {
                    cb(c.as_ptr(), cbs.ctx);
                }
            }
        }),
    )
    .await
    .map_err(|_| HostRunError::TimedOut)?
    .map_err(|e| format!("pairing failed: {e}"))?;
    log::info!(
        "RPPairing: MILESTONE handshake complete (PIN accepted): {} ({})",
        peer.name,
        peer.model
    );

    pairing_file
        .write_to_file(&out_path)
        .await
        .map_err(|e| format!("failed to write pairing file: {e}"))?;

    // Connect needs this file, so fail loudly if it's missing or empty.
    let size = tokio::fs::metadata(&out_path)
        .await
        .map(|m| m.len())
        .unwrap_or(0);
    if size == 0 {
        return Err(HostRunError::Failed(format!(
            "RPPairing handshake completed but pairing file at {out_path} is missing or zero bytes"
        )));
    }
    log::info!("RPPairing: MILESTONE pairing file written: {out_path} ({size} bytes)");

    Ok(Paired {
        name: peer.name,
        model: peer.model,
        udid: peer.remotepairing_udid,
        path: out_path,
        host_alt_irk_hex: hex(&host_alt_irk),
    })
}

/// Parse the 32-character hex altIRK returned by a previous `run_host`. Invalid
/// input returns None, and a new altIRK is generated (the device just won't
/// recognize this host).
fn parse_alt_irk(hex: &str) -> Option<[u8; 16]> {
    if hex.len() != 32 {
        return None;
    }
    let mut out = [0u8; 16];
    for (i, byte) in out.iter_mut().enumerate() {
        *byte = u8::from_str_radix(hex.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

fn hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn emit_ready(cbs: &Callbacks, service_id: &str, port: u16, host_info: &PairableHostInfo) {
    let Some(cb) = cbs.ready else { return };

    let records = host_info.mdns_txt_records(service_id);
    let mut keys: Vec<CString> = Vec::with_capacity(records.len());
    let mut vals: Vec<CString> = Vec::with_capacity(records.len());
    for (k, v) in &records {
        keys.push(CString::new(k.as_str()).unwrap_or_default());
        vals.push(CString::new(v.as_str()).unwrap_or_default());
    }
    let key_ptrs: Vec<*const c_char> = keys.iter().map(|s| s.as_ptr()).collect();
    let val_ptrs: Vec<*const c_char> = vals.iter().map(|s| s.as_ptr()).collect();

    let Ok(id_c) = CString::new(service_id) else { return };
    cb(
        cbs.ctx,
        id_c.as_ptr(),
        port,
        key_ptrs.as_ptr(),
        val_ptrs.as_ptr(),
        records.len(),
    );
}

/// Free the heap strings inside a `PairResult`.
///
/// # Safety
/// `r` must be null or a `PairResult` previously populated by `run_host`.
pub unsafe fn result_free(r: *mut PairResult) {
    if r.is_null() {
        return;
    }
    for p in [
        (*r).error,
        (*r).device_name,
        (*r).device_model,
        (*r).device_udid,
        (*r).pairing_file_path,
        (*r).host_alt_irk_hex,
    ] {
        if !p.is_null() {
            drop(CString::from_raw(p));
        }
    }
    *r = PairResult::empty();
}

#[cfg(test)]
mod tests {
    use super::{cancel_host, cancel_tokens, create_cancel_token, free_cancel_token};
    use std::sync::atomic::Ordering;

    #[test]
    fn cancellation_token_is_shared_with_the_running_host() -> Result<(), &'static str> {
        let token = create_cancel_token();
        let flag = cancel_tokens()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&token)
            .cloned()
            .ok_or("new cancellation token is registered")?;

        assert!(!flag.load(Ordering::Acquire));
        cancel_host(token);
        assert!(flag.load(Ordering::Acquire));

        free_cancel_token(token);
        assert!(!cancel_tokens()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .contains_key(&token));
        Ok(())
    }
}
