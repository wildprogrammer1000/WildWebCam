import Foundation
import CryptoKit

/// One signing identity per local user. The Keychain item never leaves the
/// Mac; only the X9.63 public key is used for device enrollment.
enum MacIdentity {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wildsoft.wildwebcam.mac.pairing",
        kSecAttrAccount as String: "receiver-v2",
        kSecAttrSynchronizable as String: false
    ]

    static func load() throws -> P256.Signing.PrivateKey {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try P256.Signing.PrivateKey(rawRepresentation: bytes)
        }
        guard status == errSecItemNotFound else { throw keyError(status) }
        let key = P256.Signing.PrivateKey()
        var record = item
        record[kSecValueData as String] = key.rawRepresentation
        record[kSecAttrLabel as String] = "WildWebCam · Mac 연결"
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(record as CFDictionary, nil)
        if added == errSecDuplicateItem {
            let retry = SecItemCopyMatching(query as CFDictionary, &result)
            guard retry == errSecSuccess, let bytes = result as? Data else { throw keyError(retry) }
            return try P256.Signing.PrivateKey(rawRepresentation: bytes)
        }
        guard added == errSecSuccess else { throw keyError(added) }
        return key
    }

    private static func keyError(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Mac 키체인의 WildWebCam 연결 키를 사용할 수 없습니다. (\(status))"])
    }
}
