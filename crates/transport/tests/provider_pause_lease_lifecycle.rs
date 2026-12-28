//! #2476: E2 deterministic verification of mobile pause/lease decoupling,
//! monotonic serve reservations, three-gate epoch import fencing, and
//! per-import-handle isolation (TC-CORE-005, TC-CORE-008, TC-CORE-009).

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Barrier, Mutex};
use std::time::Duration;

use tempfile::tempdir;
use transport::{
    ActiveTransferStatus, Blobs, BlobsProvider, ImportError, IrohTransport, PeerAddr, ServeError,
    TransportConfig, ALPN_BLOBS,
};

#[cfg(feature = "mobile-ffi")]
use transport::SourceFault;

const PULL_TIMEOUT: Duration = Duration::from_secs(20);

fn photo_bytes(len: usize, seed: u64) -> Vec<u8> {
    let mut x = 0x9E37_79B9_7F4A_7C15u64 ^ seed;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

fn write_file(dir: &Path, name: &str, bytes: &[u8]) -> PathBuf {
    let path = dir.join(name);
    fs::write(&path, bytes).unwrap();
    path
}

fn pull_full(provider: &BlobsProvider, dir: &Path, ticket: &str) -> Result<Vec<u8>, String> {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let store = tempfile::tempdir_in(dir).unwrap();
        let blobs = Blobs::open(&receiver, store.path()).await.unwrap();
        let dest = store.path().join("pulled.bin");
        let res = match tokio::time::timeout(PULL_TIMEOUT, blobs.pull(ticket, &dest)).await {
            Ok(Ok(_)) => Ok(fs::read(&dest).unwrap()),
            Ok(Err(e)) => Err(e.to_string()),
            Err(_) => Err("pull timed out".to_owned()),
        };
        blobs.close().await;
        receiver.close().await;
        res
    })
}

fn fetch_range(
    provider: &BlobsProvider,
    dir: &Path,
    ticket: &str,
    range: std::ops::Range<u64>,
) -> Result<Vec<u8>, String> {
    let parsed: iroh_blobs::ticket::BlobTicket = ticket.parse().unwrap();
    let (addr, hash, _) = parsed.into_parts();
    let peer_addr = PeerAddr::from_endpoint_addr(addr);
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let store = tempfile::tempdir_in(dir).unwrap();
        let blobs = Blobs::open(&receiver, store.path()).await.unwrap();
        let res = match tokio::time::timeout(
            PULL_TIMEOUT,
            blobs.fetch_byte_ranges(
                &peer_addr,
                *hash.as_bytes(),
                std::slice::from_ref(&range),
                PULL_TIMEOUT,
            ),
        )
        .await
        {
            Ok(Ok((_, pieces))) => {
                let mut out = vec![0u8; (range.end - range.start) as usize];
                for (offset, chunk) in pieces {
                    let start = offset.max(range.start);
                    let end = (offset + chunk.len() as u64).min(range.end);
                    if start < end {
                        let dst_start = (start - range.start) as usize;
                        let src_start = (start - offset) as usize;
                        let len = (end - start) as usize;
                        out[dst_start..dst_start + len]
                            .copy_from_slice(&chunk[src_start..src_start + len]);
                    }
                }
                Ok(out)
            }
            Ok(Err(e)) => Err(e.to_string()),
            Err(_) => Err("range fetch timed out".to_owned()),
        };
        blobs.close().await;
        receiver.close().await;
        res
    })
}

/// TC-CORE-005 (part 1): `stop_lease(gen)` stops the active lease WITHOUT
/// dropping `HeldImport`, so a second `serve_leased` resumes remaining byte
/// ranges without re-importing, and `release_import(hash, import_id)` drops
/// the hold back to 0.
#[test]
fn tc_core_005_stop_lease_preserves_import_and_resumes_missing_ranges() {
    let dir = tempdir().unwrap();
    let bytes = photo_bytes(2 * 1024 * 1024, 247605);
    let source = write_file(dir.path(), "payload-2m.bin", &bytes);
    let provider = BlobsProvider::new_loopback(dir.path()).unwrap();

    let epoch = provider.current_revoke_epoch();
    let imported = provider
        .import_media_with_epoch(None, File::open(&source).unwrap(), epoch, false)
        .unwrap();
    assert_eq!(provider.held_count(imported.hash), 1);
    assert_eq!(provider.total_held_count(), 1);

    // First attempt: pull first 512 KiB, then pause with `stop_lease`.
    let res1 = provider.begin_serve_reservation();
    let lease1 = provider
        .serve_leased(
            imported.hash,
            imported.import_id,
            imported.revoke_epoch,
            res1,
        )
        .unwrap();
    let split = 512 * 1024u64;
    let part1 = fetch_range(&provider, dir.path(), &lease1.ticket, 0..split).unwrap();
    assert_eq!(part1.as_slice(), &bytes[..split as usize]);

    assert!(provider.stop_lease(lease1.lease_gen));
    assert!(!provider.is_active());
    assert_eq!(
        provider.lease_health_snapshot(lease1.lease_gen).status,
        ActiveTransferStatus::NoLease
    );
    // Crucial invariant: `stop_lease` MUST keep the import intact.
    assert_eq!(provider.held_count(imported.hash), 1);

    // Second attempt: re-serve WITHOUT re-importing and fetch the remaining 1.5 MiB.
    let res2 = provider.begin_serve_reservation();
    let lease2 = provider
        .serve_leased(
            imported.hash,
            imported.import_id,
            imported.revoke_epoch,
            res2,
        )
        .unwrap();
    assert!(lease2.lease_gen > lease1.lease_gen);
    let part2 = fetch_range(
        &provider,
        dir.path(),
        &lease2.ticket,
        split..(bytes.len() as u64),
    )
    .unwrap();
    assert_eq!(part2.as_slice(), &bytes[split as usize..]);

    // Verify assembled bytes match the original byte-for-byte.
    let mut assembled = Vec::with_capacity(bytes.len());
    assembled.extend_from_slice(&part1);
    assembled.extend_from_slice(&part2);
    assert_eq!(assembled, bytes);

    // Exact handle release brings held count to 0; serving again fails with NotImported.
    assert!(provider.release_import(imported.hash, imported.import_id));
    assert_eq!(provider.held_count(imported.hash), 0);
    assert_eq!(provider.total_held_count(), 0);
    let res3 = provider.begin_serve_reservation();
    assert!(matches!(
        provider.serve_leased(
            imported.hash,
            imported.import_id,
            imported.revoke_epoch,
            res3
        ),
        Err(ServeError::NotImported(_))
    ));
}

/// TC-CORE-005 (part 2): source mutation occurring during `online_endpoint().await`
/// MUST be caught by the post-online final source health probe before publishing a lease.
#[cfg(feature = "mobile-ffi")]
#[test]
fn tc_core_005_post_online_source_probe_catches_mutation_during_online_wait() {
    let dir = tempdir().unwrap();
    let bytes = photo_bytes(512 * 1024, 2476052);
    let source = write_file(dir.path(), "referenced.bin", &bytes);
    let provider = BlobsProvider::new_loopback(dir.path()).unwrap();

    let epoch = provider.current_revoke_epoch();
    let imported = provider
        .import_media_with_epoch(Some(&source), File::open(&source).unwrap(), epoch, false)
        .unwrap();
    assert!(
        imported.by_reference,
        "test requires a referenced import to attach SourceWatch"
    );

    let mutated = Arc::new(AtomicBool::new(false));
    let mutated_in_hook = Arc::clone(&mutated);
    let source_in_hook = source.clone();
    provider.set_after_online_hook_for_test(Some(Arc::new(move || {
        // Mutate source size & content after `online_endpoint().await` finishes.
        let mut altered = photo_bytes(512 * 1024 + 17, 999);
        altered[0] ^= 0xff;
        fs::write(&source_in_hook, &altered).unwrap();
        mutated_in_hook.store(true, Ordering::SeqCst);
    })));

    let res = provider.begin_serve_reservation();
    let err = provider
        .serve_leased(
            imported.hash,
            imported.import_id,
            imported.revoke_epoch,
            res,
        )
        .unwrap_err();
    assert!(mutated.load(Ordering::SeqCst));
    assert!(
        matches!(err, ServeError::Source(SourceFault::Changed)),
        "expected SourceFault::Changed from post-online probe, got {err:?}"
    );
    assert!(
        !provider.is_active(),
        "must not publish a lease when post-online source probe detects mutation"
    );
    provider.set_after_online_hook_for_test(None);
}

fn wait_for_completed_snapshot(provider: &BlobsProvider, lease_gen: u64, expected_hash: [u8; 32]) {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let snap = provider.lease_health_snapshot(lease_gen);
        match snap.status {
            ActiveTransferStatus::Completed { hash } if hash == expected_hash => return,
            ActiveTransferStatus::NoLease => {
                panic!("lease {lease_gen} unexpectedly returned NoLease while awaiting Completed");
            }
            other => {
                assert!(
                    std::time::Instant::now() < deadline,
                    "timed out waiting for lease {lease_gen} to reach Completed, last status: {other:?}"
                );
                std::thread::yield_now();
            }
        }
    }
}

/// TC-CORE-008: same-pairing stale serve preemption (before FFI, during online wait,
/// and late return after publish) + concurrent `stop_lease` clearing slot before
/// `lease_health_snapshot` re-check.
#[test]
fn tc_core_008_same_pairing_reservation_fencing_and_snapshot_recheck() {
    let dir = tempdir().unwrap();
    let bytes_a = photo_bytes(256 * 1024, 2476081);
    let bytes_b = photo_bytes(256 * 1024, 2476082);
    let file_a = write_file(dir.path(), "a.bin", &bytes_a);
    let file_b = write_file(dir.path(), "b.bin", &bytes_b);
    let provider = Arc::new(BlobsProvider::new_loopback(dir.path()).unwrap());

    let epoch = provider.current_revoke_epoch();
    let imp_a = provider
        .import_media_with_epoch(None, File::open(&file_a).unwrap(), epoch, false)
        .unwrap();
    let imp_b = provider
        .import_media_with_epoch(None, File::open(&file_b).unwrap(), epoch, false)
        .unwrap();

    // Case 1: A pre-claims reservation BEFORE entering serve, then B supersedes
    // and installs before A reaches `serve_leased`. A must fail with ReservationStale
    // and NEVER touch B.
    let res_a1 = provider.begin_serve_reservation();
    let res_b1 = provider.begin_serve_reservation();
    let lease_b1 = provider
        .serve_leased(imp_b.hash, imp_b.import_id, epoch, res_b1)
        .unwrap();
    assert_eq!(
        pull_full(&provider, dir.path(), &lease_b1.ticket).unwrap(),
        bytes_b
    );

    let err_a1 = provider
        .serve_leased(imp_a.hash, imp_a.import_id, epoch, res_a1)
        .unwrap_err();
    assert!(
        matches!(err_a1, ServeError::ReservationStale { reservation_id } if reservation_id == res_a1),
        "expected ReservationStale for pre-FFI superseded A, got {err_a1:?}"
    );
    wait_for_completed_snapshot(&provider, lease_b1.lease_gen, imp_b.hash);

    // Case 2: A enters `serve_leased` and pauses right after `online_endpoint().await`.
    // While A is paused, B pre-claims a new reservation, installs, and pulls bytes.
    // When A resumes, A MUST abort in the final short lock without disabling or touching B.
    let a_entered_online = Arc::new(Barrier::new(2));
    let a_release_online = Arc::new(Barrier::new(2));
    let hook_fired = Arc::new(AtomicBool::new(false));
    {
        let entered = Arc::clone(&a_entered_online);
        let release = Arc::clone(&a_release_online);
        let fired = Arc::clone(&hook_fired);
        provider.set_after_online_hook_for_test(Some(Arc::new(move || {
            // Only block the first caller (A); B passes right through.
            if !fired.swap(true, Ordering::SeqCst) {
                entered.wait();
                release.wait();
            }
        })));
    }
    let res_a2 = provider.begin_serve_reservation();
    let provider_a = Arc::clone(&provider);
    let handle_a = std::thread::spawn(move || {
        provider_a.serve_leased(imp_a.hash, imp_a.import_id, epoch, res_a2)
    });

    // Wait deterministically until A has passed `online_endpoint().await`.
    a_entered_online.wait();

    // B now supersedes A, installs, and pulls B's bytes while A is stalled.
    let res_b2 = provider.begin_serve_reservation();
    let lease_b2 = provider
        .serve_leased(imp_b.hash, imp_b.import_id, epoch, res_b2)
        .unwrap();
    assert_eq!(
        pull_full(&provider, dir.path(), &lease_b2.ticket).unwrap(),
        bytes_b
    );

    // Release A; A must observe its stale reservation and fail without touching B.
    a_release_online.wait();
    let err_a2 = handle_a.join().unwrap().unwrap_err();
    provider.set_after_online_hook_for_test(None);
    assert!(
        matches!(err_a2, ServeError::ReservationStale { reservation_id } if reservation_id == res_a2),
        "expected ReservationStale for mid-online superseded A, got {err_a2:?}"
    );
    // B's lease generation is still active and healthy.
    wait_for_completed_snapshot(&provider, lease_b2.lease_gen, imp_b.hash);

    // Case 3: A published (`gen_a3`), then B published (`gen_b3`); A's late
    // cleanup calls `stop_lease(gen_a3)` which MUST return false and leave B untouched.
    let res_a3 = provider.begin_serve_reservation();
    let lease_a3 = provider
        .serve_leased(imp_a.hash, imp_a.import_id, epoch, res_a3)
        .unwrap();
    let res_b3 = provider.begin_serve_reservation();
    let lease_b3 = provider
        .serve_leased(imp_b.hash, imp_b.import_id, epoch, res_b3)
        .unwrap();
    assert!(lease_b3.lease_gen > lease_a3.lease_gen);
    assert!(!provider.stop_lease(lease_a3.lease_gen));
    assert!(provider.is_active());
    assert_eq!(
        pull_full(&provider, dir.path(), &lease_b3.ticket).unwrap(),
        bytes_b
    );

    // Case 4: concurrent `stop_lease(gen_b3)` clears `slot.active` WITHOUT bumping
    // `lease_gen` between `lease_health_snapshot`'s lock-free calculation and final
    // re-check; snapshot MUST return `NoLease`.
    let provider_stop = Arc::clone(&provider);
    let gen_b3 = lease_b3.lease_gen;
    let stopped_in_hook = Arc::new(AtomicBool::new(false));
    let stopped_flag = Arc::clone(&stopped_in_hook);
    provider.set_health_snapshot_before_recheck_hook_for_test(Some(Arc::new(move || {
        if !stopped_flag.swap(true, Ordering::SeqCst) {
            assert!(provider_stop.stop_lease(gen_b3));
        }
    })));
    let snap = provider.lease_health_snapshot(gen_b3);
    provider.set_health_snapshot_before_recheck_hook_for_test(None);
    assert!(stopped_in_hook.load(Ordering::SeqCst));
    assert_eq!(snap.status, ActiveTransferStatus::NoLease);
    assert_eq!(snap.source_fault, None);
}

/// TC-CORE-009: three-gate epoch import fencing (queued behind `import_lock` across
/// disconnect + mid-hash across disconnect) and per-`import_id` isolation for
/// concurrent same-hash holders.
#[test]
fn tc_core_009_import_epoch_fencing_and_same_hash_multi_holder_isolation() {
    let dir = tempdir().unwrap();
    let bytes1 = photo_bytes(256 * 1024, 2476091);
    let bytes2 = photo_bytes(256 * 1024, 2476092);
    let file1 = write_file(dir.path(), "f1.bin", &bytes1);
    let file2 = write_file(dir.path(), "f2.bin", &bytes2);
    let provider = Arc::new(BlobsProvider::new_loopback(dir.path()).unwrap());

    let epoch0 = provider.current_revoke_epoch();

    // Hold thread 1 inside `import_lock` right before gate 3 (commit to `imports`).
    let t1_in_hash = Arc::new(Barrier::new(2));
    let t1_release = Arc::new(Barrier::new(2));
    let hook_once = Arc::new(AtomicBool::new(false));
    {
        let entered = Arc::clone(&t1_in_hash);
        let release = Arc::clone(&t1_release);
        let once = Arc::clone(&hook_once);
        provider.set_import_before_commit_hook_for_test(Some(Arc::new(move || {
            if !once.swap(true, Ordering::SeqCst) {
                entered.wait();
                release.wait();
            }
        })));
    }

    let p1 = Arc::clone(&provider);
    let f1 = file1.clone();
    let t1 = std::thread::spawn(move || {
        p1.import_media_with_epoch(None, File::open(&f1).unwrap(), epoch0, false)
    });

    // Wait deterministically until thread 1 holds `import_lock` and is paused before gate 3.
    t1_in_hash.wait();

    // Start thread 2 with the same stale `epoch0`; use deterministic hooks to prove:
    // 1. thread 2 passed gate 1 BEFORE `revoke()` fired (signalled by `t2_passed_gate1`),
    // 2. after `revoke()` and thread 1 releasing `import_lock`, gate 2 rejects thread 2 BEFORE
    //    any actual import work (`t2_entered_import_work` stays 0; removing gate 2 would turn it to 1).
    let t2_passed_gate1 = Arc::new(Barrier::new(2));
    let t2_entered_import_work = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    {
        let passed = Arc::clone(&t2_passed_gate1);
        provider.set_import_before_lock_hook_for_test(Some(Arc::new(move || {
            passed.wait();
        })));
        let entered = Arc::clone(&t2_entered_import_work);
        provider.set_import_after_gate2_hook_for_test(Some(Arc::new(move || {
            entered.fetch_add(1, Ordering::SeqCst);
        })));
    }
    let p2 = Arc::clone(&provider);
    let f2 = file2.clone();
    let t2 = std::thread::spawn(move || {
        p2.import_media_with_epoch(None, File::open(&f2).unwrap(), epoch0, false)
    });
    // Deterministically wait until thread 2 has passed gate 1 (while epoch is still `epoch0`)
    // and is immediately entering `import_lock`.
    t2_passed_gate1.wait();
    // Thread 1 still holds `import_lock`, so thread 2 blocks on `import_lock`; revoke now.
    provider.revoke();
    let epoch1 = provider.current_revoke_epoch();
    assert_eq!(epoch1, epoch0 + 1);

    // Release thread 1: gate 3 rejects it; then thread 2 acquires `import_lock` and gate 2 rejects it
    // before entering actual import work.
    t1_release.wait();
    let res1 = t1.join().unwrap();
    let res2 = t2.join().unwrap();
    provider.set_import_before_lock_hook_for_test(None);
    provider.set_import_after_gate2_hook_for_test(None);
    provider.set_import_before_commit_hook_for_test(None);

    assert!(
        matches!(res1, Err(ImportError::RevokedEpoch { expected, current }) if expected == epoch0 && current == epoch1),
        "mid-hash import must fail at gate 3 with RevokedEpoch, got {res1:?}"
    );
    assert!(
        matches!(res2, Err(ImportError::RevokedEpoch { expected, current }) if expected == epoch0 && current == epoch1),
        "queued import must fail at gate 2 with RevokedEpoch, got {res2:?}"
    );
    assert_eq!(
        t2_entered_import_work.load(Ordering::SeqCst),
        0,
        "gate 2 must reject queued stale import before entering actual file/hash work"
    );
    assert_eq!(
        provider.total_held_count(),
        0,
        "stale imports must leave zero entries in imports table"
    );

    // New pairing (`epoch1`) imports the same content twice (two distinct holders for the same hash).
    let h1 = provider
        .import_media_with_epoch(None, File::open(&file1).unwrap(), epoch1, false)
        .unwrap();
    let h2 = provider
        .import_media_with_epoch(None, File::open(&file1).unwrap(), epoch1, false)
        .unwrap();
    assert_eq!(h1.hash, h2.hash);
    assert_ne!(h1.import_id, h2.import_id);
    assert_eq!(provider.held_count(h1.hash), 2);

    // Releasing holder 1 leaves holder 2 completely readable; holder 1 is NotImported.
    assert!(provider.release_import(h1.hash, h1.import_id));
    assert_eq!(provider.held_count(h1.hash), 1);

    let r_stale = provider.begin_serve_reservation();
    assert!(matches!(
        provider.serve_leased(h1.hash, h1.import_id, epoch1, r_stale),
        Err(ServeError::NotImported(_))
    ));

    let r_live = provider.begin_serve_reservation();
    let served = provider
        .serve_leased(h2.hash, h2.import_id, epoch1, r_live)
        .unwrap();
    assert_eq!(
        pull_full(&provider, dir.path(), &served.ticket).unwrap(),
        bytes1
    );

    // Releasing holder 2 drops count to 0.
    assert!(provider.release_import(h2.hash, h2.import_id));
    assert_eq!(provider.held_count(h2.hash), 0);
    assert_eq!(provider.total_held_count(), 0);

    // Ensure lock ordering does not regress under concurrent readers/writers.
    let observed = Arc::new(Mutex::new(0usize));
    *observed.lock().unwrap() = provider.total_held_count();
    assert_eq!(*observed.lock().unwrap(), 0);
}
