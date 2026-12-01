//! 把一个不可信输入的解码放进被隔离的子进程里跑的「拉起」能力。
//!
//! 协议与进程模型各平台一致：子进程只有 stdin / stdout 两根管道，一次性读入、
//! 一次性写出；换的只是「怎么拉起一个被隔离的子进程」。
//!
//! - Windows：AppContainer（不授任何 capability）+ Job（关闭即杀、禁子进程、
//!   单进程内存上限）+ win32k lockdown + 句柄白名单，见 `isolated_windows.rs`。
//! - macOS：Seatbelt（`/usr/bin/sandbox-exec` + deny-default 的 SBPL：不联网、
//!   不读用户与密钥目录、不建子进程）+ 内存看门狗，见 `isolated_unix.rs`。
//! - 其他 unix：暂无隔离，普通子进程；[`IsolatedChild::isolation`]
//!   如实报告 [`Isolation::None`]。
//!
//! 拉起失败一律返回 `Err`，**不回退成不隔离的拉起**：调用方据此判定「本机沙箱
//! 不可用」，而不是悄悄在不安全的条件下继续。

use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

#[cfg(not(windows))]
use crate::isolated_unix as sys;
#[cfg(windows)]
use crate::isolated_windows as sys;

/// 子进程实际获得的隔离程度。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Isolation {
    /// 普通子进程，没有任何隔离。
    None,
    /// Windows AppContainer + Job。
    AppContainer,
    /// macOS Seatbelt（deny-default）+ 内存看门狗。
    Seatbelt,
}

/// 资源上限。
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// 子进程内存上限（字节）。Windows 由 Job 强制；macOS 由看门狗轮询物理占用、超限即杀
    /// （Darwin 不执行 RLIMIT_AS）；其他平台暂不强制。
    pub memory_bytes: u64,
    /// Windows 上是否开 win32k lockdown（`MITIGATION_WIN32K_DISABLE`）。
    /// 静态图 `ppf-decoder` 保持 `true`；视频 `ppf-video-decoder` 用 Media Foundation，
    /// 其系统 DLL 在 win32k lockdown 下 `main()` 前即失败（0xC0000142），故传 `false`
    /// （见 docs/decisions/2026-11-13-windows-video-decoder.md）。非 Windows 平台忽略。
    pub win32k_lockdown: bool,
}

/// 可跨线程持有的「强杀」句柄；子进程已结束后调用无副作用。
#[derive(Clone)]
pub struct Killer(Arc<dyn Fn() + Send + Sync>);

impl Killer {
    pub(crate) fn new(f: impl Fn() + Send + Sync + 'static) -> Self {
        Killer(Arc::new(f))
    }
    pub fn kill(&self) {
        (self.0)()
    }
}

/// 被拉起的子进程。丢弃即强杀（Windows 靠 Job 的关闭即杀）。
pub struct IsolatedChild {
    pub stdin: Option<Box<dyn Write + Send>>,
    pub stdout: Option<Box<dyn Read + Send>>,
    pub(crate) inner: sys::Inner,
}

impl IsolatedChild {
    pub fn isolation(&self) -> Isolation {
        self.inner.isolation()
    }
    pub fn killer(&self) -> Killer {
        self.inner.killer()
    }
    /// 等子进程退出；返回是否以成功状态退出。
    pub fn wait(&mut self) -> io::Result<bool> {
        self.inner.wait()
    }
}

/// 拉起 `exe`（无参数），stdin/stdout 接管道，stderr 丢弃。
///
/// 失败分两类，供调用方区分处置（macOS 预检；docs/decisions/2026-11-18-sandbox-preflight-unknown-state.md）：
/// `ErrorKind::TimedOut` = 预检期限内没拿到结论（超时，未知），**可重试**——本机可能只是暂时忙；
/// 其余错误 = 沙箱明确拒绝或环境不可用，属本机系统性失败。两类都不回退成不隔离的拉起。
pub fn spawn_isolated(exe: &Path, limits: &Limits) -> io::Result<IsolatedChild> {
    sys::spawn(exe, limits)
}

/// Win32 `HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS)`。
#[cfg_attr(not(windows), allow(dead_code))]
const ERROR_ALREADY_EXISTS_HR: u32 = 0x8007_00B7;
/// Win32 `E_UNEXPECTED`（多进程并发首次 `CreateAppContainerProfile` 时偶发返回）。
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const E_UNEXPECTED_HR: u32 = 0x8000_FFFF;
/// Win32 `HRESULT_FROM_WIN32(ERROR_SHARING_VIOLATION)`。
#[cfg_attr(not(windows), allow(dead_code))]
const ERROR_SHARING_VIOLATION_HR: u32 = 0x8007_0020;
/// Win32 `HRESULT_FROM_WIN32(ERROR_BUSY)`。
#[cfg_attr(not(windows), allow(dead_code))]
const ERROR_BUSY_HR: u32 = 0x8007_00AA;

#[cfg_attr(not(windows), allow(dead_code))]
const APP_CONTAINER_CREATE_MAX_ATTEMPTS: usize = 5;
#[cfg_attr(not(windows), allow(dead_code))]
const APP_CONTAINER_RETRY_BASE_MS: u64 = 10;

#[cfg_attr(not(windows), allow(dead_code))]
fn is_transient_app_container_hr(hr: u32) -> bool {
    matches!(
        hr,
        E_UNEXPECTED_HR | ERROR_SHARING_VIOLATION_HR | ERROR_BUSY_HR
    )
}

/// 进程内 AppContainer SID 缓存：仅在成功获取 SID 后写入 `OnceLock`，
/// 并发初始化由互斥锁串行化，瞬态失败不锁死后续重试。
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) struct AppContainerSidCache {
    sid: std::sync::OnceLock<usize>,
    init_lock: std::sync::Mutex<()>,
}

impl AppContainerSidCache {
    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) const fn new() -> Self {
        Self {
            sid: std::sync::OnceLock::new(),
            init_lock: std::sync::Mutex::new(()),
        }
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) fn get_or_try_init<F>(&self, init: F) -> io::Result<usize>
    where
        F: FnOnce() -> io::Result<usize>,
    {
        if let Some(&cached) = self.sid.get() {
            return Ok(cached);
        }
        let _guard = self
            .init_lock
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(&cached) = self.sid.get() {
            return Ok(cached);
        }
        let sid = init()?;
        let _ = self.sid.set(sid);
        Ok(sid)
    }
}

/// 解析或创建 AppContainer SID：
/// - `Ok(sid)` 直接返回；
/// - `ERROR_ALREADY_EXISTS` 走 `derive_sid`；
/// - `0x8000FFFF`（`E_UNEXPECTED`）等并发瞬态错误先短时退避重试 `create_profile`，
///   耗尽后尝试 `derive_sid` 兜底；
/// - 非瞬态错误直接报错，不伪造派生结果。
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn resolve_app_container_sid_with<C, D, S>(
    mut create_profile: C,
    mut derive_sid: D,
    mut sleep_fn: S,
) -> io::Result<usize>
where
    C: FnMut() -> Result<usize, u32>,
    D: FnMut() -> Result<usize, u32>,
    S: FnMut(std::time::Duration),
{
    let mut attempt = 0usize;
    loop {
        match create_profile() {
            Ok(sid) => return Ok(sid),
            Err(hr) if hr == ERROR_ALREADY_EXISTS_HR => {
                return derive_sid().map_err(|d_hr| {
                    io::Error::new(
                        io::ErrorKind::Unsupported,
                        format!("DeriveAppContainerSidFromAppContainerName HRESULT=0x{d_hr:08X}"),
                    )
                });
            }
            Err(hr) if is_transient_app_container_hr(hr) => {
                if attempt + 1 < APP_CONTAINER_CREATE_MAX_ATTEMPTS {
                    sleep_fn(std::time::Duration::from_millis(
                        APP_CONTAINER_RETRY_BASE_MS << attempt,
                    ));
                    attempt += 1;
                    continue;
                }
                return derive_sid().map_err(|d_hr| {
                    io::Error::new(
                        io::ErrorKind::Unsupported,
                        format!(
                            "CreateAppContainerProfile HRESULT=0x{hr:08X}; \
                             DeriveAppContainerSidFromAppContainerName fallback HRESULT=0x{d_hr:08X}"
                        ),
                    )
                });
            }
            Err(hr) => {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    format!("CreateAppContainerProfile HRESULT=0x{hr:08X}"),
                ));
            }
        }
    }
}

/// 解码子进程 `ppf-decoder` 的位置：与当前可执行文件同目录。
/// debug 构建另认 `PPF_DECODE_WORKER`（测试指向 cargo 构建出的二进制），
/// 并在测试二进制所在的 `deps/` 的上一层找；release 构建两者都不认。
pub fn decoder_worker_path() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "ppf-decoder.exe"
    } else {
        "ppf-decoder"
    };
    #[cfg(debug_assertions)]
    if let Some(p) = std::env::var_os("PPF_DECODE_WORKER") {
        return Some(PathBuf::from(p));
    }
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let up = if cfg!(debug_assertions) {
        dir.parent().map(|u| u.join(name))
    } else {
        None
    };
    std::iter::once(dir.join(name))
        .chain(up)
        .find(|p| p.is_file())
}

/// 视频解码子进程 `ppf-video-decoder` 的位置：与 `decoder_worker_path` 同口径，
/// 换名字与 debug 环境变量 `PPF_VIDEO_DECODE_WORKER`。
pub fn video_decoder_worker_path() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "ppf-video-decoder.exe"
    } else {
        "ppf-video-decoder"
    };
    #[cfg(debug_assertions)]
    if let Some(p) = std::env::var_os("PPF_VIDEO_DECODE_WORKER") {
        return Some(PathBuf::from(p));
    }
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let up = if cfg!(debug_assertions) {
        dir.parent().map(|u| u.join(name))
    } else {
        None
    };
    std::iter::once(dir.join(name))
        .chain(up)
        .find(|p| p.is_file())
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Barrier};
    use std::thread;
    use std::time::Duration;

    use super::{
        io, resolve_app_container_sid_with, AppContainerSidCache, ERROR_ALREADY_EXISTS_HR,
        E_UNEXPECTED_HR,
    };

    #[test]
    fn transient_e_unexpected_retries_then_recovers_on_already_exists() {
        let mut create_calls = 0usize;
        let mut derive_calls = 0usize;
        let mut sleeps = Vec::new();

        let sid = resolve_app_container_sid_with(
            || {
                create_calls += 1;
                if create_calls <= 2 {
                    Err(E_UNEXPECTED_HR)
                } else {
                    Err(ERROR_ALREADY_EXISTS_HR)
                }
            },
            || {
                derive_calls += 1;
                Ok(0x1234_5678)
            },
            |d| sleeps.push(d),
        )
        .expect("两次 0x8000FFFF 后转为 ERROR_ALREADY_EXISTS 应派生成功");

        assert_eq!(sid, 0x1234_5678);
        assert_eq!(create_calls, 3);
        assert_eq!(derive_calls, 1);
        assert_eq!(
            sleeps,
            vec![Duration::from_millis(10), Duration::from_millis(20)]
        );
    }

    #[test]
    fn persistent_e_unexpected_falls_back_to_derive_after_bounded_retries() {
        let mut create_calls = 0usize;
        let mut derive_calls = 0usize;
        let mut sleeps = Vec::new();

        let sid = resolve_app_container_sid_with(
            || {
                create_calls += 1;
                Err(E_UNEXPECTED_HR)
            },
            || {
                derive_calls += 1;
                Ok(0xDEAD_BEEF)
            },
            |d| sleeps.push(d),
        )
        .expect("有界重试耗尽后仍应尝试 DeriveAppContainerSidFromAppContainerName 兜底");

        assert_eq!(sid, 0xDEAD_BEEF);
        assert_eq!(create_calls, 5);
        assert_eq!(derive_calls, 1);
        assert_eq!(
            sleeps,
            vec![
                Duration::from_millis(10),
                Duration::from_millis(20),
                Duration::from_millis(40),
                Duration::from_millis(80),
            ]
        );
    }

    #[test]
    fn already_exists_derives_without_sleeping() {
        let mut derive_calls = 0usize;
        let mut slept = false;

        let sid = resolve_app_container_sid_with(
            || Err(ERROR_ALREADY_EXISTS_HR),
            || {
                derive_calls += 1;
                Ok(0xCAFE_BABE)
            },
            |_| slept = true,
        )
        .expect("ERROR_ALREADY_EXISTS 应直接派生成功");

        assert_eq!(sid, 0xCAFE_BABE);
        assert_eq!(derive_calls, 1);
        assert!(!slept);
    }

    #[test]
    fn non_transient_error_fails_immediately_without_derive_fallback() {
        const E_ACCESSDENIED_HR: u32 = 0x8007_0005;
        let mut create_calls = 0usize;
        let mut derive_calls = 0usize;
        let mut slept = false;

        let err = resolve_app_container_sid_with(
            || {
                create_calls += 1;
                Err(E_ACCESSDENIED_HR)
            },
            || {
                derive_calls += 1;
                Ok(0xBAD)
            },
            |_| slept = true,
        )
        .expect_err("非瞬态权限错误不得重试或伪造派生");

        assert_eq!(err.kind(), io::ErrorKind::Unsupported);
        assert_eq!(create_calls, 1);
        assert_eq!(derive_calls, 0);
        assert!(!slept);
    }

    #[test]
    fn cache_does_not_freeze_transient_errors_under_concurrency_and_caches_once_ok() {
        let cache = Arc::new(AppContainerSidCache::new());
        let init_attempts = Arc::new(AtomicUsize::new(0));
        let create_attempts = Arc::new(AtomicUsize::new(0));

        let fail_threads = 8;
        let fail_barrier = Arc::new(Barrier::new(fail_threads));
        let mut handles = Vec::with_capacity(fail_threads);
        for _ in 0..fail_threads {
            let cache = Arc::clone(&cache);
            let barrier = Arc::clone(&fail_barrier);
            let init_attempts = Arc::clone(&init_attempts);
            handles.push(thread::spawn(move || {
                barrier.wait();
                cache.get_or_try_init(|| {
                    init_attempts.fetch_add(1, Ordering::SeqCst);
                    resolve_app_container_sid_with(
                        || Err(E_UNEXPECTED_HR),
                        || Err(E_UNEXPECTED_HR),
                        |_| {},
                    )
                })
            }));
        }
        for h in handles {
            let res = h.join().expect("工作线程不得 panic");
            assert!(res.is_err(), "第一阶段全部模拟失败，不应返回 Ok");
        }
        assert_eq!(init_attempts.load(Ordering::SeqCst), fail_threads);

        let ok_threads = 16;
        let ok_barrier = Arc::new(Barrier::new(ok_threads));
        let ok_init_calls = Arc::new(AtomicUsize::new(0));
        let mut ok_handles = Vec::with_capacity(ok_threads);
        for _ in 0..ok_threads {
            let cache = Arc::clone(&cache);
            let barrier = Arc::clone(&ok_barrier);
            let ok_init_calls = Arc::clone(&ok_init_calls);
            let create_attempts = Arc::clone(&create_attempts);
            ok_handles.push(thread::spawn(move || {
                barrier.wait();
                cache.get_or_try_init(|| {
                    ok_init_calls.fetch_add(1, Ordering::SeqCst);
                    resolve_app_container_sid_with(
                        || {
                            let n = create_attempts.fetch_add(1, Ordering::SeqCst);
                            if n < 2 {
                                Err(E_UNEXPECTED_HR)
                            } else {
                                Ok(0x51D0_2164)
                            }
                        },
                        || Err(E_UNEXPECTED_HR),
                        |d| thread::sleep(d.min(Duration::from_millis(2))),
                    )
                })
            }));
        }
        for h in ok_handles {
            let sid = h
                .join()
                .expect("工作线程不得 panic")
                .expect("瞬态恢复后全部线程应拿到同一 SID");
            assert_eq!(sid, 0x51D0_2164);
        }
        assert_eq!(
            ok_init_calls.load(Ordering::SeqCst),
            1,
            "互斥锁与双重检查应保证成功后只执行一次初始化"
        );

        let hit_threads = 16;
        let hit_barrier = Arc::new(Barrier::new(hit_threads));
        let mut hit_handles = Vec::with_capacity(hit_threads);
        for _ in 0..hit_threads {
            let cache = Arc::clone(&cache);
            let barrier = Arc::clone(&hit_barrier);
            let ok_init_calls = Arc::clone(&ok_init_calls);
            hit_handles.push(thread::spawn(move || {
                barrier.wait();
                cache.get_or_try_init(|| {
                    ok_init_calls.fetch_add(1, Ordering::SeqCst);
                    Ok(0x9999)
                })
            }));
        }
        for h in hit_handles {
            assert_eq!(h.join().unwrap().unwrap(), 0x51D0_2164);
        }
        assert_eq!(ok_init_calls.load(Ordering::SeqCst), 1);
    }
}
