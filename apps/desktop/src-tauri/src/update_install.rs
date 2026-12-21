//! 更新器由桌面壳调用。网页只拿展示用版本和进度，安装只消费已验证的同一份字节。

use std::{io, sync::Mutex};

use platform::update_limits::{
    with_limits, with_timeout, ByteBudget, LimitError, MANIFEST_TIMEOUT, PACKAGE_MAX_BYTES,
    PACKAGE_TIMEOUT,
};
use platform::PlatformAdapter as _;
use serde::Serialize;
use tauri::ipc::Channel;
use tauri::{AppHandle, Manager, Runtime};
use tauri_plugin_updater::{Error as UpdaterError, Update, UpdaterExt};

use crate::ipc::ui_err;
use crate::service_state::ServiceStateManager;

#[derive(Default)]
pub(crate) struct PendingUpdate(Mutex<Option<(Update, Vec<u8>)>>);

#[derive(Clone, Copy)]
pub(crate) enum Stage {
    Check,
    Download,
    Verify,
    Install,
    Restart,
}

impl Stage {
    pub(crate) fn as_str(self) -> &'static str {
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
    app.state::<ServiceStateManager>().log_update_failure(
        stage.as_str(),
        &app.package_info().version.to_string(),
        target,
        detail,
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
    Finished,
}

#[derive(Serialize)]
pub(crate) struct AvailableUpdate {
    version: String,
}

#[tauri::command]
pub(crate) async fn update_check(app: tauri::AppHandle) -> Result<Option<AvailableUpdate>, String> {
    Ok(check(&app, None).await?.map(|update| AvailableUpdate {
        version: update.version,
    }))
}

async fn check<R: Runtime>(
    app: &AppHandle<R>,
    target: Option<&str>,
) -> Result<Option<Update>, String> {
    let updater = app
        .updater()
        .map_err(|e| fail_updater(app, Stage::Check, target, &e))?;
    with_timeout(MANIFEST_TIMEOUT, updater.check())
        .await
        .map_err(|e| match e {
            LimitError::Inner(e) => fail_updater(app, Stage::Check, target, &e),
            limit => fail(app, Stage::Check, target, &limit.to_string()),
        })
}

// 重新查询并核对界面确认的版本。任何失败都不会留下待安装的字节。
#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn update_download(
    app: tauri::AppHandle,
    expected_version: String,
    on_event: Channel<DownloadEvent>,
) -> Result<(), String> {
    download(&app, &expected_version, on_event).await
}

async fn download<R: Runtime>(
    app: &AppHandle<R>,
    expected_version: &str,
    on_event: Channel<DownloadEvent>,
) -> Result<(), String> {
    let pending = app.state::<PendingUpdate>();
    let target = Some(expected_version);
    *pending.0.lock().map_err(|_| {
        fail(
            app,
            Stage::Check,
            target,
            "pending update state unavailable",
        )
    })? = None;
    let update = check(app, target).await?.ok_or_else(|| {
        log_failure(
            app,
            Stage::Check,
            target,
            "no update offered at download time",
        );
        ui_err("ui.err_update_none", &[])
    })?;
    if update.version != expected_version {
        log_failure(
            app,
            Stage::Check,
            target,
            &format!("release changed to {}", update.version),
        );
        // expected_version 来自网页。只向用户回显清单里经过解析的版本。
        return Err(ui_err(
            "ui.err_update_version_changed",
            &[("found", &update.version)],
        ));
    }

    let budget = ByteBudget::new(PACKAGE_MAX_BYTES);
    let mut started = false;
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
                let _ = on_event.send(DownloadEvent::Finished);
            },
        ),
    )
    .await
    .map_err(|e| match e {
        LimitError::Inner(e) => fail_updater(app, Stage::Download, target, &e),
        limit => fail(app, Stage::Download, target, &limit.to_string()),
    })?;

    let current = app.package_info().version.to_string();
    let verification = crate::off_main(move || {
        let result = platform::verify_update_package(&bytes, &current);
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

    *pending.0.lock().map_err(|_| {
        fail(
            app,
            Stage::Verify,
            target,
            "pending update state unavailable",
        )
    })? = Some((update, verification.0));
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
    let taken = app
        .state::<PendingUpdate>()
        .0
        .lock()
        .map_err(|_| {
            fail(
                app,
                Stage::Install,
                None,
                "pending update state unavailable",
            )
        })?
        .take();
    let (update, bytes) = taken.ok_or_else(|| {
        log_failure(app, Stage::Install, None, "no verified update available");
        ui_err("ui.err_update_not_downloaded", &[])
    })?;
    update
        .install(bytes)
        .map_err(|e| fail_updater(app, Stage::Install, Some(&update.version), &e))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tauri::test::{mock_builder, mock_context, noop_assets};

    const PUBKEY: &str = include_str!("../tests/fixtures/update-tamper/test.key.pub");
    const SIGNATURE: &str = include_str!("../tests/fixtures/update-tamper/pkg.bin.sig");
    const PACKAGE: &[u8] = include_bytes!("../tests/fixtures/update-tamper/pkg.bin");

    /// #2438 手动用真包验收，目录必须是 /private/tmp 下的独立副本。
    /// `REPRO_APP` 隔离的 .app 副本，`REPRO_CURRENT` 其当前版本，`REPRO_PUBKEY` 发版公钥，
    /// `REPRO_MANIFEST_URL` 官方签名更新包的 HTTPS 清单。
    #[test]
    #[ignore]
    fn manual_repro_install_into_isolated_bundle() {
        let t0 = std::time::Instant::now();
        let app_path = std::fs::canonicalize(std::env::var_os("REPRO_APP").expect("REPRO_APP"))
            .expect("isolated app");
        let current = std::env::var("REPRO_CURRENT").expect("REPRO_CURRENT");
        let version = || {
            platform::test_support::isolated_update_bundle_version(&app_path)
                .expect("isolated app version")
        };
        assert_eq!(version(), current);
        let mut context = mock_context(noop_assets());
        context.package_info_mut().version = current.parse().expect("old app version");
        context.config_mut().plugins.0.insert(
            "updater".into(),
            serde_json::json!({
                "pubkey": std::env::var("REPRO_PUBKEY").expect("REPRO_PUBKEY"),
                "endpoints": [std::env::var("REPRO_MANIFEST_URL").expect("REPRO_MANIFEST_URL")]
            }),
        );
        let app = mock_builder()
            .plugin(tauri_plugin_updater::Builder::new().build())
            .build(context)
            .expect("mock app");
        let exe = app_path.join("Contents/MacOS/p-pass-desktop");
        let updater = app
            .updater_builder()
            .executable_path(exe)
            .build()
            .expect("updater");
        let update =
            tauri::async_runtime::block_on(with_timeout(MANIFEST_TIMEOUT, updater.check()))
                .expect("check")
                .expect("newer");
        eprintln!("[{:?}] check ok: {}", t0.elapsed(), update.version);
        let budget = ByteBudget::new(PACKAGE_MAX_BYTES);
        let bytes = tauri::async_runtime::block_on(with_limits(
            PACKAGE_TIMEOUT,
            budget.clone(),
            update.download(|chunk, total| budget.on_chunk(chunk, total), || {}),
        ))
        .expect("download + minisign verify");
        eprintln!(
            "[{:?}] download+minisign ok: {} bytes",
            t0.elapsed(),
            bytes.len()
        );
        let verification = platform::verify_update_package(&bytes, &current);
        eprintln!(
            "[{:?}] verify_update_package => {verification:?}",
            t0.elapsed()
        );
        if !matches!(verification, platform::UpdatePackageCheck::Verified) {
            assert_eq!(version(), current);
            panic!("verify failed before replacement at version {current}");
        }
        update.install(bytes).expect("install");
        assert_eq!(version(), update.version);
        eprintln!(
            "[{:?}] installed: {current} → {}",
            t0.elapsed(),
            update.version
        );
    }

    #[test]
    fn updater_failures_keep_the_stage_and_system_details_without_private_input() {
        let scratch = tempfile::tempdir().unwrap();
        let log = scratch.path().join("desktop.log");
        let mut context = mock_context(noop_assets());
        context.config_mut().plugins.0.insert(
            "updater".into(),
            serde_json::json!({ "pubkey": PUBKEY.trim(), "endpoints": [] }),
        );
        let app = mock_builder()
            .manage(ServiceStateManager::new(
                crate::service_state::ServiceState::Running,
                log.clone(),
            ))
            .manage(PendingUpdate::default())
            .plugin(tauri_plugin_updater::Builder::new().build())
            .build(context)
            .unwrap();
        let handle = app.handle();
        let current = handle.package_info().version.to_string();
        let target = Some("0.14.1-test.1");
        let key =
            |err: String| serde_json::from_str::<serde_json::Value>(&err).unwrap()["key"].clone();

        let check_error = tauri::async_runtime::block_on(check(handle, None))
            .err()
            .unwrap();
        assert_eq!(key(check_error), "ui.err_update_check_failed");
        let download_error = UpdaterError::Network("Download request failed with status: 403 https://example.invalid/?token=private-fixture".into());
        assert_eq!(
            key(fail_updater(
                handle,
                Stage::Download,
                target,
                &download_error
            )),
            "ui.err_update_download_failed"
        );

        let signature_error =
            UpdaterError::SignatureUtf8("secret-account:/Users/private-fixture".into());
        assert_eq!(
            key(fail_updater(
                handle,
                Stage::Download,
                target,
                &signature_error
            )),
            "ui.err_update_publisher_rejected"
        );

        let install_error = install(handle).unwrap_err();
        assert_eq!(key(install_error), "ui.err_update_not_downloaded");
        let locked = UpdaterError::Io(io::Error::from_raw_os_error(32));
        let expected = if platform::adapter().is_file_in_use_os_error(32) {
            "ui.update_failed_file_locked"
        } else {
            "ui.err_update_install_failed"
        };
        assert_eq!(
            key(fail_updater(handle, Stage::Install, target, &locked)),
            expected
        );

        let recorded = std::fs::read_to_string(log).unwrap();
        for (stage, target, detail) in [
            ("check", "-", "endpoints"),
            ("download", "0.14.1-test.1", "HTTP 403"),
            ("verify", "0.14.1-test.1", "signature is not UTF-8"),
            ("install", "-", "no verified update"),
            ("install", "0.14.1-test.1", "os error 32"),
        ] {
            let fields = format!("stage={stage} from={current} to={target} result=failed err=");
            assert!(
                recorded
                    .lines()
                    .any(|line| line.contains(&fields) && line.contains(detail)),
                "{recorded}"
            );
        }
        assert!(!recorded.contains("private-fixture"));
        assert!(!recorded.contains("secret-account"));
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
