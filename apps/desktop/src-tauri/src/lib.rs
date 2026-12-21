//! P-Pass 桌面壳（T-041, ADR-012）：壳 = UI + 托管（#1046，S3）。
//!
//! - **UI**：把 daemon 给出的结论呈现出来、接收输入；业务判断不在这里（经本机
//!   IPC 与 daemon 的一次性 `config` / `diag` 子命令调用核心）。
//! - **托管**：mac / Windows 的发行层——拉起 daemon、开机自启登记、用户停服标记、
//!   更新后新壳启动对账、自动换内核。判据与动作在 [`distribution`]（纯 Rust，不依赖
//!   Tauri），Tauri command 只负责调用；核心里没有托管代码（门禁 G2/G3）。

// DESK-33 (#325)：clippy.toml 禁止产品代码直接 `Command::new`；单元测试
// 里的子进程（拉起测试二进制自身等）不面向用户，统一放行。
#![cfg_attr(test, allow(clippy::disallowed_methods))]

mod daemon_api;
mod daemon_cli;
mod distribution;
mod ipc;
mod motion_protocol;
mod original_protocol;
mod pair_qr;
mod service_state;
mod thumb_protocol;
mod update_install;

// QA-09 迁移（#211）：桌面壳现在有 9 个地方要调 platform 的能力，
// 每个函数各写一遍 `use ... as _` 已经不划算；提到文件级。
use distribution::{
    daemon_is_unmanaged, kernel_convergence_verdict, reconcile_autostart_registration,
    self_heal_allowed, should_pause_for_update, show_wizard, take_update_pause,
    update_resume_needed, user_daemon_fallback_allowed, Configured, DaemonAnswer, KernelFacts,
    KernelVerdict, ShellHome,
};
use platform::{HostingAdapter as _, PlatformAdapter as _};
use serde_json::{json, Value};
use service_state::{ServiceState, ServiceStateManager};
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::Emitter;
use tauri::Manager;

// UPD-01: updater plugin（pubkey/endpoints 在 tauri.conf.json）。#1121：构建期不生成
// updater 产物（createUpdaterArtifacts 关），签名只在发布流水线的独立签名步骤做。
// 注意：tauri-plugin-updater 2.10 的 build() 返回带 Config 的 TauriPlugin，
// 需内联注册（独立函数标注单参数类型会类型不匹配）。

// ── I18N-03 (#492)：托盘菜单文案 ───────────────────────────────────────
// 与前端同一份桌面字典：编译期 include_str! apps/desktop/src/i18n/*.json，不另开
// 副本（#1302：托盘只用桌面自己的 ui.* key，不需要跨端集合 assets/i18n）。系统语言由前端报上来（`set_tray_locale`，传的就是它自己按
// navigator.language 判出来的 zh / en），所以托盘和窗口永远同一种语言；在前端
// 报到之前（启动后不到一秒，以及前端还没起来时的安装位置对话框），按平台适配器
// 的 `system_locale()` 定初值：zh* → zh，其它和读不到 → en（B6，#1043）。
const I18N_EN: &str = include_str!("../../src/i18n/en.json");
const I18N_ZH: &str = include_str!("../../src/i18n/zh.json");

/// #550：托盘「导出诊断包」的菜单 id——TRAY_ITEMS 与 on_menu_event 的分支
/// 共用这一个常量，拼错不会被 match 的 `_ => {}` 静默吞掉。
const TRAY_EXPORT_LOGS: &str = "export_logs";

/// 托盘菜单项 id → 字典 key（数组顺序即菜单顺序）。
const TRAY_ITEMS: [(&str, &str); 4] = [
    ("show", "ui.tray_open"),
    (TRAY_EXPORT_LOGS, "ui.tray_export_logs"),
    ("stop", "ui.stop_service"),
    ("quit", "ui.tray_quit"),
];

/// #550：托盘点「导出诊断包」时发给前端的事件名。前端收到后走窗口里原来
/// 那条 `exportLogs()`（同一个 export_logs_bundle、同一套提示文案）。
const EVENT_EXPORT_LOGS_REQUESTED: &str = "export-logs-requested";

/// DESK-28：把主窗口拉到前台——unminimize 不能省（最小化时 show() 恢复
/// 不了它，#170 真机实测）；show 管「隐藏→可见」，unminimize 管
/// 「最小化→还原」，是两件独立的事。
fn bring_main_window_to_front(app: &tauri::AppHandle) {
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
    }
}

/// B6（#1043）：托盘与安装位置对话框的**初始**语言（前端起来后会用
/// `set_tray_locale` 报它实际用的语言）。系统语言由平台适配器回答；只有明确是
/// 中文才用中文，读不到一律英文（改前读 `LANG`，为空时默认中文——英文 Windows
/// 与从访达启动的 macOS GUI 都拿不到 `LANG`，于是显示中文）。
fn tray_locale(system_locale: Option<&str>) -> &'static str {
    match system_locale {
        Some(tag) if tag.trim().to_lowercase().starts_with("zh") => "zh",
        _ => "en",
    }
}

/// 本机的 [`tray_locale`]。
fn system_tray_locale() -> &'static str {
    tray_locale(platform::adapter().system_locale().as_deref())
}

/// 取一条托盘文案；key 缺失时退回 key 本身（与前端 t() 同一兜底）。
fn tray_text(locale: &str, key: &str) -> String {
    let raw = if locale == "zh" { I18N_ZH } else { I18N_EN };
    serde_json::from_str::<Value>(raw)
        .ok()
        .and_then(|v| v.get(key).and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_else(|| key.to_string())
}

/// DESK-68 (#996)：本进程是不是从正式安装位置启动的；不是就弹系统对话框说明
/// 怎么办，返回 `false`。判据在平台层（`HostingAdapter::is_install_location`）。
///
/// 用 rfd 直接弹（tauri-plugin-dialog 的底层，已在依赖树里）：这时 Tauri 还没
/// 起来，也不该为一个提示把整个应用跑起来。读不到自身路径时放行——拦了用户
/// 也无从照提示去做。
fn running_from_install_location() -> bool {
    let adapter = platform::hosting();
    let Ok(exe) = std::env::current_exe() else {
        return true;
    };
    if adapter.is_install_location(&exe) {
        return true;
    }
    let locale = system_tray_locale();
    rfd::MessageDialog::new()
        .set_level(rfd::MessageLevel::Warning)
        .set_title(tray_text(locale, "ui.install_location_required_title"))
        .set_description(tray_text(locale, adapter.install_location_hint_key()))
        .set_buttons(rfd::MessageButtons::Ok)
        .show();
    false
}

/// 已建好的托盘菜单项（key, item），`set_tray_locale` 据此改字。
struct TrayMenuItems(Vec<(&'static str, MenuItem<tauri::Wry>)>);

/// 前端启动时报一次它用的语言，托盘菜单跟着换字。
#[tauri::command]
fn set_tray_locale(app: tauri::AppHandle, lang: String) {
    let locale = tray_locale(Some(&lang));
    if let Some(items) = app.try_state::<TrayMenuItems>() {
        for (key, item) in &items.0 {
            let _ = item.set_text(tray_text(locale, key));
        }
    }
}

/// #1253：照片库找不到 = 备份全线停摆，窗口程序在运行时要让人看到。进入时把主窗口拉到前台，
/// 程序坞图标持续跳动直到用户点开（Critical），菜单栏图标旁标「!」、悬停提示换成原因；恢复后撤掉。
/// 窗口程序没在运行时由后台服务发系统通知，不替用户把窗口程序拉起来。
/// `lang` 与 [`set_tray_locale`] 一样由前端报。纯托盘 / 窗口操作，不等任何结果。
#[tauri::command]
fn set_library_alert(app: tauri::AppHandle, active: bool, lang: String) {
    let locale = tray_locale(Some(&lang));
    if let Some(tray) = app.tray_by_id("main") {
        let _ = tray.set_title(active.then_some("!"));
        let tip = if active {
            format!("P-Pass · {}", tray_text(locale, "ui.library_missing_title"))
        } else {
            "P-Pass".to_string()
        };
        let _ = tray.set_tooltip(Some(tip));
    }
    if active {
        bring_main_window_to_front(&app);
        if let Some(win) = app.get_webview_window("main") {
            let _ = win.request_user_attention(Some(tauri::UserAttentionType::Critical));
        }
    }
}

// MOB-47: 视频弹窗走 asset 协议从磁盘直接 streaming 播放，避免把整段
// 视频 base64 拉进内存。安全契约（L2 审查修）：
// - 渲染进程只传资产 hash，绝不传文件系统路径；
// - 后端用该 hash 走 daemon 可信的 `asset.path`（记录查找 → 库根 + rel_path），
//   拿到路径后 canonicalize（解析软链）并核对是真实存在的普通文件；
// - 只授权这一个文件（`allow_file`），不授权目录、不授权父目录，
//   不留任意路径提权口子。
// 返回值是 canonicalized 后的绝对路径（前端 convertFileSrc 用）。
// 失败返回 Err → 前端落到 thumb.get 缩略图兜底。
//
// 注意：tauri::Manager::asset_protocol_scope 是 #[cfg(feature =
// "protocol-asset")]（不在 default），需在 src-tauri/Cargo.toml 显式
// 声明该 feature（已在 MOB-47 加）。
#[tauri::command]
async fn allow_media_scope(app: tauri::AppHandle, hash: String) -> Result<String, String> {
    off_main(move || allow_media_scope_blocking(app, hash)).await?
}

fn allow_media_scope_blocking(app: tauri::AppHandle, hash: String) -> Result<String, String> {
    use tauri::Manager;
    let file = resolve_asset_file(&hash, false)?;
    // 只放开这一个文件（不是目录层、不是父目录）。
    app.asset_protocol_scope()
        .allow_file(&file)
        .map_err(|e| format!("授权媒体文件失败：{e}"))?;
    Ok(file.to_string_lossy().into_owned())
}

// 网页只传资产标识；根路径限制由 daemon 的 `asset.path` 负责。
fn resolve_asset_file(hash: &str, for_photo_open: bool) -> Result<std::path::PathBuf, String> {
    let resp = ipc::DaemonHandle::discover()?.call(
        "asset.path",
        json!({ "hash": hash, "for_photo_open": for_photo_open }),
    )?;
    asset_file_from_reply(&resp, for_photo_open)
}

fn asset_file_from_reply(resp: &Value, for_photo_open: bool) -> Result<std::path::PathBuf, String> {
    // 旧后台会忽略未知参数；只有明确确认过的回复才能交给系统打开。
    if for_photo_open && resp["photo_open_allowed"].as_bool() != Some(true) {
        return Err(ipc::ui_err("ui.photo_open_original_failed", &[]));
    }
    validate_asset_file(std::path::Path::new(path_from_reply(resp)?))
}

/// 授权前校验：canonicalize（解析软链）+ 必须是普通文件。路径必须来自
/// daemon 的 `asset.path`（记录查找），本函数从不接受渲染进程直接给的路径。
fn validate_asset_file(path: &std::path::Path) -> Result<std::path::PathBuf, String> {
    let canon = std::fs::canonicalize(path).map_err(|e| format!("资产文件不可达：{e}"))?;
    if !canon.is_file() {
        return Err("资产路径不是普通文件".to_string());
    }
    Ok(canon)
}

/// #413 §7: desktop system notification (the low-space warning). The shell
/// only relays already-localized text; the "when" rule lives in the
/// daemon (`crates/daemon/src/low_space.rs`, #1044), the "how" in the platform adapter
/// (macOS: osascript, best effort; Windows: toast, DESK-17).
#[tauri::command]
async fn notify_system(title: String, body: String) -> Result<(), String> {
    off_main(move || notify_system_blocking(title, body)).await
}

fn notify_system_blocking(title: String, body: String) {
    platform::adapter().notify(&title, &body);
}

/// Daemon reachable?（壳内部探测用；#1041 起不再注册成前端 command——前端从不 invoke）
fn daemon_online() -> bool {
    ipc::DaemonHandle::discover()
        .and_then(|d| d.call("status", json!({})))
        .is_ok()
}

/// F5（v0.10.3-test.1 回归 W2）：启动类动作（重启 / 自愈 / 启动）收尾时，按此刻的事实落状态。
///
/// 服务状态平时只由事件流驱动：连接**新建立**时翻成 running。启动类动作中途会置
/// starting（`begin_start`）或在失败时置 unreachable；可事件流若一直连着（新 daemon 早
/// 已就绪、连接没断），就不会再有「新建立」把状态翻回来，窗口停在「启动中」——服务其实
/// 正常。所以动作结束时，无论成败都问一次 `status`，以它为准。
fn settle_after_start_action(
    app: &tauri::AppHandle,
    manager: &ServiceStateManager,
    action_ok: bool,
    reason: &str,
) {
    let answering = daemon_online();
    if answering {
        manager.note_connected();
    }
    if let Some(next) = state_after_start_action(
        manager.current(),
        action_ok,
        answering,
        onboarding_finished_now(),
    ) {
        manager.set(app, next, Some(reason));
    }
}

/// [`settle_after_start_action`] 的判据（纯函数，单测覆盖）：
/// - 答上 `status` ⇒ 以事实为准（与事件流 open 同一条规则 `after_connection`）；
/// - 没答上、动作本身成功 ⇒ 不动，还在起，交给事件流与启动宽限期；
/// - 没答上、动作失败 ⇒ unreachable。
fn state_after_start_action(
    current: ServiceState,
    action_ok: bool,
    answering: bool,
    onboarded: bool,
) -> Option<ServiceState> {
    if answering {
        Some(current.after_connection(onboarded))
    } else if action_ok {
        None
    } else {
        Some(ServiceState::Unreachable)
    }
}

/// DESK-63 (#946): the shell's initial service state, derived from the same
/// three facts `wizard_state` reads. Keeping it next to the marker helpers
/// means "user stopped" cannot mean one thing to the wizard and another to
/// the state machine.
fn initial_service_state() -> ServiceState {
    let home = ShellHome::current();
    let installed = platform::hosting().autostart_installed().unwrap_or(false);
    // #1246：「不知道」（服务登记着但还没连上）按配过起步——Starting 等它、超时走错误页。
    ServiceState::initial(
        home.configured() != Configured::No,
        installed,
        home.user_stopped(),
    )
}

/// #1253：此刻向导算不算走完——与壳启动时同一张判定表（[`initial_service_state`]），
/// 只是用连上那一刻的事实：服务答「已配置」（含找不到照片库）且常驻服务已登记 ⇒ 走完了。
/// 向导中途（库位置写了、常驻服务还没登记）仍算没走完，不会被一次连接踢出向导。
fn onboarding_finished_now() -> bool {
    initial_service_state() != ServiceState::NotConfigured
}

/// DESK-63 (#946): snapshot for the frontend's first paint. The event stream
/// also emits on every transition; this covers the window where the UI is
/// not listening yet.
#[tauri::command]
fn service_state(app: tauri::AppHandle) -> Value {
    app.state::<ServiceStateManager>().snapshot()
}

/// IPC-02: 长连接事件订阅——daemon 事件经 Tauri event `daemon-event`
/// 转发给前端（前端 `listen("daemon-event", …)` 按事件类型即时刷新）。
/// 断线 2s 退避自动重连；订阅握手失败（老 daemon）降级为慢速 status 探针。
///
/// DESK-63 (#946): this thread is also the **only owner** of the service
/// run state. `subscribe_events_with_open`'s handshake means "the daemon is
/// ready to talk"; a dropped/failed connection means "not reachable"; the
/// user's stop marker wins over both. The frontend no longer decides this
/// from a single `status` call inside `refresh()`.
///
/// #1041：只由 `setup` 调一次，不再注册成前端 command——重复 invoke 会再起一条订阅线程、
/// 让事件重复（`mark_stream_started` 只是兜底）。
fn start_event_stream(app: tauri::AppHandle) {
    let manager = app.state::<ServiceStateManager>().inner().clone();
    if !manager.mark_stream_started() {
        return;
    }
    std::thread::spawn(move || {
        use std::time::Duration;

        // 启动宽限期由 manager 按「这一次启动」计（壳启动或之后每次显式启动
        // `begin_start` 重新起算），见 service_state::StartWindow。事件流一直
        // 重连，宽限期过后恢复也照样翻回 running。
        loop {
            match ipc::DaemonHandle::discover() {
                Ok(handle) => {
                    let app_for_open = app.clone();
                    let manager_for_open = manager.clone();
                    let app_for_event = app.clone();
                    let result = handle.subscribe_events_with_open(
                        move || {
                            manager_for_open.note_connected();
                            manager_for_open.set(
                                &app_for_open,
                                manager_for_open
                                    .current()
                                    .after_connection(onboarding_finished_now()),
                                Some("event stream open"),
                            );
                        },
                        move |ev| {
                            let _ = app_for_event.emit("daemon-event", ev);
                        },
                    );
                    match result {
                        // subscribe_events_with_open only returns after the
                        // stream ends; treat it as a lost connection.
                        Ok(()) => {
                            manager.note_connection_failure("event stream ended");
                            manager.apply_failure(&app, "event stream ended");
                        }
                        // Old daemon without events.subscribe: discover() just
                        // proved `status` answers, so it is running. There is
                        // no event source, so fall back to a slow probe; this
                        // is the only timed status probe that drives state.
                        Err(e) if ipc::is_unsupported_error(&e) => {
                            manager.note_connected();
                            manager.set(
                                &app,
                                manager
                                    .current()
                                    .after_connection(onboarding_finished_now()),
                                Some("events.subscribe unsupported; status probe ok"),
                            );
                            loop {
                                std::thread::sleep(Duration::from_secs(30));
                                match ipc::DaemonHandle::discover() {
                                    Ok(_) => {}
                                    Err(e) => {
                                        manager.note_connection_failure(&e);
                                        let next = manager.next_after_failure(true, false);
                                        manager.set(&app, next, Some(&e));
                                        break;
                                    }
                                }
                            }
                        }
                        Err(e) => {
                            manager.note_connection_failure(&e);
                            manager.apply_failure(&app, &e);
                        }
                    }
                }
                Err(e) => {
                    manager.note_connection_failure(&e);
                    manager.apply_failure(&app, &e);
                }
            }
            std::thread::sleep(std::time::Duration::from_secs(2));
        }
    });
}

/// 等 IPC 或子进程（launchctl / osascript / pmset / defaults / sidecar）的命令一律
/// 放阻塞线程池，不许在主线程上等：Tauri 的同步命令跑在主线程，等待期间整个窗口
/// 无响应、系统转圈（统一回归：确认加入卡约 1s、向导转圈）。界面上的等待由前端
/// 自己给 loading。哪些命令可以保持同步见 `tests::sync_commands_never_wait`。
pub(crate) async fn off_main<T: Send + 'static>(
    f: impl FnOnce() -> T + Send + 'static,
) -> Result<T, String> {
    tauri::async_runtime::spawn_blocking(f)
        .await
        .map_err(|e| ipc::ui_err("ui.err_worker_thread", &[("err", &e)]))
}

/// First-run wizard state (T-042)：直接回答「要不要显示向导」（`show_wizard`，
/// 判据见 [`show_wizard`]），外加向导自己要用的预填值。
/// T-042b: `configured_library_dir` prefills the wizard's folder step from
/// the existing config, so a oneshot-degraded user (autostart registration
/// failed → fallback spawn; lib.rs start_daemon Err branch) who bounces back
/// into the wizard does NOT re-point the library to a fresh empty folder
/// (orphaned-library risk) — the wizard shows what's already configured.
///
/// 服务状态变化时前端要重读这个命令（`service-state` 事件到了就读）——
/// `show_wizard` 依赖「服务是否在线」，那是 Rust 一侧的状态。
#[tauri::command]
async fn wizard_state(app: tauri::AppHandle) -> Result<Value, String> {
    off_main(move || wizard_state_blocking(app)).await
}

fn wizard_state_blocking(app: tauri::AppHandle) -> Value {
    // #1238：配置与停止记录只经 ShellHome 读——Windows 服务形态它们不在壳的数据目录。
    let home = ShellHome::current();
    // Photos must land somewhere a person can FIND (real walkthrough:
    // "传到哪儿了" had no answer while the library hid in ~/Library).
    let pictures = default_library_dir(platform::adapter().pictures_dir());
    let installed = platform::hosting().autostart_installed().unwrap_or(false);
    let online = app.state::<ServiceStateManager>().current() == ServiceState::Running;
    // #1115：后台服务活着、但还没有照片库位置（只答 status / config.set_library）——
    // 这不是服务挂了，是在等向导。直接进向导，并告诉前端为什么（向导顶部给出提示）。
    let unconfigured = daemon_waits_for_library();
    json!({
        "show_wizard": unconfigured || show_wizard(
            home.configured(),
            installed,
            home.user_stopped(),
            online,
        ),
        "unconfigured": unconfigured,
        "default_dir": pictures.to_string_lossy(),
        // Some of the library, if the config already points somewhere —
        // the wizard prefills this so re-running it never orphans the
        // existing library (T-042b).
        "configured_library_dir": home.configured_library_dir(),
        // #1043：平台相关的界面决定由 `platform_ux` 命令给（适配器回答），
        // 这里不给平台名。
    })
}

/// B10（#1043）：新建库的默认目录名。固定英文、不随界面语言变——目录名会
/// 写进 config、出现在资源管理器/访达里，跟着语言变就会一台机器两个名字。
/// 只影响新建库：已有库的路径存在 config.toml 里，不动。
const DEFAULT_LIBRARY_DIR_NAME: &str = "P-Pass Library";

/// 新建库的默认位置：「图片」目录（由平台适配器回答）下的
/// [`DEFAULT_LIBRARY_DIR_NAME`]。读不到「图片」目录时退回当前目录（与改前
/// 读不到 HOME 时的 `.` 同一口径）。
fn default_library_dir(pictures: Option<std::path::PathBuf>) -> std::path::PathBuf {
    pictures
        .unwrap_or_else(|| std::path::PathBuf::from("."))
        .join(DEFAULT_LIBRARY_DIR_NAME)
}

/// #1043：界面层要的平台能力，由平台适配器回答——关窗要不要提示「还在后台
/// 运行」、标题栏是不是透明 Overlay、电脑睡眠由谁负责（决定用哪份向导视图）。
/// 前端（`platformUx.js`）只读这些字段，自己不判断平台。
#[tauri::command]
fn platform_ux() -> Value {
    let a = platform::adapter();
    json!({
        "close_to_tray_hint": a.close_to_tray_hint(),
        "overlay_titlebar": a.overlay_titlebar(),
        "sleep_owner": a.sleep_owner().map(platform::SleepOwner::as_str),
    })
}

/// Current sleep policy, humanized for the wizard.
#[tauri::command]
async fn power_hint() -> Result<Value, String> {
    off_main(power_hint_blocking).await
}

fn power_hint_blocking() -> Value {
    match platform::adapter().power_hint() {
        platform::PowerHint::NeverSleeps => json!({ "kind": "never" }),
        platform::PowerHint::SleepsWhenIdle { minutes } => {
            json!({ "kind": "sleeps", "minutes": minutes })
        }
        platform::PowerHint::Unknown => json!({ "kind": "unknown" }),
    }
}

/// Open the OS power settings pane (the wizard's manual fallback —
/// backup-time wakefulness is handled automatically by the daemon's
/// AwakeGuard; this is for users who want always-on and don't want to
/// grant the one-click fix admin rights).
#[tauri::command]
fn open_power_settings() {
    // QA-09 迁移（#211）：「哪个 URI」是平台知识，搬进了 platform crate；
    // 「怎么打开」留在这里，因为那是 Tauri 层的事，不是系统知识。
    //
    // DESK-19 (#168) 的教训必须留在这儿：原来 Windows 走 `cmd /C start`，
    // 而 cmd.exe 是 console 子系统程序（本机实测 PE Subsystem = 3）。桌面壳
    // 自己是 GUI 子系统、手上没有控制台，Windows 只能为它新分配一个 ⇒
    // 每次点都闪一下黑窗。
    //
    // opener 插件构造上就不会分配控制台：`tauri-plugin-opener` 声明依赖时开了
    // `open` 的 `shellexecute-on-windows`（桌面壳 lockfile 里 `open` 带着
    // `dunce` 就是这个 feature 拉进来的），于是 `open::that_detached()` 走的是
    // **`ShellExecuteExW`**，**根本不起子进程**——没有进程可言，自然没有控制台。
    //
    // ⚠️ 这里原来写的是「候选命令条条带 CREATE_NO_WINDOW」。那描述的是
    // `open::commands()` 那条 powershell / explorer 分支，**本仓走不到**。
    // 结论（不闪窗）没错，理由是错的；#211 做真机验证时顺着错理由去找子进程，
    // 一个都没找到，才发现记错了。写清楚是因为这条注释有人会照着做判断。
    //
    // 2026-09-21 真机实测（#211）：点击前 SystemSettings 进程数 = 0，点击后
    // 设置页打开，全程**新增 conhost 数 = 0**。所以打开动作必须继续走它，
    // 不要改回自己起进程。
    //
    // `None` = 这个系统没有可直接跳转的设置页（Linux / headless），什么也
    // 不做；迁移前那两个平台本来就一个分支都没有，行为一致。
    if let Some(uri) = platform::adapter().power_settings_uri() {
        let _ = tauri_plugin_opener::open_url(uri, None::<&str>);
    }
}

/// 2026-08-17：一键关闭自动睡眠（向导第 2 步主选项）——用户实测反馈
/// 「去系统设置」打开的电池面板根本没把这个开关摆在明面上（不同 macOS
/// 版本/Mac 型号入口都不一样，本机实测 Battery 面板顶层就看不到），
/// 与其让家人自己找菜单，不如用系统原生的管理员授权弹窗（不是终端，
/// 是"输入密码/Touch ID"那种系统弹窗，很多工具类 App 都这么做）直接
/// 帮用户改。`-a`（覆盖电池+电源两种场景）而非只 `-c`（仅电源）——跟
/// `parse_pmset` 的检测口径一致（取所有场景里最小的正数 sleep 值），
/// 只改 AC 场景的话笔记本用电池时检测仍会报"还会睡眠"，勾不上✓。
/// 用户拒绝授权/找不到管理员密码时，「去系统设置」手动入口原样保留
/// 作为退路，不因为加了一键设置就删掉。
/// DESK-22 (#171) + QA-09 迁移 (#211)：平台实现已收进 `crates/platform/`，
/// 这里只剩「把三种结果翻译成给用户看的话」。
///
/// 三种结果分开呈现是刻意的：**取消不是失败**，本平台没实现也不是失败。
/// 前端（Wizard/WizardWindows 的 `fixAutoSleep`）收到 Err 就原样显示，
/// 并始终保留「去系统设置」这条手动退路。
#[tauri::command]
async fn disable_auto_sleep() -> Result<(), String> {
    off_main(disable_auto_sleep_blocking).await?
}

fn disable_auto_sleep_blocking() -> Result<(), String> {
    match platform::adapter().disable_auto_sleep() {
        Ok(platform::Applied::Done) => Ok(()),
        // Unsupported / NotApplicable 都走手动退路，文案与迁移前一致。
        Ok(_) => Err(ipc::ui_err("ui.err_sleep_fix_unsupported", &[])),
        Err(platform::PlatformError::Cancelled { .. }) => {
            Err(ipc::ui_err("ui.err_auth_cancelled", &[]))
        }
        Err(platform::PlatformError::Failed { detail, .. }) => {
            Err(ipc::ui_err("ui.err_sleep_fix_failed", &[("err", &detail)]))
        }
        Err(e) => Err(ipc::ui_err("ui.err_sleep_fix_failed", &[("err", &e)])),
    }
}

/// #1918（方案 A）：为 `config.set_library` 构造请求体。
/// Windows 服务形态下服务账户 `NT SERVICE\P-Pass` 禁止 `SeImpersonatePrivilege` 且管道为
/// `SECURITY_IDENTIFICATION`，无法解析主人的 Known Folders；由已通过管道 SID 鉴权的本机
/// 主人桌面进程直接调 [`platform::UserDirFacts::for_current_user`] 随请求传给 daemon。
fn set_library_params(library_dir: &str) -> Value {
    json!({
        "library": library_dir,
        "user_dirs": platform::UserDirFacts::for_current_user(),
    })
}

/// #1918（方案 A）：为 `library.relocate` 构造请求体（预检与落计划共用）。
fn relocate_library_params(target: &std::path::Path, dry_run: bool) -> Value {
    json!({
        "target": target.to_string_lossy(),
        "dry_run": dry_run,
        "user_dirs": platform::UserDirFacts::for_current_user(),
    })
}

/// #1115：照片库位置的唯一写法——IPC `config.set_library`（daemon 只对验过签名的窗口程序
/// 开放；以前的 CLI 子命令 `config init` / `config set-library` 已删）。建库目录、写模板、
/// 校验（存在 / 可写 / 不嵌套）、写正本都在 daemon（`crates/daemon/src/library_location.rs`）。
/// 有 daemon 在跑（含「未配置」状态）就直接问它；首启时没有，就一次性拉起内置 daemon
/// 配好再收掉。校验失败原样交出 daemon 的 keyed 错误。生效时机：daemon 重启后。
fn configure_library(library_dir: &str) -> Result<(), String> {
    // §5.3：**先把目录设为私有、再交给 daemon**（daemon 会以自己的身份复查目录）。
    let set = |h: &ipc::DaemonHandle| {
        h.call("config.set_library", set_library_params(library_dir))
            .map(|_| ())
    };
    private_library_then(
        std::path::Path::new(library_dir),
        |d| platform::adapter().grant_library_dir(d),
        || match ipc::DaemonHandle::discover() {
            Ok(h) => set(&h),
            // #1246：服务形态的库位置只能由服务写；服务连不上就如实报错，不以用户身份临时拉一份。
            Err(e) if !user_daemon_fallback_allowed(platform::hosting().service_mode()) => Err(e),
            Err(_) => daemon_cli::with_oneshot_daemon(&daemon_cli::bundled_sidecar()?, set),
        },
    )
}

/// §5.3 / #1159：首次设置与换位置共用的前置步骤——以主人身份把库目录设为只有主人能访问
/// （Windows 服务形态同时授权服务账户，见 [`platform::PlatformAdapter::grant_library_dir`]），
/// 成功（含「本形态不需要」「卷没有权限可设」）才调 `submit` 把目录交给 daemon。
/// 设置失败 ⇒ 原因交给界面，**不**提交：不能让 daemon 用一个没设好权限的目录。
fn private_library_then<T>(
    dir: &std::path::Path,
    grant: impl FnOnce(&std::path::Path) -> platform::Result<platform::LibraryDirGrant>,
    submit: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    match grant(dir) {
        Ok(_) => submit(),
        Err(e) => Err(ipc::ui_err("ui.err_library_private_failed", &[("err", &e)])),
    }
}

/// 后台服务在线但处于「未配置」状态（`status.unconfigured`）。连不上 / 不答 = `false`。
fn daemon_waits_for_library() -> bool {
    ask_daemon() == DaemonAnswer::Unconfigured
}

/// #1246：问常驻 daemon「配过没有」——[`ShellHome::configured`] 的事实来源。
/// 超时取短：`wizard_state` 随服务状态事件重读，不能被一次询问拖住。
pub(crate) fn ask_daemon() -> DaemonAnswer {
    match ipc::DaemonHandle::discover()
        .and_then(|h| h.call_with_timeout("status", json!({}), std::time::Duration::from_secs(1)))
    {
        Ok(status) if status_is_unconfigured(&status) => DaemonAnswer::Unconfigured,
        Ok(_) => DaemonAnswer::Configured,
        Err(_) => DaemonAnswer::Unreachable,
    }
}

fn status_is_unconfigured(status: &Value) -> bool {
    status["unconfigured"].as_bool() == Some(true)
}

/// #1150：用户在**系统对话框**里选的库位置，由壳暂存。网页只拿到展示用的字符串，
/// 落库时（`write_config` / `set_library_dir`）壳用这里存的值——网页不能自己递一个路径进来。
/// 落库成功才清空：向导里校验失败回第 1 步重试时，选择不丢。
#[derive(Default)]
struct LibraryPick(std::sync::Mutex<Option<std::path::PathBuf>>);

impl LibraryPick {
    fn set(&self, dir: std::path::PathBuf) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir);
    }
    fn get(&self) -> Option<std::path::PathBuf> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
    fn clear(&self) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

/// #1150：弹系统「选择文件夹」对话框（库位置）。选定的目录存进壳里，返回给网页的只用于显示；
/// 取消 ⇒ `null`。`from_default`：向导里从默认库位置开始选。命令是 async 并在阻塞线程池里等对话框，
/// 不占主线程。
#[tauri::command]
async fn pick_library_dir(
    app: tauri::AppHandle,
    title: Option<String>,
    from_default: bool,
) -> Result<Option<String>, String> {
    use tauri_plugin_dialog::DialogExt;
    off_main(move || {
        let mut dialog = app.dialog().file();
        if let Some(title) = title {
            dialog = dialog.set_title(title);
        }
        if from_default {
            dialog = dialog.set_directory(default_library_dir(platform::adapter().pictures_dir()));
        }
        let dir = dialog.blocking_pick_folder()?.into_path().ok()?;
        let shown = dir.to_string_lossy().into_owned();
        app.state::<LibraryPick>().set(dir);
        Some(shown)
    })
    .await
}

/// #1150：向导「用默认位置」——选择改回默认库位置（由壳算，不由网页传）。
#[tauri::command]
fn use_default_library_dir(app: tauri::AppHandle) {
    app.state::<LibraryPick>()
        .set(default_library_dir(platform::adapter().pictures_dir()));
}

/// 首启向导确认库位置。首启时要一次性拉起 daemon 并等它答话（可能伴随本地网络
/// 授权弹窗），放阻塞线程池——同步命令跑在主线程上，窗口会无响应（统一回归实测）。
///
/// #1150：不收路径。用对话框选过的（[`pick_library_dir`]）；没选过就是向导预填的那个
/// （config 已指向的库，否则默认库位置）。
#[tauri::command]
async fn write_config(app: tauri::AppHandle) -> Result<(), String> {
    let dir = app.state::<LibraryPick>().get().unwrap_or_else(|| {
        ShellHome::current()
            .configured_library_dir()
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| default_library_dir(platform::adapter().pictures_dir()))
    });
    configure_library_off_main(dir.to_string_lossy().into_owned()).await?;
    app.state::<LibraryPick>().clear();
    Ok(())
}

/// 更改照片库位置（重启后台服务后生效）。#1150：不收路径，只用刚在系统对话框里选的那个。
#[tauri::command]
async fn set_library_dir(app: tauri::AppHandle) -> Result<(), String> {
    let dir = app
        .state::<LibraryPick>()
        .get()
        .ok_or_else(|| ipc::ui_err("ui.err_generic", &[]))?;
    configure_library_off_main(dir.to_string_lossy().into_owned()).await?;
    app.state::<LibraryPick>().clear();
    Ok(())
}

/// #639：「更改照片库位置」= 整库搬迁。新位置是窗口程序暂存的那次系统对话框选择（网页递不进
/// 路径，#1150）；后台服务校验、落计划后自己重启去搬（见 daemon::relocate）。
#[tauri::command]
async fn relocate_library(
    app: tauri::AppHandle,
    dry_run: bool,
) -> Result<serde_json::Value, String> {
    let dir = app
        .state::<LibraryPick>()
        .get()
        .ok_or_else(|| ipc::ui_err("ui.err_generic", &[]))?;
    let result = off_main(move || {
        let current = ShellHome::current()
            .configured_library_dir()
            .map(std::path::PathBuf::from);
        relocate_steps(
            &dir,
            current.as_deref(),
            dry_run,
            &|d| platform::adapter().grant_library_dir(d),
            || {
                // dry_run：只预检（确认框要显示最终位置、文件夹里是否已有别的东西），不落计划。
                // 跨卷时预检要量整个库的大小（逐个文件），大库在机械盘上会超过平常的 10 秒。
                ipc::DaemonHandle::discover()?.call_with_timeout(
                    "library.relocate",
                    relocate_library_params(&dir, dry_run),
                    std::time::Duration::from_secs(120),
                )
            },
        )
    })
    .await??;
    if !dry_run {
        app.state::<LibraryPick>().clear();
    }
    Ok(result)
}

/// #639 + §5.3：换库位置的窗口程序一侧。
///
/// - 预览（`dry_run`）**没有副作用**：不改任何权限。服务读不到目标文件夹时（主人自己的目录，
///   还没设为私有），daemon 答的「是否非空」是 `null`，这里以主人身份补判（规则与 daemon 共用
///   [`platform::is_folder_litter`]）。
/// - 确认：先把**旧库**、再把**新位置**设为私有（[`private_library_then`]），都成功才交给 daemon
///   搬。旧库也要设：同卷换位置是改名，文件带着原有的权限过去，旧库先私有，搬过去的就不会带着
///   旧位置的宽松权限。旧库不存在（照片库找不到，只改指向）就只设新位置。
fn relocate_steps(
    target: &std::path::Path,
    current: Option<&std::path::Path>,
    dry_run: bool,
    grant: &dyn Fn(&std::path::Path) -> platform::Result<platform::LibraryDirGrant>,
    call: impl FnOnce() -> Result<Value, String>,
) -> Result<Value, String> {
    if dry_run {
        let mut check = call()?;
        if check["non_empty"].is_null() {
            check["non_empty"] = Value::Bool(owner_sees_other_things(target)?);
        }
        return Ok(check);
    }
    if let Some(current) = current.filter(|c| c.is_dir()) {
        private_library_then(current, grant, || Ok(()))?;
    }
    private_library_then(target, grant, call)
}

/// 主人身份下看选的文件夹里有没有别的东西。不存在 = 没有（会被建出来）。
fn owner_sees_other_things(dir: &std::path::Path) -> Result<bool, String> {
    match std::fs::read_dir(dir) {
        Ok(entries) => Ok(entries
            .flatten()
            .any(|e| !platform::is_folder_litter(&e.file_name()))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(ipc::ui_err("ui.err_set_library", &[("err", &e)])),
    }
}

async fn configure_library_off_main(library_dir: String) -> Result<(), String> {
    off_main(move || configure_library(&library_dir)).await?
}

/// DESK-29 (#268)：注册开机自启**之前**，先确认这个 sidecar 真的能跑、真的是
/// 我们的 daemon。
///
/// 为什么不能只看 `is_file()`（改之前唯一的守卫）：**0 字节的文件
/// `is_file()` 返回 true**。杀毒软件把未签名的 exe 掏空、安装/更新写到一半
/// 被打断、开发机上的构建 stub——任何一种都会让一个跑不起来的文件被写进
/// 开机自启，**覆盖掉原来那条好的**，而向导报告"已启动"。
///
/// 判法是「**真的跑一次 `--version --json`**」而不是「查文件大小」：前者直接回答
/// "能不能跑"这个问题本身。#1045 起走 daemon 的机读契约（`product` 字段 +
/// schema 版本），不再匹配纯文本 `--version` 的前缀；判据与起进程见
/// `daemon_cli::{probe_version, version_reply}`。
///
/// ⚠️ Windows 上 release 的 daemon 是 GUI 子系统（`main.rs` 顶部的
/// `windows_subsystem`），不会分配控制台，所以不闪窗；起子进程走
/// `platform::command`（Windows 上带 `CREATE_NO_WINDOW`）。
fn verify_sidecar_runs(sidecar: &std::path::Path) -> Result<(), String> {
    daemon_cli::probe_version(sidecar).map(|_| ())
}

/// Install the bundled daemon as a resident service (T-040 autostart:
/// launchd/registry — starts now, at every boot, and restarts on
/// crash). Falls back to a one-shot spawn if registration fails, so
/// the wizard never dead-ends. 基础服务不该手动启动、不该会停。
///
/// 探活、写登记、launchctl 都是阻塞活：放阻塞线程池，不占主线程（窗口不转圈）。
#[tauri::command]
async fn start_daemon(app: tauri::AppHandle) -> Result<String, String> {
    off_main(move || start_daemon_now(app)).await?
}

fn start_daemon_now(app: tauri::AppHandle) -> Result<String, String> {
    let sidecar = daemon_cli::bundled_sidecar()?;
    // DESK-29 (#268)：**先探活再注册**。顺序是这条修复的全部要害——
    // 探不过就在这里返回，`install_autostart` 根本不会被调到，所以用户
    // 原来那条好的开机自启键**不会被覆盖**。
    //
    // 也不走下面那条 "注册失败就直接 spawn" 的兜底：一个跑不起来的文件，
    // spawn 也一样跑不起来，兜底只会把错误掩成另一种错误。
    verify_sidecar_runs(&sidecar)?;
    // DESK-36 (#456)：用户点「启动服务」（或走完向导）= 撤销之前的主动停止，
    // 自愈恢复正常。放在探活之后：文件跑不起来就什么都没启动，仍算「停着」。
    // §5.1 / #1161 / #1238：服务形态下这就是写回开关文件的 running——必须在 `sc start` 之前，
    // 否则刚起来的 daemon 读到 stopped 会立刻退出（看起来像启动失败）。
    ShellHome::current().set_user_stopped(false)?;
    let manager = app.state::<ServiceStateManager>().inner().clone();
    let outcome = start_resident(&app, &manager, &sidecar);
    // F5：进了 starting 就按 status 收尾（服务本来就在跑、事件流连着时不会再翻回来）。
    settle_after_start_action(&app, &manager, outcome.is_ok(), "start settled");
    outcome
}

/// 置 starting 并请服务管理器起服务（登记不了就按形态退回一次性 spawn）。
fn start_resident(
    app: &tauri::AppHandle,
    manager: &ServiceStateManager,
    sidecar: &std::path::Path,
) -> Result<String, String> {
    manager.begin_start(app, "user start");
    match platform::hosting().install_autostart(sidecar) {
        // LaunchAgent RunAtLoad+KeepAlive: starts immediately, survives
        // crashes and reboots.
        Ok(()) => Ok("resident".into()),
        Err(e) if !user_daemon_fallback_allowed(platform::hosting().service_mode()) => {
            // #1246：服务形态不以用户身份兜底（见 `user_daemon_fallback_allowed`）。
            // 状态由调用方 `settle_after_start_action` 按事实落。
            Err(ipc::ui_err("ui.err_respawn", &[("err", &e)]))
        }
        Err(e) => {
            // Fall back to a one-shot spawn — still usable this session.
            match platform::command(sidecar)
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .stdin(std::process::Stdio::null())
                .spawn()
            {
                Ok(_) => Ok(format!("oneshot: {e}")),
                Err(e2) => Err(ipc::ui_err(
                    "ui.err_register_and_spawn",
                    &[("err", &e), ("spawn_err", &e2)],
                )),
            }
        }
    }
}

/// 文件尾部最多 `max_bytes` 字节（日志一路累积，取尾部就够）。
fn tail_of(path: &std::path::Path, max_bytes: u64) -> Option<String> {
    use std::io::{Read as _, Seek as _, SeekFrom};
    let len = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
    let mut f = std::fs::File::open(path).ok()?;
    f.seek(SeekFrom::Start(len.saturating_sub(max_bytes)))
        .ok()?;
    let mut buf = Vec::new();
    f.take(max_bytes).read_to_end(&mut buf).ok()?;
    Some(String::from_utf8_lossy(&buf).to_string())
}

fn last_stderr_line(path: &std::path::Path) -> Option<String> {
    let stderr = tail_of(path, 64 * 1024)?;
    stderr
        .lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .map(str::to_owned)
}

/// DESK-58 (#875) / #1043：daemon 启动早期 stderr 的最后一行非空内容。落点
/// 问平台适配器（`daemon_log_paths().stderr`）：Windows 是 daemon 自己接的
/// `logs\daemon.err`，macOS 是 launchd 的 `StandardErrorPath`。读不到就如实
/// 返回 `None`，不猜路径、不编失败原因。
fn daemon_startup_error_in(paths: &platform::DaemonLogPaths) -> Option<String> {
    last_stderr_line(paths.stderr.as_deref()?)
}

/// daemon 起不来时的结论（#1044）：`key` 是 daemon 认出的已知原因（i18n key），
/// `detail` 是 stderr 原文（照常给出，不许被模板文案吃掉）。
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
struct StartupError {
    key: Option<String>,
    detail: String,
}

/// daemon 的 keyed 错误行是一行 JSON `{"error_key", "detail"}`
/// （`crates/daemon/src/cli.rs::startup_error_line`）；不是这个形状的行（旧内核、
/// panic 等）原样当 detail，key 为空——壳不猜原因。
fn parse_startup_error(line: String) -> StartupError {
    match serde_json::from_str::<Value>(&line) {
        Ok(v) if v.get("detail").and_then(Value::as_str).is_some() => StartupError {
            key: v["error_key"].as_str().map(str::to_owned),
            detail: v["detail"].as_str().unwrap_or_default().to_owned(),
        },
        _ => StartupError {
            key: None,
            detail: line,
        },
    }
}

/// The wizard asks only after its existing readiness wait has elapsed. This
/// exposes the daemon's own stderr unchanged (plus the daemon's keyed
/// reason, when it gave one), so the UI can explain known failures without
/// replacing actionable diagnostic text.
#[tauri::command]
fn daemon_startup_error() -> Option<StartupError> {
    let a = platform::adapter();
    daemon_startup_error_in(&a.daemon_log_paths(&a.data_dir())).map(parse_startup_error)
}

/// #1043：服务管理器接的那对 stdio 路径（macOS launchd 的
/// `StandardOutPath`/`StandardErrorPath`）——只在 stdio 归服务管理器、且已登记
/// 常驻服务时才算数（与改前「plist 在才有路径」同一口径）。daemon 自己接的
/// stderr（Windows）不在此列。
fn service_stdio_paths(
    paths: &platform::DaemonLogPaths,
    service_registered: bool,
) -> (Option<std::path::PathBuf>, Option<std::path::PathBuf>) {
    if paths.stdio_by_service_manager && service_registered {
        (paths.stdout.clone(), paths.stderr.clone())
    } else {
        (None, None)
    }
}

/// 当前机器上的 [`service_stdio_paths`]。
fn current_service_stdio_paths() -> (Option<std::path::PathBuf>, Option<std::path::PathBuf>) {
    let a = platform::adapter();
    service_stdio_paths(
        &a.daemon_log_paths(&a.data_dir()),
        platform::hosting().autostart_installed().unwrap_or(false),
    )
}

/// DESK-36 (#456)：前端发现 daemon 不可达时调这个。判据在**调用这一刻**读磁盘上
/// 的标记——前端缓存的状态可能是旧的（比如刚在托盘里点了停止），只有这里读才没有
/// 竞态。返回 true = 真的拉起了；false = 按判据跳过（不是错误）。
#[tauri::command]
async fn self_heal_daemon(app: tauri::AppHandle) -> Result<bool, String> {
    off_main(move || self_heal_daemon_blocking(app)).await?
}

fn self_heal_daemon_blocking(app: tauri::AppHandle) -> Result<bool, String> {
    // #1060：为更新暂停期间断连是本壳自己造成的，不是服务崩了——不拉，
    // 否则旧二进制在安装器替换前被拉回来，一次更新停两次。
    if app.state::<UpdatePause>().active() {
        eprintln!("#1060: 为更新暂停中，跳过自愈");
        return Ok(false);
    }
    // F7：在外面被正常停掉的（服务管理里「停止」/ `launchctl bootout`）= 用户意图，不拉回；
    // 崩溃的恢复交给系统（SCM 失败恢复动作 / launchd KeepAlive）。窗口只落 stopped、给启动按钮。
    let manager = app.state::<ServiceStateManager>().inner().clone();
    if manager.stopped_outside() {
        eprintln!("F7: 常驻服务是被正常停掉的，不自愈");
        manager.set(
            &app,
            ServiceState::Stopped,
            Some(service_state::STOPPED_OUTSIDE),
        );
        return Ok(false);
    }
    self_heal_now(&app, "self heal")
}

/// #1060：阻止普通自愈和更新暂停并发。只有落盘的暂停结果能授权恢复服务。
#[derive(Default)]
struct UpdatePause {
    active: std::sync::atomic::AtomicBool,
    inherited: std::sync::atomic::AtomicBool,
}

impl UpdatePause {
    fn for_startup(home: &ShellHome) -> Self {
        Self {
            inherited: take_update_pause(home).into(),
            ..Self::default()
        }
    }

    fn take_inherited(&self) -> bool {
        self.inherited
            .swap(false, std::sync::atomic::Ordering::SeqCst)
    }

    fn begin(&self) -> bool {
        !self.active.swap(true, std::sync::atomic::Ordering::SeqCst)
    }
    fn end(&self) {
        self.active
            .store(false, std::sync::atomic::Ordering::SeqCst);
    }
    fn active(&self) -> bool {
        self.active.load(std::sync::atomic::Ordering::SeqCst)
    }
}

/// #1060：下载或安装失败——结束暂停窗口，只恢复本次实际暂停的服务。
#[tauri::command]
async fn resume_after_failed_update(app: tauri::AppHandle) -> Result<bool, String> {
    off_main(move || resume_after_failed_update_blocking(app)).await?
}

fn resume_after_failed_update_blocking(app: tauri::AppHandle) -> Result<bool, String> {
    restore_after_failed_update(&app, "update failed")
}

fn restore_after_failed_update(app: &tauri::AppHandle, reason: &str) -> Result<bool, String> {
    recover_failed_update(
        app.state::<UpdatePause>().inner(),
        &ShellHome::current(),
        resident_service_available(),
        daemon_online(),
        || restore_paused_daemon(app, reason),
    )
}

fn recover_failed_update(
    pause: &UpdatePause,
    home: &ShellHome,
    registered: bool,
    online: bool,
    heal: impl FnOnce() -> Result<bool, String>,
) -> Result<bool, String> {
    let confirmed = take_update_pause(home);
    pause.end();
    recover_updated_service(home, confirmed, registered, online, heal)
}

/// #2167：覆盖安装替换掉磁盘上的 daemon 后，旧常驻进程仍活着且被签名校验拒为
/// `the code on disk does not match what is running`。记录最近一次触发自愈强制重启的
/// 时间，冷却期内降级回 `bring_up_daemon(false)`，避免异常环境下无限重启风暴。
const STALE_DAEMON_RESTART_COOLDOWN: std::time::Duration = std::time::Duration::from_secs(60);

#[derive(Default)]
struct StaleDaemonRestartGuard {
    last_restart_at: Option<std::time::Instant>,
}

impl StaleDaemonRestartGuard {
    fn try_consume(&mut self, now: std::time::Instant) -> bool {
        if let Some(prev) = self.last_restart_at {
            if now.saturating_duration_since(prev) < STALE_DAEMON_RESTART_COOLDOWN {
                return false;
            }
        }
        self.last_restart_at = Some(now);
        true
    }
}

/// #2167：判断连接失败原文是否属于「覆盖安装后磁盘二进制与运行中本应用 daemon 代码签名不一致」。
///
/// 生产错误形状：`ui.err_daemon_unresponsive` 包 `ui.err_daemon_not_ours`，其中 `reason`
/// 由 `platform::verify_local_peer` 给出，包含 `platform::DAEMON_APP_ID` 与 macOS Security
/// 框架固定报错 `the code on disk does not match what is running`。
/// 其它 `ui.err_daemon_not_ours`（外部越权进程、签名不满足要求等）一律返回 `false`。
fn is_stale_disk_mismatch_error(err: &str) -> bool {
    const DISK_MISMATCH_MARKER: &str = "the code on disk does not match what is running";
    let Ok(outer) = serde_json::from_str::<Value>(err) else {
        return false;
    };
    let inner = match outer["key"].as_str() {
        Some("ui.err_daemon_not_ours") => outer,
        Some("ui.err_daemon_unresponsive") => {
            let Some(nested) = outer["params"]["err"].as_str() else {
                return false;
            };
            let Ok(parsed) = serde_json::from_str::<Value>(nested) else {
                return false;
            };
            if parsed["key"].as_str() != Some("ui.err_daemon_not_ours") {
                return false;
            }
            parsed
        }
        _ => return false,
    };
    let Some(reason) = inner["params"]["reason"].as_str() else {
        return false;
    };
    reason.contains(platform::DAEMON_APP_ID)
        && reason.to_ascii_lowercase().contains(DISK_MISMATCH_MARKER)
}

/// 自愈执行策略（纯函数，单测直接驱动，#2167）。
/// 先守「用户主动停服 / 外部正常停服」两道门；仅当确认连接失败原因是本应用覆盖升级
/// 导致的旧常驻 daemon 磁盘签名不匹配、且服务管理器确认本应用常驻进程在跑、且不在
/// 重启冷却期内时，才升级为 `bring_up(true)` 替换旧进程；其余一律 `bring_up(false)`。
fn self_heal_with_policy<F>(
    allowed: bool,
    stopped_outside: bool,
    last_failure_reason: Option<&str>,
    resident_pid: Option<u32>,
    guard: &mut StaleDaemonRestartGuard,
    now: std::time::Instant,
    mut bring_up: F,
) -> Result<bool, String>
where
    F: FnMut(bool) -> Result<BroughtUp, String>,
{
    if !allowed || stopped_outside {
        return Ok(false);
    }
    let force_restart = resident_pid.is_some()
        && last_failure_reason.is_some_and(is_stale_disk_mismatch_error)
        && guard.try_consume(now);
    bring_up(force_restart).map(|_| true)
}

/// #2167：进程内自愈重启冷却守卫（与 `UpdatePause` 同生命周期，不落盘）。
#[derive(Default)]
struct StaleDaemonRestartState(std::sync::Mutex<StaleDaemonRestartGuard>);

/// 自愈本体（前端触发的 `self_heal_daemon` 与壳启动对账共用，#1046）：配置过、且
/// 不是用户主动停的（`self_heal_allowed`，调用这一刻读盘）才拉。
fn self_heal_now(app: &tauri::AppHandle, reason: &str) -> Result<bool, String> {
    if !self_heal_allowed(&ShellHome::current()) {
        return Ok(false);
    }
    let manager = app.state::<ServiceStateManager>().inner().clone();
    if manager.stopped_outside() {
        eprintln!("F7: 常驻服务是被正常停掉的，不自愈");
        manager.set(
            app,
            ServiceState::Stopped,
            Some(service_state::STOPPED_OUTSIDE),
        );
        return Ok(false);
    }
    let last_failure = manager
        .snapshot()
        .get("reason")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let resident_pid = platform::hosting().resident_daemon_pid();
    let probe_failure = last_failure
        .filter(|r| is_stale_disk_mismatch_error(r))
        .or_else(|| {
            resident_pid
                .and_then(|_| ipc::DaemonHandle::discover().err())
                .filter(|e| is_stale_disk_mismatch_error(e))
        });
    manager.begin_start(app, reason);
    let guard_state = app.state::<StaleDaemonRestartState>();
    let mut guard = guard_state.0.lock().unwrap_or_else(|e| e.into_inner());
    let mut forced_restart = false;
    // #732：常规自愈只补"没在跑"（`bring_up_daemon(false)`）；#2167：覆盖升级导致
    // 本应用常驻旧 daemon 磁盘签名不匹配时升级为 `bring_up_daemon(true)` 替换旧进程。
    let outcome = self_heal_with_policy(
        true,
        false,
        probe_failure.as_deref(),
        resident_pid,
        &mut guard,
        std::time::Instant::now(),
        |kill_running| {
            forced_restart = kill_running;
            bring_up_daemon(kill_running)
        },
    );
    drop(guard);
    if forced_restart {
        eprintln!("#2167: 检测到覆盖升级导致旧 daemon 磁盘签名不匹配，自愈已强制重启替换旧进程");
    }
    // F5：服务本来就在跑（`AlreadyRunning`）而事件流一直连着时，没有「新建立」把
    // starting 翻回来——收尾按 status 落状态。
    settle_after_start_action(app, &manager, outcome.is_ok(), reason);
    outcome
}

/// Stop the resident service the way a user means it: unregister the
/// autostart entry FIRST (so launchd won't respawn it), then ask the
/// running daemon to shut down. "能优雅退出"与"崩溃自动恢复"必须并存
/// (用户裁决 2026-07-31).
///
/// DESK-36 (#456)：末尾要等进程真的退掉（最长 5s），所以命令是 async、
/// 实际工作放到阻塞线程池——同步命令跑在主线程上，等待期间窗口会卡住。
#[tauri::command]
async fn stop_daemon(app: tauri::AppHandle) -> Result<(), String> {
    let manager = app.state::<ServiceStateManager>().inner().clone();
    let outcome = tauri::async_runtime::spawn_blocking(stop_daemon_now)
        .await
        .map_err(|e| ipc::ui_err("ui.err_stop_thread", &[("err", &e)]))?;
    if outcome.is_ok() {
        manager.set(&app, ServiceState::Stopped, Some("user stopped"));
    }
    outcome
}

fn stop_daemon_now() -> Result<(), String> {
    // #639：搬迁中不许停——窗口已锁住，托盘的「停止」也走这里。
    if relocating_now() {
        return Err(ipc::ui_err("ui.err_stop_while_relocating", &[]));
    }
    // 0) DESK-36 (#456)：先落「用户主动停止」标记，再动进程——停到一半时
    //    恰好来一次自愈 tick，它也得看见标记。落不下就不停：停了也会被
    //    自愈拉回来，不如直接告诉用户停止失败。
    //    §5.1 / #1161 / #1238：服务形态下这就是开关文件写 stopped——下次开机 SCM 拉起来
    //    daemon 自检读到它就退出（Windows 不给普通用户改启动类型的权限，给了就破坏
    //    ProgramData 的保护）。写不进去同样报错、不停。
    ShellHome::current().set_user_stopped(true)?;
    // 1) Unregister first — otherwise the service manager revives it
    //    (launchd KeepAlive / the Task Scheduler watchdog).
    //    DESK-65 (#957)：结果不许丢——撤不掉登记，下次开机服务照样起来，
    //    「停止」就是假的。照样把进程停掉，但最后如实报错。
    let unregistered = platform::hosting().uninstall_autostart();
    // 2) Best-effort: kill the bundled daemon process. launchctl bootout
    //    (inside uninstall_autostart) already stopped the managed one;
    //    this also covers a one-shot fallback spawn.
    // QA-09 迁移（#211）：best-effort —— 杀不掉也继续（原来两个分支也是
    // 直接丢结果）。区别在于「什么退出码算进程本来就没在跑」这条判据
    // 现在只有一份、在 platform 里，不再是三个调用点各抄一遍。
    let _ = stop_bundled_daemon();
    // 3) DESK-36 (#456)：等它真的不可达了再返回（最长 5s）——调用方紧接着
    //    就要刷新状态点，socket 还活着的那一瞬读到「运行中」就白刷了。
    //    超时不算失败：标记已落、autostart 已卸，剩下的只是进程退得慢。
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while daemon_online() && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
    unregistered.map_err(|e| e.to_string())
}

/// 服务此刻是否在搬迁照片库（问不到就当不是：服务没在跑，自然也没在搬）。
fn relocating_now() -> bool {
    ipc::DaemonHandle::discover()
        .ok()
        .and_then(|h| h.call("status", json!({})).ok())
        .and_then(|s| s.get("relocating").and_then(|v| v.as_bool()))
        .unwrap_or(false)
}

/// W1 (2026-08-26)：Windows 上常驻的 `ppf-daemon.exe` 占着自己的文件，安装器
/// 覆盖不了；#1060 起两平台一致——前端**下载完成后、`install()` 之前**调这个，
/// 下载期间服务照常工作（备份不被打断）。
///
/// 这是「为更新暂停」，不是用户的停止：不写停止标记、不删开机自启登记
/// （区别于 `stop_daemon`）；用户本来就停过服务则整个不动。恢复：安装成功 →
/// 新壳启动对账（`resume_after_update`）；安装失败（旧壳还在）→ 前端走
/// `self_heal_daemon`。Best-effort：失败只记日志，不挡更新本身。
#[tauri::command]
async fn pause_daemon_for_update(app: tauri::AppHandle) -> Result<(), String> {
    off_main(move || pause_daemon_for_update_blocking(app)).await?
}

fn pause_daemon_for_update_blocking(app: tauri::AppHandle) -> Result<(), String> {
    let manager = app.state::<ServiceStateManager>();
    if pause_for_update(
        app.state::<UpdatePause>().inner(),
        &ShellHome::current(),
        manager.stopped_outside(),
        || platform::hosting().pause_resident_daemon(),
        |error| {
            manager.log_call_failure("write update pause", &update_install::io_detail(error));
            restore_paused_daemon(&app, "restore unrecorded update pause")
        },
    )? {
        // 常驻服务已由本次更新卸载，再清理可能同时存在的一次性进程。
        let _ = stop_bundled_daemon();
    }
    Ok(())
}

fn pause_for_update(
    pause: &UpdatePause,
    home: &ShellHome,
    stopped_outside: bool,
    pause_resident: impl FnOnce() -> platform::Result<platform::ResidentPause>,
    restore_unrecorded: impl FnOnce(&std::io::Error) -> Result<bool, String>,
) -> Result<bool, String> {
    if !should_pause_for_update(home, stopped_outside) || !pause.begin() {
        return Ok(false);
    }
    let staged = match home
        .clear_update_pause()
        .and_then(|_| home.prepare_update_pause())
    {
        Ok(staged) => staged,
        Err(e) => {
            eprintln!(
                "#1300: 无法准备更新暂停记录：{}",
                update_install::io_detail(&e)
            );
            pause.end();
            return Ok(false);
        }
    };
    match pause_resident() {
        Ok(platform::ResidentPause::Paused) => {
            if let Err(e) = home.publish_update_pause(staged) {
                pause.end();
                restore_unrecorded(&e)?;
                return Ok(false);
            }
            return Ok(true);
        }
        Ok(outcome) => eprintln!("#1060: 未为更新暂停常驻服务：{outcome:?}"),
        Err(e) => eprintln!("#1060: 为更新暂停常驻服务失败（继续）：{e}"),
    }
    pause.end();
    Ok(false)
}

/// #1063：安装器失败标记。`.onInstFailed` 写、新壳启动读：
///   install-failed
///   service=1|0（安装器是否把服务恢复运行）
/// 兼容附带 `version=<目标版本>` 的标记。
/// 文件放在 `HostingAdapter::installer_marker_dir`（per-machine 安装时是
/// `%ProgramData%\P-Pass\`——提权安装器写在自己的 `%LOCALAPPDATA%` 里，换个管理员来装
/// 主人就读不到，#1167），与 `windows/installer-hooks.nsh` 是同一份契约。
const UPDATE_FAILED_MARKER: &str = "update-failed";

#[derive(Debug, Default, PartialEq, Eq, serde::Serialize)]
struct UpdateFailureState {
    failed: bool,
    version: Option<String>,
    service_restored: bool,
}

/// 读失败标记（纯函数，便于单测）。缺失/读不出/首行不是 `install-failed` 一律
/// 当作没有失败——绝不因为一个坏文件让 App 每次启动都弹横幅。
fn read_update_failure_at(dir: &std::path::Path) -> UpdateFailureState {
    let Ok(text) = std::fs::read_to_string(dir.join(UPDATE_FAILED_MARKER)) else {
        return UpdateFailureState::default();
    };
    let mut state = UpdateFailureState {
        failed: text
            .lines()
            .next()
            .is_some_and(|l| l.trim() == "install-failed"),
        ..Default::default()
    };
    for line in text.lines().skip(1) {
        let line = line.trim();
        if let Some(v) = line.strip_prefix("version=") {
            let v = v.trim();
            if !v.is_empty() {
                state.version = Some(v.to_string());
            }
        } else if let Some(v) = line.strip_prefix("service=") {
            state.service_restored = v.trim() == "1";
        }
    }
    state
}

fn clear_update_failure_at(dir: &std::path::Path) -> std::io::Result<()> {
    match std::fs::remove_file(dir.join(UPDATE_FAILED_MARKER)) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

fn installer_failure_since(dir: &std::path::Path, started: std::time::SystemTime) -> bool {
    let marker_is_fresh = dir
        .join(UPDATE_FAILED_MARKER)
        .metadata()
        .and_then(|meta| meta.modified())
        .is_ok_and(|modified| modified >= started);
    marker_is_fresh && read_update_failure_at(dir).failed
}

/// 前端启动时读一次：有没有「上次更新失败」的横幅要显示。
/// #1167：标记目录要问服务管理器（服务装没装），所以放到工作线程上。
#[tauri::command]
async fn update_failure_state() -> Result<Value, String> {
    off_main(|| {
        json!(read_update_failure_at(
            &platform::hosting().installer_marker_dir()
        ))
    })
    .await
}

/// #1167：常驻 daemon 由谁托管。Windows 首启向导第 3 步据此说清楚「会申请什么」——
/// per-machine 安装是系统服务，不是计划任务。要问服务管理器（服务装没装），放到工作线程上。
#[tauri::command]
async fn resident_hosting() -> Result<Value, String> {
    off_main(|| {
        json!(match platform::hosting().service_mode() {
            platform::ServiceMode::WindowsService => "windows_service",
            platform::ServiceMode::ScheduledTask => "scheduled_task",
            platform::ServiceMode::LaunchAgent => "launch_agent",
            platform::ServiceMode::UserAutostart => "user_autostart",
        })
    })
    .await
}

/// 用户点了「重试更新」/「关闭」后清掉标记；没有标记也返回成功（幂等）。
#[tauri::command]
async fn clear_update_failure() -> Result<(), String> {
    off_main(|| {
        clear_update_failure_at(&platform::hosting().installer_marker_dir())
            .map_err(|e| e.to_string())
    })
    .await?
}

/// B7（#1043）：结束内置 daemon——两平台同一套语义，由平台端口实现
/// （`HostingAdapter::stop_daemon`）：优先结束 daemon 自报的 pid，按壳旁边
/// 那个 sidecar 的**完整路径**匹配兜底；不再 `pkill -f`（命令行里恰好带
/// `ppf-daemon` 字样的别的进程不会被杀）。
fn stop_bundled_daemon() -> Result<platform::KillOutcome, String> {
    let sidecar = bundled_daemon_path()?;
    platform::hosting()
        .stop_daemon(&sidecar, daemon_reported_pid())
        .map_err(|e| e.to_string())
}

/// 内置 daemon 的路径。相对壳的布局由平台层给（macOS 是嵌套 helper App，#1110）。
fn bundled_daemon_path() -> Result<std::path::PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    platform::hosting()
        .bundled_daemon_path(&exe)
        .ok_or_else(|| "no parent dir".to_string())
}

/// daemon 经 IPC 自报的 pid（`status.pid`）；连不上 / 不答 = `None`。超时取短：
/// daemon 挂死时正是要结束它的时候，不能被这次询问拖住。
fn daemon_reported_pid() -> Option<u32> {
    ipc::DaemonHandle::discover()
        .ok()?
        .call_with_timeout("status", json!({}), std::time::Duration::from_secs(1))
        .ok()?
        .get("pid")?
        .as_u64()
        .and_then(|p| u32::try_from(p).ok())
}

/// #732：内核是怎么被拉起来的。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BroughtUp {
    /// 服务管理器（launchd）拉起 / 本来就在跑，pid 由它报出。
    Resident { pid: u32 },
    /// 退回了一次性 spawn（没有服务管理器语义，或它失败了）。
    OneShot,
}

/// 常驻服务登记在、且本平台由系统的服务管理器托管吗？
///
/// DESK-65 (#957)：只问平台的能力（`has_service_manager`），不认具体机制——
/// macOS 是 launchd，Windows 是任务计划程序。业务流程（自愈、更新后恢复、
/// 重启服务）因此在两个平台上走同一条路。
fn resident_service_available() -> bool {
    let a = platform::hosting();
    a.service_mode().has_service_manager() && a.autostart_installed().unwrap_or(false)
}

/// #667 / #732：把内核拉起来，**优先交给服务管理器**。
///
/// `kill_running = true`（更新后恢复 / 换版本）：
/// 1. 先让**野生实例**（在跑、但 pid ≠ launchd 的 job pid——典型是旧壳更新时
///    一次性 spawn 的那只）经 IPC `daemon.step_down` 体面退位，等 socket 断开；
///    不先退位的话，launchd 新拉的实例与它同版本时会按 DAE-01 退位（exit 0，
///    launchd 不再拉），结果仍是野生实例在岗（2026-10-08 本机实测）。
/// 2. `launchctl kickstart -k`：杀掉 launchd 自己那份、按磁盘上的文件立刻拉新的。
///
/// `kill_running = false`（自愈）：launchd 在跑就不动，没在跑才拉。
///
/// 服务管理器那条走不通（未登记 / 本平台没有 / 命令失败）⇒ 退回一次性 spawn，
/// 与改前一致——daemon 以服务账户运行的形态除外（[`user_daemon_fallback_allowed`]）：
/// 只请服务管理器启动，起不来就报错，壳停在「连不上」。
fn bring_up_daemon(kill_running: bool) -> Result<BroughtUp, String> {
    let mut manager_err = None;
    if resident_service_available() {
        if kill_running {
            retire_unmanaged_daemon(platform::hosting().resident_daemon_pid());
        }
        match platform::hosting().restart_resident_daemon(kill_running) {
            Ok(platform::ResidentRestart::Started { pid })
            | Ok(platform::ResidentRestart::AlreadyRunning { pid }) => {
                eprintln!("#732: 内核交由服务管理器拉起 pid={pid}");
                return Ok(BroughtUp::Resident { pid });
            }
            Ok(other) => manager_err = Some(format!("{other:?}")),
            Err(e) => manager_err = Some(e.to_string()),
        }
    }
    if !user_daemon_fallback_allowed(platform::hosting().service_mode()) {
        let err = manager_err.unwrap_or_else(|| "service not installed".into());
        eprintln!("#1246: 服务管理器拉不起服务（{err}），服务形态不以用户身份兜底");
        return Err(ipc::ui_err("ui.err_respawn", &[("err", &err)]));
    }
    if let Some(e) = manager_err {
        eprintln!("#732: 服务管理器没接手（{e}），退回一次性 spawn");
    }
    spawn_bundled_daemon_oneshot().map(|()| BroughtUp::OneShot)
}

/// 在跑的 daemon 不是服务管理器那份（pid 对不上）⇒ 请它体面退位并等它退干净
/// （最长 5s）。读不到 status = 没有可退位的，直接返回。
fn retire_unmanaged_daemon(resident_pid: Option<u32>) {
    let Ok(handle) = ipc::DaemonHandle::discover() else {
        return;
    };
    let Some(pid) = handle
        .call("status", json!({}))
        .ok()
        .and_then(|v| v.get("pid").and_then(|p| p.as_u64()))
    else {
        return;
    };
    if !daemon_is_unmanaged(Some(pid as u32), resident_pid) {
        return;
    }
    eprintln!("#732: 在跑的内核 pid={pid} 不归服务管理器（job pid={resident_pid:?}），请它退位");
    let _ = handle.call("daemon.step_down", json!({}));
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while daemon_online() && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
}

/// 一次性 spawn 时把 daemon 的 stdout/stderr 接到哪儿（#732 ③）。
///
/// 服务管理器登记了 stdio 落点（macOS LaunchAgent）就**追加**进同一对文件——
/// 与 launchd 托管时同一去处，排障只看一处；没有（Windows / 未登记）= 接 null，
/// 与改前一致（Windows 的 daemon 自己有落盘日志，DIAG-B1）。打不开文件也退回
/// null，不能因为日志让内核起不来。
fn oneshot_stdio() -> (std::process::Stdio, std::process::Stdio) {
    let paths = current_service_stdio_paths();
    let open = |p: Option<std::path::PathBuf>| -> std::process::Stdio {
        p.and_then(|p| {
            std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(p)
                .ok()
        })
        .map(std::process::Stdio::from)
        .unwrap_or_else(std::process::Stdio::null)
    };
    (open(paths.0), open(paths.1))
}

/// 一次性 spawn 内置 daemon（不注册 autostart）。#732 起只是
/// `bring_up_daemon` 的退路（服务管理器接不了手时）。
///
fn spawn_bundled_daemon_oneshot() -> Result<(), String> {
    let sidecar = daemon_cli::bundled_sidecar()?;
    let mut cmd = platform::command(&sidecar);
    let (out, err) = oneshot_stdio();
    cmd.stdout(out)
        .stderr(err)
        .stdin(std::process::Stdio::null())
        .spawn()
        .map_err(|e| ipc::ui_err("ui.err_respawn", &[("err", &e)]))?;
    Ok(())
}

/// UPD-06 (#616)：把壳登记成**登录项**（幂等：只写 plist，不 bootstrap——见
/// `platform::register_shell_agent` 的注释）。
///
/// **为什么必须在这里（启动时）做**，而不是"要换壳了再登记"：登录时 launchd 只加载
/// **当时已经存在**的 plist。若只在换壳那一刻才写，这台机器永远等不到 launchd 接管
/// 壳（`kickstart` 也就永远走不到），"壳是登录项"这条决定等于落空。启动时写一次，
/// **下一次登录**起壳就归 launchd 管——从那时起 `kickstart` 才是可用的常态路径。
///
/// 只写文件、绝不 `bootout`/`bootstrap`：`RunAtLoad=true` 的 job 一被 bootstrap，
/// launchd 会立刻再拉起一个实例（被 single-instance 顶掉），是一次无意义的起停。
///
/// DESK-72 (#1012)：怎么登记是平台知识（macOS 写 LaunchAgent，Windows 写 HKCU
/// `Run` 值，没有登录项的平台什么都不做），这里只调平台能力。
fn register_shell_login_item() {
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    if let Err(e) = platform::hosting().register_shell_login_item(&exe) {
        // 开发构建 / 从 dmg 或下载目录直跑（非正式安装位置）被拒是**预期**的——不当错误刷屏。
        eprintln!("#616: 壳登录项未登记（{e}）——非正式安装位置时属预期");
    }
}

/// #809：外壳自报的版本 = 编进这只壳的 tauri `package_info().version`。
///
/// 不用 Cargo 的 `CARGO_PKG_VERSION` 宏变量：那是 Cargo.toml 里的号，发布构建不改它，test tag
/// 时与 daemon（`PPF_BUILD_VERSION` = tag 名）错开。`package_info` 取的是 tauri 配置
/// 合并后的 `version`——发布构建由 `tools/bundle-desktop-macos.sh` / release.yml 经
/// `--config` 注入 `tools/release-version.sh desktop` 的输出，与 daemon 同源；也是
/// 前端 `getVersion()`、Info.plist、updater 当前版本用的同一个值。
fn shell_version<R: tauri::Runtime>(app: &tauri::AppHandle<R>) -> String {
    app.package_info().version.to_string()
}

/// #1066：这只壳是不是 test 通道构建（页脚「测试版」徽标）。通道判据只在
/// `version_cmp::is_test_build`，前端不再自己查版本串。
#[tauri::command]
fn is_test_build(app: tauri::AppHandle) -> bool {
    version_cmp::is_test_build(&shell_version(&app))
}

/// UPD-06 (#616)：磁盘上**安装包**的版本（`Contents/Info.plist`）与运行中
/// 这只壳的版本不同 ⇒ 返回磁盘上那个版本（"更新装完了、但运行中的壳还是旧的"）。
///
/// 这是确定性判据：壳的可执行文件在 `/Applications` 下跨更新路径不变，包在它
/// 下面被换掉，于是"读到的包版本 ≠ 我的编译版本"只有一种解释。同版本或读不到
/// = `None`（前端什么都不做）。#1044 B13：判「同不同」用共享的 `version_cmp`，
/// 前端不再自己比版本。
#[tauri::command]
async fn pending_shell_version(app: tauri::AppHandle) -> Result<Option<String>, String> {
    off_main(move || pending_shell_version_blocking(app)).await
}

fn pending_shell_version_blocking(app: tauri::AppHandle) -> Option<String> {
    pending_shell_version_of(
        platform::hosting().installed_bundle_version(),
        &shell_version(&app),
    )
}

fn pending_shell_version_of(installed: Option<String>, running: &str) -> Option<String> {
    installed.filter(|v| version_cmp(v, running) != std::cmp::Ordering::Equal)
}

/// 服务管理器只重启它自己启动且登记指向当前文件的壳。其他实例走平台自己的换壳路径。
#[tauri::command]
async fn relaunch_shell(app: tauri::AppHandle) -> Result<(), String> {
    let task_app = app.clone();
    off_main(move || relaunch_shell_blocking(task_app))
        .await
        .map_err(|_| {
            update_install::fail(
                &app,
                update_install::Stage::Restart,
                None,
                "restart task failed",
            )
        })?
}

fn relaunch_shell_blocking(app: tauri::AppHandle) -> Result<(), String> {
    use update_install::{fail, io_detail, Stage};
    let target = update_install::prepare_restart(&app)?;
    let exit_current = relaunch_with_recovery(
        &app,
        || {
            let hosting = platform::hosting();
            let env = app.env();
            let exe = tauri::process::current_binary(&env)
                .map_err(|e| fail(&app, Stage::Restart, target.as_deref(), &io_detail(&e)))?;
            restart_shell_with(
                &app,
                target.as_deref(),
                &exe,
                hosting.shell_agent_started_us(),
                || {
                    hosting.register_shell_agent(&exe)?;
                    hosting.shell_agent_registered_exec()
                },
                || hosting.kickstart_shell_agent().map(|_| ()),
                || hosting.launch_updated_shell(&exe, env.args_os.get(1..).unwrap_or_default()),
            )
        },
        || restore_after_failed_update(&app, "update restart failed"),
    )?;
    if exit_current {
        app.exit(0);
    }
    Ok(())
}

fn relaunch_with_recovery<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    launch: impl FnOnce() -> Result<bool, String>,
    recover: impl FnOnce() -> Result<bool, String>,
) -> Result<bool, String> {
    let result = launch();
    if result.is_err() {
        update_install::discard_receipt(app);
        if recover().is_err() {
            app.state::<ServiceStateManager>().log_call_failure(
                "recover after update restart",
                "background service recovery failed",
            );
            return Err(ipc::ui_err("ui.update_relaunch_recovery_failed", &[]));
        }
    }
    result
}

fn restart_shell_with<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    target: Option<&str>,
    exe: &std::path::Path,
    managed: bool,
    registered: impl FnOnce() -> platform::Result<Option<std::path::PathBuf>>,
    kickstart: impl FnOnce() -> platform::Result<()>,
    launch: impl FnOnce() -> std::io::Result<()>,
) -> Result<bool, String> {
    use update_install::{fail, io_detail, Stage};
    let managed_failure = if managed {
        match registered() {
            Ok(Some(path)) if path == exe => match kickstart() {
                Ok(()) => return Ok(false),
                Err(e) => Some(e),
            },
            Ok(_) => Some(platform::PlatformError::Failed {
                action: "shell registration",
                detail: "registered executable differs from running executable".into(),
            }),
            Err(e) => Some(e),
        }
    } else {
        None
    };
    launch().map_err(|e| {
        let fallback = io_detail(&e);
        let detail = match managed_failure {
            Some(platform::PlatformError::Io { action, source }) => {
                format!(
                    "{action}: {} / direct launch: {fallback}",
                    io_detail(&source)
                )
            }
            Some(platform::PlatformError::Failed {
                action: "launchctl kickstart" | "shell registration",
                detail,
            }) => format!("{detail} / direct launch: {fallback}"),
            Some(_) => format!("system shell restart failed / direct launch: {fallback}"),
            None => fallback,
        };
        fail(app, Stage::Restart, target, &detail)
    })?;
    // macOS exec 成功时不返回。Windows 的新进程已启动，旧进程可以退出。
    Ok(true)
}

/// DAE-04: 桌面壳更新后手动重启后台服务——杀掉当前运行的旧 daemon 进程，
/// 靠 launchd KeepAlive（SuccessfulExit=false，crates/platform/src/macos.rs
/// 注释：崩溃/被杀照样复活）自动拉起磁盘上已是新版本的同一个文件。
/// 与 stop_daemon 相反：本命令**绝不碰 autostart 注册**（uninstall 会
/// 阻止复活）——注册从头到尾没动过，这正是设计要点。体面退出（exit 0）
/// 反而不会被复活，所以必须是真的"杀"（信号终止），不走 step_down 那套
/// 版本协商。Windows 的计划任务（#957）同样由系统托管，走
/// `restart_resident_daemon`；只有没有服务管理器的兜底实现
/// （`ServiceMode::UserAutostart`）才杀掉后显式重新拉起一次（start_daemon
/// 的一次性 spawn 分支，不注册 autostart）。
///
/// **DESK-44 (#606) 两处修正**（2026-10-03 真机现场）：
/// ① **判据从"固定时钟"改成"可观察进度"**：旧实现"12 秒内版本必须变，否则报错"
///    在真机上必然偶发假失败——壳杀掉旧 daemon 后是 **launchd** 按 KeepAlive 重拉，
///    而 launchd 对反复退出的 job 有**重拉节流（默认 10s 量级）**；10s 节流 + 启动
///    ≈ 11–13s，正好骑在 12s 上。2026-10-03 验收人机器第一次点按钮就报了
///    「重启失败」，而 1~2 个轮询周期后 daemon 起来了、版本也确实变了。
///    ⇒ 现在只在**宽限期**（`RESTART_GRACE`，90s——它不是"多久算失败"，而是
///    "多久算彻底没救"）内等 daemon **答上 status**；答上了就算有结论，没答上就
///    如实返回 `still_starting=true`，由前端说"正在启动中"而不是"失败"。
/// ② **改 async**（照抄 stop_daemon 的决定）：同步命令跑在主线程上，等待期间
///    窗口会**整段卡住**（验收人 10-02 原话"点击立即重启，进入卡顿状态"就是这个）。
#[tauri::command]
async fn restart_daemon_process(app: tauri::AppHandle) -> Result<Value, String> {
    let manager = app.state::<ServiceStateManager>().inner().clone();
    manager.begin_start(&app, "restart requested");
    let app_for_settle = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let outcome = restart_daemon_process_blocking();
        // F5：成败都按 status 落状态——重启报错时新 daemon 可能早已就绪，事件流也已连上。
        settle_after_start_action(
            &app_for_settle,
            &manager,
            outcome.is_ok(),
            if outcome.is_ok() {
                "restart settled"
            } else {
                "restart failed"
            },
        );
        outcome
    })
    .await
    .map_err(|e| ipc::ui_err("ui.err_restart", &[("err", &e)]))?
}

/// 等它起来的**宽限期**：不是"多久算失败"，而是"多久算彻底没救"。
///
/// 现场数据（2026-10-03 真机，验收人机器 + 诊断包）：
/// - 壳杀掉旧 daemon 后由 launchd 重拉；launchd 对反复退出的 job 有重拉节流
///   （本仓 plist 没设 `ThrottleInterval` ⇒ 吃默认值，10s 量级）
/// - 新实例的 **socket 在 spawn 后 ~0.7s 就起来**（`status` 立刻可答）；其后
///   启动对账（SYNC-01/IDX-01）还要 ~18s，但**不挡 `status`**
///   ⇒ 需要的是"10s 量级 + 一点余量"，而**不是**把它当失败阈值用。
const RESTART_GRACE: std::time::Duration = std::time::Duration::from_secs(90);

fn restart_daemon_process_blocking() -> Result<Value, String> {
    // 1) 杀前读当前 daemon 版本——复活后拿它跟新版本对比。
    let old_version = ipc::DaemonHandle::discover()
        .and_then(|d| d.call("status", json!({})))
        .ok()
        .and_then(|v| {
            v.get("version")
                .and_then(|x| x.as_str())
                .map(str::to_string)
        });
    // 2) 杀进程——与停服务同一个 `stop_bundled_daemon`（B7 #1043：按 sidecar
    //    完整路径），但绝不做任何 uninstall_autostart。
    // QA-09 迁移（#211）：这处**认真判错**（另两个调用点是 best-effort）。
    // 「进程本来就没在跑」不是失败——判据在 platform 里。DESK-25 (#208)
    // 就是因为这条判据被抄散、其中一处没判，把「没杀掉」当成杀成功、
    // 紧接着去 spawn 第二个 daemon 才出的事。
    //
    // #667 / #732：有 LaunchAgent 时**不再 pkill 等 KeepAlive 复活**——那条路吃
    // launchd 的重拉节流（10s 量级，DESK-44 假失败的根），而且杀不到一次性 spawn
    // 的野生实例。改为：野生实例先退位 + `kickstart -k`（launchd 立刻按磁盘上的
    // 文件拉新的），内核从此归 launchd 托管。走不通才退回下面的老路。
    //
    // F5：服务管理器那条报错（Windows：卡死的进程收不到 STOP，等 Stopped 超时）不立刻
    // 当失败——服务管理器随后仍可能把新实例拉起来（回归 W2：报错时新 daemon 已就绪）。
    // 照样等它答上，答上了就不是失败（[`restart_verdict`]）。
    let brought_up = if resident_service_available() {
        bring_up_daemon(true)
            .map(|_| ())
            .map_err(|e| ipc::ui_err("ui.err_restart", &[("err", &e)]))
    } else {
        restart_by_kill_and_respawn()
    };
    if let Err(e) = &brought_up {
        if !resident_service_available() {
            // 一次性 spawn 那条路的失败是确定的（杀不掉 / 拉不起），不用再等。
            return Err(e.clone());
        }
        eprintln!("F5: 服务管理器重启报错（{e}），仍等新实例答话再下结论");
    }
    // 4) 等它**答上** `status`（每 500ms，最长 RESTART_GRACE）。
    //    答上 = 有结论（版本变了 or 没变）；一直没答上 = `still_starting`，
    //    **不谎报失败**——前端按"正在启动中"呈现，靠 3 秒状态轮询自然收口。
    let deadline = std::time::Instant::now() + RESTART_GRACE;
    let mut answered = false;
    let mut new_version = None;
    loop {
        if let Ok(v) = ipc::DaemonHandle::discover().and_then(|d| d.call("status", json!({}))) {
            answered = true;
            new_version = v
                .get("version")
                .and_then(|x| x.as_str())
                .map(str::to_string);
            break;
        }
        if std::time::Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(500));
    }
    restart_verdict(brought_up, answered)?;
    Ok(restart_outcome(
        old_version.as_deref(),
        new_version.as_deref(),
        answered,
    ))
}

/// F5：重启的结论以「新实例答没答上」为准。服务管理器报了错、但新实例已经答上
/// ⇒ 不是失败（不能报「没能启动」）；报了错、也没答上 ⇒ 如实报错。
fn restart_verdict(brought_up: Result<(), String>, answered: bool) -> Result<(), String> {
    match brought_up {
        Err(e) if !answered => Err(e),
        _ => Ok(()),
    }
}

/// DAE-04 原路径（没有服务管理器时，`ServiceMode::UserAutostart`）：杀进程，再显式拉一次。
fn restart_by_kill_and_respawn() -> Result<(), String> {
    stop_bundled_daemon().map_err(|e| ipc::ui_err("ui.err_kill_old", &[("err", &e)]))?;

    // 3) 被杀之后系统会不会自己把它拉回来，取决于常驻方式：
    //    LaunchAgent 的 KeepAlive 与计划任务看门狗会（macOS / Windows），
    //    `UserAutostart` 兜底实现不会——后者必须显式重新拉起一次（一次性 spawn，不碰 autostart
    //    注册，注册从头到尾没动过，这正是本命令的设计要点）。
    //
    //    ⚠️ 这一句在 Linux 上是**行为改变**，已在 PR 里登记：迁移前
    //    Linux 走的是原来那个 unix 分支、杀完不拉起，然后下面那段等待必然
    //    超时报错（Linux 没有任何东西会复活它）。桌面壳在 Linux 上不是发布
    //    形态，但既然改了就写明，不混在"纯搬家"里带过去。
    if platform::hosting().service_mode() == platform::ServiceMode::UserAutostart {
        let sidecar = daemon_cli::bundled_sidecar()?;
        platform::command(&sidecar)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .stdin(std::process::Stdio::null())
            .spawn()
            .map_err(|e| ipc::ui_err("ui.err_restart", &[("err", &e)]))?;
    }
    Ok(())
}

/// DAE-04 + DESK-44 (#606)：组装重启结果（纯函数，单测覆盖）。
///
/// 三个事实分开说，前端才有机会**不撒谎**：
/// - `changed=true`：答上了且版本确实变了 ⇒ 真成功
/// - `still_starting=true`：宽限期内 daemon **还没答上** ⇒ **不说失败**（现场就是
///   "假失败真成功"），界面显示"正在启动中"并靠 3 秒轮询收口
/// - 两者都 false：答上了但版本没变 ⇒ 磁盘上的服务文件没更新（一种**事实**，
///   不是猜测）
fn restart_outcome(old_version: Option<&str>, new_version: Option<&str>, answered: bool) -> Value {
    json!({
        "old_version": old_version,
        "new_version": new_version,
        "changed": answered
            && match (old_version, new_version) {
                // 复活了但版本没变 → 文件没更新，不算成功。
                (Some(old), Some(new)) => old != new,
                // 杀前没读到（服务本来就没在跑）或杀后读到——重启本身有进展。
                _ => new_version.is_some(),
            },
        "still_starting": !answered,
    })
}

/// 库目录：平台 config 里的 `data_dir`，没配置则退回平台数据目录。**只读**，
/// 不依赖常驻服务在线（#1059）——「打开照片库」「诊断包落点」共用这一口径。
fn configured_library_dir(platform_dir: &std::path::Path) -> std::path::PathBuf {
    ipc::read_config_data_dir(platform_dir)
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| platform_dir.to_path_buf())
}

/// 给「打开照片库」用：库目录必须是真实存在的目录，否则 keyed 错误
/// （前端用 `errText` 翻成人话，不透出系统原文与路径）。
fn existing_library_dir(platform_dir: &std::path::Path) -> Result<String, String> {
    let dir = configured_library_dir(platform_dir);
    if dir.is_dir() {
        Ok(dir.to_string_lossy().into_owned())
    } else {
        Err(ipc::ui_err("ui.library_dir_unknown", &[]))
    }
}

/// #1066：「打开照片库」要揭示的完整路径。照片在 `<库>/originals`——存在就揭示它；
/// 库刚建、还没有照片时揭示库根目录。路径拼接与存在判断都在 Rust（`Path::join`，
/// Windows 上分隔符正确），前端不再拿 `/` 拼路径。
fn library_reveal_target(platform_dir: &std::path::Path) -> Result<String, String> {
    let dir = std::path::PathBuf::from(existing_library_dir(platform_dir)?);
    let originals = dir.join("originals");
    let target = if originals.is_dir() { originals } else { dir };
    Ok(target.to_string_lossy().into_owned())
}

/// 配对二维码 SVG（见 `pair_qr`）。
#[tauri::command]
fn pair_qr_svg(text: String) -> Result<String, String> {
    pair_qr::svg(&text)
}

/// #1059：照片库只是磁盘上的目录，打开它不需要后台服务。壳从平台 config 只读
/// 解析库目录（与服务在线时 `status.library_dir` 同源：daemon 也读这份 config），
/// 服务停止时「打开照片库」照样可用。
///
/// #1150：路径不再交给网页——壳自己在文件管理器里揭示（网页没有 reveal 权限）。
#[tauri::command]
async fn reveal_library() -> Result<(), String> {
    off_main(|| reveal_in_file_manager(&library_reveal_target(&ShellHome::current().config_dir)?))
        .await?
}

/// #1150：在文件管理器里揭示一个原文件（按 hash，路径由 daemon 的记录给出）。
#[tauri::command]
async fn reveal_asset(hash: String) -> Result<(), String> {
    off_main(move || {
        let file = resolve_asset_file(&hash, false)?;
        tauri_plugin_opener::reveal_item_in_dir(file).map_err(|e| e.to_string())
    })
    .await?
}

fn open_asset_target(file: &std::path::Path) -> &std::path::Path {
    dunce::simplified(file)
}

#[tauri::command]
async fn open_asset(hash: String) -> Result<(), String> {
    off_main(move || {
        let file = resolve_asset_file(&hash, true)?;
        // Windows 的默认应用 API 需要可兼容的路径；保留不能安全转换的路径。
        tauri_plugin_opener::open_path(open_asset_target(&file), None::<&str>)
            .map_err(|e| e.to_string())
    })
    .await?
}

/// #1150：在文件管理器里揭示某台设备自己的存储目录（路径由 daemon 的 `device.folder` 给出）。
#[tauri::command(rename_all = "snake_case")]
async fn reveal_device_folder(node_id: String) -> Result<(), String> {
    off_main(move || reveal_daemon_path("device.folder", json!({ "node_id": node_id }))).await?
}

fn reveal_daemon_path(method: &str, params: Value) -> Result<(), String> {
    let resp = ipc::DaemonHandle::discover()?.call(method, params)?;
    reveal_in_file_manager(path_from_reply(&resp)?)
}

fn path_from_reply(resp: &Value) -> Result<&str, String> {
    resp.get("path")
        .and_then(|v| v.as_str())
        .ok_or_else(|| ipc::ui_err("ui.err_generic", &[]))
}

fn reveal_in_file_manager(path: &str) -> Result<(), String> {
    tauri_plugin_opener::reveal_item_in_dir(path).map_err(|e| e.to_string())
}

/// 诊断包由 daemon 组装并脱敏（#1042 / #1045）：壳只调内置 daemon 的
/// `diag export --out <库目录>/ppf-logs.zip --app-version <壳版本>`。
///
/// DESK-10 的核心不变量由 daemon 一侧守：常驻服务不在线**不是失败路径**，包照出
/// （少三份 JSON、多一份说明），所以这个按钮在 daemon 起不来时照样能用——
/// `diag export` 是独立的短进程，不依赖常驻服务。脱敏规则只有 daemon 一份
/// （`crates/daemon/src/redact.rs`），壳不再二次脱敏。
///
/// #1122：落盘位置由用户在保存对话框里选，不再写进照片库目录。只收
/// 绝对路径、`.zip` 结尾。返回值就是 daemon 的 `{"zip","daemon_reachable"}`；取消 ⇒ `null`。
///
/// #1150：保存对话框由壳弹（网页不能自己给路径）；导出成功后壳顺手在文件管理器里揭示这个包。
#[tauri::command]
async fn export_logs_bundle(app: tauri::AppHandle, title: Option<String>) -> Result<Value, String> {
    off_main(move || export_logs_bundle_blocking(app, title)).await?
}

fn export_logs_bundle_blocking(
    app: tauri::AppHandle,
    title: Option<String>,
) -> Result<Value, String> {
    use tauri_plugin_dialog::DialogExt;
    let mut dialog = app
        .dialog()
        .file()
        .set_file_name("ppf-logs.zip")
        .add_filter("zip", &["zip"]);
    if let Some(title) = title {
        dialog = dialog.set_title(title);
    }
    let Some(picked) = dialog.blocking_save_file() else {
        return Ok(Value::Null);
    };
    let out = picked
        .into_path()
        .ok()
        .and_then(|p| diag_export_target(&p.to_string_lossy()))
        .ok_or_else(|| ipc::ui_err("ui.err_generic", &[]))?;
    let result =
        daemon_cli::diag_export(&daemon_cli::bundled_sidecar()?, &out, &shell_version(&app))?;
    if let Some(zip) = result.get("zip").and_then(|v| v.as_str()) {
        let _ = reveal_in_file_manager(zip); // 展示失败不影响导出结果
    }
    Ok(result)
}

/// #1122：用户选的保存位置是否可用：绝对路径、文件名以 `.zip` 结尾。
fn diag_export_target(out: &str) -> Option<std::path::PathBuf> {
    let path = std::path::PathBuf::from(out);
    let zip = path
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("zip"));
    (path.is_absolute() && zip).then_some(path)
}

/// 内置服务程序自报版本（`--version --json`；kernel 对账用）。取不到 → None，
/// 绝不因此让别的流程失败。
fn sidecar_daemon_version() -> Option<String> {
    daemon_cli::probe_version(&daemon_cli::bundled_sidecar().ok()?).ok()
}

// ── #667：壳启动时自动换内核 ─────────────────────────────────────────
//
// 现场（2026-10-08 取证）：dmg 覆盖安装（替换 /Applications/P-Pass.app）后重开，
// 壳是新的、内核仍是覆盖前就在跑的旧进程——launchd 不会因为磁盘上文件换了就
// 重拉它，用户只能点「重启后台服务」。新壳启动时自己对一次账：内核比磁盘上
// 的 sidecar 旧（或不归 launchd 管，#732 ①）就自动换，不需要按钮。
//
// 两个既有语义先于"换"：
// ① 用户主动停过服务（`desktop-user-stopped`）⇒ 一律不动；
// ② 正在传输（daemon 给的 `status.transfer_active`，#1044——与设备行
//    「传输中」同一信号，NET-05）⇒ 推迟，传输停下来连续两次（~20s）才换；
//    推迟期间界面给事实句（`ui.kernel_converge_deferred`），不是失败。

/// 自动换内核的阶段（给前端呈现；`kernel-convergence` 事件 + 同名查询命令）。
static KERNEL_CONVERGENCE: std::sync::Mutex<&'static str> = std::sync::Mutex::new("idle");
const EVENT_KERNEL_CONVERGENCE: &str = "kernel-convergence";
const KERNEL_CONVERGE_POLL: std::time::Duration = std::time::Duration::from_secs(10);

fn set_kernel_phase(app: &tauri::AppHandle, phase: &'static str) {
    if let Ok(mut p) = KERNEL_CONVERGENCE.lock() {
        *p = phase;
    }
    let _ = app.emit(EVENT_KERNEL_CONVERGENCE, phase);
}

/// 前端挂载时读一次（事件可能在监听挂上之前就发过了）。
#[tauri::command]
fn kernel_convergence_phase() -> &'static str {
    KERNEL_CONVERGENCE.lock().map(|p| *p).unwrap_or("idle")
}

// #1044 B13：版本关系只有一份实现（crates/version-cmp，daemon 共用）。
use version_cmp::version_cmp;

fn gather_kernel_facts() -> KernelFacts {
    let handle = ipc::DaemonHandle::discover().ok();
    let status = handle
        .as_ref()
        .and_then(|h| h.call("status", json!({})).ok());
    KernelFacts {
        running_version: status
            .as_ref()
            .and_then(|s| s["version"].as_str().map(str::to_string)),
        running_pid: status
            .as_ref()
            .and_then(|s| s["pid"].as_u64())
            .map(|p| p as u32),
        on_disk_version: sidecar_daemon_version(),
        resident_registered: resident_service_available(),
        resident_pid: platform::hosting().resident_daemon_pid(),
        user_stopped: ShellHome::current().user_stopped(),
        // #1044：是否正在传输由 daemon 给结论（status.transfer_active）。读不到
        // （旧内核没有这个字段）按「没在传」——换内核是幂等对账，Flow 可续传。
        transfer_active: status
            .as_ref()
            .and_then(|s| s["transfer_active"].as_bool())
            .unwrap_or(false),
    }
}

/// #1046（S-8 / S-11）：新壳启动时的幂等对账，一条线程里**按顺序**跑——更新流程
/// 「停 → 替换 → 重启壳 → 新壳对账」的最后一步就是它：
/// 1. 开机自启登记对账（`distribution::reconcile_autostart_registration`）：指向
///    当前安装、内容是本版本的（含 launchd 日志落点）；用户停过就只撤不写。
///    原先 daemon 接管旧实例后自己重装登记，这份职责归到这里。
/// 2. 内核对账（#667）：内核比磁盘旧 / 不归服务管理器管 ⇒ 换；一直不可达 ⇒ 按自愈
///    判据拉起（不是用户停的才拉）。原先由旧壳的 `resume_daemon_after_update` 先拉。
///
/// 先 1 后 2：登记重写（bootout + bootstrap）本身会重启 launchd 那份内核，与换内核
/// 的 `kickstart -k` 并发会连着重启两次。
fn startup_reconcile(app: tauri::AppHandle) {
    reconcile_autostart_registration();
    resume_after_update(&app, app.state::<UpdatePause>().take_inherited());
    converge_kernel_on_startup(app);
}

/// #1060「更新后恢复」：更新前为替换文件暂停了常驻服务（登记保留），新壳起来后
/// 把它拉回来——直接就是新内核，不再经过「旧内核被 KeepAlive 拉起、再被换一次」。
/// 判据见 `update_resume_needed`（用户停过的保持停止）。排在登记对账之后：登记
/// 被重写时那一下 bootstrap 已经起了服务，这里看到在线就不动，避免并发重启。
///
/// #1300：只认接受更新命令前接手的旧壳暂停凭据。没有凭据的
/// 「登记在、不在线」可能是用户在外面停的（launchd 里与更新暂停同一个状态），不拉。
fn resume_after_update(app: &tauri::AppHandle, paused: bool) {
    let home = ShellHome::current();
    let online = daemon_online();
    if !paused && !online {
        eprintln!("#1300: 新壳启动，服务不在线且没有为更新暂停的记录——按用户停的处理，不拉");
    }
    match recover_updated_service(&home, paused, resident_service_available(), online, || {
        restore_paused_daemon(app, "resume after update")
    }) {
        Ok(true) => eprintln!("#1060: 新壳启动，已把常驻服务拉回"),
        Ok(false) => eprintln!("#1060: 新壳启动，按判据不拉"),
        Err(e) => eprintln!("#1060: 新壳启动，拉回常驻服务失败：{e}"),
    }
}

/// 调用方已确认本次更新卸下了常驻服务。交回服务管理器按原登记启动。
fn restore_paused_daemon(app: &tauri::AppHandle, reason: &str) -> Result<bool, String> {
    if !self_heal_allowed(&ShellHome::current()) {
        return Ok(false);
    }
    let manager = app.state::<ServiceStateManager>();
    manager.begin_start(app, reason);
    let outcome = platform::hosting().restart_resident_daemon(false);
    let running = matches!(
        outcome,
        Ok(platform::ResidentRestart::Started { .. }
            | platform::ResidentRestart::AlreadyRunning { .. })
    );
    settle_after_start_action(app, &manager, running, reason);
    outcome.map(|_| running).map_err(|e| e.to_string())
}

fn recover_updated_service(
    home: &ShellHome,
    paused: bool,
    registered: bool,
    online: bool,
    heal: impl FnOnce() -> Result<bool, String>,
) -> Result<bool, String> {
    if update_resume_needed(home, paused, registered, online) {
        heal()
    } else {
        Ok(false)
    }
}

/// 等内核答上 status，再按判据换（#667）。
fn converge_kernel_on_startup(app: tauri::AppHandle) {
    // 内核可能还没起来（登录时壳比内核先就绪）——最多等 90s。一直不答上就按自愈
    // 判据拉一次（#1046：不依赖前端是否已加载、是否已触发自愈）。
    let deadline = std::time::Instant::now() + RESTART_GRACE;
    while !daemon_online() {
        if std::time::Instant::now() >= deadline {
            // 与前端自愈同一道门：只有服务状态是 Unreachable（配置过、已登记、不是
            // 用户停的、过了启动宽限仍连不上）才拉。Stopped（向导中途退出 / 用户
            // 停过）与 NotConfigured 是用户动作的事——拉起来会把人踢出向导。
            let manager = app.state::<ServiceStateManager>().inner().clone();
            if manager.current() != ServiceState::Unreachable {
                eprintln!(
                    "#1046: 内核一直不可达，服务状态为 {}，不在启动对账里拉",
                    manager.current().as_str()
                );
                return;
            }
            match self_heal_now(&app, "startup reconcile") {
                Ok(true) => eprintln!("#1046: 内核一直不可达，启动对账已按自愈判据拉起"),
                Ok(false) => eprintln!("#1046: 内核一直不可达，按判据不拉（未配置或用户停过）"),
                Err(e) => eprintln!("#1046: 内核一直不可达，启动对账拉起失败：{e}"),
            }
            return;
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }
    let mut was_deferred = false;
    let mut idle_after_defer = 0u32;
    loop {
        let facts = gather_kernel_facts();
        match kernel_convergence_verdict(&facts) {
            KernelVerdict::InSync => {
                eprintln!("#667: 内核与磁盘一致（{:?}），不动", facts.running_version);
                if was_deferred {
                    set_kernel_phase(&app, "idle");
                }
                return;
            }
            KernelVerdict::Skip(why) => {
                eprintln!("#667: 不换内核：{why}（{facts:?}）");
                if was_deferred {
                    set_kernel_phase(&app, "idle");
                }
                return;
            }
            KernelVerdict::Defer => {
                eprintln!("#667: 正在传输，推迟换内核");
                was_deferred = true;
                idle_after_defer = 0;
                set_kernel_phase(&app, "deferred");
            }
            KernelVerdict::Converge(why) => {
                // 推迟过的：传输停下来要连续确认两次，避免在两张照片的间隙里下手。
                if was_deferred && idle_after_defer < 1 {
                    idle_after_defer += 1;
                } else {
                    eprintln!(
                        "#667: 自动换内核：{why}（{:?} → {:?}）",
                        facts.running_version, facts.on_disk_version
                    );
                    set_kernel_phase(&app, "restarting");
                    let outcome = restart_daemon_process_blocking();
                    let after = gather_kernel_facts();
                    let ok = kernel_convergence_verdict(&after) == KernelVerdict::InSync;
                    eprintln!(
                        "#667: 换完：{outcome:?}；对账 {}（{after:?}）",
                        if ok { "一致" } else { "仍不一致" }
                    );
                    set_kernel_phase(&app, if ok { "done" } else { "failed" });
                    return;
                }
            }
        }
        std::thread::sleep(KERNEL_CONVERGE_POLL);
    }
}

pub fn run() {
    // DESK-68 (#996)：发布版只许从正式安装位置运行——排在**一切**之前（搬数据
    // 目录、单实例、拉 daemon、写登记都在后面），不在位置就提示后退出，什么都
    // 不碰。开发构建（debug）不拦。
    if !cfg!(debug_assertions) && !running_from_install_location() {
        return;
    }

    // DESK-24 (#173)：数据目录搬家，排在**一切**读 data dir 的动作之前——
    // 包括 setup 里的 start_event_stream（它要按 data_dir() 找常驻 daemon 的
    // 端点）。搬家是幂等的：daemon 那边多半已经在登录时搬过了，
    // 这里再调一次只会得到「无遗留位置需要搬迁」。
    //
    // 桌面壳为什么也要调：升级后用户先开 App、daemon 还没被拉起来的那条
    // 路径上，第一个读 data dir 的人是它。
    //
    // ⚠️ 桌面壳没有日志落盘（release 是 GUI 子系统，stderr 无处可去），
    // 所以这里的 eprintln 只在 `just dev-desktop` 时看得见。**搬家的权威
    // 记录在 daemon 日志里**，那边有 DedupGuard 落盘。
    {
        use platform::PlatformAdapter as _;
        let outcome = platform::adapter().migrate_legacy_data_dir();
        if !outcome.is_quiet() {
            eprintln!("{outcome}");
        }
    }

    tauri::Builder::default()
        // DESK-21：单实例守卫必须是**第一个**注册的插件——它要在其余插件和
        // setup 跑起来之前就判定「我是不是第二个」，晚注册就白费了。
        //
        // 真机复现（2026-09-18，已安装的 0.4.0-test.5）：连着启动两次，
        // p-pass-desktop 进程从 0 → 1 → 2，两个都带标题为 P-Pass 的窗口。
        // 所以这不是静态分析的猜测，是实测的缺陷。
        //
        // 回调里把已有窗口 show + focus：第二次启动的语义应当是「把我已经
        // 开着的那个拿到前面来」，而不是静默什么都不做（那样用户会以为
        // 双击没生效，继续双击）。
        //
        // 不加任何平台 cfg：这个插件三个桌面平台都有实现，且整个 crate 自带
        // 那条排除 android / ios 的顶层平台断言，
        // 移动端根本不编译它。macOS 上系统本来就保证单实例，多这层守卫
        // 无害；写成平台分叉反而要往 crates/platform/ 加东西（B.2）。
        .plugin(tauri_plugin_single_instance::init(|app, _argv, _cwd| {
            if let Some(win) = app.get_webview_window("main") {
                // 三步缺一不可，实测得来的：
                //   unminimize —— 窗口被最小化时，单靠 show + set_focus
                //     **恢复不了**（真机实测：再启动一次之后 IsIconic 仍为
                //     true、前台窗口也不是它）。show 只管「隐藏→可见」，
                //     不管「最小化→还原」。
                //   show       —— 关窗即隐藏到托盘（DESK-23）之后要靠它。
                //   set_focus  —— 恢复可见之后还得真正拿到前台。
                let _ = win.unminimize();
                let _ = win.show();
                let _ = win.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        // #2112：注册只读缩略图自定义协议 `ppf-thumb`（仅由后台可信 status 同步根目录），
        // 读盘走阻塞线程池，不阻塞 WebView 线程。
        // 0.13.3 Track C：同一 scheme 下扩展 `<hash>.original` / `<hash>.decoded` / `release`
        // 原图通道（复用既有 img-src 放行，不改 CSP/capabilities）；非原图路径原样交回缩略图。
        .manage(thumb_protocol::ThumbDirState::default())
        .manage(original_protocol::OriginalState::default())
        .register_asynchronous_uri_scheme_protocol("ppf-thumb", |ctx, req, responder| {
            let thumbs_dir = ctx
                .app_handle()
                .state::<thumb_protocol::ThumbDirState>()
                .get();
            let originals = ctx
                .app_handle()
                .state::<original_protocol::OriginalState>()
                .inner()
                .clone();
            tauri::async_runtime::spawn_blocking(move || {
                if let Some(resp) = original_protocol::try_serve_original(&originals, &req) {
                    responder.respond(resp);
                    return;
                }
                let resp = thumb_protocol::serve_thumb_request(thumbs_dir.as_deref(), &req);
                responder.respond(resp);
            });
        })
        // #2265：注册只读动图原位切片自定义协议 `ppf-motion`（由 status 同步库根，支持 Range/HEAD/GET），
        // 读盘走阻塞线程池，不落任何临时文件，严守 1x 占盘。
        .manage(motion_protocol::MotionLibraryState::default())
        .register_asynchronous_uri_scheme_protocol("ppf-motion", |ctx, req, responder| {
            let state = ctx
                .app_handle()
                .state::<motion_protocol::MotionLibraryState>()
                .inner()
                .clone();
            tauri::async_runtime::spawn_blocking(move || {
                let resp = motion_protocol::serve_motion_request(&state, &req);
                responder.respond(resp);
            });
        })
        .invoke_handler(tauri::generate_handler![
            daemon_api::daemon_status,
            daemon_api::daemon_low_space_ack,
            daemon_api::daemon_library_recheck,
            daemon_api::daemon_pairing_start,
            daemon_api::daemon_pairing_stop,
            daemon_api::daemon_pairing_pending,
            daemon_api::daemon_pairing_confirm,
            daemon_api::daemon_devices_list,
            daemon_api::daemon_device_watermarks,
            daemon_api::daemon_device_disconnect,
            daemon_api::daemon_device_revoke,
            daemon_api::daemon_device_rename,
            daemon_api::daemon_device_folder,
            daemon_api::daemon_audit_list,
            daemon_api::daemon_timeline_page,
            daemon_api::daemon_thumb_get,
            daemon_api::daemon_album_list,
            daemon_api::daemon_album_items,
            daemon_api::daemon_album_create,
            daemon_api::daemon_album_rename,
            daemon_api::daemon_album_delete,
            daemon_api::daemon_album_add_items,
            daemon_api::daemon_album_remove_items,
            daemon_api::daemon_asset_path,
            service_state,
            wizard_state,
            platform_ux,
            power_hint,
            open_power_settings,
            disable_auto_sleep,
            write_config,
            set_library_dir,
            relocate_library,
            start_daemon,
            daemon_startup_error,
            stop_daemon,
            pause_daemon_for_update,
            pending_shell_version,
            is_test_build,
            relaunch_shell,
            self_heal_daemon,
            resume_after_failed_update,
            update_failure_state,
            resident_hosting,
            clear_update_failure,
            restart_daemon_process,
            kernel_convergence_phase,
            export_logs_bundle,
            reveal_library,
            reveal_asset,
            open_asset,
            reveal_device_folder,
            pick_library_dir,
            use_default_library_dir,
            pair_qr_svg,
            allow_media_scope,
            notify_system,
            set_tray_locale,
            set_library_alert,
            update_install::update_download,
            update_install::update_install,
            update_install::update_check
        ])
        .setup(|app| {
            // DESK-63 (#946): register the state owner BEFORE the event
            // stream starts. The stream's handshake and the stop/start
            // commands all write through this one object.
            let _ = app.manage(UpdatePause::for_startup(&ShellHome::current()));
            let _ = app.manage(StaleDaemonRestartState::default());
            let _ = app.manage(LibraryPick::default());
            let state_dir = platform::adapter().data_dir();
            let _ = app.manage(update_install::PendingUpdate::new(&state_dir));
            let _ = app.manage(ServiceStateManager::new(
                initial_service_state(),
                service_state::desktop_log_path(&state_dir),
            ));
            let update_receipt = update_install::take_startup_receipt(app.handle());
            // IPC-02: 启动即订阅——daemon 事件驱动 UI（扫码即时切弹窗、
            // 备份落地即时刷新），不依赖前端渲染时序。
            start_event_stream(app.handle().clone());
            // UPD-06 (#616)：把壳登记成登录项（写 plist；下一次登录起由 launchd 接管，
            // 从那时起 kickstart 才是可用路径）。独立线程：只做一次文件读写。
            std::thread::spawn(register_shell_login_item);
            // #1046：新壳启动对账——先开机自启登记（#604，含老版本 plist 重新登记），
            // 再内核（#667 自动换 / 一直不可达按自愈判据拉起）。独立线程：会动
            // launchctl、要等内核，不该堵启动。
            {
                let app = app.handle().clone();
                std::thread::spawn(move || startup_reconcile(app));
            }
            // I18N-03 (#492)：文案取自 assets/i18n（见 TRAY_ITEMS）；前端
            // 报上语言后 set_tray_locale 会再改一次字。
            let locale = system_tray_locale();
            let mut tray_items = Vec::with_capacity(TRAY_ITEMS.len());
            for (id, key) in TRAY_ITEMS {
                let item = MenuItem::with_id(app, id, tray_text(locale, key), true, None::<&str>)?;
                tray_items.push((key, item));
            }
            // 从 TRAY_ITEMS 整体收集，不按下标手写——加一项就自动进菜单。
            let menu_refs: Vec<&dyn tauri::menu::IsMenuItem<tauri::Wry>> = tray_items
                .iter()
                .map(|(_, item)| item as &dyn tauri::menu::IsMenuItem<tauri::Wry>)
                .collect();
            let menu = Menu::with_items(app, &menu_refs)?;
            app.manage(TrayMenuItems(tray_items));
            // ICON-01: 托盘用 beast 全实线纯黑版 + 模板标记——macOS 系统按
            // 深浅色自动反色（碳纹版 22px 会糊，模板图标不渲染颜色）。
            let tray_icon =
                tauri::image::Image::from_bytes(include_bytes!("../icons/tray-icon.png"))
                    .expect("tray icon bytes");
            TrayIconBuilder::with_id("main")
                .icon(tray_icon)
                .icon_as_template(platform::adapter().tray_icon_is_template())
                // DESK-59 (#876)：Windows 上就是 NOTIFYICONDATA 的 szTip——悬停
                // 提示，也是读屏 / UI Automation 读到的名字。不设的话 Win11
                // 「隐藏的图标」折叠区里是一个没名字的图标。
                .tooltip("P-Pass")
                .menu(&menu)
                // DESK-18: 左键出菜单是 macOS 的习惯；Windows 上左键该打开
                // 主窗口（下面的 on_tray_icon_event 负责），右键才出菜单。
                // QA-09 迁移（#211）：这条习惯从 cfg! 变成了 platform 上的
                // 一个具名能力——`is_macos()` 只是把分叉挪个地方，说不出
                // 为什么要分叉；`tray_shows_menu_on_left_click` 说得出。
                .show_menu_on_left_click(platform::adapter().tray_shows_menu_on_left_click())
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button,
                        button_state,
                        ..
                    } = event
                    {
                        if tray_left_click_opens_window(
                            button,
                            button_state,
                            platform::adapter().tray_shows_menu_on_left_click(),
                        ) {
                            if let Some(win) = tray.app_handle().get_webview_window("main") {
                                // DESK-28：unminimize 不能省——窗口被最小化时
                                // show() 恢复不了它（#170 真机实测：只做
                                // show + set_focus 之后 IsIconic 仍为 true）。
                                // show 管「隐藏→可见」，unminimize 管
                                // 「最小化→还原」，是两件独立的事。
                                let _ = win.unminimize();
                                let _ = win.show();
                                let _ = win.set_focus();
                            }
                        }
                    }
                })
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "show" => {
                        // DESK-28：与左键回调同一组三步。这条路径（右键 →
                        // 显示）比左键更常用，漏了 unminimize 的话最小化的
                        // 窗口点了没反应。
                        bring_main_window_to_front(app);
                    }
                    id if id == TRAY_EXPORT_LOGS => {
                        // #550：诊断包入口从设置页收进托盘。先把窗口拉起来
                        // 再让前端导出——结果（路径 + 「只发给开发者」的
                        // 提醒，或失败原因）走窗口里的 toast，窗口藏着时
                        // 用户看不见；系统通知（notify_system）只承载短提醒，
                        // 不承载带路径的导出结果。导出本身仍是前端 invoke export_logs_bundle，
                        // 不另开第二条导出路径。
                        bring_main_window_to_front(app);
                        let _ = app.emit(EVENT_EXPORT_LOGS_REQUESTED, ());
                    }
                    "stop" => {
                        // DESK-36 (#456)：托盘停止和窗口里的按钮走同一个
                        // stop_daemon（同一份「用户主动停止」标记），停完
                        // 通知前端立刻刷新状态点——结果（含失败原因）一起带过去。
                        // 放到后台线程：要等进程退干净（最长 5s），不能卡住菜单事件循环。
                        let app = app.clone();
                        std::thread::spawn(move || {
                            let result = stop_daemon_now();
                            if result.is_ok() {
                                let manager = app.state::<ServiceStateManager>().inner().clone();
                                manager.set(&app, ServiceState::Stopped, Some("tray stop"));
                            }
                            let _ = app.emit("service-stopped", result.err());
                        });
                    }
                    // Closing the App window只是隐藏；退出 App 不停后台服务
                    // （备份继续）——停服务要显式点"停止后台服务".
                    "quit" => app.exit(0),
                    _ => {}
                })
                .build(app)?;
            if let Some(receipt) = update_receipt {
                update_install::confirm_startup(app.handle(), receipt, |started| {
                    installer_failure_since(&platform::hosting().installer_marker_dir(), started)
                });
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            // Closing the window hides to tray; the tray quit item exits.
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                let _ = window.hide();
                api.prevent_close();
                // DESK-23 (#172)：Windows 上点 X 就是退出，是强预期。藏到
                // 托盘却不说一声，用户会以为备份已经停了。
                //
                // 这里**只发事件，不做判断**——要不要弹、弹过没有、当前是不是
                // Windows，全交给前端。理由有两条：
                //   1. 「已提示过」是 UI 偏好，它唯一合法的落点是前端的
                //      localStorage。卡面禁止新造文件，而桌面壳其余的持久化
                //      通道要么会被 write_config 整体重写（config.toml），
                //      要么根本是 daemon 的配置（#172 里逐条核过）。
                //   2. 要不要提示由适配器能力回答（`platform_ux`，#1043），
                //      本文件不判断平台。
                //
                // hide() 与 prevent_close() 留在 Rust 不动是刻意的：前端万一
                // 没注册上监听，最坏只是**少提示一次**，关窗行为不会退化成
                // 真退出。错误方向是「提示丢失」，不是「程序没了」。
                let _ = window.emit("hidden-to-tray", ());
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}

/// DESK-18：左键点托盘该不该打开主窗口。
///
/// Windows 习惯：左键 = 打开应用主窗口，右键才出菜单。
/// macOS 习惯：左键 = 出菜单（由 `show_menu_on_left_click` 负责），
/// 所以 macOS 这里必须返回 false，否则会既弹菜单又开窗口。
///
/// 只认 `Up`：按下和抬起都会各来一个事件，两个都响应就会开两次窗口。
///
/// 抽成纯函数是刻意的——托盘点击在 CI 里没法模拟，但这个判定可以在**任何**
/// 平台上单测。平台差异由调用方传进来，于是两个平台的分支在每次构建里都被
/// 编译和检查，而不是只编译当前平台那一半。
///
/// QA-09 迁移（#211）：参数从「是不是 macOS」改名成「这个系统左键出不出
/// 菜单」——判定依据的是**行为**，不是系统的名字。调用方传的现在是
/// `platform::adapter().tray_shows_menu_on_left_click()`。
fn tray_left_click_opens_window(
    button: MouseButton,
    state: MouseButtonState,
    menu_on_left_click: bool,
) -> bool {
    !menu_on_left_click && button == MouseButton::Left && state == MouseButtonState::Up
}

#[cfg(test)]
mod business_rules_table;

#[cfg(test)]
mod tests {
    #[test]
    fn self_heal_restarts_only_on_stale_disk_mismatch_and_respects_user_stop_and_guard() {
        let stale_inner = ipc::ui_err(
            "ui.err_daemon_not_ours",
            &[
                ("path", &"/tmp/ppass.sock"),
                (
                    "reason",
                    &"不满足 com.hawkeyexb.ppass.desktop.daemon：the code on disk does not match what is running",
                ),
            ],
        );
        let stale_err = ipc::ui_err(
            "ui.err_daemon_unresponsive",
            &[("path", &"/tmp/ppass.sock"), ("err", &stale_inner)],
        );
        let foreign_inner = ipc::ui_err(
            "ui.err_daemon_not_ours",
            &[
                ("path", &"/tmp/ppass.sock"),
                (
                    "reason",
                    &"不满足 com.hawkeyexb.ppass.desktop.daemon：code failed to satisfy specified code requirement(s)",
                ),
            ],
        );
        let foreign_err = ipc::ui_err(
            "ui.err_daemon_unresponsive",
            &[("path", &"/tmp/ppass.sock"), ("err", &foreign_inner)],
        );
        let stopped_outside_err = service_state::STOPPED_OUTSIDE.to_string();

        // 1) 覆盖安装导致的磁盘与运行中签名不匹配 + 常驻托管存活 + 允许自愈 ⇒ 强制重启（kill_running = true）
        let mut guard = StaleDaemonRestartGuard::default();
        let t0 = std::time::Instant::now();
        let mut calls = Vec::new();
        let out = self_heal_with_policy(
            true,
            false,
            Some(stale_err.as_str()),
            Some(4242),
            &mut guard,
            t0,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 5252 })
            },
        );
        assert_eq!(out, Ok(true));
        assert_eq!(
            calls,
            vec![true],
            "覆盖安装导致磁盘与运行中签名不匹配时，自愈必须触发 bring_up_daemon(true) 替换旧进程"
        );

        // 2) 防抖守卫：冷却窗口内再次触发同类错误 ⇒ 降级回 bring_up_daemon(false)，避免重启风暴
        calls.clear();
        let out_cooldown = self_heal_with_policy(
            true,
            false,
            Some(stale_err.as_str()),
            Some(4242),
            &mut guard,
            t0 + std::time::Duration::from_secs(5),
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 5252 })
            },
        );
        assert_eq!(out_cooldown, Ok(true));
        assert_eq!(
            calls,
            vec![false],
            "冷却期内再次自愈不得重复强制重启，防止无限重启风暴"
        );

        // 3) 冷却期过后仍未恢复 ⇒ 允许再次尝试重启
        calls.clear();
        let out_after_cooldown = self_heal_with_policy(
            true,
            false,
            Some(stale_err.as_str()),
            Some(4242),
            &mut guard,
            t0 + STALE_DAEMON_RESTART_COOLDOWN,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 6262 })
            },
        );
        assert_eq!(out_after_cooldown, Ok(true));
        assert_eq!(calls, vec![true]);

        // 4) 普通外部进程阻断（ui.err_daemon_not_ours 但非磁盘不匹配）⇒ 绝不误杀（kill_running = false）
        let mut guard_foreign = StaleDaemonRestartGuard::default();
        calls.clear();
        let out_foreign = self_heal_with_policy(
            true,
            false,
            Some(foreign_err.as_str()),
            Some(4242),
            &mut guard_foreign,
            t0,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 4242 })
            },
        );
        assert_eq!(out_foreign, Ok(true));
        assert_eq!(
            calls,
            vec![false],
            "普通外部进程阻断（非覆盖升级签名不匹配）不得触发强制重启"
        );

        // 5) 非本应用常驻托管进程（resident_pid 为 None）⇒ 绝不误杀
        let mut guard_unmanaged = StaleDaemonRestartGuard::default();
        calls.clear();
        let out_unmanaged = self_heal_with_policy(
            true,
            false,
            Some(stale_err.as_str()),
            None,
            &mut guard_unmanaged,
            t0,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::OneShot)
            },
        );
        assert_eq!(out_unmanaged, Ok(true));
        assert_eq!(
            calls,
            vec![false],
            "没有确认到本应用常驻托管进程时，不得触发强制重启"
        );

        // 6) 用户主动停服（self_heal_allowed = false）或外部正常停服（stopped_outside = true）⇒ 直接跳过，不拉起也不杀进程
        let mut guard_stopped = StaleDaemonRestartGuard::default();
        calls.clear();
        let out_user_stopped = self_heal_with_policy(
            false,
            false,
            Some(stale_err.as_str()),
            Some(4242),
            &mut guard_stopped,
            t0,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 4242 })
            },
        );
        assert_eq!(out_user_stopped, Ok(false));
        assert!(calls.is_empty(), "用户主动停服时绝不拉起或误杀");

        let out_stopped_outside = self_heal_with_policy(
            true,
            true,
            Some(stopped_outside_err.as_str()),
            None,
            &mut guard_stopped,
            t0,
            |kill_running| {
                calls.push(kill_running);
                Ok(BroughtUp::Resident { pid: 4242 })
            },
        );
        assert_eq!(out_stopped_outside, Ok(false));
        assert!(calls.is_empty(), "stopped_outside 时绝不拉起或误杀");
    }

    #[test]
    fn open_asset_target_preserves_an_ordinary_path() {
        let file = std::path::Path::new("photos/a.jpg");
        assert_eq!(open_asset_target(file).as_os_str(), file.as_os_str());
    }

    #[test]
    fn open_asset_target_simplifies_only_compatible_paths() {
        use std::path::Path;

        let (verbatim, expected) = platform::test_support::system_opener_path_example();
        assert_eq!(
            open_asset_target(verbatim).as_os_str(),
            expected.as_os_str()
        );
        for file in [
            Path::new(r"\\?\C:\photos\NUL.jpg"),
            Path::new(r"\\?\UNC\server\share\a.jpg"),
        ] {
            assert_eq!(open_asset_target(file).as_os_str(), file.as_os_str());
        }
    }

    /// #1122：诊断包只写到用户选的绝对路径、`.zip` 结尾。
    #[test]
    fn diag_export_target_takes_only_an_absolute_zip_path() {
        let abs = std::env::temp_dir().join("ppf-logs.zip");
        let abs = abs.to_str().unwrap();
        assert!(diag_export_target(abs).is_some());
        assert!(diag_export_target("ppf-logs.zip").is_none(), "相对路径不收");
        assert!(
            diag_export_target(&abs.replace(".zip", ".txt")).is_none(),
            "必须是 zip"
        );
    }

    use super::*;

    /// #1120：网页层的安全配置按 Tauri 官方清单收口，配置漂移即红。
    /// 反证：CSP 放开 `'unsafe-eval'` / 内联脚本、`freezePrototype` 关掉、
    /// tauri 依赖加回 `devtools` feature、capability 加 `remote`、
    /// index.html 写回内联 `<script>`——任一条都会让对应断言红。
    #[test]
    fn webview_security_config_is_locked() {
        let conf: serde_json::Value =
            serde_json::from_str(include_str!("../tauri.conf.json")).expect("tauri.conf.json");
        let sec = &conf["app"]["security"];
        for key in ["csp", "devCsp"] {
            let csp = &sec[key];
            assert_eq!(csp["default-src"], "'self'", "{key}");
            assert_eq!(
                csp["script-src"], "'self'",
                "{key}：只允许本地打包的脚本文件"
            );
            assert_eq!(csp["object-src"], "'none'", "{key}");
            assert_eq!(
                csp["img-src"],
                "'self' data: asset: http://asset.localhost ppf-thumb: http://ppf-thumb.localhost",
                "{key}：图片源白名单只放本地、data、asset 与只读 ppf-thumb 协议（#2112）"
            );
            assert_eq!(
                csp["media-src"],
                "'self' asset: http://asset.localhost ppf-motion: http://ppf-motion.localhost",
                "{key}：媒体源白名单只放本地、asset 与只读 ppf-motion 协议（#2265）"
            );
            assert!(
                csp["connect-src"]
                    .as_str()
                    .is_some_and(|c| c.contains("ipc:")),
                "{key}：IPC 走 ipc: 协议"
            );
            let text = csp.to_string();
            assert!(!text.contains("unsafe-eval"), "{key}");
            assert!(
                !text.contains("https:") && !text.contains(" * "),
                "{key}：不开远程来源"
            );
        }
        assert_eq!(sec["freezePrototype"], true);
        // #1115：IPC 对端校验用的 LOCAL_PEERTOKEN 从 macOS 13 起才是公开支持的 API。
        // 唯一来源在这里，helper 的 Info.plist 也读它（tools/daemon-helper-macos.sh）。
        assert_eq!(
            conf["bundle"]["macOS"]["minimumSystemVersion"], "13.0",
            "最低系统版本（#1115）"
        );
        assert_eq!(
            sec["assetProtocol"]["scope"],
            serde_json::json!([]),
            "asset 作用域按文件运行时放行"
        );
        assert!(conf["app"]
            .get("withGlobalTauri")
            .is_none_or(|v| v == false));

        let cargo = include_str!("../Cargo.toml");
        let tauri_dep = cargo
            .lines()
            .find(|l| l.starts_with("tauri = "))
            .expect("tauri 依赖");
        assert!(
            !tauri_dep.contains("devtools"),
            "正式包不许带开发者工具：{tauri_dep}"
        );

        let cap = include_str!("../capabilities/default.json");
        assert!(!cap.contains("\"remote\""), "不许任何远程域访问 IPC");
        // 查询、下载和安装都经壳命令，网页没有直连 updater 插件的权限。
        let caps: serde_json::Value = serde_json::from_str(cap).expect("json");
        let updater: Vec<&str> = caps["permissions"]
            .as_array()
            .expect("permissions")
            .iter()
            .filter_map(|p| p.as_str())
            .filter(|p| p.starts_with("updater:"))
            .collect();
        assert!(updater.is_empty(), "网页不应直接调用 updater 插件");

        let html = include_str!("../../index.html");
        assert!(!html.contains("<script>"), "index.html 不许有内联脚本");
    }

    /// #1120：网页能调的命令只有一份名单——`generate_handler!` 注册的、`build.rs`
    /// 的 `AppManifest` 声明的、`capabilities/default.json` 授权的三者完全一致，
    /// 通用转发 `daemon_call` 不在其中。
    /// 反证：handler 里加一个命令而 capability 不加（或反之），集合不等，红；
    /// 把 `daemon_call` 加回任何一处，最后一条断言红。
    /// 统一回归（确认加入卡约 1s、向导转圈）：Tauri 的同步命令跑在主线程，等 IPC 或
    /// 子进程期间窗口无响应。规矩：命令默认 async（阻塞活经 `off_main` 进线程池），
    /// 保持同步的只许是下面这份白名单——纯内存 / 读本地小文件 / 托盘菜单（必须在
    /// 主线程）/ 不等结果的 detached 打开。白名单里的函数体也不许出现等待的迹象。
    /// 反证：把任一 daemon_* 或 export_logs_bundle 改回同步 fn → 红。
    #[test]
    fn sync_commands_never_wait() {
        const SYNC_ALLOWED: &[&str] = &[
            "set_tray_locale",
            "set_library_alert",
            "service_state",
            "platform_ux",
            "open_power_settings",
            "daemon_startup_error",
            "pair_qr_svg",
            "use_default_library_dir",
            "is_test_build",
            "kernel_convergence_phase",
        ];
        const WAITS: &[&str] = &[
            "discover(",
            ".call(",
            "call_with_timeout(",
            "Command::",
            "command(",
            "hosting()",
            "daemon_cli::",
            "thread::sleep",
            "power_hint()",
            ".notify(",
        ];
        let mut sync_cmds = Vec::new();
        for (file, src) in [
            ("lib.rs", include_str!("lib.rs")),
            ("daemon_api.rs", include_str!("daemon_api.rs")),
        ] {
            let src = src.replace("\r\n", "\n");
            let product = src.split("#[cfg(test)]").next().unwrap();
            for chunk in product.split("#[tauri::command").skip(1) {
                let sig_start = chunk.find("fn ").expect("fn");
                let head = &chunk[..sig_start];
                let name: String = chunk[sig_start + 3..]
                    .chars()
                    .take_while(|c| c.is_alphanumeric() || *c == '_')
                    .collect();
                if head.contains("async ") {
                    continue;
                }
                assert!(
                    SYNC_ALLOWED.contains(&name.as_str()),
                    "{file}: 同步命令 {name} 不在白名单里——等 IPC/子进程的命令必须 async + off_main"
                );
                let body = &chunk[..chunk.find("\n}\n").expect("函数结尾")];
                for w in WAITS {
                    assert!(
                        !body.contains(w),
                        "{file}: 同步命令 {name} 里有等待迹象 {w}"
                    );
                }
                sync_cmds.push(name);
            }
        }
        assert!(sync_cmds.len() >= 5, "扫描没扫到命令：{sync_cmds:?}");
    }

    /// #1150：网页层最小权限。`core:default` 一整包不给，只留前端实际用到的核心 API；
    /// 网页不能自己弹对话框拿路径（open/save），也不能让系统「揭示」任意路径。
    /// 反证：加回 `core:default` / `dialog:allow-open|save` / `opener:allow-reveal-item-in-dir` → 红。
    #[test]
    fn webview_capabilities_are_least_privilege() {
        let cap: serde_json::Value =
            serde_json::from_str(include_str!("../capabilities/default.json")).expect("json");
        let granted: Vec<&str> = cap["permissions"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|p| p.as_str())
            .collect();
        for forbidden in [
            "core:default",
            "dialog:allow-open",
            "dialog:allow-save",
            "opener:allow-reveal-item-in-dir",
            "opener:default",
            "dialog:default",
        ] {
            assert!(!granted.contains(&forbidden), "不该授予 {forbidden}");
        }
        for needed in [
            "core:app:allow-version",
            "core:event:allow-listen",
            "core:event:allow-unlisten",
            "core:window:allow-start-dragging",
        ] {
            assert!(granted.contains(&needed), "缺 {needed}");
        }
    }

    #[test]
    fn command_lists_agree() {
        use std::collections::BTreeSet;
        let lib = include_str!("lib.rs").replace("\r\n", "\n");
        let start =
            lib.find("generate_handler![").expect("generate_handler!") + "generate_handler![".len();
        let body = &lib[start..start + lib[start..].find(']').expect("]")];
        let handlers: BTreeSet<String> = body
            .split(',')
            .map(|s| s.trim().rsplit("::").next().unwrap_or("").to_string())
            .filter(|s| !s.is_empty())
            .collect();

        let build = include_str!("../build.rs");
        let list = &build[build.find("APP_COMMANDS").expect("APP_COMMANDS")..];
        let list = &list[list.find("= &[").expect("= &[") + 4..list.find("];").expect("];")];
        let manifest: BTreeSet<String> = list
            .split(',')
            .map(|s| s.trim().trim_matches('"').to_string())
            .filter(|s| !s.is_empty())
            .collect();

        let cap: serde_json::Value =
            serde_json::from_str(include_str!("../capabilities/default.json")).expect("json");
        let granted: BTreeSet<String> = cap["permissions"]
            .as_array()
            .expect("permissions")
            .iter()
            .filter_map(|p| p.as_str())
            .filter(|p| !p.contains(':'))
            .filter_map(|p| p.strip_prefix("allow-"))
            .map(|p| p.replace('-', "_"))
            .collect();

        assert!(!handlers.is_empty());
        assert_eq!(
            handlers, manifest,
            "generate_handler! 与 build.rs 的 APP_COMMANDS 不一致"
        );
        assert_eq!(
            handlers, granted,
            "generate_handler! 与 capabilities/default.json 不一致"
        );
        assert!(!handlers.contains("daemon_call"), "通用转发不许回来");
    }

    /// #1060：暂停窗口只由本壳开关；默认不在窗口里（新壳启动对账照常拉起）。
    #[test]
    fn update_pause_window_opens_and_closes() {
        let p = UpdatePause::default();
        assert!(!p.active(), "新壳不在暂停窗口里");
        assert!(p.begin());
        assert!(!p.begin(), "a second request cannot claim the same pause");
        assert!(p.active());
        p.end();
        assert!(!p.active(), "安装失败后必须能退出窗口，否则永不自愈");
    }

    #[test]
    fn failed_update_keeps_user_stopped_service() {
        let scratch = tempfile::tempdir().unwrap();
        let mut home = ShellHome::shared(scratch.path());
        home.installed = || true;
        home.set_user_stopped(true).unwrap();
        let pause = UpdatePause::default();
        pause.begin();
        home.set_update_paused(true).unwrap();
        assert!(!recover_failed_update(&pause, &home, true, false, || {
            panic!("failed update must not start a user-stopped service")
        })
        .unwrap());
        assert!(!pause.active());
        assert!(!home.update_paused());
        assert!(home.user_stopped());
    }

    #[test]
    fn both_update_recovery_paths_require_a_pause_this_update_performed() {
        use platform::ResidentPause;

        for result in [
            ResidentPause::Paused,
            ResidentPause::AlreadyStopped,
            ResidentPause::NotApplicable,
        ] {
            for new_shell in [false, true] {
                let scratch = tempfile::tempdir().unwrap();
                let mut home = ShellHome::shared(scratch.path());
                home.installed = || true;
                let pause = UpdatePause::default();
                let expected = result == ResidentPause::Paused;
                assert_eq!(
                    pause_for_update(
                        &pause,
                        &home,
                        false,
                        || {
                            assert!(pause.active());
                            assert!(!home.update_paused(), "the platform has not paused it yet");
                            Ok(result)
                        },
                        |_| panic!("persisting the pause should succeed"),
                    )
                    .unwrap(),
                    expected
                );
                assert_eq!(pause.active(), expected);
                assert_eq!(home.update_paused(), expected);
                let recovered = std::cell::Cell::new(false);
                let start = || {
                    assert!(!home.update_paused(), "consume the proof before starting");
                    recovered.set(true);
                    Ok(true)
                };
                let outcome = if new_shell {
                    let startup = UpdatePause::for_startup(&home);
                    recover_updated_service(&home, startup.take_inherited(), true, false, start)
                } else {
                    recover_failed_update(&pause, &home, true, false, start)
                };
                assert_eq!(outcome.unwrap(), expected);
                assert_eq!(recovered.get(), expected);
                assert!(!home.update_paused());
                assert!(!recover_updated_service(
                    &home,
                    take_update_pause(&home),
                    true,
                    false,
                    || { panic!("a consumed pause cannot authorize another recovery") }
                )
                .unwrap());
            }
        }
    }

    #[test]
    fn startup_cannot_recover_a_pause_created_after_setup() {
        let scratch = tempfile::tempdir().unwrap();
        let mut home = ShellHome::shared(scratch.path());
        home.installed = || true;
        let startup = UpdatePause::for_startup(&home);
        assert!(pause_for_update(
            &startup,
            &home,
            false,
            || Ok(platform::ResidentPause::Paused),
            |_| panic!("persisting the pause should succeed"),
        )
        .unwrap());

        assert!(
            !recover_updated_service(&home, startup.take_inherited(), true, false, || {
                panic!("startup must not start a service paused by a new update")
            })
            .unwrap()
        );
        assert!(home.update_paused());
        assert!(recover_failed_update(&startup, &home, true, false, || Ok(true)).unwrap());
    }

    #[test]
    fn update_pause_write_failure_puts_back_the_service_immediately() {
        let scratch = tempfile::tempdir().unwrap();
        let home = ShellHome::shared(scratch.path());
        let pause = UpdatePause::default();
        let restored = std::cell::Cell::new(false);
        assert!(!pause_for_update(
            &pause,
            &home,
            false,
            || {
                std::fs::create_dir(scratch.path().join(distribution::UPDATE_PAUSED_MARKER))
                    .unwrap();
                Ok(platform::ResidentPause::Paused)
            },
            |_| {
                assert!(!pause.active());
                assert!(!home.update_paused());
                restored.set(true);
                Ok(true)
            },
        )
        .unwrap());
        assert!(restored.get());
    }

    #[test]
    fn new_shell_keeps_user_stopped_service() {
        let scratch = tempfile::tempdir().unwrap();
        let mut home = ShellHome::shared(scratch.path());
        home.installed = || true;
        home.set_user_stopped(true).unwrap();
        home.set_update_paused(true).unwrap();
        assert!(
            !recover_updated_service(&home, take_update_pause(&home), true, false, || {
                panic!("replacement shell must not start a user-stopped service")
            })
            .unwrap()
        );
        assert!(!home.update_paused());
        assert!(home.user_stopped());

        home.set_user_stopped(false).unwrap();
        home.set_update_paused(true).unwrap();
        assert!(
            recover_updated_service(&home, take_update_pause(&home), true, false, || {
                assert!(
                    !home.update_paused(),
                    "consume the pause receipt before starting"
                );
                Ok(true)
            })
            .unwrap()
        );
        assert!(
            !recover_updated_service(&home, take_update_pause(&home), true, false, || {
                panic!("startup must not retry a consumed update pause")
            })
            .unwrap()
        );
    }

    /// 与官方 DMG 隔离覆盖实测配合，观察生产恢复判据对夹具停止标记的实际处理。
    #[test]
    #[ignore]
    fn manual_isolated_dmg_recovery_preserves_user_stop() {
        let app = std::fs::canonicalize(std::env::var_os("REPRO_APP").unwrap()).unwrap();
        let version = platform::test_support::isolated_update_bundle_version(&app).unwrap();
        let root = app.parent().unwrap();
        let fixture = root.join("fixture-data").canonicalize().unwrap();
        assert_eq!(
            fixture.parent(),
            Some(root),
            "fixture data must stay beside the isolated app"
        );
        let mut home = ShellHome::shared(&fixture);
        home.installed = || true;
        assert!(home.user_stopped(), "the fixture must already be stopped");
        let stop = fixture.join(distribution::USER_STOPPED_MARKER);
        let stop_before = std::fs::read(&stop).unwrap();
        home.set_update_paused(true).unwrap();
        let started = recover_updated_service(&home, take_update_pause(&home), true, false, || {
            panic!("replacement would start a service the user stopped")
        })
        .unwrap();
        assert!(!started);
        assert!(home.user_stopped());
        assert!(!home.update_paused());
        assert_eq!(std::fs::read(&stop).unwrap(), stop_before);
        eprintln!(
            "version={version} user_stopped={} recovery_started={started}",
            home.user_stopped()
        );
    }

    /// #809：外壳自报版本（诊断包）只认 tauri `package_info`——
    /// 它是发布构建经 `--config` 注入、与 daemon 同源的那个号。`CARGO_PKG_VERSION`
    /// 是 Cargo.toml 里的号，发布构建不改它，test tag 时与 daemon 错开。
    #[test]
    fn shell_reports_tauri_package_version_not_cargo_pkg_version() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap();
        let banned = concat!("env!(\"CARGO_PKG", "_VERSION\")");
        assert!(
            !product.contains(banned),
            "外壳生产代码不许再用 {banned} 自报版本——改用 shell_version(app)"
        );
        assert!(product.contains("app.package_info().version.to_string()"));
    }

    // ── I18N-03 (#492)：托盘文案 + keyed 错误 ─────────────────────────

    /// 把一条 keyed 错误按某种语言渲染成整句（前端 errText 的等价物，含
    /// 参数本身是 keyed 错误时的递归）。老测试据此仍能对**中文原文**断言：
    /// 只搬字不改措辞，zh 渲染结果必须和搬迁前的 format! 逐字相同。
    fn render_err(locale: &str, e: &str) -> String {
        // 与前端 errText 同一判据：以 { 开头、能解析、带字符串 key 才算。
        let parsed = e
            .starts_with('{')
            .then(|| serde_json::from_str::<Value>(e).ok())
            .flatten();
        let Some(v) = parsed.filter(|v| v["key"].is_string()) else {
            return e.to_string();
        };
        let key = v["key"].as_str().unwrap_or_default();
        let mut out = tray_text(locale, key);
        for (name, val) in v["params"].as_object().expect("params 必须是对象") {
            let val = render_err(locale, val.as_str().expect("参数值必须是字符串"));
            out = out.replace(&format!("{{{name}}}"), &val);
        }
        out
    }

    /// B10（#1043）：新建库默认目录 =「图片」目录 + 固定英文名，与界面语言
    /// 无关。反证：名字改回「P-Pass 家庭照片库」或随语言取 → 红。
    #[test]
    fn default_library_dir_is_a_fixed_english_name_under_pictures() {
        let pictures = std::path::PathBuf::from("/Users/x/Pictures");
        assert_eq!(
            default_library_dir(Some(pictures.clone())),
            pictures.join("P-Pass Library")
        );
        // 读不到「图片」目录：退回当前目录，名字不变。
        assert_eq!(
            default_library_dir(None),
            std::path::PathBuf::from(".").join("P-Pass Library")
        );
    }

    /// B6（#1043）：只有系统语言明确是中文才用中文，读不到 / 空 / 其他语言一律
    /// 英文。反证：恢复「空串默认中文」→ `None` 与 `""` 两条红。
    #[test]
    fn tray_locale_is_chinese_only_when_the_system_says_so() {
        assert_eq!(tray_locale(None), "en");
        for (lang, want) in [
            ("zh", "zh"),
            ("zh-CN", "zh"),
            ("zh-Hans", "zh"),
            ("zh-Hans-CN", "zh"),
            ("zh_CN.UTF-8", "zh"),
            ("ZH-TW", "zh"),
            ("", "en"),
            ("en", "en"),
            ("en-US", "en"),
            ("en_US.UTF-8", "en"),
            ("ja-JP", "en"),
        ] {
            assert_eq!(tray_locale(Some(lang)), want, "{lang:?}");
        }
    }

    /// DESK-68 (#996)：位置检查必须排在 run() 的最前面——搬数据目录、单实例、
    /// 拉 daemon、写登记都得在它之后，不在正式位置时一样都不能碰。
    #[test]
    fn install_location_gate_runs_before_anything_else() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap();
        let run = &product[product.find("pub fn run() {").expect("run()")..];
        let gate = run
            .find("running_from_install_location()")
            .expect("run() 调位置检查");
        for later in ["migrate_legacy_data_dir()", "tauri::Builder::default()"] {
            let at = run
                .find(later)
                .unwrap_or_else(|| panic!("run() 里应有 {later}"));
            assert!(gate < at, "位置检查必须在 {later} 之前");
        }
        assert!(
            run[..gate].contains("!cfg!(debug_assertions)"),
            "只拦发布版，开发构建不拦"
        );
    }

    /// DESK-68 (#996)：提示文案两种语言都在共享字典里（不是 key 本身）。
    #[test]
    fn install_location_copy_comes_from_the_shared_dictionary() {
        for key in [
            "ui.install_location_required_title",
            "ui.install_location_required",
            "ui.install_location_required_win",
        ] {
            for locale in ["en", "zh"] {
                assert_ne!(tray_text(locale, key), key, "{locale}: {key}");
            }
        }
    }

    #[test]
    fn tray_menu_copy_comes_from_the_shared_dictionary() {
        for (_, key) in TRAY_ITEMS {
            for locale in ["en", "zh"] {
                let text = tray_text(locale, key);
                assert_ne!(text, key, "{locale}.json 缺托盘 key {key}");
                assert!(!text.is_empty(), "{locale}.json 的 {key} 是空串");
            }
        }
        // 中文原文逐字不变；英文不许混进中文。
        let zh: Vec<String> = TRAY_ITEMS.iter().map(|(_, k)| tray_text("zh", k)).collect();
        assert_eq!(
            zh,
            ["打开 P-Pass", "导出诊断包", "停止后台服务", "退出 App"]
        );
        for (_, key) in TRAY_ITEMS {
            let en = tray_text("en", key);
            assert!(
                !en.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c)),
                "托盘英文混进了中文：{key} = {en}"
            );
        }
    }

    /// #550：托盘里有「导出诊断包」，且点击后发出的事件前端真的在听——
    /// 事件名两边各写一份字面量，改了一边另一边就静默失联，这里把两边钉在一起。
    #[test]
    fn tray_export_logs_item_is_wired_to_the_frontend() {
        let ids: Vec<&str> = TRAY_ITEMS.iter().map(|(id, _)| *id).collect();
        assert!(
            ids.contains(&TRAY_EXPORT_LOGS),
            "托盘缺导出诊断包项：{ids:?}"
        );
        let unique: std::collections::HashSet<&str> = ids.iter().copied().collect();
        assert_eq!(unique.len(), ids.len(), "托盘菜单 id 重复：{ids:?}");
        assert_eq!(tray_text("zh", "ui.tray_export_logs"), "导出诊断包");
        assert_eq!(tray_text("en", "ui.tray_export_logs"), "Export Diagnostics");

        let app = include_str!("../../src/App.svelte");
        assert!(
            app.contains(&format!("listen(\"{EVENT_EXPORT_LOGS_REQUESTED}\"")),
            "App.svelte 没有监听 {EVENT_EXPORT_LOGS_REQUESTED}，托盘点了没反应"
        );

        // 菜单必须从 TRAY_ITEMS 整体收集：按下标手写时加了项也进不了菜单，
        // 而上面的断言照样全绿。
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap();
        assert!(
            !product.contains("&tray_items[0]"),
            "托盘菜单又按下标手写了"
        );
    }

    /// 壳里每个 `ui_err("…")` 引用的 key，两份字典都得有——diag 的测试只管
    /// 「注册表 ↔ JSON」，管不到壳实际引用了哪些 key。
    #[test]
    fn every_shell_error_key_is_translated() {
        let mut keys = Vec::new();
        for src in [
            include_str!("lib.rs"),
            include_str!("ipc.rs"),
            include_str!("daemon_cli.rs"),
        ] {
            let product = src.split("#[cfg(test)]").next().unwrap_or(src);
            let mut rest = product;
            // 调用可能被 rustfmt 折成多行：`ui_err(` 之后跳过空白再取字面量。
            while let Some(i) = rest.find("ui_err(") {
                rest = rest[i + "ui_err(".len()..].trim_start();
                let Some(lit) = rest.strip_prefix('"') else {
                    continue; // 函数定义本身（`ui_err(key: &str, …)`）
                };
                let end = lit.find('"').expect("key 的收尾引号");
                keys.push(lit[..end].to_string());
                rest = &lit[end..];
            }
        }
        // 扫描本身失效（比如调用形状变了）时不许空集变绿。
        assert!(keys.len() >= 25, "只扫到 {} 个 ui_err 调用点", keys.len());
        for key in &keys {
            for locale in ["en", "zh"] {
                assert_ne!(tray_text(locale, key), *key, "{locale}.json 缺 {key}");
            }
        }
    }

    #[test]
    fn ui_err_is_the_wire_shape_the_frontend_parses() {
        let inner = ipc::ui_err("ui.err_connect", &[("err", &"refused")]);
        let e = ipc::ui_err(
            "ui.err_register_and_spawn",
            &[("err", &inner), ("spawn_err", &13)],
        );
        let v: Value = serde_json::from_str(&e).unwrap();
        assert!(
            e.starts_with('{'),
            "前端 errText 靠开头的 {{ 认出 keyed 错误：{e}"
        );
        assert_eq!(v["key"], "ui.err_register_and_spawn");
        assert_eq!(v["params"]["spawn_err"], "13");
        // B13：外层这句不再拼参数里的原文（原文只进日志；界面显示由前端取最内层 + 错误代码）。
        assert_eq!(render_err("zh", &e), "后台服务没能启动。请再试一次。");
        assert_eq!(
            render_err("en", &e),
            "The background service couldn't start. Try again."
        );
    }

    /// DESK-28 回归锁：**每一个把窗口拉回来的入口都必须先 unminimize**。
    ///
    /// 判据依据是 #170 的真机实测：窗口最小化时只做 `show()` + `set_focus()`
    /// 恢复不了它（`IsIconic` 仍为 true），补上 `unminimize()` 才行。`show`
    /// 管「隐藏 → 可见」，`unminimize` 管「最小化 → 还原」，两件独立的事。
    ///
    /// 为什么是源码扫描：托盘点击在 CI 里模拟不了（也不在我能驱动的范围内），
    /// 但「这三行必须成组出现」这条约束可以在**任何平台**锁住——包括
    /// ci-desktop 的 ubuntu lane，那是本仓今天唯一会跑的 lane（见 #164）。
    ///
    /// #167 当初只补了托盘左键那一处、漏了右键菜单的「显示」项，就是因为
    /// 没有这样一条门禁。
    #[test]
    fn every_window_restore_unminimizes_first() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        // 判据在运行时拼，避免这段源码自己命中自己（#168 踩过一次）。
        let show = format!("let _ = win.{}();", "show");
        let unmin = format!("win.{}()", "unminimize");

        let lines: Vec<&str> = src.lines().collect();
        let mut checked = 0usize;
        for (n, line) in lines.iter().enumerate() {
            if !line.contains(&show) {
                continue;
            }
            // 往前看几行够了：三步是紧挨着写的（中间只隔注释）。
            let from = n.saturating_sub(8);
            let preceding = lines[from..n].join("\n");
            assert!(
                preceding.contains(&unmin),
                "lib.rs:{} 处把窗口 show 出来但前面没有 unminimize——\
                 窗口被最小化时这里会点了没反应（DESK-28 / #222）。\
                 三步顺序：unminimize -> show -> set_focus。",
                n + 1
            );
            checked += 1;
        }
        // 防恒真式：今天有三处入口（单实例回调、托盘左键、托盘菜单「显示」）。
        // 少于三处说明判据没匹配上，或者有入口被删了——两种都该看一眼。
        assert!(
            checked >= 3,
            "应当至少扫到 3 处窗口恢复入口，实际只扫到 {checked} 处——判据可能失效了"
        );
    }

    // DESK-19 (#168) 的回归锁「桌面壳不得用 console 子系统程序拉起系统 UI」
    // 原先是这里的一条源码扫描测试，只扫本文件、只拦 cmd / powershell。
    // DESK-33 (#325) 起改由 clippy 的 `disallowed-methods`（clippy.toml）
    // 守住：产品代码启动子进程一律走 `platform::command`，Windows 上带
    // CREATE_NO_WINDOW。要拉起系统 UI 仍走 `tauri_plugin_opener`（ShellExecuteExW，
    // 根本不起子进程，见 open_power_settings 的注释）。

    /// DESK-18 契约：左键抬起才开窗口，且 macOS 不开（那边左键出菜单）。
    /// 这四条在任何平台上都跑——托盘点击本身模拟不了，但判定可以。
    #[test]
    fn left_click_up_opens_the_window_off_macos() {
        assert!(tray_left_click_opens_window(
            MouseButton::Left,
            MouseButtonState::Up,
            false
        ));
    }

    #[test]
    fn left_click_does_not_open_on_macos_where_it_shows_the_menu() {
        assert!(!tray_left_click_opens_window(
            MouseButton::Left,
            MouseButtonState::Up,
            true
        ));
    }

    #[test]
    fn right_click_never_opens_the_window() {
        assert!(!tray_left_click_opens_window(
            MouseButton::Right,
            MouseButtonState::Up,
            false
        ));
    }

    /// 按下和抬起各来一个事件；只认 Up，否则一次点击开两次窗口。
    #[test]
    fn button_down_is_ignored_so_one_click_opens_once() {
        assert!(!tray_left_click_opens_window(
            MouseButton::Left,
            MouseButtonState::Down,
            false
        ));
    }

    /// QA-16（#326）：**向导 invoke 的是这一层，测试也必须打这一层**——
    /// 内部函数可以对、命令本体却返回 None / 读错文件 / 被整个摘掉，只有打
    /// 命令本体的测试知道。
    ///
    /// #1043：落点向平台适配器要（`daemon_log_paths().stderr`），测试不写死
    /// 路径、不摆 plist。把适配器算路径用到的环境变量（macOS 的 HOME、Windows
    /// 的 `%LOCALAPPDATA%`/`%APPDATA%`）都指到 tempdir，用完还原；全 crate 没有
    /// 别的测试断言这些变量。
    ///
    /// 反证：`daemon_startup_error()` 体内改成 `None`（或改回读 plist）→ 本测试红。
    #[test]
    fn the_startup_error_command_itself_surfaces_the_daemon_stderr() {
        let tmp = tempfile::tempdir().unwrap();
        let keys = ["HOME", "LOCALAPPDATA", "APPDATA"];
        let saved: Vec<_> = keys.iter().map(|k| (*k, std::env::var_os(k))).collect();
        for k in keys {
            let dir = tmp.path().join(k);
            std::fs::create_dir_all(&dir).unwrap();
            std::env::set_var(k, &dir);
        }
        let a = platform::adapter();
        let err_file = a.daemon_log_paths(&a.data_dir()).stderr;
        let daemon_error =
            "Error: migration: migration 2 was previously applied but is missing in the resolved migrations";
        let got = err_file.as_ref().map(|f| {
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            // 尾部空行 + 前面的正常输出：命令要给出**最后一行非空**的那条。
            std::fs::write(f, format!("starting daemon\n{daemon_error}\r\n\r\n")).unwrap();
            // 命令本体，无参——与渲染进程 `invoke("daemon_startup_error")` 同一条路。
            daemon_startup_error()
        });
        for (k, v) in saved {
            match v {
                Some(v) => std::env::set_var(k, v),
                None => std::env::remove_var(k),
            }
        }
        let Some(err_file) = err_file else {
            return; // 本平台没有 stderr 落点（headless Linux 交给 systemd）。
        };
        assert!(err_file.starts_with(tmp.path()), "{}", err_file.display());
        assert_eq!(
            got.flatten(),
            Some(StartupError {
                key: None,
                detail: daemon_error.to_owned()
            })
        );
    }

    /// #1044：daemon 的 keyed 错误行拆成 key + 原文；不是这个形状的行原样
    /// 当原文、不带 key——壳不靠正则猜原因。
    #[test]
    fn keyed_startup_error_lines_are_split_and_other_lines_pass_through() {
        let keyed = r#"{"error_key":"ui.startup_migration_guidance","detail":"migration: migration 12 was previously applied but is missing in the resolved migrations"}"#;
        assert_eq!(
            parse_startup_error(keyed.to_owned()),
            StartupError {
                key: Some("ui.startup_migration_guidance".into()),
                detail: "migration: migration 12 was previously applied but is missing in the resolved migrations".into(),
            }
        );
        let unkeyed = r#"{"error_key":null,"detail":"boom"}"#;
        assert_eq!(parse_startup_error(unkeyed.to_owned()).key, None);
        let legacy = "Error: migration: migration 2 was previously applied but is missing in the resolved migrations";
        assert_eq!(
            parse_startup_error(legacy.to_owned()),
            StartupError {
                key: None,
                detail: legacy.into()
            }
        );
    }

    #[test]
    fn startup_failure_reads_the_latest_sidecar_stderr_line() {
        let tmp = tempfile::tempdir().unwrap();
        let stderr = tmp.path().join("ppf-daemon.err");
        let daemon_error =
            "Error: migration: migration 2 was previously applied but is missing in the resolved migrations";
        std::fs::write(&stderr, format!("starting daemon\n{daemon_error}\n")).unwrap();
        let paths = platform::DaemonLogPaths {
            stderr: Some(stderr),
            ..Default::default()
        };
        assert_eq!(
            daemon_startup_error_in(&paths).as_deref(),
            Some(daemon_error)
        );
        // 没有落点 / 文件不在：如实 None，不编原因。
        assert_eq!(
            daemon_startup_error_in(&platform::DaemonLogPaths::default()),
            None
        );
        let missing = platform::DaemonLogPaths {
            stderr: Some(tmp.path().join("nope.err")),
            ..Default::default()
        };
        assert_eq!(daemon_startup_error_in(&missing), None);
    }

    /// #1043：服务管理器接的 stdio 只在登记了常驻服务时算数（= 改前「plist 在
    /// 才有路径」）；daemon 自己接的 stderr（Windows）不算服务管理器那对。
    /// 反证：去掉 `service_registered` 判据 → 第二条红；去掉
    /// `stdio_by_service_manager` 判据 → 第三条红。
    #[test]
    fn service_stdio_paths_need_a_registered_service_manager() {
        let launchd = platform::DaemonLogPaths {
            log_file: Some("/d/logs/daemon.log".into()),
            stdout: Some("/h/Library/Logs/p-pass-daemon.log".into()),
            stderr: Some("/h/Library/Logs/p-pass-daemon.err".into()),
            stdio_by_service_manager: true,
        };
        assert_eq!(
            service_stdio_paths(&launchd, true),
            (launchd.stdout.clone(), launchd.stderr.clone())
        );
        assert_eq!(service_stdio_paths(&launchd, false), (None, None));
        let self_captured = platform::DaemonLogPaths {
            stderr: Some(r"C:\d\logs\daemon.err".into()),
            stdio_by_service_manager: false,
            ..launchd.clone()
        };
        assert_eq!(service_stdio_paths(&self_captured, true), (None, None));
    }

    /// 接线：启动时跑对账；换内核先让野生实例退位、再交给服务管理器；手动「立即重启」
    /// 有 LaunchAgent 时也走同一条；一次性 spawn 的日志不再接 null（#732 ③）。
    #[test]
    fn kernel_convergence_is_wired() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap_or(&src);
        let body = |name: &str| {
            let start = product
                .find(&format!("fn {name}("))
                .unwrap_or_else(|| panic!("找不到 fn {name}"));
            let rest = &product[start..];
            rest[..rest.find("\n}\n").expect("函数结尾")].to_string()
        };
        assert!(product.contains("std::thread::spawn(move || startup_reconcile(app));"));
        // #1046：同一条线程先对账登记、再对账内核（登记重写会重启内核，并发会连着重启两次）。
        let startup = body("startup_reconcile");
        let reg = startup
            .find("reconcile_autostart_registration();")
            .expect("先对账登记");
        let kernel = startup
            .find("converge_kernel_on_startup(app);")
            .expect("再对账内核");
        assert!(reg < kernel);
        assert!(
            !product.contains("std::thread::spawn(reconcile_autostart_registration)"),
            "登记对账不许再单开一条与换内核并发的线程"
        );
        assert!(
            product.contains("kernel_convergence_phase,"),
            "查询命令要注册"
        );
        let up = body("bring_up_daemon");
        let retire = up.find("retire_unmanaged_daemon(").expect("先退位野生实例");
        let restart = up
            .find("restart_resident_daemon(kill_running)")
            .expect("再交给服务管理器");
        assert!(retire < restart);
        let manual = body("restart_daemon_process_blocking");
        assert!(manual.contains("if resident_service_available() {"));
        assert!(manual.contains("bring_up_daemon(true)"));
        let oneshot = body("spawn_bundled_daemon_oneshot");
        assert!(oneshot.contains("oneshot_stdio()"));
        assert!(
            !oneshot.contains(".stdout(std::process::Stdio::null())")
                && !oneshot.contains(".stderr(std::process::Stdio::null())"),
            "#732 ③：一次性 spawn 的 stdout/stderr 不许再直接接 null"
        );
    }

    // DAE-04: 版本真的变了 → changed=true（真成功，前端报「已重启」）。
    /// F5（v0.10.3-test.1 回归 W2）：启动类动作收尾时按 status 落状态。答上了就以事实为准——
    /// 重启报错时新 daemon 已就绪、事件流一直连着，没有「新建立」把状态翻回来，窗口卡在
    /// 「启动中」。反证：答上时返回 None（沿用旧行为）⇒ 红。
    #[test]
    fn start_actions_settle_on_the_status_fact() {
        for current in [ServiceState::Starting, ServiceState::Unreachable] {
            assert_eq!(
                state_after_start_action(current, false, true, true),
                Some(ServiceState::Running),
                "动作报错但服务答上了 ⇒ running"
            );
            assert_eq!(
                state_after_start_action(current, true, true, true),
                Some(ServiceState::Running)
            );
        }
        assert_eq!(
            state_after_start_action(ServiceState::Starting, true, false, true),
            None,
            "还在起：交给事件流与宽限期"
        );
        assert_eq!(
            state_after_start_action(ServiceState::Starting, false, false, true),
            Some(ServiceState::Unreachable)
        );
        assert_eq!(
            state_after_start_action(ServiceState::NotConfigured, true, true, false),
            Some(ServiceState::NotConfigured),
            "向导没走完，答上了也不进 running（同 after_connection）"
        );
    }

    /// F5：服务管理器报错、但新实例答上了 ⇒ 不是失败（W2：报「没能启动」时新 daemon 已就绪）。
    #[test]
    fn restart_is_judged_by_whether_the_new_daemon_answers() {
        let e = || Err("ui.err_restart".to_string());
        assert_eq!(restart_verdict(e(), true), Ok(()));
        assert_eq!(restart_verdict(e(), false), e());
        assert_eq!(restart_verdict(Ok(()), false), Ok(()));
    }

    /// F5：三个启动类动作都要按 status 收尾。反证：删掉任一处调用 ⇒ 红。
    #[test]
    fn every_start_action_settles_on_status() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        for f in [
            "start_daemon_now",
            "self_heal_now",
            "restart_daemon_process",
        ] {
            assert!(
                product_fn_body(&src, f).contains("settle_after_start_action("),
                "{f} 收尾没按 status 落状态"
            );
        }
    }

    #[test]
    fn restart_outcome_marks_version_change() {
        let v = restart_outcome(Some("v0.3.3-test.1"), Some("0.3.4"), true);
        assert_eq!(v["changed"], true);
        assert_eq!(v["still_starting"], false);
        assert_eq!(v["old_version"], "v0.3.3-test.1");
        assert_eq!(v["new_version"], "0.3.4");
    }

    // DAE-04: 复活但版本没变 = 磁盘上的服务文件其实没更新——必须报为
    // 未变更，前端明说（Clash Verge Rev #5451 的教训），不假装成功。
    #[test]
    fn restart_outcome_same_version_is_not_a_change() {
        let v = restart_outcome(Some("0.3.3"), Some("0.3.3"), true);
        assert_eq!(v["changed"], false);
        assert_eq!(v["still_starting"], false, "答上了就不是「还在启动」");
    }

    // DAE-04: 杀前 daemon 没在跑（读不到版本）、杀后起来了 → 也算
    // 有进展（前端报「已启动」）。
    #[test]
    fn restart_outcome_starts_an_offline_daemon() {
        let v = restart_outcome(None, Some("0.3.3"), true);
        assert_eq!(v["changed"], true);
        assert_eq!(v["old_version"], Value::Null);
    }

    // DAE-04: 杀后没读到版本 = 无法验证，不算成功（防御分支——轮询
    // 结束已在上游拦掉，这里兜底语义）。
    #[test]
    fn restart_outcome_without_new_version_is_not_verified() {
        let v = restart_outcome(Some("0.3.3"), None, true);
        assert_eq!(v["changed"], false);
        assert_eq!(v["new_version"], Value::Null);
    }

    /// DESK-44 (#606) 的核心判据：**宽限期内 daemon 还没答上**时，
    /// 不许把它报成"失败"——2026-10-03 真机现场就是"假失败真成功"
    /// （12s 固定预算 vs launchd ~10s 重拉节流 + 启动）。必须分开成
    /// `still_starting=true`，让前端说"正在启动中"。
    ///
    /// 反证：把 `still_starting: !answered` 改成 `false`（或把 changed 写成
    /// `!answered → not changed`）→ 本测试必须红。
    #[test]
    fn restart_outcome_not_answered_yet_is_still_starting_not_a_failure() {
        let v = restart_outcome(Some("0.7.5"), None, false);
        assert_eq!(v["changed"], false);
        assert_eq!(
            v["still_starting"], true,
            "没答上 = 还在启动中，不是失败（#606 现场：假失败真成功）"
        );
        // 杀前也没读到、且始终没答上——同样只是"还在启动中"。
        let v2 = restart_outcome(None, None, false);
        assert_eq!(v2["changed"], false);
        assert_eq!(v2["still_starting"], true);
    }

    // MOB-47 安全契约（L2 审查）：授权前校验只认「真实存在的普通文件」。
    // 目录、软链指向的目录、不存在的路径都必须拒绝——asset scope 绝不
    // 放开一个目录层（那会让同一层其它文件可被读取）。
    #[test]
    fn system_photo_open_requires_daemon_confirmation_and_a_regular_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("image.heic");
        std::fs::write(&path, b"fixture").unwrap();
        let legacy = json!({ "path": path });
        assert!(asset_file_from_reply(&legacy, false).is_ok());
        assert!(asset_file_from_reply(&legacy, true).is_err());
        let approved = json!({ "path": path, "photo_open_allowed": true });
        assert_eq!(
            asset_file_from_reply(&approved, true).unwrap(),
            path.canonicalize().unwrap()
        );
        let directory = json!({ "path": dir.path(), "photo_open_allowed": true });
        assert!(asset_file_from_reply(&directory, true).is_err());
    }

    #[test]
    fn validate_asset_file_accepts_only_real_regular_files() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("clip.mp4");
        std::fs::write(&file, b"fake video bytes").unwrap();
        // 存在的普通文件 → 通过，且返回 canonicalized 路径。
        let canon = validate_asset_file(&file).expect("regular file must pass");
        assert!(canon.is_file());
        assert_eq!(canon, file.canonicalize().unwrap());

        // 目录 → 拒绝（这正是提权点：目录授权会让同层文件可读）。
        assert!(validate_asset_file(tmp.path()).is_err());

        // 不存在的路径 → 拒绝。
        assert!(validate_asset_file(&tmp.path().join("missing.mp4")).is_err());
    }

    // ── QA-12 (#212): MOB-47 那条契约，对这台系统能造出的每一种链接 ──
    //
    // 契约：**指向目录的链接必须被拒绝**，哪怕名字叫 `tricky.mp4`。
    // 提权点在于目录授权会让同层文件全都可读。
    //
    // #287 之前这里是三条各带 `#[cfg]` 的用例（Windows junction / Windows
    // 目录符号链接 / unix 符号链接），因为"怎么造一个指向目录的链接"每个
    // 系统不一样。现在那份系统知识搬进了 `platform::test_support`——它本来
    // 就属于那儿（架构红线 B.2），本用例因此一个平台门都不需要。
    //
    // 遍历而不是挑一种：Windows 的 junction 与目录符号链接是**两种不同的
    // 机制**，在 canonicalize 下未必一致，验一种不等于验过了。

    #[test]
    fn validate_asset_file_rejects_every_kind_of_link_to_a_directory() {
        let kinds = platform::test_support::dir_link_kinds();
        assert!(
            !kinds.is_empty(),
            "这台系统一种链接形态都没有？契约将无人验证"
        );

        for (i, kind) in kinds.iter().enumerate() {
            let tmp = tempfile::tempdir().unwrap();
            let dir = tmp.path().join("realdir");
            std::fs::create_dir_all(&dir).unwrap();
            // 名字**刻意**像个视频文件：判据不许靠扩展名放行。
            let link = tmp.path().join(format!("tricky{i}.mp4"));

            match kind.make(&dir, &link) {
                Ok(()) => assert!(
                    validate_asset_file(&link).is_err(),
                    "{} 指向目录却被放行——等于把整个目录授权出去（MOB-47 / #212）",
                    kind.name
                ),
                // 需要特权的形态建不出来 ⇒ 明确跳过并打印原因，绝不静默变绿。
                // （Windows 的目录符号链接要管理员；std 的 symlink_dir 不传
                // SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE，本机实测开了
                // 开发者模式也照样建不出来。）
                Err(e) if kind.may_need_privilege => eprintln!(
                    "SKIP {}: 建链失败（需要特权）：{e}。\
                     其余形态覆盖同一条契约，用例仍然有效。",
                    kind.name
                ),
                // 不需要特权却建不出来 = 真出事了，不许当跳过混过去。
                Err(e) => panic!("{} 不需要特权却建不出来：{e}", kind.name),
            }
        }
    }

    // ── DESK-29 (#268): 探活判据 ─────────────────────────────
    //
    // 起子进程那半要真机验（见 PR 里的 Run 键前后对照）；这里锁的是
    // 「什么才算通过」。改之前唯一的守卫是 `is_file()`，而 **0 字节文件
    // is_file() 返回 true** ——于是一个跑不起来的 daemon 被写进开机自启、
    // 覆盖掉好的那条，向导还报成功。

    /// 本机上能找到的、真的 daemon 产物。找不到就返回 None——
    /// CI 上 `binaries/` 里放的是 0 字节 stub（ci-desktop.yml 的 "Stub sidecar"
    /// 步骤造的），所以那边天然没有。
    fn locate_real_daemon() -> Option<std::path::PathBuf> {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        [
            "binaries/ppf-daemon-x86_64-pc-windows-msvc.exe",
            "binaries/ppf-daemon-x86_64-unknown-linux-gnu",
            "binaries/ppf-daemon-aarch64-apple-darwin",
            "target/debug/ppf-daemon.exe",
            "target/debug/ppf-daemon",
            "target/Helpers/ppf-daemon.app/Contents/MacOS/ppf-daemon",
        ]
        .iter()
        .map(|p| root.join(p))
        .find(|p| {
            std::fs::metadata(p)
                .map(|m| m.is_file() && m.len() > 0)
                .unwrap_or(false)
        })
    }

    /// DESK-29 (#268) E1：0 字节的 sidecar 必须被挡住。
    ///
    /// 直接对着缺陷本身：改之前唯一的守卫是 `is_file()`，而
    /// **0 字节文件 `is_file()` 返回 true** —— 所以它一路通过、被写进开机
    /// 自启、覆盖掉原来那条好的，向导还报成功。下面第一条断言把这个前提
    /// 也锁住了，免得以后有人以为"旧守卫本来就拦得住"。
    #[test]
    fn verify_rejects_a_zero_byte_sidecar() {
        let tmp = tempfile::tempdir().unwrap();
        // 一律带 .exe 后缀：平台 cfg 只许在 crates/platform（arch-check B.2），
        // 本文件不加。Windows 上 spawn 直接被拒（不是有效的
        // Win32 程序），unix 上没有执行位同样被拒——两边都走 Err。
        let fake = tmp.path().join("ppf-daemon.exe");
        std::fs::write(&fake, b"").unwrap();

        assert!(
            fake.is_file(),
            "前提：0 字节文件 is_file() 为真，旧守卫正是这样被绕过的"
        );
        assert_eq!(std::fs::metadata(&fake).unwrap().len(), 0);

        let err = verify_sidecar_runs(&fake).unwrap_err();
        assert!(
            render_err("zh", &err).contains("拒绝运行"),
            "错误信息要说清系统拒绝运行：{err}"
        );
    }

    /// DESK-29 (#268) E1 反证：换成**真的** daemon 必须通过。
    ///
    /// 没有这一条，上面那条可能只是「总是报错」——那样虽然挡住了坏文件，
    /// 也把所有人的开机自启一起挡死了。
    #[test]
    fn verify_accepts_a_real_daemon() {
        let Some(real) = locate_real_daemon() else {
            // 绝不静默变绿：跳过了就把原因打出来。
            eprintln!(
                "⚠️ 跳过 verify_accepts_a_real_daemon：本机找不到非空的 daemon 产物。
                 CI 上 binaries/ 里是 0 字节 stub，所以这条反证只能在有真产物的
                 开发机上跑（本轮已在 Windows 真机跑过，见 PR）。"
            );
            return;
        };
        if let Err(e) = verify_sidecar_runs(&real) {
            panic!("真 daemon 被误判成坏的（{}）：{e}", real.display());
        }
    }

    /// DESK-59 (#876)：托盘必须有名字——Windows 折叠区里认图标、读屏、回归
    /// SOP 用 UI Automation 找托盘，靠的都是它。
    #[test]
    fn the_tray_icon_has_a_tooltip_name() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap_or(&src);
        let builder = product
            .split("TrayIconBuilder::with_id(\"main\")")
            .nth(1)
            .expect("托盘构建处");
        let chain = builder.split(".build(").next().unwrap();
        assert!(
            chain.contains(".tooltip(\"P-Pass\")"),
            "托盘没设 tooltip（#876）"
        );
    }

    /// stop_daemon / start_daemon 本体走真实 adapter，测试里不能调；这里钉
    /// 接线：停止先落标记（在卸 autostart、杀进程之前，且落不下就返回错误），
    /// 启动清标记。
    #[test]
    fn stop_marks_before_touching_the_process_and_start_clears() {
        // 先归一行尾（#297）：Windows 检出可能是 CRLF，下面按 "\n}\n" 找函数结尾。
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let product = src.split("#[cfg(test)]").next().unwrap_or(&src);
        let body = |name: &str| {
            let start = product
                .find(&format!("fn {name}("))
                .unwrap_or_else(|| panic!("找不到 fn {name}"));
            let rest = &product[start..];
            &rest[..rest.find("\n}\n").expect("函数结尾")]
        };
        let stop = body("stop_daemon_now");
        let mark = stop
            .find("ShellHome::current().set_user_stopped(true)?;")
            .expect("stop_daemon_now 必须落「用户主动停止」标记，且失败要返回错误");
        let unregister = stop.find("uninstall_autostart()").expect("卸 autostart");
        let kill = stop.find("stop_bundled_daemon()").expect("杀进程");
        assert!(mark < unregister && mark < kill, "标记必须先于停进程落下");
        // DESK-65 (#957)：撤登记的结果不许丢——真机上 Run 值没删掉、下次开机服务又起来了。
        assert!(
            !stop.contains("let _ = platform::hosting().uninstall_autostart()"),
            "撤销开机自启失败必须报给用户"
        );
        assert!(body("start_daemon_now").contains("ShellHome::current().set_user_stopped(false)?;"));
        // 托盘停止与窗口按钮必须是同一个实现（同一份标记）。
        assert!(product.contains("let result = stop_daemon_now();"));
    }

    /// #1043：`platform_ux` 原样转述适配器的能力，字段名是与 platformUx.js 的
    /// 契约；且注册进了 invoke_handler（漏注册 = 前端拿不到、向导永远不出现）。
    #[test]
    fn platform_ux_forwards_the_adapter_capabilities() {
        let a = platform::adapter();
        let got = platform_ux();
        assert_eq!(got["close_to_tray_hint"], json!(a.close_to_tray_hint()));
        assert_eq!(got["overlay_titlebar"], json!(a.overlay_titlebar()));
        assert_eq!(
            got["sleep_owner"],
            json!(a.sleep_owner().map(platform::SleepOwner::as_str))
        );
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        assert!(
            src.contains("            platform_ux,\n"),
            "platform_ux 未注册进 invoke_handler"
        );
    }

    /// #1059：库目录由壳只读解析，不经 IPC。config 有 data_dir 用它；没配置退回
    /// 平台目录；目录不存在 → keyed 错误（不含路径/系统原文）。
    /// 反证：existing_library_dir 去掉 is_dir 判断 → 第三条红；configured 不读 config → 第一条红。
    #[test]
    fn library_dir_is_read_from_config_without_the_daemon() {
        let platform = tempfile::tempdir().unwrap();
        let lib = tempfile::tempdir().unwrap();
        std::fs::write(
            platform.path().join("config.toml"),
            format!("data_dir = '{}'\n", lib.path().display()),
        )
        .unwrap();
        assert_eq!(
            existing_library_dir(platform.path()).unwrap(),
            lib.path().to_string_lossy()
        );
        let bare = tempfile::tempdir().unwrap();
        assert_eq!(
            existing_library_dir(bare.path()).unwrap(),
            bare.path().to_string_lossy()
        );
        std::fs::write(
            platform.path().join("config.toml"),
            "data_dir = '/definitely/not/here/ppass-1059'\n",
        )
        .unwrap();
        let err = existing_library_dir(platform.path()).unwrap_err();
        let v: Value = serde_json::from_str(&err).unwrap();
        assert_eq!(v["key"], "ui.library_dir_unknown");
        assert!(!err.contains("ppass-1059"), "不许透出路径: {err}");
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        assert!(
            src.contains("            reveal_library,\n"),
            "reveal_library 未注册进 invoke_handler"
        );
    }

    /// #1066：揭示路径由壳用 `Path::join` 拼；`originals` 存在揭示它，没有退回库根。
    /// 反证：改回恒返回库根 → 第一条红；恒返回 `originals`（不判存在）→ 第二条红。
    #[test]
    fn library_reveal_target_prefers_existing_originals() {
        let platform = tempfile::tempdir().unwrap();
        let lib = tempfile::tempdir().unwrap();
        std::fs::write(
            platform.path().join("config.toml"),
            format!("data_dir = '{}'\n", lib.path().display()),
        )
        .unwrap();
        assert_eq!(
            library_reveal_target(platform.path()).unwrap(),
            lib.path().to_string_lossy(),
            "originals 还没建：库根"
        );
        std::fs::create_dir(lib.path().join("originals")).unwrap();
        assert_eq!(
            library_reveal_target(platform.path()).unwrap(),
            lib.path().join("originals").to_string_lossy()
        );
        std::fs::write(
            platform.path().join("config.toml"),
            "data_dir = '/definitely/not/here/ppass-1066'\n",
        )
        .unwrap();
        let err = library_reveal_target(platform.path()).unwrap_err();
        let v: Value = serde_json::from_str(&err).unwrap();
        assert_eq!(v["key"], "ui.library_dir_unknown");
    }

    #[test]
    fn restart_launch_failure_keeps_the_shell_and_logs_the_reason() {
        for (paused, user_stopped, should_restore, recovery_fails) in [
            (true, false, true, false),
            (true, false, true, true),
            (true, true, false, false),
            (false, false, false, false),
        ] {
            let scratch = tempfile::tempdir().unwrap();
            let log = scratch.path().join("desktop.log");
            let mut home = ShellHome::shared(scratch.path());
            home.installed = || true;
            home.set_user_stopped(user_stopped).unwrap();
            home.set_update_paused(paused).unwrap();
            let pause = UpdatePause::default();
            if paused {
                pause.begin();
            }
            let app = tauri::test::mock_builder()
                .manage(ServiceStateManager::new(ServiceState::Running, log.clone()))
                .manage(update_install::PendingUpdate::new(scratch.path()))
                .manage(pause)
                .build(tauri::test::mock_context(tauri::test::noop_assets()))
                .unwrap();
            let handle = app.handle();
            let missing = scratch
                .path()
                .join("private-fixture")
                .join("missing-executable");
            let restored = std::cell::Cell::new(0);
            let target = update_install::prepare_restart(handle).unwrap();
            let error = relaunch_with_recovery(
                handle,
                || {
                    restart_shell_with(
                        handle,
                        target.as_deref(),
                        &missing,
                        true,
                        || Ok(Some(missing.clone())),
                        || {
                            Err(platform::PlatformError::Failed {
                                action: "launchctl kickstart",
                                detail: "exit status: 5".into(),
                            })
                        },
                        || platform::hosting().launch_updated_shell(&missing, &[]),
                    )
                },
                || {
                    recover_failed_update(
                        &handle.state::<UpdatePause>(),
                        &home,
                        true,
                        false,
                        || {
                            assert!(!handle.state::<UpdatePause>().active());
                            assert!(!home.update_paused());
                            restored.set(restored.get() + 1);
                            if recovery_fails {
                                Err("fixture recovery error".into())
                            } else {
                                Ok(true)
                            }
                        },
                    )
                },
            )
            .unwrap_err();
            let wire: Value = serde_json::from_str(&error).unwrap();
            assert_eq!(
                wire["key"],
                if recovery_fails {
                    "ui.update_relaunch_recovery_failed"
                } else {
                    "ui.update_relaunch_failed"
                }
            );
            let recorded = std::fs::read_to_string(log).unwrap();
            assert!(recorded.contains("stage=restart"));
            assert!(recorded.contains("to=unknown result=failed"));
            assert!(recorded.contains("exit status: 5 / direct launch:"));
            assert!(recorded.contains("os error"));
            assert!(!recorded.contains("private-fixture"));
            assert_eq!(
                recorded.contains("background service recovery failed"),
                recovery_fails
            );
            assert!(!recorded.contains("fixture recovery error"));
            assert!(!scratch.path().join("update-restart.json").exists());
            assert!(!handle.state::<UpdatePause>().active());
            assert!(!home.update_paused());
            assert_eq!(home.user_stopped(), user_stopped);
            assert_eq!(restored.get(), usize::from(should_restore));
        }
    }

    #[test]
    fn nsis_marker_must_be_fresh_and_recognizable() {
        let scratch = tempfile::tempdir().unwrap();
        let started = std::time::SystemTime::now() - std::time::Duration::from_secs(1);
        let path = scratch.path().join(UPDATE_FAILED_MARKER);
        std::fs::write(&path, "not-a-failure\nversion=2.0.0\n").unwrap();
        assert!(!installer_failure_since(scratch.path(), started));
        std::fs::write(&path, "install-failed\nversion=3.0.0\nservice=1\n").unwrap();
        assert!(installer_failure_since(scratch.path(), started));
        std::fs::write(&path, "install-failed\r\nservice=0\r\n").unwrap();
        assert!(installer_failure_since(scratch.path(), started));
        std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(started - std::time::Duration::from_secs(1))
            .unwrap();
        assert!(!installer_failure_since(scratch.path(), started));
    }

    /// 接线：`wizard_state` 把判据结果交给前端，且**不再**把拼判据用的三个原料
    /// 递出去（前端拿到就会忍不住再拼一份）。wizard_state() 本体读真实 data dir，
    /// 不在测试里调。
    #[test]
    fn wizard_state_hands_the_verdict_not_the_ingredients() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        let body = product_fn_body(&src, "wizard_state_blocking");
        for ingredient in ["\"configured\":", "\"installed\":", "\"user_stopped\":"] {
            assert!(!body.contains(ingredient), "不许把 {ingredient} 交给前端");
        }
        assert!(
            body.contains("ServiceState::Running"),
            "在线要读 Rust 持有的服务状态"
        );
        // #1115：daemon 在线但未配置 ⇒ 进向导并带上原因，不能落到「服务挂了」的主界面。
        assert!(
            body.contains("\"show_wizard\": unconfigured || show_wizard("),
            "{body}"
        );
        assert!(body.contains("\"unconfigured\": unconfigured"), "{body}");
    }

    #[test]
    fn only_an_explicit_unconfigured_status_counts() {
        assert!(status_is_unconfigured(
            &json!({"unconfigured": true, "version": "1"})
        ));
        for not in [
            json!({"version": "1", "pid": 1}),
            json!({"unconfigured": false}),
            json!({"unconfigured": "true"}),
            json!(null),
        ] {
            assert!(!status_is_unconfigured(&not), "{not}");
        }
    }

    /// UPD-06 (#616)：壳的**登录项**必须在**启动时**写（幂等）。不能等到"要换壳了"
    /// 才写——登录时 launchd 只加载**当时已存在**的 plist，否则这台机器永远等不到
    /// launchd 接管壳，`kickstart` 那条系统路径等于落空。
    ///
    /// 反证：把 setup 里那句 `std::thread::spawn(register_shell_login_item);` 删掉 → 红。
    #[test]
    fn setup_registers_the_shell_login_item() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        assert!(
            src.contains("std::thread::spawn(register_shell_login_item);"),
            "启动时必须登记壳的登录项（否则 launchd 永远接管不到壳）"
        );
        let f = src
            .find("fn register_shell_login_item()")
            .expect("register_shell_login_item 缺失");
        let body: String = src[f..].chars().take(1200).collect();
        assert!(
            body.contains("platform::hosting().register_shell_login_item(&exe)"),
            "DESK-72：怎么登记交给平台层（Windows 也要登记，不能借 launchd 专用的 shell_agent_label 判断）"
        );
        assert!(
            !body.contains("shell_agent_label()"),
            "DESK-72：shell_agent_label 是 launchd 换壳专用，用它当闸门会让 Windows 永远不登记"
        );
        assert!(
            !body.contains("bootstrap"),
            "登记只写 plist、不 bootstrap（RunAtLoad 的 job 一 bootstrap 会立刻再拉一个实例）"
        );
    }

    #[test]
    fn restart_uses_only_the_current_shell_registration_and_falls_back() {
        let app = tauri::test::mock_builder()
            .build(tauri::test::mock_context(tauri::test::noop_assets()))
            .unwrap();
        let exe = std::path::Path::new("new-app");
        let other = std::path::Path::new("old-app");
        let cases = [
            (true, exe, false, &["registration", "kickstart"][..]),
            (
                true,
                exe,
                true,
                &["registration", "kickstart", "launch"][..],
            ),
            (true, other, false, &["registration", "launch"][..]),
            (false, exe, false, &["launch"][..]),
        ];
        for (managed, path, kickstart_fails, expected) in cases {
            let steps = std::cell::RefCell::new(Vec::new());
            let exit = restart_shell_with(
                app.handle(),
                None,
                exe,
                managed,
                || {
                    steps.borrow_mut().push("registration");
                    Ok(Some(path.to_path_buf()))
                },
                || {
                    steps.borrow_mut().push("kickstart");
                    if kickstart_fails {
                        return Err(platform::PlatformError::Failed {
                            action: "launchctl kickstart",
                            detail: "exit status: 1".into(),
                        });
                    }
                    Ok(())
                },
                || {
                    steps.borrow_mut().push("launch");
                    Ok(())
                },
            )
            .unwrap();
            assert_eq!(&*steps.borrow(), expected);
            assert_eq!(exit, expected.last() == Some(&"launch"));
        }
    }

    /// #1044 B13：「装好的壳 ≠ 运行中的壳」按共享的 Rust 语义判（同核心的
    /// test 包与正式包算不同），同版本或读不到都不提示。
    #[test]
    fn pending_shell_version_uses_the_shared_version_rule() {
        assert_eq!(
            pending_shell_version_of(Some("0.9.8".into()), "0.9.7"),
            Some("0.9.8".into())
        );
        assert_eq!(
            pending_shell_version_of(Some("0.9.7".into()), "0.9.7"),
            None
        );
        assert_eq!(pending_shell_version_of(None, "0.9.7"), None);
        assert_eq!(
            pending_shell_version_of(Some("0.9.12".into()), "0.9.12-test.17"),
            Some("0.9.12".into())
        );
    }

    // ══ #1045：config 与诊断包的写者是 daemon，壳只调子命令 ══════════════
    //
    // 判据本身（退出码 / stdout 形状）在 `daemon_cli::tests`；写入语义（模板、
    // 归一、校验、合并）在 daemon `tests/config_cli.rs`。这里只钉「接线」：三个
    // 命令各自走对子命令，且壳里没有第二条写 config / 打包诊断的路径。
    // G4（tools/arch-check.sh）是同一条约束的门禁版，这条是编译进 cargo test
    // 的快速版。

    /// #1246 接线：壳里三条「以用户身份拉 daemon」的退路，都先过
    /// `user_daemon_fallback_allowed` 这道门，门在 spawn 之前。
    /// 反证：任一处去掉这道门（或挪到 spawn 之后）→ 对应断言红。
    #[test]
    fn service_account_daemons_are_never_spawned_as_the_user() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        for (func, spawn) in [
            ("bring_up_daemon", "spawn_bundled_daemon_oneshot()"),
            ("start_resident", "// Fall back to a one-shot spawn"),
            ("configure_library", "daemon_cli::with_oneshot_daemon("),
        ] {
            let body = product_fn_body(&src, func);
            let gate = body
                .find("user_daemon_fallback_allowed(platform::hosting().service_mode())")
                .unwrap_or_else(|| panic!("{func}：没有服务形态的门"));
            let at = body
                .find(spawn)
                .unwrap_or_else(|| panic!("{func}：找不到退路 {spawn}"));
            assert!(gate < at, "{func}：门必须在以用户身份拉 daemon 之前");
        }
    }

    fn product_fn_body<'a>(src: &'a str, name: &str) -> &'a str {
        let product = src.split("#[cfg(test)]").next().unwrap();
        let start = product
            .find(&format!("fn {name}("))
            .unwrap_or_else(|| panic!("找不到 fn {name}"));
        let rest = &product[start..];
        let end = rest.find("\n}\n").expect("函数结尾");
        &rest[..end]
    }

    #[test]
    fn config_and_diag_commands_only_go_through_the_daemon() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        for (cmd, call) in [
            ("write_config", "configure_library_off_main("),
            ("set_library_dir", "configure_library_off_main("),
            (
                "configure_library_off_main",
                "configure_library(&library_dir)",
            ),
            ("configure_library", "\"config.set_library\""),
            ("export_logs_bundle_blocking", "daemon_cli::diag_export("),
        ] {
            let body = product_fn_body(&src, cmd);
            assert!(body.contains(call), "{cmd} 必须调 {call}：{body}");
            for forbidden in ["fs::write", "create_dir", "OpenOptions", "zip::"] {
                assert!(
                    !body.contains(forbidden),
                    "{cmd} 不许自己 {forbidden}（config / 诊断包只有 daemon 写）"
                );
            }
        }
        // 向导的生效顺序不变：先探活再注册（DESK-29），探活走机读契约。
        assert!(
            product_fn_body(&src, "verify_sidecar_runs").contains("daemon_cli::probe_version("),
            "探活必须走 --version --json"
        );
    }

    /// #1918（方案 A）：桌面壳发出的 `config.set_library` 与 `library.relocate` 请求都必须
    /// 附带 `user_dirs`（由主人进程调 `UserDirFacts::for_current_user()` 取得），否则
    /// Windows 服务形态下会被 daemon 按 `ui.err_library_user_dirs` 拒绝。
    /// 反证：从 `set_library_params` 或 `relocate_library_params` 去掉 `user_dirs` ⇒ 红。
    #[test]
    fn library_location_ipc_requests_carry_owner_user_dirs() {
        let set_params = set_library_params("/tmp/example-library");
        assert_eq!(set_params["library"], "/tmp/example-library");
        let parsed_set: platform::UserDirFacts =
            serde_json::from_value(set_params["user_dirs"].clone())
                .expect("config.set_library 必须携带合法的 user_dirs");
        assert!(
            parsed_set.selection_ready(),
            "桌面主人进程取出的 user_dirs 必须就绪：{parsed_set:?}"
        );

        let reloc_params = relocate_library_params(std::path::Path::new("/tmp/new-library"), true);
        assert_eq!(reloc_params["target"], "/tmp/new-library");
        assert_eq!(reloc_params["dry_run"], true);
        let parsed_reloc: platform::UserDirFacts =
            serde_json::from_value(reloc_params["user_dirs"].clone())
                .expect("library.relocate 必须携带合法的 user_dirs");
        assert!(
            parsed_reloc.selection_ready(),
            "relocate 携带的 user_dirs 必须就绪：{parsed_reloc:?}"
        );

        let src = include_str!("lib.rs").replace("\r\n", "\n");
        assert!(
            product_fn_body(&src, "configure_library").contains("set_library_params("),
            "configure_library 必须通过 set_library_params 构造请求体"
        );
        assert!(
            product_fn_body(&src, "relocate_library").contains("relocate_library_params("),
            "relocate_library 必须通过 relocate_library_params 构造请求体"
        );
    }

    // ── #1063：安装失败标记（安装器写、新壳读、用户处理后清）────────────

    #[test]
    fn update_failure_marker_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(
            read_update_failure_at(dir.path()),
            UpdateFailureState::default(),
            "没有标记 = 没有失败"
        );

        std::fs::write(
            dir.path().join(UPDATE_FAILED_MARKER),
            "install-failed\nversion=0.10.1-dev.1012\nservice=1\n",
        )
        .unwrap();
        let got = read_update_failure_at(dir.path());
        assert!(got.failed);
        assert_eq!(got.version.as_deref(), Some("0.10.1-dev.1012"));
        assert!(got.service_restored);

        clear_update_failure_at(dir.path()).unwrap();
        assert!(!read_update_failure_at(dir.path()).failed, "清掉后不再提示");
        // 幂等：没有标记时再清一次也算成功。
        clear_update_failure_at(dir.path()).unwrap();
    }

    #[test]
    fn update_failure_marker_rejects_garbage_and_service_zero() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(UPDATE_FAILED_MARKER), "hello\nversion=\n").unwrap();
        assert_eq!(
            read_update_failure_at(dir.path()),
            UpdateFailureState::default(),
            "首行不是 install-failed 就当没有失败"
        );

        std::fs::write(
            dir.path().join(UPDATE_FAILED_MARKER),
            "install-failed\nversion=\nservice=0\n",
        )
        .unwrap();
        let got = read_update_failure_at(dir.path());
        assert!(got.failed);
        assert_eq!(got.version, None, "空版本不进横幅");
        assert!(!got.service_restored, "service=0 = 用户停过，没恢复");
    }

    /// 安装器脚本和壳的契约：失败回调必须恢复服务、写标记，而且静默安装
    /// 不弹对话框（提示留给下次启动的横幅）。
    #[test]
    fn installer_hooks_fail_recovery_contract() {
        let hooks = include_str!("../windows/installer-hooks.nsh");
        for needle in [
            "Function .onInstFailed",
            "Function UpdateFailureRecover",
            "Call UpdateFailureRecover",
            "--version --json",
            "${StrStr}",
            "update-failed",
            // #1167：「用户停过」读 ProgramData 的 wanted-state；失败标记写进 ProgramData
            // 并单独授 Users 读 + 删。
            "FileOpen $2 \"${PPASS_DATA}\\wanted-state\" r",
            "StrCpy $R5 \"${PPASS_DATA}\\update-failed\"",
            "\"*S-1-5-32-545:(R,D)\"",
            "\"$SYSDIR\\sc.exe\" start \"${PPASS_SERVICE}\"",
            "\"$SYSDIR\\sc.exe\" create \"${PPASS_SERVICE}\"",
            "${IfNot} ${Silent}",
        ] {
            assert!(hooks.contains(needle), "installer-hooks.nsh 缺 {needle}");
        }
        // #1167 反证：提权安装器不许再读写 $LOCALAPPDATA 里的停止标记（那是提权管理员的
        // profile，不是主人的）。
        assert!(
            !hooks.contains("$LOCALAPPDATA\\com.hawkeyexb.ppass.desktop\\desktop-user-stopped"),
            "安装器又去读提权账户自己的 desktop-user-stopped 了"
        );
    }

    /// #1640：覆盖安装期间不许让 SCM 的失败恢复插进来，装完也不许只 `sc start` 就收工。
    ///
    /// 真机上是这么红的：PREINSTALL 的 `taskkill /F` 杀服务自己的进程 → SCM 按
    /// `restart/5000` 把还没被替换的旧 daemon 拉起来 → 文件换完它还在跑 →
    /// POSTINSTALL 只校验磁盘文件版本、`sc start` 对运行中的服务是空操作 →
    /// 用户一直跑旧版本。
    ///
    /// 反证：把 `sc failure … actions= ""` 挪到 taskkill 之后、把 POSTINSTALL 退回只
    /// `sc start`、或删掉起服务后的 wanted-state + RUNNING 校验，本测试红。
    #[test]
    fn installer_stops_service_before_touching_files_and_checks_the_restart() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let macro_body = |name: &str| -> &str {
            let start = hooks
                .find(&format!("!macro {name}"))
                .unwrap_or_else(|| panic!("installer-hooks.nsh 缺 {name}"));
            let end = hooks[start..].find("!macroend").expect("宏没有 !macroend");
            &hooks[start..start + end]
        };

        let pre = macro_body("NSIS_HOOK_PREINSTALL");
        let clear = pre
            .find("sc.exe\" failure \"${PPASS_SERVICE}\" reset= 0 actions= \"\"")
            .expect("#1640：PREINSTALL 没清空失败恢复");
        let pre_stop = pre.find("sc.exe\" stop").expect("PREINSTALL 没停服务");
        let pre_wait = pre
            .find("ppass_pre_wait_stopped")
            .expect("#1640：停完要等真的到 STOPPED 再动文件");
        let kill = pre
            .find("taskkill.exe\" /F /IM ppf-daemon.exe")
            .expect("PREINSTALL 没有 taskkill daemon");
        // 顺序即保证：先清空失败恢复（taskkill 才不会被 SCM 当成崩溃又拉起来），
        // 再停服务、等 STOPPED，最后才 taskkill 兜底。
        assert!(clear < pre_stop, "#1640：清空失败恢复必须在停服务之前");
        assert!(pre_stop < pre_wait, "#1640：停服务之后要等 STOPPED");
        assert!(pre_wait < kill, "#1640：等 STOPPED 必须在 taskkill 之前");

        // POSTINSTALL：stop → 等 STOPPED → start。不停掉旧进程就 start，
        // 对一个已在运行的服务是空操作，「文件新、进程旧」就留在用户机器上。
        let post = macro_body("NSIS_HOOK_POSTINSTALL");
        let stop = post
            .find("sc.exe\" stop")
            .expect("#1640：POSTINSTALL 没先停");
        let stopped = post
            .find("ppass_wait_stopped")
            .expect("#1640：POSTINSTALL 没等 STOPPED");
        let start = post.find("sc.exe\" start").expect("POSTINSTALL 没启动服务");
        assert!(
            stop < stopped && stopped < start,
            "顺序必须是 stop → 等 STOPPED → start"
        );

        // 起完必须有校验，而且要看 wanted-state：用户停过的机器上 daemon 启动即退出，
        // 不能把「没在跑」判成失败；其余机器必须起到 RUNNING。
        let wanted = post
            .find("wanted-state")
            .expect("#1640：起完的校验必须先看 wanted-state");
        let running = post
            .find("\"RUNNING\"")
            .expect("#1640：起完没核对服务真的 RUNNING");
        let delete_marker = post
            .find("Delete \"${PPASS_DATA}\\update-failed\"")
            .expect("POSTINSTALL 没有清理失败标记");
        assert!(start < wanted, "wanted-state 的判断必须在 start 之前拿到");
        assert!(start < running, "RUNNING 核对必须在 start 之后");
        assert!(
            running < delete_marker,
            "#1640：RUNNING 核对之前不许删失败标记（起不来也当成功就是误放行）"
        );
    }

    /// `sc create` 的 binPath 内层引号必须转义成 `\"`：nsExec 原样交给 CreateProcess，
    /// 裸引号会让 `C:\Program Files\...` 在空格处被拆开，sc 返回 1639、服务没建出来（#1167
    /// 真机复现）。反证：换回 `binPath= "$\"$INSTDIR\ppf-daemon.exe$\" --service"`，本测试红。
    #[test]
    fn service_create_escapes_the_quoted_binary_path() {
        let hooks = include_str!("../windows/installer-hooks.nsh");
        let line = hooks
            .lines()
            .find(|l| l.contains("sc.exe\" create \"${PPASS_SERVICE}\""))
            .expect("installer-hooks.nsh 缺服务 create");
        assert!(
            line.contains(r#"binPath= "\"$INSTDIR\ppf-daemon.exe\" --service""#),
            "binPath 的内层引号没转义：{line}"
        );
        assert!(
            !line.contains("$\\\""),
            "binPath 又用了裸引号 $\\\"：{line}"
        );
    }

    /// ProgramData 位置必须运行时读 %ProgramData%：NSIS 没有 `$PROGRAMDATA` 常量，写了只得到
    /// warning 6000 和一串字面文字，安装器的 icacls 全部「路径不存在」（#1167 真机复现）。
    /// 用到 `${PPASS_DATA}` 的两个入口（POSTINSTALL、UpdateFailureRecover）都必须先解析它。
    /// 反证：换回 `!define PPASS_DATA "$PROGRAMDATA\P-Pass"`，本测试红。
    #[test]
    fn programdata_dir_is_resolved_from_the_environment() {
        // Windows 上 git 检出是 CRLF：按行首尾比对之前先统一换行。
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let define = hooks
            .lines()
            .find(|l| l.starts_with("!define PPASS_DATA"))
            .expect("installer-hooks.nsh 缺 PPASS_DATA");
        assert_eq!(define, r#"!define PPASS_DATA "$PPassDataDir""#);
        assert!(hooks.contains(r#"ReadEnvStr $PPassDataDir "ProgramData""#));
        for entry in [
            "!macro NSIS_HOOK_POSTINSTALL\n",
            "Function UpdateFailureRecover\n",
        ] {
            let at = hooks
                .find(entry)
                .unwrap_or_else(|| panic!("缺入口 {entry}"));
            assert!(
                hooks[at + entry.len()..].starts_with("  !insertmacro PPassResolveDataDir\n"),
                "{entry} 没有先解析 ProgramData 位置"
            );
        }
    }

    /// ProgramData 目录属主必须设为 Administrators：`CreateDirectory` 的属主是提权进程的
    /// 属主（触发 UAC 的用户），而 daemon 启动核对 `windows_programdata::ProgramDataDir::verify`
    /// 要求属主是 Administrators 或服务账户——不设的话全新安装后服务直接拒绝启动（#1608）。
    /// 反证：删掉 installer-hooks.nsh 里的 `/setowner` 行，本测试红。
    #[test]
    fn programdata_dir_owner_is_set_to_administrators() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let start = hooks
            .find("!macro PPassPrepareDataDir")
            .expect("缺 PPassPrepareDataDir 宏");
        let end = hooks[start..]
            .find("!macroend")
            .expect("PPassPrepareDataDir 没有结束");
        let body = &hooks[start..start + end];
        let create = body
            .find("CreateDirectory \"${PPASS_DATA}\"")
            .expect("缺 CreateDirectory");
        let setowner = body
            .find(r#""$SYSDIR\icacls.exe" "${PPASS_DATA}" /setowner *S-1-5-32-544"#)
            .expect("缺 /setowner（#1608：全新安装后服务起不来的根因）");
        let dacl = body
            .find(r#""$SYSDIR\icacls.exe" "${PPASS_DATA}" /inheritance:r"#)
            .expect("缺 /inheritance:r");
        assert!(create < setowner, "必须先建目录再设属主");
        assert!(setowner < dacl, "必须先设属主再收紧 DACL");
    }

    /// §5.3：库目录设为私有失败时，库位置**不**提交给 daemon（`config.set_library` /
    /// `library.relocate` 都不调），错误带着原因回到界面。反证：改回 `let _ = grant(..)` 后照常
    /// 提交 ⇒ `submitted` 变真，红。
    #[test]
    fn library_private_failure_does_not_submit_and_reaches_the_ui() {
        let submitted = std::cell::Cell::new(false);
        let err = private_library_then(
            std::path::Path::new("/somewhere"),
            |_| {
                Err(platform::PlatformError::Failed {
                    action: "grant_photo_dir",
                    detail: "目录不归当前用户所有".into(),
                })
            },
            || {
                submitted.set(true);
                Ok(())
            },
        )
        .expect_err("设置失败必须报错");
        assert!(!submitted.get(), "设置失败后不许再提交库位置");
        let v: serde_json::Value = serde_json::from_str(&err).expect("keyed 错误");
        assert_eq!(v["key"], "ui.err_library_private_failed");
        assert!(
            v["params"]["err"]
                .as_str()
                .is_some_and(|e| e.contains("目录不归当前用户所有")),
            "原因要带给界面：{err}"
        );
    }

    /// 预览没有副作用：一次都不改权限；daemon 读不到目标时（`non_empty: null`）由主人补判，
    /// daemon 给了确定答案就照用。反证：预览前调一次 grant ⇒ `granted` 非空，红。
    #[test]
    fn relocate_preview_changes_no_permissions_and_fills_unknown_contents() {
        let granted = std::cell::RefCell::new(Vec::<std::path::PathBuf>::new());
        let grant = |d: &std::path::Path| {
            granted.borrow_mut().push(d.to_path_buf());
            Ok(platform::LibraryDirGrant::Granted)
        };
        let home = tempfile::tempdir().unwrap();
        let full = home.path().join("full");
        std::fs::create_dir(&full).unwrap();
        std::fs::write(full.join("mine.txt"), b"x").unwrap();
        let litter = home.path().join("litter");
        std::fs::create_dir(&litter).unwrap();
        std::fs::write(litter.join(".DS_Store"), b"x").unwrap();
        let cur = home.path().join("current");
        std::fs::create_dir(&cur).unwrap();

        let unknown = || Ok(json!({ "to": "x", "non_empty": null, "adopt": false }));
        let got = relocate_steps(&full, Some(&cur), true, &grant, unknown).unwrap();
        assert_eq!(got["non_empty"], true, "主人看得到文件夹里的东西");
        let got = relocate_steps(&litter, Some(&cur), true, &grant, unknown).unwrap();
        assert_eq!(got["non_empty"], false, ".DS_Store 不算");
        let missing = home.path().join("missing");
        let got = relocate_steps(&missing, Some(&cur), true, &grant, unknown).unwrap();
        assert_eq!(got["non_empty"], false);
        let known = || Ok(json!({ "to": "x", "non_empty": false, "adopt": false }));
        let got = relocate_steps(&full, Some(&cur), true, &grant, known).unwrap();
        assert_eq!(got["non_empty"], false, "daemon 有确定答案就照用");
        assert!(
            granted.borrow().is_empty(),
            "预览改了权限：{:?}",
            granted.borrow()
        );
    }

    /// 确认搬迁：先旧库、再新位置设为私有，然后才交给 daemon；旧库设不了 ⇒ 不搬、错误到界面。
    /// 反证：去掉对旧库的设置 ⇒ 顺序断言红；设置失败仍调 daemon ⇒ `called` 红。
    #[test]
    fn relocate_confirm_makes_old_and_new_private_before_moving() {
        let home = tempfile::tempdir().unwrap();
        let cur = home.path().join("current");
        std::fs::create_dir(&cur).unwrap();
        let target = home.path().join("target");
        let order = std::cell::RefCell::new(Vec::<String>::new());
        let grant = |d: &std::path::Path| {
            order
                .borrow_mut()
                .push(d.file_name().unwrap().to_string_lossy().into_owned());
            Ok(platform::LibraryDirGrant::Granted)
        };
        relocate_steps(&target, Some(&cur), false, &grant, || {
            order.borrow_mut().push("daemon".into());
            Ok(json!({ "to": "x" }))
        })
        .unwrap();
        assert_eq!(*order.borrow(), vec!["current", "target", "daemon"]);

        let called = std::cell::Cell::new(false);
        let failing = |d: &std::path::Path| {
            if d.ends_with("current") {
                Err(platform::PlatformError::Failed {
                    action: "grant_photo_dir",
                    detail: "有 1 个文件或文件夹的权限改不了：x.jpg".into(),
                })
            } else {
                Ok(platform::LibraryDirGrant::Granted)
            }
        };
        let err = relocate_steps(&target, Some(&cur), false, &failing, || {
            called.set(true);
            Ok(json!({}))
        })
        .expect_err("旧库设不了必须中止");
        assert!(!called.get(), "设置失败后不许再交给 daemon 搬");
        assert!(err.contains("x.jpg"), "{err}");

        // 旧库不存在（照片库找不到、只改指向）：只设新位置。
        order.borrow_mut().clear();
        relocate_steps(
            &target,
            Some(&home.path().join("gone")),
            false,
            &grant,
            || Ok(json!({})),
        )
        .unwrap();
        assert_eq!(*order.borrow(), vec!["target"]);
    }

    /// 设好了、本形态不需要、卷没有权限可设——三种都照常提交。
    #[test]
    fn library_private_ok_outcomes_submit() {
        for outcome in [
            platform::LibraryDirGrant::Granted,
            platform::LibraryDirGrant::NotApplicable,
            platform::LibraryDirGrant::SkippedNoAcl {
                file_system: "exFAT".into(),
            },
        ] {
            let submitted = std::cell::Cell::new(false);
            private_library_then(
                std::path::Path::new("/somewhere"),
                |_| Ok(outcome.clone()),
                || {
                    submitted.set(true);
                    Ok(())
                },
            )
            .expect("ok");
            assert!(submitted.get(), "{outcome:?} 应照常提交");
        }
    }

    /// 服务特权收窄：`sc privs` 在注册服务的宏里、在 `sc create` 的 `${If}` 分支之外
    /// （覆盖升级、应用内更新也重新声明），名单与 daemon 启动核对的白名单完全一致。
    /// 反证：把 privs 挪进 create 分支、删掉这一行、或名单里多/少一项，本测试红。
    #[test]
    fn installer_narrows_service_privileges_outside_create_branch() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let start = hooks
            .find("!macro PPassRegisterService\n")
            .expect("缺 PPassRegisterService 宏");
        let end = start + hooks[start..].find("!macroend").expect("宏没有结束");
        let block = &hooks[start..end];
        let lines: Vec<&str> = block.lines().map(str::trim).collect();
        let privs: Vec<usize> = lines
            .iter()
            .enumerate()
            .filter(|(_, l)| l.contains("sc.exe\" privs \"${PPASS_SERVICE}\""))
            .map(|(i, _)| i)
            .collect();
        assert_eq!(privs.len(), 1, "注册服务时必须恰好声明一次 sc privs");
        let at = privs[0];
        // 所在的 ${If} 嵌套层数必须是 0（不在任何分支里）。
        let depth = lines[..at].iter().fold(0i32, |d, l| {
            if l.starts_with("${If}") {
                d + 1
            } else if l.starts_with("${EndIf}") {
                d - 1
            } else {
                d
            }
        });
        assert_eq!(depth, 0, "sc privs 落进了 ${{If}} 分支：升级安装不会执行");
        let create = lines
            .iter()
            .position(|l| l.contains("sc.exe\" create \"${PPASS_SERVICE}\""))
            .expect("缺 sc create");
        assert!(
            create < at,
            "sc privs 必须在 sc create 之后（服务要先存在）"
        );
        let listed: Vec<&str> = lines[at]
            .rsplit_once("\"${PPASS_SERVICE}\" ")
            .expect("privs 行形状不对")
            .1
            .trim_end_matches('\'')
            .split('/')
            .collect();
        assert_eq!(listed, platform::SERVICE_PRIVILEGE_ALLOWLIST);
        // 注册服务之后才起服务：本次安装启动的服务就已经是收窄后的令牌。
        let post = hooks
            .find("!macro NSIS_HOOK_POSTINSTALL")
            .expect("缺 POSTINSTALL");
        let post = &hooks[post..];
        let reg = post
            .find("!insertmacro PPassRegisterService")
            .expect("没注册服务");
        let start_svc = post
            .find("sc.exe\" start \"${PPASS_SERVICE}\"")
            .expect("没起服务");
        assert!(reg < start_svc, "必须先声明特权再起服务");
    }

    /// t2-4：每次安装 / 升级都调一次照片库私有化（每个库根只强制一次，由 platform 判）——在
    /// POSTINSTALL 版本复查通过的分支里、起服务之前，不在「首次注册服务」的分支里（否则升级不执行）。
    /// 反证：删掉这一行、挪进 PPassRegisterService 的 `${If}`、或挪到 `sc start` 之后，本测试红。
    #[test]
    fn installer_privatizes_the_library_on_every_install_before_starting_the_service() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let post = &hooks[hooks
            .find("!macro NSIS_HOOK_POSTINSTALL")
            .expect("缺 POSTINSTALL")..];
        let post = &post[..post.find("!macroend").expect("宏没有结束")];
        let line = "\"$INSTDIR\\ppf-daemon.exe\" library privatize";
        assert_eq!(hooks.matches(line).count(), 1, "恰好调用一次");
        let at = post.find(line).expect("POSTINSTALL 里没有收紧照片库");
        let prepared = post
            .find("!insertmacro PPassPrepareDataDir")
            .expect("没准备目录");
        let start_svc = post
            .find("sc.exe\" start \"${PPASS_SERVICE}\"")
            .expect("没起服务");
        let recover = post.find("Call UpdateFailureRecover").expect("缺失败分支");
        let else_at = post.find("${Else}").expect("缺成功分支");
        assert!(
            recover < else_at && else_at < at,
            "必须在版本复查通过的分支里"
        );
        assert!(
            prepared < at && at < start_svc,
            "必须在准备目录之后、起服务之前"
        );
    }

    /// 服务 DACL：交互用户只能查询/启停；Administrators 必须保留删除（SD）与改权限
    /// （WD/WO），否则卸载器以管理员跑的 `sc delete` 被拒、服务永久残留（#1063）。
    /// 反证：把 BA 换回 `CCLCSWRPWPDTLOCRRC`，本测试红。
    #[test]
    fn service_dacl_keeps_admin_delete_and_limits_interactive_users() {
        let hooks = include_str!("../windows/installer-hooks.nsh");
        let line = hooks
            .lines()
            .find(|l| l.contains("sc.exe\" sdset \"${PPASS_SERVICE}\""))
            .expect("installer-hooks.nsh 缺服务 sdset");
        let rights = |sid: &str| -> String {
            let tail = format!(";;;{sid})");
            let end = line
                .find(&tail)
                .unwrap_or_else(|| panic!("sdset 缺 {sid} 的 ACE"));
            let start = line[..end].rfind("(A;;").expect("ACE 形状不对") + 4;
            line[start..end].to_string()
        };
        let has = |r: &str, right: &str| r.as_bytes().chunks(2).any(|c| c == right.as_bytes());
        let ba = rights("BA");
        for right in ["SD", "WD", "WO", "RP", "WP"] {
            assert!(has(&ba, right), "Administrators 缺 {right}：{ba}");
        }
        let iu = rights("IU");
        for right in ["RP", "WP", "LC"] {
            assert!(has(&iu, right), "交互用户缺 {right}：{iu}");
        }
        for right in ["SD", "WD", "WO", "DC"] {
            assert!(!has(&iu, right), "交互用户不该有 {right}：{iu}");
        }
    }

    /// #1075：安装/卸载都要先关壳、再停 daemon，否则壳会在两次 taskkill
    /// 之间把 daemon 自愈拉回来（安装时还会让文件替换失败）。反证：换回
    /// daemon 在前，本测试红。
    #[test]
    fn install_and_uninstall_kill_shell_before_daemon() {
        let hooks = include_str!("../windows/installer-hooks.nsh");
        for name in ["NSIS_HOOK_PREINSTALL", "NSIS_HOOK_PREUNINSTALL"] {
            let marker = format!("!macro {name}");
            let start = hooks
                .find(&marker)
                .unwrap_or_else(|| panic!("{name} 宏缺失"));
            let end = start
                + hooks[start..]
                    .find("!macroend")
                    .unwrap_or_else(|| panic!("{name} 宏没有结束"));
            let block = &hooks[start..end];
            let shell = block.find("p-pass-desktop.exe").expect("没有杀壳");
            let daemon = block.find("ppf-daemon.exe").expect("没有杀 daemon");
            assert!(
                shell < daemon,
                "{name} 必须先杀 p-pass-desktop 再杀 ppf-daemon（#1075）"
            );
            assert_eq!(
                block.matches("ppf-daemon.exe").count(),
                2,
                "{name} 的 daemon 要补杀一次，盖住壳退出前的短窗口"
            );
        }
    }

    /// #1817（owner 技术定案 2026-11-17）：安装失败且一次 `sc start` 起不来时，安装器
    /// 注册限时恢复任务 P-PassUpdateRecovery（Task Scheduler，SYSTEM/Highest）。安全
    /// 性质静态锁在 installer-hooks.nsh 上：
    ///   - 注册只能发生在 wanted-state「用户停过」核对之后、且只在「没停过」分支里；
    ///   - 任务动作用 PowerShell try/catch：命中 stopped 或读取 wanted-state 失败都先删任务
    ///     并 return，绝不进入 sc start；不能用“没匹配到”冒充“读成功且用户没停过”；
    ///   - 有界：1 分钟首触发、每 1 分钟重试、RepetitionDuration 10 分钟、ExecutionTimeLimit
    ///     2 分钟、IgnoreNew 防重叠、DeleteExpiredTaskAfter 1 分钟让耗尽的任务自删，
    ///     电池供电也允许恢复，绝不形成永久自启；
    ///   - SYSTEM 身份的动作要能读到 wanted-state：目录白名单不许动（daemon 会核对），
    ///     只给这一个文件补 SYSTEM 只读。
    ///
    /// 反证：删掉 try/catch 或读取失败 return、去掉任一时限/电池放行、把注册挪到 stopped
    /// 核对之前，本测试红。
    #[test]
    fn update_recovery_task_respects_the_user_stop_choice() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        assert!(
            hooks.contains(r#"!define PPASS_RECOVERY_TASK "P-PassUpdateRecovery""#),
            "缺限时恢复任务名常量"
        );

        // UpdateFailureRecover：wanted-state 先读；注册只在「没停过」分支、起不来之后。
        let start = hooks
            .find("Function UpdateFailureRecover")
            .expect("缺 UpdateFailureRecover");
        let end = start + hooks[start..].find("\nFunctionEnd").expect("函数没有结束");
        let recover = &hooks[start..end];
        let wanted = recover
            .find(r#"FileOpen $2 "${PPASS_DATA}\wanted-state" r"#)
            .expect("失败路径没读 wanted-state");
        let stopped = recover
            .find(r#"${StrStr} $R7 "$R6" "stopped""#)
            .expect("没有判 stopped");
        let not_stopped = recover[stopped..]
            .find("${If} $R7 == \"\"")
            .map(|at| stopped + at)
            .expect("没有「没停过」分支");
        let call_at = hooks
            .matches("Call PPassRegisterUpdateRecoveryTask")
            .count();
        assert_eq!(call_at, 1, "注册入口只能有这一个（失败路径）");
        let call = recover
            .find("Call PPassRegisterUpdateRecoveryTask")
            .expect("失败路径没有登记限时恢复任务");
        assert!(
            wanted < stopped && stopped < not_stopped && not_stopped < call,
            "注册必须位于 wanted-state「用户停过」核对之后的「没停过」分支里"
        );
        let poll = recover
            .find("ppass_recover_wait")
            .expect("没有一次 sc start 后的 RUNNING 轮询");
        assert!(poll < call, "先做一次 sc start + 短轮询，起不来才登记任务");
        assert!(
            !recover[poll..].contains("Goto ppass_recover_retry"),
            "安装器内不许再做长退避重试（恢复交给限时任务，owner 定案）"
        );

        // SYSTEM 任务要能读 wanted-state：只给这一个文件补 SYSTEM 只读（目录白名单不动）。
        let grant = recover
            .find(r#""$SYSDIR\icacls.exe" "${PPASS_DATA}\wanted-state" /grant "*S-1-5-18:(R)""#)
            .expect("没有给 wanted-state 补 SYSTEM 只读（SYSTEM 任务读不到就查不了用户停没停）");
        assert!(grant < call, "SYSTEM 授权要在登记任务之前");

        // 注册结果如实进标记：service=1 只在「真实 RUNNING」或「任务登记成功（返回 0）」
        // 时写；登记失败保持 0，壳按实际状态显示 pending，不谎报已恢复。
        // 壳侧的 pending 分支（service=1 但 daemon 没在跑 → update_failed_service_pending）
        // 是既有行为，这里锁住它没有被改掉。
        assert_eq!(
            recover.matches("StrCpy $R9 1").count(),
            2,
            "$R9=1 只许出现在：真实 RUNNING、任务登记成功"
        );
        let after_call = &recover[call..];
        let if_ok = after_call
            .find("${If} $R0 == 0")
            .expect("登记结果没有按显式结果寄存器 $R0 判断");
        // 函数自己已经把 nsExec 的退出码 Pop 到 $0；调用方再 Pop 会弹出调用方的栈顶，
        // service 标记就和登记结果脱钩了。反证：加回一行 `Pop $0`，本测试红。
        assert!(
            !after_call[..if_ok].contains("Pop $0"),
            "Call 之后不许再 Pop $0：会覆盖登记结果，service 标记失真"
        );
        let set_one = after_call
            .find("StrCpy $R9 1")
            .expect("登记成功没写 service=1");
        assert!(
            if_ok < set_one,
            "service=1 只能写在「任务登记成功」分支里（失败如实 service=0）"
        );
        let js = include_str!("../../src/lib/updateFailure.js");
        assert!(
            js.contains("\"ui.update_failed_service_pending\""),
            "壳丢了 pending 分支：已安排恢复但 daemon 没跑时只能显示 pending"
        );
        assert!(
            include_str!("../../src/i18n/zh.json").contains("\"ui.update_failed_service_pending\"")
                && include_str!("../../src/i18n/en.json")
                    .contains("\"ui.update_failed_service_pending\""),
            "pending 文案丢了"
        );

        // 任务登记（PowerShell）本体的参数与界限。NSIS 里 $\' 是字面单引号、$$ 是字面
        // $：先按 NSIS 转义规则还原出 PowerShell 真正收到的命令再断言。
        // 改为 Windows 原生做法：动作脚本写 .ps1、任务定义写 XML、schtasks /Create /XML。
        // 旧做法把整条 PowerShell 命令塞进 -Command，真机上表现为「退出码 0 但任务没建出来」。
        let ps = hooks.to_string();
        for needle in [
            "<StartBoundary>$R1</StartBoundary>",
            "<EndBoundary>$R2</EndBoundary>",
            "<Repetition><Interval>PT1M</Interval>",
            "<UserId>S-1-5-18</UserId>",
            "<RunLevel>HighestAvailable</RunLevel>",
            "<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>",
            "<StartWhenAvailable>true</StartWhenAvailable>",
            "<ExecutionTimeLimit>PT2M</ExecutionTimeLimit>",
            "<DeleteExpiredTaskAfter>PT1M</DeleteExpiredTaskAfter>",
            "<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>",
            "<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>",
            "/Create /TN \"${PPASS_RECOVERY_TASK}\" /XML",
            "$INSTDIR\\update-recovery.ps1",
        ] {
            assert!(ps.contains(needle), "任务定义缺 {needle}");
        }

        // DeleteExpiredTaskAfter 只在触发器有 EndBoundary 时才生效：XML 里必须有它，
        // 否则任务永不过期、不会自删，等于留了个永久计划任务。上面 needle 已覆盖。

        // 任务动作（PowerShell）：先读 wanted-state；命中 stopped ⇒ 自删 + return；
        // 读失败（catch）也自删 + return。两条都必须排在 sc.exe start 之前——用户停过
        // 的机器绝不会在这里被拉起。真实 RUNNING 才删任务。
        let action_line = hooks
            .lines()
            .find(|l| l.contains("StrCpy $R7"))
            .expect("任务动作没有先查 wanted-state");
        // 还原 NSIS 转义：`$\'` → `'`、`$\"` → `"`、`$$` → `$`。动作里的 `\$\"` 还原后是
        // `\"`，正是穿过 `-Command "…"` 参数解析所需的形态；裸 `"` 一律视为错误。
        let action = action_line
            .replace("$\\'", "'")
            .replace("$\\\"", "\"")
            .replace("$$", "$");
        let read = action
            .find("Get-Content -LiteralPath")
            .expect("动作没有先读 wanted-state");
        let stopped = action.find("-match \"stopped\"").expect("缺 stopped 判定");
        let stop_return = action.find("return").expect("stopped 分支没有 return");
        let catch = action.find("catch {").expect("读失败没有 catch 分支");
        let sc_start = action.find("& sc.exe start").expect("缺 sc.exe start");
        assert!(
            read < stopped && stopped < stop_return && stop_return < catch && catch < sc_start,
            "顺序必须是：读 wanted-state → 命中 stopped ⇒ 删任务 + return →（没停过才）sc start；\
             顺序坏了就是用户停过还拉起"
        );
        let catch_delete = action[catch..]
            .find("Unregister-ScheduledTask")
            .map(|at| catch + at)
            .expect("读失败分支没有自删");
        assert!(
            catch < catch_delete
                && catch_delete < sc_start
                && action[catch..sc_start].contains("return"),
            "读不到 wanted-state（不存在/权限错误）也必须自删并 return，不能落到 sc start"
        );
        assert_eq!(
            action.matches("Unregister-ScheduledTask").count(),
            3,
            "动作里应有三处自删：stopped、读失败、真实 RUNNING 之后"
        );
        // 动作现在是写进 .ps1 文件再执行的，不再穿过 `-Command "…"`，所以引号保持原样。
        let runn = action
            .find("Select-String -Quiet \"RUNNING\"")
            .expect("缺 RUNNING 判定");
        // #1817 评审：`$LASTEXITCODE` 是 sc.exe 的退出码，服务存在但 STOPPED 时也是 0。
        // 它只能表示「查询成功」，不能拿来判断 RUNNING；删任务必须看 Select-String 的结果。
        let running_flag = action
            .find("$running = ($LASTEXITCODE -eq 0) -and")
            .expect("RUNNING 判定没有把查询成功与匹配结果组合起来");
        let uses_flag = action
            .find("if ($running)")
            .expect("删任务没有用 RUNNING 判定结果");
        let last_delete = action
            .rfind("Unregister-ScheduledTask")
            .expect("缺 RUNNING 后的自删");
        assert!(
            sc_start < running_flag
                && running_flag < runn
                && runn < uses_flag
                && uses_flag < last_delete,
            "只有真实 RUNNING 才删任务：sc start → 判定 RUNNING → if ($running) → 自删"
        );
    }

    /// #1817：限时恢复任务在每次安装与卸载都要被显式清掉（任务自身有界且会自删，
    /// 这里是兜底——不留任何可能变成常驻的东西）。反证：删掉任一处清理，本测试红。
    #[test]
    fn installer_removes_the_limited_recovery_task_on_install_and_uninstall() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        for name in ["NSIS_HOOK_PREINSTALL", "NSIS_HOOK_PREUNINSTALL"] {
            let start = hooks
                .find(&format!("!macro {name}"))
                .unwrap_or_else(|| panic!("缺 {name}"));
            let end = start + hooks[start..].find("!macroend").expect("宏没有结束");
            let block = &hooks[start..end];
            let delete = block
                .find(r#""$SYSDIR\schtasks.exe" /Delete /TN "${PPASS_RECOVERY_TASK}" /F"#)
                .unwrap_or_else(|| panic!("{name} 没有清理限时恢复任务 P-PassUpdateRecovery"));
            // 评审：/Delete 只删登记、不中断正在跑的实例；它会在下面 kill 掉服务之后
            // 把 daemon 再拉起来。必须先 /End。反证：去掉 /End 这一行，本测试红。
            let stop = block
                .find(r#""$SYSDIR\schtasks.exe" /End /TN "${PPASS_RECOVERY_TASK}""#)
                .unwrap_or_else(|| panic!("{name} 清理任务前没有 /End 终止运行中的实例"));
            assert!(stop < delete, "{name}：必须先 /End 再 /Delete");
            if name == "NSIS_HOOK_PREINSTALL" {
                let kill = block.find("taskkill.exe").expect("PREINSTALL 没有结束进程");
                assert!(delete < kill, "清任务必须在结束进程之前，否则进程会被拉起");
            }
        }
    }

    /// #1817 评审：动作文本里不许出现任何路径字符。`$code = '…'` 是 PowerShell 单引号串，
    /// 路径里一旦有 `'`（例如 `D:\Program'Data`）就会提前闭合，登记要么失败、要么拼出
    /// 被截断的脚本。改为在动作里用 `$env:ProgramData` 现取——安装器与 daemon 的
    /// `service_root()` 读的也是这个变量，重定向后三处仍一致。
    /// 反证：把路径改回 `${PPASS_DATA}` 或用 GetFolderPath，本测试红。
    #[test]
    fn recovery_task_takes_the_data_path_from_the_environment() {
        let hooks = include_str!("../windows/installer-hooks.nsh").replace("\r\n", "\n");
        let action = hooks
            .lines()
            .find(|l| l.contains("StrCpy $R7"))
            .expect("缺限时恢复任务的动作");
        assert!(
            action.contains(r"$$env:ProgramData"),
            "wanted-state 必须由动作自己从 $env:ProgramData 取，不能拼路径文本"
        );
        assert!(
            !action.contains("${PPASS_DATA}") && !action.contains("GetFolderPath"),
            "动作里不许出现路径：单引号串会被路径里的 ' 截断；GetFolderPath 与安装器口径不一致"
        );
    }

    #[test]
    fn update_failure_commands_are_registered() {
        let src = include_str!("lib.rs").replace("\r\n", "\n");
        assert!(src.contains("            update_failure_state,\n"));
        assert!(src.contains("            clear_update_failure,\n"));
        // 横幅的「手动下载」走前端 openUrl，缺这条权限会被 Tauri 直接拒。
        // #1120：作用域只放发布页这一个前缀，不再开放任意 http/https
        // （`opener:allow-default-urls`）。
        // 反证：把作用域改成别的地址，或把 RELEASES_URL 换到作用域之外，红。
        let cap: serde_json::Value =
            serde_json::from_str(include_str!("../capabilities/default.json")).expect("json");
        let perms = cap["permissions"].as_array().expect("permissions");
        assert!(
            !perms
                .iter()
                .any(|p| p.as_str() == Some("opener:allow-default-urls")),
            "不许再开放任意 http/https"
        );
        let scope: Vec<&str> = perms
            .iter()
            .find(|p| p["identifier"] == "opener:allow-open-url")
            .expect("capabilities/default.json 缺 opener:allow-open-url")["allow"]
            .as_array()
            .expect("allow")
            .iter()
            .filter_map(|a| a["url"].as_str())
            .collect();
        let js = include_str!("../../src/lib/updateFailure.js");
        let releases = js
            .split("RELEASES_URL = \"")
            .nth(1)
            .and_then(|r| r.split('"').next())
            .expect("RELEASES_URL");
        assert!(
            scope.iter().any(|pat| pat
                .strip_suffix('*')
                .is_some_and(|prefix| releases.starts_with(prefix))),
            "opener 作用域 {scope:?} 不覆盖 {releases}"
        );
    }

    /// #2065：桌面端「设置 → 关于」外链按最小权限白名单放行（docs/decisions/2026-11-26-desktop-about-opener-allowlist.md），
    /// 不开放任意 http/https；反证：删掉任一条允许前缀或精确地址，对应外链断言红。
    #[test]
    fn about_links_are_covered_by_opener_capability() {
        let cap: serde_json::Value =
            serde_json::from_str(include_str!("../capabilities/default.json")).expect("json");
        let perms = cap["permissions"].as_array().expect("permissions");
        assert!(
            !perms
                .iter()
                .any(|p| p.as_str() == Some("opener:allow-default-urls")),
            "不许开放任意 http/https"
        );
        let scope: Vec<&str> = perms
            .iter()
            .find(|p| p["identifier"] == "opener:allow-open-url")
            .expect("capabilities/default.json 缺 opener:allow-open-url")["allow"]
            .as_array()
            .expect("allow")
            .iter()
            .filter_map(|a| a["url"].as_str())
            .collect();
        let covers = |target: &str| -> bool {
            scope.iter().any(|pat| match pat.strip_suffix('*') {
                Some(prefix) => target.starts_with(prefix),
                None => *pat == target,
            })
        };
        for required in [
            "https://p-pass.hawkeye-xb.com/",
            "https://p-pass.hawkeye-xb.com/zh/",
            "https://p-pass.hawkeye-xb.com/faq/",
            "https://p-pass.hawkeye-xb.com/zh/faq/",
            "https://p-pass.hawkeye-xb.com/privacy/",
            "https://p-pass.hawkeye-xb.com/zh/privacy/",
            "https://github.com/hawkeye-xb/P-Pass",
            "https://github.com/hawkeye-xb/P-Pass/discussions",
            "mailto:ppass@hawkeye-xb.com",
        ] {
            assert!(
                covers(required),
                "opener 作用域 {scope:?} 不覆盖 {required}"
            );
        }
    }
}
