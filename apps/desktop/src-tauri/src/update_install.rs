//! 更新器由桌面壳调用。网页只拿展示用版本和进度，安装只消费已验证的同一份字节。

use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, SystemTime},
};

use platform::update_limits::{
    with_limits, with_timeout, ByteBudget, LimitError, MANIFEST_TIMEOUT, PACKAGE_MAX_BYTES,
    PACKAGE_TIMEOUT,
};
use platform::PlatformAdapter as _;
use serde::{Deserialize, Serialize};
use tauri::ipc::Channel;
use tauri::{AppHandle, Manager, Runtime};
use tauri_plugin_updater::{Error as UpdaterError, Update, Updater, UpdaterExt};

use crate::ipc::ui_err;
use crate::service_state::{ServiceStateManager, UpdateOutcome};

// 给安装器及其限时服务恢复留出时间，避免把长期留在磁盘的回执带进另一次升级。
const RECEIPT_MAX_AGE: Duration = Duration::from_secs(15 * 60);

pub(crate) struct PendingUpdate {
    state: Mutex<UpdateState>,
    receipt_path: PathBuf,
}

#[derive(Default)]
struct UpdateState {
    package: Option<(Update, Vec<u8>)>,
    installed_target: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct RestartReceipt {
    from: String,
    to: Option<String>,
    install_pending: bool,
}

pub(crate) struct StartupReceipt {
    receipt: RestartReceipt,
    started: SystemTime,
}

impl PendingUpdate {
    pub(crate) fn new(state_dir: &Path) -> Self {
        Self {
            state: Mutex::default(),
            receipt_path: state_dir.join("update-restart.json"),
        }
    }

    fn read_receipt(&self) -> Option<StartupReceipt> {
        let file = fs::File::open(&self.receipt_path).ok()?;
        let started = file.metadata().ok()?.modified().ok()?;
        if started.elapsed().ok()? > RECEIPT_MAX_AGE {
            return None;
        }
        let receipt: RestartReceipt = serde_json::from_reader(io::Read::take(file, 1024)).ok()?;
        let is_version =
            |version: &str| version.len() <= 64 && semver::Version::parse(version).is_ok();
        (is_version(&receipt.from) && receipt.to.as_deref().is_none_or(is_version))
            .then_some(StartupReceipt { receipt, started })
    }

    fn save_receipt(&self, receipt: &RestartReceipt) -> io::Result<()> {
        let dir = self.receipt_path.parent().expect("receipt has a parent");
        fs::create_dir_all(dir)?;
        let mut file = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer(file.as_file_mut(), receipt)?;
        file.persist(&self.receipt_path).map_err(|e| e.error)?;
        Ok(())
    }

    fn clear_receipt(&self) -> io::Result<()> {
        match fs::remove_file(&self.receipt_path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

fn record_receipt<R: Runtime>(app: &AppHandle<R>, receipt: &RestartReceipt) {
    if let Err(e) = app.state::<PendingUpdate>().save_receipt(receipt) {
        app.state::<ServiceStateManager>()
            .log_call_failure("write update receipt", &io_detail(&e));
    }
}

pub(crate) fn discard_receipt<R: Runtime>(app: &AppHandle<R>) {
    if let Err(e) = app.state::<PendingUpdate>().clear_receipt() {
        app.state::<ServiceStateManager>()
            .log_call_failure("clear update receipt", &io_detail(&e));
    }
}

pub(crate) fn prepare_restart<R: Runtime>(app: &AppHandle<R>) -> Result<Option<String>, String> {
    let state = app.state::<PendingUpdate>();
    let installed = state
        .state
        .try_lock()
        .map_err(|_| fail(app, Stage::Restart, None, "update state unavailable"))?;
    let target = installed.installed_target.clone();
    record_receipt(
        app,
        &RestartReceipt {
            from: app.package_info().version.to_string(),
            to: target.clone(),
            install_pending: false,
        },
    );
    Ok(target)
}

/// 在接受更新命令前消费上一次进程留下的回执。即使版本不符也清理，避免串到下一次启动。
pub(crate) fn take_startup_receipt<R: Runtime>(app: &AppHandle<R>) -> Option<StartupReceipt> {
    let state = app.state::<PendingUpdate>();
    let receipt = state.read_receipt();
    if let Err(e) = state.clear_receipt() {
        app.state::<ServiceStateManager>()
            .log_call_failure("consume update receipt", &io_detail(&e));
        return None;
    }
    receipt
}

/// 运行到目标版本只能观测版本。安装器无结束凭据时，不能凭版本补记安装或重启成功。
pub(crate) fn confirm_startup<R: Runtime>(
    app: &AppHandle<R>,
    startup: StartupReceipt,
    installer_failed: impl FnOnce(SystemTime) -> bool,
) {
    let StartupReceipt { receipt, started } = startup;
    let running = app.package_info().version.to_string();
    let target = receipt.to.as_deref();
    let manager = app.state::<ServiceStateManager>();
    let from = &receipt.from;
    if receipt.install_pending {
        // NSIS 也为手动安装写同一个失败标记。该标记不含可关联这次请求的标识。
        if installer_failed(started) {
            manager.log_update_result(
                "install",
                &running,
                None,
                UpdateOutcome::Failed("installer reported failure; update attempt unconfirmed"),
            );
        }
        manager.log_update_result(
            "install",
            from,
            target,
            UpdateOutcome::Unconfirmed { running: &running },
        );
        return;
    }
    let outcome = if running != *from && target == Some(running.as_str()) {
        UpdateOutcome::Ok
    } else {
        UpdateOutcome::Unconfirmed { running: &running }
    };
    manager.log_update_result("restart", from, target, outcome);
}

#[derive(Clone, Copy)]
pub(crate) enum Stage {
    Check,
    Download,
    Verify,
    Install,
    Restart,
}

impl Stage {
    fn as_str(self) -> &'static str {
        match self {
            Self::Check => "check",
            Self::Download => "download",
            Self::Verify => "verify",
            Self::Install => "install",
            Self::Restart => "restart",
        }
    }

    fn ui_key(self) -> &'static str {
        match self {
            Self::Check => "ui.err_update_check_failed",
            Self::Download => "ui.err_update_download_failed",
            Self::Verify => "ui.err_update_publisher_rejected",
            Self::Install => "ui.err_update_install_failed",
            Self::Restart => "ui.update_relaunch_failed",
        }
    }
}

pub(crate) fn io_detail(error: &io::Error) -> String {
    error.raw_os_error().map_or_else(
        || format!("I/O error ({:?})", error.kind()),
        |code| io::Error::from_raw_os_error(code).to_string(),
    )
}

// 仅投影已知错误的类别与系统码，避免请求 URL、响应内容、落盘路径和凭据进入日志。
fn updater_detail(error: &UpdaterError) -> String {
    match error {
        UpdaterError::Io(e) => io_detail(e),
        UpdaterError::Reqwest(e) => {
            if let Some(status) = e.status() {
                format!("HTTP {}", status.as_u16())
            } else if e.is_timeout() {
                "HTTP request timed out".into()
            } else if e.is_connect() {
                "HTTP connection failed".into()
            } else if e.is_body() {
                "HTTP response body failed".into()
            } else if e.is_redirect() {
                "HTTP redirect failed".into()
            } else {
                "HTTP request failed".into()
            }
        }
        UpdaterError::Network(detail) => detail
            .strip_prefix("Download request failed with status: ")
            .and_then(|status| status.split_whitespace().next())
            .and_then(|code| code.parse::<u16>().ok())
            .map_or_else(
                || "HTTP response rejected".into(),
                |code| format!("HTTP {code}"),
            ),
        UpdaterError::Serialization(e) => format!(
            "update metadata JSON {:?} at {}:{}",
            e.classify(),
            e.line(),
            e.column()
        ),
        UpdaterError::Semver(_) => "invalid update version".into(),
        UpdaterError::ReleaseNotFound => "no valid release metadata returned".into(),
        UpdaterError::TargetNotFound(_) | UpdaterError::TargetsNotFound(_) => {
            "release has no package for this platform".into()
        }
        UpdaterError::SignatureUtf8(_) => "signature is not UTF-8".into(),
        UpdaterError::SignedVersionMismatch { .. } => "signed version differs from manifest".into(),
        UpdaterError::PreviousAppNotRestored(_) => "could not restore previous app bundle".into(),
        UpdaterError::Minisign(e) => {
            use std::error::Error as _;
            match e
                .source()
                .and_then(|cause| cause.downcast_ref::<io::Error>())
            {
                Some(io) => io_detail(io),
                None => e.to_string(),
            }
        }
        UpdaterError::EmptyEndpoints
        | UpdaterError::UnsupportedArch
        | UpdaterError::UnsupportedOs
        | UpdaterError::FailedToDetermineExtractPath
        | UpdaterError::Base64(_)
        | UpdaterError::TempDirNotOnSameMountPoint
        | UpdaterError::BinaryNotFoundInArchive
        | UpdaterError::TempDirNotFound
        | UpdaterError::AuthenticationFailed
        | UpdaterError::InvalidUpdaterFormat
        | UpdaterError::InsecureTransportProtocol => error.to_string(),
        UpdaterError::MissingSignedVersion => "package signature has no version".into(),
        _ => "updater operation failed".into(),
    }
}

fn failure_stage(stage: Stage, error: &UpdaterError) -> Stage {
    match error {
        UpdaterError::Minisign(_)
        | UpdaterError::Base64(_)
        | UpdaterError::SignatureUtf8(_)
        | UpdaterError::SignedVersionMismatch { .. }
        | UpdaterError::MissingSignedVersion => Stage::Verify,
        _ => stage,
    }
}

pub(crate) fn log_failure<R: Runtime>(
    app: &AppHandle<R>,
    stage: Stage,
    target: Option<&str>,
    detail: &str,
) {
    app.state::<ServiceStateManager>().log_update_result(
        stage.as_str(),
        &app.package_info().version.to_string(),
        target,
        UpdateOutcome::Failed(detail),
    );
}

fn log_success<R: Runtime>(app: &AppHandle<R>, stage: Stage, target: Option<&str>) {
    app.state::<ServiceStateManager>().log_update_result(
        stage.as_str(),
        &app.package_info().version.to_string(),
        target,
        UpdateOutcome::Ok,
    );
}
pub(crate) fn fail<R: Runtime>(
    app: &AppHandle<R>,
    stage: Stage,
    target: Option<&str>,
    detail: &str,
) -> String {
    log_failure(app, stage, target, detail);
    ui_err(stage.ui_key(), &[])
}

fn fail_updater<R: Runtime>(
    app: &AppHandle<R>,
    stage: Stage,
    target: Option<&str>,
    error: &UpdaterError,
) -> String {
    let detail = updater_detail(error);
    if let (Stage::Install, UpdaterError::Io(io)) = (stage, error) {
        if io
            .raw_os_error()
            .is_some_and(|code| platform::adapter().is_file_in_use_os_error(code))
        {
            log_failure(app, stage, target, &detail);
            return ui_err("ui.update_failed_file_locked", &[]);
        }
    }
    fail(app, failure_stage(stage, error), target, &detail)
}

#[derive(Clone, Serialize)]
#[serde(tag = "event", content = "data")]
pub(crate) enum DownloadEvent {
    #[serde(rename_all = "camelCase")]
    Started {
        content_length: Option<u64>,
    },
    #[serde(rename_all = "camelCase")]
    Progress {
        chunk_length: usize,
    },
    Verifying,
}

#[derive(Serialize)]
pub(crate) struct AvailableUpdate {
    version: String,
}

#[tauri::command]
pub(crate) async fn update_check(app: tauri::AppHandle) -> Result<Option<AvailableUpdate>, String> {
    let update = check(&app, app.updater()).await?;
    log_success(
        &app,
        Stage::Check,
        update.as_ref().map(|update| update.version.as_str()),
    );
    Ok(update.map(|update| AvailableUpdate {
        version: update.version,
    }))
}

async fn check<R: Runtime>(
    app: &AppHandle<R>,
    updater: Result<Updater, UpdaterError>,
) -> Result<Option<Update>, String> {
    let updater = updater.map_err(|e| fail_updater(app, Stage::Check, None, &e))?;
    with_timeout(MANIFEST_TIMEOUT, updater.check())
        .await
        .map_err(|e| match e {
            LimitError::Inner(e) => fail_updater(app, Stage::Check, None, &e),
            limit => fail(app, Stage::Check, None, &limit.to_string()),
        })
}

// 重新查询并核对界面确认的版本。任何失败都不会留下待安装的字节。
#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn update_download(
    app: tauri::AppHandle,
    expected_version: String,
    on_event: Channel<DownloadEvent>,
) -> Result<(), String> {
    download(
        &app,
        &expected_version,
        on_event,
        app.updater(),
        platform::verify_update_package,
    )
    .await
}

async fn download<R: Runtime>(
    app: &AppHandle<R>,
    expected_version: &str,
    on_event: Channel<DownloadEvent>,
    updater: Result<Updater, UpdaterError>,
    verify: fn(&[u8], &str) -> platform::UpdatePackageCheck,
) -> Result<(), String> {
    let pending = app.state::<PendingUpdate>();
    pending
        .state
        .try_lock()
        .map_err(|_| fail(app, Stage::Check, None, "pending update state unavailable"))?
        .package = None;
    let update = check(app, updater).await?.ok_or_else(|| {
        log_failure(
            app,
            Stage::Check,
            None,
            "no update offered at download time",
        );
        ui_err("ui.err_update_none", &[])
    })?;
    // 诊断和界面只使用清单确认的版本。界面传来的期望版本只参与比较。
    let target = Some(update.version.as_str());
    if update.version != expected_version {
        log_failure(
            app,
            Stage::Check,
            target,
            "offered version changed after confirmation",
        );
        return Err(ui_err(
            "ui.err_update_version_changed",
            &[("found", &update.version)],
        ));
    }
    log_success(app, Stage::Check, target);

    let budget = ByteBudget::new(PACKAGE_MAX_BYTES);
    let mut started = false;
    let mut transfer_complete = false;
    let bytes = with_limits(
        PACKAGE_TIMEOUT,
        budget.clone(),
        update.download(
            |chunk, total| {
                budget.on_chunk(chunk, total);
                if !started {
                    started = true;
                    let _ = on_event.send(DownloadEvent::Started {
                        content_length: total,
                    });
                }
                let _ = on_event.send(DownloadEvent::Progress {
                    chunk_length: chunk,
                });
            },
            || {
                transfer_complete = true;
                let _ = on_event.send(DownloadEvent::Verifying);
            },
        ),
    )
    .await;
    if transfer_complete && matches!(&bytes, Ok(_) | Err(LimitError::Inner(_))) {
        log_success(app, Stage::Download, target);
    }
    let bytes = bytes.map_err(|e| match e {
        LimitError::Inner(e) => {
            let stage = if transfer_complete {
                Stage::Verify
            } else {
                Stage::Download
            };
            fail_updater(app, stage, target, &e)
        }
        limit => fail(app, Stage::Download, target, &limit.to_string()),
    })?;

    let current = app.package_info().version.to_string();
    let verification = crate::off_main(move || {
        let result = verify(&bytes, &current);
        (bytes, result)
    })
    .await
    .map_err(|_| fail(app, Stage::Verify, target, "publisher check task failed"))?;
    match verification.1 {
        platform::UpdatePackageCheck::Verified => {}
        platform::UpdatePackageCheck::NotChecked(why) => eprintln!("#1121: {why}"),
        platform::UpdatePackageCheck::VersionOnly => {
            eprintln!("#1155: Windows 更新包只做了防降级校验（无发布者签名）");
        }
        platform::UpdatePackageCheck::Rejected(why) => {
            return Err(fail(app, Stage::Verify, target, &why));
        }
    }

    let mut slot = pending.state.try_lock().map_err(|_| {
        fail(
            app,
            Stage::Verify,
            target,
            "pending update state unavailable",
        )
    })?;
    log_success(app, Stage::Verify, target);
    slot.package = Some((update, verification.0));
    Ok(())
}

#[tauri::command]
pub(crate) async fn update_install(app: tauri::AppHandle) -> Result<(), String> {
    let task_app = app.clone();
    crate::off_main(move || install(&task_app))
        .await
        .map_err(|_| fail(&app, Stage::Install, None, "installation task failed"))?
}

fn install<R: Runtime>(app: &AppHandle<R>) -> Result<(), String> {
    let state = app.state::<PendingUpdate>();
    let mut slot = state.state.try_lock().map_err(|_| {
        fail(
            app,
            Stage::Install,
            None,
            "pending update state unavailable",
        )
    })?;
    let (update, bytes) = slot.package.take().ok_or_else(|| {
        log_failure(app, Stage::Install, None, "no verified update available");
        ui_err("ui.err_update_not_downloaded", &[])
    })?;
    let target = Some(update.version.as_str());
    record_receipt(
        app,
        &RestartReceipt {
            from: app.package_info().version.to_string(),
            to: Some(update.version.clone()),
            install_pending: true,
        },
    );
    if let Err(e) = update.install(bytes) {
        discard_receipt(app);
        return Err(fail_updater(app, Stage::Install, target, &e));
    }
    discard_receipt(app);
    slot.installed_target = Some(update.version.clone());
    log_success(app, Stage::Install, target);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tauri::test::{mock_builder, mock_context, noop_assets};

    const PUBKEY: &str = include_str!("../tests/fixtures/update-tamper/test.key.pub");
    const SIGNATURE: &str = include_str!("../tests/fixtures/update-tamper/pkg.bin.sig");
    const PACKAGE: &[u8] = include_bytes!("../tests/fixtures/update-tamper/pkg.bin");

    fn test_app(
        state: &Path,
        version: &str,
        pubkey: &str,
        endpoint: Option<&str>,
    ) -> tauri::App<tauri::test::MockRuntime> {
        let mut context = mock_context(noop_assets());
        context.package_info_mut().version = version.parse().unwrap();
        let loopback = endpoint.is_some_and(|url| url.starts_with("http://127.0.0.1:"));
        context.config_mut().plugins.0.insert(
            "updater".into(),
            serde_json::json!({
                "pubkey": pubkey,
                "endpoints": endpoint.into_iter().collect::<Vec<_>>(),
                "dangerousInsecureTransportProtocol": loopback,
            }),
        );
        mock_builder()
            .manage(ServiceStateManager::new(
                crate::service_state::ServiceState::Running,
                state.join("desktop.log"),
            ))
            .manage(PendingUpdate::new(state))
            .plugin(tauri_plugin_updater::Builder::new().build())
            .build(context)
            .unwrap()
    }

    /// #2438 用同一条生产下载、验签和安装路径验收真实发布包。
    /// 测试支持函数只接受 /private/tmp 下的隔离 .app。
    #[test]
    #[ignore]
    fn manual_repro_install_into_isolated_bundle() {
        let app_path = fs::canonicalize(std::env::var_os("REPRO_APP").expect("REPRO_APP"))
            .expect("isolated app");
        let current = std::env::var("REPRO_CURRENT").expect("REPRO_CURRENT");
        let target = std::env::var("REPRO_TARGET").expect("REPRO_TARGET");
        // 调用者的 TMPDIR 可故意指向不存在的目录；测试资料另放在隔离副本旁。
        let state = tempfile::tempdir_in(app_path.parent().unwrap()).expect("isolated shell state");
        let version = || {
            platform::test_support::isolated_update_bundle_version(&app_path)
                .expect("bundle version")
        };
        assert_eq!(version(), current);
        let app = test_app(
            state.path(),
            &current,
            &std::env::var("REPRO_PUBKEY").expect("REPRO_PUBKEY"),
            Some(&std::env::var("REPRO_MANIFEST_URL").expect("REPRO_MANIFEST_URL")),
        );
        let updater = app
            .updater_builder()
            .executable_path(app_path.join("Contents/MacOS/p-pass-desktop"))
            .build();
        eprintln!("bundle before: {}", version());
        let result = tauri::async_runtime::block_on(download(
            app.handle(),
            &target,
            Channel::new(|_| Ok(())),
            updater,
            platform::verify_update_package,
        ));
        if result.is_err() {
            assert_eq!(version(), current);
            assert!(
                install(app.handle()).is_err(),
                "rejected bytes cannot reach installation"
            );
        } else {
            install(app.handle()).expect("production install");
            assert_eq!(version(), target);
            let restart_target = prepare_restart(app.handle()).expect("prepare restart");
            assert_eq!(restart_target.as_deref(), Some(target.as_str()));
            eprintln!("restart target from the installed manifest: {}", target);
        }
        for line in fs::read_to_string(state.path().join("desktop.log"))
            .unwrap()
            .lines()
        {
            // 时间戳随运行变化，保留原始事件字段。
            eprintln!("{}", line.split_once(' ').unwrap().1);
        }
        eprintln!("bundle after: {}", version());
        result.expect("production download and verification");
    }

    /// 只在 loopback 提供测试发布清单与现成的 minisign 测试夹具。
    fn serve_fixture(status: &str, body: Vec<u8>) -> (String, std::thread::JoinHandle<()>) {
        use std::io::{BufRead as _, Write as _};
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let endpoint = format!("{origin}/latest.json?token=private-fixture");
        let manifest = serde_json::json!({
            "version": "99.0.0",
            "platforms": { "ppass-test": {
                "url": format!("{origin}/pkg.bin?token=private-fixture"),
                "signature": SIGNATURE.trim(),
            } },
        });
        let status = status.to_owned();
        let worker = std::thread::spawn(move || {
            for (status, bytes) in [
                ("200 OK", manifest.to_string().into_bytes()),
                (&status, body),
            ] {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                    .unwrap();
                let mut reader = std::io::BufReader::new(&stream);
                loop {
                    let mut header = String::new();
                    if reader.read_line(&mut header).unwrap() == 0 || header == "\r\n" {
                        break;
                    }
                }
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bytes.len()
                )
                .unwrap();
                stream.write_all(&bytes).unwrap();
            }
        });
        (endpoint, worker)
    }

    fn error_key(error: String) -> serde_json::Value {
        serde_json::from_str::<serde_json::Value>(&error).unwrap()["key"].clone()
    }

    #[test]
    fn download_check_failure_keeps_the_unconfirmed_target_outside_the_log() {
        let scratch = tempfile::tempdir().unwrap();
        let app = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let error = tauri::async_runtime::block_on(download(
            app.handle(),
            "0.14.1+private-fixture",
            Channel::new(|_| Ok(())),
            app.updater(),
            platform::verify_update_package,
        ))
        .unwrap_err();
        assert_eq!(error_key(error), "ui.err_update_check_failed");
        let recorded = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert!(recorded.contains("stage=check from=1.0.0 to=unknown result=failed err="));
        assert!(recorded.contains("endpoints"));
        assert!(!recorded.contains("private-fixture"));
    }

    #[test]
    fn download_and_install_failures_record_real_stage_results_and_keep_the_bundle() {
        fn reject(_: &[u8], _: &str) -> platform::UpdatePackageCheck {
            platform::UpdatePackageCheck::Rejected("publisher fixture rejected".into())
        }
        fn approve(bytes: &[u8], _: &str) -> platform::UpdatePackageCheck {
            assert_eq!(
                bytes, PACKAGE,
                "publisher must receive the same signed bytes"
            );
            platform::UpdatePackageCheck::Verified
        }
        let mut tampered = PACKAGE.to_vec();
        tampered[0] ^= 1;
        let cases = [
            (
                "403 Forbidden",
                Vec::new(),
                "download",
                "ui.err_update_download_failed",
                "HTTP 403",
            ),
            (
                "200 OK",
                tampered,
                "verify",
                "ui.err_update_publisher_rejected",
                "signature",
            ),
            (
                "200 OK",
                PACKAGE.to_vec(),
                "verify",
                "ui.err_update_publisher_rejected",
                "publisher fixture rejected",
            ),
            (
                "200 OK",
                PACKAGE.to_vec(),
                "install",
                "ui.err_update_install_failed",
                "",
            ),
        ];
        for (http_status, bytes, stage, key, detail) in cases {
            let scratch = tempfile::tempdir().unwrap();
            let exe = scratch.path().join("fixture.app/Contents/MacOS/original");
            fs::create_dir_all(exe.parent().unwrap()).unwrap();
            fs::write(&exe, b"isolated original executable").unwrap();
            let (endpoint, server) = serve_fixture(http_status, bytes);
            let app = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), Some(&endpoint));
            let updater = app
                .updater_builder()
                .no_proxy()
                .target("ppass-test")
                .executable_path(&exe)
                .build();
            let phases = std::sync::Arc::new(Mutex::new(Vec::new()));
            let events = phases.clone();
            let result = tauri::async_runtime::block_on(download(
                app.handle(),
                "99.0.0",
                Channel::new(move |event| {
                    events
                        .lock()
                        .unwrap()
                        .push(event.deserialize::<serde_json::Value>().unwrap());
                    Ok(())
                }),
                updater,
                if stage == "install" { approve } else { reject },
            ));
            let error = if stage == "install" {
                result.expect("valid download reaches installation");
                install(app.handle()).unwrap_err()
            } else {
                let error = result.expect_err("a failed check must block the production installer");
                assert_eq!(
                    error_key(install(app.handle()).unwrap_err()),
                    "ui.err_update_not_downloaded"
                );
                error
            };
            assert_eq!(error_key(error), key);
            server.join().unwrap();
            let recorded = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
            assert!(
                recorded.contains("stage=check from=1.0.0 to=99.0.0 result=ok"),
                "{recorded}"
            );
            if stage != "download" {
                assert!(
                    recorded.contains("stage=download from=1.0.0 to=99.0.0 result=ok"),
                    "{recorded}"
                );
                assert_eq!(phases.lock().unwrap().last().unwrap()["event"], "Verifying");
            }
            if stage == "install" {
                assert!(
                    recorded.contains("stage=verify from=1.0.0 to=99.0.0 result=ok"),
                    "{recorded}"
                );
                assert!(!app.state::<PendingUpdate>().receipt_path.exists());
            }
            let prefix = format!("stage={stage} from=1.0.0 to=99.0.0 result=failed err=");
            assert!(
                recorded
                    .lines()
                    .any(|line| line.contains(&prefix) && line.contains(detail)),
                "{recorded}"
            );
            assert!(!recorded.contains("private-fixture"));
            assert_eq!(fs::read(&exe).unwrap(), b"isolated original executable");
        }
    }

    fn test_startup(app: &AppHandle<tauri::test::MockRuntime>, marker_dir: &Path) {
        if let Some(receipt) = take_startup_receipt(app) {
            confirm_startup(app, receipt, |started| {
                crate::installer_failure_since(marker_dir, started)
            });
        }
    }

    fn write_test_receipt(app: &AppHandle<tauri::test::MockRuntime>, install_pending: bool) {
        app.state::<PendingUpdate>()
            .save_receipt(&RestartReceipt {
                from: "1.0.0".into(),
                to: Some("2.0.0".into()),
                install_pending,
            })
            .unwrap();
    }

    #[test]
    fn current_legacy_nsis_failure_closes_pending_install_without_clearing_banner() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        write_test_receipt(old.handle(), true);
        let marker = scratch.path().join("update-failed");
        fs::write(&marker, "install-failed\r\nservice=1\r\n").unwrap();

        test_startup(old.handle(), scratch.path());
        test_startup(old.handle(), scratch.path());

        assert!(
            marker.exists(),
            "the user-facing failure banner still needs this marker"
        );
        assert!(!old.state::<PendingUpdate>().receipt_path.exists());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert_eq!(
            log.matches(
                "stage=install from=1.0.0 to=unknown result=failed err=installer reported failure; update attempt unconfirmed"
            )
            .count(),
            1
        );
        assert!(log.contains("stage=install from=1.0.0 to=2.0.0 result=unconfirmed running=1.0.0"));
        assert!(!log.contains("to=2.0.0 result=failed"));
        assert!(!log.contains("stage=restart"));

        // A later manual installer could report the same version. The version is not an attempt ID.
        write_test_receipt(old.handle(), true);
        fs::write(&marker, "install-failed\r\nversion=2.0.0\r\nservice=0\r\n").unwrap();
        test_startup(old.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert_eq!(
            log.matches("to=unknown result=failed err=installer reported failure")
                .count(),
            2
        );
        assert!(!log.contains("to=2.0.0 result=failed"));
        assert!(!old.state::<PendingUpdate>().receipt_path.exists());
        assert!(marker.exists());
    }

    #[test]
    fn pending_receipt_cannot_claim_same_version_manual_install_succeeded() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let new = test_app(scratch.path(), "2.0.0", PUBKEY.trim(), None);
        write_test_receipt(old.handle(), true);
        test_startup(old.handle(), scratch.path());
        assert!(!old.state::<PendingUpdate>().receipt_path.exists());

        // Later opening the manually installed version cannot claim the abandoned receipt again.
        test_startup(new.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert_eq!(
            log.matches("stage=install from=1.0.0 to=2.0.0 result=unconfirmed running=1.0.0")
                .count(),
            1
        );
        assert!(!log.contains("running=2.0.0"));

        // Even if the manually installed version is the first process to open, the version alone
        // is only an observation of the new process, not confirmation from the original installer.
        write_test_receipt(old.handle(), true);
        test_startup(new.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert!(log.contains("stage=install from=1.0.0 to=2.0.0 result=unconfirmed running=2.0.0"));
        assert!(!log.contains("result=ok"));
        assert!(!log.contains("stage=restart"));
    }

    #[test]
    fn expired_receipt_is_discarded_before_considering_a_new_failure() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let state = old.state::<PendingUpdate>();
        write_test_receipt(old.handle(), true);
        fs::OpenOptions::new()
            .write(true)
            .open(&state.receipt_path)
            .unwrap()
            .set_modified(SystemTime::now() - RECEIPT_MAX_AGE - Duration::from_secs(1))
            .unwrap();
        fs::write(
            scratch.path().join("update-failed"),
            "install-failed\nservice=0\n",
        )
        .unwrap();

        test_startup(old.handle(), scratch.path());

        assert!(!state.receipt_path.exists());
        assert!(!scratch.path().join("desktop.log").exists());
    }

    #[test]
    fn only_the_matching_new_shell_acknowledges_a_requested_restart() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let other = test_app(scratch.path(), "3.0.0", PUBKEY.trim(), None);
        let new = test_app(scratch.path(), "2.0.0", PUBKEY.trim(), None);

        write_test_receipt(old.handle(), false);
        test_startup(other.handle(), scratch.path());
        test_startup(new.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert!(log.contains("stage=restart from=1.0.0 to=2.0.0 result=unconfirmed running=3.0.0"));
        assert!(!log.contains("result=ok"));

        write_test_receipt(old.handle(), false);
        test_startup(new.handle(), scratch.path());
        test_startup(new.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert_eq!(
            log.matches("stage=restart from=1.0.0 to=2.0.0 result=ok")
                .count(),
            1
        );
        assert!(!old.state::<PendingUpdate>().receipt_path.exists());

        assert_eq!(prepare_restart(old.handle()).unwrap(), None);
        test_startup(new.handle(), scratch.path());
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert!(
            log.contains("stage=restart from=1.0.0 to=unknown result=unconfirmed running=2.0.0")
        );
        assert!(!log.contains("to=unknown result=ok"));
    }

    #[test]
    fn receipt_write_failure_preserves_the_confirmed_restart_target() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let state = old.state::<PendingUpdate>();
        state.state.lock().unwrap().installed_target = Some("2.0.0".into());
        // An atomic replacement cannot replace a directory, even when the tests run as root.
        fs::create_dir(&state.receipt_path).unwrap();
        assert_eq!(
            prepare_restart(old.handle()).unwrap().as_deref(),
            Some("2.0.0")
        );
        let log = fs::read_to_string(scratch.path().join("desktop.log")).unwrap();
        assert!(log.contains("event=call_failed method=write update receipt err="));
        assert!(!log.contains("stage=restart"));
    }

    #[test]
    fn manual_restart_uses_only_a_completed_install_from_this_shell() {
        let scratch = tempfile::tempdir().unwrap();
        let old = test_app(scratch.path(), "1.0.0", PUBKEY.trim(), None);
        let state = old.state::<PendingUpdate>();
        let receipt = RestartReceipt {
            from: "1.0.0".into(),
            to: Some("2.0.0".into()),
            install_pending: false,
        };
        state.save_receipt(&receipt).unwrap();
        assert_eq!(prepare_restart(old.handle()).unwrap(), None);
        state.state.lock().unwrap().installed_target = receipt.to;
        assert_eq!(
            prepare_restart(old.handle()).unwrap().as_deref(),
            Some("2.0.0")
        );
    }

    /// #1267：升级后的 updater 插件（2.14，minisign-verify 0.3）仍按发版公钥验包：原样的包通过，
    /// 改一个字节被拒。`update_download` 里的验签就是这一步（`Update::download` 内部调同一个
    /// `verify`）。反证：把篡改那一行去掉（两份字节相同），第二条断言变红。
    #[test]
    fn tampered_update_package_is_rejected_by_the_updater_signature_check() {
        let mut context = mock_context(noop_assets());
        context.config_mut().plugins.0.insert(
            "updater".into(),
            serde_json::json!({ "pubkey": PUBKEY.trim(), "endpoints": [] }),
        );
        let app = mock_builder()
            .plugin(tauri_plugin_updater::Builder::new().build())
            .build(context)
            .expect("mock app");
        let updater = app
            .updater_builder()
            .pubkey(PUBKEY.trim())
            .target("ppass-test")
            // 不会发请求（下面用 restore_update），只是 build 要求至少一个地址。
            .endpoints(vec!["https://example.invalid/latest.json".parse().unwrap()])
            .expect("endpoints")
            .build()
            .expect("updater");
        let update = updater
            .restore_update(serde_json::json!({
                "version": "99.0.0",
                "platforms": { "ppass-test": {
                    "url": "https://example.invalid/pkg.bin",
                    "signature": SIGNATURE.trim(),
                } },
            }))
            .expect("manifest")
            .expect("99.0.0 is newer than the mock app");

        update.verify(PACKAGE).expect("原样的包验签通过");

        let mut tampered = PACKAGE.to_vec();
        tampered[0] ^= 0x01;
        assert!(update.verify(&tampered).is_err(), "改一个字节必须被拒");
    }
}
