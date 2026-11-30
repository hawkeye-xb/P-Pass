import UIKit
import UniformTypeIdentifiers

/// 诊断复制仅写本机剪贴板（`localOnly`）并带过期时间，避免版本与配对状态同步到其他设备或长期滞留。
enum DiagnosticsClipboard {
    static let lifetime: TimeInterval = 120

    /// 拆成纯函数便于单测断言写入选项（系统无 API 读回已写入选项）。
    static func payload(for text: String, now: Date = Date()) -> (items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
        ([[UTType.utf8PlainText.identifier: text]],
         [.localOnly: true, .expirationDate: now.addingTimeInterval(lifetime)])
    }

    static func copy(_ text: String, to pasteboard: UIPasteboard = .general) {
        let p = payload(for: text)
        pasteboard.setItems(p.items, options: p.options)
    }
}
