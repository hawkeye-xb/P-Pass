#![cfg(target_os = "macos")]
#![allow(clippy::disallowed_methods)]

use std::process::Command;

use platform::HostingAdapter as _;
use platform::{verify_update_package, UpdatePackageCheck};

#[test]
fn publisher_check_does_not_use_an_expired_session_tempdir() {
    const CHILD: &str = "PPASS_UPDATE_TEMPDIR_TEST_CHILD";
    if std::env::var_os(CHILD).is_some() {
        if let Some(package) = std::env::var_os("PPASS_TEST_SIGNED_UPDATE") {
            let bytes = std::fs::read(package).unwrap();
            assert!(matches!(
                verify_update_package(&bytes, "0.13.3-test.2"),
                UpdatePackageCheck::Verified
            ));
        } else {
            let result = verify_update_package(b"invalid archive", "0.13.3-test.2");
            assert!(
                matches!(&result, UpdatePackageCheck::Rejected(reason) if reason.starts_with("解包失败")),
                "校验应能创建解包目录，并拒绝无效包，实际结果 {result:?}"
            );
        }
        return;
    }

    let scratch = tempfile::tempdir().unwrap();
    let output = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "publisher_check_does_not_use_an_expired_session_tempdir",
            "--nocapture",
        ])
        .env(CHILD, "1")
        .env("TMPDIR", scratch.path().join("expired"))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout).to_string()
            + &String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn macos_shell_relaunch_replaces_the_process_in_its_existing_session() {
    const CHILD: &str = "PPASS_UPDATE_EXEC_TEST_CHILD";
    if std::env::var_os(CHILD).is_some() {
        let pid = std::process::id().to_string().into();
        platform::hosting()
            .launch_updated_shell(std::path::Path::new("/bin/echo"), &[pid])
            .unwrap();
        panic!("a successful macOS exec must not return");
    }
    let child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "macos_shell_relaunch_replaces_the_process_in_its_existing_session",
        ])
        .env(CHILD, "1")
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let pid = child.id().to_string();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "{result:?}");
    let stdout = String::from_utf8(result.stdout).unwrap();
    assert_eq!(stdout.lines().last(), Some(pid.as_str()));
}
