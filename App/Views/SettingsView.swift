import AppKit
import ServiceManagement
import SwiftUI

/// What the Settings window shows and changes.
///
/// `ServerController` provides the person's settings.
/// In Debug builds, ``ScreenshotMode`` provides invented ones.
@MainActor
protocol SettingsModel: ObservableObject {
    var connectionDoctor: ConnectionDoctor { get }
    var serverStatus: String { get }
    var sessions: [UUID: SessionProgress] { get }
    var recentRequests: [Date] { get }
    var awaitingCredential: Set<String> { get }
    var lastAuthentication: [String: Date] { get }
    var waitingRequests: Int { get }
    var hasPendingSetup: Bool { get }
    var lastUnknownCredential: Date? { get }
    func progress(for id: String) -> [SessionProgress]
    func showPendingSetup()
    func retryListener() async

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
    var connectionDoctor: ConnectionDoctor { .shared }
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
    @ObservedObject private var doctor: ConnectionDoctor
    @State private var showDoctor = false
    @State private var confirmingReset = false
    @State private var removing: ClientRecord?
    @State private var refresh = UUID()

    init(model: Model) {
        self.model = model
        self.doctor = model.connectionDoctor
    }

    private var live: Model? { model }

    private var available: [DoctorApp] { doctor.visibleApps }

    private var needsAttention: Bool {
        doctor.listener != .listening || !doctor.executable
            || doctor.reports.values.contains { $0.state != .configured }
            || doctor.selected.count > doctor.reports.count
            || !(live?.awaitingCredential.isEmpty ?? true)
    }

    private var summary: String {
        if doctor.lastCheck == nil { return "Checking connections…" }
        if doctor.listener == .disabled { return "Server paused" }
        if needsAttention { return "Review connections" }
        return "Server ready"
    }

    var body: some View {
        Form {
            if let live {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: needsAttention ? "stethoscope" : "checkmark.circle.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(needsAttention ? Color.orange : Color.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(summary).font(.headline)
                            let active = live.sessions.values.filter { $0.initialized }.count
                            let enabled = model.computedServiceConfigs.filter { $0.binding.wrappedValue }.count
                            Text("\(active) initialized · \(enabled) services on")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Connection Doctor") {
                            showDoctor = true
                            refresh = UUID()
                        }
                    }
                    .padding(.vertical, 6)
                    if live.recentRequests.count >= 3 {
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            let count = live.recentRequests.filter { context.date.timeIntervalSince($0) < 30 }.count
                            if count >= 3 {
                                Label("Repeated requests. Finish setup before retrying.", systemImage: "clock")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if live.hasPendingSetup {
                        LabeledContent("Credential setup", value: "\(live.waitingRequests) requests waiting")
                        Button("Continue Setup") { live.showPendingSetup() }
                    }
                    if let note = doctor.note {
                        HStack {
                            Text(note).font(.callout)
                            Spacer()
                            Button("Dismiss") { doctor.note = nil }.buttonStyle(.link)
                        }
                    }
                }
            }

            if !model.trustedClients.isEmpty {
                Section("My Connections") {
                    ForEach(model.trustedClients) { client in
                        DisclosureGroup {
                            if let signature = client.signature {
                                Text(signature.publisher ?? "Team \(signature.team)")
                            }
                            Text("Trusted since \(client.issuedAt.formatted())")
                            if let date = live?.lastAuthentication[client.id] {
                                Text("Last automatic approval: \(date.formatted())")
                            }
                            if let live {
                                SessionChecks(items: live.progress(for: client.id))
                            }
                            Button("Remove Trust…", role: .destructive) { removing = client }
                        } label: {
                            trustedRow(client)
                        }
                    }
                }
            }

            if let live {
                if !available.isEmpty {
                    Section("Apps & Settings") {
                        ForEach(available) { app in
                            AppConnectionRow(app: app, server: live, doctor: doctor)
                        }
                    }
                }
                Section("Connect another app") {
                    Menu("Choose an app…") {
                        ForEach(DoctorApp.allCases) { app in
                            Button(app.rawValue) {
                                doctor.select(app)
                                refresh = UUID()
                            }
                        }
                    }
                    .disabled(doctor.writing)
                    if doctor.selected[.claude] == nil {
                        Button("Set Up Claude Desktop…") {
                            ClaudeDesktop.showConfigurationPanel()
                            refresh = UUID()
                        }
                    }
                    DisclosureGroup("Manual setup and command line") {
                        Text("Use this command as the local MCP server in your client. Restart the connection and approve it here.")
                        CopyLine(value: model.serverCommand)
                        Text("Codex and ChatGPT share a configuration. Register iMCP only once.")
                        CopyLine(value: "codex mcp add iMCP -- " + shellPath)
                        Text("Claude Code")
                        CopyLine(value: "claude mcp add --scope user iMCP -- " + shellPath)
                    }
                }
            }

            if !model.legacyTrustedClientNames.isEmpty {
                Section("Approve again") {
                    ForEach(model.legacyTrustedClientNames, id: \.self) { name in
                        LabeledContent(name) {
                            Button("Remove") { model.removeLegacyTrustedClient(name) }
                        }
                    }
                }
            }
            if !model.trustedClients.isEmpty || !model.legacyTrustedClientNames.isEmpty {
                Section {
                    DisclosureGroup("Advanced") {
                        Text("Removing trust closes its sessions. Other trusted entries can still authorize connections.")
                        Button("Remove All Trust…", role: .destructive) { confirmingReset = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Connections")
        .task(id: refresh) {
            if let live { await doctor.check(live) }
        }
        .onChange(of: live?.serverStatus) { refresh = UUID() }
        .onChange(of: model.trustedClients.map(\.id)) { refresh = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh = UUID()
        }
        .sheet(isPresented: $showDoctor) {
            if let live { DoctorSheet(server: live, doctor: doctor) }
        }
        .alert("Remove All Trusted Clients?", isPresented: $confirmingReset) {
            Button("Remove All", role: .destructive) { model.resetTrustedClients() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove Trust?", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { client in
            Button("Remove", role: .destructive) { model.removeTrustedClient(client) }
            Button("Cancel", role: .cancel) {}
        } message: { client in
            Text("Sessions authorized by \(client.displayName) will close.")
        }
    }

    private var shellPath: String {
        "'" + model.serverCommand.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func trustedRow(_ client: ClientRecord) -> some View {
        let sessions = live?.progress(for: client.id) ?? []
        let ready = sessions.contains { $0.initialized }
        let waiting = live?.awaitingCredential.contains(client.id) == true
        let status = waiting ? "Awaiting key" : ready ? "Connected" : sessions.isEmpty ? "Idle" : "Initializing"
        let color: Color = waiting ? .orange : ready ? .green : .secondary
        return HStack(spacing: 10) {
            Image(systemName: client.signature == nil ? "key.fill" : "checkmark.shield.fill")
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(client.displayName).fontWeight(.medium).lineLimit(1)
                Text(client.signature == nil ? "Credential · reported name" : "Verified signature")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(status).font(.callout).foregroundStyle(color)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(color.opacity(0.10), in: Capsule())
        }
        .padding(.vertical, 3)
    }
}

private struct CopyLine: View {
    let value: String
    var body: some View {
        HStack {
            Text(value).font(.caption.monospaced()).textSelection(.enabled)
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
        }
    }
}

private struct DoctorCheck: View {
    let title: String
    let passed: Bool?

    var body: some View {
        let icon = passed == nil ? "circle.dotted" : passed == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        HStack {
            Image(systemName: icon)
                .foregroundStyle(passed == nil ? Color.secondary : passed == true ? Color.green : Color.orange)
                .accessibilityLabel(passed == nil ? "Pending" : passed == true ? "Passed" : "Check required")
            Text(title)
        }
    }
}

private struct SessionChecks: View {
    let items: [SessionProgress]

    var body: some View {
        if items.isEmpty {
            DoctorCheck(title: "Waiting for a connection", passed: nil)
        }
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            if items.count > 1 { Text("Session \(index + 1)").font(.headline) }
            DoctorCheck(title: "Connection admitted", passed: true)
            DoctorCheck(title: item.initialized ? "MCP initialized" : "Waiting for MCP initialization",
                        passed: item.initialized ? true : nil)
            if let count = item.listedTools {
                DoctorCheck(title: "Last tool listing: \(count) tools", passed: count > 0)
            } else {
                DoctorCheck(title: "No tool list requested yet", passed: nil)
            }
        }
    }
}

private struct AppConnectionRow<Model: SettingsModel>: View {
    let app: DoctorApp
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor
    @State private var expanded = false
    @State private var confirmReset = false

    private var key: DoctorApp { app.sharedConfig }
    private var report: ConnectionRepair.Report? { doctor.reports[key] }

    private var status: String {
        switch report?.state {
        case .missing: return "iMCP not registered"
        case .wrongPath: return "Server path changed"
        case .configured: return report?.trustedID == nil ? "Server path matches" : "Path and key match"
        case .unknownKey: return "Unrecognized credential"
        case .unsupported: return "Manual review needed"
        case nil: return doctor.selected[key] == nil ? "Select settings to check" : "Settings unavailable"
        }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            DoctorCheck(title: doctor.installed[app] == nil ? "App not detected" : "App detected",
                        passed: doctor.installed[app] == nil ? nil : true)
            Text(doctor.selected[key]?.path ?? "~/" + app.relativePath)
                .textSelection(.enabled).font(.caption.monospaced()).foregroundStyle(.secondary)
            if let report {
                DoctorCheck(title: status, passed: report.state == .configured)
                if let id = report.trustedID {
                    Text("Sessions using this key").font(.headline)
                    SessionChecks(items: server.progress(for: id))
                } else if report.state == .unknownKey {
                    Text("Review IMCP_CLIENT_CREDENTIAL in the client. A signature can also authorize it. Reconnect for a new approval if needed.")
                    if report.removableKey {
                        Button("Reset Unknown Key…") { confirmReset = true }
                            .disabled(doctor.checking || doctor.writing)
                            .alert("Remove the unrecognized iMCP key?", isPresented: $confirmReset) {
                                Button("Remove Key", role: .destructive) {
                                    Task { await doctor.change(app, server: server, undo: false, resetKey: true) }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("This removes only IMCP_CLIENT_CREDENTIAL in the selected file. Reconnect for approval. Undo is available until iMCP quits if the file stays unchanged.")
                            }
                    }
                    if server.hasPendingSetup {
                        Button("Show Credential Setup") { server.showPendingSetup() }
                    }
                } else if report.state == .unsupported {
                    Text("Check the format and the iMCP entry in the app. Complex configurations are left untouched.")
                }
            }
            if app.format == .codex {
                Text("ChatGPT and Codex share this file. Only an existing plain iMCP command can be repaired here.")
                if report == nil || report?.state == .unsupported {
                    Text("For a new connection, use Manual setup and command line in Connections.")
                }
            }
            if report?.state == .missing || report?.state == .wrongPath {
                Text("Only the iMCP server command will be set. JSON formatting may change. Undo is available until iMCP quits, unless the file changes again.")
            }
            controls
        } label: {
            HStack(spacing: 10) {
                if let url = doctor.installed[app] {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                        .resizable().frame(width: 34, height: 34)
                } else {
                    Image(systemName: "app.dashed").frame(width: 34, height: 34)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.rawValue).fontWeight(.medium)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let report, report.state != .configured {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).accessibilityLabel("Needs attention")
                }
            }
            .padding(.vertical, 3)
        }
    }

    private var controls: some View {
        HStack {
            Button(doctor.selected[key] == nil ? "Choose Settings…" : "Change File…") {
                doctor.select(app)
                Task { await doctor.check(server) }
            }
            if doctor.backups[key]?.url == doctor.selected[key], doctor.backups[key] != nil {
                Button("Undo Repair") {
                    Task { await doctor.change(app, server: server, undo: true) }
                }
            }
            if report?.state == .missing || report?.state == .wrongPath {
                Button(report?.state == .missing ? "Add iMCP" : "Fix Path") {
                    Task { await doctor.change(app, server: server, undo: false) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!doctor.executable)
            }
        }
        .disabled(doctor.writing || doctor.checking)
    }
}

struct DoctorSheet<Model: SettingsModel>: View {
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor
    @Environment(\.dismiss) private var dismiss

    private var listenerLabel: String {
        switch doctor.listener {
        case .disabled: return "Enable the server in the menu bar"
        case .stopped: return "Server stopped"
        case .unavailable: return "Socket unavailable. Check for another copy of iMCP."
        case .listening: return "Listening on the local socket"
        case nil: return "Checking the socket…"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "stethoscope").font(.title).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text("Connection Doctor").font(.title2.bold())
                    if let date = doctor.lastCheck {
                        Text("Checked \(date.formatted())").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if doctor.checking || doctor.writing {
                    ProgressView().controlSize(.small)
                }
                Button("Run Checks") { Task { await doctor.check(server) } }
                    .disabled(doctor.checking || doctor.writing)
            }
            .padding(20)
            Divider()
            Form {
                Section("This Mac") {
                    DoctorCheck(title: doctor.executable ? "Server executable available" : "Server executable unavailable",
                                passed: doctor.lastCheck == nil ? nil : doctor.executable)
                    HStack {
                        DoctorCheck(title: listenerLabel, passed: doctor.listener.map { $0 == .listening })
                        Spacer()
                        if doctor.listener == .unavailable {
                            Button("Retry") {
                                Task {
                                    await server.retryListener()
                                    await doctor.check(server)
                                }
                            }
                        }
                    }
                    if let note = doctor.note { Text(note) }
                    if server.waitingRequests > 0 {
                        Text("Waiting for approval: \(server.waitingRequests)")
                    }
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        let count = server.recentRequests.filter { context.date.timeIntervalSince($0) < 30 }.count
                        if count >= 3 {
                            DoctorCheck(title: "\(count) approval requests in 30 seconds. Check for retries or parallel clients.", passed: false)
                        }
                    }
                    if let date = server.lastUnknownCredential {
                        Text("Last unrecognized credential: \(date.formatted())").foregroundStyle(.secondary)
                    }
                }
                Section("Live sessions") {
                    SessionChecks(items: Array(server.sessions.values))
                }
                Section("App settings") {
                    ForEach(doctor.visibleApps) { app in
                        AppConnectionRow(app: app, server: server, doctor: doctor)
                    }
                    if doctor.installed.isEmpty && doctor.selected.isEmpty {
                        Text("No supported app detected. Choose an app in Connections to select its settings.")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Checks never call tools or edit settings.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 500, height: 520)
    }
}
