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
