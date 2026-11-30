import Foundation
import Security

/// 九号 BLE V2 密钥只放本机 Keychain，永不进仓库、不进聊天。
/// 配对时先存候选密钥（SET_PWD 之前就落盘，断线也不丢唯一副本），
/// 只有 0x5D 认证成功才把候选密钥提升为已确认密钥。
/// 与 FaultGrace/NinebotDashX 的 NinebotVehicleKeyStore 同源，service 改为本 App 专属。
struct NinebotVehicleKeyStore {
    struct Record: Codable {
        var confirmedKey: Data?
        var pendingKey: Data?
        var pendingWriteAcknowledged = false

        var authenticationCandidates: [Data] {
            var result: [Data] = []
            if let pendingKey { result.append(pendingKey) }
            if let confirmedKey, !result.contains(confirmedKey) { result.append(confirmedKey) }
            return result
        }
    }

    enum Failure: LocalizedError {
        case system(OSStatus)
        case invalidRecord
        var errorDescription: String? {
            switch self {
            case .system(let code): return CWL("钥匙串无法访问（{1}）；请先解锁 iPhone。", [String(code)])
            case .invalidRecord: return CWL("保存的蓝牙密钥记录无效；原记录未修改。")
            }
        }
    }

    private let service = "com.carwithin.vehicle.ble-v2"

    /// 删除指定车辆的整条记录（含已确认与候选密钥）。不先读记录：损坏的记录也要能删。
    func remove(for id: UUID) throws {
        let status = SecItemDelete(baseQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.system(status) }
    }

    /// 密钥为空视为有效（无密钥）；非空则长度须为 32 或 16 字节。
    private func isValidKey(_ key: Data?) -> Bool {
        guard let key = key else { return true }
        return key.count == 32 || key.count == 16
    }

    func load(for id: UUID) throws -> Record {
        var query = baseQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return Record() }
        guard status == errSecSuccess else { throw Failure.system(status) }
        guard let data = result as? Data,
              let record = try? JSONDecoder().decode(Record.self, from: data),
              isValidKey(record.confirmedKey),
              isValidKey(record.pendingKey)
        else { throw Failure.invalidRecord }
        return record
    }

    /// 明确要求重配才生成新候选，否则复用上次没走完的候选密钥。
    func prepareCandidate(for id: UUID, forceNew: Bool = false) throws -> Data {
        var record = try load(for: id)
        if !forceNew, let pending = record.pendingKey { return pending }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw Failure.system(status) }
        let candidate = Data(bytes)
        record.pendingKey = candidate
        record.pendingWriteAcknowledged = false
        try save(record, for: id)
        return candidate
    }

    func acknowledgeWrite(_ key: Data, for id: UUID) throws {
        var record = try load(for: id)
        guard record.pendingKey == key else { throw Failure.invalidRecord }
        record.pendingWriteAcknowledged = true
        try save(record, for: id)
    }

    /// 只有 0x5D 认证成功才提升密钥。认证失败时原已确认密钥与候选密钥都保留。
    func confirmAuthentication(_ key: Data, for id: UUID) throws {
        var record = try load(for: id)
        guard record.pendingKey == key || record.confirmedKey == key else { throw Failure.invalidRecord }
        record.confirmedKey = key
        if record.pendingKey == key {
            record.pendingKey = nil
            record.pendingWriteAcknowledged = false
        }
        try save(record, for: id)
    }

    private func baseQuery(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    private func save(_ record: Record, for id: UUID) throws {
        let data = try JSONEncoder().encode(record)
        let query = baseQuery(id)
        let update: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            let insertion = query.merging(update) { _, new in new }
            let addStatus = SecItemAdd(insertion as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Failure.system(addStatus) }
        } else if status != errSecSuccess {
            throw Failure.system(status)
        }
    }
}
