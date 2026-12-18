import AppKit
import ServiceManagement
import SwiftUI

/// What the Settings window shows and changes.
///
/// `ServerController` provides the person's settings.
/// In Debug builds, ``ScreenshotMode`` provides invented ones.
@MainActor
protocol SettingsModel: ObservableObject {
    var computedServiceConfigs: [ServiceConfig] { get }
    func setService(_ config: ServiceConfig, enabled: Bool)

    func isToolEnabled(_ name: String) -> Bool
    func setTool(_ name: String, enabled: Bool)
    /// Tells clients to list the tools again after a service's "Allow tools that make changes" setting changed.
    func toolListChanged()

    var trustedClients: [ClientRecord] { get }
    var legacyTrustedClientNames: [String] { get }
    func removeTrustedClient(_ record: ClientRecord)
    func removeLegacyTrustedClient(_ name: String)
    func resetTrustedClients()

    /// The path of the command that clients run to connect to iMCP.
    var serverCommand: String { get }

    var launchesAtLogin: Bool { get }
    func setLaunchesAtLogin(_ enabled: Bool) throws

    /// The folders that the Files service shares.
    func sharedFolders() -> [(id: UUID, status: FilesRootStatus)]
    func shareFolder(_ url: URL) throws
    func stopSharingFolder(_ id: UUID)

    /// The accounts that have event calendars, with their calendars.
    func calendarAccounts() -> [CalendarAccount]
    /// Where the Calendar pane keeps which calendars clients can see.
    var calendarSelectionStore: CalendarSelectionStore { get }
    /// The accounts that the Calendar pane shows expanded when it opens.
    var initiallyExpandedCalendarAccounts: Set<String> { get }
}

extension ServerController: SettingsModel {
    var serverCommand: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/imcp-server").path
    }

    var launchesAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func setLaunchesAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    func sharedFolders() -> [(id: UUID, status: FilesRootStatus)] {
        FilesRootStore.shared.summaries()
    }

    func shareFolder(_ url: URL) throws {
        try FilesRootStore.shared.add(url)
    }

    func stopSharingFolder(_ id: UUID) {
        FilesRootStore.shared.remove(id)
    }

    func calendarAccounts() -> [CalendarAccount] {
        CalendarService.shared.calendarsBySource()
    }

    var calendarSelectionStore: CalendarSelectionStore {
        CalendarService.shared.calendarSelectionStore
    }

    // Each account starts collapsed.
    var initiallyExpandedCalendarAccounts: Set<String> { [] }
}

struct SettingsView<Model: SettingsModel>: View {
    @ObservedObject var model: Model
    var isMenuBarExtraInserted: Bool

    // Settings reopens to the pane that was open last.
    @AppStorage("settingsPane") private var pane = SettingsPane.general

    var body: some View {
        let configs = model.computedServiceConfigs
        let selection = selection(in: configs)

        // Settings has no sidebar button, so the sidebar always shows.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(
                selection: Binding(
                    get: { selection },
                    set: { newValue in
                        if let newValue { pane = newValue }
                    }
                )
            ) {
                Label("General", systemImage: "gearshape")
                    .tag(SettingsPane.general)
                Label("Connections", systemImage: "app.connected.to.app.below.fill")
                    .tag(SettingsPane.clients)

                Section("Services") {
                    ForEach(configs) { config in
                        Label {
                            Text(config.name)
                        } icon: {
                            ServiceIcon(config: config, isOn: config.binding.wrappedValue)
                        }
                        .accessibilityValue(config.binding.wrappedValue ? "On" : "Off")
                        .tag(SettingsPane.service(config.id))
                    }
                }
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(200)
        } detail: {
            Group {
                switch selection {
                case .general:
                    GeneralSettingsView(model: model, isMenuBarExtraInserted: isMenuBarExtraInserted)
                case .clients:
                    ClientsSettingsView(model: model)
                case .service(let id):
                    if let config = configs.first(where: { $0.id == id }) {
                        ServiceSettingsView(model: model, config: config)
                            // Each service starts at the top, with its own state.
                            .id(id)
                    }
                }
            }
            // The detail column is always loaded, unlike a sidebar that the window restores collapsed.
            .background(NonCollapsibleSidebar())
        }
        // A Settings window takes its size limits from its content,
        // so this fixes the width and lets people make the window taller, as in System Settings.
        // Each pane's form scrolls.
        .frame(width: 715)
        .frame(minHeight: 560, idealHeight: 560, maxHeight: .infinity)
    }

    /// The stored pane, or General if the stored pane is for a service that this build doesn't include.
    private func selection(in configs: [ServiceConfig]) -> SettingsPane {
        if case .service(let id) = pane, !configs.contains(where: { $0.id == id }) {
            return .general
        }
        return pane
    }
}

/// Keeps people from dragging the Settings sidebar closed.
/// Settings has no sidebar button or View menu to show it again,
/// and SwiftUI has no setting for this, so this changes the sidebar's split view item.
private struct NonCollapsibleSidebar: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowReaderView {
        WindowReaderView()
    }

    func updateNSView(_ nsView: WindowReaderView, context: Context) {
        nsView.keepSidebarExpanded()
    }

    final class WindowReaderView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            keepSidebarExpanded()
        }

        func keepSidebarExpanded() {
            guard let contentView = window?.contentView,
                let controller = splitViewController(in: contentView)
            else { return }
            for item in controller.splitViewItems where item.behavior == .sidebar {
                item.canCollapse = false
                // The window can restore a sidebar that was collapsed before this change.
                if item.isCollapsed {
                    DispatchQueue.main.async { item.isCollapsed = false }
                }
            }
        }

        private func splitViewController(in view: NSView) -> NSSplitViewController? {
            if let splitView = view as? NSSplitView,
                let controller = splitView.delegate as? NSSplitViewController
            {
                return controller
            }
            for subview in view.subviews {
                if let controller = splitViewController(in: subview) {
                    return controller
                }
            }
            return nil
        }
    }
}

/// A pane in Settings, stored as its raw value so that Settings can reopen to it.
enum SettingsPane: Hashable, RawRepresentable {
    case general
    case clients
    /// The pane for the service with this ``ServiceConfig/id``.
    case service(String)

    init(rawValue: String) {
        switch rawValue {
        case "general": self = .general
        case "clients": self = .clients
        default: self = .service(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .general: "general"
        case .clients: "clients"
        case .service(let id): id
        }
    }
}

struct GeneralSettingsView<Model: SettingsModel>: View {
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    let model: Model
    var isMenuBarExtraInserted: Bool
    @State private var launchAtLogin: Bool

    init(model: Model, isMenuBarExtraInserted: Bool) {
        self.model = model
        self.isMenuBarExtraInserted = isMenuBarExtraInserted
        _launchAtLogin = State(initialValue: model.launchesAtLogin)
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $showMenuBarExtra) {
                    Text("Show in Menu Bar")
                    if showMenuBarExtra && !isMenuBarExtraInserted {
                        if #available(macOS 26.0, *) {
                            Text("macOS hid the menu bar icon. Check System Settings > Menu Bar.")
                        } else {
                            Text("macOS hid the menu bar icon.")
                        }
                    }
                    Text("If the icon is hidden, open iMCP again to return to Settings.")
                }

                Toggle(isOn: $launchAtLogin) {
                    Text("Launch at Login")
                    Text("Opens iMCP automatically when you log in.")
                }
                .onChange(of: launchAtLogin) { _, enabled in
                    do {
                        try model.setLaunchesAtLogin(enabled)
                    } catch {
                        launchAtLogin = model.launchesAtLogin
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear {
            launchAtLogin = model.launchesAtLogin
        }
    }
}

struct ClientsSettingsView<Model: SettingsModel>: View {
    @ObservedObject var model: Model
    @State private var isConfirmingRemoveAll = false
    @State private var refreshID = UUID()
    @State private var listener: ListenerHealth?
    @State private var executable: Bool?
    @State private var configuration: ClaudeDesktopSettings.Check?
    @State private var checkedAt: Date?

    private var live: ServerController? { model as? ServerController }

    private var listenerDescription: String {
        switch listener {
        case .disabled: return "Server disabled. Enable it in the menu bar."
        case .stopped: return "Server stopped."
        case .unavailable: return "Socket unavailable. Check for another copy of iMCP."
        case .listening: return "Listening on the local socket"
        case nil: return "Checking the local socket…"
        }
    }

    private var configurationDescription: String {
        switch configuration {
        case .missing: return "No iMCP entry in the selected file."
        case .invalid: return "Invalid configuration. Check the JSON before setup."
        case .wrongCommand: return "Server path differs. Review the entry or run setup again."
        case .commandMatches: return "Server path matches. No credential set. Signature approval is available."
        case .trustedCredential: return "Server path and trusted credential match."
        case .unknownCredential: return "Unrecognized credential. Review the client’s iMCP environment."
        case .noAccess: return "No readable configuration selected. Status unknown."
        case nil: return "Checking the selected configuration…"
        }
    }

    private func checkConnections() async {
        guard let live else { return }
        let command = model.serverCommand
        let ids = Set(model.trustedClients.map(\.id))
        let status = await live.listenerHealth()
        guard !Task.isCancelled else { return }
        listener = status
        executable = FileManager.default.isExecutableFile(atPath: command)
        let result = await ClaudeDesktop.checkConfiguration(command: command, trustedIDs: ids)
        guard !Task.isCancelled else { return }
        configuration = result
        checkedAt = Date()
    }

    @ViewBuilder
    private func sessionDetails(_ client: ClientRecord) -> some View {
        if let live {
            let count = live.sessionCount(for: client.id)
            if live.awaitingCredential.contains(client.id) {
                Label("Waiting for first credential use", systemImage: "clock")
                    .foregroundStyle(.orange)
            } else if count > 0 {
                Label("Open sessions: \(count)", systemImage: "link")
                    .foregroundStyle(.green)
            } else {
                Text("No open session").foregroundStyle(.secondary)
            }
            if let date = live.lastAuthentication[client.id] {
                Text("Last automatic approval: \(date.formatted())")
            }
        }
    }

    var body: some View {
        let serverCommand = model.serverCommand
        let trustedClients = model.trustedClients
        let legacyTrustedClientNames = model.legacyTrustedClientNames

        Form {
            if let live {
                Section("Diagnostics") {
                    LabeledContent {
                        Button("Check Again") { refreshID = UUID() }
                    } label: {
                        Label(listenerDescription, systemImage: "network")
                        if let checkedAt {
                            Text("Last checked: \(checkedAt.formatted())")
                        }
                    }
                    if let executable, !executable {
                        Label("Server executable missing or inaccessible", systemImage: "exclamationmark.triangle")
                    }
                    if live.hasPendingSetup {
                        Button("Show Credential Setup") { live.showPendingSetup() }
                    }
                    if live.waitingRequests > 0 {
                        Text("Requests waiting for approval: \(live.waitingRequests)")
                    }
                    if let date = live.lastUnknownCredential {
                        Text("Last unrecognized credential: \(date.formatted())")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if trustedClients.isEmpty {
                    VStack(spacing: 4) {
                        Text("No Trusted Clients")
                        Text("To trust a client, select “Always allow” when you approve its connection.")
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else {
                    ForEach(trustedClients) { client in
                        LabeledContent {
                            Button("Remove") {
                                model.removeTrustedClient(client)
                            }
                        } label: {
                            let since = client.issuedAt.formatted(date: .abbreviated, time: .omitted)
                            Text(client.displayName).bold()
                            sessionDetails(client)
                            if let signature = client.signature {
                                // The verified publisher, not the name that the client reported.
                                Text(signature.publisher ?? "Team \(signature.team)")
                                    .help("Team \(signature.team)")
                                Text("Trusted by signature since \(since)")
                            } else {
                                Text("Trusted by credential since \(since)")
                            }
                        }
                    }
                }
            } header: {
                Text("Trusted Connections")
            } footer: {
                VStack(alignment: .trailing) {
                    Text("Removing trust closes its sessions. Other trusted entries can still authorize connections.")
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !trustedClients.isEmpty || !legacyTrustedClientNames.isEmpty {
                        Button("Remove All…") {
                            isConfirmingRemoveAll = true
                        }
                    }
                }
            }

            if !legacyTrustedClientNames.isEmpty {
                Section {
                    ForEach(legacyTrustedClientNames, id: \.self) { name in
                        LabeledContent(name) {
                            Button("Remove") {
                                model.removeLegacyTrustedClient(name)
                            }
                        }
                    }
                } header: {
                    Text("Approve Again")
                } footer: {
                    Text(
                        "Earlier versions of iMCP trusted these clients by the name they reported, which any app can claim. They need your approval the next time they connect. Select “Always allow” to trust one by its code signature or, if iMCP can’t verify it, by a credential."
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section("Add a Connection") {
                LabeledContent {
                    Button("Set Up…") {
                        ClaudeDesktop.showConfigurationPanel()
                        refreshID = UUID()
                    }
                } label: {
                    Label("Claude Desktop", systemImage: "desktopcomputer")
                    if live != nil {
                        Text(configurationDescription)
                    }
                }

                DisclosureGroup("Codex and ChatGPT") {
                    Text("They share the Codex configuration. Add iMCP once in MCP settings using the server command below, then restart the connection.")
                    Text("For the Codex CLI, run this command if iMCP is not yet configured:")
                    Text("codex mcp add iMCP -- '\(serverCommand.replacingOccurrences(of: "'", with: "'\\''"))'")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }

                LabeledContent {
                    Button("Copy") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(serverCommand, forType: .string)
                        _ = NSSound.play(.pop)
                    }
                } label: {
                    Text("Server Command")
                    Text(serverCommand)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Connections")
        .task(id: refreshID) { await checkConnections() }
        .onChange(of: model.trustedClients.map(\.id)) { refreshID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshID = UUID()
        }
        .alert("Remove All Trusted Clients?", isPresented: $isConfirmingRemoveAll) {
            Button("Remove All", role: .destructive) {
                model.resetTrustedClients()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each client needs your approval again the next time it connects.")
        }
    }
}
