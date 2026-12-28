//! #1629 (`sqlx 0.9.1` + `libsqlite3-sys 0.40.0`) 存量库升级兼容集成测试。
//!
//! 夹具 `tests/fixtures/v086_migrated_0018.sqlite` 为纯合成测试数据（不含任何真实用户或
//! 设备信息），在 `origin/main` 提交 `b4bac94096ce509031d22fb94974a8f116177a7d`（`sqlx 0.8.6`
//! / `libsqlite3-sys 0.30.1` / bundled SQLite `3.46.0`）下通过 `Db::open` 跑完 `0001`–`0018`
//! 全部 18 条迁移、写入合成样本行并执行 `PRAGMA wal_checkpoint(TRUNCATE)` 后生成。

use std::path::{Path, PathBuf};

use sqlx::sqlite::SqliteConnectOptions;
use sqlx::{ConnectOptions, Connection, Row};
use storage::{Asset, Db, FlowGrant, FlowGrantState, Pairing, Role};

const EXPECTED_V086_CHECKSUMS: &[(i64, &str)] = &[
    (1, "41BF24B62F85127928EE59B442B7E95959A1B134B8EF55555C2E859DCF21E1C9FEEEF109A1AE84F7A2D71B4B878FB62B"),
    (2, "2BE5CC4726F0EE3EE97BABF7FB094F0304A402A941655C0AFB54397470E51EC60CA3FE78999F874A8508EC320188F571"),
    (3, "604BFB3CB42556EF7938C7A7AD803576ED1D271D0C7EB473BF721EA893B2A573E89F5AC807A4DDEB58FF9BE596E46505"),
    (4, "18813B114A8D9F6468D6A059EE5EDE7E87FCACAE9285708690E3918C1F1A91DC67A386C151462E42075D411E1066A694"),
    (5, "F817AE99659F7F816EB2382D61C87520AF1DC9B7F8967B125A99258D68DEDA67666C414D312575BE022054420F68B08E"),
    (6, "2390A3C6F1491305BE423F16B6A15D5B9AB5B842BB9C522945669FE00F0C7A83E493A5A3DD9BE3AA7C5B5198CE864D58"),
    (7, "CD4AFF913B595568409EE245E75C9D1F8DE0564EB885BD9256208438FDC028DBA70B46F8EB107400A7CAA5F34DF2DD42"),
    (8, "AD7DD425246565506C61199DAF11112AD00EE6D2FF7B89E33ACF09FE099D8EADA14F2118962CBF12575FB3EA4CACD3D2"),
    (9, "9A50AEE45168E5235180D499FF8A62D34E7D4CF16823D411496E9A4FF363C3207458FAE6C8C0F1338E1A24BDBB772EC9"),
    (10, "B167F0A1E0369AEA434CEEF592AEC7E757EE62BCFC58D2FF0314E84BAF837CD29271DA0F8D3B3437F3E03420ACC6780C"),
    (11, "00A741C5E574147546E4E5FAD7DB01422BD3E9C9B6AA85E340F5CCAD792FD26500C198741B1D5CB09DB9E1B9FBF39D7B"),
    (12, "E04245D3A4DA1CF7B3BEADE8E1A817A5E962BCDF1151F981B7C488FB101006363DF7F5FFE1FDE81449E90C70CAD9BBE3"),
    (13, "69F292D67E86CE456349150C510A159525A48F80051CACC9814F79216982D5A6E8DFE198A7D7B1FFC611F36A83265CFE"),
    (14, "6B7E149AF4CC28028A8C0EA2B3C305E160312BF946EE15E57B5C13D4E186AF53125318665EDE2A400B3C49DBA2F338E3"),
    (15, "05E1D75764DA59BA6C226FA7304ADA1EF1739B5519212D160C7398415702747FB3BF5E4DB424593953A953594CFDA363"),
    (16, "5B15180FEAC3424F736F49C7751A24375C65CD41DF43120FF9AEAD5CD91D55F5F778A00EC5FCC834346FF22FB8A64ED1"),
    (17, "E7F7015A26DD5851F21A8C19D715581C94847C163EB086DB1E0A005FB7C15AE5906AACAFCAB1969E0EFFD088188A1F0E"),
    (18, "B58C695A64D2D3765FDC4D858005FB1E3DDF81361D4E99EED8E9B79B437CFCB4347650E8EBD10B0AE79AB28B19B5F9F4"),
];

fn fixture_path() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/v086_migrated_0018.sqlite")
}

fn parse_sqlite_semver(raw: &str) -> (u32, u32, u32) {
    let mut parts = raw.split('.');
    let major = parts.next().unwrap().parse().unwrap();
    let minor = parts.next().unwrap().parse().unwrap();
    let patch = parts.next().unwrap_or("0").parse().unwrap();
    (major, minor, patch)
}

async fn read_migration_checksums(path: &Path) -> (String, Vec<(i64, String)>) {
    let opts = SqliteConnectOptions::new().filename(path).read_only(true);
    let mut conn = opts.connect().await.expect("open readonly sqlite");
    let ver: String = sqlx::query_scalar("SELECT sqlite_version()")
        .fetch_one(&mut conn)
        .await
        .expect("query sqlite_version");
    let rows =
        sqlx::query("SELECT version, hex(checksum) AS csum FROM _sqlx_migrations ORDER BY version")
            .fetch_all(&mut conn)
            .await
            .expect("read _sqlx_migrations");
    let checksums = rows
        .into_iter()
        .map(|r| (r.get::<i64, _>("version"), r.get::<String, _>("csum")))
        .collect();
    conn.close().await.expect("close readonly conn");
    (ver, checksums)
}

#[tokio::test]
async fn v086_migrated_fixture_opens_cleanly_under_sqlx_09_preserving_checksums_and_data() {
    let src = fixture_path();
    assert!(src.exists(), "missing fixture: {}", src.display());

    let dir = tempfile::tempdir().expect("tempdir");
    let copied = dir.path().join("index.sqlite");
    std::fs::copy(&src, &copied).expect("copy v0.8.6 fixture");

    // 1. 升级前核对 0.8.6 夹具本身的 18 条 SHA-384 校验和与运行期 SQLite 版本（>= 3.54.0）。
    let (sqlite_ver, before_checksums) = read_migration_checksums(&copied).await;
    assert!(
        parse_sqlite_semver(&sqlite_ver) >= (3, 54, 0),
        "bundled SQLite must be >= 3.54.0 to clear RUSTSEC-2026-0459, got {sqlite_ver}"
    );
    assert_eq!(before_checksums.len(), EXPECTED_V086_CHECKSUMS.len());
    for ((ver, csum), (exp_ver, exp_csum)) in
        before_checksums.iter().zip(EXPECTED_V086_CHECKSUMS.iter())
    {
        assert_eq!(ver, exp_ver);
        assert_eq!(csum, exp_csum, "fixture checksum mismatch at v{ver}");
    }

    // 2. 使用 sqlx 0.9.1 Db::open 打开同一 0.8.6 存量文件，无迁移报错且样本数据完整可读。
    let db = Db::open(&copied)
        .await
        .expect("sqlx 0.9.1 must open v0.8.6 migrated db cleanly");

    let node_id = vec![0xA1u8; 32];
    let old_hash = vec![0xB2u8; 32];
    let old_asset = db
        .get_asset(&old_hash)
        .await
        .expect("get old asset")
        .expect("seeded 0.8.6 asset must exist");
    assert_eq!(old_asset.rel_path, "originals/a1a1a1a1/2026/07/IMG_086.jpg");
    assert_eq!(old_asset.thumbhash, Some(vec![0x01, 0x02, 0x03]));
    assert_eq!(old_asset.thumb_state, 1);
    assert_eq!(old_asset.meta_state, 1);

    let devices = db.list_devices().await.expect("list_devices");
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].profile.name, "Fixture-v086");
    assert_eq!(
        devices[0].pairing.as_ref().expect("seeded pairing").id,
        "pair-v086"
    );

    let old_grant = db
        .flow_grant(&node_id, "pair-v086", 1)
        .await
        .expect("get old grant")
        .expect("seeded 0.8.6 grant must exist");
    assert_eq!(old_grant.lease_token, "lease-v086");
    assert_eq!(old_grant.state, FlowGrantState::Active);
    assert_eq!(old_grant.source_kind, None);
    assert_eq!(old_grant.source_album, None);
    assert_eq!(old_grant.capture_at_ms, 0);

    // 3. 验证 0.9.1 下写入新资产、新交付租约与配对轮换均正常。
    let new_hash = vec![0xC3u8; 32];
    let new_asset = Asset {
        hash: new_hash.clone(),
        rel_path: "originals/a1a1a1a1/2026/07/IMG_091.jpg".to_string(),
        media_type: "image/jpeg".to_string(),
        bytes: 8192,
        taken_at: Some(1_750_000_004_000),
        width: Some(1920),
        height: Some(1080),
        src_device: node_id.clone(),
        added_at: 1_750_000_005_000,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    };
    db.insert_asset(&new_asset)
        .await
        .expect("insert_asset under 0.9.1");
    assert!(db.get_asset(&new_hash).await.unwrap().is_some());

    let new_grant = FlowGrant {
        node_id: node_id.clone(),
        queue_sequence: 2,
        pairing_id: "pair-v086".to_string(),
        lease_token: "lease-091".to_string(),
        content_hash: new_hash.clone(),
        file_name: "IMG_091.jpg".to_string(),
        media_type: "image/jpeg".to_string(),
        provider: "provider-091".to_string(),
        state: FlowGrantState::Active,
        receipt_id: None,
        source: "picked".to_string(),
        source_kind: None,
        source_album: None,
        capture_at_ms: 0,
        pair_group_id: None,
        pair_role: None,
        pair_kind: None,
        pair_primary_hash: None,
    };
    db.upsert_flow_grant_at(&new_grant, 1_750_000_006_000)
        .await
        .expect("upsert_flow_grant_at under 0.9.1");
    assert!(db
        .flow_grant(&node_id, "pair-v086", 2)
        .await
        .unwrap()
        .is_some());

    let rotated = Pairing {
        id: "pair-091".to_string(),
        node_id: node_id.clone(),
        role: Role::Viewer,
        paired_at: 1_750_000_007_000,
    };
    db.accept_pairing(&node_id, "IgnoredRename", &rotated)
        .await
        .expect("accept_pairing rotation");
    let devices_after = db.list_devices().await.unwrap();
    assert_eq!(devices_after[0].profile.name, "Fixture-v086");
    assert_eq!(devices_after[0].pairing.as_ref().unwrap().id, "pair-091");

    let rotated_grant = FlowGrant {
        node_id: node_id.clone(),
        queue_sequence: 1,
        pairing_id: "pair-091".to_string(),
        lease_token: "lease-091-b".to_string(),
        content_hash: new_hash,
        file_name: "IMG_091.jpg".to_string(),
        media_type: "image/jpeg".to_string(),
        provider: "provider-091".to_string(),
        state: FlowGrantState::Active,
        receipt_id: None,
        source: "picked".to_string(),
        source_kind: None,
        source_album: None,
        capture_at_ms: 0,
        pair_group_id: None,
        pair_role: None,
        pair_kind: None,
        pair_primary_hash: None,
    };
    db.upsert_flow_grant_at(&rotated_grant, 1_750_000_008_000)
        .await
        .expect("upsert_flow_grant_at after rotation");

    db.close().await;

    // 4. 逐条核对升级后 18 条 SHA-384 校验和仍 100% 一致，并验证 copy::vacuum_into 与 table_counts。
    let (_, after_checksums) = read_migration_checksums(&copied).await;
    assert_eq!(&after_checksums[..before_checksums.len()], before_checksums);
    assert_eq!(after_checksums[18].0, 19);
    assert_eq!(after_checksums[19].0, 20);

    let vacuumed = dir.path().join("vacuumed.sqlite");
    storage::copy::vacuum_into(&copied, &vacuumed)
        .await
        .expect("vacuum_into");
    let (integrity_ok, counts) = storage::copy::table_counts(&vacuumed)
        .await
        .expect("table_counts");
    assert!(integrity_ok, "PRAGMA integrity_check must return ok");

    let count_of = |name: &str| {
        counts
            .iter()
            .find(|(t, _)| t == name)
            .map(|(_, n)| *n)
            .unwrap_or(-1)
    };
    assert_eq!(count_of("_sqlx_migrations"), 20);
    assert_eq!(count_of("asset"), 2);
    assert_eq!(count_of("device_profile"), 1);
    assert_eq!(count_of("pairing"), 1);
    assert_eq!(count_of("flow_delivery"), 1);
}

#[tokio::test]
async fn v086_fixture_with_future_migration_is_rejected_as_schema_newer_than_binary() {
    let dir = tempfile::tempdir().expect("tempdir");
    let copied = dir.path().join("future.sqlite");
    std::fs::copy(fixture_path(), &copied).expect("copy v0.8.6 fixture");

    let opts = SqliteConnectOptions::new().filename(&copied);
    let mut conn = opts.connect().await.expect("open fixture");
    sqlx::query(
        "INSERT INTO _sqlx_migrations (version, description, success, checksum, execution_time)
         VALUES (99999, 'future schema', 1, x'00', 0)",
    )
    .execute(&mut conn)
    .await
    .expect("insert future migration row");
    conn.close().await.expect("close conn");

    let err = Db::open(&copied)
        .await
        .err()
        .expect("must refuse newer schema");
    assert!(err.is_schema_newer_than_binary(), "unexpected error: {err}");
}
