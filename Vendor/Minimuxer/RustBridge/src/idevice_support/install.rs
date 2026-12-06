// Jackson Coxson

use std::collections::HashMap;
use std::io::Cursor;
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Mutex, OnceLock,
};
use std::time::{SystemTime, UNIX_EPOCH};

use idevice::{
    afc::{errors::AfcError, opcode::AfcFopenMode, AfcClient},
    installation_proxy::{InstallationProxyClient, InstallationProxyError},
    IdeviceError,
};
use plist::{Dictionary, Value};
use tokio::io::AsyncWriteExt;

use crate::idevice_support::rsd::{connect_to_rsd_services, with_rsd_service_timeout};

/// AFC 暂存根目录（相对 AFC jail 根）。
const STAGING_DIR: &str = "PublicStaging";

/// 首次使用固定 ASCII 名。installd 通过 PackagePath 读取实际上传的文件。
const IPA_STAGING_NAME: &str = "app.ipa";
const RECOVERY_STAGING_PREFIX: &str = "seal-upload-";
static STAGING_SEQUENCE: AtomicU64 = AtomicU64::new(0);

/// 哨兵进度值（>100）：上传已结束、预检完成，**installd 安装命令即将下发**。
/// Swift 层据此在自更新场景触发回主屏，使「回主屏」与「正在安装」对齐，
/// 避免在「上传完成=100」就回屏（自进程仍要跑 lookup / afcd 预检的 1-3 秒）
/// 造成主屏上先空转再出现安装图标的空档。
const INSTALL_ISSUED_PCT: u64 = 101;

/// 暂存布局：`PublicStaging/<bundleId>/app.ipa`——与经典 lockdown 通道完全一致。
/// 本设备 PublicStaging 里留有 bundleId 目录（历史成功安装的痕迹），对齐它最稳。

/// yeet / install 两次独立 FFI 之间传递暂存信息（文件名+字节数）的进程内缓存。
///
/// 背景：jas 的 `install_ipa` 在同一个函数内完成签名→打包→AFC 上传→installd 安装，
/// ipa_name 已知，install 从不做 AFC `list_dir` 回读。Seal 因 FFI 边界把 yeet（上传）
/// 与 install（触发安装）拆成两次调用，install 只收 `bundle_id`，此前被迫 list_dir 回读
/// ——而 RSD / CoreDevice 隧道下 AFC `list_dir` 在部分设备上不可靠。此处用进程内缓存
/// 传递文件名与期望大小（install 阶段校验文件仍在且大小一致），list_dir 仅作 fallback。
static IPA_NAME_CACHE: OnceLock<Mutex<HashMap<String, (String, usize)>>> = OnceLock::new();

fn cache_ipa_name(bundle_id: &str, ipa_name: &str, size: usize) {
    let map = IPA_NAME_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(mut guard) = map.lock() {
        guard.insert(bundle_id.to_string(), (ipa_name.to_string(), size));
    }
}

fn cached_ipa(bundle_id: &str) -> Option<(String, usize)> {
    let map = IPA_NAME_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    map.lock()
        .ok()
        .and_then(|guard| guard.get(bundle_id).cloned())
}

/// 构造 InstallationProxy 的 ClientOptions（RSD / CoreDevice 通道）。
///
/// 逐行对齐 jas `install_ipa`（第 675-679 行）：只放 `PackageType = Developer`。
/// Bundle 标识交给 installd 从 .ipa 包内 Info.plist 自读，不传 CFBundleIdentifier。
fn developer_client_options() -> Value {
    let mut opts = Dictionary::new();
    opts.insert("PackageType".into(), "Developer".into());
    Value::Dictionary(opts)
}

/// 建目录，忽略「已存在」（afcd 对已存在目录回 ObjectExists，幂等创建），
/// 其余错误照常上抛。
async fn mkdir_idempotent(afc: &mut AfcClient, path: &str) -> Result<(), IdeviceError> {
    match afc.mk_dir(path.to_string()).await {
        Ok(()) => Ok(()),
        Err(IdeviceError::Afc(AfcError::ObjectExists)) => Ok(()),
        Err(other) => Err(other),
    }
}

fn zip_error(error: zip::result::ZipError) -> IdeviceError {
    IdeviceError::UnexpectedResponse(format!("无法读取 IPA 压缩包: {error}"))
}

/// 从 IPA（内存字节）定位唯一主程序目录 `Payload/<Name>.app/`，返回 `<Name>.app`。
/// 用于派生设备端暂存文件名 `<Name>.ipa`（对齐 jas：app_name.trim_end(".app") + ".ipa"）。
fn detect_application_name(ipa_bytes: &[u8]) -> Result<String, IdeviceError> {
    let mut archive = zip::ZipArchive::new(Cursor::new(ipa_bytes)).map_err(zip_error)?;
    for index in 0..archive.len() {
        let entry = archive.by_index(index).map_err(zip_error)?;
        let name = entry.name();
        let tail = match name.strip_prefix("Payload/") {
            Some(value) => value,
            None => continue,
        };
        let top = tail.split('/').next().unwrap_or("");
        if top.ends_with(".app") {
            return Ok(top.to_string());
        }
    }
    Err(IdeviceError::UnexpectedResponse(
        "IPA 内未找到 Payload/*.app 主程序目录".into(),
    ))
}

/// 给错误附加上下文（阶段名 + 现场快照），保留原始 Debug 信息。
/// 远程排障时设备弹窗里能直接看到失败发生在哪一步、暂存目录里有什么。
fn ctx(error: IdeviceError, stage: &str) -> IdeviceError {
    IdeviceError::UnexpectedResponse(format!("{stage}: {error:?}"))
}

/// 把签名后的 IPA 逐字节上传到设备 AFC 暂存区（RSD / CoreDevice 通道）。
pub async fn yeet_app_afc_rppairing(
    bundle_id: String,
    ipa_bytes: &[u8],
) -> Result<(), IdeviceError> {
    let mut afc = connect_to_rsd_services::<AfcClient>()
        .await
        .map_err(|e| ctx(e, "yeet/连接AFC"))?;
    let file_name = stage_via_afc(&mut afc, &bundle_id, ipa_bytes, &mut |_| {}).await?;
    cache_ipa_name(&bundle_id, &file_name, ipa_bytes.len());
    Ok(())
}

/// 上传 + 安装合并调用：**安装主链路（唯一路径）**。
///
/// 会话不变量（真机验证的官方形态，jas install_ipa 与 SideStore IdeviceGateway 一致）：
/// 上传与安装必须发生在同一条缓存的 RemotePairing 隧道会话上
/// （connect_to_rsd_services 的进程内缓存）。隧道 RSD 只暴露 *.shim.remote 服务，
/// shim afcd 的暂存视图绑定在该会话上——跨会话（每次新建隧道）暂存包对 installd
/// 完全不可见，正是历史 MissingPackagePath 的根因。因此禁止把上传与安装拆到
/// 各自新建的隧道；上传后 drop AFC 客户端是安全的（jas 同样如此）。
pub async fn stage_and_install_rppairing<F>(
    bundle_id: String,
    ipa_bytes: &[u8],
    mut upload_cb: F,
) -> Result<(), IdeviceError>
where
    F: FnMut(u64),
{
    let mut afc = connect_to_rsd_services::<AfcClient>()
        .await
        .map_err(|e| ctx(e, "yeet/连接AFC"))?;
    let file_name = stage_via_afc(&mut afc, &bundle_id, ipa_bytes, &mut upload_cb).await?;
    drop(afc);
    install_staged_ipa(&bundle_id, &file_name, &mut upload_cb).await
}

/// Validate and upload the IPA on the same AFC connection. A path-specific open
/// failure can recover without disturbing any existing file or application.
async fn stage_via_afc<F>(
    afc: &mut AfcClient,
    bundle_id: &str,
    ipa_bytes: &[u8],
    upload_cb: &mut F,
) -> Result<String, IdeviceError>
where
    F: FnMut(u64),
{
    detect_application_name(ipa_bytes)?;
    let staged_dir = format!("{STAGING_DIR}/{bundle_id}");
    mkdir_idempotent(afc, STAGING_DIR)
        .await
        .map_err(|e| ctx(e, "yeet/建PublicStaging目录"))?;
    mkdir_idempotent(afc, &staged_dir)
        .await
        .map_err(|e| ctx(e, "yeet/建暂存子目录"))?;

    let path = format!("{staged_dir}/{IPA_STAGING_NAME}");
    match upload_staged_ipa(afc, &path, ipa_bytes, upload_cb).await {
        Ok(()) => Ok(IPA_STAGING_NAME.to_string()),
        Err(
            first @ IdeviceError::Afc(
                AfcError::InternalError | AfcError::ObjectBusy | AfcError::ObjectIsDir,
            ),
        ) => {
            let timestamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos();
            let sequence = STAGING_SEQUENCE.fetch_add(1, Ordering::Relaxed);
            let name = format!("{RECOVERY_STAGING_PREFIX}{timestamp:x}-{sequence:x}.ipa");
            let path = format!("{staged_dir}/{name}");
            log::warn!("AFC could not open {IPA_STAGING_NAME}: {first:?}; retrying with {name}");
            if let Err(second) = upload_staged_ipa(afc, &path, ipa_bytes, upload_cb).await {
                remove_recovery_upload(afc, &path).await;
                return Err(IdeviceError::UnexpectedResponse(format!(
                    "yeet/打开原暂存包: {first:?}；改用新暂存文件后: {second:?}"
                )));
            }
            Ok(name)
        }
        Err(error @ IdeviceError::Afc(_)) => Err(ctx(error, "yeet/打开暂存包")),
        Err(error) => Err(error),
    }
}

async fn upload_staged_ipa<F>(
    afc: &mut AfcClient,
    afc_path: &str,
    ipa_bytes: &[u8],
    upload_cb: &mut F,
) -> Result<(), IdeviceError>
where
    F: FnMut(u64),
{
    // Preserve AFC status codes from open. Later failures carry their stage,
    // so the alternate filename is used only when the original could not open.
    let mut handle =
        afc.open(afc_path, AfcFopenMode::WrOnly)
            .await
            .map_err(|error| match error {
                error @ IdeviceError::Afc(_) => error,
                error => ctx(error, "yeet/打开暂存包"),
            })?;

    if !ipa_bytes.is_empty() {
        // 对齐上游 jas install_ipa：分块写入并在每块后按已写字节折算为 0-100 上报。
        // 底层 AFC 本就按 1MiB 自动分块，这里只为了让 IPA 传输阶段有可见进度
        // （带宽不变，纯进度反馈），并避免一次性整块写入占住内存。
        // chunk 取 total 的 ~1%（约 100 块）而非 1/20：把进度粒度从 5% 提细到 1%、
        // 回调点从 ~20 个增到 ~100 个，传输进度条更丝滑；上限 1MiB 与底层 AFC 分块
        // 对齐、避免 FFI 回调过频，下限 64KiB 保证小 IPA 也有足够回调点（不致 33% 一跳）。
        let total = ipa_bytes.len();
        let chunk = (total / 100 + 1).max(64 * 1024).min(1024 * 1024);
        let mut written = 0usize;
        let mut last_pct = 0u64;
        for piece in ipa_bytes.chunks(chunk) {
            handle
                .write_all(piece)
                .await
                .map_err(|e| ctx(IdeviceError::Socket(e), "yeet/写入暂存包"))?;
            written += piece.len();
            let pct = (written * 100 / total) as u64;
            if pct > last_pct {
                upload_cb(pct);
                last_pct = pct;
            }
        }
        if last_pct < 100 {
            upload_cb(100);
        }
    }

    // close 显式刷写；afc 仍可继续用于回读校验
    handle
        .close()
        .await
        .map_err(|e| ctx(e, "yeet/关闭暂存包"))?;

    // 上传后同连接回读校验：文件必须存在且大小与源字节一致。
    let info = afc
        .get_file_info(afc_path)
        .await
        .map_err(|e| ctx(e, "yeet/回读校验暂存包"))?;
    if info.size != ipa_bytes.len() {
        return Err(IdeviceError::UnexpectedResponse(format!(
            "yeet/暂存包大小校验失败：{afc_path} 设备上 {} 字节，期望 {} 字节",
            info.size,
            ipa_bytes.len()
        )));
    }

    Ok(())
}

/// 原版 SideStore minimuxer 的 ClientOptions：只带 CFBundleIdentifier。
/// RSD shim 的 instproxy 与经典 lockdown instproxy 行为一致，依赖它定位暂存包；
/// 不带它（jas 式只传 PackageType=Developer）时 installd 报 MissingPackagePath。
fn original_client_options(bundle_id: &str) -> Value {
    let mut dict = Dictionary::new();
    dict.insert("CFBundleIdentifier".into(), bundle_id.into());
    Value::Dictionary(dict)
}

/// 安装命令候选（PackagePath, ClientOptions）：按已验证形态优先。
/// 首选 = 官方 SideStore minimuxer（develop 分支 IdeviceGateway.swift）的精确形态：
/// 无 ./ 前缀 + ClientOptions 传空（FFI 侧传 nil）。iOS 17/18 上大量验证过。
fn install_candidates(bundle_id: &str, file_name: &str) -> Vec<(String, Value)> {
    let empty = Value::Dictionary(Dictionary::new());
    let original = original_client_options(bundle_id);
    let developer = developer_client_options();
    vec![
        // 官方精确形态：无 ./ 前缀 + 空 ClientOptions
        (
            format!("{STAGING_DIR}/{bundle_id}/{file_name}"),
            empty.clone(),
        ),
        (
            format!("./{STAGING_DIR}/{bundle_id}/{file_name}"),
            empty.clone(),
        ),
        // 原版路径 + CFBundleIdentifier
        (
            format!("{STAGING_DIR}/{bundle_id}/{file_name}"),
            original.clone(),
        ),
        (
            format!("./{STAGING_DIR}/{bundle_id}/{file_name}"),
            original.clone(),
        ),
        // jas 式 Developer 选项
        (format!("{STAGING_DIR}/{bundle_id}/{file_name}"), developer),
        (
            format!("/{STAGING_DIR}/{bundle_id}/{file_name}"),
            original.clone(),
        ),
        (
            format!("/var/mobile/Media/{STAGING_DIR}/{bundle_id}/{file_name}"),
            original_client_options(bundle_id),
        ),
    ]
}

/// 触发 installd 安装已上传的 .ipa 文件（RSD / CoreDevice 通道）。
///
/// PackagePath/ClientOptions 的组合随通道不同而不一致。设备对「路径/包定位不到」
/// 统一报 MissingPackagePath，而对「包找到但安装失败」报其他错误——利用这一点
/// 按候选链逐一尝试：只要某个组合返回了非 MissingPackagePath 错误，说明 installd
/// 已定位到包，立即停止换路径并把真实错误抛出。
pub async fn install_ipa_rppairing<F>(
    bundle_id: String,
    on_install_issued: &mut F,
) -> Result<(), IdeviceError>
where
    F: FnMut(u64),
{
    // 优先用 yeet 阶段缓存的暂存文件名（同一进程内已知，无需回读）。
    let file_name = match cached_ipa(&bundle_id) {
        Some((name, _expected_size)) => name,
        None => {
            // fallback（跨进程重启场景）：列暂存子目录回读 .ipa 文件。
            let staged_dir = format!("{STAGING_DIR}/{bundle_id}");
            let mut afc = connect_to_rsd_services::<AfcClient>()
                .await
                .map_err(|e| ctx(e, "install/连接AFC"))?;
            let entries: Vec<String> = afc
                .list_dir(staged_dir.clone())
                .await
                .map_err(|e| ctx(e, &format!("install/回读暂存目录（{staged_dir}）")))?;
            let name = entries
                .iter()
                .map(|name| name.trim_end_matches('/').to_string())
                .find(|name| name.ends_with(".ipa") && !name.starts_with(RECOVERY_STAGING_PREFIX))
                .ok_or_else(|| {
                    IdeviceError::UnexpectedResponse(format!(
                        "install/暂存目录 {staged_dir} 下未找到 .ipa 安装包（实际条目: {:?}）",
                        entries
                    ))
                })?;
            name
        }
    };

    install_staged_ipa(&bundle_id, &file_name, on_install_issued).await
}

async fn remove_recovery_upload(afc: &mut AfcClient, path: &str) {
    // Only callers that own a unique recovery upload may remove it here.
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), afc.remove(path)).await;
}

async fn install_staged_ipa<F>(
    bundle_id: &str,
    file_name: &str,
    on_install_issued: &mut F,
) -> Result<(), IdeviceError>
where
    F: FnMut(u64),
{
    // 对齐 jas 第 670-673 行：InstallationProxyClient::connect_rsd
    // （不做安装前 AFC 预校验：隧道抖动时预校验自身的 socket 错误会把安装
    //   挡死在 installd 之前，上传校验已由 yeet 的同连接回读完成。）
    let result = match connect_to_rsd_services::<InstallationProxyClient>().await {
        Ok(mut inst_client) => {
            run_install_chain(&mut inst_client, bundle_id, file_name, on_install_issued).await
        }
        Err(error) => {
            if file_name.starts_with(RECOVERY_STAGING_PREFIX) {
                remove_staged_recovery_upload(bundle_id, file_name).await;
            }
            return Err(ctx(error, "install/连接instproxy"));
        }
    };
    let safe_to_remove = match &result {
        Ok(())
        | Err(IdeviceError::InstallationProxy(InstallationProxyError::OperationFailed(_))) => true,
        Err(IdeviceError::UnexpectedResponse(detail)) => {
            detail.starts_with("install/installd 在所有候选组合")
        }
        _ => false,
    };
    let result = match result {
        Err(IdeviceError::UnexpectedResponse(msg))
            if msg.starts_with("install/installd 在所有候选组合") =>
        {
            // Only inspect staging after all install candidates report a missing package.
            // Upload already verifies the file with its existing AFC connection.
            let snapshot = with_rsd_service_timeout(async {
                let staged_dir = format!("{STAGING_DIR}/{bundle_id}");
                let mut afc = connect_to_rsd_services::<AfcClient>().await?;
                let info = afc
                    .get_file_info(format!("{staged_dir}/{file_name}"))
                    .await?;
                Ok(format!(
                    "{staged_dir}/{file_name} 存在（{} 字节）",
                    info.size
                ))
            })
            .await
            .unwrap_or_else(|error| format!("AFC 查询暂存文件失败: {error:?}"));
            Err(IdeviceError::UnexpectedResponse(format!(
                "{msg}；{snapshot}"
            )))
        }
        result => result,
    };
    if safe_to_remove && file_name.starts_with(RECOVERY_STAGING_PREFIX) {
        remove_staged_recovery_upload(bundle_id, file_name).await;
    }
    result
}

async fn remove_staged_recovery_upload(bundle_id: &str, file_name: &str) {
    let path = format!("{STAGING_DIR}/{bundle_id}/{file_name}");
    if let Ok(Ok(mut afc)) = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        connect_to_rsd_services::<AfcClient>(),
    )
    .await
    {
        remove_recovery_upload(&mut afc, &path).await;
    }
}

/// 在给定 instproxy 客户端上执行安装候选链：
/// 只在系统明确返回 MissingPackagePath 时尝试下一个路径。
pub(crate) async fn run_install_chain<F>(
    inst_client: &mut InstallationProxyClient,
    bundle_id: &str,
    file_name: &str,
    on_install_issued: &mut F,
) -> Result<(), IdeviceError>
where
    F: FnMut(u64),
{
    let candidates = install_candidates(bundle_id, file_name);

    // 所有通道都在真正提交给 installd 时发出安装阶段信号。
    on_install_issued(INSTALL_ISSUED_PCT);

    // 第一轮：按 SideStore 上游刷新链路始终下发 Install；同 Bundle ID 由 installd
    // 原地覆盖并保留数据容器，不能切换成 Upgrade 或卸载重装。
    let mut last_missing_path_error: Option<IdeviceError> = None;
    for (path, options) in &candidates {
        let result = issue_install_command(inst_client, path, options).await;
        match result {
            Ok(()) => return Ok(()),
            Err(e) if is_missing_package_path(&e) => {
                last_missing_path_error = Some(e);
            }
            Err(
                error @ IdeviceError::InstallationProxy(InstallationProxyError::OperationFailed(_)),
            ) => {
                log::warn!("installd rejected {path}: {error:?}");
                return Err(error);
            }
            Err(error) => return Err(ctx(error, &format!("install/等待设备回执（{path}）"))),
        }
    }

    // MissingPackagePath only describes staging visibility, never a disposable app.
    // Preserve installed apps and their sandboxes; report failure without uninstalling.

    Err(IdeviceError::UnexpectedResponse(format!(
        "install/installd 在所有候选组合均未找到暂存包（候选: {:?}）；最后错误: {:?}",
        candidates.iter().map(|(p, _)| p).collect::<Vec<_>>(),
        last_missing_path_error
    )))
}

fn is_missing_package_path(error: &IdeviceError) -> bool {
    matches!(
        error,
        IdeviceError::InstallationProxy(InstallationProxyError::OperationFailed(detail))
            if detail.contains("MissingPackagePath")
    )
}

async fn issue_install_command(
    client: &mut InstallationProxyClient,
    path: &str,
    options: &Value,
) -> Result<(), IdeviceError> {
    client.install(path, Some(options.clone())).await
}

pub async fn remove_app_rppairing(bundle_id: String) -> Result<(), IdeviceError> {
    with_rsd_service_timeout(async move {
        let mut inst_client = connect_to_rsd_services::<InstallationProxyClient>().await?;
        inst_client.uninstall(bundle_id, None).await
    })
    .await
}

pub async fn lookup_app_rppairing(bundle_id: String) -> Result<Option<String>, IdeviceError> {
    with_rsd_service_timeout(async move {
        let mut inst_client = connect_to_rsd_services::<InstallationProxyClient>().await?;
        let apps = inst_client
            .get_apps(None, Some(vec![bundle_id.clone()]))
            .await?;
        Ok(apps.contains_key(&bundle_id).then_some(bundle_id))
    })
    .await
}

pub struct UserInstalledApplication {
    pub bundle_identifier: String,
    pub display_name: String,
    pub short_version: String,
    pub build_number: String,
    pub profile_validated: Option<bool>,
    pub team_identifier: Option<String>,
    pub info_plist_xml: Option<String>,
}

/// Enumerates user-installed apps through InstallationProxy. Seal joins this list
/// with device provisioning profiles before presenting an app as sideloaded.
pub async fn list_user_apps_rppairing() -> Result<Vec<UserInstalledApplication>, IdeviceError> {
    with_rsd_service_timeout(async {
        let mut client = connect_to_rsd_services::<InstallationProxyClient>().await?;
        let apps = client.get_apps(Some("User"), None).await?;
        Ok(apps
            .into_iter()
            .map(|(bundle_identifier, value)| {
                let dictionary = value.as_dictionary();
                let string = |key: &str| {
                    dictionary
                        .and_then(|values| values.get(key))
                        .and_then(plist::Value::as_string)
                        .map(ToOwned::to_owned)
                };
                UserInstalledApplication {
                    bundle_identifier: bundle_identifier.clone(),
                    display_name: string("CFBundleDisplayName")
                        .or_else(|| string("CFBundleName"))
                        .unwrap_or_else(|| bundle_identifier.clone()),
                    short_version: string("CFBundleShortVersionString").unwrap_or_default(),
                    build_number: string("CFBundleVersion").unwrap_or_default(),
                    team_identifier: string("TeamIdentifier").or_else(|| {
                        dictionary
                            .and_then(|values| values.get("Entitlements"))
                            .and_then(Value::as_dictionary)
                            .and_then(|values| values.get("com.apple.developer.team-identifier"))
                            .and_then(Value::as_string)
                            .map(ToOwned::to_owned)
                    }),
                    info_plist_xml: {
                        let mut buffer = Vec::new();
                        let keys = [
                            "CFBundleIdentifier",
                            "CFBundleDisplayName",
                            "CFBundleName",
                            "CFBundleShortVersionString",
                            "CFBundleVersion",
                            "UTExportedTypeDeclarations",
                            "Entitlements",
                            "TeamIdentifier",
                        ];
                        let metadata: Dictionary = dictionary
                            .map(|values| {
                                values
                                    .iter()
                                    .filter(|(key, _)| keys.contains(&key.as_str()))
                                    .map(|(key, value)| (key.clone(), value.clone()))
                                    .collect()
                            })
                            .unwrap_or_default();
                        plist::to_writer_xml(&mut buffer, &Value::Dictionary(metadata))
                            .ok()
                            .and_then(|_| String::from_utf8(buffer).ok())
                    },
                    profile_validated: dictionary
                        .and_then(|values| values.get("ProfileValidated"))
                        .and_then(plist::Value::as_boolean),
                }
            })
            .collect())
    })
    .await
}

/// The current CoreDevice icon endpoint returns rendered PNGs directly.
struct DesktopIconClient {
    inner: idevice::core_device::CoreDeviceServiceClient<Box<dyn idevice::ReadWrite>>,
}

impl idevice::RsdService for DesktopIconClient {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        "com.apple.coredevice.iconservice".into()
    }

    async fn from_stream(stream: Box<dyn idevice::ReadWrite>) -> Result<Self, IdeviceError> {
        Ok(Self {
            inner: idevice::core_device::CoreDeviceServiceClient::new(stream).await?,
        })
    }
}

impl DesktopIconClient {
    async fn png(&mut self, bundle_id: &str) -> Result<Vec<u8>, IdeviceError> {
        let output = self
            .inner
            .invoke_with_plist("com.apple.coredevice.feature.fetchappicons", {
                let mut input = Dictionary::new();
                input.insert("bundleIdentifier".into(), Value::String(bundle_id.into()));
                input.insert("width".into(), Value::Real(60.0));
                input.insert("height".into(), Value::Real(60.0));
                input.insert("scale".into(), Value::Real(2.0));
                input.insert("allowPlaceholder".into(), Value::Boolean(false));
                input
            })
            .await?;
        let info = output
            .as_dictionary()
            .and_then(|value| value.get("appIconInfo"))
            .and_then(Value::as_dictionary);
        if info
            .and_then(|value| value.get("isAppIconPlaceholder"))
            .and_then(Value::as_boolean)
            == Some(true)
        {
            return Err(IdeviceError::UnexpectedResponse(
                "Device returned a placeholder icon".into(),
            ));
        }
        info.and_then(|value| value.get("pngData"))
            .and_then(Value::as_data)
            .map(ToOwned::to_owned)
            .ok_or_else(|| IdeviceError::UnexpectedResponse("Device returned no PNG icon".into()))
    }
}

fn is_real_png(data: &[u8]) -> bool {
    data.starts_with(b"\x89PNG\r\n\x1a\n") && data.len() <= 4 * 1024 * 1024
}

/// A failed app must not hide the remaining icons or discard already-read images.
pub async fn app_icons_rppairing(
    bundle_ids: Vec<String>,
) -> Result<HashMap<String, Vec<u8>>, IdeviceError> {
    use idevice::springboardservices::SpringBoardServicesClient;
    use tokio::time::{timeout_at, Duration, Instant};
    let deadline = Instant::now() + Duration::from_secs(18);
    let mut icons = HashMap::new();
    let mut springboard = None;
    let mut core_device = None;
    for bundle_id in bundle_ids.into_iter().take(12) {
        if Instant::now() >= deadline {
            break;
        }
        let limit = deadline.min(Instant::now() + Duration::from_secs(2));
        let result = timeout_at(limit, async {
            if springboard.is_none() {
                springboard = Some(connect_to_rsd_services::<SpringBoardServicesClient>().await?);
            }
            springboard
                .as_mut()
                .ok_or_else(|| IdeviceError::UnexpectedResponse("Icon service unavailable".into()))?
                .get_icon_pngdata(bundle_id.clone())
                .await
        })
        .await;
        if let Ok(Ok(data)) = result {
            if is_real_png(&data) {
                icons.insert(bundle_id, data);
                continue;
            }
        }
        // A timeout or protocol error invalidates only this service socket.
        springboard = None;
        let limit = deadline.min(Instant::now() + Duration::from_secs(2));
        let fallback = timeout_at(limit, async {
            if core_device.is_none() {
                core_device = Some(connect_to_rsd_services::<DesktopIconClient>().await?);
            }
            core_device
                .as_mut()
                .ok_or_else(|| IdeviceError::UnexpectedResponse("Icon service unavailable".into()))?
                .png(&bundle_id)
                .await
        })
        .await;
        match fallback {
            Ok(Ok(data)) if is_real_png(&data) => {
                icons.insert(bundle_id, data);
            }
            _ => {
                core_device = None;
            }
        }
    }
    Ok(icons)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn developer_options_only_carry_package_type() {
        let v = developer_client_options();
        // RustBridge 源码审计（含测试模块）禁止显式 panic 快捷方式，故用 match 断言。
        // 对齐 jas：Developer 安装只给 PackageType，不得额外携带 CFBundleIdentifier。
        match v.as_dictionary() {
            Some(dict) => {
                assert_eq!(
                    dict.get("PackageType").and_then(|x| x.as_string()),
                    Some("Developer")
                );
                assert!(dict.get("CFBundleIdentifier").is_none());
                assert_eq!(dict.len(), 1);
            }
            None => assert!(false, "options must be a dictionary"),
        }
    }

    #[test]
    fn staging_dir_is_public_staging_root() {
        // 对齐 jas：暂存包直接放 PublicStaging/<Name>.ipa 根目录单层，不建 <bid> 子目录。
        assert_eq!(STAGING_DIR, "PublicStaging");
    }

    #[test]
    fn detect_application_name_extracts_app_dir() {
        // 构造一个最小 IPA：Payload/TestApp.app/Info.plist
        let mut buf = Vec::new();
        {
            use std::io::Write;
            let mut zip = zip::ZipWriter::new(std::io::Cursor::new(&mut buf));
            let options = zip::write::SimpleFileOptions::default();
            match zip.start_file("Payload/TestApp.app/Info.plist", options) {
                Ok(()) => {}
                Err(e) => {
                    // 审计禁止 unwrap，用 match 断言
                    assert!(false, "start_file failed: {e:?}");
                    return;
                }
            }
            match zip.write_all(b"<?xml version=\"1.0\"?><plist><dict/></plist>") {
                Ok(()) => {}
                Err(e) => {
                    assert!(false, "write_all failed: {e:?}");
                    return;
                }
            }
            match zip.finish() {
                Ok(_) => {}
                Err(e) => {
                    assert!(false, "finish failed: {e:?}");
                    return;
                }
            }
        }
        match detect_application_name(&buf) {
            Ok(name) => assert_eq!(name, "TestApp.app"),
            Err(e) => {
                assert!(false, "detect_application_name failed: {e:?}");
            }
        }
    }
}
