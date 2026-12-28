# 备份与流式交付按完整方法名授权

- 状态：已采纳 · 2026-12-28 · [#2485 产品定案](https://github.com/hawkeye-xb/P-Pass/issues/2485#issuecomment-8141520750)

## 决定

`crates/daemon/src/authz.rs` 的 `member_delivery` 与 `viewer_ok` 一样，用 `matches!` 精确匹配
`crates/proto/src/msgs.rs` 的 `methods` 常量：

- `BACKUP_BEGIN`、`BACKUP_MANIFEST`、`BACKUP_PRESENCE`、`BACKUP_COMMIT`；
- `FLOW_OFFER`、`FLOW_STATUS`、`FLOW_SUSPEND`、`FLOW_CANCEL_TUPLE`、`FLOW_AUDIT_SUBMIT`、`FLOW_SUPERSEDE`。

## 背景与理由

在 `35a7514b`，`authz.rs:87` 只检查 `backup.` 或 `flow.` 前缀；第 63–65 行的 `is_known_method`
又复用 Member 权限表。因此未定义的同前缀方法在 `check` 中对 Member 返回 `Allow`，对 Viewer
返回 `RoleForbidden`，两者都未走到 `UnsupportedMethod`。路由仍按完整名称分派，授权层放行不等于实际执行。

授权应默认拒绝，权限授给具体操作而非命名空间。保留前缀、只靠路由兜底，会让新增操作未经角色审查就继承权限。
精确匹配的代价是每次新增方法都要登记权限；漏登时宁可拒绝，也不自动放行。

## 验收与反证（实现阶段）

- **INV-2485-1**：上述十项逐项调用 `check`，Member 得 `Allow`，Viewer 得 `RoleForbidden`，未配对得 `NotPaired`。移除任一登记，该项必须失败。
- **INV-2485-2**：对 `backup.foo`、`flow.foo`，两种已配对角色均得 `UnsupportedMethod`，未配对仍得 `NotPaired`。先在旧实现跑红，改为精确匹配后跑绿，恢复前缀后再红。
- **INV-2485-3**：从协议声明独立枚举全部 `methods` 常量，与预期权限矩阵逐项核对，断言 `is_known_method` 为真且三种身份的 `check` 结果符合矩阵。配对方法也计入，协议外的 `BLOBS_FETCH` 单测另验。临时新增未登记常量必须红，撤销后回绿；不能只遍历授权表自身。
