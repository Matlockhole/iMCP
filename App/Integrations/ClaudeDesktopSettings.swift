import CryptoKit
import Foundation

enum ClaudeDesktopSettings {
    private typealias Object = [String: Any]

    private struct InvalidObject: LocalizedError {
        let field: String

        var errorDescription: String? {
            "Expected a JSON object for \(field) in the Claude Desktop configuration."
        }
    }

    enum Check: Equatable, Sendable {
        case noAccess, invalid, missing, wrongCommand, commandMatches, trustedCredential, unknownCredential
    }

    /// Examine only the selected server. Never return the config, secrets or parser errors to the UI.
    static func check(at url: URL, command: String, trustedIDs: Set<String>) -> Check {
        do {
            let report = try ConnectionRepair.inspect(url, format: .standard, command: command, trusted: trustedIDs)
            switch report.state {
            case .missing: return .missing
            case .wrongPath: return .wrongCommand
            case .configured: return report.trustedID == nil ? .commandMatches : .trustedCredential
            case .unknownKey: return .unknownCredential
            case .unsupported: return .invalid
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .noAccess
        }
    }

    /// Reads the selected destination after the setup and save panels have closed.
    ///
    /// iMCP trusts Claude Desktop by its code signature, so it writes no credential.
    /// It keeps the server's environment as it is,
    /// including a credential that an earlier version wrote,
    /// which keeps working.
    static func update(at url: URL, command: String) throws {
        var config = try read(at: url)
        var servers = try object(config["mcpServers"], field: "mcpServers")
        var server = try object(servers["iMCP"], field: "mcpServers.iMCP")
        if server["env"] != nil {
            _ = try object(server["env"], field: "mcpServers.iMCP.env")
        }

        server["command"] = command
        servers["iMCP"] = server
        config["mcpServers"] = servers

        let data = try JSONSerialization.data(
            withJSONObject: config,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func read(at url: URL) throws -> Object {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
        return try object(JSONSerialization.jsonObject(with: data), field: "the document")
    }

    private static func object(_ value: Any?, field: String) throws -> Object {
        guard let value else { return [:] }
        guard let object = value as? Object else { throw InvalidObject(field: field) }
        return object
    }
}

/// A revision is deliberately opaque. The UI never needs the contents of a settings file.
enum ConnectionRepair {
    enum Format: Sendable { case standard, vscode, codex }

    enum State: Equatable, Sendable {
        case missing, wrongPath, configured, unknownKey, unsupported
    }

    struct Report: Equatable, Sendable {
        let state: State
        let revision: Data
        var trustedID: String?
        var removableKey = false
    }

    struct Undo: Sendable {
        let url: URL
        fileprivate let original: Data
        let revision: Data

        func preservingOriginal(from backup: Undo) -> Undo {
            Undo(url: url, original: backup.original, revision: revision)
        }
    }

    enum Failure: LocalizedError {
        case changed, unsupported, unsafeFile

        var errorDescription: String? {
            switch self {
            case .changed: return "Settings changed. Run the Doctor again. No changes were made."
            case .unsupported: return "Review this configuration manually. Automatic repair is unavailable."
            case .unsafeFile: return "Choose a regular settings file under 4 MB, without symbolic links."
            }
        }
    }

    private typealias Object = [String: Any]

    private static func digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private static func read(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
            let size = info.fileSize, size < 4_194_304
        else { throw Failure.unsafeFile }
        return try Data(contentsOf: url)
    }

    static func inspect(
        _ url: URL,
        format: Format,
        command: String,
        trusted: Set<String>,
        known: Set<String> = []
    ) throws -> Report {
        let data = try read(url)
        let revision = digest(data)
        let review = Report(state: .unsupported, revision: revision)
        if format == .codex {
            guard let entry = codexEntry(data) else { return review }
            return Report(state: entry.path == command ? .configured : .wrongPath, revision: revision)
        }

        let key = format == .vscode ? "servers" : "mcpServers"
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
            root[key] == nil || root[key] is Object
        else { return review }
        let servers = root[key] as? Object ?? [:]
        guard let raw = servers["iMCP"] else {
            guard !servers.keys.contains(where: { $0.lowercased() == "imcp" }) else { return review }
            return Report(state: .missing, revision: revision)
        }
        guard let entry = raw as? Object, entry["url"] == nil, entry["serverUrl"] == nil,
            entry["type"] == nil || entry["type"] as? String == "stdio",
            entry["env"] == nil || entry["env"] is Object,
            let path = entry["command"] as? String
        else { return review }
        if path != command {
            guard path == "imcp-server" || path.hasSuffix("/imcp-server") else { return review }
            return Report(state: .wrongPath, revision: revision)
        }
        let env = entry["env"] as? Object
        if let value = env?[ClientCredential.environmentVariable] {
            guard let token = value as? String, let id = ClientCredential.identifier(for: token)
            else { return Report(state: .unknownKey, revision: revision) }
            guard trusted.contains(id) else {
                return Report(state: .unknownKey, revision: revision, removableKey: !known.contains(id))
            }
            return Report(state: .configured, revision: revision, trustedID: id)
        }
        return Report(state: .configured, revision: revision)
    }

    /// Edit just one literal command in an existing, unambiguous Codex table.
    /// Leave other TOML syntax, including multiline strings, to the native client.
    private static func codexEntry(_ data: Data) -> (lines: [String], index: Int, path: String)? {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\"\"\""),
            !text.contains("'''"), !text.contains("\r")
        else { return nil }
        let lines = text.components(separatedBy: "\n")
        var inTable = false
        var found = false
        var result: (lines: [String], index: Int, path: String)?
        for (index, line) in lines.enumerated() {
            let item = line.trimmingCharacters(in: .whitespaces)
            if item.hasPrefix("[") {
                inTable = item == "[mcp_servers.iMCP]"
                if inTable {
                    guard !found else { return nil }
                    found = true
                }
                continue
            }
            guard inTable, !item.isEmpty, !item.hasPrefix("#") else { continue }
            let pair = item.components(separatedBy: "=")
            guard pair.count >= 2 else { return nil }
            let field = pair[0].trimmingCharacters(in: .whitespaces)
            guard field != "url" else { return nil }
            guard field == "command" else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            guard result == nil, pair.count == 2, value.hasPrefix("\""), value.hasSuffix("\""),
                !value.contains("\\")
            else { return nil }
            let path = String(value.dropFirst().dropLast())
            guard !path.contains("\""), path.hasSuffix("/imcp-server") || path == "imcp-server" else { return nil }
            result = (lines, index, path)
        }
        return result
    }

    private static func replacement(_ data: Data, format: Format, command: String) throws -> Data {
        if format == .codex {
            guard var entry = codexEntry(data), !command.contains("\""), !command.contains("\\"),
                !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw Failure.unsupported }
            entry.lines[entry.index] = "command = \"\(command)\""
            return Data(entry.lines.joined(separator: "\n").utf8)
        }
        let key = format == .vscode ? "servers" : "mcpServers"
        guard var root = try JSONSerialization.jsonObject(with: data) as? Object else { throw Failure.unsupported }
        var servers = root[key] as? Object ?? [:]
        var entry = servers["iMCP"] as? Object ?? [:]
        if format == .vscode && entry.isEmpty { entry["type"] = "stdio" }
        entry["command"] = command
        servers["iMCP"] = entry
        root[key] = servers
        return try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// Keep a byte-for-byte, session-only backup. Never put secrets into preferences or sidecar files.
    static func apply(_ report: Report, at url: URL, format: Format, command: String) throws -> Undo {
        guard report.state == .wrongPath || report.state == .missing else { throw Failure.unsupported }
        let data = try read(url)
        guard digest(data) == report.revision else { throw Failure.changed }
        let current = try inspect(url, format: format, command: command, trusted: [])
        guard current == report else { throw Failure.changed }
        let updated = try replacement(data, format: format, command: command)
        try replace(url, expecting: report.revision, with: updated)
        return Undo(url: url, original: data, revision: digest(updated))
    }

    /// Only remove a literal iMCP key missing from the credential store, never a placeholder or pending key.
    static func resetUnknownKey(
        _ report: Report,
        at url: URL,
        format: Format,
        command: String,
        known: Set<String>
    ) throws -> Undo {
        guard report.removableKey, format != .codex else { throw Failure.unsupported }
        let current = try inspect(url, format: format, command: command, trusted: known, known: known)
        guard current == report else { throw Failure.changed }
        let data = try read(url)
        let key = format == .vscode ? "servers" : "mcpServers"
        guard digest(data) == report.revision,
            var root = try JSONSerialization.jsonObject(with: data) as? Object,
            var servers = root[key] as? Object, var entry = servers["iMCP"] as? Object,
            var env = entry["env"] as? Object
        else { throw Failure.changed }
        env.removeValue(forKey: ClientCredential.environmentVariable)
        entry["env"] = env
        servers["iMCP"] = entry
        root[key] = servers
        let updated = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try replace(url, expecting: report.revision, with: updated)
        return Undo(url: url, original: data, revision: digest(updated))
    }

    static func restore(_ undo: Undo) throws {
        try replace(undo.url, expecting: undo.revision, with: undo.original)
    }

    private static func replace(_ url: URL, expecting revision: Data, with updated: Data) throws {
        var coordinationError: NSError?
        var failure: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do {
                guard target.standardizedFileURL == url.standardizedFileURL,
                    try digest(read(target)) == revision
                else { throw Failure.changed }
                try updated.write(to: target, options: .atomic)
            } catch {
                failure = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
    }
}
