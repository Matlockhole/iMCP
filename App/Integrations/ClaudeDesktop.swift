import AppKit
import Combine
import Foundation
import OSLog

private let log = Logger.integration("claude-desktop")
private let configPath = FileManager.userHomeDirectoryURL
    .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json").path
private let configBookmarkKey = "me.mattt.iMCP.claudeConfigBookmark"

enum ClaudeDesktop {
    enum Error: LocalizedError {
        case noLocationSelected

        var errorDescription: String? {
            switch self {
            case .noLocationSelected:
                return "No location selected to save config"
            }
        }
    }

    /// Only inspect a file the user previously selected. Never prompt for access during diagnostics.
    static func checkConfiguration(command: String, trustedIDs: Set<String>) async -> ClaudeDesktopSettings.Check {
        await Task.detached(priority: .utility) {
            guard let url = try? getSecurityScopedConfigURL(),
                url.startAccessingSecurityScopedResource()
            else { return ClaudeDesktopSettings.Check.noAccess }
            defer { url.stopAccessingSecurityScopedResource() }
            return ClaudeDesktopSettings.check(at: url, command: command, trustedIDs: trustedIDs)
        }.value
    }

    @MainActor
    static func showConfigurationPanel() {
        do {
            let bookmarkedURL = try? getSecurityScopedConfigURL()
            let configURL = bookmarkedURL ?? URL(fileURLWithPath: configPath)
            let alert = NSAlert()
            alert.messageText = "Set Up iMCP Server"
            alert.informativeText = """
                This will set up the iMCP server in Claude Desktop. \
                iMCP identifies Claude Desktop by its code signature.

                Location: \(configURL.path)

                Your existing server configurations won't be affected.
                """

            alert.addButton(withTitle: "Set Up")
            alert.addButton(withTitle: "Cancel")

            NSApp.activate(ignoringOtherApps: true)

            let alertResponse = alert.runModal()
            if alertResponse == .alertFirstButtonReturn {
                log.debug("User clicked Save, updating configuration")

                try updateConfig(at: configURL, hasBookmark: bookmarkedURL != nil) { url in
                    try ClaudeDesktopSettings.update(
                        at: url,
                        command: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/imcp-server").path
                    )
                }
                log.notice("Configuration updated successfully")
            } else {
                log.debug("User cancelled configuration update")
            }
        } catch {
            log.error("Error configuring Claude Desktop: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Configuration Error"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .critical
            alert.runModal()
        }
    }
}

private func getSecurityScopedConfigURL() throws -> URL? {
    log.debug("Attempting to get security-scoped config URL")
    guard let bookmarkData = UserDefaults.standard.data(forKey: configBookmarkKey) else {
        log.debug("No bookmark data found in UserDefaults")
        return nil
    }

    var isStale = false
    let url = try URL(
        resolvingBookmarkData: bookmarkData,
        options: .withSecurityScope,
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
    )

    if isStale {
        log.debug("Bookmark data is stale but URL was resolved: \(url.path). Attempting to use it.")
        // We will still return the URL and let the caller try to use it and refresh the bookmark.
    }

    log.debug("Successfully retrieved security-scoped URL: \(url.path)")
    return url
}

private func saveSecurityScopedAccess(for url: URL) throws {
    log.debug("Creating security-scoped bookmark for URL: \(url.path)")
    let bookmarkData = try url.bookmarkData(
        options: .withSecurityScope,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
    )
    UserDefaults.standard.set(bookmarkData, forKey: configBookmarkKey)
    log.debug("Successfully saved security-scoped bookmark")
}

@MainActor
private func updateConfig(at url: URL, hasBookmark: Bool, write: (URL) throws -> Void) throws {
    let accessing = hasBookmark && url.startAccessingSecurityScopedResource()
    defer {
        if accessing { url.stopAccessingSecurityScopedResource() }
    }

    func save(to destination: URL) throws {
        try write(destination)
        do {
            try saveSecurityScopedAccess(for: destination)
        } catch {
            log.error("Saved configuration but could not save its bookmark: \(error.localizedDescription)")
        }
    }

    if accessing || FileManager.default.isWritableFile(atPath: url.path) {
        do {
            try save(to: url)
            return
        } catch let error as CocoaError
            where error.code == .fileWriteNoPermission || error.code == .fileReadNoPermission
        {
            log.debug("Requesting permission to access the configuration")
        }
    }

    let savePanel = NSSavePanel()
    savePanel.message = "Choose where to save the iMCP server settings."
    savePanel.prompt = "Set Up"
    savePanel.allowedContentTypes = [.json]
    savePanel.directoryURL = url.deletingLastPathComponent()
    savePanel.nameFieldStringValue = url.lastPathComponent
    savePanel.canCreateDirectories = true
    savePanel.showsHiddenFiles = false

    guard savePanel.runModal() == .OK, let selectedURL = savePanel.url else {
        log.error("No location selected to save configuration")
        throw ClaudeDesktop.Error.noLocationSelected
    }

    try save(to: selectedURL)
}


/// Discovery is presentation only. Trust always comes from the socket approval gate.
enum DoctorApp: String, CaseIterable, Identifiable, Sendable {
    case claude = "Claude Desktop"
    case codex = "Codex"
    case chatGPT = "ChatGPT"
    case cursor = "Cursor"
    case lmStudio = "LM Studio"
    case code = "Visual Studio Code"

    var id: String { rawValue }
    var sharedConfig: Self { self == .chatGPT ? .codex : self }

    var bundleID: String {
        switch self {
        case .claude: return "com.anthropic.claudefordesktop"
        case .codex: return "com.openai.codex"
        case .chatGPT: return "com.openai.chat"
        case .cursor: return "com.todesktop.230313mzl4w4u92"
        case .lmStudio: return "com.lmstudio.lmstudio"
        case .code: return "com.microsoft.VSCode"
        }
    }

    var format: ConnectionRepair.Format {
        switch self {
        case .codex, .chatGPT: return .codex
        case .code: return .vscode
        default: return .standard
        }
    }

    var relativePath: String {
        switch self {
        case .claude: return "Library/Application Support/Claude/claude_desktop_config.json"
        case .cursor: return ".cursor/mcp.json"
        case .lmStudio: return ".lmstudio/mcp.json"
        case .code: return "Library/Application Support/Code/User/mcp.json"
        case .codex, .chatGPT: return ".codex/config.toml"
        }
    }

    var bookmark: String {
        if self == .claude { return configBookmarkKey }
        return "me.mattt.iMCP.doctor." + sharedConfig.bundleID
    }

    @MainActor
    var installedURL: URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) { return url }
        let name = (self == .claude ? "Claude" : rawValue) + ".app"
        for directory in FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask]) {
            let url = directory.appendingPathComponent(name)
            if Bundle(url: url)?.executableURL != nil { return url }
        }
        return nil
    }

    func selectedURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmark) else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &stale
        ), !stale, url.lastPathComponent == (relativePath as NSString).lastPathComponent else { return nil }
        return url
    }
}

@MainActor
final class ConnectionDoctor: ObservableObject {
    static let shared = ConnectionDoctor()
    @Published private(set) var installed: [DoctorApp: URL] = [:]
    @Published private(set) var reports: [DoctorApp: ConnectionRepair.Report] = [:]
    @Published private(set) var selected: [DoctorApp: URL] = [:]
    @Published private(set) var backups: [DoctorApp: ConnectionRepair.Undo] = [:]
    @Published private(set) var listener: ListenerHealth?
    @Published private(set) var executable = false
    @Published private(set) var checking = false
    @Published private(set) var writing = false
    @Published private(set) var lastCheck: Date?
    @Published var note: String?
    private var generation = 0

    func select(_ app: DoctorApp) {
        let panel = NSOpenPanel()
        let expected = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(app.relativePath)
        panel.directoryURL = expected.deletingLastPathComponent()
        panel.message = "Select \(app.rawValue)’s \(expected.lastPathComponent) for diagnostics. Selecting it won’t edit it."
        panel.prompt = "Check"
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.lastPathComponent == expected.lastPathComponent else {
            note = "Choose \(expected.lastPathComponent) for \(app.rawValue)."
            return
        }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: app.bookmark)
            note = nil
        } catch {
            note = "Couldn’t save access to this file. Select it again in Finder."
        }
    }

    func check(_ server: ServerController) async {
        generation += 1
        let current = generation
        checking = true
        let command = server.serverCommand
        let ids = Set(server.trustedClients.map(\.id))
        let status = await server.listenerHealth()
        guard current == generation else { return }
        listener = status
        executable = FileManager.default.isExecutableFile(atPath: command)
        installed = Dictionary(uniqueKeysWithValues: DoctorApp.allCases.compactMap { app in
            app.installedURL.map { (app, $0) }
        })
        let results = await Task.detached(priority: .utility) {
            var files: [DoctorApp: URL] = [:]
            var checks: [DoctorApp: ConnectionRepair.Report] = [:]
            for app in DoctorApp.allCases where app == app.sharedConfig {
                guard let url = app.selectedURL() else { continue }
                files[app] = url
                guard url.startAccessingSecurityScopedResource() else { continue }
                defer { url.stopAccessingSecurityScopedResource() }
                checks[app] = try? ConnectionRepair.inspect(url, format: app.format, command: command, trusted: ids)
            }
            return (files, checks)
        }.value
        guard current == generation else { return }
        selected = results.0
        reports = results.1
        lastCheck = Date()
        checking = false
    }

    func change(_ app: DoctorApp, server: ServerController, undo: Bool) async {
        let key = app.sharedConfig
        guard !writing, let url = selected[key] else { return }
        let report = reports[key]
        let backup = backups[key]
        let command = server.serverCommand
        writing = true
        defer { writing = false }
        do {
            let result = try await Task.detached(priority: .userInitiated) { () throws -> ConnectionRepair.Undo? in
                guard url == key.selectedURL(), url.startAccessingSecurityScopedResource() else {
                    throw ConnectionRepair.Failure.changed
                }
                defer { url.stopAccessingSecurityScopedResource() }
                if undo {
                    guard let backup, backup.url == url else { throw ConnectionRepair.Failure.changed }
                    try ConnectionRepair.restore(backup)
                    return nil
                }
                guard let report, FileManager.default.isExecutableFile(atPath: command) else {
                    throw ConnectionRepair.Failure.unsupported
                }
                return try ConnectionRepair.apply(report, at: url, format: key.format, command: command)
            }.value
            backups[key] = result
            note = undo ? "Original settings restored." : "Settings updated. Reconnect in the client to verify the change."
        } catch let error as ConnectionRepair.Failure {
            note = error.localizedDescription
        } catch {
            note = "Couldn’t update the file. Check access and select the configuration again."
        }
        await check(server)
    }
}
