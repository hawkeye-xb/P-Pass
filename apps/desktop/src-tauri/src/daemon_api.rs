//! #1120：网页能调的后台方法，一个方法一个具名命令。
//!
//! 以前前端经通用转发 `daemon_call(method, params)` 把任意方法原样转给后台
//! 服务——窗口程序持有调用全部方法的权限（#1115），网页层能做什么必须收到最窄。
//! 现在每个命令只转发自己那一个方法，参数有类型；能不能调由 capabilities
//! 逐个声明（`build.rs` 的 `AppManifest` + `capabilities/default.json`），
//! 三处名单由 `lib.rs` 的 `command_lists_agree` 测试钉成同一份。
//!
//! 参数名沿用后台服务的 snake_case（`rename_all = "snake_case"`），前端传的
//! 键名与 daemon 收到的字段名一字不差。

use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Mutex, OnceLock};
use std::task::{Context, Poll, Waker};

use serde_json::{json, Value};

use crate::{
    ipc, motion_protocol::MotionLibraryState, original_protocol::OriginalState,
    thumb_protocol::ThumbDirState, ServiceStateManager,
};
use tauri::Manager;

/// #2112：`thumb.get` 并发上限（ADR 约定 4–6 路）。
/// 批量 404 回退风暴下把并发短连接锁死在 6 路内，杜绝打爆 256 FD 上限。
const THUMB_GET_MAX_CONCURRENCY: usize = 6;

struct SemaphoreState {
    available: usize,
    waiters: VecDeque<(u64, Waker)>,
    next_id: u64,
}

/// 零依赖异步有界信号量（支持取消安全与 Drop 自动释放唤醒）。
pub(crate) struct AsyncSemaphore {
    state: Mutex<SemaphoreState>,
}

impl AsyncSemaphore {
    pub(crate) fn new(permits: usize) -> Self {
        assert!(permits > 0, "semaphore permits must be > 0");
        Self {
            state: Mutex::new(SemaphoreState {
                available: permits,
                waiters: VecDeque::new(),
                next_id: 0,
            }),
        }
    }

    pub(crate) fn acquire(&self) -> SemaphoreAcquire<'_> {
        SemaphoreAcquire {
            sem: self,
            waiter_id: None,
            acquired: false,
        }
    }

    #[cfg(test)]
    fn available(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .available
    }
}

pub(crate) struct SemaphoreAcquire<'a> {
    sem: &'a AsyncSemaphore,
    waiter_id: Option<u64>,
    acquired: bool,
}

pub(crate) struct SemaphorePermit<'a> {
    sem: &'a AsyncSemaphore,
}

impl<'a> Future for SemaphoreAcquire<'a> {
    type Output = SemaphorePermit<'a>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let mut st = self.sem.state.lock().unwrap_or_else(|e| e.into_inner());
        if st.available > 0 {
            st.available -= 1;
            if let Some(id) = self.waiter_id.take() {
                if let Some(pos) = st.waiters.iter().position(|(wid, _)| *wid == id) {
                    st.waiters.remove(pos);
                }
            }
            self.acquired = true;
            return Poll::Ready(SemaphorePermit { sem: self.sem });
        }
        match self.waiter_id {
            Some(id) => {
                if let Some((_, w)) = st.waiters.iter_mut().find(|(wid, _)| *wid == id) {
                    *w = cx.waker().clone();
                } else {
                    // 曾被唤醒但名额被后来者抢先拿走，回到队首保持 FIFO。
                    st.waiters.push_front((id, cx.waker().clone()));
                }
            }
            None => {
                let id = st.next_id;
                st.next_id = st.next_id.wrapping_add(1);
                st.waiters.push_back((id, cx.waker().clone()));
                self.waiter_id = Some(id);
            }
        }
        Poll::Pending
    }
}

impl Drop for SemaphoreAcquire<'_> {
    fn drop(&mut self) {
        if self.acquired {
            return;
        }
        if let Some(id) = self.waiter_id.take() {
            let relay_waker = {
                let mut st = self.sem.state.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(pos) = st.waiters.iter().position(|(wid, _)| *wid == id) {
                    st.waiters.remove(pos);
                    None
                } else if st.available > 0 {
                    // 若在被取消前刚被出队唤醒，接力唤醒下一位等待者防止丢失唤醒。
                    st.waiters.pop_front().map(|(_, w)| w)
                } else {
                    None
                }
            };
            if let Some(w) = relay_waker {
                w.wake();
            }
        }
    }
}

impl Drop for SemaphorePermit<'_> {
    fn drop(&mut self) {
        let waker = {
            let mut st = self.sem.state.lock().unwrap_or_else(|e| e.into_inner());
            st.available += 1;
            st.waiters.pop_front().map(|(_, w)| w)
        };
        if let Some(w) = waker {
            w.wake();
        }
    }
}

static THUMB_GET_SEMAPHORE: OnceLock<AsyncSemaphore> = OnceLock::new();

fn thumb_get_semaphore() -> &'static AsyncSemaphore {
    THUMB_GET_SEMAPHORE.get_or_init(|| AsyncSemaphore::new(THUMB_GET_MAX_CONCURRENCY))
}

/// 所有具名命令的同一条出口：发出去，失败记进诊断（DESK-63 #946）。
///
/// 等 IPC 是阻塞活（`pairing.confirm` 要等手机回执，最多 8s），放阻塞线程池：
/// 同步命令跑在主线程上，等待期间整个窗口无响应（统一回归：点「确认加入」卡约 1s）。
async fn forward<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    method: &'static str,
    params: Value,
) -> Result<Value, String> {
    crate::off_main(move || forward_blocking(&app, method, params)).await?
}

fn forward_blocking<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    method: &str,
    params: Value,
) -> Result<Value, String> {
    match call_backend(app, method, params) {
        Ok(value) => Ok(value),
        Err(e) => {
            // 数据调用失败不改服务状态（见 service_state），但必须进诊断包。
            app.state::<ServiceStateManager>()
                .log_call_failure(method, &e);
            Err(e)
        }
    }
}

/// #2112：`daemon_status` 的唯一响应处理入口——拿到 `status` 结果后，若为 `Ok` 则同步
/// 更新托管的 [`ThumbDirState`]（`Err` 保留旧值不动），供 `ppf-thumb` 协议零拷贝直读。
async fn daemon_status_with<R: tauri::Runtime, F, Fut>(
    app: tauri::AppHandle<R>,
    fetch: F,
) -> Result<Value, String>
where
    F: FnOnce(tauri::AppHandle<R>) -> Fut,
    Fut: Future<Output = Result<Value, String>>,
{
    let res = fetch(app.clone()).await;
    if let Ok(ref value) = res {
        if let Some(state) = app.try_state::<ThumbDirState>() {
            state.sync_from_status(value);
        }
        if let Some(state) = app.try_state::<MotionLibraryState>() {
            state.sync_from_status(value);
        }
        if let Some(state) = app.try_state::<OriginalState>() {
            state.sync_from_status(value);
        }
    }
    res
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_status<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    shell_version: Option<String>,
) -> Result<Value, String> {
    let disk_encryption = window_disk_encryption().await;
    daemon_status_with(app, move |app| {
        forward(
            app,
            "status",
            json!({ "shell_version": shell_version, "disk_encryption": disk_encryption }),
        )
    })
    .await
}

/// W-4：平台说磁盘加密状态由窗口程序读（Windows 服务形态：服务账户读不到）时，以主人身份读，
/// 随 `status` 交给 daemon；否则不带（daemon 自己读）。状态几乎不变，缓存 10 分钟。
async fn window_disk_encryption() -> Option<&'static str> {
    use platform::PlatformAdapter as _;
    static CACHE: std::sync::Mutex<Option<(std::time::Instant, platform::DiskEncryption)>> =
        std::sync::Mutex::new(None);
    const TTL: std::time::Duration = std::time::Duration::from_secs(600);
    if !platform::adapter().disk_encryption_read_by_window() {
        return None;
    }
    if let Some((at, v)) = *CACHE.lock().unwrap_or_else(|e| e.into_inner()) {
        if at.elapsed() < TTL {
            return Some(v.as_str());
        }
    }
    let v = tauri::async_runtime::spawn_blocking(|| platform::adapter().disk_encryption())
        .await
        .unwrap_or(platform::DiskEncryption::Unknown);
    *CACHE.lock().unwrap_or_else(|e| e.into_inner()) = Some((std::time::Instant::now(), v));
    Some(v.as_str())
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_low_space_ack<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "low_space.ack", json!({})).await
}

/// #1253：照片库找不到时窗口上的「重新检查」。库回来了 ⇒ 后台应答 `found: true` 后带着库重启。
#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_library_recheck<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "library.recheck", json!({})).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_pairing_start<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "pairing.start", json!({})).await
}

/// #1122：二维码关闭——配对窗口立即关闭（收回未用的令牌）。
#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_pairing_stop<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "pairing.stop", json!({})).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_pairing_pending<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "pairing.pending", json!({})).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_pairing_confirm<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    accept: bool,
    node_id: Option<String>,
    device_name: Option<String>,
    // #1118：允许 = 输入手机显示的 6 位验证码。
    code: Option<String>,
) -> Result<Value, String> {
    forward(
        app,
        "pairing.confirm",
        json!({ "accept": accept, "node_id": node_id, "device_name": device_name, "code": code }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_devices_list<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    include_departed: bool,
) -> Result<Value, String> {
    forward(
        app,
        "devices.list",
        json!({ "include_departed": include_departed }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_device_watermarks<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "device.watermarks", json!({})).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_device_disconnect<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    node_id: String,
) -> Result<Value, String> {
    forward(app, "device.disconnect", json!({ "node_id": node_id })).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_device_revoke<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    node_id: String,
) -> Result<Value, String> {
    forward(app, "device.revoke", json!({ "node_id": node_id })).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_device_rename<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    node_id: String,
    name: String,
) -> Result<Value, String> {
    forward(
        app,
        "device.rename",
        json!({ "node_id": node_id, "name": name }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_device_folder<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    node_id: String,
) -> Result<Value, String> {
    forward(app, "device.folder", json!({ "node_id": node_id })).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_audit_list<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    limit: u32,
    visibility: String,
) -> Result<Value, String> {
    forward(
        app,
        "audit.list",
        json!({ "limit": limit, "visibility": visibility }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_timeline_page<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    cursor: Option<String>,
    limit: u32,
    device_id: Option<String>,
) -> Result<Value, String> {
    forward(
        app,
        "timeline.page",
        json!({ "cursor": cursor, "limit": limit, "device_id": device_id }),
    )
    .await
}

/// #2112：`daemon_thumb_get` 的唯一限流执行入口——进入前占用全局 6 路并发信号量，
/// 确保批量 404 回退风暴不会打爆 macOS 256 FD 上限。
async fn run_thumb_get_bounded<F, Fut>(op: F) -> Result<Value, String>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Result<Value, String>>,
{
    let _permit = thumb_get_semaphore().acquire().await;
    op().await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_thumb_get<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    hash: String,
    // 后台 `ThumbSize` 的线上格式是整数（256 / 1024 / 1440），前端也传数字。
    size: u32,
) -> Result<Value, String> {
    run_thumb_get_bounded(move || forward(app, "thumb.get", json!({ "hash": hash, "size": size })))
        .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_list<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
) -> Result<Value, String> {
    forward(app, "album.list", json!({})).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_items<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    album_id: String,
    cursor: Option<String>,
    limit: u32,
) -> Result<Value, String> {
    forward(
        app,
        "album.items",
        json!({ "album_id": album_id, "cursor": cursor, "limit": limit }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_create<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    name: String,
) -> Result<Value, String> {
    forward(app, "album.create", json!({ "name": name })).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_rename<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    album_id: String,
    name: String,
) -> Result<Value, String> {
    forward(
        app,
        "album.rename",
        json!({ "album_id": album_id, "name": name }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_delete<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    album_id: String,
) -> Result<Value, String> {
    forward(app, "album.delete", json!({ "album_id": album_id })).await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_add_items<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    album_id: String,
    hashes: Vec<String>,
) -> Result<Value, String> {
    forward(
        app,
        "album.add_items",
        json!({ "album_id": album_id, "hashes": hashes }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_album_remove_items<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    album_id: String,
    hashes: Vec<String>,
) -> Result<Value, String> {
    forward(
        app,
        "album.remove_items",
        json!({ "album_id": album_id, "hashes": hashes }),
    )
    .await
}

#[tauri::command(rename_all = "snake_case")]
pub(crate) async fn daemon_asset_path<R: tauri::Runtime>(
    app: tauri::AppHandle<R>,
    hash: String,
) -> Result<Value, String> {
    forward(app, "asset.path", json!({ "hash": hash })).await
}

fn call_backend<R: tauri::Runtime>(
    _app: &tauri::AppHandle<R>,
    method: &str,
    params: Value,
) -> Result<Value, String> {
    #[cfg(test)]
    if let Some(wire) = _app.try_state::<tests::MockDaemon>() {
        return Ok((wire.0)(method, params));
    }
    ipc::DaemonHandle::discover().and_then(|d| d.call(method, params))
}

#[cfg(test)]
mod tests {
    use serde_json::{json, Value};
    use tauri::ipc::{CallbackFn, InvokeBody};
    use tauri::test::{get_ipc_response, mock_builder, mock_context, noop_assets, INVOKE_KEY};
    use tauri::webview::InvokeRequest;

    pub(super) struct MockDaemon(pub fn(&str, Value) -> Value);

    /// 前端实际发出的参数（键名、JSON 类型与 App.svelte / PhotoThumb / viewer*.js 一致）。
    /// 走 Tauri 真实的命令参数反序列化：类型对不上时命令体根本不执行、
    /// 前端直接拿到 `invalid args`——#1120 后照片墙全灰就是这样（size 是数字 256）。
    fn frontend_calls() -> Vec<(&'static str, Value)> {
        vec![
            ("daemon_status", json!({ "shell_version": "0.10.0" })),
            ("daemon_low_space_ack", json!({})),
            ("daemon_library_recheck", json!({})),
            ("daemon_pairing_pending", json!({})),
            (
                "daemon_pairing_confirm",
                json!({ "accept": true, "node_id": "n", "device_name": "d", "code": "123456" }),
            ),
            ("daemon_devices_list", json!({ "include_departed": true })),
            ("daemon_device_watermarks", json!({})),
            ("daemon_device_disconnect", json!({ "node_id": "n" })),
            ("daemon_device_revoke", json!({ "node_id": "n" })),
            (
                "daemon_device_rename",
                json!({ "node_id": "n", "name": "x" }),
            ),
            ("daemon_device_folder", json!({ "node_id": "n" })),
            (
                "daemon_audit_list",
                json!({ "limit": 500, "visibility": "user" }),
            ),
            (
                "daemon_timeline_page",
                json!({ "cursor": null, "limit": 60 }),
            ),
            (
                "daemon_timeline_page",
                json!({ "cursor": "c", "limit": 60, "device_id": "d" }),
            ),
            ("daemon_thumb_get", json!({ "hash": "00", "size": 256 })),
            ("daemon_thumb_get", json!({ "hash": "00", "size": 1024 })),
            ("daemon_thumb_get", json!({ "hash": "00", "size": 1440 })),
            ("daemon_album_list", json!({})),
            (
                "daemon_album_items",
                json!({ "album_id": "a", "cursor": null, "limit": 60 }),
            ),
            (
                "daemon_album_items",
                json!({ "album_id": "a", "cursor": "c", "limit": 60 }),
            ),
            ("daemon_album_create", json!({ "name": "x" })),
            (
                "daemon_album_rename",
                json!({ "album_id": "a", "name": "y" }),
            ),
            ("daemon_album_delete", json!({ "album_id": "a" })),
            (
                "daemon_album_add_items",
                json!({ "album_id": "a", "hashes": ["00"] }),
            ),
            (
                "daemon_album_remove_items",
                json!({ "album_id": "a", "hashes": ["00"] }),
            ),
            ("daemon_asset_path", json!({ "hash": "00" })),
        ]
    }

    #[tauri::command]
    fn probe_sync_wait() -> Result<(), String> {
        std::thread::sleep(std::time::Duration::from_millis(400));
        Ok(())
    }

    #[tauri::command]
    async fn probe_async_wait() -> Result<(), String> {
        crate::off_main(|| std::thread::sleep(std::time::Duration::from_millis(400))).await
    }

    /// 根因证据（确认加入卡约 1s）：同步命令在**投递 IPC 消息的那个线程**上把活干完
    /// 才返回——真实 App 里那就是主线程（WKWebView / WebView2 的消息回调），等 IPC
    /// 期间窗口无响应。async + off_main 的命令，消息投递立刻返回。
    #[test]
    fn sync_command_holds_the_delivering_thread() {
        let app = mock_builder()
            .invoke_handler(tauri::generate_handler![probe_sync_wait, probe_async_wait])
            .build(mock_context(noop_assets()))
            .expect("mock app");
        let webview = tauri::WebviewWindowBuilder::new(&app, "main", Default::default())
            .build()
            .expect("mock webview");
        // 本地来源用 webview 自己的 URL：Windows 上 Tauri 的本地协议是 http://tauri.localhost，
        // 写死 tauri://localhost 会被当成远端来源，app 命令在执行前就被拒（Windows CI 实测空过）。
        let local_url = webview.url().expect("webview url");
        let deliver = |cmd: &str| {
            let (tx, rx) = std::sync::mpsc::channel();
            let started = std::time::Instant::now();
            webview.as_ref().clone().on_message(
                InvokeRequest {
                    cmd: cmd.into(),
                    callback: CallbackFn(0),
                    error: CallbackFn(1),
                    url: local_url.clone(),
                    body: InvokeBody::Json(json!({})),
                    headers: Default::default(),
                    invoke_key: INVOKE_KEY.to_string(),
                },
                Box::new(move |_, _, response, _, _| {
                    let _ = tx.send(matches!(response, tauri::ipc::InvokeResponse::Ok(_)));
                }),
            );
            let held = started.elapsed();
            // 命令必须真的执行了（被来源校验拒掉也会立刻返回，那就什么都没测）。
            assert!(rx.recv().expect("response"), "{cmd} 没有执行");
            held
        };
        let sync_held = deliver("probe_sync_wait");
        let async_held = deliver("probe_async_wait");
        assert!(
            sync_held >= std::time::Duration::from_millis(350),
            "sync 占住了 {sync_held:?}"
        );
        assert!(
            async_held < std::time::Duration::from_millis(100),
            "async 占住了 {async_held:?}"
        );
    }

    #[test]
    fn frontend_params_deserialize_into_every_named_command() {
        let app = mock_builder()
            .manage(MockDaemon(
                |method, params| json!({ "method": method, "params": params }),
            ))
            .invoke_handler(tauri::generate_handler![
                super::daemon_status,
                super::daemon_low_space_ack,
                super::daemon_library_recheck,
                super::daemon_pairing_pending,
                super::daemon_pairing_confirm,
                super::daemon_devices_list,
                super::daemon_device_watermarks,
                super::daemon_device_disconnect,
                super::daemon_device_revoke,
                super::daemon_device_rename,
                super::daemon_device_folder,
                super::daemon_audit_list,
                super::daemon_timeline_page,
                super::daemon_thumb_get,
                super::daemon_album_list,
                super::daemon_album_items,
                super::daemon_album_create,
                super::daemon_album_rename,
                super::daemon_album_delete,
                super::daemon_album_add_items,
                super::daemon_album_remove_items,
                super::daemon_asset_path,
            ])
            .build(mock_context(noop_assets()))
            .expect("mock app");
        let webview = tauri::WebviewWindowBuilder::new(&app, "main", Default::default())
            .build()
            .expect("mock webview");

        let local_url = webview.url().expect("webview url");
        for (cmd, params) in frontend_calls() {
            let res = get_ipc_response(
                &webview,
                InvokeRequest {
                    cmd: cmd.into(),
                    callback: CallbackFn(0),
                    error: CallbackFn(1),
                    url: local_url.clone(),
                    body: InvokeBody::Json(params.clone()),
                    headers: Default::default(),
                    invoke_key: INVOKE_KEY.to_string(),
                },
            );
            let reply: Value = res
                .unwrap_or_else(|e| panic!("{cmd} {params}: {e}"))
                .deserialize()
                .unwrap();
            if let Some(method) = cmd.strip_prefix("daemon_album_") {
                assert_eq!(reply["method"], format!("album.{method}"));
                assert_eq!(reply["params"], params);
            }
            if cmd == "daemon_timeline_page" {
                assert_eq!(reply["method"], "timeline.page");
                assert_eq!(reply["params"]["device_id"], params["device_id"]);
            }
        }
    }

    /// #2112：有界异步并发队列实测——并发 24 路慢任务进入上限 6 的信号量，
    /// 活跃峰值必须严格 <= 6 且 > 1（并发真实生效），24 路全部完成且名额无泄漏。
    /// 反证：放开上限或去掉 acquire ⇒ 峰值冲到 24，红。
    #[test]
    fn thumb_get_semaphore_bounds_concurrency_to_six() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::sync::Arc;

        tauri::async_runtime::block_on(async {
            let sem = Arc::new(super::AsyncSemaphore::new(super::THUMB_GET_MAX_CONCURRENCY));
            let active = Arc::new(AtomicUsize::new(0));
            let peak = Arc::new(AtomicUsize::new(0));
            let completed = Arc::new(AtomicUsize::new(0));

            let mut handles = Vec::with_capacity(24);
            for _ in 0..24 {
                let sem = Arc::clone(&sem);
                let active = Arc::clone(&active);
                let peak = Arc::clone(&peak);
                let completed = Arc::clone(&completed);
                handles.push(tauri::async_runtime::spawn(async move {
                    let _permit = sem.acquire().await;
                    let cur = active.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(cur, Ordering::SeqCst);
                    // 阻塞线程池短睡模拟 IPC 往返，给足窗口让并行任务撞满上限。
                    let _ = tauri::async_runtime::spawn_blocking(|| {
                        std::thread::sleep(std::time::Duration::from_millis(25));
                    })
                    .await;
                    active.fetch_sub(1, Ordering::SeqCst);
                    completed.fetch_add(1, Ordering::SeqCst);
                }));
            }
            for h in handles {
                h.await.expect("task completed");
            }
            let max_seen = peak.load(Ordering::SeqCst);
            assert_eq!(completed.load(Ordering::SeqCst), 24);
            assert!(
                max_seen <= super::THUMB_GET_MAX_CONCURRENCY,
                "并发峰值 {max_seen} 超过上限 {}",
                super::THUMB_GET_MAX_CONCURRENCY
            );
            assert!(max_seen > 1, "并发峰值仅 {max_seen}，退化为串行");
            assert_eq!(
                sem.available(),
                super::THUMB_GET_MAX_CONCURRENCY,
                "任务结束后所有名额必须归还"
            );
        });
    }

    /// 取消安全：等待中的 Acquire 被提前 drop 不泄漏名额，且不会阻断排在后面的等待者。
    #[test]
    fn thumb_get_semaphore_handles_cancelled_waiter_without_starvation() {
        use std::future::Future;
        use std::pin::Pin;
        use std::task::{Context, Poll, Waker};

        let sem = super::AsyncSemaphore::new(1);
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);

        let mut f0 = Box::pin(sem.acquire());
        let p0 = match Pin::as_mut(&mut f0).poll(&mut cx) {
            Poll::Ready(p) => p,
            Poll::Pending => panic!("第一个名额必须立刻拿到"),
        };

        let mut f1 = Box::pin(sem.acquire());
        assert!(Pin::as_mut(&mut f1).poll(&mut cx).is_pending());

        let mut f2 = Box::pin(sem.acquire());
        assert!(Pin::as_mut(&mut f2).poll(&mut cx).is_pending());

        // 释放 p0（唤醒队首 f1），随后 f1 在被 poll 前被取消；f2 必须仍能顺利拿到名额。
        drop(p0);
        drop(f1);

        let p2 = match Pin::as_mut(&mut f2).poll(&mut cx) {
            Poll::Ready(p) => p,
            Poll::Pending => panic!("f1 取消后 f2 必须拿到名额"),
        };
        drop(p2);
        assert_eq!(sem.available(), 1);
    }

    /// #2112 wiring：`daemon_status` 的响应同步入口必须刷新托管在 Tauri App 上的
    /// `ThumbDirState`（正常写入、换库更新、报错不误清、不可用态清空）。
    /// 反证：去掉 `daemon_status_with` 里的 `app.try_state::<ThumbDirState>()` 同步 ⇒ 红。
    #[test]
    fn daemon_status_syncs_managed_thumb_dir_state() {
        use std::path::PathBuf;
        use tauri::Manager as _;

        let app = mock_builder()
            .manage(super::ThumbDirState::default())
            .build(mock_context(noop_assets()))
            .expect("mock app");
        let handle = app.handle().clone();

        tauri::async_runtime::block_on(async {
            assert_eq!(app.state::<super::ThumbDirState>().get(), None);

            // 1. 正常 status 写入 thumbs_dir
            let r1 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "thumbs_dir": "/tmp/lib-a/thumbs" }))
            })
            .await;
            assert!(r1.is_ok());
            assert_eq!(
                app.state::<super::ThumbDirState>().get(),
                Some(PathBuf::from("/tmp/lib-a/thumbs"))
            );

            // 2. 换库后刷新 thumbs_dir
            let r2 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "thumbs_dir": "/tmp/lib-b/thumbs" }))
            })
            .await;
            assert!(r2.is_ok());
            assert_eq!(
                app.state::<super::ThumbDirState>().get(),
                Some(PathBuf::from("/tmp/lib-b/thumbs"))
            );

            // 3. 瞬时 IPC 错误不覆盖既有目录
            let r_err = super::daemon_status_with(handle.clone(), |_| async {
                Err("transient ipc error".into())
            })
            .await;
            assert!(r_err.is_err());
            assert_eq!(
                app.state::<super::ThumbDirState>().get(),
                Some(PathBuf::from("/tmp/lib-b/thumbs"))
            );

            // 4. 不可用态清空 thumbs_dir
            let r_missing = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_missing": true, "thumbs_dir": "/tmp/lib-b/thumbs" }))
            })
            .await;
            assert!(r_missing.is_ok());
            assert_eq!(app.state::<super::ThumbDirState>().get(), None);
        });
    }

    /// #2265 wiring：`daemon_status` 的响应同步入口必须刷新托管在 Tauri App 上的
    /// `MotionLibraryState`（正常写入、换库更新、报错不误清、不可用态清空）。
    /// 反证：去掉 `daemon_status_with` 里的 `app.try_state::<MotionLibraryState>()` 同步 ⇒ 红。
    #[test]
    fn daemon_status_syncs_managed_motion_library_state() {
        use std::path::PathBuf;
        use tauri::Manager as _;

        let app = mock_builder()
            .manage(super::MotionLibraryState::default())
            .build(mock_context(noop_assets()))
            .expect("mock app");
        let handle = app.handle().clone();

        tauri::async_runtime::block_on(async {
            assert_eq!(
                app.state::<super::MotionLibraryState>().library_root(),
                None
            );

            let r1 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_dir": "/tmp/lib-a" }))
            })
            .await;
            assert!(r1.is_ok());
            assert_eq!(
                app.state::<super::MotionLibraryState>().library_root(),
                Some(PathBuf::from("/tmp/lib-a"))
            );

            let r2 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_dir": "/tmp/lib-b" }))
            })
            .await;
            assert!(r2.is_ok());
            assert_eq!(
                app.state::<super::MotionLibraryState>().library_root(),
                Some(PathBuf::from("/tmp/lib-b"))
            );

            let r_err = super::daemon_status_with(handle.clone(), |_| async {
                Err("transient ipc error".into())
            })
            .await;
            assert!(r_err.is_err());
            assert_eq!(
                app.state::<super::MotionLibraryState>().library_root(),
                Some(PathBuf::from("/tmp/lib-b"))
            );

            let r_reloc = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "relocating": true, "library_dir": "/tmp/lib-b" }))
            })
            .await;
            assert!(r_reloc.is_ok());
            assert_eq!(
                app.state::<super::MotionLibraryState>().library_root(),
                None
            );
        });
    }

    /// 0.13.3 Track C wiring：`daemon_status` 的响应同步入口必须刷新托管在 Tauri App 上的
    /// `OriginalState`（正常写入、换库作废旧库内存解码结果、报错不误清、不可用态清空）。
    /// 反证：去掉 `daemon_status_with` 里的 `app.try_state::<OriginalState>()` 同步 ⇒ 红。
    #[test]
    fn daemon_status_syncs_managed_original_state() {
        use std::path::PathBuf;
        use tauri::Manager as _;

        let app = mock_builder()
            .manage(super::OriginalState::default())
            .build(mock_context(noop_assets()))
            .expect("mock app");
        let handle = app.handle().clone();

        tauri::async_runtime::block_on(async {
            assert_eq!(app.state::<super::OriginalState>().library_root(), None);

            let r1 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_dir": "/tmp/lib-a" }))
            })
            .await;
            assert!(r1.is_ok());
            assert_eq!(
                app.state::<super::OriginalState>().library_root(),
                Some(PathBuf::from("/tmp/lib-a"))
            );

            let r2 = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_dir": "/tmp/lib-b" }))
            })
            .await;
            assert!(r2.is_ok());
            assert_eq!(
                app.state::<super::OriginalState>().library_root(),
                Some(PathBuf::from("/tmp/lib-b"))
            );

            let r_err = super::daemon_status_with(handle.clone(), |_| async {
                Err("transient ipc error".into())
            })
            .await;
            assert!(r_err.is_err());
            assert_eq!(
                app.state::<super::OriginalState>().library_root(),
                Some(PathBuf::from("/tmp/lib-b"))
            );

            let r_missing = super::daemon_status_with(handle.clone(), |_| async {
                Ok(json!({ "library_missing": true, "library_dir": "/tmp/lib-b" }))
            })
            .await;
            assert!(r_missing.is_ok());
            assert_eq!(app.state::<super::OriginalState>().library_root(), None);
        });
    }

    /// #2112 wiring：驱动 `daemon_thumb_get` 的真实限流入口 `run_thumb_get_bounded`，
    /// 24 路并发必须被全局 6 路信号量压在 `1 < peak <= 6`，全部完成且名额无泄漏。
    /// 反证：去掉 `run_thumb_get_bounded` 中的 `thumb_get_semaphore().acquire().await` ⇒ 峰值冲到 24，红。
    #[test]
    fn daemon_thumb_get_bounded_helper_caps_concurrency_to_six() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::sync::Arc;

        tauri::async_runtime::block_on(async {
            let active = Arc::new(AtomicUsize::new(0));
            let peak = Arc::new(AtomicUsize::new(0));
            let completed = Arc::new(AtomicUsize::new(0));

            let mut handles = Vec::with_capacity(24);
            for i in 0..24 {
                let active = Arc::clone(&active);
                let peak = Arc::clone(&peak);
                let completed = Arc::clone(&completed);
                handles.push(tauri::async_runtime::spawn(async move {
                    let res = super::run_thumb_get_bounded(move || async move {
                        let cur = active.fetch_add(1, Ordering::SeqCst) + 1;
                        peak.fetch_max(cur, Ordering::SeqCst);
                        let _ = tauri::async_runtime::spawn_blocking(|| {
                            std::thread::sleep(std::time::Duration::from_millis(25));
                        })
                        .await;
                        active.fetch_sub(1, Ordering::SeqCst);
                        completed.fetch_add(1, Ordering::SeqCst);
                        Ok(json!({ "idx": i }))
                    })
                    .await;
                    assert!(res.is_ok());
                }));
            }
            for h in handles {
                h.await.expect("task completed");
            }
            let max_seen = peak.load(Ordering::SeqCst);
            assert_eq!(completed.load(Ordering::SeqCst), 24);
            assert!(
                max_seen <= super::THUMB_GET_MAX_CONCURRENCY,
                "并发峰值 {max_seen} 超过上限 {}",
                super::THUMB_GET_MAX_CONCURRENCY
            );
            assert!(max_seen > 1, "并发峰值仅 {max_seen}，退化为串行");

            let mut reacquired = Vec::with_capacity(super::THUMB_GET_MAX_CONCURRENCY);
            for _ in 0..super::THUMB_GET_MAX_CONCURRENCY {
                reacquired.push(super::thumb_get_semaphore().acquire().await);
            }
            drop(reacquired);
        });
    }
}
