//! Diagnostics — msg_key dictionary + daemon state machine (T-003).
//!
//! Pure logic crate: no IO, no transport, no platform. The i18n JSON files
//! are embedded at compile time so translation coverage is enforced by
//! `cargo test` (and thus CI) — a missing key never reaches runtime.

pub mod keys;
pub mod state;

pub use state::{DaemonEvent, DaemonState};

/// Desktop-native translation table (English), generated from `i18n/desktop-native/en.json`.
/// Only contains keys rendered directly by Rust (`src-tauri` tray/dialogs and daemon offline notices).
pub const I18N_EN: &str = include_str!("../generated/desktop-native/en.json");
/// Desktop-native translation table (Chinese), generated from `i18n/desktop-native/zh-Hans.json`.
pub const I18N_ZH: &str = include_str!("../generated/desktop-native/zh.json");
/// Cross-end protocol table (English), generated from `i18n/protocol/en.json`.
pub const I18N_SHARED_EN: &str = include_str!("../../../assets/i18n/en.json");
/// Cross-end protocol table (Chinese), generated from `i18n/protocol/zh-Hans.json`.
pub const I18N_SHARED_ZH: &str = include_str!("../../../assets/i18n/zh.json");
/// Cross-end protocol table (German), generated from `i18n/protocol/de.json`.
pub const I18N_SHARED_DE: &str = include_str!("../../../assets/i18n/de.json");
/// Cross-end protocol table (Japanese), generated from `i18n/protocol/ja.json`.
pub const I18N_SHARED_JA: &str = include_str!("../../../assets/i18n/ja.json");

fn parse_table(name: &str, raw: &str) -> serde_json::Map<String, serde_json::Value> {
    let table: serde_json::Value =
        serde_json::from_str(raw).unwrap_or_else(|e| panic!("{name} invalid: {e}"));
    match table {
        serde_json::Value::Object(m) => m,
        _ => panic!("{name} must be a flat JSON object"),
    }
}

/// Panics if any Rust-registered msg_key lacks a translation, if the protocol
/// tables (`en`/`zh`/`de`/`ja`) drift in key set, if the desktop-native tables
/// (`en`/`zh`) drift in key set, if a key sits in both protocol and
/// desktop-native, or if either table contains unregistered keys.
pub fn assert_all_keys_translated() {
    let shared_tables: Vec<(&str, serde_json::Map<String, serde_json::Value>)> = [
        ("en", I18N_SHARED_EN),
        ("zh", I18N_SHARED_ZH),
        ("de", I18N_SHARED_DE),
        ("ja", I18N_SHARED_JA),
    ]
    .into_iter()
    .map(|(lang, raw)| {
        let name = Box::leak(format!("assets/i18n/{lang}.json").into_boxed_str());
        (&*name, parse_table(name, raw))
    })
    .collect();

    let native_tables: Vec<(&str, serde_json::Map<String, serde_json::Value>)> =
        [("en", I18N_EN), ("zh", I18N_ZH)]
            .into_iter()
            .map(|(lang, raw)| {
                let name = Box::leak(
                    format!("crates/diag/generated/desktop-native/{lang}.json").into_boxed_str(),
                );
                (&*name, parse_table(name, raw))
            })
            .collect();

    let shared_en_keys: std::collections::BTreeSet<&str> =
        shared_tables[0].1.keys().map(String::as_str).collect();
    for (name, table) in &shared_tables {
        let keys: std::collections::BTreeSet<&str> = table.keys().map(String::as_str).collect();
        assert_eq!(
            keys, shared_en_keys,
            "{name} key set drifted from assets/i18n/en.json"
        );
        for (key, value) in table {
            let text = value
                .as_str()
                .unwrap_or_else(|| panic!("{name} value for {key} must be a string"));
            assert!(
                !text.trim().is_empty(),
                "{name} has empty translation for {key}"
            );
            assert!(
                keys::ALL.contains(&key.as_str()),
                "{name} contains unregistered key: {key} (register it in keys.rs)"
            );
        }
    }

    let native_en_keys: std::collections::BTreeSet<&str> =
        native_tables[0].1.keys().map(String::as_str).collect();
    for (name, table) in &native_tables {
        let keys: std::collections::BTreeSet<&str> = table.keys().map(String::as_str).collect();
        assert_eq!(
            keys, native_en_keys,
            "{name} key set drifted from crates/diag/generated/desktop-native/en.json"
        );
        for (key, value) in table {
            assert!(
                !shared_en_keys.contains(key.as_str()),
                "{key} is in both assets/i18n and {name} — keep it in one"
            );
            let text = value
                .as_str()
                .unwrap_or_else(|| panic!("{name} value for {key} must be a string"));
            assert!(
                !text.trim().is_empty(),
                "{name} has empty translation for {key}"
            );
            assert!(
                keys::ALL.contains(&key.as_str()),
                "{name} contains unregistered key: {key} (register it in keys.rs)"
            );
        }
    }

    for key in keys::ALL {
        let in_shared = shared_en_keys.contains(*key);
        let in_native = native_en_keys.contains(*key);
        assert!(
            in_shared ^ in_native,
            "msg_key {key} must live in exactly one of assets/i18n or desktop-native (shared={in_shared}, native={in_native})"
        );
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn all_keys_translated_in_embedded_tables() {
        super::assert_all_keys_translated();
    }
}
