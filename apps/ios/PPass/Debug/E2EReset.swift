#if DEBUG
import Foundation
import PPassCore

/// 仅 DEBUG：清掉存储根与钥匙串身份（存储根复用 `LiveBackend.resolveRoot`，不自行拼路径）。
enum E2EReset {
    static func wipe(root: StorageRoot, identity: IdentitySecretStore, fileManager: FileManager = .default, logger: CoreLogger) {
        do {
            try fileManager.removeItem(at: root.url)
            logger.log("boot: DEBUG E2E reset removed storage root \(root.url.path)")
        } catch {
            logger.log("boot: DEBUG E2E reset failed to remove storage root \(root.url.path): \(error)")
        }
        do { try identity.delete(); logger.log("boot: DEBUG E2E reset dropped the identity key") } catch {
            logger.log("boot: DEBUG E2E reset failed to drop the identity key: \(error)")
        }
    }
}
#endif
