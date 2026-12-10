import Foundation
import PPassCore
import Security

/// 本机 Keychain 试用账本实现（#2356）。
/// 与 `KeychainIdentityStore` 一致，采用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// 且关闭 `kSecAttrSynchronizable`（不同步 iCloud、同设备重装保留、断开配对不清除）。
/// 所有编码、解码或 Keychain 读写错误均真实抛出，严禁静默吞错。
struct TrialKeychainStore: TrialKeychainLedger {
    var service: String
    var account: String

    init(
        service: String = EntitlementConstants.trialLedgerKeychainService,
        account: String = EntitlementConstants.trialLedgerKeychainAccount
    ) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load() throws -> TrialLedgerRecord? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data else {
                throw TrialLedgerError.corruptData("keychain item payload is not Data")
            }
            do {
                return try JSONDecoder().decode(TrialLedgerRecord.self, from: data)
            } catch {
                throw TrialLedgerError.corruptData(error.localizedDescription)
            }
        case errSecItemNotFound:
            return nil
        default:
            throw Self.mapKeychainError(op: "read", status: status)
        }
    }

    func save(_ record: TrialLedgerRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(record)
        } catch {
            throw TrialLedgerError.corruptData(error.localizedDescription)
        }

        // 先原地更新已有条目，避免先删后写产生空窗；不存在时再新增。
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            var addItem = baseQuery
            addItem[kSecValueData as String] = data
            addItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addItem[kSecAttrSynchronizable as String] = false
            let addStatus = SecItemAdd(addItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw Self.mapKeychainError(op: "write", status: addStatus)
            }
        default:
            throw Self.mapKeychainError(op: "update", status: updateStatus)
        }

        guard let readBack = try load(), readBack == record else {
            throw TrialLedgerError.readBackMismatch
        }
    }

    func delete() throws {
        var query = baseQuery
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.mapKeychainError(op: "delete", status: status)
        }
    }

    private static func mapKeychainError(op: String, status: OSStatus) -> TrialLedgerError {
        status == errSecInteractionNotAllowed ? .locked : .keychainFailed(op: op, status: status)
    }
}
