//! msg_key dictionary — Rust-side registry for protocol and desktop-native keys.
//!
//! Only keys directly referenced or rendered by Rust live here:
//! - 7 cross-end protocol keys (`assets/i18n/{en,zh,de,ja}.json`),
//! - 10 desktop-native shell/daemon keys (`crates/diag/generated/desktop-native/{en,zh}.json`).
//!
//! Pure web UI keys (`i18n/desktop-web/`) are decoupled from Rust compilation;
//! coverage is enforced by `tools/i18n/gen.py --check`, `apps/desktop/src/i18nGate.test.js`,
//! and [`crate::assert_all_keys_translated`] for the Rust-embedded tables.

/// Registers msg_keys as compile-time constants and collects them into
/// [`ALL`] so coverage tests can iterate the Rust-side dictionary.
macro_rules! msg_keys {
    ($($(#[$doc:meta])* $name:ident => $key:literal),+ $(,)?) => {
        $($(#[$doc])* pub const $name: &str = $key;)+

        /// Every Rust-embedded msg_key.
        pub const ALL: &[&str] = &[$($key),+];
    };
}

msg_keys! {
    // ── Cross-end protocol keys (`i18n/protocol/`, 7 keys) ────────────
    /// Peer NodeId is not in the device whitelist (or was revoked).
    ERR_NOT_AUTHORIZED => "err.not_authorized",
    /// Peer attempted an operation that requires pairing first.
    ERR_NOT_PAIRED => "err.not_paired",
    /// Storage-side disk has no room for further ingest.
    ERR_DISK_FULL => "err.disk_full",
    /// Method exists in no shipped version, or is not implemented yet
    /// (a newer client talking to an older storage daemon).
    ERR_UNSUPPORTED => "err.unsupported",
    /// A backup batch could not be completed (transfer or ingest failed);
    /// the client retries — the pipeline is idempotent.
    ERR_BACKUP_FAILED => "err.backup_failed",
    /// Connected to the storage daemon over a direct (or LAN) path.
    DIAG_ONLINE_DIRECT => "diag.online_direct",
    /// A pairing request is waiting for owner confirmation.
    /// Phone-perspective ("waiting on the storage computer").
    DIAG_PAIRING => "diag.pairing",

    // ── Desktop-native keys (`i18n/desktop-native/`, 10 keys) ─────────
    /// Tray menu: open main window.
    UI_TRAY_OPEN => "ui.tray_open",
    /// Tray menu: export diagnostics bundle.
    UI_TRAY_EXPORT_LOGS => "ui.tray_export_logs",
    /// Tray menu: stop background service.
    UI_STOP_SERVICE => "ui.stop_service",
    /// Tray menu: quit desktop app.
    UI_TRAY_QUIT => "ui.tray_quit",
    /// Install-location dialog title (before WebView starts).
    UI_INSTALL_LOCATION_REQUIRED_TITLE => "ui.install_location_required_title",
    /// Install-location dialog body (macOS / default).
    UI_INSTALL_LOCATION_REQUIRED => "ui.install_location_required",
    /// Install-location dialog body (Windows).
    UI_INSTALL_LOCATION_REQUIRED_WIN => "ui.install_location_required_win",
    /// Tray tooltip when photo library is missing.
    UI_LIBRARY_MISSING_TITLE => "ui.library_missing_title",
    /// Daemon offline system notification title when photo library is missing.
    UI_LIBRARY_MISSING_NOTICE_TITLE => "ui.library_missing_notice_title",
    /// Daemon offline system notification body when photo library is missing.
    UI_LIBRARY_MISSING_NOTICE_BODY => "ui.library_missing_notice_body",
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_contains_exact_rust_keys() {
        for key in [
            ERR_NOT_AUTHORIZED,
            ERR_NOT_PAIRED,
            ERR_DISK_FULL,
            ERR_UNSUPPORTED,
            ERR_BACKUP_FAILED,
            DIAG_ONLINE_DIRECT,
            DIAG_PAIRING,
            UI_TRAY_OPEN,
            UI_TRAY_EXPORT_LOGS,
            UI_STOP_SERVICE,
            UI_TRAY_QUIT,
            UI_INSTALL_LOCATION_REQUIRED_TITLE,
            UI_INSTALL_LOCATION_REQUIRED,
            UI_INSTALL_LOCATION_REQUIRED_WIN,
            UI_LIBRARY_MISSING_TITLE,
            UI_LIBRARY_MISSING_NOTICE_TITLE,
            UI_LIBRARY_MISSING_NOTICE_BODY,
        ] {
            assert!(ALL.contains(&key), "{key} missing from ALL");
        }
        assert_eq!(ALL.len(), 17);
    }

    #[test]
    fn keys_are_unique_and_well_formed() {
        let mut seen = std::collections::HashSet::new();
        for key in ALL {
            assert!(seen.insert(key), "duplicate msg_key: {key}");
            assert!(
                key.chars()
                    .all(|c| c.is_ascii_lowercase() || c == '.' || c == '_'),
                "msg_key must be lowercase dotted snake_case: {key}"
            );
            assert!(
                key.starts_with("err.") || key.starts_with("diag.") || key.starts_with("ui."),
                "msg_key must live under err.*, diag.* or ui.*: {key}"
            );
        }
    }
}
