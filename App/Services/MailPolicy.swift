import CryptoKit
import Foundation
import Security

enum AutomaticMailError: LocalizedError, CustomStringConvertible, Equatable {
    case notAllowed, invalid, duplicate, limit, secret, quote, unknown, nativeReply, nativeChanged, nativeUnknown
    var description: String {
        switch self {
        case .notAllowed:
            return "Automatic delivery requires a specific local rule for this trusted client, sender and recipient."
        case .nativeReply:
            return "Apple Mail cannot verify reply quote levels. Use a rule with SMTP or review a draft manually."
        case .nativeChanged:
            return "Mail could not verify the exact outgoing message. Check the sender, signature and automatic Cc/Bcc."
        case .nativeUnknown:
            return "Mail did not confirm submission. Check Outbox and Sent. Do not retry automatically."
        case .invalid:
            return "Check the delivery rule and use one plain address, a subject and a nonempty plain-text body."
        case .duplicate:
            return "This request or message has already been attempted. Check with the recipient before retrying."
        case .limit: return "The automatic delivery limit has been reached."
        case .secret: return "The protected delivery rule is unavailable. Check Mail settings and Keychain."
        case .quote: return "Could not safely reconstruct this conversation. Open it in Mail for manual review."
        case .unknown: return "SMTP did not confirm acceptance. Do not retry automatically. Check with the provider."
        }
    }
    var errorDescription: String? { description }
}

struct MailPolicy: Identifiable, Codable, Equatable, Sendable {
    static let enabledKey = "allowAutomaticMailSubmission"
    static let rulesKey = "automaticMailRules"
    let id: UUID
    let client: String
    let clientIssuedAt: Date
    let sender: String
    let recipient: String
    let host: String
    let port: Int
    let username: String

    enum Transport: String, Codable, Sendable {
        case appleMail, smtp
    }

    // Existing rules were SMTP-only. Never migrate an existing grant to another transport.
    var transport: Transport?
    var route: Transport { transport ?? .smtp }
    var endpoint: String { (port == 465 ? "smtps://" : "smtp://") + host + ":\(port)" }

    static func address(_ value: String) throws -> String {
        let pieces = value.split(separator: "@", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+_-'%")
        guard pieces.count == 2, !pieces[0].isEmpty, pieces[0].utf8.count <= 64,
            value.utf8.count <= 254, pieces[0].unicodeScalars.allSatisfy(allowed.contains),
            !pieces[0].hasPrefix("."), !pieces[0].hasSuffix("."), !pieces[0].contains(".."),
            hostname(String(pieces[1]))
        else { throw AutomaticMailError.invalid }
        return value
    }

    private static func hostname(_ value: String) -> Bool {
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && value.utf8.count <= 253
            && labels.allSatisfy { label in
                (1 ... 63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                    && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
    }

    func validate() throws {
        guard !client.isEmpty else { throw AutomaticMailError.invalid }
        _ = try Self.address(sender)
        _ = try Self.address(recipient)
        if route == .appleMail {
            guard host.isEmpty, username.isEmpty, port == 0 else { throw AutomaticMailError.invalid }
            return
        }
        guard Self.hostname(host), [465, 587].contains(port),
            !username.isEmpty, username.utf8.count <= 320,
            !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AutomaticMailError.invalid }
    }

    static func load(_ defaults: UserDefaults = .standard) throws -> [MailPolicy] {
        guard let data = defaults.data(forKey: rulesKey) else { return [] }
        return try JSONDecoder().decode([Self].self, from: data)
    }

    static func match(_ rules: [MailPolicy], client: String?, sender: String, recipient: String) throws -> MailPolicy {
        let matches = rules.filter {
            $0.client == client && $0.sender.caseInsensitiveCompare(sender) == .orderedSame && $0.recipient == recipient
        }
        guard matches.count == 1, let rule = matches.first else { throw AutomaticMailError.notAllowed }
        try rule.validate()
        return rule
    }

    // Bind the password to all policy fields, so editing a preference cannot redirect it to another host.
    var approvalIdentifier: String {
        let issued = String(clientIssuedAt.timeIntervalSinceReferenceDate.bitPattern)
        let destination = route == .appleMail ? "apple-mail" : endpoint
        let key = [id.uuidString, client, issued, sender, recipient, destination, username].joined(separator: "\0")
        return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    private var query: [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: "me.mattt.iMCP.mailSubmission",
            kSecAttrAccount as String: approvalIdentifier,
        ]
    }

    func storeApproval(_ supplied: String) throws {
        try validate()
        // A protected marker binds native rules to these exact fields without an account password.
        let password = route == .appleMail ? UUID().uuidString : supplied
        guard !password.isEmpty, !password.contains("\0") else { throw AutomaticMailError.invalid }
        var entry = query
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        entry[kSecValueData as String] = Data(password.utf8)
        entry[kSecAttrLabel as String] = "iMCP Mail · \(sender) · \(route == .appleMail ? "Apple Mail" : host)"
        guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw AutomaticMailError.secret }
    }

    func approvalSecret() throws -> String {
        var entry = query
        entry[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(entry as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty
        else { throw AutomaticMailError.secret }
        return value
    }

    func removeApproval() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AutomaticMailError.secret }
    }
}

/// Reserve before network I/O. A timeout after DATA may mean the server accepted the mail.
actor MailAttempts {
    static let shared = MailAttempts()
    private let defaults: UserDefaults
    private let key = "mailSubmissionAttempts"
    init(suite: String? = nil) {
        defaults = suite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    private struct Entry: Codable {
        let id: UUID
        let date: Date
        let digest: Data
    }

    func reserve(_ id: UUID, fingerprint: Data, now: Date = Date()) throws {
        let saved = defaults.data(forKey: key) ?? Data("[]".utf8)
        var entries = try JSONDecoder().decode([Entry].self, from: saved).filter {
            now.timeIntervalSince($0.date) < 86400
        }
        let digest = Data(SHA256.hash(data: fingerprint))
        guard !entries.contains(where: { $0.id == id || $0.digest == digest }) else {
            throw AutomaticMailError.duplicate
        }
        guard entries.count < 10, entries.filter({ now.timeIntervalSince($0.date) < 60 }).count < 2 else {
            throw AutomaticMailError.limit
        }
        entries.append(Entry(id: id, date: now, digest: digest))
        defaults.set(try JSONEncoder().encode(entries), forKey: key)
    }
}
