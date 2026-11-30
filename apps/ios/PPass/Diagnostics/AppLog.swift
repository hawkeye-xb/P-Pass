import Foundation
import PPassCore
import UIKit

/// 全 App 唯一日志出口：同时写入 NSLog 与私有容器 `Library/Logs/ppass.log`。
/// 落盘前经 `LogRedact.scrub` 脱敏，调用方仍只应记录 hash 前缀与计数。
enum AppLog {
    static let fileName = "ppass.log"

    private static let sink: RollingFileLog? = {
        guard let lib = try? FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let log = RollingFileLog(url: lib.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent(fileName))
        // 日志目录排除系统备份，避免设备诊断随备份流到别处
        let line = log.excludeDirectoryFromBackup()
        NSLog("[PPass] %@", line)
        log.write(line)
        return log
    }()

    /// 本机设备名登记一次，之后任何日志行里出现都统一抹成 `<device>`。
    private static let registeredOwnName: Void = LogRedact.registerDeviceNames([UIDevice.current.name])

    static func log(_ message: String) {
        _ = registeredOwnName
        let line = LogRedact.scrub(message)
        NSLog("[PPass] %@", line)
        sink?.write(line)
    }

    /// 等队列里已入的行都落盘（测试用；产品路径不需要）。
    static func flush() { sink?.flush() }

    /// 记录进程启动时的初始状态；真实启动来源由 `LaunchOriginRecorder` 在首个入口到达时判定。
    @MainActor static func logLaunch() {
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "active"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "unknown"
        }
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "?")(\(info?["CFBundleVersion"] ?? "?"))"
        log("process start: pid=\(ProcessInfo.processInfo.processIdentifier) version=\(version) appState=\(state)")
    }
}
