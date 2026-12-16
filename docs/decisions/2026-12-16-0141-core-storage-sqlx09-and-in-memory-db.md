# 0.14.1 存储核心（#1629 升 sqlx 0.9.1 与 #1505 内存库丢表）

- 状态：已采纳
- 日期：2026-12-16
- 采纳：产品负责人 2026-12-16 拍板全部采纳（三步独立 PR：方案落盘 → #1629 → #1505）
- 关联：#1629、#1505、#1360（取代 [2026-11-12-sqlx-0.9-cve.md](2026-11-12-sqlx-0.9-cve.md)）

## 结论

在 `0.14.1` 中通过**三步独立小 PR** 完成存储核心底座升级与内存库稳定化（本方案合入 `main` → `#1629` 升 `sqlx 0.9.1` → `#1505` 修 `Db::open_in_memory`），保证每步可独立二分定位与秒级回退：

1. **#1629（依赖与查询安全适配）**：将 `crates/storage/Cargo.toml` 的 `sqlx` 升至 `0.9.1`，显式执行 `cargo update -p sqlx -p libsqlite3-sys` 使 `libsqlite3-sys` 升至 `0.40.0`（bundled SQLite `3.54.1`）；删除 `deny.toml` 中 `RUSTSEC-2026-0459` 豁免；完成 `crates/storage` 内 14 处最小编译适配并新增独立集成测试文件 `crates/storage/tests/sqlx_09_migration_compat.rs`。
2. **#1505（测试用内存库防丢表）**：在 `crates/storage/src/db.rs` 的 `Db::open_in_memory()` 与 `Db::open_in_memory_with_vault()` 两个纯测试入口加上 `.max_connections(1).test_before_acquire(false).idle_timeout(None).max_lifetime(None)`，并加注释锁死禁止设置 `before_acquire`/`after_connect`；新增独立集成测试文件 `crates/storage/tests/in_memory_cancellation.rs`，零触及生产 `Db::open` / `Db::open_with_vault` 路径。

## 背景

### 1. #1629：`sqlx 0.8.6` 命中 `RUSTSEC-2026-0459`（CVE-2026-119375）

- 此前因 `sqlx 0.9.0` 将 `libsqlite3-sys` 上界卡在 `<0.38.0` 而按 B 暂缓；现 crates.io 已发布 `sqlx 0.9.1`，`sqlx-sqlite 0.9.1` 放宽约束为 `libsqlite3-sys >=0.30.1, <0.41.0`，上游阻塞已解除。
- `sqlx` 声明于 `crates/storage/Cargo.toml:9`（不在根 `Cargo.toml`），全仓仅 `crates/core-index` 与 `crates/daemon` 依赖 `storage`，桌面端 `apps/desktop/src-tauri` 不依赖它。
- **关键实测陷阱**：仅执行 `cargo update -p sqlx` 会使 `libsqlite3-sys` 继续锁在 `0.30.1`（bundled SQLite `3.46.0`），必须显式执行 `cargo update -p sqlx -p libsqlite3-sys` 才会解析到 `0.40.0`（bundled SQLite `3.54.1`，`>= 3.54.0`）。

### 2. #1505：`Db::open_in_memory` 在 `acquire()` 取消时丢库

- 实测确认升级 `sqlx 0.9.1` **不会**自动修复 `#1505`：`sqlx-core 0.9.1` 的 `PoolOptions::test_before_acquire` 默认仍为 `true`（`pool/options.rs:149`），`check_idle_conn()` 仍持有 `Floating<DB, Idle<DB>>` 执行 `conn.ping().await`（`pool/inner.rs:482-496`）。当外层在 `.await` 期间取消 Future（`tokio::select!` 或 `abort()`）时，唯一连接被 Drop 并关闭，后续重连打开全新空库即报 `no such table`。
- 全仓共 59 文件 / 197 处 `open_in_memory`（经核实 **0 处生产调用**）及 5 处 `open_in_memory_with_vault`（`pairing_vault.rs`），其中 20 个文件含取消/并发模式（含 `#1360` 尚未合入 `main` 的 `crates/daemon/tests/flow_delivery.rs`）。在 `sqlx 0.9.1` 下跑 50 轮取消测试，两入口与并发写事务取消均在第 0 轮稳定复现 `no such table`。

## 决定

### Step 0（本 PR）：合并决策文档先落盘 `origin/main`

- 新建本文档并标为 `已采纳`，同时将旧文档 `2026-11-12-sqlx-0.9-cve.md` 标为 `已废弃` 并链向本文档。
- 因 `acceptance-gate.sh` 只检索 `origin/main` 上的已采纳文档，本 PR 须在 `#1629` 与 `#1505` 代码 PR 之前单独合入。

### Step 1（PR-1 `#1629`）：升 `sqlx 0.9.1`、删豁免与最小安全适配

- **依赖与门禁**：更新 `crates/storage/Cargo.toml`（`sqlx = "0.9.1"`）与 `Cargo.lock`（`cargo update -p sqlx -p libsqlite3-sys` 解析 `libsqlite3-sys 0.40.0`）；从 `deny.toml` 删除 `"RUSTSEC-2026-0459"` 及豁免注释。
- **`crates/storage` 内 14 处编译适配清单**（`core-index`、`daemon`、`src-tauri` 均为 0 处代码改动）：
  1. **静态 SQL 片段优先转 `concat!` 保持 `&'static str`**（6 处）：`album_repo.rs:573,764`（`ALBUM_SUMMARIES`）、`device_repo.rs:399,413`（`ROW_COLUMNS`）、`flow_delivery_repo.rs:186,233`（`GRANT_SELECT`）改用宏 + `concat!`，避免无谓 `AssertSqlSafe` 包装与堆分配。
  2. **动态 SQL 与 `QueryBuilder`**（4 处）：`asset_repo.rs:624` 移除 `QueryBuilder` 生命周期参数（改为 `QueryBuilder<sqlx::Sqlite>`）；`asset_repo.rs:289` 与 `audit_repo.rs:325` 的动态参数数量拼接改用 `QueryBuilder` 或 `sqlx::AssertSqlSafe(sql)`（全部值走 `.bind()`）；`copy.rs:66` 表名遍历保留 `t.replace('"', "\"\"")` 转义并包 `sqlx::AssertSqlSafe(...)`。
  3. **测试代码适配**（4 处）：`device_repo.rs:551` 的 `count(db: &Db, sql: &str)` 改为 `sql: &'static str`；`db.rs:204` 改为 `!m.sql.as_str().contains('\r')`；`db.rs:253,354` 的 `Migrator` 字面量补 `..sqlx::migrate::Migrator::DEFAULT`。
- **独立集成测试文件**：新增 `crates/storage/tests/sqlx_09_migration_compat.rs`（验证 0001–0018 迁移、SHA-384 校验和、读写与 `VACUUM INTO`），以满足 `acceptance-gate.sh` `core-hidden` 对 `TEST_RE` 命中的强制要求（`src/` 内 `#[cfg(test)]` 不被 gate 计入）。
- **存量库与运行行为验证**：已实测 `0.8.6` 建库（0001–0018 迁移及业务样本）→ `0.9.1` `Db::open` 打开零报错，18 条 `_sqlx_migrations` SHA-384 校验和一致，`StorageError::is_schema_newer_than_binary`、`PoolOptions` / `SqliteConnectOptions` 默认值与 `sqlx-sqlite-worker` / `sqlx::pool::acquire` 日志行为均未变。
- **`#1629` 验收不变量（`INV-1..5`）**：
  - `INV-1`（`E1`）：`deny.toml` 无 `RUSTSEC-2026-0459` 且 `libsqlite3-sys >= 0.39.0`，`cargo deny check` 全绿；**反证**：退回 `sqlx 0.8.6` 时 `cargo deny check advisories` 必须退出非 0 并命中 `RUSTSEC-2026-0459`。
  - `INV-2`（`E1`）：`cargo clippy --all-targets -- -D warnings`（及 CI `--all-features`）、`cargo fmt --check`、`just lockfile-check` 全绿。
  - `INV-3`（`E1`）：6 处静态拼装转为编译期 `&'static str`，动态拼接均经 `QueryBuilder` / 显式绑定与双引号转义保护，无未审计拼接入口。
  - `INV-4`（`E2`）：在新增集成测试 `crates/storage/tests/sqlx_09_migration_compat.rs` 中，先由真实 `sqlx 0.8.6` 建库并跑完 `0001`–`0018` 全部 18 条迁移、写入业务样本数据（`asset` / `device_profile` / `pairing` / `flow_delivery`），再切至 `sqlx 0.9.1` `Db::open` 打开同一文件，逐条核对升级前后 18 条 `_sqlx_migrations` SHA-384 校验和 100% 一致，并验证原有数据读取、新数据写入、`copy::vacuum_into`、`copy::table_counts` 及 `a_library_from_a_newer_version_is_recognised` 全部通过（不得以「前置迁移 / 新建库」替代真实 `0.8.6` 存量库夹具）。
  - `INV-5`（`E2`）：本地 `cargo test -p storage`（73/73）与 `core-index`（112/112）全绿；`daemon` 全量集成测试因 macOS 本机运行会逐二进制触发防火墙弹窗，交由 PR 的 Linux CI `test (nextest + windows cross-check)` 全量覆盖。

### Step 2（PR-2 `#1505`）：在 `db.rs` 根治两个内存库入口

- 基于 PR-1 合入后的 `main` 执行（`closes #1505`），只改 `crates/storage/src/db.rs` 并新增 `crates/storage/tests/in_memory_cancellation.rs`：
  - `Db::open_in_memory()` 与 `Db::open_in_memory_with_vault()` 统一配置 `.max_connections(1).test_before_acquire(false).idle_timeout(None).max_lifetime(None)`，并在代码注释写明严禁添加 `before_acquire` / `after_connect`（否则重新引入可取消 `.await` 点）。
  - 生产入口 `Db::open()` 与 `Db::open_with_vault()` 保持默认设置与文件库行为，零改动。
- **`#1505` 验收不变量（`INV-1..4`）**：
  - `INV-1`（`E2`）：在 `crates/storage/tests/in_memory_cancellation.rs` 中，对 `Db::open_in_memory()` 与 `Db::open_in_memory_with_vault()` 两个入口均执行连续 50 轮空闲连接 `acquire()` 阶段 `tokio::select!` 取消压测后，必须同时断言数据库表结构与预先写入的种子数据完好返回（不能只测不报错）；**反证**：撤销 `test_before_acquire(false)` 后，上述两个入口的取消测试必须在第 0–1 轮内稳定复现 `no such table`（红 → 绿 → 撤销回红）。
  - `INV-2`（`E2`）：50 轮并发写事务 `abort()` 与查询取消后，表结构与既有数据完好且无连接泄漏/死锁。
  - `INV-3`（`E1`）：`Db::open` 与 `Db::open_with_vault` 保持默认配置不变，非测试代码 0 处调用 `open_in_memory*`。
  - `INV-4`（`E2`）：显式调用 `db.close().await` 仍正常关闭连接池，且 PR 及合入前全量 CI 测试（含 Linux CI `test (nextest + windows cross-check)` 中全部 `daemon` 集成测试实际执行）必须全部通过。

## 理由

- **#1629 本质与标准解**：本质是「持久化本地 SQLite 引擎不应带已知内存越界读取缺陷交付」。上游已在稳定版 `sqlx 0.9.1` + `libsqlite3-sys >= 0.39.0` 修复，标准解就是升级稳定依赖并移除 `deny.toml` 豁免恢复防线，而不是继续压住告警或自行 fork。
- **#1505 本质与标准解**：本质是「私有内存库生命期绑定于唯一连接，池层不得在获取期插入可取消 `.await` 或后台超时回收」。`sqlx-core` 官方文档（`pool/mod.rs:347-356`）明确给出 `test_before_acquire(false)` 且不设 `before_acquire` / `after_connect` 的标准解；配合 `idle_timeout(None)` 与 `max_lifetime(None)` 消除后台驱逐后，在 50 轮并发取消压测中已实测 100% 稳定。
- **拆分落地的理由**：参照 `0.13.2` 对 `iroh 1.6.0` 与逻辑改动的解耦原则，先文档、再依赖升级、再内存库修复，任何一步出问题都可以单 PR 秒级回退而不相互牵连。

## 后果

- **正面**：彻底消除 `RUSTSEC-2026-0459` 并移除 `deny.toml` 豁免，`Cargo.lock` 顺带清除 `rsa 0.9.10` 等 6 个旧传递依赖；全仓 59 文件 197 处内存库测试及 5 处 Vault 测试一次性消除取消丢库假红。
- **代价与边界**：
  - `crates/storage` 的查询签名需适配 `SqlSafeStr`（已核实共 14 处，均局限在 `storage` 内部）。
  - **#1629 最坏失效**：若 `sqlx 0.9.1` 在 Linux/Windows CI 或未在 macOS 本地运行的 `daemon` 网络集成测试中暴露跨平台回归，因本步为纯依赖升级独立 PR，可在合入前由 CI 拦截或合入后单点 `git revert`。
  - **#1505 最坏失效与保留边界**：若显式调用 `db.close().await`，或极端情况下后台 SQLite worker 线程崩溃致 `return_to_pool()` 收尾 `ping()` 失败而硬关连接，内存库仍会按预期释放；若后续维护者误为 `open_in_memory` 添加 `after_connect`/`before_acquire` 钩子会重新打开取消窗口，故用代码注释与独立集成测试共同锁死。

## 备选

1. **#1629 备选：继续维持 `sqlx 0.8.6` + `deny.toml` 豁免，或更换 SQLite 驱动（如 `rusqlite`）**
   - 不采纳。前者把漏洞与旧传递链永久留在产品里；后者需重写异步连接池与事务抽象，改动面和回归风险远超 `sqlx 0.9.1` 14 处机械适配。
2. **#1505 备选 A：只改测试（将 ~20 个含取消的测试改为 `tempdir` 磁盘库）**
   - 不采纳。既无法防止未来新增并发/取消测试继续踩坑，又把修改面扩大到 20 个测试文件，还会把 Windows 磁盘 SQLite 的 `ERROR_SHARING_VIOLATION` 句柄竞争与磁盘 I/O 噪声带入测试集。
3. **#1505 备选 B：将 `#1629` 与 `#1505` 合在同一个代码 PR 提交**
   - 不采纳。两项改动均在 `crates/storage/**` 核心路径，合并提交会丧失对「三方依赖升级」与「内存库池配置修改」的独立二分与单独回退能力。
