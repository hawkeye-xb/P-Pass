//! #2478 / #2480 平台层受限库根句柄（`PinnedLibraryRoot`）契约测试。
//!
//! 覆盖跨平台核心安全不变量：
//! - 正常普通文件相对句柄逐级不跟随打开并返回精确长度与物理身份；
//! - 拒绝 `..`、绝对路径、反斜杠、空路径、`.`、目录、文件/目录符号链接与重解析点；
//! - 文件不可读（`PermissionDenied`）显式返回 `Refused` 而非 `NotFound`；
//! - 库根目录自身是符号链接/重解析点时拒绝打开；
//! - `PinnedLibraryRoot` 析构立即释放底层目录句柄，不阻塞后续目录移动/删除。

use std::fs;
use std::io::Read as _;

use platform::{ConfinedProbeOutcome, PinnedLibraryRoot};

#[test]
fn pinned_root_opens_regular_files_and_rejects_bad_paths_and_directories() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("library");
    fs::create_dir_all(root.join("originals/2026")).unwrap();
    let payload = b"confined-regular-file-bytes";
    fs::write(root.join("originals/2026/photo.jpg"), payload).unwrap();
    fs::create_dir_all(root.join("originals/subdir")).unwrap();

    let pinned = PinnedLibraryRoot::open(&root).unwrap();
    assert_eq!(pinned.canonical_root(), root.canonicalize().unwrap());

    let (mut file, stat) = pinned
        .open_confined_regular_file("originals/2026/photo.jpg")
        .unwrap();
    assert_eq!(stat.len, payload.len() as u64);
    assert_eq!(stat.identity.volume_id, pinned.root_identity().volume_id);
    let mut got = Vec::new();
    file.read_to_end(&mut got).unwrap();
    assert_eq!(got, payload);

    assert_eq!(
        pinned.probe_confined_regular_file("originals/2026/photo.jpg"),
        ConfinedProbeOutcome::RegularFile(stat)
    );
    assert_eq!(
        pinned.probe_confined_regular_file("originals/2026/does-not-exist.jpg"),
        ConfinedProbeOutcome::NotFound
    );
    assert_eq!(
        pinned.probe_confined_regular_file("originals/missing-dir/photo.jpg"),
        ConfinedProbeOutcome::NotFound
    );

    // 目录、越界、绝对路径、反斜杠、空路径一律 Refused，绝不归 NotFound。
    for bad in [
        "originals/subdir",
        "../outside.jpg",
        "originals/../../outside.jpg",
        "/etc/passwd",
        r"originals\2026\photo.jpg",
        "",
        ".",
    ] {
        assert_eq!(
            pinned.probe_confined_regular_file(bad),
            ConfinedProbeOutcome::Refused,
            "非法路径或目录必须被拒: {bad:?}"
        );
    }

    // 路径中间组件是普通文件时不是 NotFound，必须 Refused。
    assert_eq!(
        pinned.probe_confined_regular_file("originals/2026/photo.jpg/child.jpg"),
        ConfinedProbeOutcome::Refused
    );
}

#[cfg(feature = "test-support")]
#[test]
fn pinned_root_refuses_symlinks_junctions_and_permission_denied() {
    use platform::ConfinedOpenError;
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("library");
    let outside_dir = tmp.path().join("outside");
    fs::create_dir_all(root.join("originals")).unwrap();
    fs::create_dir_all(&outside_dir).unwrap();
    let outside_file = outside_dir.join("secret.jpg");
    fs::write(&outside_file, b"outside-secret").unwrap();

    // 1) 库根本身是目录链接/junction：拒绝打开。
    let dir_kind = platform::test_support::dir_link_kinds()
        .iter()
        .find(|k| !k.may_need_privilege)
        .expect("每平台至少一种免特权目录链接");
    let root_link = tmp.path().join("root-link");
    dir_kind.make(&root, &root_link).unwrap();
    assert!(
        matches!(
            PinnedLibraryRoot::open(&root_link),
            Err(ConfinedOpenError::Symlink)
        ),
        "库根本身是链接/junction 必须拒绝"
    );

    let pinned = PinnedLibraryRoot::open(&root).unwrap();

    // 2) 中间目录是链接/junction：绝不跟随，必返 Refused（而非 NotFound）。
    let dir_escape = root.join("originals/dir-escape");
    dir_kind.make(&outside_dir, &dir_escape).unwrap();
    assert_eq!(
        pinned.probe_confined_regular_file("originals/dir-escape/secret.jpg"),
        ConfinedProbeOutcome::Refused,
        "中间目录链接/junction 必须 Refused"
    );

    // 3) 最终文件是符号链接：有权限创建时必返 Refused。
    let file_escape = root.join("originals/file-escape.jpg");
    match platform::test_support::file_symlink(&outside_file, &file_escape) {
        Ok(()) => {
            assert_eq!(
                pinned.probe_confined_regular_file("originals/file-escape.jpg"),
                ConfinedProbeOutcome::Refused,
                "文件符号链接必须 Refused"
            );
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
            eprintln!("跳过文件符号链接子断言：缺少创建权限（{e}）");
        }
        Err(e) => panic!("创建文件符号链接失败：{e}"),
    }

    // 4) 目标文件不可读（PermissionDenied）：必返 Refused，绝不能伪装为 NotFound。
    let locked = root.join("originals/locked.jpg");
    fs::write(&locked, b"locked-bytes").unwrap();
    let _guard = platform::test_support::deny_file_read(&locked).unwrap();
    if fs::File::open(&locked).is_err() {
        assert!(
            matches!(
                pinned.open_confined_regular_file("originals/locked.jpg"),
                Err(ConfinedOpenError::PermissionDenied)
            ),
            "不可读文件必须明确报 PermissionDenied"
        );
        assert_eq!(
            pinned.probe_confined_regular_file("originals/locked.jpg"),
            ConfinedProbeOutcome::Refused,
            "不可读文件必须 Refused 而非 NotFound"
        );
    } else {
        eprintln!("跳过 PermissionDenied 子断言：当前特权用户绕过了文件读拒绝");
    }
}

#[test]
fn dropping_pinned_root_releases_directory_handle_for_unmount_or_removal() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("removable-lib");
    fs::create_dir_all(&root).unwrap();

    let pinned = PinnedLibraryRoot::open(&root).unwrap();
    drop(pinned);

    // 句柄释放后在 Unix 与 Windows 上都应可立即重命名与移除目录，不被残留句柄阻塞。
    let moved = tmp.path().join("removable-lib-moved");
    fs::rename(&root, &moved).unwrap();
    fs::remove_dir_all(&moved).unwrap();
    assert!(!moved.exists());
}

#[test]
fn confined_dir_supports_exclusive_create_atomic_no_replace_and_identity_unlink() {
    use platform::ConfinedPublishError;
    use std::io::Write as _;

    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("library");
    fs::create_dir_all(&root).unwrap();

    let pinned = PinnedLibraryRoot::open(&root).unwrap();
    let (dir, ancestors) = pinned
        .open_or_create_confined_dir("originals/dev1/2026/05")
        .unwrap();
    assert_eq!(dir.volume_id(), pinned.root_identity().volume_id);
    assert_eq!(
        platform::volume_id_of_path(&root.join("originals/dev1/2026/05")),
        Some(pinned.root_identity().volume_id)
    );

    let (mut tmp_file, tmp_stat) = dir.create_exclusive_file(".ppf-ingest-1-1.part").unwrap();
    tmp_file.write_all(b"intact-payload").unwrap();
    tmp_file.sync_all().unwrap();

    // 已存在占位文件与同名目录均不得被原子 no-replace 覆盖。
    let existing_file = root.join("originals/dev1/2026/05/IMG_1.jpg");
    fs::write(&existing_file, b"bad-placeholder").unwrap();
    let existing_dir = root.join("originals/dev1/2026/05/IMG_1-1.jpg");
    fs::create_dir_all(&existing_dir).unwrap();

    assert!(matches!(
        dir.rename_no_replace(
            &tmp_file,
            ".ppf-ingest-1-1.part",
            tmp_stat.identity,
            "IMG_1.jpg"
        ),
        Err(ConfinedPublishError::AlreadyExists)
    ));
    assert_eq!(fs::read(&existing_file).unwrap(), b"bad-placeholder");

    assert!(matches!(
        dir.rename_no_replace(
            &tmp_file,
            ".ppf-ingest-1-1.part",
            tmp_stat.identity,
            "IMG_1-1.jpg"
        ),
        Err(ConfinedPublishError::AlreadyExists)
    ));
    assert!(existing_dir.is_dir());

    // 空候选名原子发布成功，随后目录链 fsync 与轻量 stat 复核均一致。
    dir.rename_no_replace(
        &tmp_file,
        ".ppf-ingest-1-1.part",
        tmp_stat.identity,
        "IMG_1-2.jpg",
    )
    .unwrap();
    drop(tmp_file);
    dir.sync_dir().unwrap();
    for a in &ancestors {
        a.sync_dir().unwrap();
    }

    let published = pinned
        .stat_confined_regular_file("originals/dev1/2026/05/IMG_1-2.jpg")
        .unwrap();
    assert_eq!(published.identity, tmp_stat.identity);
    assert_eq!(published.len, b"intact-payload".len() as u64);

    // 同父目录替换临时名反证：外人把 tmp_name 换成了另一个文件，rename 必拒且 unlink_if_same_identity 不误删外人文件。
    let (mut tmp2, tmp2_stat) = dir.create_exclusive_file(".ppf-ingest-1-2.part").unwrap();
    tmp2.write_all(b"ours").unwrap();
    tmp2.sync_all().unwrap();
    drop(tmp2);
    let tmp2_path = root.join("originals/dev1/2026/05/.ppf-ingest-1-2.part");
    let foreign_path = root.join("originals/dev1/2026/05/foreign.bin");
    fs::write(&foreign_path, b"foreign-file").unwrap();
    fs::rename(&foreign_path, &tmp2_path).unwrap();

    let (reopened_foreign, _) = dir.open_regular_file(".ppf-ingest-1-2.part").unwrap();
    assert!(matches!(
        dir.rename_no_replace(
            &reopened_foreign,
            ".ppf-ingest-1-2.part",
            tmp2_stat.identity,
            "IMG_2.jpg"
        ),
        Err(ConfinedPublishError::IdentityMismatch)
    ));
    drop(reopened_foreign);
    assert!(
        !dir.unlink_if_same_identity(".ppf-ingest-1-2.part", tmp2_stat.identity)
            .unwrap(),
        "异身份文件绝不得被按身份清理误删"
    );
    assert_eq!(fs::read(&tmp2_path).unwrap(), b"foreign-file");
    assert!(!root.join("originals/dev1/2026/05/IMG_2.jpg").exists());

    // 精确匹配身份时 unlink_if_same_identity 成功清理本尝试拥有对象。
    assert!(dir
        .unlink_if_same_identity("IMG_1-2.jpg", published.identity)
        .unwrap());
    assert!(!root.join("originals/dev1/2026/05/IMG_1-2.jpg").exists());
}
