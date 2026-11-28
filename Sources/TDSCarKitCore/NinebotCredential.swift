// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import Security

/// 一辆车的离线凭证：SN + 16 字节 appEnc（0x6005 的 CCM 密钥）。
public struct NinebotCredential: Codable, Equatable {
    public var sn: String
    public var appEncHex: String
    public var efTimestampSec: Double?
    public var exTime: Double?
    public var reTime: Double?

    public init(sn: String, appEncHex: String, efTimestampSec: Double? = nil, exTime: Double? = nil, reTime: Double? = nil) {
        self.sn = sn
        self.appEncHex = appEncHex
        self.efTimestampSec = efTimestampSec
        self.exTime = exTime
        self.reTime = reTime
    }

    public var normalizedSN: String { sn.trimmingCharacters(in: .whitespaces).uppercased() }

    public var appEnc: [UInt8]? {
        guard let bytes = NinebotFrames.unhex(appEncHex), bytes.count == 16 else { return nil }
        return bytes
    }

    public var masked: String {
        guard appEncHex.count >= 8 else { return "****" }
        return String(appEncHex.prefix(4)) + "****" + String(appEncHex.suffix(4))
    }

    public var isValid: Bool { normalizedSN.count >= 8 && appEnc != nil }
}

public enum NinebotCredentialParser {
    /// 接收 32 位十六进制，或 {"data":{"appEnc":..}} / {"appEnc":..} 形式的授权 JSON。
    public static func parse(_ input: String, sn: String) throws -> NinebotCredential {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NinebotV3Error.malformedFrame("请输入 32 位十六进制凭证或授权 JSON") }

        if text.hasPrefix("{") {
            guard let data = text.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NinebotV3Error.malformedFrame("授权 JSON 格式错误")
            }
            let body = (root["data"] as? [String: Any]) ?? root
            guard let raw = body["appEnc"] as? String, !raw.isEmpty else {
                throw NinebotV3Error.malformedFrame("JSON 里缺少 appEnc")
            }
            let resolvedSN = (body["sn"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? sn
            let credential = NinebotCredential(
                sn: resolvedSN,
                appEncHex: try normalize(raw),
                efTimestampSec: number(body["efTimestamp"]).map { $0 > 1e10 ? $0 / 1000 : $0 },
                exTime: number(body["exTime"]),
                reTime: number(body["reTime"])
            )
            guard credential.isValid else { throw NinebotV3Error.malformedFrame("SN 或凭证长度不合法") }
            return credential
        }

        let credential = NinebotCredential(sn: sn, appEncHex: try normalize(text))
        guard credential.isValid else { throw NinebotV3Error.malformedFrame("凭证必须是 32 位十六进制且 SN 不能为空") }
        return credential
    }

    private static func normalize(_ raw: String) throws -> String {
        guard let bytes = NinebotFrames.unhex(raw), bytes.count == 16 else {
            throw NinebotV3Error.invalidKeyLength(NinebotFrames.unhex(raw)?.count ?? 0)
        }
        return NinebotFrames.hex(bytes)
    }

    private static func number(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String { return Double(s) }
        return nil
    }
}

/// 凭证存 Keychain（kSecClassGenericPassword），不落 UserDefaults。
public enum NinebotCredentialStore {
    private static let service = "cn.carwithin.ninebot.credential"
    private static let account = "v3_creds"

    public static func save(_ credential: NinebotCredential) throws {
        let data = try JSONEncoder().encode(credential)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NinebotV3Error.malformedFrame("Keychain 写入失败（\(status)）")
        }
    }

    public static func load() -> NinebotCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let credential = try? JSONDecoder().decode(NinebotCredential.self, from: data) else { return nil }
        return credential
    }

    public static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
