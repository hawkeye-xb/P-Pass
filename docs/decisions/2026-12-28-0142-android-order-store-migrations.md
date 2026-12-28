# Android 订单账本逐级迁移与整链回滚

- 状态：已采纳
- 日期：2026-12-28
- [产品定案（#2515）](https://github.com/hawkeye-xb/P-Pass/issues/2515#issuecomment-8141752306)：采用方案 A。所有设备共用一条升级路径，全部步骤成功才提交，否则保留原库。

## 背景

在 `79a9089a`，已确认订单是照片传过的凭据。丢掉这些记录和扫描水位会触发全量重传。

- [SqliteOrderStore.kt:134–146](../../apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/order/SqliteOrderStore.kt#L134-L146) 只认 v5→6。v3、v4 直升 v6 时，`onUpgrade` 落入 `recreate`，删除全部业务表后再建空表。
- [LOC843SchemaUpgradeDeviceTest.kt:27–46](../../apps/android/app/src/androidTest/java/com/hawkeyexb/ppass/backup/order/LOC843SchemaUpgradeDeviceTest.kt#L27-L46) 从现行库只删掉 `location_redacted` 就标为 v3，仍有 `pairing_id` 和两列 `date_added_sec`，不是真实 v3。[Android CI:86–99](../../.github/workflows/ci-android.yml#L86-L99) 运行 JVM 单测，但只编译设备测试。

## 决定与理由：方案 A

`SqliteOrderStore.Helper.onUpgrade` 从 `oldVersion` 开始，每次只执行相邻版本的一步，直到 `newVersion`。沿用 [SQLiteOpenHelper](https://developer.android.com/reference/android/database/sqlite/SQLiteOpenHelper#onUpgrade(android.database.sqlite.SQLiteDatabase,int,int)) 包住升级与版本写入的事务，不分步提交。缺少步骤或 SQL 失败就抛出异常，禁止清库兜底。

| 步骤 | 历史建表依据（SqliteOrderStore.kt） | 操作 |
|---|---|---|
| v3→4 | `ed3360f6:44–56`、`daae0d2d:43` | 给 `orders` 加 `location_redacted INTEGER NOT NULL DEFAULT 1`。旧行按位置已抹除处理；已有 v4、v5 行不重新赋值。 |
| v4→5 | `daae0d2d:49–61`、`db0a557e:47–59` | 按 v5 定义新建订单表，显式逐列复制，保留原 `id`，把 `pairing_epoch` 的文本原值写入 `pairing_id TEXT NOT NULL`。保留位置标记，新表该列默认值为 0。 |
| v5→6 | `04d20218:112–113` | 给 `orders` 和 `skip_list` 各加 `date_added_sec INTEGER NOT NULL DEFAULT 0`，0 表示历史时间未知。 |

换表遵循 [SQLite 重建表顺序](https://www.sqlite.org/lang_altertable.html#making_other_kinds_of_table_schema_changes)：先保存 `sqlite_sequence` 中订单水位，建新表、复制并核对行数，再删旧表、将新表改名为 `orders`，重建 `orders_media_id(media_id,id)`、`orders_content_hash(content_hash)` 和 `orders_state(state,id)`。恢复水位时取旧水位与已复制最大 ID 的较大值；即使旧表已删空，也不能复用历史 ID。其余表不换表。

## 后果与备选

方案 A 在跨过 v4→5 时需要临时容纳两份订单和事务日志。最坏情况下空间不足，账本暂时打不开，但旧数据和版本不变，释放空间后可重试。新建库仍直接建 v6；本决策不改变降级行为，也不能恢复此前已清空的记录。

方案 B 在 SQLite 3.25+ 用 `RENAME COLUMN`，旧引擎仍复制。新版引擎可省去整表复制，但要长期验证两条路径，而且直接改名会沿用历史列默认值。单一路径更容易保证不同设备升级结果一致。

## 不变量与反证（实现验收）

用各历史版本独立建表语句创建文件库，写入存量数据并设置 `user_version`，通过生产入口打开。先在旧实现上复现 v3、v4 丢行，保留 v5 作为对照；实现后全绿，再分别撤销关键保护确认对应断言回红。

| 编号 | 通过条件 | 反证 |
|---|---|---|
| INV-2515-1 | v3、v4、v5 升至 v6 后逐行核对 `orders`、`skip_list`、`volume_state`、`audit_outbox`、`meta`，保留已确认状态、哈希、配对值和扫描水位。 | 恢复跨版清库，旧行消失。 |
| INV-2515-2 | v3 旧行位置标记为 1，v4、v5 保留不同原值；新订单默认 0，两表旧行及省略时间的新行时间均为 0。 | 将 v3 默认值改为 0 或漏加跳过名单时间列。 |
| INV-2515-3 | 同一媒体多行的 ID 和最新行不变，三组索引列序正确；删掉最大 ID 或删空订单后升级，再插入的 ID 仍高于旧水位。 | 仅按剩余行最大 ID 续号，或漏建索引。 |
| INV-2515-4 | 从 v3 升级，在末步第一条加列成功后注入异常。绕过升级入口重开原库，版本、表结构、索引、行和自增水位与升级前一致，无中间表；解除故障后能升级。 | 提前提交换表或吞掉异常，重开后可见部分变更。 |
| INV-2515-5 | `src/test` 使用 Robolectric 原生 SQLite，CI 的 `./gradlew :app:testDebugUnitTest` 报告含上述实际执行且未跳过的用例。 | 故意破坏迁移断言，该任务必须失败；仅编译 `androidTest` 不算通过。 |
