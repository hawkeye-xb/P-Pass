//! Authorization checkpoint (详细设计 §2.3): every inbound request passes
//! exactly one gate — the NodeId has a pairing record (#1117), and its role
//! allows the method. **没有其他任何认证机制——简单性即安全性。**
//!
//! Pure logic, fully unit-tested; the router feeds it the pairing record
//! from the in-memory copy (`Db::active_pairing`), never a database lookup.

use proto::msgs::methods;
use proto::Reason;
use storage::{Pairing, Role};

/// The verdict for one request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decision {
    Allow,
    /// Denied: respond with this reason, close the stream, record a diag
    /// event.
    Deny {
        /// `not_paired` (no pairing record — never paired, disconnected,
        /// removed or the desktop changed identity: #1117 deletes the record,
        /// so they are all the same), `unsupported_method` (the method is in
        /// no role's table) or
        /// `role_forbidden` (the role does not permit the method).
        reason: Reason,
    },
}

/// #546: pseudo-method for the blobs data plane (`ALPN_BLOBS`). Not a wire
/// method — it never appears in a `Req` — but the blobs gate
/// (`blobs_gate.rs`) passes it through [`check`] so the data plane is judged
/// by this same table: peers without a pairing record are denied, every paired
/// role may read (a viewer can already obtain a ticket via
/// `asset.blob_ticket`).
pub const BLOBS_FETCH: &str = "blobs.fetch";

/// Methods an unpaired device may call: the pairing door and nothing else.
/// (`hello` is capability negotiation and carries no data.)
///
/// NET-10 (#128): `pair.status` is part of the pairing door. The gate
/// lets **every** caller through — unpaired and every role — because the
/// same phone keeps polling across its own state change (unpaired while
/// pending → member the moment the owner allows).
/// Scoping is done by the handler, not here: `router.rs`
/// `handle_pair_status` answers only for request_ids submitted by the
/// caller's own NodeId and reports any other id as `not_found`.
///
/// DEV-07 (#463): `pair.cancel` is the same door with the same scoping —
/// the withdrawing phone is exactly as unpaired as it was when it
/// submitted, and `handle_pair_cancel` only touches the caller's own ids.
///
/// #1118: `pair.confirm` (the phone's key confirmation) is the same door with the same
/// scoping — `handle_pair_confirm` only checks the caller's own request.
const UNPAIRED_METHODS: &[&str] = &[
    methods::HELLO,
    methods::PAIR_REQUEST,
    methods::PAIR_STATUS,
    methods::PAIR_CANCEL,
    methods::PAIR_CONFIRM,
];

/// #1070: a method some door admits — the unpaired door or any role's
/// table. Anything else is not "forbidden for this role", it does not exist.
fn is_known_method(method: &str) -> bool {
    UNPAIRED_METHODS.contains(&method) || role_allows(Role::Member, method)
}

/// 权限表 (T-030): viewer 只许浏览/诊断; member 额外允许列明的备份与流式交付方法。
/// 已配对角色均不能经网络调 pair.request（#1050：Owner 角色已退役）。
fn role_allows(role: Role, method: &str) -> bool {
    let viewer_ok = matches!(
        method,
        methods::HELLO
            | methods::TIMELINE_PAGE
            | methods::ASSET_META
            | methods::THUMB_GET
            | methods::ASSET_BLOB_TICKET
            | methods::ALBUM_LIST
            | methods::ALBUM_ITEMS
            | methods::DIAG_STATUS
            | methods::TIMELINE_SUBSCRIBE
            | BLOBS_FETCH
    );
    // UX-06: 任一端可单方停止——任何已配对角色都可以撤销自己
    // （device.unpair 只作用于调用者自身，无需 owner 在场）。
    let self_unpair = method == methods::DEVICE_UNPAIR;
    let member_delivery = matches!(
        method,
        methods::BACKUP_BEGIN
            | methods::BACKUP_MANIFEST
            | methods::BACKUP_PRESENCE
            | methods::BACKUP_COMMIT
            | methods::FLOW_OFFER
            | methods::FLOW_STATUS
            | methods::FLOW_SUSPEND
            | methods::FLOW_CANCEL_TUPLE
            | methods::FLOW_AUDIT_SUBMIT
            | methods::FLOW_SUPERSEDE
    );
    // #1732：实盘 `stat` 验真是释放手机原图的唯一依据——只许 member；
    // viewer 一律 RoleForbidden，未配对一律 NotPaired（见 [`check`]）。
    let member_verify_present = method == methods::ASSET_VERIFY_PRESENT;
    // 公共相册写入口：Viewer 一律在此拦截（RoleForbidden），Member 放行到
    // SQLite 单写者事务内按「创建者归属 + 电脑端兜底」矩阵做细粒度鉴权。
    let member_albums = matches!(
        method,
        methods::ALBUM_CREATE
            | methods::ALBUM_RENAME
            | methods::ALBUM_DELETE
            | methods::ALBUM_ADD_ITEMS
            | methods::ALBUM_REMOVE_ITEMS
    );
    // NET-10: see UNPAIRED_METHODS — own-request scoping lives in the handler.
    if method == methods::PAIR_STATUS
        || method == methods::PAIR_CANCEL
        || method == methods::PAIR_CONFIRM
    {
        return true;
    }
    match role {
        Role::Viewer => viewer_ok || self_unpair,
        Role::Member => {
            viewer_ok || self_unpair || member_delivery || member_albums || member_verify_present
        }
    }
}

/// The checkpoint. `pairing` is the connection's pairing record (`None` =
/// not paired: never paired, or the record was deleted).
pub fn check(pairing: Option<&Pairing>, method: &str) -> Decision {
    match pairing {
        // 没有配对记录：只有配对这扇门。被移除 / 自己断开 / 电脑换了身份的
        // 设备都一样——它们的配对记录已删除（#1117），没有新令牌过不了配对。
        None => {
            if UNPAIRED_METHODS.contains(&method) {
                Decision::Allow
            } else {
                Decision::Deny {
                    reason: Reason::NotPaired,
                }
            }
        }
        Some(p) => {
            if role_allows(p.role, method) {
                Decision::Allow
            } else if !is_known_method(method) {
                Decision::Deny {
                    reason: Reason::UnsupportedMethod,
                }
            } else {
                Decision::Deny {
                    reason: Reason::RoleForbidden,
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(role: Role) -> Pairing {
        Pairing {
            id: "p".into(),
            node_id: vec![7; 32],
            role,
            paired_at: 0,
        }
    }

    fn allowed(d: Option<&Pairing>, m: &str) -> bool {
        check(d, m) == Decision::Allow
    }

    #[test]
    fn unpaired_may_only_knock_on_the_pairing_door() {
        assert!(allowed(None, methods::HELLO));
        assert!(allowed(None, methods::PAIR_REQUEST));
        for m in [
            methods::TIMELINE_PAGE,
            methods::THUMB_GET,
            methods::BACKUP_BEGIN,
            methods::DIAG_STATUS,
            methods::TIMELINE_SUBSCRIBE,
        ] {
            assert_eq!(
                check(None, m),
                Decision::Deny {
                    reason: Reason::NotPaired
                },
                "unpaired must not reach {m}"
            );
        }
    }

    #[test]
    fn viewer_browses_but_never_backs_up() {
        let d = device(Role::Viewer);
        for m in [
            methods::HELLO,
            methods::TIMELINE_PAGE,
            methods::ASSET_META,
            methods::THUMB_GET,
            methods::ASSET_BLOB_TICKET,
            methods::ALBUM_LIST,
            methods::ALBUM_ITEMS,
            methods::DIAG_STATUS,
            methods::TIMELINE_SUBSCRIBE,
        ] {
            assert!(allowed(Some(&d), m), "viewer must reach {m}");
        }
        for m in [
            methods::BACKUP_BEGIN,
            methods::BACKUP_MANIFEST,
            methods::BACKUP_COMMIT,
            methods::FLOW_OFFER,
            methods::FLOW_STATUS,
            methods::FLOW_SUSPEND,
            methods::FLOW_CANCEL_TUPLE,
            methods::FLOW_AUDIT_SUBMIT,
            methods::ALBUM_CREATE,
            methods::ALBUM_RENAME,
            methods::ALBUM_DELETE,
            methods::ALBUM_ADD_ITEMS,
            methods::ALBUM_REMOVE_ITEMS,
            methods::PAIR_REQUEST,
        ] {
            assert_eq!(
                check(Some(&d), m),
                Decision::Deny {
                    reason: Reason::RoleForbidden
                },
                "viewer must get RoleForbidden on {m}"
            );
        }
    }

    #[test]
    fn protocol_method_permissions() {
        use methods::*;
        use Decision::{Allow, Deny};
        let forbidden = Deny {
            reason: Reason::RoleForbidden,
        };
        let unpaired = Deny {
            reason: Reason::NotPaired,
        };
        // Rust 常量没有迭代接口。只从协议声明取测试输入，不读授权实现；
        // 声明格式改变时显式失败，避免漏测。BLOBS_FETCH 不属于线协议。
        let (_, tail) = include_str!("../../proto/src/msgs.rs")
            .split_once("pub mod methods {")
            .unwrap();
        let (body, _) = tail.split_once('}').unwrap();
        let mut seen = std::collections::BTreeSet::new();
        for line in body.lines().map(str::trim) {
            if line.is_empty() || line.starts_with("//") {
                continue;
            }
            let (_, value) = line.split_once('=').expect("方法须为常量声明");
            let m = value
                .trim()
                .strip_suffix(';')
                .and_then(|v| v.strip_prefix('"'))
                .and_then(|v| v.strip_suffix('"'))
                .expect("方法须为字符串常量");
            assert!(seen.insert(m), "重复方法 {m}");
            assert!(is_known_method(m), "未登记方法 {m}");
            // 顺序为 Member、Viewer、未配对。
            let expected = match m {
                HELLO | PAIR_STATUS | PAIR_CANCEL | PAIR_CONFIRM => [Allow, Allow, Allow],
                PAIR_REQUEST => [forbidden.clone(), forbidden.clone(), Allow],
                TIMELINE_PAGE | ASSET_META | THUMB_GET | ASSET_BLOB_TICKET | ALBUM_LIST
                | ALBUM_ITEMS | DIAG_STATUS | TIMELINE_SUBSCRIBE | DEVICE_UNPAIR => {
                    [Allow, Allow, unpaired.clone()]
                }
                BACKUP_BEGIN | BACKUP_MANIFEST | BACKUP_PRESENCE | BACKUP_COMMIT | FLOW_OFFER
                | FLOW_STATUS | FLOW_SUSPEND | FLOW_CANCEL_TUPLE | FLOW_AUDIT_SUBMIT
                | FLOW_SUPERSEDE | ASSET_VERIFY_PRESENT | ALBUM_CREATE | ALBUM_RENAME
                | ALBUM_DELETE | ALBUM_ADD_ITEMS | ALBUM_REMOVE_ITEMS => {
                    [Allow, forbidden.clone(), unpaired.clone()]
                }
                _ => panic!("缺少权限预期 {m}"),
            };
            assert_eq!(
                [
                    check(Some(&device(Role::Member)), m),
                    check(Some(&device(Role::Viewer)), m),
                    check(None, m)
                ],
                expected,
                "{m}"
            );
        }
        assert_eq!(seen.len(), 30, "协议方法清单变化，请核对权限矩阵");
    }

    #[test]
    fn unknown_delivery_methods_are_unsupported() {
        for m in ["backup.foo", "flow.foo"] {
            for role in [Role::Member, Role::Viewer] {
                assert_eq!(
                    check(Some(&device(role)), m),
                    Decision::Deny {
                        reason: Reason::UnsupportedMethod
                    },
                    "{role:?} {m}"
                );
            }
            assert_eq!(
                check(None, m),
                Decision::Deny {
                    reason: Reason::NotPaired
                },
                "{m}"
            );
        }
    }

    #[test]
    fn member_can_manage_albums_but_not_request_pairing() {
        let d = device(Role::Member);
        for m in [
            methods::ALBUM_LIST,
            methods::ALBUM_ITEMS,
            methods::ALBUM_CREATE,
            methods::ALBUM_RENAME,
            methods::ALBUM_DELETE,
            methods::ALBUM_ADD_ITEMS,
            methods::ALBUM_REMOVE_ITEMS,
        ] {
            assert!(allowed(Some(&d), m), "member must reach {m}");
            assert_eq!(
                check(None, m),
                Decision::Deny {
                    reason: Reason::NotPaired
                },
                "unpaired must not reach {m}"
            );
        }
        assert!(!allowed(Some(&d), methods::PAIR_REQUEST));
    }

    /// #1732：实盘验真只放行 member。反证：把 `member_verify_present` 挪进
    /// `viewer_ok`，viewer 那一条立刻变红。
    #[test]
    fn asset_verify_present_is_member_only() {
        assert!(allowed(
            Some(&device(Role::Member)),
            methods::ASSET_VERIFY_PRESENT
        ));
        assert_eq!(
            check(Some(&device(Role::Viewer)), methods::ASSET_VERIFY_PRESENT),
            Decision::Deny {
                reason: Reason::RoleForbidden
            },
            "viewer must get RoleForbidden"
        );
        assert_eq!(
            check(None, methods::ASSET_VERIFY_PRESENT),
            Decision::Deny {
                reason: Reason::NotPaired
            },
            "unpaired must get NotPaired"
        );
    }

    /// NET-10: the phone polls pair.status across its own state change —
    /// unpaired while pending, member right after Allow. Every
    /// state must pass the gate (scoping is the handler's job).
    #[test]
    fn pair_status_passes_the_gate_in_every_device_state() {
        assert!(allowed(None, methods::PAIR_STATUS));
        for role in [Role::Viewer, Role::Member] {
            assert!(
                allowed(Some(&device(role)), methods::PAIR_STATUS),
                "{role:?} must be able to read its own pair.status"
            );
        }
    }

    /// DEV-07 (#463): the withdrawing phone is in whatever state it was
    /// when it submitted (unpaired), or already a member if the
    /// owner's Allow won the race — every state must reach the handler,
    /// which scopes by NodeId and no-ops on settled requests.
    #[test]
    fn pair_cancel_passes_the_gate_in_every_device_state() {
        assert!(allowed(None, methods::PAIR_CANCEL));
        for role in [Role::Viewer, Role::Member] {
            assert!(
                allowed(Some(&device(role)), methods::PAIR_CANCEL),
                "{role:?} must be able to withdraw its own pair.request"
            );
        }
    }

    /// #546: the blobs data plane is one more door behind the same gate.
    #[test]
    fn blobs_fetch_needs_a_live_pairing() {
        assert_eq!(
            check(None, BLOBS_FETCH),
            Decision::Deny {
                reason: Reason::NotPaired
            }
        );
        for role in [Role::Viewer, Role::Member] {
            assert!(allowed(Some(&device(role)), BLOBS_FETCH));
        }
    }

    /// #1070: the denials carry distinct reasons. #1117: a deleted pairing
    /// record is simply "not paired" — there is no separate revoked state.
    #[test]
    fn each_denial_names_its_own_reason() {
        let deny = |reason| Decision::Deny { reason };
        assert_eq!(check(None, methods::TIMELINE_PAGE), deny(Reason::NotPaired));
        assert_eq!(
            check(Some(&device(Role::Viewer)), methods::FLOW_OFFER),
            deny(Reason::RoleForbidden)
        );
        assert_eq!(
            check(Some(&device(Role::Member)), methods::PAIR_REQUEST),
            deny(Reason::RoleForbidden),
            "pair.request is a known door, just not for a paired role"
        );
        assert_eq!(
            check(Some(&device(Role::Member)), "asset.delete_all"),
            deny(Reason::UnsupportedMethod)
        );
        assert_eq!(
            check(Some(&device(Role::Viewer)), "asset.delete_all"),
            deny(Reason::UnsupportedMethod)
        );
        // No pairing record wins over "unknown method".
        assert_eq!(check(None, "asset.delete_all"), deny(Reason::NotPaired));
    }

    #[test]
    fn unknown_methods_are_denied_for_everyone() {
        assert!(!allowed(None, "asset.delete_all"));
        assert!(!allowed(Some(&device(Role::Member)), "asset.delete_all"));
    }

    // UX-06: 任一端可单方停止——已配对设备撤销自己是放行的，
    // 没有配对记录的不行（只剩配对这扇门）。
    #[test]
    fn paired_roles_may_unpair_themselves() {
        for role in [Role::Viewer, Role::Member] {
            assert!(
                allowed(Some(&device(role)), methods::DEVICE_UNPAIR),
                "{role:?} must be able to unpair itself"
            );
        }
    }

    #[test]
    fn unpaired_may_not_unpair() {
        assert!(!allowed(None, methods::DEVICE_UNPAIR));
    }
}
