// Jackson Coxson
use idevice::{
    core_device::{AppListEntry, AppServiceClient},
    debug_proxy::DebugProxyClient,
    dvt::{process_control::ProcessControlClient, remote_server::RemoteServerClient},
    IdeviceError, ReadWrite,
};
use base64::Engine;

use crate::idevice_support::rsd::{connect_to_rsd_services, rsd_service_supports_feature};

#[path = "jit_response.rs"]
mod jit_response;

/// Enumerates developer-installed apps from CoreDevice and fetches icons from the device.
/// App Store/system apps are intentionally excluded before they reach the JIT UI.
pub async fn list_jit_apps_rppairing() -> Result<serde_json::Value, IdeviceError> {
    crate::idevice_support::rsd::with_rsd_service_timeout(async {
        let mut client = connect_to_rsd_services::<AppServiceClient<Box<dyn ReadWrite>>>().await?;
        let applications = list_developer_apps(&mut client).await?;

        let listed_app_count = applications.len();
        let candidates: Vec<_> = applications
            .into_iter()
            .filter(|app| app.is_developer_app && !app.is_hidden && !app.is_app_clip)
            .collect();
        let developer_app_count = candidates.len();
        let mut icon_count = 0usize;
        let mut results = Vec::with_capacity(developer_app_count);

        for app in candidates {
            let icon = client
                .fetch_app_icon(&app.bundle_identifier, 60.0, 60.0, 2.0, true)
                .await
                .ok();
            let icon_base64 = icon.as_ref().map(|icon| {
                base64::engine::general_purpose::STANDARD.encode(icon.data.as_ref())
            });
            if icon_base64.is_some() {
                icon_count += 1;
            }
            results.push(serde_json::json!({
                "bundleIdentifier": app.bundle_identifier,
                "displayName": app.name,
                "shortVersion": app.version.or(app.bundle_version).unwrap_or_default(),
                "iconBase64": icon_base64,
                "iconWidth": icon.as_ref().map(|icon| icon.icon_width),
                "iconHeight": icon.as_ref().map(|icon| icon.icon_height),
            }));
        }

        Ok(serde_json::json!({
            "listedAppCount": listed_app_count,
            "developerAppCount": developer_app_count,
            "iconCount": icon_count,
            "applications": results,
        }))
    })
    .await
}

/// Debugs an app from an app ID
pub async fn debug_app_rppairing(app_id: String) -> Result<(), IdeviceError> {
    let mut remote_server =
        connect_to_rsd_services::<RemoteServerClient<Box<dyn ReadWrite + 'static>>>().await?;
    let mut debug_proxy =
        connect_to_rsd_services::<DebugProxyClient<Box<dyn ReadWrite + 'static>>>().await?;

    let mut process_control = ProcessControlClient::new(&mut remote_server).await?;

    let pid = process_control
        .launch_app(app_id, None, None, true, true)
        .await?;

    let _ = process_control.disable_memory_limit(pid).await;

    attach_and_detach(&mut debug_proxy, pid as u32).await
}

/// Launches the target suspended without killing an existing instance and
/// returns its PID. StikJIT needs the PID so its breakpoint script can run
/// against the exact process; the legacy debug_app path hides that PID and
/// only performs a generic attach/detach.
pub async fn launch_app_for_jit_rppairing(app_id: String) -> Result<u64, IdeviceError> {
    let mut remote_server =
        connect_to_rsd_services::<RemoteServerClient<Box<dyn ReadWrite + 'static>>>().await?;
    let mut process_control = ProcessControlClient::new(&mut remote_server).await?;
    process_control
        .launch_app(app_id, None, None, true, false)
        .await
}

/// Requests foreground activation of the exact running host after debugging.
pub async fn return_to_running_jit_app(app_id: String, expected_pid: u32) -> Result<bool, IdeviceError> {
    let activation = async {
        let mut remote_server =
            connect_to_rsd_services::<RemoteServerClient<Box<dyn ReadWrite + 'static>>>().await?;
        let mut process_control = ProcessControlClient::new(&mut remote_server).await?;
        if process_control.process_identifier_for_bundle_identifier(&app_id).await? != u64::from(expected_pid) {
            return Ok(false);
        }
        let pid = process_control
            .launch_app(app_id, None, None, false, false)
            .await?;
        Ok(pid == u64::from(expected_pid))
    };
    match tokio::time::timeout(std::time::Duration::from_secs(3), activation).await {
        Ok(result) => result,
        Err(_) => Ok(false),
    }
}

/// Looks up the running host without activating it or launching another process.
pub async fn running_app_for_jit_rppairing(app_id: String) -> Result<Option<u32>, IdeviceError> {
    crate::idevice_support::rsd::with_rsd_service_timeout(async {
        let mut remote_server =
            connect_to_rsd_services::<RemoteServerClient<Box<dyn ReadWrite + 'static>>>().await?;
        let mut process_control = ProcessControlClient::new(&mut remote_server).await?;
        let pid = process_control.process_identifier_for_bundle_identifier(&app_id).await?;
        match pid {
            0 => Ok(None),
            1..=2147483647 => Ok(Some(pid as u32)),
            _ => Err(IdeviceError::UnexpectedResponse("ProcessControl returned an invalid PID".into())),
        }
    })
    .await
}

/// Validates LiveContainer's multitasking helper for the exact installed host.
pub async fn verify_live_container_process(app_id: String, pid: u32) -> Result<bool, IdeviceError> {
    crate::idevice_support::rsd::with_rsd_service_timeout(async {
        let mut client = connect_to_rsd_services::<AppServiceClient<Box<dyn ReadWrite>>>().await?;
        let apps = list_developer_apps(&mut client).await?;
        let mut hosts = apps
            .iter()
            .filter(|app| app.is_developer_app && app.bundle_identifier == app_id);
        let Some(host) = hosts.next() else {
            return Ok(false);
        };
        if hosts.next().is_some() {
            return Ok(false);
        }

        let processes = client.list_processes().await?;
        Ok(processes.iter().any(|process| {
            process.pid == pid
                && process.executable_url.as_ref().is_some_and(|executable| {
                    jit_response::is_live_container_helper(&host.path, &executable.relative)
                })
        }))
    })
    .await
}

async fn list_developer_apps(
    client: &mut AppServiceClient<Box<dyn ReadWrite>>,
) -> Result<Vec<AppListEntry>, IdeviceError> {
    const APP_SERVICE: &str = "com.apple.coredevice.appservice";
    const STREAM_APPLIST: &str = "com.apple.coredevice.feature.streamapplist";
    if rsd_service_supports_feature(APP_SERVICE, STREAM_APPLIST).await? {
        client.stream_apps(false, true, false, false, false).await
    } else {
        client.list_apps(false, true, false, false, false).await
    }
}


pub async fn debug_process_rppairing(pid: u32) -> Result<(), IdeviceError> {
    let mut debug_proxy =
        connect_to_rsd_services::<DebugProxyClient<Box<dyn ReadWrite + 'static>>>().await?;

    attach_and_detach(&mut debug_proxy, pid).await
}

/// A successful socket exchange is not the same as a successful GDB command:
/// debugserver can return an error packet or no packet without an I/O error.
fn validate_debug_reply(reply: Option<&str>, is_detach: bool) -> Result<(), IdeviceError> {
    if jit_response::is_success(reply, is_detach) {
        Ok(())
    } else {
        Err(IdeviceError::UnexpectedResponse(format!(
            "debugserver {} returned an unexpected response",
            if is_detach { "detach" } else { "attach" }
        )))
    }
}

async fn attach_and_detach(
    debug_proxy: &mut DebugProxyClient<Box<dyn ReadWrite + 'static>>,
    pid: u32,
) -> Result<(), IdeviceError> {
    let attach = debug_proxy.send_command(format!("vAttach;{pid:02X}").into()).await?;
    if let Err(error) = validate_debug_reply(attach.as_deref(), false) {
        // A missing reply can leave the target stopped even if attaching worked.
        let _ = debug_proxy.send_command("D".to_string().into()).await;
        return Err(error);
    }
    let detached = debug_proxy.send_command("D".to_string().into()).await?;
    validate_debug_reply(detached.as_deref(), true)
}


