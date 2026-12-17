use idevice::{
    heartbeat::HeartbeatClient,
    remote_pairing::{RemotePairingClient, RpPairingSocket},
    rsd::RsdHandshake,
    IdeviceError, RsdService,
};

use log::{error, info, warn};

use std::{
    cell::Cell,
    future::Future,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV6},
    sync::{Mutex, MutexGuard, OnceLock},
    time::Duration,
};

type RsdAdapter = idevice::tcp::handle::AdapterHandle;

/// 设备 RemotePairing 服务的默认端口（`_remotepairing._tcp` 未发现到时的回退）。
///
/// 设备可能把该服务挂在别的端口上（iOS 不保证固定）⇒ Swift 侧会用 Bonjour
/// 重查并经 `set_remote_pairing_port` 写入；这里只做回退。
pub(crate) const DEFAULT_REMOTE_PAIRING_PORT: u16 = 49152;

pub struct CachedRsdConnection {
    pub adapter: RsdAdapter,
    pub handshake: RsdHandshake,
    generation: u64,
}

struct PairingState {
    file: Option<idevice::remote_pairing::RpPairingFile>,
    generation: u64,
    /// rpp 配对文件原文（plist），供 CoreDevice 隧道的 lockdown 配对解析使用
    raw: Option<String>,
    /// RemotePairing 服务端口；见 `DEFAULT_REMOTE_PAIRING_PORT`。
    port: u16,
    /// RemotePairing 目标主机（任意隧道 IP）；`None` 时回退 10.7.0.1。
    host: Option<SocketAddr>,
}

static RPPAIRING_STATE: OnceLock<Mutex<PairingState>> = OnceLock::new();
static RPPAIRING_RSD_CONNECTION: OnceLock<Mutex<Option<CachedRsdConnection>>> = OnceLock::new();

fn pairing_state() -> &'static Mutex<PairingState> {
    RPPAIRING_STATE.get_or_init(|| {
        Mutex::new(PairingState {
            file: None,
            generation: 0,
            raw: None,
            port: DEFAULT_REMOTE_PAIRING_PORT,
            host: None,
        })
    })
}

fn connection_state() -> &'static Mutex<Option<CachedRsdConnection>> {
    RPPAIRING_RSD_CONNECTION.get_or_init(|| Mutex::new(None))
}

/// RSD 创建门禁（R05：RSD 创建必须 single-flight）。
///
/// `create_rppairing_rsd_connection()` 是 async 的 —— TCP 连接、配对握手、
/// 建 TLS 隧道、RSD 握手，耗时可达数秒；而连接缓存用的是**标准库 Mutex**，
/// **await 期间锁是释放的**。因此两个并发调用会各自建一条隧道，
/// 后者覆盖前者，被丢弃的那条既不关闭也不可达：泄漏的连接 + 设备端 RSD 状态混乱。
static RSD_CREATION_GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();

const RSD_SERVICE_REQUEST_TIMEOUT: Duration = Duration::from_secs(20);

tokio::task_local! {
    // A concurrent install or a previous session must never extend this probe.
    static PHONE_LISTENER: Cell<Option<u64>>;
}

/// Keep polling the SAME request if its verified listener is still opening at
/// the normal probe deadline. Dropping the future also releases the creation gate.
pub async fn with_phone_probe_timeout<T>(
    budget_ms: u32,
    operation: impl Future<Output = Result<T, IdeviceError>>,
) -> Result<T, IdeviceError> {
    let budget = Duration::from_millis(u64::from(budget_ms.min(13_500)));
    PHONE_LISTENER.scope(Cell::new(None), async {
        let deadline = tokio::time::Instant::now() + budget;
        tokio::pin!(operation);
        let first = deadline.min(tokio::time::Instant::now() + Duration::from_secs(5));
        if let Ok(result) = tokio::time::timeout_at(first, operation.as_mut()).await {
            return result;
        }
        if first < deadline && PHONE_LISTENER.with(Cell::get) == Some(current_generation()) {
            info!("RSD connect: waiting for verified phone listener within PIN deadline");
            if let Ok(result) = tokio::time::timeout_at(deadline, operation).await {
                return result;
            }
        }
        warn!("RSD connect: phone identity probe timed out, listener pending={}", PHONE_LISTENER.with(Cell::get).is_some());
        Err(IdeviceError::Socket(io::Error::new(
            io::ErrorKind::TimedOut, "RemotePairing phone identity probe timed out",
        )))
    }).await
}

fn creation_gate() -> &'static tokio::sync::Mutex<()> {
    RSD_CREATION_GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

/// Bound cancellable RemotePairing service requests before they cross the synchronous Swift FFI.
/// A timed-out request owns its service socket; keep the shared RSD transport cached so this
/// service timeout does not reset unrelated work that already opened another service socket.
pub async fn with_rsd_service_timeout<T>(
    operation: impl Future<Output = Result<T, IdeviceError>>,
) -> Result<T, IdeviceError> {
    match tokio::time::timeout(RSD_SERVICE_REQUEST_TIMEOUT, operation).await {
        Ok(result) => result,
        Err(_) => {
            Err(IdeviceError::Socket(io::Error::new(
                io::ErrorKind::TimedOut,
                "RemotePairing service request timed out",
            )))
        }
    }
}

/// Read the feature list advertised by the current RSD handshake. CoreDevice
/// features can differ between DDIs, so callers must select the streaming
/// variant only when the connected device explicitly advertises it.
pub async fn rsd_service_supports_feature(
    service_name: &str,
    feature: &str,
) -> Result<bool, IdeviceError> {
    ensure_cached_rsd_connection().await?;
    let guard = lock_recover(connection_state(), "rsd_connection");
    let Some(connection) = guard.as_ref() else {
        return Err(IdeviceError::InvalidArgument);
    };
    Ok(connection
        .handshake
        .services
        .get(service_name)
        .and_then(|service| service.features.as_ref())
        .is_some_and(|features| features.iter().any(|candidate| candidate == feature)))
}

/// 保证缓存中存在一条与当前配对代次匹配的 RSD 连接。
///
/// 创建在门禁内串行执行；**拿到门禁后会再看一次缓存** ——
/// 等待期间先前的调用者可能已经建好了，这正是 double-checked 的关键，
/// 否则门禁只会把「两个并发创建」变成「两个顺序创建」，照样泄漏一条。
async fn ensure_cached_rsd_connection() -> Result<(), IdeviceError> {
    let _gate = creation_gate().lock().await;
    let generation = current_generation();
    {
        let mut guard = lock_recover(connection_state(), "rsd_connection");
        if let Some(connection) = guard.as_ref() {
            if connection.generation == generation {
                info!("reusing RSD connection created by a concurrent caller");
                return Ok(());
            }
            *guard = None;
        }
    }

    let connection = with_rsd_service_timeout(create_rppairing_rsd_connection()).await?;
    if current_generation() != connection.generation {
        warn!("Pairing identity changed while creating RSD connection");
        return Err(IdeviceError::UserDeniedPairing);
    }
    *lock_recover(connection_state(), "rsd_connection") = Some(connection);
    info!("RSD connection created");
    Ok(())
}

fn lock_recover<T>(mutex: &'static Mutex<T>, name: &str) -> MutexGuard<'static, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => {
            warn!("Recovering poisoned RustBridge mutex: {name}");
            poisoned.into_inner()
        }
    }
}

fn current_generation() -> u64 {
    lock_recover(pairing_state(), "pairing_state").generation
}

fn pairing_snapshot(
) -> Result<(idevice::remote_pairing::RpPairingFile, u64, u16, Option<SocketAddr>), IdeviceError> {
    let state = lock_recover(pairing_state(), "pairing_state");
    match state.file.as_ref() {
        Some(file) => Ok((file.clone(), state.generation, state.port, state.host)),
        None => Err(IdeviceError::UserDeniedPairing),
    }
}

pub fn set_rppairing_file(pairing_file_string: String) -> Result<(), IdeviceError> {
    let pairing_file =
        idevice::remote_pairing::RpPairingFile::from_bytes(pairing_file_string.as_bytes())?;

    let generation = {
        let mut state = lock_recover(pairing_state(), "pairing_state");
        state.generation = state.generation.wrapping_add(1);
        state.file = Some(pairing_file);
        state.raw = Some(pairing_file_string);
        state.generation
    };

    // A cached RSD connection is bound to the previous pairing identity. Never
    // reuse it after the pairing file changes.
    *lock_recover(connection_state(), "rsd_connection") = None;
    info!("Remote pairing file updated; generation={generation}");
    Ok(())
}

/// 主动废弃缓存的 RSD 连接（隧道可能已断、或连续服务调用失败）。
/// 下一次 connect_to_rsd_services 会重建隧道连接；
/// 没有它，Minimuxer.reset() 后的重试仍复用死连接，重试形同虚设。
pub fn invalidate_rsd_connection() {
    *lock_recover(connection_state(), "rsd_connection") = None;
    info!("RSD connection cache invalidated");
}

/// 写入 Bonjour 发现的 RemotePairing 服务端口（Swift 侧发现后调用）。
///
/// 端口一变，**已缓存的 RSD 连接就是用旧端口建的** ⇒ 必须连缓存一起作废，
/// 否则 `connect_to_rsd_services` 会继续复用那条连不上的隧道。
/// 复用与 `set_rppairing_file` 相同的杠杆：缓存按 `generation` 校验，换代即弃。
/// 端口没变则什么都不做 —— 不无谓拆掉一条已经好的连接。
pub fn set_remote_pairing_port(port: u16) {
    let changed = {
        let mut state = lock_recover(pairing_state(), "pairing_state");
        if state.port == port {
            false
        } else {
            state.port = port;
            state.generation = state.generation.wrapping_add(1);
            true
        }
    };

    if changed {
        *lock_recover(connection_state(), "rsd_connection") = None;
        info!("Remote pairing port updated to {port}; RSD connection cache invalidated");
    }
}

/// 写入任意隧道 IP（LocalDevVPN / StosVPN / 小火箭 / Loon / Surge 等）。
///
/// 主机变化同样会让已缓存的 RSD 连接失效，避免继续复用旧隧道上的会话。
fn parse_numeric_host(host: &str) -> Result<SocketAddr, IdeviceError> {
    let (literal, zone) = host.split_once('%').map_or((host, None), |(ip, zone)| (ip, Some(zone)));
    let ip = literal.parse::<IpAddr>().map_err(|_| IdeviceError::InvalidArgument)?;
    match ip {
        IpAddr::V4(_) if zone.is_some() => Err(IdeviceError::InvalidArgument),
        IpAddr::V4(ip) => Ok(SocketAddr::from((ip, 0))),
        IpAddr::V6(ip) => {
            let scope = if let Some(zone) = zone {
                if zone.is_empty() { return Err(IdeviceError::InvalidArgument); }
                if let Ok(index) = zone.parse::<u32>() { index } else {
                    extern "C" { fn if_nametoindex(name: *const std::os::raw::c_char) -> u32; }
                    let name = std::ffi::CString::new(zone).map_err(|_| IdeviceError::InvalidArgument)?;
                    let index = unsafe { if_nametoindex(name.as_ptr()) };
                    if index == 0 { return Err(IdeviceError::InvalidArgument); }
                    index
                }
            } else { 0 };
            Ok(SocketAddr::V6(SocketAddrV6::new(ip, 0, 0, scope)))
        }
    }
}

pub fn set_remote_pairing_host(host: &str) -> Result<(), IdeviceError> {
    let ip = parse_numeric_host(host)?;

    let changed = {
        let mut state = lock_recover(pairing_state(), "pairing_state");
        if state.host == Some(ip) {
            false
        } else {
            state.host = Some(ip);
            state.generation = state.generation.wrapping_add(1);
            true
        }
    };

    if changed {
        *lock_recover(connection_state(), "rsd_connection") = None;
        info!("Remote pairing host updated to {ip}; RSD connection cache invalidated");
    }
    Ok(())
}

pub async fn connect_to_rsd_services<Service: RsdService>() -> Result<Service, IdeviceError> {
    let generation = current_generation();
    {
        let mut guard = lock_recover(connection_state(), "rsd_connection");
        if let Some(connection) = guard.as_mut() {
            if connection.generation != generation {
                *guard = None;
            } else {
                match Service::connect_rsd(&mut connection.adapter, &mut connection.handshake).await {
                    Ok(service) => {
                        info!("using existing RSD connection");
                        return Ok(service);
                    }
                    Err(IdeviceError::Socket(_)) => {
                        *guard = None;
                    }
                    Err(error) => return Err(error),
                }
            }
        }
    }

    ensure_cached_rsd_connection().await?;

    let mut guard = lock_recover(connection_state(), "rsd_connection");
    let Some(connection) = guard.as_mut() else {
        return Err(IdeviceError::InvalidArgument);
    };
    Service::connect_rsd(&mut connection.adapter, &mut connection.handshake).await
}

pub async fn get_or_create_rppairing_rsd_connection(
) -> Result<MutexGuard<'static, Option<CachedRsdConnection>>, IdeviceError> {
    let generation = current_generation();
    {
        let mut guard = lock_recover(connection_state(), "rsd_connection");
        if let Some(connection) = guard.as_mut() {
            if connection.generation != generation {
                *guard = None;
            } else if HeartbeatClient::connect_rsd(
                &mut connection.adapter,
                &mut connection.handshake,
            )
            .await
            .is_ok()
            {
                info!("using existing RSD connection");
                return Ok(guard);
            } else {
                *guard = None;
            }
        }
    }

    ensure_cached_rsd_connection().await?;

    let guard = lock_recover(connection_state(), "rsd_connection");
    Ok(guard)
}

async fn create_rppairing_rsd_connection() -> Result<CachedRsdConnection, IdeviceError> {
    let (mut pairing_file, generation, port, host) = pairing_snapshot().map_err(|error| {
        error!("No remote pairing file is available");
        error
    })?;

    let mut socket_addr = host.unwrap_or(SocketAddr::from((Ipv4Addr::new(10, 7, 0, 1), 0)));
    socket_addr.set_port(port);
    info!("RSD connect: RemotePairing address={socket_addr}, generation={generation}");
    let stream = tokio::net::TcpStream::connect(socket_addr)
        .await
        .map_err(|error| {
            warn!("RSD connect: RemotePairing TCP failed at {socket_addr}: {error:?}");
            IdeviceError::Socket(error)
        })?;

    let conn = RpPairingSocket::new(stream);
    let mut rpc = RemotePairingClient::new(conn, "minimuxer");
    // Reconnection must only verify the saved identity. RemotePairingClient::connect
    // falls back to a fresh pairing on *any* verification error, hiding the cause.
    if let Err(error) = rpc.attempt_pair_verify().await {
        warn!("RSD connect: verify handshake failed at {socket_addr}, generation={generation}: {error:?}");
        return Err(error);
    }
    if let Err(error) = rpc.validate_pairing(&mut pairing_file).await {
        warn!("RSD connect: Pair Verify failed at {socket_addr}, generation={generation}: {error:?}");
        return Err(error);
    }
    info!("RSD connect: Pair Verify completed at {socket_addr}, generation={generation}");

    use idevice::remote_pairing::connect_tls_psk_tunnel_native;

    // A listener can disappear between createListener and TLS dialling. Ask for
    // one replacement only for transport failures, keeping this verified RPC.
    let mut attempt = 0;
    let tunnel = loop {
        attempt += 1;
        let tunnel_port = rpc.create_tcp_listener().await.map_err(|error| {
            warn!("RSD connect: createListener failed, generation={generation}: {error:?}");
            error
        })?;
        let mut tunnel_addr = socket_addr;
        tunnel_addr.set_port(tunnel_port);
        let phone_probe = PHONE_LISTENER.try_with(|state| state.set(Some(generation))).is_ok();
        if phone_probe && attempt == 2 {
            // The replacement port may be advertised just before it accepts TCP.
            tokio::time::sleep(Duration::from_millis(150)).await;
            if current_generation() != generation {
                return Err(IdeviceError::Socket(io::ErrorKind::ConnectionAborted.into()));
            }
        }
        info!("RSD connect: listener={tunnel_addr}, attempt={attempt}, generation={generation}");
        let mut stage = "TCP";
        let result = tokio::time::timeout(Duration::from_secs(6), async {
            let stream = tokio::net::TcpStream::connect(tunnel_addr).await?;
            stage = "TLS-PSK/CDTunnel";
            info!("RSD connect: listener TCP connected, attempt={attempt}, generation={generation}");
            connect_tls_psk_tunnel_native(stream, rpc.encryption_key()).await
        }).await.unwrap_or_else(|_| Err(IdeviceError::Socket(io::Error::new(
            io::ErrorKind::TimedOut, if phone_probe && stage == "TCP" {
                "TCP listener connection timed out"
            } else {
                "TLS-PSK/CDTunnel listener handshake timed out"
            }
        ))));
        match result {
            Ok(tunnel) => break tunnel,
            Err(error) => {
                warn!("RSD connect: {stage} failed at {tunnel_addr}, attempt={attempt}, generation={generation}: {error:?}");
                if attempt >= 2 || !listener_transport_can_retry(&error)
                    || current_generation() != generation {
                    return Err(error);
                }
                info!("RSD connect: requesting replacement listener, generation={generation}");
            }
        }
    };
    let _ = PHONE_LISTENER.try_with(|state| state.set(None));
    let client_ip: std::net::IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|error| IdeviceError::AddrParseError(error))?;
    let server_ip: std::net::IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|error| IdeviceError::AddrParseError(error))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let raw = tunnel.into_inner();
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(raw), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();

    info!("RSD connect: tunnel established, RSD port={rsd_port}, generation={generation}");
    let rsd_stream = adapter.connect(rsd_port).await.map_err(|error| {
        warn!("RSD connect: RSD socket failed, port={rsd_port}: {error:?}");
        error
    })?;
    let handshake = RsdHandshake::new(rsd_stream).await.map_err(|error| {
        warn!("RSD connect: RSD handshake failed, port={rsd_port}: {error:?}");
        error
    })?;

    Ok(CachedRsdConnection {
        adapter,
        handshake,
        generation,
    })
}

fn listener_transport_can_retry(error: &IdeviceError) -> bool {
    matches!(error, IdeviceError::Socket(error) if matches!(error.kind(),
        io::ErrorKind::ConnectionRefused | io::ErrorKind::ConnectionReset
        | io::ErrorKind::ConnectionAborted | io::ErrorKind::BrokenPipe
        | io::ErrorKind::UnexpectedEof | io::ErrorKind::TimedOut))
}

#[cfg(test)]
mod listener_tests {
    use super::*;

    #[tokio::test]
    async fn only_the_current_verified_listener_gets_more_time() {
        async fn delayed_identity(listener: Option<u64>) -> Result<u8, IdeviceError> {
            with_phone_probe_timeout(8_000, async {
                PHONE_LISTENER.with(|state| state.set(listener));
                tokio::time::sleep(Duration::from_millis(5_200)).await;
                Ok(7)
            }).await
        }
        let generation = current_generation();
        let (live, stale, unverified) = tokio::join!(
            delayed_identity(Some(generation)),
            delayed_identity(Some(generation.wrapping_add(1))),
            delayed_identity(None),
        );
        assert!(matches!(live, Ok(7)));
        for other in [stale, unverified] {
            assert!(matches!(other, Err(IdeviceError::Socket(e)) if e.kind() == io::ErrorKind::TimedOut));
        }
        assert!(PHONE_LISTENER.try_with(Cell::get).is_err());
    }

    #[tokio::test]
    async fn phone_probe_preserves_immediate_success_rejection_and_remaining_deadline() {
        assert!(matches!(with_phone_probe_timeout(1_000, async { Ok(7) }).await, Ok(7)));
        let denied = with_phone_probe_timeout::<()>(1_000, async { Err(IdeviceError::InvalidHostID) }).await;
        assert!(matches!(denied, Err(IdeviceError::InvalidHostID)));
        let timed = with_phone_probe_timeout(30, async {
            PHONE_LISTENER.with(|state| state.set(Some(current_generation())));
            tokio::time::sleep(Duration::from_millis(200)).await;
            Ok(7)
        }).await;
        assert!(matches!(timed, Err(IdeviceError::Socket(e)) if e.kind() == io::ErrorKind::TimedOut));
    }

    #[test]
    fn retries_transport_loss_but_preserves_credential_and_protocol_errors() {
        for kind in [io::ErrorKind::ConnectionRefused, io::ErrorKind::ConnectionReset,
                     io::ErrorKind::UnexpectedEof, io::ErrorKind::TimedOut] {
            assert!(listener_transport_can_retry(&IdeviceError::Socket(io::Error::from(kind))));
        }
        assert!(!listener_transport_can_retry(&IdeviceError::InvalidHostID));
        assert!(!listener_transport_can_retry(&IdeviceError::UserDeniedPairing));
        assert!(!listener_transport_can_retry(&IdeviceError::UnexpectedResponse("bad handshake".into())));
        assert!(!listener_transport_can_retry(&IdeviceError::Socket(io::Error::from(io::ErrorKind::PermissionDenied))));
    }
}
