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
            let config = try read(at: url)
            let servers = try object(config["mcpServers"], field: "mcpServers")
            guard let value = servers["iMCP"] else { return .missing }
            let server = try object(value, field: "iMCP")
            guard server["command"] as? String == command else { return .wrongCommand }
            let env = try object(server["env"], field: "env")
            guard let raw = env[ClientCredential.environmentVariable] else { return .commandMatches }
            guard let value = raw as? String, let id = ClientCredential.identifier(for: value),
                trustedIDs.contains(id)
            else { return .unknownCredential }
            return .trustedCredential
        } catch is InvalidObject {
            return .invalid
        } catch let error as CocoaError where error.code == .propertyListReadCorrupt {
            return .invalid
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
