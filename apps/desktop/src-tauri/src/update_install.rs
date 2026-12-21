//! #1121：应用内更新的下载与安装收在 Rust 里，安装前多一道发布者校验。
//!
//! 以前前端直接调 updater 插件的 download / install：插件只验 minisign 签名，没有
//! 地方插别的检查，而且网页能绕开任何外加的校验直接装。现在：
//! - 网页对 updater 插件只剩 `allow-check`（显示有没有新版、说明是什么）；
//! - 下载、校验、安装是这里的两个命令，校验和安装用**同一份内存里的字节**，中间不重新下载；
//! - 校验 = 插件自带的 minisign 验签（`Update::download` 内）+
//!   `platform::verify_update_package`（macOS：新包必须是团队 2WJUWVUJBN 签名的桌面主 App，
//!   且包内版本严格高于当前版本——防降级，#1116 P2-2）。
//!
//! 顺序与 #1060 一致：前端先 `update_download`（daemon 照常跑），再暂停 daemon，再
//! `update_install`。进度事件的形状与插件 JS 端的 `DownloadEvent` 相同，前端的进度逻辑不变。

use std::sync::Mutex;

use platform::update_limits::{
    with_limits, with_timeout, ByteBudget, MANIFEST_TIMEOUT, PACKAGE_MAX_BYTES, PACKAGE_TIMEOUT,
};
use serde::Serialize;
use tauri::ipc::Channel;
use tauri::Manager;
use tauri_plugin_updater::{Update, UpdaterExt};

use crate::ipc::ui_err;
use crate::service_state::ServiceStateManager;

type StagedUpdate = Option<(Update, Vec<u8>)>;

/// 已下载、已校验、等待安装的更新（含刚装完的内存态目标版本，供重启失败日志引用）。
#[derive(Default)]
pub(crate) struct PendingUpdate(Mutex<(StagedUpdate, Option<String>)>);

fn fail<R: tauri::Runtime, E: std::fmt::Display>(
    app: &tauri::AppHandle<R>,
    stage: &str,
    target: Option<&str>,
    err: E,
) -> String {
    let msg = err.to_string();
    if let Some(m) = app.try_state::<ServiceStateManager>() {
        m.log_update_failure(stage, &app.package_info().version.to_string(), target, &msg);
    }
    msg
}

/// #2438：`relaunch_shell` 失败返回点统一记入 `desktop.log`（仅用后端已知版本或 `unknown`）。
pub(crate) fn finish_relaunch<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    result: Result<Result<(), String>, String>,
) -> Result<(), String> {
    let res = result.and_then(|inner| inner);
    if let Err(ref err) = res {
        let target = app
            .try_state::<PendingUpdate>()
            .and_then(|p| p.0.lock().ok().and_then(|g| g.1.clone()));
        let _ = fail(app, "relaunch", target.as_deref(), err);
    }
    res
}

/// 与 `@tauri-apps/plugin-updater` 的 `DownloadEvent` 同形。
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

/// 再查一次更新（必须是前端展示给用户的那个版本），下载，验签（插件内），校验发布者，
/// 存起来等安装。任何一步不过都不留下可安装的东西。
#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn update_download(
    app: tauri::AppHandle,
    expected_version: String,
    on_event: Channel<DownloadEvent>,
) -> Result<(), String> {
    update_download_with(
        &app,
        &expected_version,
        on_event,
        platform::verify_update_package,
    )
    .await
}

async fn update_download_with<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    expected_version: &str,
    on_event: Channel<DownloadEvent>,
    verify_package: impl FnOnce(&[u8], &str) -> platform::UpdatePackageCheck,
) -> Result<(), String> {
    let pending = app.state::<PendingUpdate>();
    *pending.0.lock().map_err(|e| fail(app, "check", None, e))? = (None, None);

    // #1151：清单有总时长上限（插件内部读清单没有字节回调，大小只能靠超时兜）。
    let updater = app.updater().map_err(|e| fail(app, "check", None, e))?;
    let update = with_timeout(MANIFEST_TIMEOUT, updater.check())
        .await
        .map_err(|e| fail(app, "check", None, e))?
        .ok_or_else(|| {
            let _ = fail(app, "check", None, "no update in manifest");
            ui_err("ui.err_update_none", &[])
        })?;
    let target = update.version.clone();
    if target != expected_version {
        let _ = fail(app, "check", Some(&target), "manifest version mismatch");
        return Err(ui_err(
            "ui.err_update_version_changed",
            &[("found", &target), ("shown", &expected_version)],
        ));
    }

    // #1151：安装包有大小上限与总时长上限。字节回调同时喂进 ByteBudget；超限即丢弃下载
    // （连接随之关闭），不留下可安装的东西。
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
    .map_err(|e| fail(app, "download", Some(&target), e))?;

    // #1116 P2-2：包内（签名封装覆盖的）版本必须严格高于正在运行的版本——清单里的版本号不签名，不能信。
    let current = app.package_info().version.to_string();
    match verify_package(&bytes, &current) {
        platform::UpdatePackageCheck::Verified => {}
        platform::UpdatePackageCheck::NotChecked(why) => {
            // 不是通过，是本平台还不能检查：记下来，照常走（只有 minisign 那一道）。
            eprintln!("#1121: 更新包未做发布者校验：{why}");
        }
        // #1155：Windows 没有发布者签名，只做了「包内版本严格高于当前」这一道。
        // 单独记一条：这不是签名校验通过，别把日志读成 Verified。
        platform::UpdatePackageCheck::VersionOnly => {
            eprintln!("#1155: Windows 更新包只做了防降级校验（无发布者签名）");
        }
        platform::UpdatePackageCheck::Rejected(why) => {
            let _ = fail(app, "verify", Some(&target), &why);
            return Err(ui_err(
                "ui.err_update_publisher_rejected",
                &[("reason", &why)],
            ));
        }
    }

    pending
        .0
        .lock()
        .map_err(|e| fail(app, "verify", Some(&target), e))?
        .0 = Some((update, bytes));
    Ok(())
}

/// 安装 [`update_download`] 校验过的那份字节。没有就报错，不会临时再下载。
#[tauri::command]
pub(crate) async fn update_install(app: tauri::AppHandle) -> Result<(), String> {
    update_install_impl(&app).await
}

async fn update_install_impl<R: tauri::Runtime>(app: &tauri::AppHandle<R>) -> Result<(), String> {
    let pending = app.state::<PendingUpdate>();
    let taken = pending
        .0
        .lock()
        .map_err(|e| fail(app, "install", None, e))?
        .0
        .take();
    let (update, bytes) = taken.ok_or_else(|| {
        let _ = fail(app, "install", None, "no downloaded update");
        ui_err("ui.err_update_not_downloaded", &[])
    })?;
    let target = update.version.clone();
    update
        .install(bytes)
        .map_err(|e| fail(app, "install", Some(&target), e))?;
    if let Ok(mut g) = pending.0.lock() {
        g.1 = Some(target);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use tauri::test::{mock_builder, mock_context, noop_assets};
    use tauri_plugin_updater::UpdaterExt;

    const PUBKEY: &str = include_str!("../tests/fixtures/update-tamper/test.key.pub");
    const SIGNATURE: &str = include_str!("../tests/fixtures/update-tamper/pkg.bin.sig");
    const PACKAGE: &[u8] = include_bytes!("../tests/fixtures/update-tamper/pkg.bin");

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

    fn serve_once(status: &str, ct: &str, body: Vec<u8>) -> String {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let hdr = format!(
            "HTTP/1.1 {status}\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        std::thread::spawn(move || {
            if let Ok((mut s, _)) = l.accept() {
                let _ = s.read(&mut [0u8; 2048]);
                let _ = s.write_all(hdr.as_bytes());
                let _ = s.write_all(&body);
            }
        });
        format!("http://{addr}")
    }

    fn mock_app(
        endpoint: &str,
        log_path: std::path::PathBuf,
    ) -> tauri::App<tauri::test::MockRuntime> {
        use tauri::Manager;
        let mut ctx = mock_context(noop_assets());
        ctx.config_mut().plugins.0.insert(
            "updater".into(),
            serde_json::json!({
                "pubkey": PUBKEY.trim(),
                "endpoints": [endpoint],
                "dangerousInsecureTransportProtocol": true,
            }),
        );
        let app = mock_builder()
            .plugin(
                tauri_plugin_updater::Builder::new()
                    .target("ppass-test")
                    .build(),
            )
            .build(ctx)
            .unwrap();
        app.manage(super::PendingUpdate::default());
        app.manage(crate::service_state::ServiceStateManager::new(
            crate::service_state::ServiceState::Stopped,
            log_path,
        ));
        app
    }

    fn manifest_bytes(ver: &str, url: &str) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({
            "version": ver,
            "platforms": { "ppass-test": { "url": url, "signature": SIGNATURE.trim() } }
        }))
        .unwrap()
    }

    /// #2438 INV-2 & INV-4：五阶段（check / download / verify / install / relaunch）真实失败返回点
    /// 均写入阶段、当前版本、后端已知目标版本（不信调用方伪造版本，未知标 unknown）与脱敏底层错误，
    /// 且不唤醒用户已停用服务。
    #[test]
    fn five_stage_failures_log_stage_versions_and_scrubbed_errors() {
        use tauri::async_runtime::block_on;
        use tauri::Manager;

        let tmp = tempfile::tempdir().unwrap();
        let log_path = tmp.path().join("logs").join("desktop.log");
        let run_dl =
            |ep: &str, exp: &str, verify: fn(&[u8], &str) -> platform::UpdatePackageCheck| {
                let app = mock_app(ep, log_path.clone());
                let ch = tauri::ipc::Channel::new(|_| Ok(()));
                assert!(
                    block_on(super::update_download_with(app.handle(), exp, ch, verify)).is_err()
                );
                app
            };

        // 1a/1b) check 500 & 清单版本不匹配：绝不信调用方伪造版本
        let ep = format!(
            "{}/m?token=checkSecret42",
            serve_once("500 ERR", "text/plain", b"boom".into())
        );
        let app = run_dl(&ep, "99.9.9-spoof", platform::verify_update_package);
        let cur = app.package_info().version.to_string();
        let m_url = format!(
            "{}/m",
            serve_once(
                "200 OK",
                "application/json",
                manifest_bytes("99.0.0", "http://127.0.0.1:1/p")
            )
        );
        run_dl(&m_url, "88.0.0-spoof", platform::verify_update_package);

        // 2) download 500（URL 查询参数脱敏）
        let p_err = format!(
            "{}/p?token=dlSecret99&sig=sigLeak",
            serve_once("500 ERR", "text/plain", b"fail".into())
        );
        let m_dl = format!(
            "{}/m",
            serve_once(
                "200 OK",
                "application/json",
                manifest_bytes("99.0.0", &p_err)
            )
        );
        run_dl(&m_dl, "99.0.0", platform::verify_update_package);

        // 3) verify 拒绝（含私人路径/账号/凭据/URL 凭据与查询参数/换行）
        let p_ok = format!(
            "{}/p",
            serve_once("200 OK", "application/octet-stream", PACKAGE.to_vec())
        );
        let m_ver = format!(
            "{}/m",
            serve_once(
                "200 OK",
                "application/json",
                manifest_bytes("99.0.0", &p_ok)
            )
        );
        let app = run_dl(&m_ver, "99.0.0", |_, _| {
            platform::UpdatePackageCheck::Rejected(
                "open /Users/alice/SecretDocs/a.tar.gz for alice@example.com \
                 Authorization: Bearer ghp_1234567890secret \
                 https://bob:hunter2@upd.example.com/p?token=tok123\nline2"
                    .into(),
            )
        });

        // 4a/4b) install 未下载 -> unknown；已暂存 99.0.0 但坏包 -> 99.0.0
        assert!(block_on(super::update_install_impl(app.handle())).is_err());
        let upd = app
            .updater_builder()
            .pubkey(PUBKEY.trim())
            .target("ppass-test")
            .endpoints(vec!["https://example.invalid/m".parse().unwrap()])
            .unwrap()
            .build()
            .unwrap();
        let staged = upd
            .restore_update(
                serde_json::from_slice(&manifest_bytes("99.0.0", "https://example.invalid/p"))
                    .unwrap(),
            )
            .unwrap()
            .unwrap();
        app.state::<super::PendingUpdate>().0.lock().unwrap().0 = Some((staged, b"bad".into()));
        assert!(block_on(super::update_install_impl(app.handle())).is_err());

        // 5a/5b) relaunch：无已知已装版本 -> unknown；刚装完 99.0.0 -> 99.0.0
        let win_err = "relaunch C:\\Users\\bob\\Priv\\P-Pass.exe /var/folders/6v/abc123/T/x password=topSecret";
        assert!(super::finish_relaunch(app.handle(), Ok(Err(win_err.into()))).is_err());
        app.state::<super::PendingUpdate>().0.lock().unwrap().1 = Some("99.0.0".into());
        assert!(super::finish_relaunch(app.handle(), Err("kickstart failed".into())).is_err());

        // INV-4：失败后用户已停用服务保持 Stopped
        assert_eq!(
            app.state::<crate::service_state::ServiceStateManager>()
                .current(),
            crate::service_state::ServiceState::Stopped
        );

        let text = std::fs::read_to_string(&log_path).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        let want = [
            "check:unknown",
            "check:99.0.0",
            "download:99.0.0",
            "verify:99.0.0",
            "install:unknown",
            "install:99.0.0",
            "relaunch:unknown",
            "relaunch:99.0.0",
        ];
        assert_eq!(lines.len(), want.len(), "each failure = 1 line:\n{text}");
        for (line, pair) in lines.iter().zip(want) {
            let (stage, target) = pair.split_once(':').unwrap();
            assert!(
                line.contains(&format!(
                    "event=update_failed stage={stage} current={cur} target={target}"
                )),
                "{line}"
            );
        }
        assert!(
            lines[3].contains("<path>")
                && lines[3].contains("<redacted_account>")
                && lines[3].contains("?<redacted>"),
            "{}",
            lines[3]
        );
        assert!(
            lines[6].contains("<path>")
                && lines[6].contains("<temp_path>")
                && lines[6].contains("password=<redacted>"),
            "{}",
            lines[6]
        );
        let leaks = "99.9.9-spoof 88.0.0-spoof checkSecret42 dlSecret99 sigLeak \
                     alice SecretDocs ghp_1234567890secret hunter2 tok123 bob abc123 topSecret";
        for secret in leaks.split_whitespace() {
            assert!(!text.contains(secret), "leaked `{secret}` in:\n{text}");
        }
    }
}
