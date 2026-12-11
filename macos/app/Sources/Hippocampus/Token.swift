import Foundation
import Security

/// The server's bearer token, kept in the login keychain: service
/// "hippocampus", account the data folder's name, so a test install and the
/// real one never share it. Only this app (by its signature) reads it
/// without macOS asking. An older install's <root>/token file is moved in
/// and deleted.
enum Token {
    static let service = "hippocampus"

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func get(root: URL) throws -> String {
        let account = root.lastPathComponent
        if let t = read(account) { return t }
        let file = root.appending(path: "token")
        if let t = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !t.isEmpty {
            try store(t, account: account)
            try? FileManager.default.removeItem(at: file)
            return t
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw Failure(description: "couldn't make a token")
        }
        let t = bytes.map { String(format: "%02x", $0) }.joined()
        try store(t, account: account)
        return t
    }

    /// Moves the token to the account for a renamed data folder.
    static func move(from old: String, to new: URL) throws {
        guard read(new.lastPathComponent) == nil, let t = read(old) else { return }
        try store(t, account: new.lastPathComponent)
        SecItemDelete(query(old) as CFDictionary)
    }

    static func delete(root: URL) {
        SecItemDelete(query(root.lastPathComponent) as CFDictionary)
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func store(_ token: String, account: String) throws {
        var q = query(account)
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrLabel as String] = "hippocampus server token (\(account))"
        q[kSecAttrDescription as String] = "hippocampus"
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw Failure(description: "couldn't save the token in the keychain (\(status))")
        }
    }
}
