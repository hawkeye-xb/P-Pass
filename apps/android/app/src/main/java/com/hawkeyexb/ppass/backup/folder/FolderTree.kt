// 本地授权目录树访问抽象（生产走 SAF，JVM 单测走 java.io.File）。
package com.hawkeyexb.ppass.backup.folder

import java.io.InputStream

/** 目录里一个文件项的元数据（不读完整文件）。 */
data class FolderFile(
    /** 规范化相对路径（`/` 分隔、不含 `.` / `..` 段）。 */
    val relativePath: String,
    val mimeType: String,
    val sizeBytes: Long,
    val modifiedAtMs: Long,
)

/**
 * 一个已授权目录树的只读访问。授权失效（树 URI 被撤销 / 根不可达）时抛 [SourceUnavailableException]，
 * 不得返回空列表或 null 冒充「没有文件」。
 */
interface FolderTree {
    /** 递归枚举根目录里的全部文件（含子目录）。授权失效抛 [SourceUnavailableException]。 */
    fun enumerate(): List<FolderFile>

    /**
     * 文件 content URI：单文件不在返回 null（源缺失）；授权失效/根不可达抛 [SourceUnavailableException]。
     */
    fun uriOf(relativePath: String): String?

    /**
     * 单文件元数据（不枚举整棵树——lookup 每张一次，成本必须是 O(路径深度) 而不是 O(树)）。
     * 文件不在 → null；授权失效抛 [SourceUnavailableException]（与 [uriOf] 同口径）。
     */
    fun stat(relativePath: String): FolderFile?

    /**
     * 文件的真实路径（供引用导入）：SAF 按 externalstorage 约定推导，原生侧会再核一致性，推导不出返回 null 走复制导入。
     */
    fun filePath(relativePath: String): String?
}
