import Foundation
import XCTest

final class ClaudeDesktopSettingsTests: XCTestCase {
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("settings.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func update() throws {
        try ClaudeDesktopSettings.update(at: url, command: "/fixture/imcp-server")
    }

    func testDiagnosticsNeverWriteOrRequireACredentialForSignatureSetup() throws {
        let path = "/fixture/imcp-server"
        XCTAssertEqual(ClaudeDesktopSettings.check(at: url, command: path, trustedIDs: []), .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try update()
        let before = try Data(contentsOf: url)
        XCTAssertEqual(ClaudeDesktopSettings.check(at: url, command: path, trustedIDs: []), .commandMatches)
        XCTAssertEqual(ClaudeDesktopSettings.check(at: url, command: "old", trustedIDs: []), .wrongCommand)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testDiagnosticsRequireTheConfiguredCredentialToMatch() throws {
        let credential = ClientCredential.generate()
        let id = try XCTUnwrap(ClientCredential.identifier(for: credential))
        let server = ["command": "app", "env": [ClientCredential.environmentVariable: credential]] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["iMCP": server]])
        try data.write(to: url)
        XCTAssertEqual(ClaudeDesktopSettings.check(at: url, command: "app", trustedIDs: []), .unknownCredential)
        XCTAssertEqual(ClaudeDesktopSettings.check(at: url, command: "app", trustedIDs: [id]), .trustedCredential)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testMissingFileCreatesPrivateSettingsWithoutCredential() throws {
        try update()

        let expected = ["mcpServers": ["iMCP": ["command": "/fixture/imcp-server"]]]
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        XCTAssertEqual(saved, expected as NSDictionary)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testUpdateKeepsExistingCredentialAndOtherSettings() throws {
        let edited = """
            {
              "preferences": {"zoom": 1.25, "theme": null},
              "mcpServers": {
                "other": {"url": "https://fixture.invalid", "enabled": false},
                "iMCP": {
                  "command": "previous", "args": ["--example"], "future": [1, true],
                  "env": {"OTHER": "data:text/plain;base64,QQ==", "\(ClientCredential.environmentVariable)": "edited"}
                }
              }
            }
            """
        try Data(edited.utf8).write(to: url)
        try update()

        let expected = edited.replacingOccurrences(of: "\"previous\"", with: "\"/fixture/imcp-server\"")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        XCTAssertEqual(saved, try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary)
    }

    func testMalformedSettingsRemainUntouched() throws {
        for text in [
            "", "{", "[]", #"{"mcpServers":null}"#, #"{"mcpServers":{"iMCP":[]}}"#,
            #"{"mcpServers":{"iMCP":{"env":false}}}"#,
        ] {
            let original = Data(text.utf8)
            try original.write(to: url)
            XCTAssertThrowsError(try update(), text)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testUnreadableFileRemainsUntouched() throws {
        let original = Data(#"{"keep":true}"#.utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        XCTAssertThrowsError(try update())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testWriteFailureLeavesSettingsUntouched() throws {
        let original = Data(
            """
            {"mcpServers":{"iMCP":{"env":{"\(ClientCredential.environmentVariable)":"existing"}}}}
            """.utf8
        )
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        XCTAssertThrowsError(try update())
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRepairKeepsOtherServersAndEnvironmentAndUndoRestoresOriginalBytes() throws {
        let data = Data(
            #"{"mcpServers":{"other":{"command":"other"},"iMCP":{"command":"/old/imcp-server","env":{"A":"b"}}}}"#.utf8
        )
        try data.write(to: url)
        let path = "/new/imcp-server"
        let report = try ConnectionRepair.inspect(url, format: .standard, command: path, trusted: [])
        XCTAssertEqual(report.state, .wrongPath)
        let undo = try ConnectionRepair.apply(report, at: url, format: .standard, command: path)
        let updated = try Data(contentsOf: url)
        let expected = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "/old/", with: "/new/").utf8)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: updated) as? NSDictionary,
            try JSONSerialization.jsonObject(with: expected) as? NSDictionary
        )
        try ConnectionRepair.restore(undo)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testChangesAfterInspectionOrRepairAreNeverOverwritten() throws {
        let path = "/new/imcp-server"
        try Data("{}".utf8).write(to: url)
        let report = try ConnectionRepair.inspect(url, format: .vscode, command: path, trusted: [])
        let edit = Data(#"{"other":true}"#.utf8)
        try edit.write(to: url)
        XCTAssertThrowsError(try ConnectionRepair.apply(report, at: url, format: .vscode, command: path))
        let newer = try ConnectionRepair.inspect(url, format: .vscode, command: path, trusted: [])
        let undo = try ConnectionRepair.apply(newer, at: url, format: .vscode, command: path)
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let servers = config?["servers"] as? [String: [String: String]]
        XCTAssertEqual(servers?["iMCP"]?["type"], "stdio")
        try edit.write(to: url)
        XCTAssertThrowsError(try ConnectionRepair.restore(undo))
        XCTAssertEqual(try Data(contentsOf: url), edit)
    }

    func testCodexRepairIsScopedToExistingTable() throws {
        let text = """
            [mcp_servers.other]
            command = "/old/imcp-server"
            [mcp_servers.iMCP]
            command = "/stale/imcp-server"
            args = []
            """
        try Data(text.utf8).write(to: url)
        let path = "/new/imcp-server"
        let report = try ConnectionRepair.inspect(url, format: .codex, command: path, trusted: [])
        _ = try ConnectionRepair.apply(report, at: url, format: .codex, command: path)
        XCTAssertEqual(
            try String(contentsOf: url, encoding: .utf8),
            text.replacingOccurrences(of: "/stale", with: "/new")
        )
    }

    func testRepairsRefuseUnrelatedCommandsAndAmbiguousFiles() throws {
        for text in [
            "{", #"{"mcpServers":{"imcp":{}}}"#, #"{"mcpServers":{"iMCP":{"command":"custom-wrapper"}}}"#,
            #"{"mcpServers":{"iMCP":{"url":"https://example.org"}}}"#,
        ] {
            let data = Data(text.utf8)
            try data.write(to: url)
            let report = try ConnectionRepair.inspect(url, format: .standard, command: "app", trusted: [])
            XCTAssertEqual(report.state, .unsupported)
            XCTAssertThrowsError(try ConnectionRepair.apply(report, at: url, format: .standard, command: "app"))
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testResetKeyProtectsKnownCredentialsAndRestoresOriginalBytes() throws {
        let value = ClientCredential.generate()
        let id = try XCTUnwrap(ClientCredential.identifier(for: value))
        let env = [ClientCredential.environmentVariable: value, "OTHER": "keep"]
        let server: [String: Any] = ["command": "app", "env": env]
        let bytes = try JSONSerialization.data(withJSONObject: ["mcpServers": ["iMCP": server]])
        try bytes.write(to: url)
        let report = try ConnectionRepair.inspect(url, format: .standard, command: "app", trusted: [])
        XCTAssertTrue(report.removableKey)
        XCTAssertThrowsError(
            try ConnectionRepair.resetUnknownKey(report, at: url, format: .standard, command: "app", known: [id])
        )
        let undo = try ConnectionRepair.resetUnknownKey(report, at: url, format: .standard, command: "app", known: [])
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let servers = saved?["mcpServers"] as? [String: [String: Any]]
        XCTAssertEqual(servers?["iMCP"]?["env"] as? [String: String], ["OTHER": "keep"])
        try ConnectionRepair.restore(undo)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}
