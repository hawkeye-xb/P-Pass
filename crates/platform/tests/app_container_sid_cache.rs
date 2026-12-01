//! #2164：Windows AppContainer SID 初始化竞态与可重试缓存状态机测试（跨平台可运行）。
//!
//! 覆盖 `platform::isolated::{AppContainerSidCache, resolve_app_container_sid_with}`：
//! 1. `CreateAppContainerProfile` 返回 `0x8000FFFF`（`E_UNEXPECTED`）等并发瞬态错误时，
//!    先做短时指数退避重试，再尝试 `DeriveAppContainerSidFromAppContainerName` 兜底；
//! 2. `ERROR_ALREADY_EXISTS`（`0x800700B7`）直接走派生；非瞬态错误立即返回 `Err`，不伪造派生；
//! 3. 瞬态失败绝不写死进缓存——后续调用可继续重试并成功；一旦成功获取 SID，多线程并发
//!    调用全部拿到同一 SID 且不再重复执行初始化。

use std::io;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Barrier};
use std::thread;
use std::time::Duration;

use platform::isolated::{
    resolve_app_container_sid_with, AppContainerSidCache, ERROR_ALREADY_EXISTS_HR, E_UNEXPECTED_HR,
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

    // 第一阶段：并发触发瞬态失败（0x8000FFFF 且派生也暂时失败），不能锁死缓存。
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

    // 第二阶段：16 线程同时冲刺初始化，前 2 次 Create 返回 0x8000FFFF 后恢复成功；
    // 成功后只能写入一次缓存，全部线程拿到同一个 SID。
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

    // 第三阶段：已有成功缓存时并发读取，不再进入初始化回调。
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
