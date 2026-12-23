import Foundation
import Security

struct KeychainStore: Sendable {
  private let service = "com.saymyname.mac"
  private let account = "llm-api-key"
  private let legacyAccount = "deepseek-api-key"

  func readAPIKey() throws -> String? {
    if let value = try readAPIKey(account: account) {
      return value
    }
    return try readAPIKey(account: legacyAccount)
  }

  private func readAPIKey(account: String) throws -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]

    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess,
      let data = item as? Data,
      let value = String(data: data, encoding: .utf8)
    else {
      throw KeychainError.unhandled(status)
    }
    return value
  }

  func saveAPIKey(_ value: String) throws {
    try saveAPIKey(value, account: account)
    let status = SecItemDelete(matchQuery(account: legacyAccount) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainError.unhandled(status)
    }
  }

  private func saveAPIKey(_ value: String, account: String) throws {
    let match = matchQuery(account: account)

    if value.isEmpty {
      let status = SecItemDelete(match as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw KeychainError.unhandled(status)
      }
      return
    }

    let data = Data(value.utf8)
    let updateStatus = SecItemUpdate(
      match as CFDictionary,
      [kSecValueData as String: data] as CFDictionary
    )
    if updateStatus == errSecSuccess { return }
    guard updateStatus == errSecItemNotFound else {
      throw KeychainError.unhandled(updateStatus)
    }

    var add = match
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    let addStatus = SecItemAdd(add as CFDictionary, nil)
    guard addStatus == errSecSuccess else {
      throw KeychainError.unhandled(addStatus)
    }
  }

  private func matchQuery(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }
}

enum KeychainError: LocalizedError {
  case unhandled(OSStatus)

  var errorDescription: String? {
    switch self {
    case .unhandled(let status): "Keychain error: \(status)"
    }
  }
}
